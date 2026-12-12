import Foundation
import AppKit
import CoreGraphics
import Carbon
import IOKit
import FlowCore

/// Active `CGEventTap` running on a dedicated `CFRunLoop` thread, driving `HotkeyStateMachine`.
/// Distinguishes Left vs Right modifiers via IOKit device flags, filters `fn` navigation keys,
/// tracks `focusInteractionCounter` excluding clicks inside `NotchPillController`'s active Quartz pill rect,
/// swallows `Escape` only while recording, and auto-re-enables on tap timeout.
public final class CGEventTapHotkeyMonitor: @unchecked Sendable {
    // IOKit device-dependent modifier masks (from IOLLEvent.h)
    private static let rightAltMask: UInt64 = 0x0000_0040   // NX_DEVICERALTKEYMASK
    private static let leftAltMask: UInt64 = 0x0000_0020    // NX_DEVICELALTKEYMASK
    private static let rightCmdMask: UInt64 = 0x0000_0010   // NX_DEVICERCMDKEYMASK
    private static let leftCmdMask: UInt64 = 0x0000_0008    // NX_DEVICELCMDKEYMASK
    private static let shiftAnyMask: UInt64 = CGEventFlags.maskShift.rawValue
    private static let ctrlAnyMask: UInt64 = CGEventFlags.maskControl.rawValue

    /// macOS keycodes that hardware-set `maskSecondaryFn` even when the user didn't physically press Globe/fn.
    private static let fnNavigationKeyCodes: Set<UInt16> = [
        115, // Home
        116, // Page Up
        117, // Forward Delete
        119, // End
        121, // Page Down
        123, // Left Arrow
        124, // Right Arrow
        125, // Down Arrow
        126, // Up Arrow
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111 // F1–F12
    ]

    public struct Callbacks: Sendable {
        public var onStartCapture: @Sendable (_ handsFree: Bool, _ focusCounter: Int) -> Void
        public var onPromoteHandsFree: @Sendable () -> Void
        public var onFinishCapture: @Sendable (_ focusCounter: Int) -> Void
        public var onAbortCapture: @Sendable (_ reason: String) -> Void
        public var onRepasteLast: @Sendable () -> Void

        public init(
            onStartCapture: @escaping @Sendable (Bool, Int) -> Void = { _, _ in },
            onPromoteHandsFree: @escaping @Sendable () -> Void = {},
            onFinishCapture: @escaping @Sendable (Int) -> Void = { _ in },
            onAbortCapture: @escaping @Sendable (String) -> Void = { _ in },
            onRepasteLast: @escaping @Sendable () -> Void = {}
        ) {
            self.onStartCapture = onStartCapture
            self.onPromoteHandsFree = onPromoteHandsFree
            self.onFinishCapture = onFinishCapture
            self.onAbortCapture = onAbortCapture
            self.onRepasteLast = onRepasteLast
        }
    }

    private let lock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "com.parker.cadence.hotkey-delivery", qos: .userInteractive)
    private var stateMachine = HotkeyStateMachine()
    private var triggerKey: TriggerKey
    private var repasteShortcut: RepasteShortcut = .commandShiftV
    private var resolvedVKeyCode: UInt16 = UInt16(kVK_ANSI_V)
    private var triggerCurrentlyDown = false
    private var callbacks: Callbacks
    private var pillQuartzRectProvider: @Sendable () -> CGRect?
    private var doubleTapTimer: DispatchWorkItem?

    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var isStarted = false

    public init(
        triggerKey: TriggerKey = .rightOption,
        pillQuartzRectProvider: @escaping @Sendable () -> CGRect? = { nil },
        callbacks: Callbacks = Callbacks()
    ) {
        self.triggerKey = triggerKey
        self.pillQuartzRectProvider = pillQuartzRectProvider
        self.callbacks = callbacks
    }

    deinit {
        stop()
    }

    public func setTriggerKey(_ key: TriggerKey) {
        lock.withLock {
            triggerKey = key
            triggerCurrentlyDown = false
            stateMachine.reset()
        }
    }

    public func setTriggerBehavior(_ behavior: TriggerBehavior) {
        lock.withLock {
            guard stateMachine.triggerBehavior != behavior else { return }
            stateMachine.triggerBehavior = behavior
            triggerCurrentlyDown = false
            stateMachine.reset()
        }
    }

    public func setRepasteShortcut(_ shortcut: RepasteShortcut) {
        let vCode = UInt16(ClipboardTextInserter.resolveVirtualKeyCodeForV())
        lock.withLock {
            repasteShortcut = shortcut
            resolvedVKeyCode = vCode
        }
    }

    /// Re-enables an existing event tap or restarts it after macOS sleep/wake if needed.
    @discardableResult
    public func ensureTapEnabled() -> Bool {
        let tap = lock.withLock { () -> CFMachPort? in
            if !stateMachine.isHandsFree {
                triggerCurrentlyDown = false
            }
            return eventTap
        }
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        stop()
        return start()
    }

    public func setPillQuartzRectProvider(_ provider: @escaping @Sendable () -> CGRect?) {
        lock.withLock { pillQuartzRectProvider = provider }
    }

    public func setCallbacks(_ newCallbacks: Callbacks) {
        lock.withLock { callbacks = newCallbacks }
    }

    public var currentFocusInteractionCounter: Int {
        lock.withLock { stateMachine.focusInteractionCounter }
    }

    public var isRunning: Bool {
        lock.withLock { isStarted && eventTap != nil }
    }

    /// Resets the hotkey state machine back to idle without restarting the event tap
    /// (e.g., when a dictation is aborted externally by pill Cancel or key-down secure-field exclusion).
    public func resetState() {
        lock.withLock {
            doubleTapTimer?.cancel()
            doubleTapTimer = nil
            stateMachine.reset()
        }
    }

    /// Invoked when the user clicks the Stop button inside Cadence's pill.
    public func notifyPillStopClicked() {
        let now = Self.nowMs()
        lock.withLock {
            let acts = stateMachine.handle(.pillStopClicked(timestampMs: now))
            enqueueLocked(actions: acts, focusCounter: stateMachine.focusInteractionCounter, callbacks: callbacks)
        }
    }

    @discardableResult
    public func start() -> Bool {
        let already = lock.withLock { isStarted }
        if already { return isRunning }

        guard AXIsProcessTrusted() || CGPreflightListenEventAccess() else {
            return false
        }

        let vCode = UInt16(ClipboardTextInserter.resolveVirtualKeyCodeForV())
        lock.withLock { resolvedVKeyCode = vCode }

        let readySem = DispatchSemaphore(value: 0)
        final class StartResult: @unchecked Sendable { var ok = false }
        let startResult = StartResult()

        let thread = Thread { [weak self] in
            guard let self else {
                readySem.signal()
                return
            }
            let mask: CGEventMask =
                (1 << CGEventType.flagsChanged.rawValue)
                | (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.leftMouseDown.rawValue)
                | (1 << CGEventType.rightMouseDown.rawValue)
                | (1 << CGEventType.otherMouseDown.rawValue)

            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    let monitor = Unmanaged<CGEventTapHotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                    return monitor.handleCGEvent(type: type, event: event)
                },
                userInfo: selfPtr
            ) else {
                readySem.signal()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            self.lock.withLock {
                self.eventTap = tap
                self.tapRunLoop = rl
                self.isStarted = true
            }
            startResult.ok = true
            readySem.signal()

            CFRunLoopRun()

            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
            self.lock.withLock {
                self.eventTap = nil
                self.tapRunLoop = nil
                self.isStarted = false
            }
        }
        thread.name = "com.parker.cadence.hotkey-tap"
        thread.qualityOfService = .userInteractive
        lock.withLock { tapThread = thread }
        thread.start()
        _ = readySem.wait(timeout: .now() + 1.5)
        return startResult.ok
    }

    public func stop() {
        let rl = lock.withLock { () -> CFRunLoop? in
            doubleTapTimer?.cancel()
            doubleTapTimer = nil
            stateMachine.reset()
            triggerCurrentlyDown = false
            return tapRunLoop
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    // MARK: CGEventTap Callback

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = lock.withLock { eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            // Check live physical modifier state after re-enabling so a brief tap timeout while holding
            // NEVER discards speech, while a missed key-up during the timeout cleanly finishes the dictation!
            let liveFlags = CGEventSource.flagsState(.combinedSessionState).rawValue
            let now = Self.nowMs()
            lock.withLock {
                let stillDown = Self.isTriggerPhysicallyDown(trigger: triggerKey, rawFlags: liveFlags)
                triggerCurrentlyDown = stillDown
                if case .holding = stateMachine.state, !stillDown {
                    let acts = stateMachine.handle(.triggerUp(timestampMs: now))
                    enqueueLocked(
                        actions: acts,
                        focusCounter: stateMachine.focusInteractionCounter,
                        callbacks: callbacks
                    )
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Pass Cadence's own synthetic Cmd+V straight through so it never aborts a held dictation or increments focus interactions
        if event.getIntegerValueField(.eventSourceUserData) == ClipboardTextInserter.syntheticEventUserData {
            return Unmanaged.passUnretained(event)
        }

        let now = Self.nowMs()
        var swallow = false

        switch type {
        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let rawFlags = event.flags.rawValue
            lock.withLock {
                let trigger = triggerKey
                let isTriggerDownNow = Self.isTriggerPressed(trigger: trigger, rawFlags: rawFlags, eventKeyCode: keyCode, previous: triggerCurrentlyDown)
                let otherMod = Self.hasOtherModifierPressed(trigger: trigger, rawFlags: rawFlags)

                let acts: [HotkeyAction]
                if isTriggerDownNow && !triggerCurrentlyDown {
                    triggerCurrentlyDown = true
                    acts = otherMod
                        ? stateMachine.handle(.otherModifierAdded(timestampMs: now))
                        : stateMachine.handle(.triggerDown(timestampMs: now))
                } else if !isTriggerDownNow && triggerCurrentlyDown {
                    triggerCurrentlyDown = false
                    acts = stateMachine.handle(.triggerUp(timestampMs: now))
                } else if isTriggerDownNow && otherMod {
                    acts = stateMachine.handle(.otherModifierAdded(timestampMs: now))
                } else {
                    acts = []
                }
                enqueueLocked(actions: acts, focusCounter: stateMachine.focusInteractionCounter, callbacks: callbacks)
            }

        case .keyDown:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let isEscape = keyCode == UInt16(kVK_Escape)
            let isTab = keyCode == UInt16(kVK_Tab)
            let isCmdShortcut = flags.contains(.maskCommand)
            let isFocusChanging = isTab || isCmdShortcut

            // Check global "Re-paste last dictation" shortcut ONLY when not currently recording
            let triggeredRepaste: Bool = lock.withLock {
                guard stateMachine.state == .idle,
                      keyCode == resolvedVKeyCode,
                      Self.matchesRepasteShortcut(repasteShortcut, flags: flags) else {
                    return false
                }
                let cb = callbacks.onRepasteLast
                deliveryQueue.async { cb() }
                return true
            }
            if triggeredRepaste {
                swallow = true
                break
            }

            // Ignore hardware fn-arrow pseudo-modifier combinations cleanly by aborting any fn hold
            swallow = lock.withLock {
                let acts = stateMachine.handle(.otherKeyPressed(
                    keyCode: keyCode,
                    isEscape: isEscape,
                    isFocusChanging: isFocusChanging,
                    timestampMs: now
                ))
                enqueueLocked(actions: acts, focusCounter: stateMachine.focusInteractionCounter, callbacks: callbacks)
                return acts.contains(.swallowEvent)
            }

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let pt = event.location // Quartz top-left coordinates!
            let pillRect = lock.withLock { pillQuartzRectProvider }()
            let insidePill = pillRect?.contains(pt) ?? false
            lock.withLock {
                let acts = stateMachine.handle(.mouseButtonDown(insidePill: insidePill, timestampMs: now))
                enqueueLocked(actions: acts, focusCounter: stateMachine.focusInteractionCounter, callbacks: callbacks)
            }

        default:
            break
        }

        return swallow ? nil : Unmanaged.passUnretained(event)
    }

    /// Must be called while holding `lock`! Schedules double-tap timers under `lock` and enqueues callback
    /// delivery onto serial `deliveryQueue` BEFORE releasing `lock` so cross-thread events (`tapThread`,
    /// `doubleTapTimer`, `@MainActor` pill Stop) can NEVER invert FSM transition order!
    private func enqueueLocked(actions: [HotkeyAction], focusCounter: Int, callbacks: Callbacks) {
        guard !actions.isEmpty else { return }
        var toDeliver: [HotkeyAction] = []
        for action in actions {
            switch action {
            case .cancelDoubleTapExpiry:
                doubleTapTimer?.cancel()
                doubleTapTimer = nil
            case .scheduleDoubleTapExpiry(let afterMs):
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let now = Self.nowMs()
                    self.lock.withLock {
                        let acts = self.stateMachine.handle(.doubleTapWindowExpired(timestampMs: now))
                        self.enqueueLocked(actions: acts, focusCounter: self.stateMachine.focusInteractionCounter, callbacks: self.callbacks)
                    }
                }
                doubleTapTimer?.cancel()
                doubleTapTimer = work
                DispatchQueue.global(qos: .userInteractive).asyncAfter(
                    deadline: .now() + .milliseconds(Int(afterMs) + 10),
                    execute: work
                )
            case .swallowEvent:
                break
            case .startCapture, .promoteToHandsFree, .finishCapture, .abortCapture:
                toDeliver.append(action)
            }
        }
        guard !toDeliver.isEmpty else { return }
        let batch = toDeliver
        deliveryQueue.async {
            for action in batch {
                switch action {
                case .startCapture(let handsFree):
                    callbacks.onStartCapture(handsFree, focusCounter)
                case .promoteToHandsFree:
                    callbacks.onPromoteHandsFree()
                case .finishCapture:
                    callbacks.onFinishCapture(focusCounter)
                case .abortCapture(let reason):
                    callbacks.onAbortCapture(reason)
                case .swallowEvent, .cancelDoubleTapExpiry, .scheduleDoubleTapExpiry:
                    break
                }
            }
        }
    }

    private static func isTriggerPhysicallyDown(trigger: TriggerKey, rawFlags: UInt64) -> Bool {
        switch trigger {
        case .rightOption:
            return (rawFlags & rightAltMask) != 0
        case .leftOption:
            return (rawFlags & leftAltMask) != 0
        case .rightCommand:
            return (rawFlags & rightCmdMask) != 0
        case .globeFn:
            return (rawFlags & CGEventFlags.maskSecondaryFn.rawValue) != 0
        }
    }

    private static func isTriggerPressed(
        trigger: TriggerKey,
        rawFlags: UInt64,
        eventKeyCode: UInt16,
        previous: Bool
    ) -> Bool {
        switch trigger {
        case .rightOption:
            return (rawFlags & rightAltMask) != 0
        case .leftOption:
            return (rawFlags & leftAltMask) != 0
        case .rightCommand:
            return (rawFlags & rightCmdMask) != 0
        case .globeFn:
            // Only treat actual physical Globe/Fn keycode events (0x3F built-in, 0xB3 external) as Globe press/release,
            // so arrow keys, Delete, F-keys, or unrelated modifier flags never ghost-trigger or bounce Globe/Fn!
            let isGlobeKeyCode = (eventKeyCode == 0x3F || eventKeyCode == 0xB3)
            let fnFlagOn = (rawFlags & CGEventFlags.maskSecondaryFn.rawValue) != 0
            if isGlobeKeyCode {
                return fnFlagOn
            }
            if previous && !fnFlagOn && !fnNavigationKeyCodes.contains(eventKeyCode) {
                return false
            }
            return previous
        }
    }

    private static func hasOtherModifierPressed(trigger: TriggerKey, rawFlags: UInt64) -> Bool {
        let hasShift = (rawFlags & shiftAnyMask) != 0
        let hasCtrl = (rawFlags & ctrlAnyMask) != 0
        let hasLeftCmd = (rawFlags & leftCmdMask) != 0
        let hasRightCmd = (rawFlags & rightCmdMask) != 0
        let hasLeftAlt = (rawFlags & leftAltMask) != 0
        let hasRightAlt = (rawFlags & rightAltMask) != 0
        let hasFn = (rawFlags & CGEventFlags.maskSecondaryFn.rawValue) != 0

        switch trigger {
        case .rightOption:
            return hasShift || hasCtrl || hasLeftCmd || hasRightCmd || hasLeftAlt
        case .leftOption:
            return hasShift || hasCtrl || hasLeftCmd || hasRightCmd || hasRightAlt
        case .rightCommand:
            return hasShift || hasCtrl || hasLeftCmd || hasLeftAlt || hasRightAlt
        case .globeFn:
            return hasShift || hasCtrl || hasLeftCmd || hasRightCmd || hasLeftAlt || hasRightAlt || (hasFn && false)
        }
    }

    public static func matchesRepasteShortcut(_ shortcut: RepasteShortcut, flags: CGEventFlags) -> Bool {
        let hasCmd = flags.contains(.maskCommand)
        let hasShift = flags.contains(.maskShift)
        let hasOpt = flags.contains(.maskAlternate)
        let hasCtrl = flags.contains(.maskControl)
        switch shortcut {
        case .off:
            return false
        case .commandShiftV:
            return hasCmd && hasShift && !hasOpt && !hasCtrl
        case .optionShiftV:
            return hasOpt && hasShift && !hasCmd && !hasCtrl
        case .controlShiftV:
            return hasCtrl && hasShift && !hasCmd && !hasOpt
        }
    }

    private static func nowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }
}

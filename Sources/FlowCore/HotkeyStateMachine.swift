import Foundation

// MARK: - Pure, AppKit-Free Hotkey State Machine

public enum HotkeyEvent: Sendable, Equatable {
    case triggerDown(timestampMs: Int64)
    case triggerUp(timestampMs: Int64)
    case otherKeyPressed(keyCode: UInt16, isEscape: Bool, isFocusChanging: Bool, timestampMs: Int64)
    case otherModifierAdded(timestampMs: Int64)
    case mouseButtonDown(insidePill: Bool, timestampMs: Int64)
    /// Fires when the double-tap window expires after an initial quick tap.
    case doubleTapWindowExpired(timestampMs: Int64)
    /// Explicit Stop button click inside the notch pill during hands-free mode.
    case pillStopClicked(timestampMs: Int64)
}

public enum HotkeyAction: Sendable, Equatable {
    case startCapture(handsFree: Bool)
    case promoteToHandsFree
    case finishCapture
    case abortCapture(reason: String)
    case swallowEvent
    case scheduleDoubleTapExpiry(afterMs: Int64)
    case cancelDoubleTapExpiry
}

public enum HotkeyState: Sendable, Equatable {
    case idle
    /// Trigger is physically held down; recording has started immediately to eliminate latency.
    case holding(downTimestampMs: Int64)
    /// Released before hold threshold (< 250 ms); waiting up to 320 ms for a second tap while keeping audio active.
    case awaitingSecondTap(firstReleaseMs: Int64)
    /// Second tap pressed down within 320 ms — latches hands-free immediately.
    case handsFreeLatched(latchedOnSecondDown: Bool, latchedAtMs: Int64 = 0)
}

public struct HotkeyStateMachine: Sendable {
    public let holdThresholdMs: Int64
    public let doubleTapWindowMs: Int64
    public var triggerBehavior: TriggerBehavior

    public private(set) var state: HotkeyState = .idle
    /// Monotonic counter incremented on non-pill mouse clicks or focus-changing keys (Tab / Cmd+...).
    public private(set) var focusInteractionCounter: Int = 0

    public init(
        holdThresholdMs: Int64 = 250,
        doubleTapWindowMs: Int64 = 320,
        triggerBehavior: TriggerBehavior = .holdToTalk
    ) {
        self.holdThresholdMs = holdThresholdMs
        self.doubleTapWindowMs = doubleTapWindowMs
        self.triggerBehavior = triggerBehavior
    }

    public var isCapturing: Bool {
        switch state {
        case .idle: return false
        case .holding, .awaitingSecondTap, .handsFreeLatched: return true
        }
    }

    public var isHandsFree: Bool {
        if case .handsFreeLatched = state { return true }
        return false
    }

    public mutating func handle(_ event: HotkeyEvent) -> [HotkeyAction] {
        switch event {
        case .triggerDown(let now):
            switch state {
            case .idle:
                state = .holding(downTimestampMs: now)
                return [.startCapture(handsFree: triggerBehavior == .tapToToggle)]

            case .awaitingSecondTap(let firstRelease):
                if now - firstRelease <= doubleTapWindowMs {
                    state = .handsFreeLatched(latchedOnSecondDown: true, latchedAtMs: now)
                    return [.cancelDoubleTapExpiry, .promoteToHandsFree]
                } else {
                    state = .holding(downTimestampMs: now)
                    return [.cancelDoubleTapExpiry, .abortCapture(reason: "expired-tap"), .startCapture(handsFree: false)]
                }

            case .handsFreeLatched(_, let latchedAtMs):
                // Ignore <120 ms Fn/Globe hardware flag bounce right after latching in tap-to-toggle mode.
                if triggerBehavior == .tapToToggle && now - latchedAtMs < 120 {
                    return []
                }
                // Tapping trigger again while latched stops hands-free capture.
                state = .idle
                return [.finishCapture]

            case .holding:
                return []
            }

        case .triggerUp(let now):
            switch state {
            case .holding(let downAt):
                if triggerBehavior == .tapToToggle {
                    // Single press-and-release latches hands-free immediately; press again to stop and paste.
                    state = .handsFreeLatched(latchedOnSecondDown: false, latchedAtMs: now)
                    return []
                }
                let heldMs = now - downAt
                if heldMs >= holdThresholdMs {
                    state = .idle
                    return [.finishCapture]
                } else {
                    // Quick tap: stay capturing across the 320 ms double-tap window so zero initial speech is clipped.
                    state = .awaitingSecondTap(firstReleaseMs: now)
                    return [.scheduleDoubleTapExpiry(afterMs: doubleTapWindowMs)]
                }

            case .handsFreeLatched(let latchedOnSecondDown, let latchedAtMs):
                if latchedOnSecondDown {
                    state = .handsFreeLatched(latchedOnSecondDown: false, latchedAtMs: latchedAtMs)
                }
                return []

            case .idle, .awaitingSecondTap:
                return []
            }

        case .doubleTapWindowExpired(let now):
            if case .awaitingSecondTap(let firstRelease) = state, now - firstRelease >= doubleTapWindowMs {
                state = .idle
                return [.abortCapture(reason: "accidental-single-tap")]
            }
            return []

        case .otherKeyPressed(_, let isEscape, let isFocusChanging, _):
            if isFocusChanging {
                focusInteractionCounter &+= 1
            }
            if isEscape && isCapturing {
                state = .idle
                return [.cancelDoubleTapExpiry, .abortCapture(reason: "escape"), .swallowEvent]
            }
            switch state {
            case .holding, .awaitingSecondTap:
                // Chord (e.g. RightOption+Arrow / fn+Arrow / key typed during tap window): silently abort capture.
                state = .idle
                return [.cancelDoubleTapExpiry, .abortCapture(reason: "key-chord")]
            case .handsFreeLatched, .idle:
                // Once latched in hands-free mode, ordinary keys do NOT abort recording.
                return []
            }

        case .otherModifierAdded:
            switch state {
            case .holding, .awaitingSecondTap:
                // Multi-modifier chord (e.g. Option+Shift / Option+Command): silently abort capture.
                state = .idle
                return [.cancelDoubleTapExpiry, .abortCapture(reason: "modifier-chord")]
            case .handsFreeLatched, .idle:
                return []
            }

        case .mouseButtonDown(let insidePill, _):
            if !insidePill {
                focusInteractionCounter &+= 1
            }
            switch state {
            case .holding, .awaitingSecondTap:
                if !insidePill {
                    state = .idle
                    return [.cancelDoubleTapExpiry, .abortCapture(reason: "mouse-chord")]
                }
                return []
            case .handsFreeLatched, .idle:
                // Ordinary clicks during latched hands-free recording do NOT abort capture.
                return []
            }

        case .pillStopClicked:
            if isCapturing {
                state = .idle
                return [.cancelDoubleTapExpiry, .finishCapture]
            }
            return []
        }
    }

    public mutating func reset() {
        state = .idle
    }
}

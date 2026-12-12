import Foundation
import AppKit
import ApplicationServices
import Carbon
import IOKit
import FlowCore

/// Privacy-gated macOS Accessibility context reader & pre-insert target verifier.
/// - Runs off the main thread with bounded AX IPC messaging timeouts and wall-clock async race caps
/// - Checks BOTH `IsSecureEventInputEnabled()` (with IORegistry `kCGSSessionSecureInputPID` attribution)
///   AND focused element (plus ancestors) `AXRole`/`AXSubrole` at BOTH key-down AND unconditionally at pre-insert
/// - Compares retained `AXUIElement` / window references with `CFEqual`, while tolerating Electron/web DOM
///   re-renders and post-key-down focus into verified non-secure editable fields in the same app & window
/// - Reads bounded caret context (±300 / +100 chars) via `kAXStringForRangeParameterizedAttribute`
/// - Detects embedded IDE terminals via focused AX metadata
public final class AXContextReader: ContextReader, @unchecked Sendable {
    private struct RetainedFocus: @unchecked Sendable {
        let appPID: Int32
        let focusedElement: AXUIElement?
        let focusedWindow: AXUIElement?
    }

    private static let electronBundlePrefixes: [String] = [
        "com.tinyspeck.slackmacgap",
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",
        "com.google.chrome",
        "company.thebrowser.browser",
        "com.brave.browser",
        "com.hnc.discord",
        "notion.id",
        "com.t3",
        "com.exafunction.windsurf",
        "com.openai.codex",
        "com.spotify.client"
    ]

    private let axQueue = DispatchQueue(label: "com.parker.cadence.ax-reader", qos: .userInitiated)
    private let lock = NSLock()
    private var retainedTokens: [UUID: RetainedFocus] = [:]
    private var releasedTokens = Set<UUID>()
    private var manualAXConfiguredPIDs = Set<Int32>()

    public struct ClassifiedPreInsertInput: Sendable {
        public let samePID: Bool
        public let hasProbe: Bool
        public let probeIsSecure: Bool
        public let probeNoFocusedElement: Bool
        public let probeIsClassified: Bool
        public let probeRole: String?
        public let probeSubrole: String?
        public let probeSupportsSelectedTextRange: Bool
        public let probeValueIsSettable: Bool
        public let probeHasEditableAncestor: Bool
        public let probeIsEmbeddedTerminal: Bool
        public let initialBundleIdentifier: String
        public let initialElementRole: String?
        public let sameWindow: Bool
        public let sameElement: Bool

        public init(
            samePID: Bool,
            hasProbe: Bool,
            probeIsSecure: Bool,
            probeNoFocusedElement: Bool,
            probeIsClassified: Bool,
            probeRole: String?,
            probeSubrole: String?,
            probeSupportsSelectedTextRange: Bool,
            probeValueIsSettable: Bool,
            probeHasEditableAncestor: Bool,
            probeIsEmbeddedTerminal: Bool,
            initialBundleIdentifier: String,
            initialElementRole: String?,
            sameWindow: Bool,
            sameElement: Bool
        ) {
            self.samePID = samePID
            self.hasProbe = hasProbe
            self.probeIsSecure = probeIsSecure
            self.probeNoFocusedElement = probeNoFocusedElement
            self.probeIsClassified = probeIsClassified
            self.probeRole = probeRole
            self.probeSubrole = probeSubrole
            self.probeSupportsSelectedTextRange = probeSupportsSelectedTextRange
            self.probeValueIsSettable = probeValueIsSettable
            self.probeHasEditableAncestor = probeHasEditableAncestor
            self.probeIsEmbeddedTerminal = probeIsEmbeddedTerminal
            self.initialBundleIdentifier = initialBundleIdentifier
            self.initialElementRole = initialElementRole
            self.sameWindow = sameWindow
            self.sameElement = sameElement
        }
    }

    public init() {}

    public func releaseToken(_ token: UUID) async {
        lock.withLock {
            _ = retainedTokens.removeValue(forKey: token)
            if releasedTokens.count > 256 {
                releasedTokens.removeAll(keepingCapacity: true)
            }
            releasedTokens.insert(token)
        }
    }

    public func captureKeyDownContext() async -> TargetContext {
        let (pid, bundleId, appName) = await MainActor.run { () -> (Int32, String, String) in
            guard let front = NSWorkspace.shared.frontmostApplication else {
                return (0, "", "Unknown")
            }
            return (front.processIdentifier, front.bundleIdentifier ?? "", front.localizedName ?? "Unknown")
        }

        // Fast global secure-input check (< 0.1 ms, zero AX IPC)
        if IsSecureEventInputEnabled() {
            let holder = Self.lookupSecureInputHolder()
            return TargetContext(
                appPID: pid,
                bundleIdentifier: bundleId,
                appName: appName,
                isElementClassified: true,
                secureReason: .globalSecureInput(holderAppName: holder.appName, holderPID: holder.pid)
            )
        }

        let token = UUID()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(280))
        // Run bounded AX snapshot off main thread with 280 ms race cap (accommodates Electron AX wake-up)
        let snapshot: TargetContext? = await withTimeout(milliseconds: 280) { [weak self] in
            guard let self else { return nil }
            return await self.readAXSnapshotOnQueue(
                pid: pid,
                bundleId: bundleId,
                appName: appName,
                token: token,
                deadline: deadline
            )
        }

        if let snapshot {
            return snapshot
        }

        // Timed out: skip ALL field text reads and mark both classification and selection read as skipped
        return TargetContext(
            appPID: pid,
            bundleIdentifier: bundleId,
            appName: appName,
            isElementClassified: false,
            secureReason: nil,
            isSelectedTextReadSkipped: true,
            focusToken: token
        )
    }

    public func verifyPreInsertTarget(
        initial: TargetContext,
        focusInteractionDelta: Int
    ) async -> TargetVerificationResult {
        // 1. Unconditional global secure-input check
        if IsSecureEventInputEnabled() {
            let holder = Self.lookupSecureInputHolder()
            return .secureBlocked(.globalSecureInput(holderAppName: holder.appName, holderPID: holder.pid))
        }

        let currentPID: Int32 = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        }

        // 2. Unconditional fresh AX probe of the CURRENT focused element (even if key-down timed out!)
        let retained = lock.withLock { retainedTokens[initial.focusToken] }
        let probe: PreInsertProbe? = await withTimeout(milliseconds: 350) { [weak self] in
            guard let self else { return nil }
            return await self.probePreInsertOnQueue(currentPID: currentPID, initialBundleId: initial.bundleIdentifier)
        }

        if let probe, probe.isSecure {
            return .secureBlocked(.secureTextField)
        }

        // 3. Evaluate origin classification & target match per PLAN.md §5.3
        let samePID = (currentPID != 0 && currentPID == initial.appPID)
        let sameWindow: Bool = {
            if let initWin = retained?.focusedWindow, let curWin = probe?.focusedWindow {
                return CFEqual(initWin, curWin)
            }
            return true
        }()
        let sameElement: Bool = {
            if let initEl = retained?.focusedElement, let curEl = probe?.focusedElement {
                return CFEqual(initEl, curEl)
            }
            return false
        }()

        let result: TargetVerificationResult
        if initial.isElementClassified {
            result = Self.evaluateClassifiedPreInsertTarget(ClassifiedPreInsertInput(
                samePID: samePID,
                hasProbe: probe != nil,
                probeIsSecure: probe?.isSecure ?? false,
                probeNoFocusedElement: probe?.noFocusedElement ?? false,
                probeIsClassified: probe?.isClassified ?? false,
                probeRole: probe?.role,
                probeSubrole: probe?.subrole,
                probeSupportsSelectedTextRange: probe?.supportsSelectedTextRange ?? false,
                probeValueIsSettable: probe?.valueIsSettable ?? false,
                probeHasEditableAncestor: probe?.hasEditableAncestor ?? false,
                probeIsEmbeddedTerminal: probe?.isEmbeddedTerminal ?? false,
                initialBundleIdentifier: initial.bundleIdentifier,
                initialElementRole: initial.elementRole,
                sameWindow: sameWindow,
                sameElement: sameElement
            ))
        } else {
            // Origin timed out or lacked role/subrole at key-down (`isElementClassified == false`).
            // Require unchanged PID + zero focus interactions + positive non-secure EDITABLE classification now
            // + matching retained element/window if present; otherwise DISCARD completely (zero paste/clipboard/History)!
            if samePID,
               focusInteractionDelta == 0,
               let probe,
               let curEl = probe.focusedElement,
               probe.isClassified,
               !probe.isSecure,
               (probe.isLikelyEditable || probe.hasEditableAncestor) {
                let elementMismatch = retained?.focusedElement.map { !CFEqual($0, curEl) } ?? false
                if elementMismatch || !sameWindow {
                    result = .unverifiedOriginDiscard
                } else {
                    result = .verified(isEmbeddedTerminal: probe.isEmbeddedTerminal)
                }
            } else {
                result = .unverifiedOriginDiscard
            }
        }

        if case .verified = result {
            return result
        }

        let resultTag: String
        switch result {
        case .verified: resultTag = "verified"
        case .secureBlocked: resultTag = "secureBlocked"
        case .focusChangedSafeForHistory: resultTag = "focusChanged"
        case .noTextFieldSafeToCopy: resultTag = "noTextField"
        case .unverifiedOriginDiscard: resultTag = "unverifiedDiscard"
        }
        DiagnosticLogger.shared.info("ax", "verify.non_insert", fields: [
            "app": initial.bundleIdentifier.isEmpty ? initial.appName : initial.bundleIdentifier,
            "result": resultTag,
            "initClassified": "\(initial.isElementClassified)",
            "initRole": initial.elementRole ?? "nil",
            "probeNil": "\(probe == nil)",
            "probeRole": probe?.role ?? "nil",
            "probeSubrole": probe?.subrole ?? "nil",
            "noFocus": "\(probe?.noFocusedElement ?? false)",
            "samePID": "\(samePID)",
            "sameWin": "\(sameWindow)",
            "sameEl": "\(sameElement)",
            "editable": "\(probe?.isLikelyEditable ?? false)",
            "editableAnc": "\(probe?.hasEditableAncestor ?? false)",
            "focusDelta": "\(focusInteractionDelta)"
        ])
        return result
    }

    /// Re-verifies right before pasting a Voice Quick-Edit rewrite that the focused element is still
    /// classified, non-secure (including ancestors & global secure input), and its highlighted selection
    /// still matches the exact text captured at key-down so we never read a password field or overwrite a changed passage.
    public func verifyPreInsertSelectionMatches(
        expectedSelectedText: String,
        target: TargetContext
    ) async -> Bool {
        let expectedTrimmed = expectedSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expectedTrimmed.isEmpty else { return false }

        let (secureInputActive, currentPID): (Bool, Int32) = await MainActor.run {
            (IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        }
        guard !secureInputActive, currentPID > 0, currentPID == target.appPID else { return false }

        let matched: Bool? = await withTimeout(milliseconds: 160) { [weak self] in
            guard let self else { return false }
            return await withCheckedContinuation { cont in
                self.axQueue.async {
                    guard AXIsProcessTrusted() else {
                        cont.resume(returning: false)
                        return
                    }
                    let appEl = AXUIElementCreateApplication(currentPID)
                    AXUIElementSetMessagingTimeout(appEl, 0.12)
                    let (focusedEl, _) = self.resolveFocusedElement(
                        appEl: appEl,
                        pid: currentPID,
                        bundleId: target.bundleIdentifier,
                        messagingTimeout: 0.12
                    )
                    guard let focusedEl else {
                        cont.resume(returning: false)
                        return
                    }
                    AXUIElementSetMessagingTimeout(focusedEl, 0.10)
                    let role = Self.axStringAttribute(focusedEl, kAXRoleAttribute as CFString)
                    let subrole = Self.axStringAttribute(focusedEl, kAXSubroleAttribute as CFString)
                    let roleDesc = Self.axStringAttribute(focusedEl, kAXRoleDescriptionAttribute as CFString)
                    // Fail closed if element is unclassified or secure (including parent ancestors) BEFORE reading selected text!
                    guard role != nil || subrole != nil else {
                        cont.resume(returning: false)
                        return
                    }
                    if Self.isSecureAXElement(role: role, subrole: subrole, roleDescription: roleDesc) {
                        cont.resume(returning: false)
                        return
                    }
                    if Self.inspectEditableAndSecureAncestors(focusedEl, maxDepth: 3, checkEditable: false).hasSecureAncestor {
                        cont.resume(returning: false)
                        return
                    }
                    guard let liveRaw = Self.axStringAttribute(focusedEl, kAXSelectedTextAttribute as CFString) else {
                        cont.resume(returning: false)
                        return
                    }
                    let liveTrimmed = liveRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    cont.resume(returning: liveTrimmed == expectedTrimmed)
                }
            }
        }
        return matched ?? false
    }

    public static func evaluateClassifiedPreInsertTarget(_ input: ClassifiedPreInsertInput) -> TargetVerificationResult {
        if input.probeIsSecure {
            return .secureBlocked(.secureTextField)
        }
        guard input.samePID, input.hasProbe else {
            return .focusChangedSafeForHistory
        }
        if input.probeNoFocusedElement {
            return .noTextFieldSafeToCopy
        }
        guard input.probeIsClassified else {
            return .focusChangedSafeForHistory
        }
        let isTerminal = input.probeIsEmbeddedTerminal || TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: input.initialBundleIdentifier)
        let isNonText = !input.probeHasEditableAncestor
            && !isTerminal
            && isDefinitelyNonTextControl(
                role: input.probeRole,
                subrole: input.probeSubrole,
                supportsSelectedTextRange: input.probeSupportsSelectedTextRange,
                valueIsSettable: input.probeValueIsSettable
            )
        if isNonText {
            return .noTextFieldSafeToCopy
        }
        if !input.sameWindow {
            return .focusChangedSafeForHistory
        }
        if input.sameElement {
            return .verified(isEmbeddedTerminal: input.probeIsEmbeddedTerminal)
        }
        // Origin was positively classified non-secure and we are still in the exact same app & window.
        // If focus is now on a verified non-secure editable text control (e.g., user clicked into the text box
        // just after pressing Fn, Electron AX finished waking up, or TipTap/React re-rendered the composer DOM),
        // proceed cleanly with insertion!
        let isEditableTarget = input.probeHasEditableAncestor
            || isTerminal
            || isEditableTextControlForClassifiedTarget(
                role: input.probeRole,
                subrole: input.probeSubrole,
                supportsSelectedTextRange: input.probeSupportsSelectedTextRange,
                valueIsSettable: input.probeValueIsSettable
            )
        if isEditableTarget {
            return .verified(isEmbeddedTerminal: input.probeIsEmbeddedTerminal)
        }
        return input.initialElementRole == "AXNone" ? .noTextFieldSafeToCopy : .focusChangedSafeForHistory
    }

    // MARK: AX Queue Operations

    private struct PreInsertProbe: @unchecked Sendable {
        let focusedElement: AXUIElement?
        let focusedWindow: AXUIElement?
        let role: String?
        let subrole: String?
        let noFocusedElement: Bool
        let isClassified: Bool
        let isSecure: Bool
        let isLikelyEditable: Bool
        let hasEditableAncestor: Bool
        let supportsSelectedTextRange: Bool
        let valueIsSettable: Bool
        let isEmbeddedTerminal: Bool
    }

    private func readAXSnapshotOnQueue(
        pid: Int32,
        bundleId: String,
        appName: String,
        token: UUID,
        deadline: ContinuousClock.Instant
    ) async -> TargetContext {
        await withCheckedContinuation { cont in
            axQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: TargetContext(appPID: pid, bundleIdentifier: bundleId, appName: appName, isElementClassified: false, isSelectedTextReadSkipped: true, focusToken: token))
                    return
                }
                guard pid > 0, AXIsProcessTrusted() else {
                    cont.resume(returning: TargetContext(appPID: pid, bundleIdentifier: bundleId, appName: appName, isElementClassified: false, isSelectedTextReadSkipped: true, focusToken: token))
                    return
                }

                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.18)

                let focusedWindow = Self.axElementAttribute(appEl, kAXFocusedWindowAttribute as CFString)
                let windowTitle = focusedWindow.flatMap { Self.axStringAttribute($0, kAXTitleAttribute as CFString) } ?? ""
                let (focusedEl, focusedErr) = self.resolveFocusedElement(
                    appEl: appEl,
                    pid: pid,
                    bundleId: bundleId,
                    messagingTimeout: 0.18
                )

                guard let focusedEl else {
                    self.lock.withLock {
                        if !self.releasedTokens.contains(token) {
                            self.retainedTokens[token] = RetainedFocus(appPID: pid, focusedElement: nil, focusedWindow: focusedWindow)
                        }
                    }
                    // When macOS affirmatively returns `.noValue` / `.attributeUnsupported` (e.g., Desktop, Finder,
                    // Spotify main window, or clicking outside a text input), there is NO focused UI element at all —
                    // NOT a password field and NOT an AX timeout! Classify as `"AXNone"` so we offer the 7s Copy pill.
                    let affirmativelyNoFocusedElement = (focusedErr == .noValue || focusedErr == .attributeUnsupported)
                    cont.resume(returning: TargetContext(
                        appPID: pid,
                        bundleIdentifier: bundleId,
                        appName: appName,
                        windowTitle: windowTitle,
                        elementRole: affirmativelyNoFocusedElement ? "AXNone" : nil,
                        isElementClassified: affirmativelyNoFocusedElement,
                        isSelectedTextReadSkipped: !affirmativelyNoFocusedElement,
                        focusToken: token
                    ))
                    return
                }

                AXUIElementSetMessagingTimeout(focusedEl, 0.18)
                let role = Self.axStringAttribute(focusedEl, kAXRoleAttribute as CFString)
                let subrole = Self.axStringAttribute(focusedEl, kAXSubroleAttribute as CFString)
                let roleDesc = Self.axStringAttribute(focusedEl, kAXRoleDescriptionAttribute as CFString)
                let desc = Self.axStringAttribute(focusedEl, kAXDescriptionAttribute as CFString)
                let title = Self.axStringAttribute(focusedEl, kAXTitleAttribute as CFString)
                let identifier = Self.axStringAttribute(focusedEl, kAXIdentifierAttribute as CFString)

                // Hard secure-field check (including parent ancestors, independent of role!) BEFORE reading any field text!
                var isSecure = Self.isSecureAXElement(role: role, subrole: subrole, roleDescription: roleDesc)
                if !isSecure {
                    let ancestor = Self.inspectEditableAndSecureAncestors(focusedEl, maxDepth: 3, checkEditable: false)
                    isSecure = ancestor.hasSecureAncestor
                }
                if isSecure {
                    cont.resume(returning: TargetContext(
                        appPID: pid,
                        bundleIdentifier: bundleId,
                        appName: appName,
                        windowTitle: windowTitle,
                        elementRole: role,
                        elementSubrole: subrole,
                        isElementClassified: true,
                        secureReason: .secureTextField,
                        focusToken: token
                    ))
                    return
                }

                // Fail closed when AXRole and AXSubrole both timed out / returned nil!
                guard role != nil || subrole != nil else {
                    self.lock.withLock {
                        if !self.releasedTokens.contains(token) {
                            self.retainedTokens[token] = RetainedFocus(appPID: pid, focusedElement: focusedEl, focusedWindow: focusedWindow)
                        }
                    }
                    cont.resume(returning: TargetContext(
                        appPID: pid,
                        bundleIdentifier: bundleId,
                        appName: appName,
                        windowTitle: windowTitle,
                        isElementClassified: false,
                        isSelectedTextReadSkipped: true,
                        focusToken: token
                    ))
                    return
                }

                let embeddedTerminal = TerminalSanitizer.isEmbeddedTerminal(
                    bundleIdentifier: bundleId,
                    roleDescription: roleDesc,
                    description: desc,
                    title: title,
                    identifier: identifier
                )

                // Deadline-aware caret text read: split fast `kAXSelectedTextAttribute` (>= 50 ms budget)
                // from slower surrounding range reads (>= 110 ms budget), and flag if selection read was skipped
                // so a Quick-Edit command can never blindly overwrite an unread selection!
                let remainingBeforeSelection = ContinuousClock.now.duration(to: deadline)
                let remainingBeforeSelectionMs = Double(remainingBeforeSelection.components.seconds) * 1000.0
                    + Double(remainingBeforeSelection.components.attoseconds) / 1e15
                let selected: String
                let isSelectedTruncated: Bool
                let isSelectedReadSkipped: Bool
                if remainingBeforeSelectionMs >= 50.0 {
                    AXUIElementSetMessagingTimeout(focusedEl, 0.04)
                    let sel = Self.readBoundedSelectedText(focusedEl)
                    selected = sel.selected
                    isSelectedTruncated = sel.isSelectedTruncated
                    isSelectedReadSkipped = sel.wasSkipped
                } else {
                    selected = ""
                    isSelectedTruncated = false
                    isSelectedReadSkipped = true
                }

                let remainingBeforeCaret = ContinuousClock.now.duration(to: deadline)
                let remainingBeforeCaretMs = Double(remainingBeforeCaret.components.seconds) * 1000.0
                    + Double(remainingBeforeCaret.components.attoseconds) / 1e15
                let prefix: String
                let suffix: String
                if remainingBeforeCaretMs >= 110.0 {
                    AXUIElementSetMessagingTimeout(focusedEl, 0.07)
                    let surrounding = Self.readBoundedSurroundingText(focusedEl)
                    prefix = surrounding.prefix
                    suffix = surrounding.suffix
                } else {
                    prefix = ""
                    suffix = ""
                }
                let identifiers = Self.extractContextIdentifiers(from: prefix + " " + suffix + " " + windowTitle)

                self.lock.withLock {
                    if !self.releasedTokens.contains(token) {
                        self.retainedTokens[token] = RetainedFocus(appPID: pid, focusedElement: focusedEl, focusedWindow: focusedWindow)
                    }
                }

                cont.resume(returning: TargetContext(
                    appPID: pid,
                    bundleIdentifier: bundleId,
                    appName: appName,
                    windowTitle: windowTitle,
                    elementRole: role,
                    elementSubrole: subrole,
                    isElementClassified: true,
                    isEmbeddedTerminal: embeddedTerminal,
                    secureReason: nil,
                    prefixAroundCaret: prefix,
                    suffixAroundCaret: suffix,
                    selectedText: selected,
                    isSelectedTextTruncated: isSelectedTruncated,
                    isSelectedTextReadSkipped: isSelectedReadSkipped,
                    extractedIdentifiers: identifiers,
                    focusToken: token
                ))
            }
        }
    }

    private func probePreInsertOnQueue(currentPID: Int32, initialBundleId: String) async -> PreInsertProbe {
        await withCheckedContinuation { cont in
            axQueue.async { [weak self] in
                guard let self, currentPID > 0, AXIsProcessTrusted() else {
                    cont.resume(returning: PreInsertProbe(
                        focusedElement: nil, focusedWindow: nil, role: nil, subrole: nil,
                        noFocusedElement: false, isClassified: false, isSecure: false,
                        isLikelyEditable: false, hasEditableAncestor: false, supportsSelectedTextRange: false,
                        valueIsSettable: false, isEmbeddedTerminal: false
                    ))
                    return
                }
                let appEl = AXUIElementCreateApplication(currentPID)
                AXUIElementSetMessagingTimeout(appEl, 0.25)
                let focusedWindow = Self.axElementAttribute(appEl, kAXFocusedWindowAttribute as CFString)
                let (focusedEl, focusedErr) = self.resolveFocusedElement(
                    appEl: appEl,
                    pid: currentPID,
                    bundleId: initialBundleId,
                    messagingTimeout: 0.25
                )
                guard let focusedEl else {
                    let affirmativelyNoFocus = (focusedErr == .noValue || focusedErr == .attributeUnsupported)
                    cont.resume(returning: PreInsertProbe(
                        focusedElement: nil, focusedWindow: focusedWindow,
                        role: affirmativelyNoFocus ? "AXNone" : nil, subrole: nil,
                        noFocusedElement: affirmativelyNoFocus, isClassified: affirmativelyNoFocus,
                        isSecure: false, isLikelyEditable: false, hasEditableAncestor: false,
                        supportsSelectedTextRange: false, valueIsSettable: false,
                        isEmbeddedTerminal: false
                    ))
                    return
                }
                AXUIElementSetMessagingTimeout(focusedEl, 0.25)
                let role = Self.axStringAttribute(focusedEl, kAXRoleAttribute as CFString)
                let subrole = Self.axStringAttribute(focusedEl, kAXSubroleAttribute as CFString)
                let roleDesc = Self.axStringAttribute(focusedEl, kAXRoleDescriptionAttribute as CFString)
                let desc = Self.axStringAttribute(focusedEl, kAXDescriptionAttribute as CFString)
                let title = Self.axStringAttribute(focusedEl, kAXTitleAttribute as CFString)
                let ident = Self.axStringAttribute(focusedEl, kAXIdentifierAttribute as CFString)

                let isClassified = (role != nil || subrole != nil)
                var secure = Self.isSecureAXElement(role: role, subrole: subrole, roleDescription: roleDesc)
                let supportsTextRange = Self.axAttributeSupported(focusedEl, kAXSelectedTextRangeAttribute as CFString)
                let valueSettable = Self.axAttributeSettable(focusedEl, kAXValueAttribute as CFString)
                let likelyEditable = Self.isLikelyEditableControl(
                    role: role,
                    subrole: subrole,
                    supportsSelectedTextRange: supportsTextRange,
                    valueIsSettable: valueSettable
                )
                var hasEditableAncestor = false
                if !secure {
                    let ancestor = Self.inspectEditableAndSecureAncestors(
                        focusedEl,
                        maxDepth: likelyEditable ? 3 : 4,
                        checkEditable: !likelyEditable
                    )
                    if ancestor.hasSecureAncestor {
                        secure = true
                    } else if !likelyEditable && subrole != "AXSearchField" {
                        hasEditableAncestor = ancestor.isEditableSelfOrAncestor
                    }
                }
                let embeddedTerminal = TerminalSanitizer.isEmbeddedTerminal(
                    bundleIdentifier: initialBundleId,
                    roleDescription: roleDesc,
                    description: desc,
                    title: title,
                    identifier: ident
                )
                cont.resume(returning: PreInsertProbe(
                    focusedElement: focusedEl,
                    focusedWindow: focusedWindow,
                    role: role,
                    subrole: subrole,
                    noFocusedElement: false,
                    isClassified: isClassified,
                    isSecure: secure,
                    isLikelyEditable: likelyEditable,
                    hasEditableAncestor: hasEditableAncestor,
                    supportsSelectedTextRange: supportsTextRange,
                    valueIsSettable: valueSettable,
                    isEmbeddedTerminal: embeddedTerminal
                ))
            }
        }
    }

    private func resolveFocusedElement(
        appEl: AXUIElement,
        pid: Int32,
        bundleId: String,
        messagingTimeout: Float
    ) -> (element: AXUIElement?, error: AXError) {
        let newlyEnabledKnownElectron = enableElectronManualAXIfNeeded(
            appEl: appEl,
            pid: pid,
            bundleId: bundleId,
            forceAnyApp: false
        )
        var (focusedEl, focusedErr) = Self.axElementAttributeWithStatus(appEl, kAXFocusedUIElementAttribute as CFString)

        if focusedEl == nil, (focusedErr == .noValue || focusedErr == .attributeUnsupported) {
            if newlyEnabledKnownElectron {
                // Known Electron/Chromium app just enabled AXManualAccessibility; wait briefly for async renderer AX tree build
                Thread.sleep(forTimeInterval: 0.045)
                (focusedEl, focusedErr) = Self.axElementAttributeWithStatus(appEl, kAXFocusedUIElementAttribute as CFString)
            } else if enableElectronManualAXIfNeeded(appEl: appEl, pid: pid, bundleId: bundleId, forceAnyApp: true) {
                // Unlisted Electron/Chromium app accepted AXManualAccessibility; wait briefly and retry once
                Thread.sleep(forTimeInterval: 0.045)
                (focusedEl, focusedErr) = Self.axElementAttributeWithStatus(appEl, kAXFocusedUIElementAttribute as CFString)
            }
        }

        if focusedEl == nil {
            // Fallback: system-wide focused element, accepted ONLY when its owning PID strictly matches `pid`
            let sysWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sysWide, messagingTimeout)
            let (sysEl, sysErr) = Self.axElementAttributeWithStatus(sysWide, kAXFocusedUIElementAttribute as CFString)
            if let sysEl {
                var sysPID: pid_t = 0
                if AXUIElementGetPid(sysEl, &sysPID) == .success, sysPID == pid {
                    return (sysEl, .success)
                }
            } else if focusedErr != .noValue && focusedErr != .attributeUnsupported {
                focusedErr = sysErr
            }
        }

        return (focusedEl, focusedErr)
    }

    @discardableResult
    private func enableElectronManualAXIfNeeded(
        appEl: AXUIElement,
        pid: Int32,
        bundleId: String,
        forceAnyApp: Bool
    ) -> Bool {
        guard pid > 0 else { return false }
        if !forceAnyApp {
            let lower = bundleId.lowercased()
            guard Self.electronBundlePrefixes.contains(where: { lower.hasPrefix($0) }) else { return false }
        }
        let already = lock.withLock { manualAXConfiguredPIDs.contains(pid) }
        guard !already else { return false }
        let err = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // Cache only terminal outcomes (.success / .attributeUnsupported) so transient launch-time .cannotComplete retries cleanly!
        if err == .success || err == .attributeUnsupported {
            lock.withLock {
                if manualAXConfiguredPIDs.count > 256 {
                    manualAXConfiguredPIDs.removeAll(keepingCapacity: true)
                }
                _ = manualAXConfiguredPIDs.insert(pid)
            }
        }
        return err == .success
    }

    /// Inspects `AXEditable` on `element` and walks up to `maxDepth` `kAXParentAttribute` ancestors.
    /// Catches inner `AXStaticText`/`AXGroup` children inside rich-text `contenteditable` editors
    /// while blocking any child inside a secure/password ancestor.
    private static func inspectEditableAndSecureAncestors(
        _ element: AXUIElement,
        maxDepth: Int = 4,
        checkEditable: Bool = true
    ) -> (isEditableSelfOrAncestor: Bool, hasSecureAncestor: Bool) {
        var editable = checkEditable && (axBoolAttribute(element, "AXEditable" as CFString) == true)
        var current = element
        for _ in 0..<maxDepth {
            guard let parent = axElementAttribute(current, kAXParentAttribute as CFString) else {
                break
            }
            AXUIElementSetMessagingTimeout(parent, 0.06)
            let pRole = axStringAttribute(parent, kAXRoleAttribute as CFString)
            let pSubrole = axStringAttribute(parent, kAXSubroleAttribute as CFString)
            let pRoleDesc = axStringAttribute(parent, kAXRoleDescriptionAttribute as CFString)
            if isSecureAXElement(role: pRole, subrole: pSubrole, roleDescription: pRoleDesc) {
                return (false, true)
            }
            if checkEditable && !editable {
                if axBoolAttribute(parent, "AXEditable" as CFString) == true {
                    editable = true
                } else if pRole == "AXTextArea" || pRole == "AXComboBox" || (pRole == "AXTextField" && pSubrole != "AXSearchField") {
                    editable = true
                } else if (pRole == "AXWebArea" || pRole == "AXGroup"),
                          axAttributeSettable(parent, kAXValueAttribute as CFString) {
                    editable = true
                }
            }
            if pRole == "AXWindow" || pRole == "AXApplication" {
                break
            }
            current = parent
        }
        return (editable, false)
    }

    // MARK: AX Helpers & Secure Input Attribution

    /// Editable-control check for classified origins (allows standard text inputs including search fields
    /// once both origin and pre-insert target have been verified non-secure in the same app & window).
    public static func isEditableTextControlForClassifiedTarget(
        role: String?,
        subrole: String?,
        supportsSelectedTextRange: Bool,
        valueIsSettable: Bool
    ) -> Bool {
        switch role {
        case "AXTextField", "AXTextArea", "AXComboBox":
            return true
        case "AXWebArea", "AXGroup":
            return valueIsSettable || supportsSelectedTextRange
        default:
            return valueIsSettable
        }
    }

    /// Positive editable-control check for unverified-origin recovery: excludes `AXStaticText`, `AXWindow`,
    /// `AXButton`, `AXImage`, `AXSearchField`, and non-editable web/group containers!
    public static func isLikelyEditableControl(
        role: String?,
        subrole: String?,
        supportsSelectedTextRange: Bool,
        valueIsSettable: Bool
    ) -> Bool {
        if subrole == "AXSearchField" { return false }
        switch role {
        case "AXTextField", "AXTextArea", "AXComboBox":
            return true
        case "AXWebArea", "AXGroup":
            return valueIsSettable || supportsSelectedTextRange
        default:
            return valueIsSettable
        }
    }

    public static func isDefinitelyNonTextControl(
        role: String?,
        subrole: String?,
        supportsSelectedTextRange: Bool,
        valueIsSettable: Bool
    ) -> Bool {
        if valueIsSettable || supportsSelectedTextRange { return false }
        guard let role else { return false }
        switch role {
        case "AXNone", "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
             "AXSlider", "AXImage", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem",
             "AXWindow", "AXScrollArea", "AXStaticText", "AXLink", "AXTabGroup",
             "AXRadioGroup", "AXDisclosureTriangle", "AXIncrementor":
            return true
        default:
            return false
        }
    }

    public static func isSecureAXElement(role: String?, subrole: String?, roleDescription: String?) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        if let sr = subrole?.lowercased(), sr.contains("secure") || sr.contains("password") {
            return true
        }
        if let rd = roleDescription?.lowercased(), rd.contains("secure text") || rd.contains("password") {
            return true
        }
        return false
    }

    private static let maxSelectedTextChars = 4_000

    private static func readBoundedSelectedText(_ element: AXUIElement) -> (selected: String, isSelectedTruncated: Bool, wasSkipped: Bool) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &ref)
        switch err {
        case .success:
            let rawSelected = (ref as? String) ?? ""
            let isSelectedTruncated = rawSelected.count > maxSelectedTextChars
            let selected = isSelectedTruncated ? String(rawSelected.prefix(maxSelectedTextChars)) : rawSelected
            return (selected, isSelectedTruncated, false)
        case .noValue, .attributeUnsupported:
            return ("", false, false)
        default:
            // Preserve unknown state on AX timeouts (`.cannotComplete`) or IPC failures so Quick-Edit never blindly overwrites!
            return ("", false, true)
        }
    }

    private static func readBoundedSurroundingText(_ element: AXUIElement) -> (prefix: String, suffix: String) {
        // Prefer parameterized range read (avoids pulling multi-megabyte document values)
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange), cfRange.location >= 0 {
                let preStart = max(0, cfRange.location - 300)
                let preLen = cfRange.location - preStart
                var prefix = ""
                if preLen > 0 {
                    var preRange = CFRange(location: preStart, length: preLen)
                    if let axPre = AXValueCreate(.cfRange, &preRange) {
                        prefix = axParameterizedString(element, kAXStringForRangeParameterizedAttribute as CFString, param: axPre) ?? ""
                    }
                }

                let sufStart = cfRange.location + max(0, cfRange.length)
                var suffix = ""
                var sufRange = CFRange(location: sufStart, length: 100)
                if let axSuf = AXValueCreate(.cfRange, &sufRange) {
                    suffix = axParameterizedString(element, kAXStringForRangeParameterizedAttribute as CFString, param: axSuf) ?? ""
                }

                if !prefix.isEmpty || !suffix.isEmpty {
                    return (prefix, suffix)
                }
            }
        }

        // Small-field fallback when parameterized range is unsupported (bounded to <= 4096 chars via kAXNumberOfCharactersAttribute)
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let num = countRef as? NSNumber, num.intValue <= 4096,
           let full = axStringAttribute(element, kAXValueAttribute as CFString) {
            return (String(full.suffix(300)), "")
        }
        return ("", "")
    }

    /// Extracts ONLY genuine technical/brand identifiers (`camelCase`, internal-cap `PascalCase` like `GitHub`/`SwiftPM`,
    /// `snake_case`, or uppercase+digit codes like `M5`/`UTF8`) — NEVER ordinary capitalized prose or window-title words
    /// like `The`, `Please`, `Notes`, `General`, or `Update`!
    public static func extractContextIdentifiers(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let pattern = #"\b(?:[a-z][a-z0-9]*[A-Z][A-Za-z0-9]*|[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*|[A-Za-z][A-Za-z0-9]*_[A-Za-z0-9_]+|[A-Z]+[0-9]+[A-Za-z0-9]*)\b"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = rx.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [String] = []
        for m in matches {
            let tok = ns.substring(with: m.range)
            if tok.count >= 2 && tok.count <= 48 && CleanupPipeline.isGenuineTechnicalIdentifier(tok) && !seen.contains(tok) {
                seen.insert(tok)
                out.append(tok)
                if out.count >= 30 { break }
            }
        }
        return out
    }

    /// Looks up which process holds global macOS Secure Keyboard Entry via IORegistry `IOConsoleUsers` (`kCGSSessionSecureInputPID`).
    public static func lookupSecureInputHolder() -> (appName: String?, pid: Int32?) {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return (nil, nil) }
        defer { IOObjectRelease(root) }

        guard let prop = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let users = prop as? [[String: Any]] else {
            return (nil, nil)
        }
        for user in users {
            if let pidNum = user["kCGSSessionSecureInputPID"] as? NSNumber {
                let pid = pidNum.int32Value
                if pid > 0 {
                    let name = NSRunningApplication(processIdentifier: pid)?.localizedName
                    return (name, pid)
                }
            }
        }
        return (nil, nil)
    }

    private static func axElementAttribute(_ element: AXUIElement, _ attr: CFString) -> AXUIElement? {
        axElementAttributeWithStatus(element, attr).element
    }

    private static func axElementAttributeWithStatus(_ element: AXUIElement, _ attr: CFString) -> (element: AXUIElement?, error: AXError) {
        var val: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &val)
        guard err == .success, let val, CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return (nil, err)
        }
        return ((val as! AXUIElement), .success)
    }

    private static func axStringAttribute(_ element: AXUIElement, _ attr: CFString) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &val) == .success else { return nil }
        return val as? String
    }

    private static func axBoolAttribute(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &val) == .success else { return nil }
        if let num = val as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func axAttributeSupported(_ element: AXUIElement, _ attr: CFString) -> Bool {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attr, &val) == .success
    }

    private static func axAttributeSettable(_ element: AXUIElement, _ attr: CFString) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attr, &settable) == .success && settable.boolValue
    }

    private static func axParameterizedString(_ element: AXUIElement, _ attr: CFString, param: CFTypeRef) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, attr, param, &val) == .success else { return nil }
        return val as? String
    }

    /// Genuine non-blocking wall-clock timeout: returns `nil` immediately at `milliseconds`
    /// even if a blocked AX IPC call on `axQueue` takes longer to unwind.
    private func withTimeout<T: Sendable>(
        milliseconds: Int,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let box = AXTimeoutResumeBox<T>(cont)
            let work = Task.detached(priority: .userInitiated) {
                let value = await operation()
                box.resumeOnce(with: value)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .milliseconds(milliseconds)
            ) {
                work.cancel()
                box.resumeOnce(with: nil)
            }
        }
    }
}

private final class AXTimeoutResumeBox<V: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<V?, Never>?
    init(_ cont: CheckedContinuation<V?, Never>) { self.cont = cont }
    func resumeOnce(with value: V?) {
        let c = lock.withLock { () -> CheckedContinuation<V?, Never>? in
            let existing = cont
            cont = nil
            return existing
        }
        c?.resume(returning: value)
    }
}

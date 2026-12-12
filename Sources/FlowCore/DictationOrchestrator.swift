import Foundation

public struct OrchestratorEventCallbacks: Sendable {
    public var onPhaseChanged: @Sendable (DictationPhase) -> Void
    public var onAudioLevel: @Sendable (Float) -> Void
    public var onHistoryEntryAdded: @Sendable (HistoryEntry) -> Void
    public var onMicStartupMeasured: @Sendable (Double) -> Void
    public var onHotkeyShouldReset: @Sendable () -> Void
    public var onCaptureStopped: @Sendable () -> Void
    public var onLivePreviewUpdated: @Sendable (String) -> Void

    public init(
        onPhaseChanged: @escaping @Sendable (DictationPhase) -> Void = { _ in },
        onAudioLevel: @escaping @Sendable (Float) -> Void = { _ in },
        onHistoryEntryAdded: @escaping @Sendable (HistoryEntry) -> Void = { _ in },
        onMicStartupMeasured: @escaping @Sendable (Double) -> Void = { _ in },
        onHotkeyShouldReset: @escaping @Sendable () -> Void = {},
        onCaptureStopped: @escaping @Sendable () -> Void = {},
        onLivePreviewUpdated: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.onPhaseChanged = onPhaseChanged
        self.onAudioLevel = onAudioLevel
        self.onHistoryEntryAdded = onHistoryEntryAdded
        self.onMicStartupMeasured = onMicStartupMeasured
        self.onHotkeyShouldReset = onHotkeyShouldReset
        self.onCaptureStopped = onCaptureStopped
        self.onLivePreviewUpdated = onLivePreviewUpdated
    }
}

/// Strictly ordered, lock-protected sample accumulator so `onSamples` never spawns unordered unstructured Tasks
/// and `stopCapture()` drains every single sample synchronously in exact arrival order.
private final class OrderedAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var activeSessionID: UUID?
    private var samples: [Float] = []

    func reset(for sessionID: UUID?) {
        lock.withLock {
            activeSessionID = sessionID
            samples.removeAll(keepingCapacity: true)
        }
    }

    /// Appends samples synchronously if `sessionID` still owns the buffer; returns total buffered count.
    @discardableResult
    func append(_ chunk: [Float], for sessionID: UUID) -> Int {
        guard !chunk.isEmpty else { return 0 }
        return lock.withLock {
            guard activeSessionID == sessionID else { return 0 }
            samples.append(contentsOf: chunk)
            return samples.count
        }
    }

    func takePrefixIfSplit(for sessionID: UUID) -> [Float]? {
        lock.withLock {
            guard activeSessionID == sessionID else { return nil }
            guard let splitIdx = VoiceActivityDetector.findHandsFreeSplitPoint(samples: samples) else {
                return nil
            }
            let prefix = Array(samples[..<splitIdx])
            samples.removeFirst(splitIdx)
            return prefix
        }
    }

    func sampleCount(for sessionID: UUID) -> Int {
        lock.withLock {
            guard activeSessionID == sessionID else { return 0 }
            return samples.count
        }
    }

    func snapshotTail(for sessionID: UUID, maxSamples: Int) -> (samples: [Float], totalCount: Int)? {
        lock.withLock {
            guard activeSessionID == sessionID, !samples.isEmpty else { return nil }
            let count = samples.count
            if count <= maxSamples {
                return (samples, count)
            }
            return (Array(samples.suffix(maxSamples)), count)
        }
    }

    func drain(for sessionID: UUID) -> [Float] {
        lock.withLock {
            guard activeSessionID == sessionID else { return [] }
            let out = samples
            samples.removeAll(keepingCapacity: false)
            activeSessionID = nil
            return out
        }
    }
}

/// Cancellation-aware one-shot delivery barrier so back-to-back dictations run STT/cleanup
/// concurrently yet always verify focus & paste in exact key-release order without clobbering each other.
private final class DeliverySignal: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var isDone: Bool {
        lock.withLock { done }
    }

    func signal() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !done else { return [] }
            done = true
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for cont in toResume {
            cont.resume()
        }
    }

    func wait() async {
        if lock.withLock({ done }) { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let immediate = lock.withLock { () -> Bool in
                    if done || Task.isCancelled { return true }
                    waiters[waiterID] = cont
                    return false
                }
                if immediate {
                    cont.resume()
                }
            }
        } onCancel: {
            let cont = self.lock.withLock { self.waiters.removeValue(forKey: waiterID) }
            cont?.resume()
        }
    }
}

/// Core dictation session orchestrator with strict session-ID ownership across every `await`,
/// post-cleanup pre-insert verification, ordered audio draining, and zero stuck-mic races.
public actor DictationOrchestrator {
    private let speechEngine: any SpeechEngine
    private let cleanupClient: (any CleanupLLMClient)?
    private let localTagger: (any LocalTaggerCleaner)?
    private let audioSource: any AudioInputSource
    private let contextReader: any ContextReader
    private let textInserter: any TextInserter
    private let mediaController: (any MediaPlaybackControlling)?
    private let historyStore: HistoryStore?
    private let callbacks: OrchestratorEventCallbacks
    private let focusCounterProvider: (@Sendable () -> Int)?
    private let audioBuffer = OrderedAudioBuffer()

    private var settings: DictationSettings
    private var dictionary: [DictionaryEntry]
    private var snippets: [SnippetEntry]

    private typealias SegmentAudio = (index: Int, clip: VoiceActivityDetector.SpeechClip)

    private struct PendingCanceledRecovery: Sendable {
        let id: UUID
        let ctx: TargetContext
        let startFocusCounter: Int
        let capturedSettings: DictationSettings
        let capturedDict: [DictionaryEntry]
        let capturedSnippets: [SnippetEntry]
        let priorSegments: [(index: Int, text: String, durationMs: Double)]
        let retrySegments: [SegmentAudio]
        let trimmedTail: VoiceActivityDetector.SpeechClip
    }

    private var sessionID: UUID?
    private var activeSegmentRequestID: String?
    private var activeFinalizationIDs = Set<UUID>()
    private var activeFinalizationOrder: [UUID] = []
    private var activeFinalizationRequests: [UUID: String] = [:]
    private var activeFinalizationSnapshots: [UUID: PendingCanceledRecovery] = [:]
    private var activeFinalizationSignals: [UUID: DeliverySignal] = [:]
    private var lastDeliverySignal: DeliverySignal?
    private var pendingRecovery: PendingCanceledRecovery?
    private var recoveryExpiryTask: Task<Void, Never>?
    private var initialContext: TargetContext?
    private var startFocusCounter: Int = 0
    private var sessionMicStartupMs: Double = 0
    private var isHandsFree: Bool = false
    private var nextSegmentIndex: Int = 0
    private var completedSegments: [(index: Int, text: String, durationMs: Double)] = []
    private var pendingSegments: [SegmentAudio] = []
    private var segmentTask: Task<Void, Never>?
    private var livePreviewTask: Task<Void, Never>?
    private var activePreviewRequestID: String?
    private var lastLivePreviewTailRaw: String = ""
    private var lastSavedText: String?

    public static let cancelRecoveryWindowSeconds: Double = 7.0

    public init(
        speechEngine: any SpeechEngine,
        cleanupClient: (any CleanupLLMClient)? = nil,
        localTagger: (any LocalTaggerCleaner)? = nil,
        audioSource: any AudioInputSource,
        contextReader: any ContextReader,
        textInserter: any TextInserter,
        mediaController: (any MediaPlaybackControlling)? = nil,
        historyStore: HistoryStore? = nil,
        settings: DictationSettings = DictationSettings(),
        dictionary: [DictionaryEntry] = [],
        snippets: [SnippetEntry] = [],
        callbacks: OrchestratorEventCallbacks = OrchestratorEventCallbacks(),
        focusCounterProvider: (@Sendable () -> Int)? = nil
    ) {
        self.speechEngine = speechEngine
        self.cleanupClient = cleanupClient
        self.localTagger = localTagger
        self.audioSource = audioSource
        self.contextReader = contextReader
        self.textInserter = textInserter
        self.mediaController = mediaController
        self.historyStore = historyStore
        self.settings = settings
        self.dictionary = dictionary
        self.snippets = snippets
        self.callbacks = callbacks
        self.focusCounterProvider = focusCounterProvider

        // Load the small system sound library off the first dictation's path.
        Task.detached(priority: .utility) { VoiceActivityDetector.warmAlertProfiles() }
    }

    public func updateConfiguration(
        settings: DictationSettings,
        dictionary: [DictionaryEntry],
        snippets: [SnippetEntry]
    ) {
        self.settings = settings
        self.dictionary = dictionary
        self.snippets = snippets
        // If user taught a Dictionary word mid-dictation, refresh live preview immediately!
        if let sid = sessionID, settings.showLivePreviewInPill {
            emitFormattedLivePreview(for: sid)
        }
    }

    public func lastDictatedText() -> String? {
        lastSavedText
    }

    /// Clears the in-memory cached last dictation (called when user clears History so deleted text cannot be re-pasted).
    public func clearLastSavedText() {
        lastSavedText = nil
    }

    /// Updates the in-memory cached last dictation when a History row is deleted, keeping an unrelated latest row intact.
    public func syncLastSavedText(deletedText: String, nextMostRecentText: String?) {
        if lastSavedText == deletedText {
            lastSavedText = (nextMostRecentText?.isEmpty == false) ? nextMostRecentText : nil
        }
    }

    public func copyLastDictation() async {
        guard let text = lastSavedText, !text.isEmpty else { return }
        await textInserter.copyToClipboard(text)
    }

    private func prepareDelivery(
        to ctx: TargetContext,
        willPaste: Bool,
        focusDelta: () -> Int
    ) async -> (TargetVerificationResult, PreparedInsertion?) {
        var verification = await contextReader.verifyPreInsertTarget(initial: ctx, focusInteractionDelta: focusDelta())
        guard willPaste, case .verified = verification else { return (verification, nil) }

        // A clipboard owner can stall while preparing a format. Refresh focus and secure-field
        // checks after that delay, before Quick-Edit checks the selection or we release the token.
        let start = ContinuousClock.now
        let paste = await textInserter.prepareInsertion(for: ctx)
        if start.duration(to: .now) > .milliseconds(80) {
            verification = await contextReader.verifyPreInsertTarget(initial: ctx, focusInteractionDelta: focusDelta())
        }
        return (verification, paste)
    }

    /// Re-pastes the latest dictation into the currently focused field (strictly honoring full target verification,
    /// secure-field exclusion, and terminal single-line sanitization while preserving the user's clipboard).
    @discardableResult
    public func repasteLastDictation(fallbackText: String? = nil) async -> Bool {
        let candidate = (lastSavedText?.isEmpty == false ? lastSavedText : nil)
            ?? (fallbackText?.isEmpty == false ? fallbackText : nil)
        guard let rawText = candidate, !rawText.isEmpty else {
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "No recent dictation to paste", canCopy: false, isWarning: false))
            }
            return false
        }

        let initialFocusCounter = focusCounterProvider?() ?? 0
        let ctx = await contextReader.captureKeyDownContext()
        defer {
            Task { await contextReader.releaseToken(ctx.focusToken) }
        }
        if let secureReason = ctx.secureReason {
            DiagnosticLogger.shared.info("privacy", "repaste.blocked.secure", fields: ["app": ctx.bundleIdentifier])
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: secureReason.userMessage, canCopy: false, isWarning: true))
            }
            return false
        }

        // Reuse full pre-insert target verification so an AX timeout or non-text control never receives blind Cmd+V!
        let (verification, paste) = await prepareDelivery(to: ctx, willPaste: true) {
            max(0, (focusCounterProvider?() ?? 0) - initialFocusCounter)
        }
        let effectiveIsEmbeddedTerminal: Bool
        switch verification {
        case .verified(let embedded):
            effectiveIsEmbeddedTerminal = embedded || ctx.isEmbeddedTerminal
        case .secureBlocked(let reason):
            DiagnosticLogger.shared.info("privacy", "repaste.blocked.secure", fields: ["app": ctx.bundleIdentifier])
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: reason.userMessage, canCopy: false, isWarning: true))
            }
            return false
        case .noTextFieldSafeToCopy:
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "No active text field", canCopy: true, isWarning: false))
            }
            return false
        case .focusChangedSafeForHistory:
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "Window changed", canCopy: true, isWarning: false))
            }
            return false
        case .unverifiedOriginDiscard:
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "Click in a text box and try again.", canCopy: false, isWarning: true))
            }
            return false
        }

        var textToPaste = rawText
        let effectiveProfile: StyleProfileKind = (effectiveIsEmbeddedTerminal || TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: ctx.bundleIdentifier))
            ? .terminal
            : settings.resolvedProfile(for: ctx)
        if effectiveProfile == .terminal {
            textToPaste = TerminalSanitizer.sanitize(
                textToPaste,
                allowMultiline: settings.allowMultilineTerminalPaste
            )
        }

        guard let paste else { return false }
        let outcome = await paste(textToPaste)
        switch outcome {
        case .inserted:
            DiagnosticLogger.shared.info("dictation", "repaste.complete", fields: [
                "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier,
                "chars": "\(textToPaste.count)"
            ])
            return true
        case .secureInputBlocked:
            DiagnosticLogger.shared.info("privacy", "repaste.blocked.secure", fields: ["app": ctx.bundleIdentifier])
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "Another app is blocking typing right now", canCopy: false, isWarning: true))
            }
            return false
        case .pasteNotAcceptedSavedToHistory:
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "Couldn't confirm paste", canCopy: true, isWarning: true))
            }
            return false
        case .largeClipboardPreservedSavedToHistory:
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: "Not pasted, to protect your clipboard", canCopy: true, isWarning: false))
            }
            return false
        case .failed(let msg):
            if sessionID == nil && activeFinalizationIDs.isEmpty {
                callbacks.onPhaseChanged(.notice(message: msg, canCopy: true, isWarning: true))
            }
            return false
        }
    }

    // MARK: Session Lifecycle

    public func beginCapture(handsFree: Bool, currentFocusCounter: Int) async {
        // Any new dictation immediately clears a stale 7-second cancel recovery snapshot.
        await clearPendingRecovery(emitIdle: false)

        // Cancel ONLY any prior active microphone capture (NEVER cancel or discard an already-released
        // dictation that is currently finishing transcription/cleanup/paste in `activeFinalizationIDs`!).
        let priorSegReq = activeSegmentRequestID
        let priorPreviewReq = activePreviewRequestID
        segmentTask?.cancel()
        segmentTask = nil
        livePreviewTask?.cancel()
        livePreviewTask = nil
        activePreviewRequestID = nil
        lastLivePreviewTailRaw = ""
        callbacks.onLivePreviewUpdated("")
        if let prevToken = initialContext?.focusToken {
            await releaseTokenIfUnowned(prevToken)
        }

        let sid = UUID()
        self.sessionID = sid
        self.activeSegmentRequestID = nil
        self.isHandsFree = handsFree
        self.startFocusCounter = currentFocusCounter
        self.sessionMicStartupMs = 0
        self.nextSegmentIndex = 0
        self.completedSegments = []
        self.pendingSegments = []
        self.initialContext = nil
        self.audioBuffer.reset(for: sid)

        if let priorSegReq {
            await speechEngine.cancel(requestId: priorSegReq)
        }
        if let priorPreviewReq {
            await speechEngine.cancel(requestId: priorPreviewReq)
        }

        let capturedSettings = self.settings
        let engine = self.speechEngine
        let cleaner = self.cleanupClient
        let tagger = self.localTagger
        let ctxReader = self.contextReader
        let buf = self.audioBuffer
        let levelCB = self.callbacks.onAudioLevel

        // Start key-down AX focus capture & model warming immediately so they overlap with optional media pause,
        // while keeping `pauseIfPlaying()` strictly BEFORE the start chime and mic open (protects AirPods 48 kHz upgrade!).
        async let ctxTask = ctxReader.captureKeyDownContext()
        Task.detached(priority: .userInitiated) {
            try? await engine.warm(mode: capturedSettings.speechEngine, language: capturedSettings.language)
            if capturedSettings.enableStageBLocalPolish {
                if let tagger {
                    await tagger.prewarm()
                }
                if capturedSettings.rewriteBackend == .cloud, let cleaner {
                    await cleaner.prewarm()
                }
            }
        }

        // Optionally pause playing media BEFORE the start chime plays so CoreAudio playback detection
        // never sees our own chime and AirPods output becomes idle for 48 kHz High Stereo.
        if capturedSettings.autoPauseMediaWhileDictating, let mediaController {
            await mediaController.pauseIfPlaying()
            guard sessionID == sid else {
                await mediaController.resumeIfPaused()
                let staleCtx = await ctxTask
                await contextReader.releaseToken(staleCtx.focusToken)
                return
            }
        }

        // Show the listening pill IMMEDIATELY on key-down (<10 ms) so Fn / Option feels instantaneous
        // while mic startup and AX context check finish in parallel (if a password field is detected
        // milliseconds later, the pill immediately switches to the secure-field notice with zero capture!).
        DiagnosticLogger.shared.info("dictation", "capture.start", fields: [
            "handsFree": "\(handsFree)",
            "engine": capturedSettings.speechEngine.rawValue
        ])
        callbacks.onPhaseChanged(.listening(handsFree: handsFree))

        do {
            let startupMs = try await audioSource.startCapture(
                onSamples: { [weak self] chunk in
                    // Synchronous ordered append (zero unordered Task fan-out!)
                    let total = buf.append(chunk, for: sid)
                    // Check for a pause every 100 ms at most, including on the
                    // built-in mic which delivers five callbacks in that time.
                    if total >= 320_000, total / 1_600 > (total - chunk.count) / 1_600 {
                        Task { await self?.maybeStartHandsFreeSegment(for: sid) }
                    }
                },
                onLevel: { level in
                    levelCB(level)
                }
            )
            // If aborted or superseded while `startCapture` was starting, stop the mic immediately!
            guard sessionID == sid else {
                await audioSource.abortCapture()
                let staleCtx = await ctxTask
                await contextReader.releaseToken(staleCtx.focusToken)
                return
            }
            self.sessionMicStartupMs = startupMs
            callbacks.onMicStartupMeasured(startupMs)
        } catch {
            if sessionID == sid {
                DiagnosticLogger.shared.error("audio", "mic.start.failed", fields: ["error": error.localizedDescription])
                sessionID = nil
                audioBuffer.reset(for: nil)
                await mediaController?.resumeIfPaused()
                callbacks.onHotkeyShouldReset()
                let message = (error as? AudioInputError)?.errorDescription ?? "Can't reach the microphone"
                callbacks.onPhaseChanged(.notice(message: message, canCopy: false, isWarning: true))
            }
            let staleCtx = await ctxTask
            await contextReader.releaseToken(staleCtx.focusToken)
            return
        }

        let ctx = await ctxTask
        guard sessionID == sid else {
            // Aborted or superseded while `ctxTask` was in flight: MUST stop the running mic!
            await audioSource.abortCapture()
            await contextReader.releaseToken(ctx.focusToken)
            return
        }

        // Airtight key-down secure-input check: abort mic AND reset hotkey FSM immediately!
        if let secureReason = ctx.secureReason {
            DiagnosticLogger.shared.info("privacy", "capture.blocked.secure", fields: ["app": ctx.bundleIdentifier])
            self.sessionID = nil
            self.audioBuffer.reset(for: nil)
            await audioSource.abortCapture()
            await mediaController?.resumeIfPaused()
            await contextReader.releaseToken(ctx.focusToken)
            callbacks.onHotkeyShouldReset()
            callbacks.onPhaseChanged(.notice(message: secureReason.userMessage, canCopy: false, isWarning: true))
            return
        }

        self.initialContext = ctx
        // If text is highlighted and Voice Quick-Edit is enabled, warm the local rewrite model
        // asynchronously while the user speaks their edit command!
        if capturedSettings.enableVoiceQuickEdit,
           !ctx.isEmbeddedTerminal,
           ctx.selectedText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 4,
           let cleaner {
            Task.detached(priority: .userInitiated) {
                await cleaner.prewarm()
            }
        }
        // Use current `self.isHandsFree` (in case `promoteToHandsFree()` fired while `ctxTask` awaited!)
        callbacks.onPhaseChanged(.listening(handsFree: self.isHandsFree))
        if capturedSettings.showLivePreviewInPill && capturedSettings.speechEngine != .whisperFallback {
            startLivePreviewLoop(for: sid)
        }
    }

    public func promoteToHandsFree() {
        guard sessionID != nil else { return }
        isHandsFree = true
        callbacks.onPhaseChanged(.listening(handsFree: true))
    }

    public func abortCapture(reason: String) async {
        DiagnosticLogger.shared.info("dictation", "capture.abort", fields: ["reason": reason])
        // Scope hotkey aborts cleanly:
        // - While an active mic capture exists (`hadActiveCapture`), Esc / pill-cancel / chord aborts cancel ONLY the
        //   active capture so an already-released prior dictation finishing transcription is NEVER collateral damage!
        // - When NO mic capture is active (e.g. clicking Cancel on the pill during Transcribing/Rewriting),
        //   `pill-cancel` / `escape` cancels the active finalization and offers 7-second Undo/Copy!
        // - `system-sleep` always cancels everything.
        let hadActiveCapture = (sessionID != nil)
        let isUserCancel = (reason == "escape" || reason == "pill-cancel")
        let isChordAbort = (reason == "key-chord" || reason == "modifier-chord" || reason == "mouse-chord")

        var savedFinSnapshot: PendingCanceledRecovery?
        var reqsToCancel: [String] = []
        var signalsToRelease: [DeliverySignal] = []

        if reason == "system-sleep" {
            // System sleep always cancels all in-flight work cleanly.
            reqsToCancel = Array(activeFinalizationRequests.values)
            signalsToRelease = Array(activeFinalizationSignals.values)
            activeFinalizationIDs.removeAll()
            activeFinalizationOrder.removeAll()
            activeFinalizationRequests.removeAll()
            activeFinalizationSnapshots.removeAll()
            activeFinalizationSignals.removeAll()
            lastDeliverySignal = nil
        } else if isUserCancel && !hadActiveCapture, let targetFinID = activeFinalizationOrder.last {
            // Pill Cancel during Transcribing/Polishing cancels ONLY the displayed latest dictation
            // so an earlier overlapping dictation still finishes and pastes in order!
            // Leave its DeliverySignal to be chained cleanly in `completeFinalization`'s defer so Undo/later dictations
            // still wait behind any earlier in-flight dictation instead of pasting out of order.
            savedFinSnapshot = activeFinalizationSnapshots.removeValue(forKey: targetFinID)
            activeFinalizationIDs.remove(targetFinID)
            activeFinalizationOrder.removeAll { $0 == targetFinID }
            if let req = activeFinalizationRequests.removeValue(forKey: targetFinID) {
                reqsToCancel.append(req)
            }
            activeFinalizationSignals.removeValue(forKey: targetFinID)
        }

        // Snapshot active capture BEFORE clearing state so accidental Esc / Cancel / long-hold chord offers 7s Undo & Copy.
        let activeSid = sessionID
        let activeCtx = initialContext
        let activeStartFocus = startFocusCounter
        let activeStartupMs = sessionMicStartupMs
        let activeSettings = settings
        let activeDict = dictionary
        let activeSnippets = snippets
        let activePrior = completedSegments
        let activePending = pendingSegments
        let rawCapturedSamples: [Float] = activeSid.map { audioBuffer.drain(for: $0) } ?? []

        let segReqToCancel = activeSegmentRequestID
        let previewReqToCancel = activePreviewRequestID
        segmentTask?.cancel()
        segmentTask = nil
        livePreviewTask?.cancel()
        livePreviewTask = nil
        activePreviewRequestID = nil
        lastLivePreviewTailRaw = ""
        callbacks.onLivePreviewUpdated("")
        sessionID = nil
        activeSegmentRequestID = nil
        sessionMicStartupMs = 0
        isHandsFree = false
        nextSegmentIndex = 0
        completedSegments = []
        pendingSegments = []
        audioBuffer.reset(for: nil)
        initialContext = nil

        for sig in signalsToRelease {
            sig.signal()
        }

        await audioSource.abortCapture()
        if reason == "system-sleep" {
            await mediaController?.clearPausedState()
        } else {
            await mediaController?.resumeIfPaused()
        }
        for req in reqsToCancel {
            await speechEngine.cancel(requestId: req)
        }
        if let segReqToCancel {
            await speechEngine.cancel(requestId: segReqToCancel)
        }
        if let previewReqToCancel {
            await speechEngine.cancel(requestId: previewReqToCancel)
        }

        // Decide whether to offer 7-second Undo/Copy recovery (strictly skipping secure/unverified fields & tiny clicks/chords!)
        var candidateRecovery: PendingCanceledRecovery?
        if isUserCancel || isChordAbort {
            if let ctx = activeCtx, !ctx.isSecure, ctx.isElementClassified {
                let hasPrior = !activePrior.isEmpty || !activePending.isEmpty
                let leadMask = hasPrior ? 0 : Self.effectiveStartChimeLeadMaskMs(
                    playSubtleSounds: activeSettings.playSubtleSounds, micStartupMs: activeStartupMs
                )
                let trimmed = VoiceActivityDetector.speechClip(
                    rawCapturedSamples, paddingMs: 180, ignoreLeadingMs: leadMask, continuesSpeech: hasPrior
                )
                // Explicit cancel rescues >= 0.3 s of voiced speech; accidental hold-to-talk chords rescue >= 1.2 s
                // so quick fn+Arrow / Option+click chords remain 100% silent while long holds aren't lost.
                let minRecoverySamples = isUserCancel ? 4_800 : 19_200
                let hasSubstantiveSpeech = hasPrior || trimmed.samples.count >= minRecoverySamples
                if hasSubstantiveSpeech {
                    candidateRecovery = PendingCanceledRecovery(
                        id: UUID(),
                        ctx: ctx,
                        startFocusCounter: activeStartFocus,
                        capturedSettings: activeSettings,
                        capturedDict: activeDict,
                        capturedSnippets: activeSnippets,
                        priorSegments: activePrior,
                        retrySegments: activePending,
                        trimmedTail: trimmed
                    )
                }
            } else if isUserCancel, let finSnap = savedFinSnapshot, !finSnap.ctx.isSecure, finSnap.ctx.isElementClassified {
                let hasSubstantiveSpeech = !finSnap.priorSegments.isEmpty
                    || !finSnap.retrySegments.isEmpty
                    || finSnap.trimmedTail.samples.count >= 4_800
                if hasSubstantiveSpeech {
                    candidateRecovery = finSnap
                }
            }
        }

        if let rec = candidateRecovery {
            await clearPendingRecovery(emitIdle: false)
            pendingRecovery = rec
            if let token = activeCtx?.focusToken, token != rec.ctx.focusToken {
                await releaseTokenIfUnowned(token)
            }
            let recID = rec.id
            let window = Self.cancelRecoveryWindowSeconds
            recoveryExpiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(window))
                guard !Task.isCancelled else { return }
                await self?.expirePendingRecoveryIfMatches(id: recID)
            }
            // Always present the 7-second Undo/Copy banner immediately (even if an earlier dictation is still finishing
            // in the background; that earlier finalization suppresses its own idle so it won't dismiss Undo!).
            callbacks.onPhaseChanged(.cancelRecovery(timeoutSeconds: window))
        } else {
            if reason == "system-sleep" {
                await clearPendingRecovery(emitIdle: false)
            }
            if let token = activeCtx?.focusToken {
                await releaseTokenIfUnowned(token)
            }
            if pendingRecovery == nil {
                if activeFinalizationIDs.isEmpty {
                    callbacks.onPhaseChanged(.idle)
                } else {
                    // Mic is now off while an earlier dictation is still finishing — never leave pill stuck on `.listening`!
                    callbacks.onPhaseChanged(.transcribing)
                }
            }
        }
    }

    /// Recovers a recently canceled dictation within the 7-second Undo/Copy window.
    /// - Parameter pasteIfPossible: `true` for **Undo** (pastes back into the original field if still focused, else saves & copies),
    ///   `false` for **Copy** (transcribes and copies straight to the clipboard without pasting).
    @discardableResult
    public func recoverCanceledDictation(pasteIfPossible: Bool) async -> HistoryEntry? {
        guard let rec = pendingRecovery else { return nil }
        pendingRecovery = nil
        recoveryExpiryTask?.cancel()
        recoveryExpiryTask = nil

        let finID = UUID()
        let reqId = "recover-\(UUID().uuidString)"
        let prevSignal = lastDeliverySignal
        let mySignal = DeliverySignal()
        lastDeliverySignal = mySignal
        activeFinalizationIDs.insert(finID)
        activeFinalizationOrder.append(finID)
        activeFinalizationRequests[finID] = reqId
        activeFinalizationSnapshots[finID] = rec
        activeFinalizationSignals[finID] = mySignal
        callbacks.onPhaseChanged(.transcribing)

        let liveCounter = focusCounterProvider?() ?? rec.startFocusCounter
        return await completeFinalization(
            finID: finID,
            reqId: reqId,
            waitBeforeDelivery: prevSignal,
            signalDeliveryDone: mySignal,
            releaseInstant: ContinuousClock.now,
            ctx: rec.ctx,
            startFocusCounter: rec.startFocusCounter,
            releaseFocusCounter: liveCounter,
            capturedSettings: rec.capturedSettings,
            capturedDict: rec.capturedDict,
            capturedSnippets: rec.capturedSnippets,
            priorSegments: rec.priorSegments,
            retrySegments: rec.retrySegments,
            trimmedTail: rec.trimmedTail,
            copyOnly: !pasteIfPossible
        )
    }

    public func discardCanceledRecovery() async {
        await clearPendingRecovery(emitIdle: true)
    }

    private func expirePendingRecoveryIfMatches(id: UUID) async {
        guard pendingRecovery?.id == id else { return }
        await clearPendingRecovery(emitIdle: true)
    }

    private func clearPendingRecovery(emitIdle: Bool) async {
        recoveryExpiryTask?.cancel()
        recoveryExpiryTask = nil
        if let rec = pendingRecovery {
            pendingRecovery = nil
            await contextReader.releaseToken(rec.ctx.focusToken)
        }
        if emitIdle && sessionID == nil {
            callbacks.onPhaseChanged(activeFinalizationIDs.isEmpty ? .idle : .transcribing)
        }
    }

    private func emitPolishingIfIdle() {
        if self.sessionID == nil && self.pendingRecovery == nil {
            callbacks.onPhaseChanged(.polishing)
        }
    }

    private func releaseTokenIfUnowned(_ token: UUID) async {
        if pendingRecovery?.ctx.focusToken == token { return }
        await contextReader.releaseToken(token)
    }

    /// Stops audio capture & drains the ordered sample buffer in strict FIFO order, immediately releases
    /// capture ownership so a rapid back-to-back dictation never cancels or drops this finished recording,
    /// and spawns independent finalization (STT -> Stage A/B/C/D -> live pre-insert verification -> paste).
    public func beginFinishCapture(currentFocusCounter: Int) async -> Task<HistoryEntry?, Never> {
        guard let sid = sessionID else {
            return Task { nil }
        }
        let releaseInstant = ContinuousClock.now
        let ctx = initialContext ?? TargetContext(appPID: 0, bundleIdentifier: "", appName: "Unknown", isElementClassified: false)
        let capturedStartFocus = self.startFocusCounter
        let capturedSettings = self.settings
        let capturedDict = self.dictionary
        let capturedSnippets = self.snippets

        // Immediately stop live preview loop & cancel any in-flight preview request so stopping dictation
        // never waits behind a preview decode!
        let previewReqToCancel = activePreviewRequestID
        livePreviewTask?.cancel()
        livePreviewTask = nil
        activePreviewRequestID = nil
        lastLivePreviewTailRaw = ""
        callbacks.onLivePreviewUpdated("")
        if let previewReqToCancel {
            let engine = self.speechEngine
            Task.detached(priority: .userInitiated) {
                await engine.cancel(requestId: previewReqToCancel)
            }
        }

        // Immediately snap the pill to the Transcribing animation on submit / second tap (<10 ms)
        // instead of waiting for AVAudioEngine stop & segment flush first!
        callbacks.onPhaseChanged(.transcribing)

        // Stop mic and flush resampler tail, draining the ordered buffer synchronously
        let tailSamples = await audioSource.stopCapture()
        // Play stop chime ONLY after the mic stream is completely closed so speaker output can never bleed into audio!
        callbacks.onCaptureStopped()
        if let mediaController {
            Task.detached(priority: .utility) {
                await mediaController.resumeIfPaused()
            }
        }
        // Keep both the tail and any pending segment available for Undo until
        // the finalization snapshot takes ownership of the whole recording.
        audioBuffer.append(tailSamples, for: sid)
        while sessionID == sid, let task = segmentTask {
            await task.value
        }
        guard sessionID == sid else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return Task { nil }
        }

        let remainingSamples = audioBuffer.drain(for: sid)
        let priorSegments = completedSegments
        let retrySegments = pendingSegments
        let capturedStartupMs = self.sessionMicStartupMs
        completedSegments = []
        pendingSegments = []

        // Release capture ownership immediately (finalization owns its own independent `finID`!)
        self.sessionID = nil
        self.initialContext = nil
        self.sessionMicStartupMs = 0
        self.isHandsFree = false

        // Account for actual mic startup delay since the start chime began playing (~149 ms chime)
        // so quick 1-word answers aren't masked out while speaker chime bleed stays rejected.
        let hasPrior = !priorSegments.isEmpty || !retrySegments.isEmpty
        let leadMaskMs = hasPrior ? 0 : Self.effectiveStartChimeLeadMaskMs(
            playSubtleSounds: capturedSettings.playSubtleSounds, micStartupMs: capturedStartupMs
        )
        let trimmedTail = VoiceActivityDetector.speechClip(
            remainingSamples, ignoreLeadingMs: leadMaskMs, continuesSpeech: hasPrior
        )
        if trimmedTail.samples.isEmpty && !hasPrior {
            DiagnosticLogger.shared.info("dictation", "capture.silence.discarded", fields: [
                "rawMs": String(format: "%.0f", Double(remainingSamples.count) / 16.0),
                "rms": String(format: "%.5f", AudioConditioner.rmsLevel(remainingSamples)),
                "leadMaskMs": "\(leadMaskMs)"
            ])
            await contextReader.releaseToken(ctx.focusToken)
            if self.sessionID == nil && self.pendingRecovery == nil {
                callbacks.onPhaseChanged(self.activeFinalizationIDs.isEmpty ? .idle : .transcribing)
            }
            return Task { nil }
        }

        let finID = UUID()
        let reqId = UUID().uuidString
        let prevSignal = lastDeliverySignal
        let mySignal = DeliverySignal()
        lastDeliverySignal = mySignal
        activeFinalizationIDs.insert(finID)
        activeFinalizationOrder.append(finID)
        activeFinalizationRequests[finID] = reqId
        activeFinalizationSignals[finID] = mySignal
        activeFinalizationSnapshots[finID] = PendingCanceledRecovery(
            id: finID,
            ctx: ctx,
            startFocusCounter: capturedStartFocus,
            capturedSettings: capturedSettings,
            capturedDict: capturedDict,
            capturedSnippets: capturedSnippets,
            priorSegments: priorSegments,
            retrySegments: retrySegments,
            trimmedTail: trimmedTail
        )
        if self.sessionID == nil {
            callbacks.onPhaseChanged(.transcribing)
        }

        return Task {
            await self.completeFinalization(
                finID: finID,
                reqId: reqId,
                waitBeforeDelivery: prevSignal,
                signalDeliveryDone: mySignal,
                releaseInstant: releaseInstant,
                ctx: ctx,
                startFocusCounter: capturedStartFocus,
                releaseFocusCounter: currentFocusCounter,
                capturedSettings: capturedSettings,
                capturedDict: capturedDict,
                capturedSnippets: capturedSnippets,
                priorSegments: priorSegments,
                retrySegments: retrySegments,
                trimmedTail: trimmedTail,
                copyOnly: false
            )
        }
    }

    /// Finishes capture and awaits full transcription, cleanup, verification, and insertion.
    @discardableResult
    public func finishCapture(currentFocusCounter: Int) async -> HistoryEntry? {
        let task = await beginFinishCapture(currentFocusCounter: currentFocusCounter)
        return await task.value
    }

    private struct MissingSpeech: Error {}

    /// A successful request can still return no transcript for detected speech.
    private static func speechText(_ text: String) throws -> String {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !VoiceActivityDetector.isNonSpeechMarkerOnly(cleaned) else { throw MissingSpeech() }
        return cleaned
    }

    private func completeFinalization(
        finID: UUID,
        reqId: String,
        waitBeforeDelivery: DeliverySignal?,
        signalDeliveryDone: DeliverySignal,
        releaseInstant: ContinuousClock.Instant,
        ctx: TargetContext,
        startFocusCounter: Int,
        releaseFocusCounter: Int,
        capturedSettings: DictationSettings,
        capturedDict: [DictionaryEntry],
        capturedSnippets: [SnippetEntry],
        priorSegments: [(index: Int, text: String, durationMs: Double)],
        retrySegments: [SegmentAudio],
        trimmedTail: VoiceActivityDetector.SpeechClip,
        copyOnly: Bool = false
    ) async -> HistoryEntry? {
        defer {
            activeFinalizationIDs.remove(finID)
            activeFinalizationOrder.removeAll { $0 == finID }
            activeFinalizationRequests.removeValue(forKey: finID)
            activeFinalizationSnapshots.removeValue(forKey: finID)
            activeFinalizationSignals.removeValue(forKey: finID)
            // Keep FIFO delivery chain intact even on early exit/cancel: only signal `signalDeliveryDone`
            // after `waitBeforeDelivery` has finished so a later dictation or Undo can never jump ahead!
            if let prev = waitBeforeDelivery, !prev.isDone {
                Task {
                    await prev.wait()
                    signalDeliveryDone.signal()
                }
            } else {
                signalDeliveryDone.signal()
            }
        }

        func canEmitIdleOrNotice() -> Bool {
            self.sessionID == nil && self.activeFinalizationIDs == [finID] && self.pendingRecovery == nil
        }

        guard activeFinalizationIDs.contains(finID) else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return nil
        }
        let profile = capturedSettings.resolvedProfile(for: ctx)
        let vocabHints = capturedDict.filter(\.enabled).map(\.replacement)

        // 0. Retry any failed hands-free background segments BEFORE pasting so speech is NEVER silently lost!
        var orderedSegments = priorSegments
        var sttMs = 0.0
        var engineUsed = capturedSettings.speechEngine
        var hadPartialFailure = false

        func decode(_ clip: VoiceActivityDetector.SpeechClip, id: String, retry: Bool = false) async throws -> TranscriptionResult {
            guard activeFinalizationIDs.contains(finID) else { throw CancellationError() }
            activeFinalizationRequests[finID] = id
            var pcm = AudioConditioner.normalizeSpeech(clip.samples)
            if retry {
                // Shift the decoder's frame boundaries on the one retry. Repeating
                // identical audio usually produces the same empty result.
                let silence = [Float](repeating: 0, count: 2_400)
                pcm = silence + pcm + silence
            }
            let result = try await speechEngine.transcribe(
                pcm16k: pcm,
                mode: capturedSettings.speechEngine,
                language: capturedSettings.language,
                transcriptMode: profile.transcriptMode,
                vocabularyHints: vocabHints,
                requestId: id
            )
            guard activeFinalizationIDs.contains(finID) else { throw CancellationError() }
            return result
        }

        func transcript(_ result: TranscriptionResult) throws -> String {
            sttMs += result.elapsedMs
            engineUsed = result.engineUsed
            return try Self.speechText(result.text)
        }

        for failed in retrySegments {
            do {
                let result = try await decode(failed.clip, id: "\(reqId)-retry-\(failed.index)", retry: true)
                let text = try transcript(result)
                orderedSegments.append((index: failed.index, text: text, durationMs: failed.clip.durationMs))
            } catch is CancellationError {
                await releaseTokenIfUnowned(ctx.focusToken)
                if canEmitIdleOrNotice() { callbacks.onPhaseChanged(.idle) }
                return nil
            } catch {
                hadPartialFailure = true
                DiagnosticLogger.shared.warn("stt", "transcribe.segment.retry_failed", fields: ["index": "\(failed.index)"])
            }
        }

        // If a background segment failed and NO prior segments succeeded, fail honestly instead of pasting a truncated tail!
        if hadPartialFailure && orderedSegments.isEmpty {
            await releaseTokenIfUnowned(ctx.focusToken)
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Some of that didn't come through. Try again.", canCopy: false, isWarning: true))
            }
            return nil
        }

        orderedSegments.sort { $0.index < $1.index }

        // 1. Transcribe tail audio
        var tailText = ""
        var tailRetried = false
        if !trimmedTail.samples.isEmpty {
            do {
                var result = try await decode(trimmedTail, id: reqId)
                if VoiceActivityDetector.isNonSpeechMarkerOnly(result.text) {
                    sttMs += result.elapsedMs
                    tailRetried = true
                    result = try await decode(trimmedTail, id: "\(reqId)-retry-tail", retry: true)
                }
                tailText = try transcript(result)
            } catch is CancellationError {
                await releaseTokenIfUnowned(ctx.focusToken)
                if canEmitIdleOrNotice() { callbacks.onPhaseChanged(.idle) }
                return nil
            } catch {
                DiagnosticLogger.shared.error("stt", "transcribe.tail.failed", fields: [
                    "empty": "\(error is MissingSpeech)",
                    "speechMs": String(format: "%.0f", trimmedTail.durationMs),
                    "tailRetried": "\(tailRetried)"
                ])
                if orderedSegments.isEmpty {
                    await releaseTokenIfUnowned(ctx.focusToken)
                    if canEmitIdleOrNotice() {
                        callbacks.onPhaseChanged(.notice(message: "Couldn't turn that into text. Try again.", canCopy: false, isWarning: true))
                    }
                    return nil
                }
                // Preserve already-transcribed hands-free segments instead of throwing away minutes of speech!
                hadPartialFailure = true
            }
        }

        guard activeFinalizationIDs.contains(finID) else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return nil
        }

        let combinedRaw = (orderedSegments.map(\.text) + [tailText]).filter { !$0.isEmpty }.joined(separator: " ")

        // 2. Check Voice Quick-Edit mode (highlighted text + spoken edit command like "make this shorter")
        let preliminaryProfile = capturedSettings.resolvedProfile(for: ctx)
        let selectedTrimmed = ctx.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeEditCommand = capturedSettings.enableVoiceQuickEdit
            && !copyOnly
            && !hadPartialFailure
            && preliminaryProfile != .terminal
            && preliminaryProfile != .raw
            && !ctx.isEmbeddedTerminal
            && VoiceQuickEdit.isEditCommand(combinedRaw)
        let isQuickEditAttempt = looksLikeEditCommand && selectedTrimmed.count >= 4
        // If key-down AX ran out of time before reading `kAXSelectedTextAttribute` AND the user spoke a
        // recognized Quick-Edit command, withhold blind auto-paste so we never overwrite an unknown selection!
        let quickEditSelectionUnknown = looksLikeEditCommand && !isQuickEditAttempt && ctx.isSelectedTextReadSkipped

        let cleanup: CleanupResult
        var outputText: String
        if isQuickEditAttempt {
            if ctx.isSelectedTextTruncated {
                await releaseTokenIfUnowned(ctx.focusToken)
                DiagnosticLogger.shared.warn("quickedit", "selection.too_long")
                if canEmitIdleOrNotice() {
                    callbacks.onPhaseChanged(.notice(message: "Selection is too long for Quick-Edit", canCopy: false, isWarning: true))
                }
                return nil
            }
            guard let cleaner = cleanupClient, await cleaner.isQuickEditAvailable else {
                await releaseTokenIfUnowned(ctx.focusToken)
                DiagnosticLogger.shared.warn("quickedit", "model.unavailable", fields: [
                    "backend": capturedSettings.rewriteBackend.rawValue,
                    "cloudAllowQuickEdit": "\(capturedSettings.cloudAllowQuickEdit)"
                ])
                if canEmitIdleOrNotice() {
                    let msg = (capturedSettings.rewriteBackend == .cloud && !capturedSettings.cloudAllowQuickEdit)
                        ? "Turn on Cloud Quick-edit in AI settings, or add a local model"
                        : "Quick-edit needs a local model or Cloud Quick-edit"
                    callbacks.onPhaseChanged(.notice(message: msg, canCopy: false, isWarning: true))
                }
                return nil
            }
            if self.sessionID == nil && self.pendingRecovery == nil {
                callbacks.onPhaseChanged(.polishing)
            }
            let qeStart = ContinuousClock.now
            let maxToks = min(1024, max(160, selectedTrimmed.count / 2 + 128))
            let qeReq = VoiceQuickEditRequest(
                selectedText: selectedTrimmed,
                instruction: combinedRaw,
                profile: preliminaryProfile,
                maxTokens: maxToks,
                timeoutMs: 8_000,
                bundleIdentifier: ctx.bundleIdentifier,
                isSecureOrUnverified: ctx.isSecure || !ctx.isElementClassified
            )
            do {
                let rawEdit = try await CleanupPipeline.runWithHardTimeout(timeoutMs: 8_000) {
                    try await cleaner.quickEdit(qeReq)
                }
                let qeMs = elapsedMilliseconds(since: qeStart)
                guard let edited = VoiceQuickEdit.extractEditedText(from: rawEdit), !edited.isEmpty else {
                    await releaseTokenIfUnowned(ctx.focusToken)
                    DiagnosticLogger.shared.warn("quickedit", "parse.empty", fields: ["ms": String(format: "%.0f", qeMs)])
                    if canEmitIdleOrNotice() {
                        callbacks.onPhaseChanged(.notice(message: "Couldn't rewrite selection. Try again.", canCopy: false, isWarning: true))
                    }
                    return nil
                }
                DiagnosticLogger.shared.info("quickedit", "complete", fields: [
                    "selectedChars": "\(selectedTrimmed.count)",
                    "editedChars": "\(edited.count)",
                    "ms": String(format: "%.0f", qeMs)
                ])
                cleanup = CleanupResult(
                    finalText: edited,
                    preCorrectionText: combinedRaw,
                    stageAFallback: edited,
                    matchedSnippet: false,
                    usedStageB: true,
                    stageCRejected: false,
                    elapsedMs: qeMs
                )
                outputText = edited
            } catch {
                await releaseTokenIfUnowned(ctx.focusToken)
                DiagnosticLogger.shared.error("quickedit", "failed", fields: ["category": "rewrite_failed"])
                if canEmitIdleOrNotice() {
                    callbacks.onPhaseChanged(.notice(message: "Couldn't rewrite selection. Try again.", canCopy: false, isWarning: true))
                }
                return nil
            }
        } else {
            // Standard cleanup pipeline FIRST (so pre-insert focus/secure check runs IMMEDIATELY before paste!)
            // Only emit `.polishing` pill state when an actual Cloud network call starts (never on ~4 ms Hex V3 runs!).
            cleanup = await CleanupPipeline.run(
                rawTranscript: combinedRaw,
                profile: preliminaryProfile,
                context: ctx,
                dictionary: capturedDict,
                snippets: capturedSnippets,
                allowSpokenPunctuation: capturedSettings.allowSpokenPunctuation,
                autoParagraphs: capturedSettings.autoParagraphs,
                enableStageB: capturedSettings.enableStageBLocalPolish,
                rewriteBackend: capturedSettings.rewriteBackend,
                localTagger: localTagger,
                cloudSendAllProse: capturedSettings.cloudSendAllProse,
                stageBClient: cleanupClient,
                onWillStartCloudCall: { [weak self] in
                    await self?.emitPolishingIfIdle()
                }
            )
            outputText = cleanup.finalText
        }

        guard activeFinalizationIDs.contains(finID) else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return nil
        }

        func withSpeechCounts(_ fields: [String: String] = [:]) -> [String: String] {
            var fields = fields
            fields["rawWords"] = String(combinedRaw.split(whereSeparator: \.isWhitespace).count)
            // Quick-Edit and snippets put replacement text in the fallback.
            if !isQuickEditAttempt && !cleanup.matchedSnippet {
                fields["stageAWords"] = String(cleanup.stageAFallback.split(whereSeparator: \.isWhitespace).count)
            }
            return fields
        }

        guard !outputText.isEmpty else {
            if !combinedRaw.isEmpty {
                DiagnosticLogger.shared.warn("dictation", "capture.cleanup.empty", fields: withSpeechCounts())
            }
            await releaseTokenIfUnowned(ctx.focusToken)
            if canEmitIdleOrNotice() { callbacks.onPhaseChanged(.idle) }
            return nil
        }

        // Preserve strict key-release delivery order across overlapping back-to-back dictations
        // (STT & cleanup ran concurrently; only the final verify+paste step serializes).
        if let waitBeforeDelivery {
            await waitBeforeDelivery.wait()
        }

        guard activeFinalizationIDs.contains(finID) else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return nil
        }

        // 3. Read LIVE focus interaction counter IMMEDIATELY before pre-insert target & secure-field verification!
        let (verification, paste) = await prepareDelivery(
            to: ctx, willPaste: !copyOnly && !hadPartialFailure && !quickEditSelectionUnknown
        ) {
            let latestFocusCounter = max(releaseFocusCounter, focusCounterProvider?() ?? releaseFocusCounter)
            return max(0, latestFocusCounter - startFocusCounter)
        }

        guard activeFinalizationIDs.contains(finID) else {
            await releaseTokenIfUnowned(ctx.focusToken)
            return nil
        }

        switch verification {
        case .secureBlocked(let reason):
            await releaseTokenIfUnowned(ctx.focusToken)
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: reason.userMessage, canCopy: false, isWarning: true))
            }
            return nil

        case .unverifiedOriginDiscard:
            await releaseTokenIfUnowned(ctx.focusToken)
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Click in a text box and try again.", canCopy: false, isWarning: true))
            }
            return nil

        case .focusChangedSafeForHistory, .noTextFieldSafeToCopy, .verified:
            break
        }

        // For Quick-Edit, verify the highlighted selection hasn't changed while the rewrite ran so we never overwrite the wrong passage!
        var quickEditSelectionChanged = false
        if isQuickEditAttempt, case .verified = verification {
            let matches = await contextReader.verifyPreInsertSelectionMatches(expectedSelectedText: selectedTrimmed, target: ctx)
            if !matches {
                quickEditSelectionChanged = true
                DiagnosticLogger.shared.info("quickedit", "selection.changed_before_paste")
            }
        }
        await releaseTokenIfUnowned(ctx.focusToken)

        // Final cancellation gate AFTER the last `await` before delivery (zero suspension gap between check and paste!)
        guard activeFinalizationIDs.contains(finID) else {
            return nil
        }

        let effectiveIsEmbeddedTerminal: Bool
        if case .verified(let embedded) = verification {
            effectiveIsEmbeddedTerminal = embedded || ctx.isEmbeddedTerminal
        } else {
            effectiveIsEmbeddedTerminal = ctx.isEmbeddedTerminal
        }
        let effectiveProfile: StyleProfileKind = (effectiveIsEmbeddedTerminal || TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: ctx.bundleIdentifier))
            ? .terminal
            : preliminaryProfile

        // 4. Terminal sanitization (standalone + embedded IDE terminals)
        if effectiveProfile == .terminal {
            outputText = TerminalSanitizer.sanitize(
                outputText,
                allowMultiline: capturedSettings.allowMultilineTerminalPaste
            )
        }

        // 5. Target delivery vs. Copy-only recovery vs. Partial rescue vs. History deferral
        let insertedDirectly: Bool
        if copyOnly && !hadPartialFailure {
            self.lastSavedText = outputText
            insertedDirectly = false
            await textInserter.copyToClipboard(outputText)
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Copied", canCopy: false, isWarning: false))
            }
        } else if hadPartialFailure {
            // Keep incomplete text out of automatic paste so the user knows a passage is missing, while preserving all decoded segments!
            self.lastSavedText = outputText
            insertedDirectly = false
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Part of that didn't come through", canCopy: true, isWarning: true))
            }
        } else if quickEditSelectionChanged {
            self.lastSavedText = outputText
            insertedDirectly = false
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Selection changed", canCopy: true, isWarning: false))
            }
        } else if quickEditSelectionUnknown {
            self.lastSavedText = outputText
            insertedDirectly = false
            DiagnosticLogger.shared.info("quickedit", "selection.read_skipped_withheld")
            if canEmitIdleOrNotice() {
                callbacks.onPhaseChanged(.notice(message: "Couldn't read selection", canCopy: true, isWarning: false))
            }
        } else {
            switch verification {
            case .verified:
                guard let paste else { return nil }
                // End Cancel/Undo eligibility once Cmd+V delivery begins so clicking Cancel during clipboard
                // read-acknowledgment can never offer Undo for text already pasted!
                activeFinalizationSnapshots.removeValue(forKey: finID)
                activeFinalizationOrder.removeAll { $0 == finID }
                let outcome = await paste(outputText)
                let canUpdatePill = canEmitIdleOrNotice()
                switch outcome {
                case .inserted:
                    self.lastSavedText = outputText
                    insertedDirectly = true
                    if canUpdatePill { callbacks.onPhaseChanged(.idle) }
                case .secureInputBlocked:
                    DiagnosticLogger.shared.info("privacy", "insert.blocked.secure", fields: [
                        "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier
                    ])
                    if canUpdatePill {
                        callbacks.onPhaseChanged(.notice(message: "Another app is blocking typing right now", canCopy: false, isWarning: true))
                    }
                    return nil
                case .pasteNotAcceptedSavedToHistory:
                    self.lastSavedText = outputText
                    insertedDirectly = false
                    DiagnosticLogger.shared.info("insert", "paste.not_accepted", fields: [
                        "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier,
                        "initRole": ctx.elementRole ?? "nil"
                    ])
                    if canUpdatePill {
                        callbacks.onPhaseChanged(.notice(message: "Couldn't confirm paste", canCopy: true, isWarning: false))
                    }
                case .largeClipboardPreservedSavedToHistory:
                    self.lastSavedText = outputText
                    insertedDirectly = false
                    DiagnosticLogger.shared.info("insert", "paste.skipped.clipboard_preserved", fields: [
                        "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier
                    ])
                    if canUpdatePill {
                        callbacks.onPhaseChanged(.notice(message: "Not pasted, to protect your clipboard", canCopy: true, isWarning: false))
                    }
                case .failed(let msg):
                    self.lastSavedText = outputText
                    insertedDirectly = false
                    DiagnosticLogger.shared.warn("insert", "paste.failed", fields: [
                        "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier
                    ])
                    if canUpdatePill {
                        callbacks.onPhaseChanged(.notice(message: msg, canCopy: true, isWarning: true))
                    }
                }

            case .focusChangedSafeForHistory:
                self.lastSavedText = outputText
                insertedDirectly = false
                if canEmitIdleOrNotice() {
                    callbacks.onPhaseChanged(.notice(message: "Window changed", canCopy: true, isWarning: false))
                }

            case .noTextFieldSafeToCopy:
                self.lastSavedText = outputText
                insertedDirectly = false
                if canEmitIdleOrNotice() {
                    callbacks.onPhaseChanged(.notice(message: "No active text field", canCopy: true, isWarning: false))
                }

            case .secureBlocked, .unverifiedOriginDiscard:
                return nil
            }
        }

        let totalMs = elapsedMilliseconds(since: releaseInstant)
        let priorSpeechMs = orderedSegments.reduce(0.0) { $0 + $1.durationMs }
        let totalSpeechDurationMs = priorSpeechMs + (tailText.isEmpty ? 0 : trimmedTail.durationMs)

        let wordCount = outputText.split(whereSeparator: { $0.isWhitespace }).count
        DiagnosticLogger.shared.info("dictation", "capture.complete", fields: withSpeechCounts([
            "app": ctx.bundleIdentifier.isEmpty ? ctx.appName : ctx.bundleIdentifier,
            "profile": effectiveProfile.rawValue,
            "engine": engineUsed.rawValue,
            "words": "\(wordCount)",
            "tailRetried": "\(tailRetried)",
            "speechMs": String(format: "%.0f", totalSpeechDurationMs),
            "sttMs": String(format: "%.0f", sttMs),
            "cleanupMs": String(format: "%.1f", cleanup.elapsedMs),
            "totalMs": String(format: "%.0f", totalMs),
            "pasted": "\(insertedDirectly)",
            "copyOnly": "\(copyOnly)",
            "stageB": "\(cleanup.usedStageB)",
            "stageCRejected": "\(cleanup.stageCRejected)"
        ]))

        let entry = HistoryEntry(
            appName: ctx.appName,
            bundleIdentifier: ctx.bundleIdentifier,
            profile: effectiveProfile,
            rawText: combinedRaw,
            finalText: outputText,
            engineUsed: engineUsed,
            sttMs: sttMs,
            cleanupMs: cleanup.elapsedMs,
            totalMs: totalMs,
            speechDurationMs: totalSpeechDurationMs,
            usedStageB: cleanup.usedStageB,
            stageCRejected: cleanup.stageCRejected,
            insertedDirectly: insertedDirectly
        )

        if let historyStore {
            try? await historyStore.insert(entry)
        }
        callbacks.onHistoryEntryAdded(entry)
        return entry
    }

    // MARK: Hands-Free Background Segmentation

    private func maybeStartHandsFreeSegment(for sid: UUID) {
        // Chunk automatically in hands-free/tap-to-toggle (>=20s) AND during very long holds (>=30s)
        // so even a 45-minute continuous monologue stays flat in RAM and never hits the per-request PCM limit.
        let bufferedCount = audioBuffer.sampleCount(for: sid)
        guard sessionID == sid, segmentTask == nil, (isHandsFree || bufferedCount >= 480_000) else { return }
        guard let segmentSamples = audioBuffer.takePrefixIfSplit(for: sid) else { return }

        let clip = VoiceActivityDetector.speechClip(segmentSamples, paddingMs: 120, continuesSpeech: nextSegmentIndex > 0)
        guard !clip.samples.isEmpty else { return }
        let segIndex = nextSegmentIndex
        // The prefix has left the mic buffer. Keep it until the decoder confirms
        // text, even if the user cancels and then chooses Undo mid-request.
        pendingSegments.append((index: segIndex, clip: clip))
        nextSegmentIndex += 1
        let capturedSettings = self.settings
        let ctx = self.initialContext
        let vocab = self.dictionary.filter(\.enabled).map(\.replacement)
        let engine = self.speechEngine
        let profile = ctx.map { capturedSettings.resolvedProfile(for: $0) } ?? capturedSettings.defaultProfile
        let segReqId = "seg-\(UUID().uuidString)"
        self.activeSegmentRequestID = segReqId

        segmentTask = Task { [weak self] in
            let conditioned = AudioConditioner.normalizeSpeech(clip.samples)
            do {
                let res = try await engine.transcribe(
                    pcm16k: conditioned,
                    mode: capturedSettings.speechEngine,
                    language: capturedSettings.language,
                    transcriptMode: profile.transcriptMode,
                    vocabularyHints: vocab,
                    requestId: segReqId
                )
                let text = try Self.speechText(res.text)
                await self?.recordSegmentText(text, index: segIndex, durationMs: clip.durationMs, for: sid)
            } catch {
                // Leave the clip queued for one retry when the dictation finishes.
            }
            await self?.clearSegmentTask(for: sid)
        }
    }

    private func recordSegmentText(_ text: String, index: Int, durationMs: Double, for sid: UUID) {
        guard sessionID == sid else { return }
        pendingSegments.removeAll { $0.index == index }
        completedSegments.append((index: index, text: text, durationMs: durationMs))
        lastLivePreviewTailRaw = ""
        if settings.showLivePreviewInPill {
            emitFormattedLivePreview(for: sid)
        }
    }

    // MARK: Live Pill Preview (Active Recording Only, Zero Idle Polling)

    private func startLivePreviewLoop(for sid: UUID) {
        livePreviewTask?.cancel()
        livePreviewTask = Task { [weak self] in
            var lastSampleCount = 0
            // Initial grace period before first preview pass so quick 1-second dictations incur zero extra STT work
            try? await Task.sleep(for: .milliseconds(900))
            while !Task.isCancelled {
                guard let self else { return }
                let nextCount = await self.runSingleLivePreviewPass(for: sid, previousSampleCount: lastSampleCount)
                guard let nextCount else { return }
                lastSampleCount = nextCount
                try? await Task.sleep(for: .milliseconds(1050))
            }
        }
    }

    private func runSingleLivePreviewPass(for sid: UUID, previousSampleCount: Int) async -> Int? {
        guard sessionID == sid, settings.showLivePreviewInPill, settings.speechEngine != .whisperFallback else {
            return nil
        }
        // Never contend with a hands-free segment transcription
        if segmentTask != nil {
            return previousSampleCount
        }
        // Snapshot up to the latest 7 seconds of buffered tail audio (halves GPU lock contention; pill shows last 15 words)
        guard let snap = audioBuffer.snapshotTail(for: sid, maxSamples: 112_000) else {
            return previousSampleCount
        }
        // Require at least ~0.55 s of new audio since the previous preview pass
        let delta = snap.totalCount >= previousSampleCount ? (snap.totalCount - previousSampleCount) : snap.totalCount
        guard delta >= 8_800 else {
            return previousSampleCount
        }

        let leadMaskMs = (completedSegments.isEmpty && pendingSegments.isEmpty)
            ? Self.effectiveStartChimeLeadMaskMs(playSubtleSounds: settings.playSubtleSounds, micStartupMs: sessionMicStartupMs)
            : 0
        let trimmed = VoiceActivityDetector.trimDictation(snap.samples, ignoreLeadingMs: leadMaskMs)
        guard trimmed.count >= 4_800 else {
            return snap.totalCount
        }

        let conditioned = AudioConditioner.normalizeSpeech(trimmed, sampleRate: 16_000)
        let capturedSettings = self.settings
        let ctx = self.initialContext
        let profile = ctx.map { capturedSettings.resolvedProfile(for: $0) } ?? capturedSettings.defaultProfile
        let vocab = self.dictionary.filter(\.enabled).map(\.replacement)
        let previewReqId = "preview-\(UUID().uuidString)"
        self.activePreviewRequestID = previewReqId

        do {
            let res = try await speechEngine.transcribe(
                pcm16k: conditioned,
                mode: capturedSettings.speechEngine,
                language: capturedSettings.language,
                transcriptMode: profile.transcriptMode,
                vocabularyHints: vocab,
                requestId: previewReqId
            )
            guard sessionID == sid else { return nil }
            if activePreviewRequestID == previewReqId {
                activePreviewRequestID = nil
            }
            let rawTail = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTail.isEmpty && !VoiceActivityDetector.isNonSpeechMarkerOnly(rawTail) {
                lastLivePreviewTailRaw = rawTail
                emitFormattedLivePreview(for: sid)
            }
            return snap.totalCount
        } catch {
            if activePreviewRequestID == previewReqId {
                activePreviewRequestID = nil
            }
            return sessionID == sid ? snap.totalCount : nil
        }
    }

    private func emitFormattedLivePreview(for sid: UUID) {
        guard sessionID == sid else { return }
        let orderedPrior = completedSegments.sorted { $0.index < $1.index }.map(\.text)
        let combined = (orderedPrior + [lastLivePreviewTailRaw])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !VoiceActivityDetector.isNonSpeechMarkerOnly($0) }
            .joined(separator: " ")
        guard !combined.isEmpty else { return }
        let profile = initialContext.map { settings.resolvedProfile(for: $0) } ?? settings.defaultProfile
        let formatted = CleanupPipeline.applyLivePreviewCleanup(
            rawTranscript: combined,
            profile: profile,
            dictionary: dictionary,
            contextIdentifiers: initialContext?.extractedIdentifiers ?? [],
            allowSpokenPunctuation: settings.allowSpokenPunctuation
        )
        if !formatted.isEmpty {
            callbacks.onLivePreviewUpdated(formatted)
        }
    }

    private func clearSegmentTask(for sid: UUID) {
        if sessionID == sid {
            segmentTask = nil
            activeSegmentRequestID = nil
            // If another 20s+ accumulated while transcribing, immediately start the next chunk.
            if audioBuffer.sampleCount(for: sid) >= 320_000 {
                maybeStartHandsFreeSegment(for: sid)
            }
        }
    }

    public static func effectiveStartChimeLeadMaskMs(playSubtleSounds: Bool, micStartupMs: Double) -> Int {
        guard playSubtleSounds else { return 0 }
        let clampedStartup = max(0, min(170, Int(micStartupMs.rounded())))
        return max(90, 260 - clampedStartup)
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: ContinuousClock.now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}

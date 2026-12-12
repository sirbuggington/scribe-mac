import Foundation

// MARK: - Core Dependency-Inversion Protocols (Strictly AppKit-Free)

public protocol SpeechEngine: Sendable {
    func warm(mode: SpeechEngineMode, language: String) async throws
    func transcribe(
        pcm16k: [Float],
        mode: SpeechEngineMode,
        language: String,
        transcriptMode: TranscriptMode,
        vocabularyHints: [String],
        requestId: String
    ) async throws -> TranscriptionResult
    func cancel(requestId: String) async
    func unload() async
}

public struct StageBCleanupRequest: Sendable, Hashable {
    public let text: String
    public let profile: StyleProfileKind
    public let dictionary: [DictionaryEntry]
    public let contextIdentifiers: [String]
    public let maxTokens: Int
    public let timeoutMs: Int
    public let bundleIdentifier: String
    public let isSecureOrUnverified: Bool
    public let autoParagraphs: Bool

    public init(
        text: String,
        profile: StyleProfileKind,
        dictionary: [DictionaryEntry],
        contextIdentifiers: [String],
        maxTokens: Int,
        timeoutMs: Int = 650,
        bundleIdentifier: String = "",
        isSecureOrUnverified: Bool = false,
        autoParagraphs: Bool = false
    ) {
        self.text = text
        self.profile = profile
        self.dictionary = dictionary
        self.contextIdentifiers = contextIdentifiers
        self.maxTokens = maxTokens
        self.timeoutMs = timeoutMs
        self.bundleIdentifier = bundleIdentifier
        self.isSecureOrUnverified = isSecureOrUnverified
        self.autoParagraphs = autoParagraphs
    }
}

public struct VoiceQuickEditRequest: Sendable, Hashable {
    public let selectedText: String
    public let instruction: String
    public let profile: StyleProfileKind
    public let maxTokens: Int
    public let timeoutMs: Int
    public let bundleIdentifier: String
    public let isSecureOrUnverified: Bool

    public init(
        selectedText: String,
        instruction: String,
        profile: StyleProfileKind,
        maxTokens: Int = 768,
        timeoutMs: Int = 8_000,
        bundleIdentifier: String = "",
        isSecureOrUnverified: Bool = false
    ) {
        self.selectedText = selectedText
        self.instruction = instruction
        self.profile = profile
        self.maxTokens = maxTokens
        self.timeoutMs = timeoutMs
        self.bundleIdentifier = bundleIdentifier
        self.isSecureOrUnverified = isSecureOrUnverified
    }
}

public protocol CleanupLLMClient: Sendable {
    var isConfiguredAndAvailable: Bool { get async }
    var isQuickEditAvailable: Bool { get async }
    var isInRateLimitCooldown: Bool { get async }
    var prefersAlwaysOnProseCleanup: Bool { get async }
    func recommendedTimeoutMs(forWordCount wordCount: Int) async -> Int
    func prewarm() async
    func clean(_ request: StageBCleanupRequest) async throws -> String
    func quickEdit(_ request: VoiceQuickEditRequest) async throws -> String
    func shutdown() async
}

public extension CleanupLLMClient {
    var isQuickEditAvailable: Bool { get async { await isConfiguredAndAvailable } }
    var isInRateLimitCooldown: Bool { false }
    var prefersAlwaysOnProseCleanup: Bool { false }
    func recommendedTimeoutMs(forWordCount wordCount: Int) async -> Int { 650 }
    func quickEdit(_ request: VoiceQuickEditRequest) async throws -> String {
        throw NSError(domain: "Cadence.QuickEdit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Quick-edit is unavailable for this cleanup client."])
    }
}

/// Non-generative on-device token-tagging dictation cleaner (Hex CleanupTagger V3, MIT, CoreML `.cpuOnly`).
/// Decoupled from generative `CleanupLLMClient` so it never advertises Voice Quick-Edit capability,
/// never sends data off-device, and runs on its own fast ~4 ms local budget.
public protocol LocalTaggerCleaner: Sendable {
    var isInstalled: Bool { get async }
    var isReady: Bool { get async }
    func prewarm() async
    func clean(text: String, isCasual: Bool, protectedTerms: [String]) async -> String?
    func unload() async
}

public protocol MediaPlaybackControlling: Sendable {
    func pauseIfPlaying() async
    func resumeIfPaused() async
    func clearPausedState() async
}

public enum AudioInputError: LocalizedError {
    case lidClosed

    public var errorDescription: String? {
        switch self {
        case .lidClosed: return "Open the lid to use this mic"
        }
    }
}

public protocol AudioInputSource: Sendable {
    func startCapture(
        onSamples: @escaping @Sendable ([Float]) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) async throws -> Double // returns mic startup latency in ms
    func stopCapture() async -> [Float] // flushes resampler tail and returns final 16 kHz mono samples
    func abortCapture() async
}

public protocol ContextReader: Sendable {
    func captureKeyDownContext() async -> TargetContext
    func verifyPreInsertTarget(
        initial: TargetContext,
        focusInteractionDelta: Int
    ) async -> TargetVerificationResult
    func verifyPreInsertSelectionMatches(
        expectedSelectedText: String,
        target: TargetContext
    ) async -> Bool
    func releaseToken(_ token: UUID) async
}

public extension ContextReader {
    func verifyPreInsertSelectionMatches(
        expectedSelectedText: String,
        target: TargetContext
    ) async -> Bool {
        true
    }
}

/// Preparing may need to wait for a clipboard owner. Only calling the returned action posts a paste.
public typealias PreparedInsertion = @Sendable (String) async -> InsertionOutcome

public protocol TextInserter: Sendable {
    func prepareInsertion(for target: TargetContext) async -> PreparedInsertion
    func insert(text: String, target: TargetContext) async -> InsertionOutcome
    func copyToClipboard(_ text: String) async
}

public extension TextInserter {
    func prepareInsertion(for target: TargetContext) async -> PreparedInsertion {
        { text in await self.insert(text: text, target: target) }
    }
}

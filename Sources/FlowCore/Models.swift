import Foundation

// MARK: - Speech Engine

public enum SpeechEngineMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case cohere2B = "2b"
    case cohereNano = "nano"
    case whisperFallback = "whisper"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cohere2B: return "Cohere Transcribe 2 (2B)"
        case .cohereNano: return "Cohere Transcribe 2 Nano"
        case .whisperFallback: return "Whisper Large-v3 Turbo"
        }
    }

    public var shortLabel: String {
        switch self {
        case .cohere2B: return "Cohere 2B"
        case .cohereNano: return "Cohere Nano"
        case .whisperFallback: return "Whisper Turbo"
        }
    }
}

public enum TranscriptMode: String, Codable, Sendable {
    case clean
    case verbatim
}

public struct TranscriptionResult: Sendable, Hashable {
    public let text: String
    public let engineUsed: SpeechEngineMode
    public let usedFallback: Bool
    public let elapsedMs: Double
    public let generationTokens: Int

    public init(
        text: String,
        engineUsed: SpeechEngineMode,
        usedFallback: Bool = false,
        elapsedMs: Double = 0,
        generationTokens: Int = 0
    ) {
        self.text = text
        self.engineUsed = engineUsed
        self.usedFallback = usedFallback
        self.elapsedMs = elapsedMs
        self.generationTokens = generationTokens
    }
}

// MARK: - Trigger Key & Hotkey

public enum TriggerKey: String, Codable, Sendable, CaseIterable, Identifiable {
    case rightOption
    case globeFn
    case leftOption
    case rightCommand

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightOption: return "Right Option (⌥)"
        case .globeFn: return "Globe / fn (🌐)"
        case .leftOption: return "Left Option (⌥)"
        case .rightCommand: return "Right Command (⌘)"
        }
    }

    public var keyCode: UInt16 {
        switch self {
        case .rightOption: return 0x3D
        case .globeFn: return 0x3F
        case .leftOption: return 0x3A
        case .rightCommand: return 0x36
        }
    }
}

public enum TriggerBehavior: String, Codable, Sendable, CaseIterable, Identifiable {
    case holdToTalk
    case tapToToggle

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .holdToTalk: return "Hold to talk"
        case .tapToToggle: return "Press once to start / stop"
        }
    }

    public var caption: String {
        switch self {
        case .holdToTalk:
            return "Hold to talk, let go to paste. Double-tap for hands-free. Press Esc to cancel."
        case .tapToToggle:
            return "Press once to start listening, press again to stop and paste. Press Esc to cancel."
        }
    }
}

public enum IndicatorSize: String, Codable, Sendable, CaseIterable, Identifiable {
    case standard
    case compact

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: return "Standard"
        case .compact: return "Compact"
        }
    }
}

public enum IndicatorStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case notchPill
    case floatingCapsule
    case bottomCapsule

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .notchPill: return "At the notch"
        case .floatingCapsule: return "Below the menu bar"
        case .bottomCapsule: return "At the bottom"
        }
    }
}

public enum RepasteShortcut: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case commandShiftV
    case optionShiftV
    case controlShiftV

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .commandShiftV: return "⌘⇧V"
        case .optionShiftV: return "⌥⇧V"
        case .controlShiftV: return "⌃⇧V"
        }
    }

    public var caption: String {
        switch self {
        case .off:
            return "Disabled. You can still copy recent dictations from History."
        case .commandShiftV:
            return "Press ⌘⇧V anywhere to paste your last dictation. Switch to ⌥⇧V if you use ⌘⇧V for Paste and Match Style."
        case .optionShiftV:
            return "Press ⌥⇧V anywhere to paste your last dictation without opening Scribe."
        case .controlShiftV:
            return "Press ⌃⇧V anywhere to paste your last dictation without opening Scribe."
        }
    }
}

public enum MicrophoneRoutingMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case automatic
    case builtInOnly
    case preferBluetooth

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: return "Automatic (AirPods or MacBook)"
        case .builtInOnly: return "Always MacBook microphone"
        case .preferBluetooth: return "Always AirPods / Bluetooth"
        }
    }

    public var caption: String {
        switch self {
        case .automatic:
            return "Uses your AirPods in 48 kHz High Stereo when available, or swaps seamlessly to the MacBook mic when they're away or High Stereo is blocked."
        case .builtInOnly:
            return "Always records with your MacBook mic so AirPods stay in pure media audio with Spatial Audio."
        case .preferBluetooth:
            return "Uses your AirPods or Bluetooth headset whenever connected, and swaps to the MacBook mic when disconnected."
        }
    }
}

// MARK: - AI Rewrite Backend & Cloud BYOK Presets

public enum RewriteBackendKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case local
    case cloud

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .local: return "On this Mac"
        case .cloud: return "Cloud API"
        }
    }
}

public enum CloudAPIStyle: String, Codable, Sendable, CaseIterable {
    case gemini
    case openAICompatible
}

public enum CloudProviderPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case geminiFlashLite
    case geminiHydrogenLow
    case groq
    case cerebras
    case openAI
    case openRouter
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiFlashLite: return "Gemini 3.5 Flash-Lite"
        case .geminiHydrogenLow: return "Gemini 4 Hydrogen (Low)"
        case .groq: return "Groq"
        case .cerebras: return "Cerebras"
        case .openAI: return "OpenAI"
        case .openRouter: return "OpenRouter"
        case .custom: return "Custom (OpenAI-compatible)"
        }
    }

    public var caption: String {
        switch self {
        case .geminiFlashLite: return "Recommended · Fastest Google cleanup · about $0.20/mo"
        case .geminiHydrogenLow: return "Stronger Gemini 4 reasoning · about $1.25/mo · slightly slower"
        case .groq: return "Ultra-fast inference · about $0.10/mo"
        case .cerebras: return "Recommended · GPT-OSS 120B at 3,000 tok/s · about $0.16/mo"
        case .openAI: return "OpenAI Chat Completions API"
        case .openRouter: return "Use any cloud model with one key"
        case .custom: return "Any HTTPS OpenAI-compatible server"
        }
    }

    public var apiStyle: CloudAPIStyle {
        switch self {
        case .geminiFlashLite, .geminiHydrogenLow:
            return .gemini
        case .groq, .cerebras, .openAI, .openRouter, .custom:
            return .openAICompatible
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .geminiFlashLite, .geminiHydrogenLow:
            return "https://generativelanguage.googleapis.com/v1beta"
        case .groq:
            return "https://api.groq.com/openai/v1"
        case .cerebras:
            return "https://api.cerebras.ai/v1"
        case .openAI:
            return "https://api.openai.com/v1"
        case .openRouter:
            return "https://openrouter.ai/api/v1"
        case .custom:
            return "https://api.openai.com/v1"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .geminiFlashLite: return "gemini-3.5-flash-lite"
        case .geminiHydrogenLow: return "gemini-4-hydrogen"
        case .groq: return "llama-3.3-70b-versatile"
        case .cerebras: return "gpt-oss-120b"
        case .openAI: return "gpt-4.1-mini"
        case .openRouter: return "google/gemini-2.5-flash-lite"
        case .custom: return ""
        }
    }

    public var defaultThinkingLevel: String {
        switch self {
        case .geminiFlashLite: return "off"
        case .geminiHydrogenLow, .cerebras: return "low"
        default: return "off"
        }
    }

    public var supportsThinkingLevel: Bool {
        apiStyle == .gemini || self == .cerebras
    }
}

// MARK: - Style Profiles

public enum StyleProfileKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case casual
    case professional
    case code
    case terminal
    case raw

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .casual: return "Casual"
        case .professional: return "Professional"
        case .code: return "Code"
        case .terminal: return "Terminal"
        case .raw: return "Raw"
        }
    }

    public var transcriptMode: TranscriptMode {
        switch self {
        case .casual, .professional: return .clean
        case .code, .terminal, .raw: return .verbatim
        }
    }

    public var isProse: Bool {
        self == .casual || self == .professional
    }
}

public struct AppProfileRule: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var bundleIdentifier: String
    public var appName: String
    public var profile: StyleProfileKind

    public init(id: UUID = UUID(), bundleIdentifier: String, appName: String, profile: StyleProfileKind) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.profile = profile
    }
}

// MARK: - Dictionary & Snippets

public struct DictionaryEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    /// Spoken/misheard alias or word to match (case-insensitive whole-word/phrase).
    public var spoken: String
    /// Exact canonical replacement spelling/casing.
    public var replacement: String
    public var enabled: Bool

    public init(id: UUID = UUID(), spoken: String, replacement: String, enabled: Bool = true) {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
        self.enabled = enabled
    }
}

public struct SnippetEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    /// Exact trigger phrase (matched case-insensitively with outer punctuation trimmed).
    public var trigger: String
    /// Exact verbatim expansion text (short-circuits cleanup & LLM).
    public var expansion: String
    public var enabled: Bool

    public init(id: UUID = UUID(), trigger: String, expansion: String, enabled: Bool = true) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
        self.enabled = enabled
    }
}

// MARK: - Context & Target Verification

public enum SecureInputReason: Sendable, Hashable {
    case secureTextField
    case globalSecureInput(holderAppName: String?, holderPID: Int32?)

    public var userMessage: String {
        switch self {
        case .secureTextField:
            return "Not typed into a password field"
        case .globalSecureInput(let appName, _):
            if let name = appName, !name.isEmpty {
                return "\(name) is blocking typing right now"
            }
            return "Another app is blocking typing right now"
        }
    }
}

public struct TargetContext: Sendable, Hashable {
    public let appPID: Int32
    public let bundleIdentifier: String
    public let appName: String
    public let windowTitle: String
    public let elementRole: String?
    public let elementSubrole: String?
    public let isElementClassified: Bool
    public let isEmbeddedTerminal: Bool
    public let secureReason: SecureInputReason?
    public let prefixAroundCaret: String
    public let suffixAroundCaret: String
    public let selectedText: String
    public let isSelectedTextTruncated: Bool
    public let isSelectedTextReadSkipped: Bool
    public let extractedIdentifiers: [String]
    /// Opaque identity token minted by `ContextReader` (wraps retained `AXUIElement` checks cleanly without AppKit in FlowCore).
    public let focusToken: UUID

    public var isSecure: Bool { secureReason != nil }

    /// True for single-line macOS input controls (search bars, URL bars, subject fields) where auto-inserted
    /// paragraph breaks (`\n\n`) would be awkward or stripped.
    public var isSingleLineTextField: Bool {
        elementRole == "AXTextField"
            || elementRole == "AXComboBox"
            || elementSubrole == "AXSearchField"
    }

    public init(
        appPID: Int32,
        bundleIdentifier: String,
        appName: String,
        windowTitle: String = "",
        elementRole: String? = nil,
        elementSubrole: String? = nil,
        isElementClassified: Bool = true,
        isEmbeddedTerminal: Bool = false,
        secureReason: SecureInputReason? = nil,
        prefixAroundCaret: String = "",
        suffixAroundCaret: String = "",
        selectedText: String = "",
        isSelectedTextTruncated: Bool = false,
        isSelectedTextReadSkipped: Bool = false,
        extractedIdentifiers: [String] = [],
        focusToken: UUID = UUID()
    ) {
        self.appPID = appPID
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.windowTitle = windowTitle
        self.elementRole = elementRole
        self.elementSubrole = elementSubrole
        self.isElementClassified = isElementClassified
        self.isEmbeddedTerminal = isEmbeddedTerminal
        self.secureReason = secureReason
        self.prefixAroundCaret = prefixAroundCaret
        self.suffixAroundCaret = suffixAroundCaret
        self.selectedText = selectedText
        self.isSelectedTextTruncated = isSelectedTextTruncated
        self.isSelectedTextReadSkipped = isSelectedTextReadSkipped
        self.extractedIdentifiers = extractedIdentifiers
        self.focusToken = focusToken
    }
}

public enum TargetVerificationResult: Sendable, Hashable {
    case verified(isEmbeddedTerminal: Bool)
    case secureBlocked(SecureInputReason)
    /// Origin field was positively classified as non-secure, then user switched focus elsewhere (safe to keep in History).
    case focusChangedSafeForHistory
    /// Positively confirmed non-secure with no editable text box focused (safe to save in History & offer 7s Copy pill).
    case noTextFieldSafeToCopy
    /// Origin field timed out / was never positively classified, AND focus changed or remains unclassifiable (discard completely).
    case unverifiedOriginDiscard
}

public enum InsertionOutcome: Sendable, Hashable {
    case inserted
    case pasteNotAcceptedSavedToHistory
    case largeClipboardPreservedSavedToHistory
    case secureInputBlocked
    case failed(String)
}

// MARK: - History & Settings

public struct HistoryEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let appName: String
    public let bundleIdentifier: String
    public let profile: StyleProfileKind
    public let rawText: String
    public let finalText: String
    public let engineUsed: SpeechEngineMode
    public let sttMs: Double
    public let cleanupMs: Double
    public let totalMs: Double
    public let speechDurationMs: Double
    public let usedStageB: Bool
    public let stageCRejected: Bool
    public let insertedDirectly: Bool
    public var isFlagged: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        appName: String,
        bundleIdentifier: String,
        profile: StyleProfileKind,
        rawText: String,
        finalText: String,
        engineUsed: SpeechEngineMode,
        sttMs: Double,
        cleanupMs: Double,
        totalMs: Double,
        speechDurationMs: Double = 0,
        usedStageB: Bool = false,
        stageCRejected: Bool = false,
        insertedDirectly: Bool = true,
        isFlagged: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.profile = profile
        self.rawText = rawText
        self.finalText = finalText
        self.engineUsed = engineUsed
        self.sttMs = sttMs
        self.cleanupMs = cleanupMs
        self.totalMs = totalMs
        self.speechDurationMs = speechDurationMs
        self.usedStageB = usedStageB
        self.stageCRejected = stageCRejected
        self.insertedDirectly = insertedDirectly
        self.isFlagged = isFlagged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.appName = try c.decode(String.self, forKey: .appName)
        self.bundleIdentifier = try c.decode(String.self, forKey: .bundleIdentifier)
        self.profile = try c.decode(StyleProfileKind.self, forKey: .profile)
        self.rawText = try c.decode(String.self, forKey: .rawText)
        self.finalText = try c.decode(String.self, forKey: .finalText)
        self.engineUsed = try c.decode(SpeechEngineMode.self, forKey: .engineUsed)
        self.sttMs = try c.decode(Double.self, forKey: .sttMs)
        self.cleanupMs = try c.decode(Double.self, forKey: .cleanupMs)
        self.totalMs = try c.decode(Double.self, forKey: .totalMs)
        self.speechDurationMs = try c.decodeIfPresent(Double.self, forKey: .speechDurationMs) ?? 0
        self.usedStageB = try c.decode(Bool.self, forKey: .usedStageB)
        self.stageCRejected = try c.decode(Bool.self, forKey: .stageCRejected)
        self.insertedDirectly = try c.decode(Bool.self, forKey: .insertedDirectly)
        self.isFlagged = try c.decodeIfPresent(Bool.self, forKey: .isFlagged) ?? false
    }
}

public struct DictationSettings: Codable, Sendable, Hashable {
    public var triggerKey: TriggerKey
    public var triggerBehavior: TriggerBehavior
    public var speechEngine: SpeechEngineMode
    public var language: String
    public var defaultProfile: StyleProfileKind
    public var indicatorStyle: IndicatorStyle
    public var indicatorSize: IndicatorSize
    public var showLivePreviewInPill: Bool
    public var repasteLastShortcut: RepasteShortcut
    public var allowSpokenPunctuation: Bool
    public var autoParagraphs: Bool
    public var allowMultilineTerminalPaste: Bool
    public var unloadSTTWhenIdle: Bool
    public var keepMicPrimedForBluetooth: Bool
    public var microphoneRouting: MicrophoneRoutingMode
    public var enableAirPodsHighStereo: Bool
    public var airPodsInstantMic: Bool
    public var enableStageBLocalPolish: Bool
    public var stageBModelPath: String?
    public var rewriteBackend: RewriteBackendKind
    public var cloudPreset: CloudProviderPreset
    public var cloudModelID: String
    public var cloudBaseURL: String
    public var cloudThinkingLevel: String
    public var cloudSendContextHints: Bool
    public var cloudAllowQuickEdit: Bool
    public var cloudSendAllProse: Bool
    public var cloudBlockedBundleIDs: [String]
    public var playSubtleSounds: Bool
    public var openSilentlyInMenuBar: Bool
    public var showMenuBarIcon: Bool
    public var autoPauseMediaWhileDictating: Bool
    public var enableVoiceQuickEdit: Bool
    public var appProfileRules: [AppProfileRule]

    public init(
        triggerKey: TriggerKey = .rightOption,
        triggerBehavior: TriggerBehavior = .holdToTalk,
        speechEngine: SpeechEngineMode = .cohere2B,
        language: String = "en",
        defaultProfile: StyleProfileKind = .casual,
        indicatorStyle: IndicatorStyle = .notchPill,
        indicatorSize: IndicatorSize = .standard,
        showLivePreviewInPill: Bool = true,
        repasteLastShortcut: RepasteShortcut = .commandShiftV,
        allowSpokenPunctuation: Bool = true,
        autoParagraphs: Bool = true,
        allowMultilineTerminalPaste: Bool = false,
        unloadSTTWhenIdle: Bool = true,
        keepMicPrimedForBluetooth: Bool = false,
        microphoneRouting: MicrophoneRoutingMode = .automatic,
        enableAirPodsHighStereo: Bool = true,
        airPodsInstantMic: Bool = true,
        enableStageBLocalPolish: Bool = false,
        stageBModelPath: String? = nil,
        rewriteBackend: RewriteBackendKind = .local,
        cloudPreset: CloudProviderPreset = .geminiFlashLite,
        cloudModelID: String = CloudProviderPreset.geminiFlashLite.defaultModelID,
        cloudBaseURL: String = CloudProviderPreset.geminiFlashLite.defaultBaseURL,
        cloudThinkingLevel: String = CloudProviderPreset.geminiFlashLite.defaultThinkingLevel,
        cloudSendContextHints: Bool = false,
        cloudAllowQuickEdit: Bool = false,
        cloudSendAllProse: Bool = false,
        cloudBlockedBundleIDs: [String] = DictationSettings.defaultCloudBlockedBundleIDs,
        playSubtleSounds: Bool = true,
        openSilentlyInMenuBar: Bool = true,
        showMenuBarIcon: Bool = false,
        autoPauseMediaWhileDictating: Bool = false,
        enableVoiceQuickEdit: Bool = true,
        appProfileRules: [AppProfileRule] = DictationSettings.defaultAppRules
    ) {
        self.triggerKey = triggerKey
        self.triggerBehavior = triggerBehavior
        self.speechEngine = speechEngine
        self.language = language
        self.defaultProfile = defaultProfile
        self.indicatorStyle = indicatorStyle
        self.indicatorSize = indicatorSize
        self.showLivePreviewInPill = showLivePreviewInPill
        self.repasteLastShortcut = repasteLastShortcut
        self.allowSpokenPunctuation = allowSpokenPunctuation
        self.autoParagraphs = autoParagraphs
        self.allowMultilineTerminalPaste = allowMultilineTerminalPaste
        self.unloadSTTWhenIdle = unloadSTTWhenIdle
        self.keepMicPrimedForBluetooth = keepMicPrimedForBluetooth
        self.microphoneRouting = microphoneRouting
        self.enableAirPodsHighStereo = enableAirPodsHighStereo
        self.airPodsInstantMic = airPodsInstantMic
        self.enableStageBLocalPolish = enableStageBLocalPolish
        self.stageBModelPath = stageBModelPath
        self.rewriteBackend = rewriteBackend
        self.cloudPreset = cloudPreset
        self.cloudModelID = cloudModelID
        self.cloudBaseURL = cloudBaseURL
        self.cloudThinkingLevel = cloudThinkingLevel
        self.cloudSendContextHints = cloudSendContextHints
        self.cloudAllowQuickEdit = cloudAllowQuickEdit
        self.cloudSendAllProse = cloudSendAllProse
        self.cloudBlockedBundleIDs = cloudBlockedBundleIDs
        self.playSubtleSounds = playSubtleSounds
        self.openSilentlyInMenuBar = openSilentlyInMenuBar
        self.showMenuBarIcon = showMenuBarIcon
        self.autoPauseMediaWhileDictating = autoPauseMediaWhileDictating
        self.enableVoiceQuickEdit = enableVoiceQuickEdit
        self.appProfileRules = appProfileRules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.triggerKey = try c.decodeIfPresent(TriggerKey.self, forKey: .triggerKey) ?? .rightOption
        self.triggerBehavior = try c.decodeIfPresent(TriggerBehavior.self, forKey: .triggerBehavior) ?? .holdToTalk
        self.speechEngine = try c.decodeIfPresent(SpeechEngineMode.self, forKey: .speechEngine) ?? .cohere2B
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.defaultProfile = try c.decodeIfPresent(StyleProfileKind.self, forKey: .defaultProfile) ?? .casual
        self.indicatorStyle = try c.decodeIfPresent(IndicatorStyle.self, forKey: .indicatorStyle) ?? .notchPill
        self.indicatorSize = try c.decodeIfPresent(IndicatorSize.self, forKey: .indicatorSize) ?? .standard
        self.showLivePreviewInPill = try c.decodeIfPresent(Bool.self, forKey: .showLivePreviewInPill) ?? true
        self.repasteLastShortcut = try c.decodeIfPresent(RepasteShortcut.self, forKey: .repasteLastShortcut) ?? .commandShiftV
        self.allowSpokenPunctuation = try c.decodeIfPresent(Bool.self, forKey: .allowSpokenPunctuation) ?? true
        self.autoParagraphs = try c.decodeIfPresent(Bool.self, forKey: .autoParagraphs) ?? true
        self.allowMultilineTerminalPaste = try c.decodeIfPresent(Bool.self, forKey: .allowMultilineTerminalPaste) ?? false
        self.unloadSTTWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .unloadSTTWhenIdle) ?? true
        self.keepMicPrimedForBluetooth = try c.decodeIfPresent(Bool.self, forKey: .keepMicPrimedForBluetooth) ?? false
        self.microphoneRouting = try c.decodeIfPresent(MicrophoneRoutingMode.self, forKey: .microphoneRouting) ?? .automatic
        self.enableAirPodsHighStereo = try c.decodeIfPresent(Bool.self, forKey: .enableAirPodsHighStereo) ?? true
        self.airPodsInstantMic = try c.decodeIfPresent(Bool.self, forKey: .airPodsInstantMic) ?? true
        self.enableStageBLocalPolish = try c.decodeIfPresent(Bool.self, forKey: .enableStageBLocalPolish) ?? false
        self.stageBModelPath = try c.decodeIfPresent(String.self, forKey: .stageBModelPath)
        self.rewriteBackend = try c.decodeIfPresent(RewriteBackendKind.self, forKey: .rewriteBackend) ?? .local
        let decodedPreset = try c.decodeIfPresent(CloudProviderPreset.self, forKey: .cloudPreset) ?? .geminiFlashLite
        self.cloudPreset = decodedPreset
        self.cloudModelID = try c.decodeIfPresent(String.self, forKey: .cloudModelID) ?? decodedPreset.defaultModelID
        self.cloudBaseURL = try c.decodeIfPresent(String.self, forKey: .cloudBaseURL) ?? decodedPreset.defaultBaseURL
        self.cloudThinkingLevel = try c.decodeIfPresent(String.self, forKey: .cloudThinkingLevel) ?? decodedPreset.defaultThinkingLevel
        self.cloudSendContextHints = try c.decodeIfPresent(Bool.self, forKey: .cloudSendContextHints) ?? false
        self.cloudAllowQuickEdit = try c.decodeIfPresent(Bool.self, forKey: .cloudAllowQuickEdit) ?? false
        self.cloudSendAllProse = try c.decodeIfPresent(Bool.self, forKey: .cloudSendAllProse) ?? false
        self.cloudBlockedBundleIDs = try c.decodeIfPresent([String].self, forKey: .cloudBlockedBundleIDs) ?? DictationSettings.defaultCloudBlockedBundleIDs
        self.playSubtleSounds = try c.decodeIfPresent(Bool.self, forKey: .playSubtleSounds) ?? true
        self.openSilentlyInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .openSilentlyInMenuBar) ?? true
        self.showMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? false
        self.autoPauseMediaWhileDictating = try c.decodeIfPresent(Bool.self, forKey: .autoPauseMediaWhileDictating) ?? false
        self.enableVoiceQuickEdit = try c.decodeIfPresent(Bool.self, forKey: .enableVoiceQuickEdit) ?? true
        self.appProfileRules = try c.decodeIfPresent([AppProfileRule].self, forKey: .appProfileRules) ?? DictationSettings.defaultAppRules
    }

    public static let defaultCloudBlockedBundleIDs: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.Passwords"
    ]

    public static let defaultAppRules: [AppProfileRule] = [
        AppProfileRule(bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", profile: .casual),
        AppProfileRule(bundleIdentifier: "com.tinyspeck.slackmacgap", appName: "Slack", profile: .casual),
        AppProfileRule(bundleIdentifier: "com.hnc.Discord", appName: "Discord", profile: .casual),
        AppProfileRule(bundleIdentifier: "com.apple.mail", appName: "Mail", profile: .professional),
        AppProfileRule(bundleIdentifier: "com.apple.Notes", appName: "Notes", profile: .professional),
        AppProfileRule(bundleIdentifier: "com.microsoft.VSCode", appName: "VS Code", profile: .code),
        AppProfileRule(bundleIdentifier: "com.todesktop.230313mzl4w4u92", appName: "Cursor", profile: .code),
        AppProfileRule(bundleIdentifier: "dev.zed.Zed", appName: "Zed", profile: .code),
        AppProfileRule(bundleIdentifier: "com.apple.dt.Xcode", appName: "Xcode", profile: .code),
        AppProfileRule(bundleIdentifier: "com.apple.Terminal", appName: "Terminal", profile: .terminal),
        AppProfileRule(bundleIdentifier: "com.googlecode.iterm2", appName: "iTerm2", profile: .terminal),
        AppProfileRule(bundleIdentifier: "dev.warp.Warp-Stable", appName: "Warp", profile: .terminal),
        AppProfileRule(bundleIdentifier: "com.mitchellh.ghostty", appName: "Ghostty", profile: .terminal)
    ]

    public func resolvedProfile(for context: TargetContext) -> StyleProfileKind {
        if context.isEmbeddedTerminal || TerminalSanitizer.isStandaloneTerminal(bundleIdentifier: context.bundleIdentifier) {
            return .terminal
        }
        if let exact = appProfileRules.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(context.bundleIdentifier) == .orderedSame }) {
            return exact.profile
        }
        return defaultProfile
    }
}

// MARK: - Live UI / Orchestrator State

public enum DictationPhase: Sendable, Hashable {
    case idle
    case listening(handsFree: Bool)
    case transcribing
    case polishing
    case notice(message: String, canCopy: Bool, isWarning: Bool)
    case cancelRecovery(timeoutSeconds: Double)
}

public struct CleanupResult: Sendable, Hashable {
    public let finalText: String
    public let preCorrectionText: String
    public let stageAFallback: String
    public let matchedSnippet: Bool
    public let usedStageB: Bool
    public let stageCRejected: Bool
    public let stageCRejectionReason: String?
    public let elapsedMs: Double

    public init(
        finalText: String,
        preCorrectionText: String,
        stageAFallback: String,
        matchedSnippet: Bool = false,
        usedStageB: Bool = false,
        stageCRejected: Bool = false,
        stageCRejectionReason: String? = nil,
        elapsedMs: Double = 0
    ) {
        self.finalText = finalText
        self.preCorrectionText = preCorrectionText
        self.stageAFallback = stageAFallback
        self.matchedSnippet = matchedSnippet
        self.usedStageB = usedStageB
        self.stageCRejected = stageCRejected
        self.stageCRejectionReason = stageCRejectionReason
        self.elapsedMs = elapsedMs
    }
}

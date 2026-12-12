import Foundation
import FlowCore

// MARK: - Private Owner-Only API Key Storage (0600 File, Zero macOS Keychain Prompts)

public protocol APIKeyProviding: Sendable {
    func loadKey() -> String?
    @discardableResult func saveKey(_ key: String) -> Bool
    @discardableResult func deleteKey() -> Bool
}

/// Stores the optional BYOK cloud API key inside Scribe's `0700` Application Support directory
/// in a dedicated `0600` (owner read/write only) file cached in memory.
/// Intentionally avoids macOS legacy login Keychain ACLs, which re-prompt for the user's Mac
/// password on every unsigned/rebuilt binary and trigger SecurityAgent Secure Input mid-dictation.
public final class KeychainAPIKeyStore: APIKeyProviding, @unchecked Sendable {
    public static let shared = KeychainAPIKeyStore()

    private let lock = NSLock()
    private let fileURL: URL
    private var cachedKey: String?
    private var hasLoadedFromDisk: Bool = false

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let paths = CadencePaths()
            self.fileURL = paths.rootURL.appendingPathComponent("cloud-api-key", isDirectory: false)
        }
    }

    public func loadKey() -> String? {
        lock.withLock {
            if hasLoadedFromDisk {
                return cachedKey
            }
            hasLoadedFromDisk = true
            guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                cachedKey = nil
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            cachedKey = trimmed.isEmpty ? nil : trimmed
            return cachedKey
        }
    }

    @discardableResult
    public func saveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return deleteKey()
        }
        return lock.withLock {
            do {
                let dir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                let data = Data(trimmed.utf8)
                try data.write(to: fileURL, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                cachedKey = trimmed
                hasLoadedFromDisk = true
                return true
            } catch {
                return false
            }
        }
    }

    @discardableResult
    public func deleteKey() -> Bool {
        lock.withLock {
            cachedKey = nil
            hasLoadedFromDisk = true
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return true
        }
    }
}

// MARK: - Cloud Configuration

public struct CloudCleanupConfiguration: Sendable, Equatable {
    public var preset: CloudProviderPreset
    public var modelID: String
    public var baseURL: String
    public var thinkingLevel: String
    public var sendContextHints: Bool
    public var allowQuickEdit: Bool
    public var blockedBundleIDs: Set<String>

    public init(
        preset: CloudProviderPreset = .geminiFlashLite,
        modelID: String = CloudProviderPreset.geminiFlashLite.defaultModelID,
        baseURL: String = CloudProviderPreset.geminiFlashLite.defaultBaseURL,
        thinkingLevel: String = CloudProviderPreset.geminiFlashLite.defaultThinkingLevel,
        sendContextHints: Bool = false,
        allowQuickEdit: Bool = false,
        blockedBundleIDs: [String] = DictationSettings.defaultCloudBlockedBundleIDs
    ) {
        self.preset = preset
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.thinkingLevel = thinkingLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.sendContextHints = sendContextHints
        self.allowQuickEdit = allowQuickEdit
        self.blockedBundleIDs = Set(blockedBundleIDs.map { $0.lowercased() })
    }

    public init(settings: DictationSettings) {
        self.init(
            preset: settings.cloudPreset,
            modelID: settings.cloudModelID,
            baseURL: settings.cloudBaseURL,
            thinkingLevel: settings.cloudThinkingLevel,
            sendContextHints: settings.cloudSendContextHints,
            allowQuickEdit: settings.cloudAllowQuickEdit,
            blockedBundleIDs: settings.cloudBlockedBundleIDs
        )
    }

    public var apiStyle: CloudAPIStyle { preset.apiStyle }

    public func isBlocked(bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        return blockedBundleIDs.contains(bundleIdentifier.lowercased())
    }
}

// MARK: - Cloud Cleanup Client (Gemini Native + OpenAI-Compatible BYOK)

public actor CloudCleanupClient: CleanupLLMClient {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let keyProvider: any APIKeyProviding
    private let dataLoader: DataLoader
    private var config: CloudCleanupConfiguration
    private var rateLimitCooldownUntil: ContinuousClock.Instant?

    public init(
        config: CloudCleanupConfiguration = CloudCleanupConfiguration(),
        keyProvider: any APIKeyProviding = KeychainAPIKeyStore.shared,
        dataLoader: DataLoader? = nil
    ) {
        self.config = config
        self.keyProvider = keyProvider
        if let dataLoader {
            self.dataLoader = dataLoader
        } else {
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.waitsForConnectivity = false
            sessionConfig.httpShouldUsePipelining = false
            sessionConfig.httpMaximumConnectionsPerHost = 2
            sessionConfig.timeoutIntervalForRequest = 10.0
            sessionConfig.timeoutIntervalForResource = 12.0
            let session = URLSession(configuration: sessionConfig)
            self.dataLoader = { req in
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw RuntimeError.requestFailed("Non-HTTP response from cloud provider")
                }
                return (data, http)
            }
        }
    }

    public func updateConfiguration(_ next: CloudCleanupConfiguration) {
        self.config = next
    }

    public var isConfiguredAndAvailable: Bool {
        guard !config.modelID.isEmpty,
              Self.validatedBaseURL(config.baseURL) != nil,
              let key = keyProvider.loadKey(), !key.isEmpty else {
            return false
        }
        return true
    }

    public var isInRateLimitCooldown: Bool {
        guard let until = rateLimitCooldownUntil else { return false }
        if ContinuousClock.now < until {
            return true
        }
        rateLimitCooldownUntil = nil
        return false
    }

    private func recordRateLimitCooldown(from response: HTTPURLResponse) {
        let retrySec: Double = {
            if let raw = response.value(forHTTPHeaderField: "Retry-After"), let v = Double(raw), v > 0 {
                return min(15.0, max(5.0, v))
            }
            if let raw = response.value(forHTTPHeaderField: "x-ratelimit-reset-requests-minute"), let v = Double(raw), v > 0 {
                return min(15.0, max(5.0, v))
            }
            return 12.0
        }()
        rateLimitCooldownUntil = ContinuousClock.now.advanced(by: .milliseconds(Int64(retrySec * 1000)))
        DiagnosticLogger.shared.warn("cleanup", "cloud.rate_limit.cooldown", fields: [
            "seconds": String(format: "%.1f", retrySec)
        ])
    }

    public var prefersAlwaysOnProseCleanup: Bool { true }

    public func recommendedTimeoutMs(forWordCount wordCount: Int) async -> Int {
        // Generous enough for cloud RTT + long prompts (130+ words), fast enough to fail over cleanly if offline.
        let base: Int
        if config.preset == .cerebras {
            base = 2_000
        } else if config.apiStyle == .gemini && config.thinkingLevel != "off" {
            base = 2_800
        } else {
            base = 1_800
        }
        return min(5_500, base + wordCount * 10)
    }

    public func prewarm() async {
        // Cloud endpoints need no resident GPU memory or local process startup.
    }

    public func shutdown() async {}

    public func clean(_ request: StageBCleanupRequest) async throws -> String {
        guard !request.isSecureOrUnverified else {
            throw RuntimeError.requestFailed("Blocked cloud request for secure or unverified field")
        }
        guard !config.isBlocked(bundleIdentifier: request.bundleIdentifier) else {
            throw RuntimeError.requestFailed("Cloud cleanup is blocked for \(request.bundleIdentifier)")
        }

        let sanitizedRequest = config.sendContextHints
            ? request
            : StageBCleanupRequest(
                text: request.text,
                profile: request.profile,
                dictionary: request.dictionary,
                contextIdentifiers: [],
                maxTokens: request.maxTokens,
                timeoutMs: request.timeoutMs,
                bundleIdentifier: request.bundleIdentifier,
                isSecureOrUnverified: request.isSecureOrUnverified,
                autoParagraphs: request.autoParagraphs
            )

        let prompts = CleanupPipeline.buildStageBPromptMessages(request: sanitizedRequest)
        return try await sendJSONCompletion(
            systemPrompt: prompts.system,
            userPrompt: prompts.user,
            schemaFieldName: "cleaned",
            temperature: 0.0,
            maxTokens: sanitizedRequest.maxTokens,
            timeoutMs: sanitizedRequest.timeoutMs
        )
    }

    public func quickEdit(_ request: VoiceQuickEditRequest) async throws -> String {
        guard config.allowQuickEdit else {
            throw RuntimeError.requestFailed("Cloud Quick-edit is disabled in settings")
        }
        guard !request.isSecureOrUnverified else {
            throw RuntimeError.requestFailed("Blocked cloud Quick-edit for secure or unverified field")
        }
        guard !config.isBlocked(bundleIdentifier: request.bundleIdentifier) else {
            throw RuntimeError.requestFailed("Cloud Quick-edit is blocked for \(request.bundleIdentifier)")
        }
        let prompts = VoiceQuickEdit.buildPromptMessages(request: request)
        return try await sendJSONCompletion(
            systemPrompt: prompts.system,
            userPrompt: prompts.user,
            schemaFieldName: "edited",
            temperature: 0.1,
            maxTokens: request.maxTokens,
            timeoutMs: request.timeoutMs
        )
    }

    /// Runs a tiny live ping against the configured cloud model and returns round-trip latency in milliseconds.
    public func testConnection() async throws -> (latencyMs: Double, sampleOutput: String) {
        let started = ContinuousClock.now
        let req = StageBCleanupRequest(
            text: "um can you generate ten different? Name ideas.",
            profile: .casual,
            dictionary: [],
            contextIdentifiers: [],
            maxTokens: 64,
            timeoutMs: 8_000,
            bundleIdentifier: "com.parker.cadence.test",
            isSecureOrUnverified: false
        )
        let raw = try await clean(req)
        guard let extracted = CleanupPipeline.extractCleanedJSON(raw), !extracted.isEmpty else {
            throw RuntimeError.requestFailed("Model replied without valid JSON: \(String(raw.prefix(120)))")
        }
        let d = started.duration(to: ContinuousClock.now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        return (ms, extracted)
    }

    // MARK: - HTTP Transport

    private func sendJSONCompletion(
        systemPrompt: String,
        userPrompt: String,
        schemaFieldName: String,
        temperature: Double,
        maxTokens: Int,
        timeoutMs: Int
    ) async throws -> String {
        guard let apiKey = keyProvider.loadKey(), !apiKey.isEmpty else {
            throw RuntimeError.requestFailed("No cloud API key saved")
        }
        guard !config.modelID.isEmpty else {
            throw RuntimeError.requestFailed("No cloud model ID configured")
        }
        guard let baseURL = Self.validatedBaseURL(config.baseURL) else {
            throw RuntimeError.requestFailed("Cloud endpoint must be a valid HTTPS URL")
        }

        switch config.apiStyle {
        case .gemini:
            return try await sendGeminiRequest(
                baseURL: baseURL,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schemaFieldName: schemaFieldName,
                temperature: temperature,
                maxTokens: maxTokens,
                timeoutMs: timeoutMs,
                includeThinkingConfig: true
            )
        case .openAICompatible:
            return try await sendOpenAIRequest(
                baseURL: baseURL,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                temperature: temperature,
                maxTokens: maxTokens,
                timeoutMs: timeoutMs,
                includeReasoningControls: true
            )
        }
    }

    private func sendGeminiRequest(
        baseURL: URL,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        schemaFieldName: String,
        temperature: Double,
        maxTokens: Int,
        timeoutMs: Int,
        includeThinkingConfig: Bool
    ) async throws -> String {
        let cleanedModel = config.modelID
            .replacingOccurrences(of: "models/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = baseURL
            .appendingPathComponent("models")
            .appendingPathComponent("\(cleanedModel):generateContent")

        var genConfig: [String: Any] = [
            "temperature": temperature,
            "maxOutputTokens": maxTokens,
            "responseMimeType": "application/json",
            "responseSchema": [
                "type": "OBJECT",
                "properties": [
                    schemaFieldName: ["type": "STRING"]
                ],
                "required": [schemaFieldName]
            ]
        ]

        if includeThinkingConfig {
            let modelLower = cleanedModel.lowercased()
            if modelLower.contains("gemini-4") {
                let mappedLevel: String
                switch config.thinkingLevel {
                case "medium": mappedLevel = "MEDIUM"
                case "high": mappedLevel = "HIGH"
                default: mappedLevel = "LOW"
                }
                genConfig["thinkingConfig"] = ["thinkingLevel": mappedLevel]
            } else if modelLower.contains("gemini-3") || modelLower.contains("gemini-2.5") {
                switch config.thinkingLevel {
                case "low":
                    genConfig["thinkingConfig"] = ["thinkingBudget": 256]
                case "medium":
                    genConfig["thinkingConfig"] = ["thinkingBudget": 1024]
                default:
                    genConfig["thinkingConfig"] = ["thinkingBudget": 0]
                }
            }
        }

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": userPrompt]]
                ]
            ],
            "generationConfig": genConfig
        ]

        var urlReq = URLRequest(url: endpoint)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = max(0.5, Double(timeoutMs) / 1000.0)
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, http) = try await dataLoader(urlReq)
        if http.statusCode == 400 && includeThinkingConfig {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            if errBody.lowercased().contains("thinking") {
                return try await sendGeminiRequest(
                    baseURL: baseURL,
                    apiKey: apiKey,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    schemaFieldName: schemaFieldName,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    timeoutMs: timeoutMs,
                    includeThinkingConfig: false
                )
            }
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 429 {
                recordRateLimitCooldown(from: http)
            }
            throw RuntimeError.requestFailed(Self.safeHTTPStatusMessage(provider: "Gemini API", statusCode: http.statusCode))
        }

        return try Self.extractGeminiText(from: data)
    }

    private func sendOpenAIRequest(
        baseURL: URL,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        temperature: Double,
        maxTokens: Int,
        timeoutMs: Int,
        includeReasoningControls: Bool
    ) async throws -> String {
        let endpoint: URL
        if baseURL.path.hasSuffix("/chat/completions") {
            endpoint = baseURL
        } else {
            endpoint = baseURL.appendingPathComponent("chat/completions")
        }

        let isCerebras = (config.preset == .cerebras) || (baseURL.host?.lowercased().contains("cerebras.ai") == true)
        let modelLower = config.modelID.lowercased()
        let isReasoningModel = modelLower.contains("gpt-oss") || modelLower.contains("qwen-3.8") || modelLower.hasPrefix("o1") || modelLower.hasPrefix("o3") || modelLower.hasPrefix("o4")

        var payload: [String: Any] = [
            "model": config.modelID,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ],
            "temperature": temperature,
            "response_format": ["type": "json_object"]
        ]

        if isCerebras || isReasoningModel {
            // Reasoning models count internal reasoning tokens against `max_completion_tokens` —
            // give enough headroom so brief `low` reasoning never truncates the JSON output!
            let completionBudget = isReasoningModel ? max(512, maxTokens + 384) : maxTokens
            payload["max_completion_tokens"] = completionBudget
            if includeReasoningControls && isReasoningModel {
                if modelLower.contains("qwen-3.8") && config.thinkingLevel == "off" {
                    payload["disable_reasoning"] = true
                } else {
                    let effort: String
                    switch config.thinkingLevel {
                    case "medium": effort = "medium"
                    case "high": effort = "high"
                    default: effort = "low"
                    }
                    payload["reasoning_effort"] = effort
                }
            }
        } else {
            payload["max_tokens"] = maxTokens
        }

        var urlReq = URLRequest(url: endpoint)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = max(0.5, Double(timeoutMs) / 1000.0)
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, http) = try await dataLoader(urlReq)
        if http.statusCode == 400 && includeReasoningControls && isReasoningModel {
            let errBody = (String(data: data, encoding: .utf8) ?? "").lowercased()
            if errBody.contains("reasoning") || errBody.contains("unknown") {
                return try await sendOpenAIRequest(
                    baseURL: baseURL,
                    apiKey: apiKey,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    timeoutMs: timeoutMs,
                    includeReasoningControls: false
                )
            }
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 429 {
                recordRateLimitCooldown(from: http)
            }
            throw RuntimeError.requestFailed(Self.safeHTTPStatusMessage(provider: "Cloud API", statusCode: http.statusCode))
        }

        return try Self.extractOpenAIText(from: data)
    }

    // MARK: - URL & Response Parsing Helpers

    public static func validatedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return url
        }
        return nil
    }

    public static func extractGeminiText(from data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw RuntimeError.requestFailed("Unexpected Gemini response format")
        }
        // Prefer non-thought parts (Gemini reasoning models mark internal thinking parts with `"thought": true`)
        let visibleTexts: [String] = parts.compactMap { part in
            if let isThought = part["thought"] as? Bool, isThought {
                return nil
            }
            return part["text"] as? String
        }
        let joined = visibleTexts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw RuntimeError.requestFailed("Empty text response from Gemini")
        }
        return joined
    }

    public static func extractOpenAIText(from data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw RuntimeError.requestFailed("Unexpected OpenAI-compatible response format")
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RuntimeError.requestFailed("Empty text response from cloud provider")
        }
        return trimmed
    }

    /// Privacy-safe fixed-category HTTP error descriptions (never echoes raw provider body / user text!).
    private static func safeHTTPStatusMessage(provider: String, statusCode: Int) -> String {
        switch statusCode {
        case 400: return "\(provider) HTTP 400 (bad request)"
        case 401: return "\(provider) HTTP 401 (check API key)"
        case 403: return "\(provider) HTTP 403 (access denied)"
        case 404: return "\(provider) HTTP 404 (check model ID)"
        case 408: return "\(provider) HTTP 408 (timeout)"
        case 429: return "\(provider) HTTP 429 (rate limited)"
        case 500...599: return "\(provider) HTTP \(statusCode) (provider unavailable)"
        default: return "\(provider) HTTP \(statusCode)"
        }
    }

    static func safeErrorCategory(for error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut: return "timeout"
            case .cancelled: return "cancelled"
            case .notConnectedToInternet, .networkConnectionLost: return "offline"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "unreachable"
            default: return "url_\(urlErr.code.rawValue)"
            }
        }
        let desc = error.localizedDescription
        if let range = desc.range(of: #"HTTP \d{3}"#, options: .regularExpression) {
            return String(desc[range]).replacingOccurrences(of: " ", with: "_").lowercased()
        }
        if desc.lowercased().contains("blocked") { return "blocked" }
        if desc.lowercased().contains("not configured") || desc.lowercased().contains("api key") { return "unconfigured" }
        return "provider_error"
    }
}

// MARK: - Local / Cloud Router with Silent Local Fallback

public actor RoutedCleanupClient: CleanupLLMClient {
    private let localClient: any CleanupLLMClient
    private let cloudClient: CloudCleanupClient
    private var backend: RewriteBackendKind = .local
    private var cloudConfig: CloudCleanupConfiguration = CloudCleanupConfiguration()

    public init(localClient: any CleanupLLMClient, cloudClient: CloudCleanupClient) {
        self.localClient = localClient
        self.cloudClient = cloudClient
    }

    public func updateSettings(_ settings: DictationSettings) async {
        self.backend = settings.rewriteBackend
        let nextCloud = CloudCleanupConfiguration(settings: settings)
        self.cloudConfig = nextCloud
        await cloudClient.updateConfiguration(nextCloud)
        if settings.rewriteBackend == .cloud {
            // Release resident local GGUF memory when user switches to Cloud!
            await localClient.shutdown()
        }
    }

    public var isConfiguredAndAvailable: Bool {
        get async {
            switch backend {
            case .local:
                return await localClient.isConfiguredAndAvailable
            case .cloud:
                return await cloudClient.isConfiguredAndAvailable
            }
        }
    }

    public var isQuickEditAvailable: Bool {
        get async {
            switch backend {
            case .local:
                return await localClient.isConfiguredAndAvailable
            case .cloud:
                if cloudConfig.allowQuickEdit, await cloudClient.isConfiguredAndAvailable {
                    return true
                }
                return await localClient.isConfiguredAndAvailable
            }
        }
    }

    public var isInRateLimitCooldown: Bool {
        get async {
            guard backend == .cloud else { return false }
            return await cloudClient.isInRateLimitCooldown
        }
    }

    public var prefersAlwaysOnProseCleanup: Bool { true }

    public func recommendedTimeoutMs(forWordCount wordCount: Int) async -> Int {
        switch backend {
        case .cloud:
            if await cloudClient.isConfiguredAndAvailable {
                return await cloudClient.recommendedTimeoutMs(forWordCount: wordCount)
            }
            return await localClient.recommendedTimeoutMs(forWordCount: wordCount)
        case .local:
            return await localClient.recommendedTimeoutMs(forWordCount: wordCount)
        }
    }

    public func prewarm() async {
        // Never prewarm the heavy 2 GB local GGUF on key-down — local dictation cleanup uses the 30 MB
        // Hex V3 CoreML tagger, while local Quick-Edit loads GGUF on demand within its 8s budget.
        if backend == .cloud {
            await cloudClient.prewarm()
        }
    }

    public func clean(_ request: StageBCleanupRequest) async throws -> String {
        switch backend {
        case .local:
            return try await localClient.clean(request)
        case .cloud:
            let cloudAllowedForRequest = !request.isSecureOrUnverified
                && !cloudConfig.isBlocked(bundleIdentifier: request.bundleIdentifier)
            guard cloudAllowedForRequest else {
                throw RuntimeError.requestFailed("Cloud cleanup skipped for blocked app or unverified field")
            }
            guard await cloudClient.isConfiguredAndAvailable else {
                throw RuntimeError.requestFailed("Cloud cleanup API key or endpoint is not configured")
            }
            do {
                return try await cloudClient.clean(request)
            } catch {
                DiagnosticLogger.shared.warn("cleanup", "cloud.clean.fallback", fields: [
                    "category": CloudCleanupClient.safeErrorCategory(for: error)
                ])
                throw error
            }
        }
    }

    public func quickEdit(_ request: VoiceQuickEditRequest) async throws -> String {
        switch backend {
        case .local:
            return try await localClient.quickEdit(request)
        case .cloud:
            let cloudAllowed = cloudConfig.allowQuickEdit
                && !request.isSecureOrUnverified
                && !cloudConfig.isBlocked(bundleIdentifier: request.bundleIdentifier)
            if cloudAllowed, await cloudClient.isConfiguredAndAvailable {
                do {
                    return try await cloudClient.quickEdit(request)
                } catch {
                    DiagnosticLogger.shared.warn("quickedit", "cloud.failed.fallback_local", fields: [
                        "category": CloudCleanupClient.safeErrorCategory(for: error)
                    ])
                    if await localClient.isConfiguredAndAvailable {
                        return try await localClient.quickEdit(request)
                    }
                    throw error
                }
            }
            return try await localClient.quickEdit(request)
        }
    }

    public func shutdown() async {
        await localClient.shutdown()
        await cloudClient.shutdown()
    }
}

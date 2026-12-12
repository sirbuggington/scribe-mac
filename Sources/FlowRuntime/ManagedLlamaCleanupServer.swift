import Foundation
import Darwin
import FlowCore

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional opt-in Stage B local LLM cleanup server managed via `/opt/homebrew/bin/llama-server`
/// launched under `cadence_llama_supervisor.py` (parent-death stdin Pipe() watchdog),
/// authenticated strictly with `LLAMA_API_KEY` env var (never CLI argv), enforcing a 6 GB GGUF size cap,
/// Swift-owned 15-minute idle termination, and startup kernel `p_starttime`-verified stale-PID reaping.
public actor ManagedLlamaCleanupServer: CleanupLLMClient {
    public static let maxAllowedModelBytes: Int64 = 6 * 1_073_741_824 // 6 GB cap excludes 14–25 GB chat weights

    private final class ActiveBox: @unchecked Sendable {
        private let lock = NSLock()
        private var record: PIDRecord?
        private var stdinHandle: FileHandle?

        func set(record: PIDRecord?, stdinHandle: FileHandle?) {
            lock.withLock {
                self.record = record
                self.stdinHandle = stdinHandle
            }
        }

        func snapshot() -> PIDRecord? {
            lock.withLock { record }
        }

        func closeAndTake() -> PIDRecord? {
            let (r, h) = lock.withLock { () -> (PIDRecord?, FileHandle?) in
                let rec = record
                let fh = stdinHandle
                record = nil
                stdinHandle = nil
                return (rec, fh)
            }
            try? h?.close()
            return r
        }
    }

    private let paths: CadencePaths
    private let idleExitSeconds: Double
    private let ownsPIDFile: Bool
    private nonisolated let pidFileURL: URL
    private nonisolated let activeBox = ActiveBox()

    private var modelPath: String?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stderrHandle: FileHandle?
    private var stderrBuffer: BoundedStderrBuffer?
    private var port: Int = 0
    private var apiKey: String = ""
    private var isReady: Bool = false
    private var launchGeneration: UInt64 = 0
    private var inFlightLaunch: (generation: UInt64, task: Task<(URL, String), Error>)?
    private var idleExitTask: Task<Void, Never>?

    public init(
        paths: CadencePaths = CadencePaths(),
        modelPath: String? = nil,
        idleExitSeconds: Double = 900.0, // 15 minutes
        cleanStaleOnInit: Bool = true,
        ownsPIDFile: Bool = true
    ) {
        self.paths = paths
        self.modelPath = modelPath
        self.idleExitSeconds = max(30.0, idleExitSeconds)
        self.ownsPIDFile = ownsPIDFile
        self.pidFileURL = paths.llamaPIDURL
        if cleanStaleOnInit && ownsPIDFile {
            ProcessLifecycle.cleanupStalePIDFile(at: paths.llamaPIDURL)
        }
    }

    public func cleanupStalePIDIfNeeded() {
        if ownsPIDFile {
            ProcessLifecycle.cleanupStalePIDFile(at: pidFileURL)
        }
    }

    public func setModelPath(_ path: String?) async {
        let normalized = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (normalized?.isEmpty == false) ? normalized : nil
        if next != modelPath {
            modelPath = next
            await shutdown()
        }
    }

    private func resolvedModelPath() -> String? {
        if let explicit = modelPath, FileManager.default.fileExists(atPath: explicit) {
            return explicit
        }
        // Auto-discover any compact (<= 6 GB) local GGUF inside Cadence/models/ (e.g. Qwen2.5-3B for Quick-edit)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: paths.modelsURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let candidates = items
            .filter { $0.pathExtension.lowercased() == "gguf" }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        for url in candidates {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
               size > 0, size <= Self.maxAllowedModelBytes {
                return url.path
            }
        }
        return nil
    }

    public var isConfiguredAndAvailable: Bool {
        guard let activePath = resolvedModelPath(), FileManager.default.fileExists(atPath: activePath) else { return false }
        guard RuntimeAssets.discoverLlamaServer() != nil else { return false }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: activePath),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > Self.maxAllowedModelBytes {
            return false
        }
        return true
    }

    public var prefersAlwaysOnProseCleanup: Bool { true }

    public func recommendedTimeoutMs(forWordCount wordCount: Int) async -> Int {
        min(3_500, 950 + wordCount * 6)
    }

    public var runningPID: Int32? {
        activeBox.snapshot()?.pid
    }

    public func prewarm() async {
        guard isConfiguredAndAvailable else { return }
        _ = try? await ensureRunning()
        rescheduleIdleExit()
    }

    public func clean(_ request: StageBCleanupRequest) async throws -> String {
        let (baseURL, token) = try await ensureRunning()
        rescheduleIdleExit()

        let prompts = CleanupPipeline.buildStageBPromptMessages(request: request)
        let endpoint = baseURL.appendingPathComponent("v1/chat/completions")

        struct Msg: Encodable { let role: String; let content: String }
        struct JSONSchemaFormat: Encodable {
            let type: String = "json_schema"
            let json_schema: SchemaWrapper
            struct SchemaWrapper: Encodable {
                let name: String = "cleaned_transcript"
                let strict: Bool = true
                let schema: SchemaDef = SchemaDef()
            }
            struct SchemaDef: Encodable {
                let type: String = "object"
                let properties: [String: Prop] = ["cleaned": Prop(type: "string")]
                let required: [String] = ["cleaned"]
                let additionalProperties: Bool = false
                struct Prop: Encodable { let type: String }
            }
        }
        struct Body: Encodable {
            let model: String
            let messages: [Msg]
            let temperature: Double
            let max_tokens: Int
            let cache_prompt: Bool
            let response_format: JSONSchemaFormat
        }
        struct Resp: Decodable {
            struct Choice: Decodable {
                struct ChoiceMsg: Decodable { let content: String? }
                let message: ChoiceMsg
            }
            let choices: [Choice]
        }

        var urlReq = URLRequest(url: endpoint)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = max(0.15, Double(request.timeoutMs) / 1000.0)
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlReq.httpBody = try JSONEncoder().encode(Body(
            model: "local-cleanup",
            messages: [
                Msg(role: "system", content: prompts.system),
                Msg(role: "user", content: prompts.user)
            ],
            temperature: 0.0,
            max_tokens: request.maxTokens,
            cache_prompt: true,
            response_format: JSONSchemaFormat(json_schema: .init())
        ))

        let (data, http) = try await LoopbackURLSession.shared.data(for: urlReq)
        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw RuntimeError.requestFailed("llama-server cleanup HTTP \(http.statusCode): \(errText)")
        }
        let parsed = try JSONDecoder().decode(Resp.self, from: data)
        guard let content = parsed.choices.first?.message.content, !content.isEmpty else {
            throw RuntimeError.requestFailed("Empty response from llama-server")
        }
        return content
    }

    public func quickEdit(_ request: VoiceQuickEditRequest) async throws -> String {
        let (baseURL, token) = try await ensureRunning()
        rescheduleIdleExit()

        let prompts = VoiceQuickEdit.buildPromptMessages(request: request)
        let endpoint = baseURL.appendingPathComponent("v1/chat/completions")

        struct Msg: Encodable { let role: String; let content: String }
        struct JSONSchemaFormat: Encodable {
            let type: String = "json_schema"
            let json_schema: SchemaWrapper
            struct SchemaWrapper: Encodable {
                let name: String = "edited_selection"
                let strict: Bool = true
                let schema: SchemaDef = SchemaDef()
            }
            struct SchemaDef: Encodable {
                let type: String = "object"
                let properties: [String: Prop] = ["edited": Prop(type: "string")]
                let required: [String] = ["edited"]
                let additionalProperties: Bool = false
                struct Prop: Encodable { let type: String }
            }
        }
        struct Body: Encodable {
            let model: String
            let messages: [Msg]
            let temperature: Double
            let max_tokens: Int
            let cache_prompt: Bool
            let response_format: JSONSchemaFormat
        }
        struct Resp: Decodable {
            struct Choice: Decodable {
                struct ChoiceMsg: Decodable { let content: String? }
                let message: ChoiceMsg
            }
            let choices: [Choice]
        }

        var urlReq = URLRequest(url: endpoint)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = max(1.0, Double(request.timeoutMs) / 1000.0)
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlReq.httpBody = try JSONEncoder().encode(Body(
            model: "local-quick-edit",
            messages: [
                Msg(role: "system", content: prompts.system),
                Msg(role: "user", content: prompts.user)
            ],
            temperature: 0.1,
            max_tokens: request.maxTokens,
            cache_prompt: true,
            response_format: JSONSchemaFormat(json_schema: .init())
        ))

        let (data, http) = try await LoopbackURLSession.shared.data(for: urlReq)
        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw RuntimeError.requestFailed("llama-server quick-edit HTTP \(http.statusCode): \(errText)")
        }
        let parsed = try JSONDecoder().decode(Resp.self, from: data)
        guard let content = parsed.choices.first?.message.content, !content.isEmpty else {
            throw RuntimeError.requestFailed("Empty quick-edit response from llama-server")
        }
        return content
    }

    public func ensureRunning() async throws -> (URL, String) {
        if let proc = process, proc.isRunning, isReady, port > 0, !apiKey.isEmpty {
            return (URL(string: "http://127.0.0.1:\(port)")!, apiKey)
        }
        if let pending = inFlightLaunch {
            return try await pending.task.value
        }

        await shutdown()

        guard let activeModelPath = resolvedModelPath(), FileManager.default.fileExists(atPath: activeModelPath) else {
            throw RuntimeError.modelMissing("No local 3B–4B GGUF model found for rewrite/quick-edit.")
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: activeModelPath),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > Self.maxAllowedModelBytes {
            throw RuntimeError.modelTooLarge(bytes: size, maxBytes: Self.maxAllowedModelBytes)
        }
        guard let llamaPath = RuntimeAssets.discoverLlamaServer() else {
            throw RuntimeError.serverUnavailable("/opt/homebrew/bin/llama-server not found.")
        }
        let chosenPort = ProcessLifecycle.findFreeLoopbackPort()
        guard chosenPort > 0 else {
            throw RuntimeError.serverUnavailable("Could not bind a free loopback port for llama-server.")
        }

        let token = ProcessLifecycle.generateAuthToken()
        let llamaArgs = [
            "-m", activeModelPath,
            "--host", "127.0.0.1",
            "--port", "\(chosenPort)",
            "-c", "4096",
            "--parallel", "1",
            "--temp", "0.0",
            "--flash-attn", "on",
            "--cache-type-k", "q8_0",
            "--cache-type-v", "q8_0",
            "--spec-type", "ngram-mod",
            "--offline",
            "--no-webui"
        ]

        let proc = Process()
        let supervisorPath = RuntimeAssets.discoverScript(named: "cadence_llama_supervisor.py", envKey: "CADENCE_LLAMA_SUPERVISOR")
        if let supervisorPath {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [supervisorPath, llamaPath] + llamaArgs
        } else {
            proc.executableURL = URL(fileURLWithPath: llamaPath)
            proc.arguments = llamaArgs
        }

        var env = ProcessInfo.processInfo.environment
        // Pass API key via environment (never CLI argv!)
        env["LLAMA_API_KEY"] = token
        proc.environment = env

        let inPipe = Pipe()
        proc.standardInput = inPipe
        let errPipe = Pipe()
        let errBuf = BoundedStderrBuffer()
        let readHandle = errPipe.fileHandleForReading
        readHandle.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil } else { errBuf.append(chunk) }
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        try proc.run()

        launchGeneration &+= 1
        let gen = launchGeneration
        self.process = proc
        self.stdinPipe = inPipe
        self.stderrHandle = readHandle
        self.stderrBuffer = errBuf
        self.port = chosenPort
        self.apiKey = token
        self.isReady = false

        if let rec = ProcessLifecycle.makeRecord(pid: proc.processIdentifier) {
            activeBox.set(record: rec, stdinHandle: inPipe.fileHandleForWriting)
            ProcessLifecycle.writePIDRecord(rec, to: pidFileURL)
        } else {
            activeBox.set(record: nil, stdinHandle: inPipe.fileHandleForWriting)
        }

        let baseURL = URL(string: "http://127.0.0.1:\(chosenPort)")!
        let task = Task<(URL, String), Error> {
            let deadline = Date().addingTimeInterval(30.0)
            while Date() < deadline {
                try Task.checkCancellation()
                if !proc.isRunning {
                    throw RuntimeError.serverUnavailable("llama-server exited early (\(proc.terminationStatus)): \(errBuf.tailString())")
                }
                var req = URLRequest(url: baseURL.appendingPathComponent("health"))
                req.timeoutInterval = 1.0
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                if let (_, http) = try? await LoopbackURLSession.shared.data(for: req), http.statusCode == 200 {
                    return (baseURL, token)
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw RuntimeError.serverUnavailable("Timed out waiting for llama-server: \(errBuf.tailString())")
        }
        self.inFlightLaunch = (gen, task)

        do {
            let result = try await task.value
            if self.launchGeneration == gen {
                self.isReady = true
                self.inFlightLaunch = nil
            }
            return result
        } catch {
            if self.launchGeneration == gen {
                self.inFlightLaunch = nil
                await self.shutdown()
            }
            throw error
        }
    }

    public func shutdown() async {
        launchGeneration &+= 1
        idleExitTask?.cancel()
        idleExitTask = nil
        inFlightLaunch?.task.cancel()
        inFlightLaunch = nil
        isReady = false

        stderrHandle?.readabilityHandler = nil
        stderrHandle = nil
        stderrBuffer = nil

        let procToStop = process
        process = nil
        stdinPipe = nil
        port = 0
        apiKey = ""

        let rec = activeBox.closeAndTake()
        if let proc = procToStop, proc.isRunning {
            proc.terminate()
            if let rec {
                let exited = await ProcessLifecycle.waitForExit(rec, timeoutSeconds: 1.5)
                if !exited && proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    _ = await ProcessLifecycle.waitForExit(rec, timeoutSeconds: 0.5)
                }
            }
        } else if let rec {
            await ProcessLifecycle.terminateVerifiedAsync(rec)
        }
        if ownsPIDFile {
            try? FileManager.default.removeItem(at: pidFileURL)
        }
    }

    public nonisolated func terminateSynchronously() {
        let ownRec = activeBox.closeAndTake()
        let rec = ownRec ?? (ownsPIDFile ? ProcessLifecycle.readPIDRecord(from: pidFileURL) : nil)
        if let rec {
            ProcessLifecycle.terminateVerifiedSync(rec, timeoutSeconds: 1.2)
        }
        if ownsPIDFile {
            try? FileManager.default.removeItem(at: pidFileURL)
        }
    }

    private func rescheduleIdleExit() {
        idleExitTask?.cancel()
        let delay = idleExitSeconds
        idleExitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.shutdown()
        }
    }
}

// MARK: - Compile- & Runtime-Gated macOS 26 Apple FoundationModels Adapter

public actor AppleFoundationModelsCleaner: CleanupLLMClient {
    public init() {}

    public var isConfiguredAndAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    public func prewarm() async {}
    public func shutdown() async {}

    public func clean(_ request: StageBCleanupRequest) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else {
                throw RuntimeError.serverUnavailable("Apple FoundationModels is not available on this Mac.")
            }
            let prompts = CleanupPipeline.buildStageBPromptMessages(request: request)
            let session = LanguageModelSession(instructions: prompts.system)
            let response = try await session.respond(to: prompts.user)
            return response.content
        }
        #endif
        throw RuntimeError.serverUnavailable("Apple FoundationModels requires macOS 26+ with Apple Intelligence enabled.")
    }
}

import Foundation
import Darwin
import FlowCore

/// App-owned, isolated Cohere Transcribe 2 (MLX) speech engine over persistent loopback HTTP/1.1 keep-alive
/// with parent-side stdin Pipe() EOF orphan protection, non-silent `/warm` compilation, memory-pressure unloading,
/// optional idle unload, and transparent disk-free `WhisperCLIFallback`.
public actor ManagedCohereServer: SpeechEngine {
    public struct Endpoint: Sendable, Hashable {
        public let baseURL: URL
        public let authToken: String
    }

    private final class ActiveProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var record: PIDRecord?
        private var stdinWriteHandle: FileHandle?

        func set(record: PIDRecord?, stdinHandle: FileHandle?) {
            lock.withLock {
                self.record = record
                self.stdinWriteHandle = stdinHandle
            }
        }

        func snapshot() -> PIDRecord? {
            lock.withLock { record }
        }

        func closeStdinAndTakeRecord() -> PIDRecord? {
            let (rec, fh) = lock.withLock { () -> (PIDRecord?, FileHandle?) in
                let r = record
                let h = stdinWriteHandle
                record = nil
                stdinWriteHandle = nil
                return (r, h)
            }
            try? fh?.close()
            return rec
        }
    }

    private let paths: CadencePaths
    private let whisperFallback: WhisperCLIFallback
    private let allowFallback: Bool
    private let ownsPIDFile: Bool
    private nonisolated let pidFileURL: URL
    private nonisolated let activeBox = ActiveProcessBox()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stderrHandle: FileHandle?
    private var stderrBuffer: BoundedStderrBuffer?
    private var port: Int = 0
    private var authToken: String = ""
    private var isReady: Bool = false
    private var warmedMode: SpeechEngineMode?
    private var warmedLanguage: String?
    private var launchGeneration: UInt64 = 0
    private var inFlightLaunch: (generation: UInt64, task: Task<Endpoint, Error>)?
    private var idleUnloadEnabled: Bool = true
    private var idleUnloadSeconds: Double = 300.0   // Stage 1: free ~2.6 GB GPU weights after 5 min idle
    private var idleExitSeconds: Double = 900.0     // Stage 2: exit Python helper completely (0 MB / ~0 W) after 15 min idle
    private var idleUnloadTask: Task<Void, Never>?
    private var idleExitTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    public init(
        paths: CadencePaths = CadencePaths(),
        allowFallback: Bool = true,
        cleanStaleOnInit: Bool = true,
        ownsPIDFile: Bool = true
    ) {
        self.paths = paths
        self.whisperFallback = WhisperCLIFallback(paths: paths)
        self.allowFallback = allowFallback
        self.ownsPIDFile = ownsPIDFile
        self.pidFileURL = paths.sttPIDURL
        if cleanStaleOnInit && ownsPIDFile {
            ProcessLifecycle.cleanupStalePIDFile(at: paths.sttPIDURL)
        }
    }

    public func cleanupStalePIDIfNeeded() {
        if ownsPIDFile {
            ProcessLifecycle.cleanupStalePIDFile(at: pidFileURL)
        }
    }

    public func configureIdleUnload(
        enabled: Bool,
        unloadAfterSeconds: Double = 300.0,
        exitAfterSeconds: Double = 900.0
    ) {
        self.idleUnloadEnabled = enabled
        self.idleUnloadSeconds = max(30.0, unloadAfterSeconds)
        self.idleExitSeconds = max(self.idleUnloadSeconds + 60.0, exitAfterSeconds)
        if !enabled {
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            idleExitTask?.cancel()
            idleExitTask = nil
        } else if let proc = process, proc.isRunning, isReady {
            rescheduleIdleUnloadIfNeeded()
        }
    }

    /// Starts observing macOS memory-pressure events (`.warning` / `.critical`) to automatically unload MLX weights.
    public func installMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { await self?.unload() }
        }
        source.resume()
        self.memoryPressureSource = source
    }

    public var runningPID: Int32? {
        activeBox.snapshot()?.pid
    }

    // MARK: SpeechEngine Protocol

    public func warm(mode: SpeechEngineMode, language: String) async throws {
        guard mode != .whisperFallback else { return }
        if let proc = process, proc.isRunning, isReady, warmedMode == mode, warmedLanguage == language {
            // Already warm for this mode & language — skip redundant HTTP /warm to avoid contending for GPU lock!
            rescheduleIdleUnloadIfNeeded()
            return
        }
        let endpoint = try await ensureRunning()
        try await sendWarm(endpoint: endpoint, mode: mode, language: language)
        warmedMode = mode
        warmedLanguage = language
        rescheduleIdleUnloadIfNeeded()
    }

    public func transcribe(
        pcm16k: [Float],
        mode: SpeechEngineMode,
        language: String,
        transcriptMode: TranscriptMode,
        vocabularyHints: [String],
        requestId: String
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        guard !pcm16k.isEmpty else {
            return TranscriptionResult(text: "", engineUsed: mode)
        }

        if mode == .whisperFallback {
            return try await whisperFallback.transcribe(
                pcm16k: pcm16k,
                language: language,
                vocabularyHints: vocabularyHints,
                requestId: requestId
            )
        }

        do {
            let res = try await transcribeWithCohere(
                pcm16k: pcm16k,
                mode: mode,
                language: language,
                transcriptMode: transcriptMode,
                requestId: requestId
            )
            warmedMode = mode
            warmedLanguage = language
            rescheduleIdleUnloadIfNeeded()
            return res
        } catch is CancellationError {
            throw CancellationError()
        } catch RuntimeError.cancelled {
            throw CancellationError()
        } catch {
            guard allowFallback else { throw error }
            return try await whisperFallback.transcribe(
                pcm16k: pcm16k,
                language: language,
                vocabularyHints: vocabularyHints,
                requestId: requestId
            )
        }
    }

    public func cancel(requestId: String) async {
        // Cancel ONLY the specific Whisper child matching `requestId` (never unrelated overlapping requests!)
        whisperFallback.cancel(requestId: requestId)
        guard let proc = process, proc.isRunning, port > 0, !authToken.isEmpty else { return }
        let endpoint = Endpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!, authToken: authToken)
        struct CancelBody: Encodable { let request_id: String; let wait_sec: Double }
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("cancel"))
        req.httpMethod = "POST"
        req.timeoutInterval = 1.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(endpoint.authToken, forHTTPHeaderField: "X-Cadence-Token")
        req.httpBody = try? JSONEncoder().encode(CancelBody(request_id: requestId, wait_sec: 0.0))
        let cancelReq = req
        // Execute in an uncancelled detached Task so URLSession still opens the socket when called from a cancelled caller!
        await Task.detached(priority: .userInitiated) {
            _ = try? await LoopbackURLSession.shared.data(for: cancelReq)
        }.value
    }

    public func unload() async {
        let priorTimer = idleUnloadTask
        idleUnloadTask = nil
        warmedMode = nil
        warmedLanguage = nil
        guard let proc = process, proc.isRunning, port > 0, !authToken.isEmpty else {
            priorTimer?.cancel()
            return
        }
        let endpoint = Endpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!, authToken: authToken)
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("unload"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(endpoint.authToken, forHTTPHeaderField: "X-Cadence-Token")
        req.httpBody = Data("{}".utf8)
        let unloadReq = req
        // Run inside a detached Task so if `unload()` was invoked by `idleUnloadTask` itself,
        // cancelling `priorTimer` NEVER cancels the HTTP /unload request with NSURLErrorCancelled (-999)!
        priorTimer?.cancel()
        await Task.detached(priority: .utility) {
            _ = try? await LoopbackURLSession.shared.data(for: unloadReq)
        }.value
    }

    // MARK: Helper Lifecycle

    public func ensureRunning() async throws -> Endpoint {
        try Task.checkCancellation()
        if let proc = process, proc.isRunning, isReady, port > 0, !authToken.isEmpty {
            // Skip per-request /health RTT on the hot path!
            return Endpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!, authToken: authToken)
        }

        if let pending = inFlightLaunch {
            return try await pending.task.value
        }

        await stop()
        try Task.checkCancellation()

        let assets = RuntimeAssets.inspect(paths: paths)
        guard let pythonPath = assets.pythonPath else {
            throw RuntimeError.serverUnavailable("Python MLX runtime not found. Run `cadencectl setup-stt` or install Minute Desk's STT runtime.")
        }
        guard let scriptPath = assets.sttScriptPath else {
            throw RuntimeError.serverUnavailable("Bundled cadence_stt_server.py not found.")
        }
        guard let hfHomePath = assets.hfHomePath else {
            throw RuntimeError.modelMissing("Cached Cohere Transcribe 2 weights not found.")
        }

        let chosenPort = ProcessLifecycle.findFreeLoopbackPort()
        guard chosenPort > 0 else {
            throw RuntimeError.serverUnavailable("Could not bind a free loopback port.")
        }

        let token = ProcessLifecycle.generateAuthToken()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [
            scriptPath,
            "--port", "\(chosenPort)",
            "--hf-home", hfHomePath,
            "--watch-stdin",
            "--parent-pid", "\(getpid())"
        ]

        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHomePath
        env["HF_HUB_CACHE"] = URL(fileURLWithPath: hfHomePath).appendingPathComponent("hub").path
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["CADENCE_STT_TOKEN"] = token
        proc.environment = env

        // Dedicated parent-side Pipe() retained strongly so LaunchServices /dev/null never triggers premature EOF!
        let inPipe = Pipe()
        proc.standardInput = inPipe

        let errPipe = Pipe()
        let errBuf = BoundedStderrBuffer()
        let readHandle = errPipe.fileHandleForReading
        readHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                errBuf.append(data)
            }
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            readHandle.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            throw RuntimeError.serverUnavailable("Failed to launch Python STT helper: \(error.localizedDescription)")
        }

        launchGeneration &+= 1
        let gen = launchGeneration
        self.process = proc
        self.stdinPipe = inPipe
        self.stderrHandle = readHandle
        self.stderrBuffer = errBuf
        self.port = chosenPort
        self.authToken = token
        self.isReady = false

        let pid = proc.processIdentifier
        if let rec = ProcessLifecycle.makeRecord(pid: pid) {
            activeBox.set(record: rec, stdinHandle: inPipe.fileHandleForWriting)
            if ownsPIDFile {
                ProcessLifecycle.writePIDRecord(rec, to: pidFileURL)
            }
        } else {
            activeBox.set(record: nil, stdinHandle: inPipe.fileHandleForWriting)
        }

        let endpoint = Endpoint(baseURL: URL(string: "http://127.0.0.1:\(chosenPort)")!, authToken: token)
        let launchTask = Task<Endpoint, Error> {
            let deadline = Date().addingTimeInterval(25.0)
            while Date() < deadline {
                try Task.checkCancellation()
                if !proc.isRunning {
                    let tail = errBuf.tailString()
                    throw RuntimeError.serverUnavailable("STT helper exited early (\(proc.terminationStatus)): \(tail)")
                }
                if await Self.probeHealthOK(endpoint: endpoint) {
                    return endpoint
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            let tail = errBuf.tailString()
            throw RuntimeError.serverUnavailable("Timed out waiting for STT helper: \(tail)")
        }
        self.inFlightLaunch = (gen, launchTask)

        do {
            let readyEndpoint = try await launchTask.value
            if self.launchGeneration == gen {
                self.isReady = true
                self.inFlightLaunch = nil
            }
            return readyEndpoint
        } catch {
            if self.launchGeneration == gen {
                self.inFlightLaunch = nil
                await self.stop()
            }
            throw error
        }
    }

    public func stop() async {
        launchGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        idleExitTask?.cancel()
        idleExitTask = nil
        inFlightLaunch?.task.cancel()
        inFlightLaunch = nil
        isReady = false
        warmedMode = nil
        warmedLanguage = nil

        stderrHandle?.readabilityHandler = nil
        stderrHandle = nil
        stderrBuffer = nil

        let procToStop = process
        process = nil
        stdinPipe = nil
        port = 0
        authToken = ""

        // Closing the parent write pipe signals EOF to --watch-stdin immediately!
        let rec = activeBox.closeStdinAndTakeRecord()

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

    /// Synchronous quit teardown invoked from `applicationWillTerminate` / `SIGTERM`.
    /// When `ownsPIDFile == false` (e.g. short-lived CLI invocations), terminates ONLY the process this instance spawned!
    public nonisolated func terminateSynchronously() {
        whisperFallback.terminateSynchronously()
        let ownRec = activeBox.closeStdinAndTakeRecord()
        let rec = ownRec ?? (ownsPIDFile ? ProcessLifecycle.readPIDRecord(from: pidFileURL) : nil)
        if let rec {
            ProcessLifecycle.terminateVerifiedSync(rec, timeoutSeconds: 1.2)
        }
        if ownsPIDFile {
            try? FileManager.default.removeItem(at: pidFileURL)
        }
    }

    // MARK: HTTP Calls

    private func sendWarm(endpoint: Endpoint, mode: SpeechEngineMode, language: String) async throws {
        struct WarmBody: Encodable { let mode: String; let language: String }
        struct WarmResp: Decodable {
            let ready: Bool
            let generation_tokens: Int?
        }

        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("warm"))
        req.httpMethod = "POST"
        req.timeoutInterval = 35.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(endpoint.authToken, forHTTPHeaderField: "X-Cadence-Token")
        req.httpBody = try JSONEncoder().encode(WarmBody(mode: mode.rawValue, language: language))

        let (data, http) = try await LoopbackURLSession.shared.data(for: req)
        guard http.statusCode == 200,
              let parsed = try? JSONDecoder().decode(WarmResp.self, from: data),
              parsed.ready,
              (parsed.generation_tokens ?? 0) >= 1 else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw RuntimeError.requestFailed("Warm failed: \(body)")
        }
    }

    private func transcribeWithCohere(
        pcm16k: [Float],
        mode: SpeechEngineMode,
        language: String,
        transcriptMode: TranscriptMode,
        requestId: String
    ) async throws -> TranscriptionResult {
        let pcmData = AudioConditioner.encodeRawFloat32(pcm16k)
        var lastError: Error?

        for attempt in 0..<2 {
            try Task.checkCancellation()
            let endpoint = try await ensureRunning()

            var comps = URLComponents(url: endpoint.baseURL.appendingPathComponent("transcribe_pcm"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [
                URLQueryItem(name: "mode", value: mode.rawValue),
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "transcript_mode", value: transcriptMode.rawValue),
                URLQueryItem(name: "request_id", value: requestId)
            ]
            var req = URLRequest(url: comps.url!)
            req.httpMethod = "POST"
            req.timeoutInterval = 30.0
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(endpoint.authToken, forHTTPHeaderField: "X-Cadence-Token")
            req.httpBody = pcmData

            do {
                let (data, http) = try await LoopbackURLSession.shared.data(for: req)
                if http.statusCode == 499 {
                    throw RuntimeError.cancelled
                }
                if http.statusCode == 503 && attempt == 0 {
                    await stop()
                    continue
                }
                if (400..<500).contains(http.statusCode) {
                    // Client/input error (400/413) — do NOT kill & cold-restart the warm helper!
                    let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                    throw RuntimeError.requestFailed(msg)
                }
                guard http.statusCode == 200 else {
                    let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                    lastError = RuntimeError.requestFailed(msg)
                    if attempt == 0 {
                        await stop()
                        continue
                    }
                    throw RuntimeError.requestFailed(msg)
                }
                struct TranscribeResp: Decodable {
                    let text: String
                    let elapsed_ms: Double?
                    let generation_tokens: Int?
                }
                let parsed = try JSONDecoder().decode(TranscribeResp.self, from: data)
                return TranscriptionResult(
                    text: parsed.text,
                    engineUsed: mode,
                    usedFallback: false,
                    elapsedMs: parsed.elapsed_ms ?? 0,
                    generationTokens: parsed.generation_tokens ?? 0
                )
            } catch is CancellationError {
                await cancel(requestId: requestId)
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                await cancel(requestId: requestId)
                throw CancellationError()
            } catch RuntimeError.cancelled {
                throw RuntimeError.cancelled
            } catch let err as RuntimeError {
                throw err
            } catch {
                lastError = error
                if attempt == 0 {
                    await stop()
                    continue
                }
            }
        }
        throw lastError ?? RuntimeError.requestFailed("Cohere transcription failed")
    }

    /// Two-stage battery-friendly idle release:
    /// - Stage 1 (default 5 min): `POST /unload` releases ~2.6 GB MLX/Metal GPU weights while keeping fast warm-up ready
    /// - Stage 2 (default 15 min): `stop()` exits the Python helper completely (0 MB RAM, 0 wakeups, ~0 W idle)
    private func rescheduleIdleUnloadIfNeeded() {
        idleUnloadTask?.cancel()
        idleExitTask?.cancel()
        guard idleUnloadEnabled else { return }
        let unloadDelay = idleUnloadSeconds
        let exitDelay = idleExitSeconds
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(unloadDelay))
            guard !Task.isCancelled, let self else { return }
            await self.unload()
        }
        idleExitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(exitDelay))
            guard !Task.isCancelled, let self else { return }
            await self.stop()
        }
    }

    private static func probeHealthOK(endpoint: Endpoint) async -> Bool {
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("health"))
        req.timeoutInterval = 1.0
        req.setValue(endpoint.authToken, forHTTPHeaderField: "X-Cadence-Token")
        guard let (_, http) = try? await LoopbackURLSession.shared.data(for: req) else {
            return false
        }
        return http.statusCode == 200
    }
}

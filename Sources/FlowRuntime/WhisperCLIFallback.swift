import Foundation
import Darwin
import FlowCore

/// Disk-free automatic fallback piping a 16 kHz mono WAV to whisper-cli and reading stdout.
/// Sets `F_SETNOSIGPIPE` on the stdin pipe so an early exit or cancellation can never crash the host with SIGPIPE,
/// wraps execution with `cadence_llama_supervisor.py --stdin-passthrough` when available so even parent `SIGKILL`
/// never leaves `whisper-cli` running under PID 1, and tracks active child processes for synchronous `SIGTERM` cleanup.
public struct WhisperCLIFallback: Sendable {
    private final class ActiveChildrenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var children: [String: Process] = [:]

        func register(_ p: Process, id: String) {
            lock.withLock { children[id] = p }
        }

        func unregister(id: String) {
            lock.withLock { _ = children.removeValue(forKey: id) }
        }

        func cancel(id: String) {
            let proc = lock.withLock { children.removeValue(forKey: id) }
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }

        func terminateAllSynchronously() {
            let active = lock.withLock { () -> [Process] in
                let list = Array(children.values)
                children.removeAll()
                return list
            }
            for p in active where p.isRunning {
                p.terminate()
            }
            // Strictly exceed cadence_llama_supervisor.py's 0.6s child-kill grace window (1.2s matches ManagedLlamaCleanupServer)
            let deadline = Date().addingTimeInterval(1.2)
            while Date() < deadline && active.contains(where: \.isRunning) {
                usleep(20_000)
            }
            for p in active where p.isRunning {
                _ = Darwin.kill(p.processIdentifier, SIGKILL)
            }
        }
    }

    private let paths: CadencePaths
    private let explicitExecutablePath: String?
    private let explicitModelPath: String?
    private let activeChildren = ActiveChildrenBox()

    public init(
        paths: CadencePaths = CadencePaths(),
        executablePath: String? = nil,
        modelPath: String? = nil
    ) {
        self.paths = paths
        self.explicitExecutablePath = executablePath
        self.explicitModelPath = modelPath
    }

    public func cancel(requestId: String) {
        activeChildren.cancel(id: requestId)
    }

    public func terminateSynchronously() {
        activeChildren.terminateAllSynchronously()
    }

    public func transcribe(
        pcm16k: [Float],
        language: String = "en",
        vocabularyHints: [String] = [],
        requestId: String = UUID().uuidString
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        guard !pcm16k.isEmpty else {
            return TranscriptionResult(text: "", engineUsed: .whisperFallback, usedFallback: true)
        }

        guard let exePath = explicitExecutablePath ?? RuntimeAssets.discoverWhisperCLI() else {
            throw RuntimeError.serverUnavailable("whisper-cli binary not found.")
        }
        guard let modelPath = explicitModelPath ?? RuntimeAssets.discoverWhisperModel(paths: paths) else {
            throw RuntimeError.modelMissing("Whisper fallback model (ggml-large-v3-turbo-q5_0.bin) not found.")
        }

        let wavData = AudioConditioner.encodeWAV16kInt16(pcm16k, sampleRate: 16_000)
        var whisperArgs = [
            "-m", modelPath,
            "-f", "-",
            // With stdin, whisper-cli 1.9.6 infers "-" as its output basename
            // and silently suppresses the transcript. Keep file formats disabled.
            "--output-file", "/dev/stdout",
            "-nt",
            "--no-prints",
            "-l", language.isEmpty ? "en" : language,
            "-t", "4",
            "-bs", "2",
            "-bo", "2"
        ]
        if let prompt = Self.buildPrompt(vocabularyHints) {
            whisperArgs.append(contentsOf: ["--prompt", prompt])
        }

        // Wrap under parent-death supervisor (--stdin-passthrough) when available so even parent SIGKILL terminates whisper-cli!
        let launchExe: String
        let launchArgs: [String]
        if explicitExecutablePath == nil,
           let supervisor = RuntimeAssets.discoverScript(named: "cadence_llama_supervisor.py", envKey: "CADENCE_LLAMA_SUPERVISOR"),
           FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") {
            launchExe = "/usr/bin/python3"
            launchArgs = [supervisor, "--stdin-passthrough", exePath] + whisperArgs
        } else {
            launchExe = exePath
            launchArgs = whisperArgs
        }

        let started = ContinuousClock.now
        let (code, stdoutText, stderrText) = try await runProcessWithStdin(
            executablePath: launchExe,
            arguments: launchArgs,
            stdinData: wavData,
            childId: requestId
        )
        try Task.checkCancellation()

        guard code == 0 else {
            throw RuntimeError.requestFailed("whisper-cli exited \(code): \(stderrText.prefix(240))")
        }

        let cleaned = stdoutText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !VoiceActivityDetector.isNonSpeechMarkerOnly($0) }
            .joined(separator: " ")

        let d = started.duration(to: ContinuousClock.now)
        let elapsedMs = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15

        return TranscriptionResult(
            text: cleaned,
            engineUsed: .whisperFallback,
            usedFallback: true,
            elapsedMs: elapsedMs,
            generationTokens: cleaned.split(whereSeparator: \.isWhitespace).count
        )
    }

    public static func buildPrompt(_ terms: [String], maxChars: Int = 360) -> String? {
        var seen = Set<String>()
        var kept: [String] = []
        var total = 0
        for raw in terms {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.contains(key) { continue }
            let addLen = cleaned.count + (kept.isEmpty ? 0 : 2)
            if total + addLen > maxChars { continue }
            seen.insert(key)
            kept.append(cleaned)
            total += addLen
        }
        guard !kept.isEmpty else { return nil }
        return kept.joined(separator: ", ")
    }

    private func runProcessWithStdin(
        executablePath: String,
        arguments: [String],
        stdinData: Data,
        childId: String
    ) async throws -> (Int32, String, String) {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var process: Process?
            var cancelled = false
            var resumed = false
            var outData = Data()
            var errData = Data()

            func register(_ p: Process) -> Bool {
                lock.withLock {
                    if cancelled { return false }
                    process = p
                    return true
                }
            }

            func appendOut(_ d: Data) { lock.withLock { outData.append(d) } }
            func appendErr(_ d: Data) { lock.withLock { errData.append(d) } }
            func takeOutputs() -> (String, String) {
                lock.withLock {
                    (String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
                }
            }

            func tryResume() -> Bool {
                lock.withLock {
                    if resumed { return false }
                    resumed = true
                    return true
                }
            }

            func cancel() {
                let p = lock.withLock { () -> Process? in
                    cancelled = true
                    return process
                }
                if let p, p.isRunning { p.terminate() }
            }
        }

        if Task.isCancelled { throw CancellationError() }
        let box = Box()
        let tracker = self.activeChildren

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments

                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                // Prevent SIGPIPE (exit 141) if whisper-cli exits early or is terminated while writing stdin WAV bytes!
                let writeFD = inPipe.fileHandleForWriting.fileDescriptor
                _ = Darwin.fcntl(writeFD, F_SETNOSIGPIPE, 1)

                // Drain stdout & stderr to EOF on dedicated DispatchGroup-tracked readers so terminationHandler
                // can NEVER race readabilityHandler or drop/reorder bytes on fast-exiting runs!
                final class StatusBox: @unchecked Sendable {
                    let lock = NSLock()
                    var status: Int32 = -1
                    func set(_ s: Int32) { lock.withLock { status = s } }
                    func get() -> Int32 { lock.withLock { status } }
                }
                let statusBox = StatusBox()
                let ioGroup = DispatchGroup()

                ioGroup.enter() // process exit
                proc.terminationHandler = { p in
                    tracker.unregister(id: childId)
                    statusBox.set(p.terminationStatus)
                    ioGroup.leave()
                }

                guard box.register(proc) else {
                    try? inPipe.fileHandleForWriting.close()
                    if box.tryResume() { continuation.resume(throwing: CancellationError()) }
                    return
                }

                do {
                    tracker.register(proc, id: childId)
                    try proc.run()

                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                        if !data.isEmpty { box.appendOut(data) }
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                        if !data.isEmpty { box.appendErr(data) }
                        ioGroup.leave()
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let fh = inPipe.fileHandleForWriting
                        _ = Darwin.fcntl(fh.fileDescriptor, F_SETNOSIGPIPE, 1)
                        try? fh.write(contentsOf: stdinData)
                        try? fh.close()
                    }

                    ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        if box.tryResume() {
                            let (o, e) = box.takeOutputs()
                            continuation.resume(returning: (statusBox.get(), o, e))
                        }
                    }
                } catch {
                    tracker.unregister(id: childId)
                    try? inPipe.fileHandleForWriting.close()
                    if box.tryResume() {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

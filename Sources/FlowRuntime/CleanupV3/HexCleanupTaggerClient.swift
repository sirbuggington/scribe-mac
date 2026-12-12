import CoreML
import Foundation
import FlowCore

// MARK: - Internal Shims for MIT-Licensed Hex CleanupTagger V3 Runtime

nonisolated enum DictationEngine: Sendable, Equatable {
    case appleSpeech
    case onDeviceRecognizer
    case parakeetV2
    case parakeetUltra
    case undecided
    case cohereNano
}

nonisolated enum DictationStyle: Sendable, Equatable {
    case polished
    case casual
}

nonisolated final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var onCancel: (() -> Void)?

    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            let w = work
            let t = timeout
            work = nil
            timeout = nil
            onCancel = nil
            w?.cancel()
            t?.cancel()
            return true
        }
    }

    func attach(work: Task<Void, Never>, timeout: Task<Void, Never>, onCancel: @escaping () -> Void) {
        lock.withLock {
            if claimed {
                work.cancel()
                timeout.cancel()
                return
            }
            self.work = work
            self.timeout = timeout
            self.onCancel = onCancel
        }
    }

    func cancel() {
        let cb: (() -> Void)? = lock.withLock {
            guard !claimed else { return nil }
            claimed = true
            work?.cancel()
            timeout?.cancel()
            work = nil
            timeout = nil
            let c = onCancel
            onCancel = nil
            return c
        }
        cb?()
    }
}

nonisolated enum CleanupV3ModelStore {
    static let runtimeName = "runtime.json"
    static let tokenizerName = "tokenizer.json"
    static let packageName = "CleanupTaggerV3.mlpackage"
    static let compiledName = "CleanupTaggerV3.mlmodelc"
    static let releaseZipURL = URL(string: "https://github.com/anomalyco/hex/releases/download/model-cleanup-tagger-3/HexCleanupTagger-3-macos.zip")!

    static let defaultDirectory = CadencePaths().cleanupTaggerURL
    static let modelsDirectory = CadencePaths().modelsURL
    static let usesDefaultDirectory = false
    static let defaultMayDownload: @Sendable () async -> Bool = { false }

    static func isInstalled(in directory: URL, requirePin: Bool) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appendingPathComponent(runtimeName).path)
            && fm.fileExists(atPath: directory.appendingPathComponent(tokenizerName).path)
            && (fm.fileExists(atPath: directory.appendingPathComponent(compiledName).path)
                || fm.fileExists(atPath: directory.appendingPathComponent(packageName).path))
    }

    static func startInstall(
        modelsDir: URL,
        mayDownload: @escaping @Sendable () async -> Bool,
        completion: @escaping @Sendable () -> Void
    ) {
        // Background downloads are owned and serialized by `HexCleanupTaggerClient`.
    }

    static func resolveCompiledModelURL(in directory: URL) throws -> URL {
        let compiled = directory.appendingPathComponent(compiledName)
        if FileManager.default.fileExists(atPath: compiled.path) {
            return compiled
        }
        let pkg = directory.appendingPathComponent(packageName)
        let tmpCompiled = try MLModel.compileModel(at: pkg)
        let staging = directory.appendingPathComponent(".\(compiledName).\(UUID().uuidString)")
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.moveItem(at: tmpCompiled, to: staging)
        try? FileManager.default.removeItem(at: compiled)
        try FileManager.default.moveItem(at: staging, to: compiled)
        return compiled
    }
}

// MARK: - Scribe On-Device CleanupTagger V3 Client (30 MB CoreML `.cpuOnly`, ~4 ms median)

/// Runs MIT-licensed Hex CleanupTagger V3 on CPU-only CoreML (zero GPU/Metal contention with Cohere 2B).
/// Fails open cleanly (`nil`) whenever uninstalled, downloading, compiling, errored, or timed out.
public actor HexCleanupTaggerClient: LocalTaggerCleaner {
    public enum Status: Sendable, Equatable {
        case ready
        case loading
        case downloading
        case notInstalled
        case failed(String)
    }

    private let directory: URL
    private let modelsDirectory: URL
    private let engine: CleanupV3Engine
    private var downloadTask: Task<Bool, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lastError: String?

    public init(paths: CadencePaths = CadencePaths()) {
        self.directory = paths.cleanupTaggerURL
        self.modelsDirectory = paths.modelsURL
        self.engine = CleanupV3Engine(
            directory: paths.cleanupTaggerURL,
            modelsDirectory: paths.modelsURL,
            usesDefaultDirectory: false,
            mayDownload: { false },
            observeMemoryWarnings: false
        )
    }

    public init(directory: URL) {
        self.directory = directory
        self.modelsDirectory = directory.deletingLastPathComponent()
        self.engine = CleanupV3Engine(
            directory: directory,
            modelsDirectory: directory.deletingLastPathComponent(),
            usesDefaultDirectory: false,
            mayDownload: { false },
            observeMemoryWarnings: false
        )
    }

    public func installMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { await self?.unload() }
        }
        source.resume()
        self.memoryPressureSource = source
    }

    public var isInstalled: Bool {
        CleanupV3ModelStore.isInstalled(in: directory, requirePin: false)
    }

    public var isReady: Bool {
        engine.isLoaded
    }

    public var status: Status {
        if engine.isLoaded { return .ready }
        if downloadTask != nil { return .downloading }
        if isInstalled { return .loading }
        if let err = lastError { return .failed(err) }
        return .notInstalled
    }

    /// Compiles and warms the ~30 MB CoreML model off the typing path, or starts an atomic background download if missing.
    public func prewarm() async {
        if isInstalled {
            guard !engine.isLoaded else { return }
            let started = ContinuousClock.now
            _ = await engine.clean(
                "Um, hello world.",
                engine: .cohereNano,
                style: .polished,
                protectedTerms: [],
                within: 15.0
            )
            let dur = started.duration(to: ContinuousClock.now)
            let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
            if engine.isLoaded {
                lastError = nil
                DiagnosticLogger.shared.info("cleanup", "hexv3.warm.ready", fields: [
                    "ms": String(format: "%.0f", ms)
                ])
            }
            return
        }
        startBackgroundDownloadIfNeeded()
    }

    public func ensureDownloadedAndWarm() async -> Bool {
        if !isInstalled {
            startBackgroundDownloadIfNeeded()
            if let task = downloadTask {
                let ok = await task.value
                guard ok else { return false }
            }
        }
        await prewarm()
        return engine.isLoaded
    }

    public func clean(text: String, isCasual: Bool, protectedTerms: [String]) async -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }
        guard isInstalled else {
            startBackgroundDownloadIfNeeded()
            return nil
        }
        // If not yet warm on the first dictation, let it warm quickly within CleanupV3Budget's 1.0s loading cap;
        // once warm, runs in ~4 ms median (350 ms first-window budget).
        let style: DictationStyle = isCasual ? .casual : .polished
        let started = ContinuousClock.now
        let out = await engine.clean(
            text,
            engine: .cohereNano,
            style: style,
            protectedTerms: protectedTerms
        )
        let dur = started.duration(to: ContinuousClock.now)
        let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
        if out == nil {
            DiagnosticLogger.shared.warn("cleanup", "hexv3.fail_open", fields: [
                "ms": String(format: "%.1f", ms),
                "loaded": "\(engine.isLoaded)"
            ])
        }
        return out
    }

    public func unload() async {
        engine.unload()
    }

    // MARK: - Atomic On-Demand Background Download (MIT Release)

    private func startBackgroundDownloadIfNeeded() {
        guard !isInstalled, downloadTask == nil else { return }
        let targetDir = directory
        let parentDir = modelsDirectory
        lastError = nil
        DiagnosticLogger.shared.info("cleanup", "hexv3.download.start")
        let task = Task<Bool, Never>.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let (zipURL, resp) = try await URLSession.shared.download(from: CleanupV3ModelStore.releaseZipURL)
                defer { try? FileManager.default.removeItem(at: zipURL) }
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw RuntimeError.requestFailed("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
                }
                let staging = parentDir.appendingPathComponent(".cleanup-v3-staging-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: staging) }
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                proc.arguments = ["-xk", zipURL.path, staging.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    throw RuntimeError.requestFailed("Archive extraction failed (\(proc.terminationStatus))")
                }

                let nested = staging.appendingPathComponent("cleanup-v3", isDirectory: true)
                let extractedRoot = FileManager.default.fileExists(atPath: nested.path) ? nested : staging
                guard CleanupV3ModelStore.isInstalled(in: extractedRoot, requirePin: false) else {
                    throw RuntimeError.requestFailed("Downloaded archive missing CleanupTaggerV3 files")
                }
                try? FileManager.default.removeItem(at: targetDir)
                try FileManager.default.moveItem(at: extractedRoot, to: targetDir)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: targetDir.path)
                DiagnosticLogger.shared.info("cleanup", "hexv3.download.complete")
                return true
            } catch {
                DiagnosticLogger.shared.warn("cleanup", "hexv3.download.failed", fields: [
                    "error": error.localizedDescription
                ])
                return false
            }
        }
        downloadTask = task
        Task { [weak self] in
            let ok = await task.value
            await self?.finishDownload(success: ok)
        }
    }

    private func finishDownload(success: Bool) async {
        downloadTask = nil
        if success {
            lastError = nil
            await prewarm()
        } else {
            lastError = "Download failed"
        }
    }
}

import Foundation
import Darwin
import Security
import FlowCore

// MARK: - Loopback-Only URLSession (Keep-Alive Enabled, Zero Proxies, Zero Redirects)

public enum RuntimeError: Error, LocalizedError {
    case nonLoopbackRejected(String)
    case redirectRejected
    case serverUnavailable(String)
    case modelMissing(String)
    case modelTooLarge(bytes: Int64, maxBytes: Int64)
    case requestFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackRejected(let host):
            return "Blocked non-loopback endpoint '\(host)'. Cadence only permits 127.0.0.1 local inference."
        case .redirectRejected:
            return "Blocked HTTP redirect from local inference server."
        case .serverUnavailable(let detail):
            return "Local runtime unavailable: \(detail)"
        case .modelMissing(let detail):
            return "Local model missing: \(detail)"
        case .modelTooLarge(let bytes, let maxBytes):
            let gb = Double(bytes) / 1_073_741_824.0
            let maxGB = Double(maxBytes) / 1_073_741_824.0
            return String(format: "Model file (%.1f GB) exceeds the %.1f GB safety guard for typing-path cleanup.", gb, maxGB)
        case .requestFailed(let detail):
            return "Local inference failed: \(detail)"
        case .cancelled:
            return "Request cancelled."
        }
    }
}

public final class LoopbackURLSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = LoopbackURLSession()

    private var session: URLSession!

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldUsePipelining = false
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public static func validateLoopback(url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" else {
            throw RuntimeError.nonLoopbackRejected(url.absoluteString)
        }
        guard let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" else {
            throw RuntimeError.nonLoopbackRejected(url.host ?? "unknown")
        }
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw RuntimeError.nonLoopbackRejected("nil")
        }
        try Self.validateLoopback(url: url)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RuntimeError.requestFailed("Non-HTTP response")
        }
        if (300...399).contains(http.statusCode) {
            throw RuntimeError.redirectRejected
        }
        return (data, http)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Bounded Async Stderr Ring Buffer

public final class BoundedStderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var buffer = Data()

    public init(maxBytes: Int = 12_288) {
        self.maxBytes = maxBytes
    }

    public func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.withLock {
            buffer.append(chunk)
            if buffer.count > maxBytes {
                buffer.removeFirst(buffer.count - maxBytes)
            }
        }
    }

    public func tailString(maxChars: Int = 320) -> String {
        let str = lock.withLock { String(decoding: buffer, as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if str.count <= maxChars { return str }
        return String(str.suffix(maxChars))
    }
}

// MARK: - Kernel p_starttime-Verified PID Management & Networking Helpers

public struct PIDRecord: Codable, Sendable, Equatable {
    public let pid: Int32
    public let startSec: Int64
    public let startUsec: Int32

    public init(pid: Int32, startSec: Int64, startUsec: Int32) {
        self.pid = pid
        self.startSec = startSec
        self.startUsec = startUsec
    }
}

public enum ProcessLifecycle {
    public static func generateAuthToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func findFreeLoopbackPort() -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 0 }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK else { return 0 }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOK = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len) == 0
            }
        }
        guard nameOK else { return 0 }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    public static func processStartTime(pid: Int32) -> timeval? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard rc == 0, size > 0 else { return nil }
        return info.kp_proc.p_starttime
    }

    public static func makeRecord(pid: Int32) -> PIDRecord? {
        guard let st = processStartTime(pid: pid) else { return nil }
        return PIDRecord(pid: pid, startSec: Int64(st.tv_sec), startUsec: Int32(st.tv_usec))
    }

    public static func isVerifiedAlive(_ rec: PIDRecord) -> Bool {
        guard rec.pid > 1, let current = processStartTime(pid: rec.pid) else { return false }
        return Int64(current.tv_sec) == rec.startSec && Int32(current.tv_usec) == rec.startUsec
    }

    public static func readPIDRecord(from url: URL) -> PIDRecord? {
        guard let data = try? Data(contentsOf: url),
              let rec = try? JSONDecoder().decode(PIDRecord.self, from: data),
              rec.pid > 1 else {
            return nil
        }
        return rec
    }

    public static func writePIDRecord(_ rec: PIDRecord, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        if let data = try? JSONEncoder().encode(rec) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public static func terminateVerifiedSync(_ rec: PIDRecord, timeoutSeconds: Double = 1.2) {
        guard isVerifiedAlive(rec) else { return }
        _ = Darwin.kill(rec.pid, SIGTERM)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !isVerifiedAlive(rec) { return }
            usleep(20_000)
        }
        if isVerifiedAlive(rec) {
            _ = Darwin.kill(rec.pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.4)
            while Date() < killDeadline {
                if !isVerifiedAlive(rec) { return }
                usleep(15_000)
            }
        }
    }

    public static func terminateVerifiedAsync(_ rec: PIDRecord, timeoutSeconds: Double = 2.0) async {
        guard isVerifiedAlive(rec) else { return }
        _ = Darwin.kill(rec.pid, SIGTERM)
        let exited = await waitForExit(rec, timeoutSeconds: timeoutSeconds)
        if !exited && isVerifiedAlive(rec) {
            _ = Darwin.kill(rec.pid, SIGKILL)
            _ = await waitForExit(rec, timeoutSeconds: 0.5)
        }
    }

    public static func waitForExit(_ rec: PIDRecord, timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !isVerifiedAlive(rec) { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return !isVerifiedAlive(rec)
    }

    public static func cleanupStalePIDFile(at url: URL) {
        if let rec = readPIDRecord(from: url) {
            terminateVerifiedSync(rec, timeoutSeconds: 1.0)
        }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Local Asset & Script Discovery (Cadence-Local First, Minute Desk Read-Only Shortcut Second)

public struct RuntimeAssetStatus: Sendable, Hashable {
    public let pythonPath: String?
    public let sttScriptPath: String?
    public let llamaSupervisorPath: String?
    public let hfHomePath: String?
    public let cohere2BCached: Bool
    public let cohereNanoCached: Bool
    public let whisperCLIPath: String?
    public let whisperModelPath: String?
    public let llamaServerPath: String?

    public var isCohere2BReady: Bool {
        pythonPath != nil && sttScriptPath != nil && hfHomePath != nil && cohere2BCached
    }

    public var isCohereNanoReady: Bool {
        pythonPath != nil && sttScriptPath != nil && hfHomePath != nil && cohereNanoCached
    }

    public var isWhisperFallbackReady: Bool {
        whisperCLIPath != nil && whisperModelPath != nil
    }
}

public enum RuntimeAssets {
    public static let cohere2BRepo = "mlx-community/cohere-transcribe-2.0-8bit"
    public static let cohereNanoRepo = "mlx-community/cohere-transcribe-2.0-nano-bf16"

    private static var minuteDeskSupportDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Minute Desk", isDirectory: true)
    }

    public static func discoverScript(named filename: String, envKey: String? = nil) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent(filename).path)
        }
        if let envKey, let envVal = ProcessInfo.processInfo.environment[envKey], !envVal.isEmpty {
            candidates.append(envVal)
        }
        if let scriptsDir = ProcessInfo.processInfo.environment["CADENCE_SCRIPTS_DIR"], !scriptsDir.isEmpty {
            candidates.append(URL(fileURLWithPath: scriptsDir).appendingPathComponent(filename).path)
        }
        // Repo relative fallback for `swift test` and dev CLI execution
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append(URL(fileURLWithPath: cwd).appendingPathComponent("scripts/\(filename)").path)
        // Walk up from executable path (e.g. .build/arm64-apple-macosx/debug/cadencectl)
        if let exeURL = Bundle.main.executableURL {
            var dir = exeURL.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(dir.appendingPathComponent("scripts/\(filename)").path)
                candidates.append(dir.appendingPathComponent("../Resources/\(filename)").standardizedFileURL.path)
                dir = dir.deletingLastPathComponent()
            }
        }
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    public static func discoverPython(paths: CadencePaths = CadencePaths()) -> String? {
        let fm = FileManager.default
        let candidates = [
            paths.sttVenvURL.appendingPathComponent("bin/python").path,
            paths.sttVenvURL.appendingPathComponent("bin/python3").path,
            minuteDeskSupportDir.appendingPathComponent("cohere-stt/.venv/bin/python").path,
            minuteDeskSupportDir.appendingPathComponent("cohere-stt/.venv/bin/python3").path
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public static func discoverHFHome(paths: CadencePaths = CadencePaths()) -> URL? {
        let candidates = [
            paths.hfHomeURL,
            minuteDeskSupportDir.appendingPathComponent("models/hf", isDirectory: true)
        ]
        for dir in candidates {
            if isModelCached(repoId: cohere2BRepo, hfHome: dir) || isModelCached(repoId: cohereNanoRepo, hfHome: dir) {
                return dir
            }
        }
        return nil
    }

    public static func isModelCached(repoId: String, hfHome: URL) -> Bool {
        let fm = FileManager.default
        let cacheFolder = "models--" + repoId.replacingOccurrences(of: "/", with: "--")
        let snapshotsDir = hfHome
            .appendingPathComponent("hub", isDirectory: true)
            .appendingPathComponent(cacheFolder, isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
        guard let revs = try? fm.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        for revDir in revs {
            let config = revDir.appendingPathComponent("config.json")
            guard fm.fileExists(atPath: config.path) else { continue }
            if let files = try? fm.contentsOfDirectory(at: revDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
               files.contains(where: { $0.pathExtension == "safetensors" }) {
                return true
            }
        }
        return false
    }

    public static func discoverWhisperCLI() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/opt/homebrew/opt/whisper-cpp/bin/whisper-cli",
            "/usr/local/bin/whisper-cli"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public static func discoverWhisperModel(paths: CadencePaths = CadencePaths()) -> String? {
        let fm = FileManager.default
        let candidates = [
            paths.modelsURL.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin").path,
            minuteDeskSupportDir.appendingPathComponent("models/ggml-large-v3-turbo-q5_0.bin").path,
            paths.modelsURL.appendingPathComponent("ggml-base.en.bin").path,
            minuteDeskSupportDir.appendingPathComponent("models/ggml-base.en.bin").path
        ]
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    public static func discoverLlamaServer() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public static func inspect(paths: CadencePaths = CadencePaths()) -> RuntimeAssetStatus {
        let hfHome = discoverHFHome(paths: paths)
        return RuntimeAssetStatus(
            pythonPath: discoverPython(paths: paths),
            sttScriptPath: discoverScript(named: "cadence_stt_server.py", envKey: "CADENCE_STT_SERVER"),
            llamaSupervisorPath: discoverScript(named: "cadence_llama_supervisor.py", envKey: "CADENCE_LLAMA_SUPERVISOR"),
            hfHomePath: hfHome?.path,
            cohere2BCached: hfHome.map { isModelCached(repoId: cohere2BRepo, hfHome: $0) } ?? false,
            cohereNanoCached: hfHome.map { isModelCached(repoId: cohereNanoRepo, hfHome: $0) } ?? false,
            whisperCLIPath: discoverWhisperCLI(),
            whisperModelPath: discoverWhisperModel(paths: paths),
            llamaServerPath: discoverLlamaServer()
        )
    }
}

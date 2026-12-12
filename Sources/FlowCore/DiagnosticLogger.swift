import Foundation

/// Privacy-respecting, zero-idle-overhead rotating local diagnostic logger.
/// Writes timestamped structured events to `~/Library/Application Support/Cadence/logs/cadence.log`
/// (0700 dir, 0600 file, rotated at 2 MB -> `cadence.log.1`).
/// Strictly NEVER logs raw dictated prose, clipboard contents, or password/secure-field values.
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared: DiagnosticLogger = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("cadence-xctest-logs", isDirectory: true)
            return DiagnosticLogger(paths: CadencePaths(rootURL: tmpRoot))
        }
        return DiagnosticLogger()
    }()

    public let logsDirectoryURL: URL
    public let logFileURL: URL
    public let backupLogFileURL: URL
    private let maxBytes: UInt64
    private let lock = NSLock()

    public init(
        paths: CadencePaths = CadencePaths(),
        maxBytes: UInt64 = 2 * 1_048_576
    ) {
        self.logsDirectoryURL = paths.rootURL.appendingPathComponent("logs", isDirectory: true)
        self.logFileURL = logsDirectoryURL.appendingPathComponent("cadence.log")
        self.backupLogFileURL = logsDirectoryURL.appendingPathComponent("cadence.log.1")
        self.maxBytes = max(16_384, maxBytes)
    }

    public func info(_ category: String, _ message: String, fields: [String: String] = [:]) {
        write(level: "INFO", category: category, message: message, fields: fields)
    }

    public func warn(_ category: String, _ message: String, fields: [String: String] = [:]) {
        write(level: "WARN", category: category, message: message, fields: fields)
    }

    public func error(_ category: String, _ message: String, fields: [String: String] = [:]) {
        write(level: "ERROR", category: category, message: message, fields: fields)
    }

    private func write(level: String, category: String, message: String, fields: [String: String]) {
        let ts = Self.timestampString()
        let cleanMsg = Self.sanitize(message)
        var line = "\(ts) [\(level)] [\(category)] \(cleanMsg)"
        if !fields.isEmpty {
            let formatted = fields.keys.sorted().map { k in
                "\(k)=\(Self.sanitize(fields[k] ?? ""))"
            }.joined(separator: " ")
            line += " | \(formatted)"
        }
        line += "\n"
        guard let data = line.data(using: .utf8) else { return }

        lock.withLock {
            let fm = FileManager.default
            if !fm.fileExists(atPath: logsDirectoryURL.path) {
                try? fm.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logsDirectoryURL.path)
            }

            if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value,
               size >= maxBytes {
                try? fm.removeItem(at: backupLogFileURL)
                try? fm.moveItem(at: logFileURL, to: backupLogFileURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupLogFileURL.path)
            }

            if !fm.fileExists(atPath: logFileURL.path) {
                fm.createFile(atPath: logFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let fh = try? FileHandle(forWritingTo: logFileURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            }
        }
    }

    private static func sanitize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func timestampString() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var sec = tv.tv_sec
        var tmVal = tm()
        localtime_r(&sec, &tmVal)
        let ms = tv.tv_usec / 1000
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
            tmVal.tm_year + 1900,
            tmVal.tm_mon + 1,
            tmVal.tm_mday,
            tmVal.tm_hour,
            tmVal.tm_min,
            tmVal.tm_sec,
            ms
        )
    }
}

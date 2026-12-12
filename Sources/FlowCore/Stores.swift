import Foundation
import SQLite3

// MARK: - App Directory & Permissions Helpers

public struct CadencePaths: Sendable {
    public let rootURL: URL
    public let modelsURL: URL
    public let cleanupTaggerURL: URL
    public let hfHomeURL: URL
    public let sttVenvURL: URL
    public let historyDBURL: URL
    public let configURL: URL
    public let dictionaryURL: URL
    public let snippetsURL: URL
    public let sttPIDURL: URL
    public let llamaPIDURL: URL

    public init(rootURL: URL? = nil) {
        let base: URL
        if let rootURL {
            base = rootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            base = appSupport.appendingPathComponent("Cadence", isDirectory: true)
        }
        self.rootURL = base
        self.modelsURL = base.appendingPathComponent("models", isDirectory: true)
        self.cleanupTaggerURL = modelsURL.appendingPathComponent("cleanup-v3", isDirectory: true)
        self.hfHomeURL = modelsURL.appendingPathComponent("hf", isDirectory: true)
        self.sttVenvURL = base.appendingPathComponent("stt-venv", isDirectory: true)
        self.historyDBURL = base.appendingPathComponent("cadence.sqlite")
        self.configURL = base.appendingPathComponent("settings.json")
        self.dictionaryURL = base.appendingPathComponent("dictionary.json")
        self.snippetsURL = base.appendingPathComponent("snippets.json")
        self.sttPIDURL = base.appendingPathComponent("stt.pid")
        self.llamaPIDURL = base.appendingPathComponent("llama.pid")
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootURL.path)
        try fm.createDirectory(at: modelsURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: modelsURL.path)
    }
}

// MARK: - SQLite WAL History Store (0600 permissions, strictly excludes secure sessions)

private final class SQLiteConnectionBox: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { sqlite3_close(pointer) }
}

public actor HistoryStore {
    private let dbURL: URL
    private let connection: SQLiteConnectionBox
    private var db: OpaquePointer { connection.pointer }

    public init(dbURL: URL) throws {
        self.dbURL = dbURL
        let dir = dbURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
            if let h = handle { sqlite3_close(h) }
            throw NSError(domain: "Cadence.HistoryStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not open SQLite history database."])
        }
        self.connection = SQLiteConnectionBox(opened)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)

        try Self.exec(opened, sql: "PRAGMA journal_mode = WAL;")
        try Self.exec(opened, sql: "PRAGMA synchronous = NORMAL;")
        try Self.exec(opened, sql: """
            CREATE TABLE IF NOT EXISTS history (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                app_name TEXT NOT NULL,
                bundle_id TEXT NOT NULL,
                profile TEXT NOT NULL,
                raw_text TEXT NOT NULL,
                final_text TEXT NOT NULL,
                engine_used TEXT NOT NULL,
                stt_ms REAL NOT NULL,
                cleanup_ms REAL NOT NULL,
                total_ms REAL NOT NULL,
                speech_duration_ms REAL NOT NULL DEFAULT 0,
                used_stage_b INTEGER NOT NULL,
                stage_c_rejected INTEGER NOT NULL,
                inserted_directly INTEGER NOT NULL,
                is_flagged INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_history_created_at ON history(created_at DESC);
        """)
        // Idempotent schema migration for databases created before speaking speed tracking
        if !Self.tableHasColumn(opened, table: "history", column: "speech_duration_ms") {
            try Self.exec(opened, sql: "ALTER TABLE history ADD COLUMN speech_duration_ms REAL NOT NULL DEFAULT 0;")
        }
        if !Self.tableHasColumn(opened, table: "history", column: "is_flagged") {
            try Self.exec(opened, sql: "ALTER TABLE history ADD COLUMN is_flagged INTEGER NOT NULL DEFAULT 0;")
        }
    }

    public func insert(_ entry: HistoryEntry) throws {
        let sql = """
            INSERT OR REPLACE INTO history (
                id, created_at, app_name, bundle_id, profile,
                raw_text, final_text, engine_used, stt_ms, cleanup_ms, total_ms, speech_duration_ms,
                used_stage_b, stage_c_rejected, inserted_directly, is_flagged
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, entry.id.uuidString, -1, transient)
        sqlite3_bind_double(stmt, 2, entry.createdAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 3, entry.appName, -1, transient)
        sqlite3_bind_text(stmt, 4, entry.bundleIdentifier, -1, transient)
        sqlite3_bind_text(stmt, 5, entry.profile.rawValue, -1, transient)
        sqlite3_bind_text(stmt, 6, entry.rawText, -1, transient)
        sqlite3_bind_text(stmt, 7, entry.finalText, -1, transient)
        sqlite3_bind_text(stmt, 8, entry.engineUsed.rawValue, -1, transient)
        sqlite3_bind_double(stmt, 9, entry.sttMs)
        sqlite3_bind_double(stmt, 10, entry.cleanupMs)
        sqlite3_bind_double(stmt, 11, entry.totalMs)
        sqlite3_bind_double(stmt, 12, entry.speechDurationMs)
        sqlite3_bind_int(stmt, 13, entry.usedStageB ? 1 : 0)
        sqlite3_bind_int(stmt, 14, entry.stageCRejected ? 1 : 0)
        sqlite3_bind_int(stmt, 15, entry.insertedDirectly ? 1 : 0)
        sqlite3_bind_int(stmt, 16, entry.isFlagged ? 1 : 0)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db)
        }
    }

    public func fetchRecent(limit: Int = 200, search: String = "") throws -> [HistoryEntry] {
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !trimmed.isEmpty
        let filter = hasQuery ? "WHERE final_text LIKE ? OR raw_text LIKE ? OR app_name LIKE ?" : ""
        let sql = """
            SELECT id, created_at, app_name, bundle_id, profile,
                   raw_text, final_text, engine_used, stt_ms, cleanup_ms, total_ms, speech_duration_ms,
                   used_stage_b, stage_c_rejected, inserted_directly, is_flagged
            FROM history \(filter) ORDER BY created_at DESC LIMIT ?;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if hasQuery {
            let pattern = "%\(trimmed)%"
            sqlite3_bind_text(stmt, 1, pattern, -1, transient)
            sqlite3_bind_text(stmt, 2, pattern, -1, transient)
            sqlite3_bind_text(stmt, 3, pattern, -1, transient)
            sqlite3_bind_int(stmt, 4, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        }

        var rows: [HistoryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = Self.colString(stmt, 0)
            let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let appName = Self.colString(stmt, 2)
            let bundleId = Self.colString(stmt, 3)
            let profile = StyleProfileKind(rawValue: Self.colString(stmt, 4)) ?? .casual
            let rawText = Self.colString(stmt, 5)
            let finalText = Self.colString(stmt, 6)
            let engine = SpeechEngineMode(rawValue: Self.colString(stmt, 7)) ?? .cohere2B
            let sttMs = sqlite3_column_double(stmt, 8)
            let cleanupMs = sqlite3_column_double(stmt, 9)
            let totalMs = sqlite3_column_double(stmt, 10)
            let speechDurationMs = sqlite3_column_double(stmt, 11)
            let usedB = sqlite3_column_int(stmt, 12) != 0
            let rejectedC = sqlite3_column_int(stmt, 13) != 0
            let inserted = sqlite3_column_int(stmt, 14) != 0
            let isFlagged = sqlite3_column_int(stmt, 15) != 0

            rows.append(HistoryEntry(
                id: UUID(uuidString: idStr) ?? UUID(),
                createdAt: created,
                appName: appName,
                bundleIdentifier: bundleId,
                profile: profile,
                rawText: rawText,
                finalText: finalText,
                engineUsed: engine,
                sttMs: sttMs,
                cleanupMs: cleanupMs,
                totalMs: totalMs,
                speechDurationMs: speechDurationMs,
                usedStageB: usedB,
                stageCRejected: rejectedC,
                insertedDirectly: inserted,
                isFlagged: isFlagged
            ))
        }
        return rows
    }

    /// A flag lives only as long as its history entry.
    @discardableResult
    public func setFlagged(_ flagged: Bool, for id: UUID) throws -> Bool {
        let sql = "UPDATE history SET is_flagged = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int(stmt, 1, flagged ? 1 : 0)
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Self.lastError(db) }
        return sqlite3_changes(db) > 0
    }

    public func delete(id: UUID) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM history WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Self.lastError(db) }
    }

    public func clearAll() throws {
        try Self.exec(db, sql: "DELETE FROM history;")
    }

    public func count() throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM history;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private static func colString(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private static func tableHasColumn(_ db: OpaquePointer, table: String, column: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if colString(stmt, 1).caseInsensitiveCompare(column) == .orderedSame {
                return true
            }
        }
        return false
    }

    private static func exec(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(errMsg)
            throw NSError(domain: "Cadence.HistoryStore", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static func lastError(_ db: OpaquePointer) -> NSError {
        let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "SQLite error"
        return NSError(domain: "Cadence.HistoryStore", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

// MARK: - JSON Config / Dictionary / Snippets Store

public actor ConfigStore {
    private let paths: CadencePaths
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(paths: CadencePaths = CadencePaths()) {
        self.paths = paths
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    public func loadSettings() -> DictationSettings {
        guard let data = try? Data(contentsOf: paths.configURL),
              let parsed = try? decoder.decode(DictationSettings.self, from: data) else {
            return DictationSettings()
        }
        return parsed
    }

    public func saveSettings(_ settings: DictationSettings) throws {
        try paths.ensureDirectories()
        let data = try encoder.encode(settings)
        try data.write(to: paths.configURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.configURL.path)
    }

    public func loadDictionary() -> [DictionaryEntry] {
        guard let data = try? Data(contentsOf: paths.dictionaryURL),
              let parsed = try? decoder.decode([DictionaryEntry].self, from: data) else {
            return Self.defaultDictionary
        }
        return parsed
    }

    public func saveDictionary(_ entries: [DictionaryEntry]) throws {
        try paths.ensureDirectories()
        let data = try encoder.encode(entries)
        try data.write(to: paths.dictionaryURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.dictionaryURL.path)
    }

    public func loadSnippets() -> [SnippetEntry] {
        guard let data = try? Data(contentsOf: paths.snippetsURL),
              let parsed = try? decoder.decode([SnippetEntry].self, from: data) else {
            return Self.defaultSnippets
        }
        return parsed
    }

    public func saveSnippets(_ entries: [SnippetEntry]) throws {
        try paths.ensureDirectories()
        let data = try encoder.encode(entries)
        try data.write(to: paths.snippetsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.snippetsURL.path)
    }

    public static let defaultDictionary: [DictionaryEntry] = [
        DictionaryEntry(spoken: "whisper flow", replacement: "Wispr Flow"),
        DictionaryEntry(spoken: "t three code", replacement: "T3 Code"),
        DictionaryEntry(spoken: "github", replacement: "GitHub"),
        DictionaryEntry(spoken: "swift pm", replacement: "SwiftPM")
    ]

    public static let defaultSnippets: [SnippetEntry] = [
        SnippetEntry(trigger: "my scheduling link", expansion: "https://cal.com/example", enabled: false)
    ]
}

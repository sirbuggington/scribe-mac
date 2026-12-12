import Foundation
import SQLite3
import XCTest
import FlowCore

final class HistoryFlagTests: XCTestCase {
    private let entry = HistoryEntry(
        createdAt: Date(timeIntervalSince1970: 1_700_000_001),
        appName: "Test", bundleIdentifier: "test.app", profile: .casual,
        rawText: "new sample", finalText: "New sample.", engineUsed: .cohereNano,
        sttMs: 10, cleanupMs: 2, totalMs: 12
    )

    func testFlagCodableAndLegacyDefault() throws {
        XCTAssertFalse(entry.isFlagged)
        var flagged = entry
        flagged.isFlagged = true
        let data = try JSONEncoder().encode(flagged)
        XCTAssertEqual(try JSONDecoder().decode(HistoryEntry.self, from: data), flagged)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "isFlagged")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertEqual(try JSONDecoder().decode(HistoryEntry.self, from: legacyData), entry)
    }

    func testMigrationFlagUpdatesAndRemoval() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite")
        let id = UUID()
        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
                CREATE TABLE history (
                    id TEXT PRIMARY KEY, created_at REAL, app_name TEXT, bundle_id TEXT, profile TEXT,
                    raw_text TEXT, final_text TEXT, engine_used TEXT, stt_ms REAL, cleanup_ms REAL,
                    total_ms REAL, speech_duration_ms REAL, used_stage_b INTEGER, stage_c_rejected INTEGER,
                    inserted_directly INTEGER
                );
                INSERT INTO history VALUES ('\(id.uuidString)', 1700000000, 'Test', 'test.app', 'code',
                    'legacy sample', 'Legacy sample.', '2b', 20, 3, 23, 1500, 1, 0, 0);
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        var legacy: HistoryEntry
        var flagged = entry
        flagged.isFlagged = true
        do {
            let store = try HistoryStore(dbURL: url)
            let migrated = try await store.fetchRecent()
            legacy = try XCTUnwrap(migrated.first)
            XCTAssertEqual(legacy.id, id)
            XCTAssertFalse(legacy.isFlagged)
            let savedFlag = try await store.setFlagged(true, for: id)
            XCTAssertTrue(savedFlag)
            legacy.isFlagged = true
            try await store.insert(flagged)
            let matches = try await store.fetchRecent(search: "legacy")
            XCTAssertEqual(matches, [legacy])
        }

        let reopened = try HistoryStore(dbURL: url)
        let saved = try await reopened.fetchRecent()
        XCTAssertEqual(saved, [flagged, legacy])
        try await reopened.setFlagged(false, for: entry.id)
        let updated = try await reopened.fetchRecent()
        XCTAssertEqual(updated, [entry, legacy])
        try await reopened.delete(id: id)
        let missing = try await reopened.setFlagged(true, for: id)
        XCTAssertFalse(missing)
        let remaining = try await reopened.fetchRecent()
        XCTAssertEqual(remaining, [entry])
        try await reopened.setFlagged(true, for: entry.id)
        try await reopened.clearAll()
        let count = try await reopened.count()
        XCTAssertEqual(count, 0)
    }
}

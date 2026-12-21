import Foundation
import SQLite3
import Testing
@testable import DeckCore

struct SQLiteFixture {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("deck-sqlite-\(UUID().uuidString)")
    var t3: URL { home.appendingPathComponent(".t3/userdata/statev2.sqlite") }
    var orca: URL { home.appendingPathComponent("Library/Application Support/orca/agent-session-domain.db") }
    var openCode: URL { home.appendingPathComponent(".local/share/opencode/opencode.db") }

    func create(_ file: URL, _ sql: String, whileOpen: () throws -> Void = {}) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let opened = sqlite3_open(file.path, &db)
        try #require(opened == SQLITE_OK)
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        try #require(result == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        try whileOpen()
    }
}

func withSQLiteFixture(_ body: (SQLiteFixture) throws -> Void) throws {
    let fixture = SQLiteFixture()
    defer { try? FileManager.default.removeItem(at: fixture.home) }
    try body(fixture)
}

@Test func readOnlySQLiteReadsCommittedWALAndRefusesWrites() throws {
    try withSQLiteFixture { f in
        try f.create(f.openCode, """
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE changes(value INTEGER);
            INSERT INTO changes VALUES (12);
            """) {
            let reader = try #require(ReadOnlySQLite(f.openCode))
            var values: [Int?] = []
            reader.query("SELECT value FROM changes") { values.append($0.integer(0)) }
            #expect(values == [12])
            let wrote = reader.query("INSERT INTO changes VALUES (14)") { _ in }
            #expect(!wrote)
        }
    }
}

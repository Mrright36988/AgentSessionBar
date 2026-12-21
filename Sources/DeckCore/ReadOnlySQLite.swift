import Foundation
import SQLite3

/// Short-lived readers see committed WAL changes without opening a writer or creating a missing database.
final class ReadOnlySQLite {
    private let database: OpaquePointer

    init?(_ file: URL) {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            return nil
        }
        database = handle
    }

    deinit { sqlite3_close(database) }

    /// The row is valid only inside `visit`. A failed prepare or interrupted scan returns false.
    @discardableResult
    func query(_ sql: String, _ parameters: [Int] = [], _ visit: (Row) -> Void) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        for (index, value) in parameters.enumerated() {
            guard sqlite3_bind_int64(statement, Int32(index + 1), Int64(value)) == SQLITE_OK else { return false }
        }
        let row = Row(statement: statement)
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: visit(row)
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
                  let bytes = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: bytes)
        }

        func integer(_ column: Int32) -> Int? {
            guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
            return Int(sqlite3_column_int64(statement, column))
        }
    }
}

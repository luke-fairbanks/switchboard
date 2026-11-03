import Foundation
import SQLite3

/// Reads Codex thread names from its local state database (~/.codex/state_N.sqlite). Read-only.
enum CodexThreads {
    /// The newest state database; the number in its name goes up with Codex's schema version.
    private static var databasePath: String? {
        let dir = NSHomeDirectory() + "/.codex"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names
            .filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
            .max { version($0) < version($1) }
            .map { dir + "/" + $0 }
    }

    private static func version(_ name: String) -> Int {
        Int(name.dropFirst("state_".count).dropLast(".sqlite".count)) ?? 0
    }

    /// The thread's name if you renamed it, otherwise the title Codex gave it.
    static func title(for threadID: String) -> String? {
        title(for: threadID, database: databasePath)
    }

    static func title(for threadID: String, database path: String?) -> String? {
        guard let path else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        let query = "select coalesce(nullif(name, ''), nullif(title, ''), preview) from threads where id = ?"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, threadID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let title = Agent.firstLine(String(cString: text))
        return title.isEmpty ? nil : String(title.prefix(80))
    }
}

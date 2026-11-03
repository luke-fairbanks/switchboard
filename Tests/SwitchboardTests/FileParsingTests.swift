import SQLite3
import XCTest
@testable import Switchboard

/// Parsers that read other apps' files: the Claude app's web storage and session files, agent
/// transcripts, and Codex's thread database.
final class FileParsingTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, _ bytes: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    /// A leveldb record as it appears on disk: binary framing around the key and the JSON value.
    private func record(_ ids: [String], explicit: [String]) -> Data {
        let json = #"{"state":{"unreadIds":\#(quoted(ids)),"explicitUnreadIds":\#(quoted(explicit))},"version":0}"#
        return Data([0x01, 0x8F, 0x00]) + Data("_https://claude.ai\u{0}\u{1}epitaxy-unread-v1".utf8)
            + Data([0x01, 0x5E]) + Data(json.utf8) + Data([0x00, 0x07])
    }

    private func quoted(_ ids: [String]) -> String { "[" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "]" }

    // MARK: Claude unread list

    func testLaterLogRecordWins() throws {
        let log = try write("000012.log", record([], explicit: ["local_a"]) + Data("noise".utf8)
                                + record(["local_x"], explicit: ["local_b", "local_c"]))
        XCTAssertEqual(UnreadWatcher.readExplicitUnread([log]), ["local_b", "local_c"])
    }

    func testLogBeatsTablesAndNewestTableBeatsOlder() throws {
        let old = try write("000005.ldb", record([], explicit: ["local_old"]))
        let new = try write("000009.ldb", record([], explicit: ["local_new"]))
        XCTAssertEqual(UnreadWatcher.readExplicitUnread([old, new]), ["local_new"])
        let log = try write("000010.log", record([], explicit: []))
        XCTAssertEqual(UnreadWatcher.readExplicitUnread([old, new, log]), [])
    }

    func testMissingOrBrokenListIsUnknown() throws {
        let empty = try write("000001.log", Data("nothing here".utf8))
        XCTAssertNil(UnreadWatcher.readExplicitUnread([empty]))
        let cut = try write("000002.log", Data(#"epitaxy-unread-v1{"state":{"explicitUnreadIds":["local_a""#.utf8))
        XCTAssertNil(UnreadWatcher.readExplicitUnread([cut]))
    }

    func testFocusTime() {
        let head = Data(#"{"sessionId":"local_1","cliSessionId":"abc","lastFocusedAt":1791695598782,"title":"x"}"#.utf8)
        XCTAssertEqual(UnreadWatcher.focusTime(in: head)?.timeIntervalSince1970 ?? 0, 1791695598.782, accuracy: 0.001)
        XCTAssertNil(UnreadWatcher.focusTime(in: Data(#"{"lastFocusedAt":null}"#.utf8)))
        XCTAssertNil(UnreadWatcher.focusTime(in: Data("{}".utf8)))
    }

    // MARK: Transcripts

    private func jsonl(_ lines: [[String: Any]]) throws -> String {
        let data = lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n") + "\n"
        return try write("t-\(UUID().uuidString).jsonl", Data(data.utf8)).path
    }

    func testClaudeLastReply() throws {
        let path = try jsonl([
            ["type": "assistant", "message": ["content": [["type": "text", "text": "First"]]]],
            ["type": "user", "message": ["content": "thanks"]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Bash"],
                                                          ["type": "text", "text": "Second\nline"]]]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Read"]]]],
        ])
        XCTAssertEqual(Transcript.lastAssistantMessage(path: path), "Second\nline")
    }

    func testCodexLastReply() throws {
        let path = try jsonl([
            ["type": "response_item", "payload": ["type": "message", "role": "assistant",
                                                  "content": [["type": "output_text", "text": "Old"]]]],
            ["type": "event_msg", "payload": ["type": "agent_message", "message": "Newest"]],
            ["type": "event_msg", "payload": ["type": "token_count"]],
        ])
        XCTAssertEqual(Transcript.lastAssistantMessage(path: path), "Newest")
    }

    func testSkipsBrokenLines() throws {
        let path = dir.appendingPathComponent("broken.jsonl")
        try Data((#"{"type":"assistant","message":{"content":[{"type":"text","text":"Kept"}]}}"# + "\n{\"type\":\"assi").utf8)
            .write(to: path)
        XCTAssertEqual(Transcript.lastAssistantMessage(path: path.path), "Kept")
        XCTAssertNil(Transcript.lastAssistantMessage(path: dir.appendingPathComponent("missing.jsonl").path))
    }

    func testTitleIsTheLatestRename() throws {
        let path = try jsonl([
            ["type": "custom-title", "customTitle": "First name"],
            ["type": "user", "message": ["content": "hi"]],
            ["type": "custom-title", "customTitle": "  Renamed  "],
            ["type": "custom-title", "customTitle": ""],
        ])
        XCTAssertEqual(Transcript.title(path: path), "Renamed")
        XCTAssertNil(Transcript.title(path: try jsonl([["type": "user"]])))
    }

    // MARK: Codex threads

    private func codexDatabase(_ rows: [(id: String, name: String?, title: String?, preview: String?)]) throws -> String {
        let path = dir.appendingPathComponent("state_5.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "create table threads (id text primary key, name text, title text, preview text)",
                                    nil, nil, nil), SQLITE_OK)
        for row in rows {
            func literal(_ s: String?) -> String { s.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "null" }
            let sql = "insert into threads values (\(literal(row.id)), \(literal(row.name)), \(literal(row.title)), \(literal(row.preview)))"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        return path
    }

    func testCodexThreadTitles() throws {
        let db = try codexDatabase([
            ("renamed", "My name", "Generated title", nil),
            ("titled", "", "# Fix the login bug\nDetails", nil),
            ("preview", nil, nil, "Only a preview"),
            ("blank", nil, "", ""),
        ])
        XCTAssertEqual(CodexThreads.title(for: "renamed", database: db), "My name")
        XCTAssertEqual(CodexThreads.title(for: "titled", database: db), "Fix the login bug")
        XCTAssertEqual(CodexThreads.title(for: "preview", database: db), "Only a preview")
        XCTAssertNil(CodexThreads.title(for: "blank", database: db))
        XCTAssertNil(CodexThreads.title(for: "missing", database: db))
        XCTAssertNil(CodexThreads.title(for: "renamed", database: dir.appendingPathComponent("none.sqlite").path))
        XCTAssertNil(CodexThreads.title(for: "renamed", database: nil))
    }
}

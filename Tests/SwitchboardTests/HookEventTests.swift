import XCTest
@testable import Switchboard

final class HookEventTests: XCTestCase {
    private func event(_ json: [String: Any], headers: [String: String] = ["x-agent": "claude"]) -> HookEvent? {
        HookEvent(headers: headers, body: try! JSONSerialization.data(withJSONObject: json))
    }

    func testClaudeToolEvent() throws {
        let e = try XCTUnwrap(event([
            "hook_event_name": "PreToolUse", "session_id": "abc", "cwd": "/tmp/project",
            "transcript_path": "/tmp/abc.jsonl", "tool_name": "Bash",
            "tool_input": ["command": "npm test"],
        ], headers: ["x-agent": "claude", "x-pid": "4242", "x-entrypoint": "claude-desktop"]))
        XCTAssertEqual(e.name, "PreToolUse")
        XCTAssertEqual(e.sessionID, "abc")
        XCTAssertEqual(e.pid, 4242)
        XCTAssertEqual(e.transcriptPath, "/tmp/abc.jsonl")
        XCTAssertEqual(e.activity, "Running npm test")
        XCTAssertEqual(e.permissionAsk, "Wants to run npm test")
        XCTAssertFalse(e.isHeadless)
    }

    func testCodexKeys() throws {
        let e = try XCTUnwrap(event(["type": "agent-turn-complete", "thread-id": "t-1",
                                     "last-assistant-message": "All done", "rollout_path": "/tmp/r.jsonl"],
                                    headers: ["x-agent": "codex"]))
        XCTAssertEqual(e.agent, "codex")
        XCTAssertEqual(e.name, "agent-turn-complete")
        XCTAssertEqual(e.sessionID, "t-1")
        XCTAssertEqual(e.lastAssistantMessage, "All done")
        XCTAssertEqual(e.transcriptPath, "/tmp/r.jsonl")
    }

    func testEmptyStringsAreMissing() throws {
        let e = try XCTUnwrap(event(["hook_event_name": "Stop", "session_id": "", "conversation_id": "c-9"]))
        XCTAssertEqual(e.sessionID, "c-9")
    }

    func testRejectsNonJSON() {
        XCTAssertNil(HookEvent(headers: [:], body: Data("not json".utf8)))
        XCTAssertNil(HookEvent(headers: [:], body: Data("[1,2]".utf8)))
    }

    func testHeadlessRuns() throws {
        let sdk = try XCTUnwrap(event(["hook_event_name": "Stop"], headers: ["x-entrypoint": "sdk-cli"]))
        XCTAssertTrue(sdk.isHeadless)
        let blank = try XCTUnwrap(event(["hook_event_name": "Stop"], headers: ["x-entrypoint": ""]))
        XCTAssertNil(blank.entrypoint)
        XCTAssertFalse(blank.isHeadless)
    }

    func testPermissionAsks() throws {
        func ask(_ tool: String, _ input: [String: Any] = [:]) -> String {
            event(["hook_event_name": "PermissionRequest", "tool_name": tool, "tool_input": input])!.permissionAsk
        }
        XCTAssertEqual(ask("Edit", ["file_path": "/a/b/Router.swift"]), "Wants to edit Router.swift")
        XCTAssertEqual(ask("Write"), "Wants to edit a file")
        XCTAssertEqual(ask("apply_patch"), "Wants to edit files")
        XCTAssertEqual(ask("WebFetch", ["url": "https://example.com/x"]), "Wants to open example.com")
        XCTAssertEqual(ask("mcp__github__create_issue"), "Wants to use issue")
        XCTAssertEqual(ask("Grep"), "Wants to use Grep")
        XCTAssertEqual(ask("exec_command", ["command": ["git", "push"]]), "Wants to run git push")
        let long = ask("Bash", ["command": String(repeating: "x", count: 60)])
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertEqual(long.count, "Wants to run ".count + 43)
        XCTAssertEqual(event(["hook_event_name": "PermissionRequest"])!.permissionAsk, "Waiting for permission")
    }

    func testActivities() throws {
        func activity(_ tool: String?, _ input: [String: Any] = [:]) -> String? {
            var json: [String: Any] = ["hook_event_name": "PreToolUse", "tool_input": input]
            if let tool { json["tool_name"] = tool }
            return event(json)!.activity
        }
        XCTAssertNil(activity(nil))
        XCTAssertEqual(activity("Read", ["file_path": "/x/Models.swift"]), "Reading Models.swift")
        XCTAssertEqual(activity("Edit", ["file_path": "/x/y.ts"]), "Editing y.ts")
        XCTAssertEqual(activity("Glob"), "Searching the code")
        XCTAssertEqual(activity("Task"), "Running a subagent")
        XCTAssertEqual(activity("Bash", ["command": "\n\n  ls -la\nmore"]), "Running ls -la")
        XCTAssertEqual(activity("Bash"), "Running a command")
        XCTAssertNil(activity("AskUserQuestion"))
        XCTAssertEqual(activity("mcp__linear__list_issues"), "Using issues")
    }

    func testAskedQuestion() throws {
        let e = try XCTUnwrap(event([
            "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [
                ["question": "Which database?", "options": [["label": "Postgres", "description": "Relational"],
                                                            ["label": "SQLite"]]],
                ["question": "Second?"],
            ]],
        ]))
        let q = try XCTUnwrap(e.askedQuestion)
        XCTAssertEqual(q.text, "Which database? (+1 more)")
        XCTAssertEqual(q.options.map(\.label), ["Postgres", "SQLite"])
        XCTAssertEqual(q.options.first?.detail, "Relational")
        XCTAssertEqual(q.options.last?.number, 2)
        XCTAssertNil(event(["hook_event_name": "PreToolUse", "tool_name": "Bash"])!.askedQuestion)
    }
}

final class CodexBackgroundRunTests: XCTestCase {
    private func event(_ json: [String: Any], agent: String = "codex") -> HookEvent {
        HookEvent(headers: ["x-agent": agent], body: try! JSONSerialization.data(withJSONObject: json))!
    }

    func testNullTranscriptIsABackgroundRun() {
        let e = event(["hook_event_name": "Stop", "session_id": "t", "transcript_path": NSNull(),
                       "last_assistant_message": #"{"suggestion":"Fix the gate"}"#])
        XCTAssertTrue(e.isCodexBackgroundRun)
    }

    func testRealThreadsAndOtherAgentsAreNot() {
        XCTAssertFalse(event(["hook_event_name": "Stop", "session_id": "t",
                              "transcript_path": "/x/rollout-t.jsonl"]).isCodexBackgroundRun)
        // No transcript key at all says nothing either way.
        XCTAssertFalse(event(["hook_event_name": "Stop", "session_id": "t"]).isCodexBackgroundRun)
        XCTAssertFalse(event(["hook_event_name": "Stop", "session_id": "t", "transcript_path": NSNull()],
                             agent: "claude").isCodexBackgroundRun)
    }
}

final class ScriptedRunTests: XCTestCase {
    func testTellsOneShotRunsFromChats() {
        XCTAssertTrue(AgentStore.isScripted(["claude", "-p", "--output-format", "json", "--no-session-persistence"]))
        XCTAssertTrue(AgentStore.isScripted(["/usr/local/bin/claude", "--print", "hello"]))
        // How the Claude app runs a chat.
        XCTAssertFalse(AgentStore.isScripted(["claude", "--output-format", "stream-json", "--verbose", "--input-format", "stream-json"]))
        XCTAssertFalse(AgentStore.isScripted(["claude"]))
    }
}

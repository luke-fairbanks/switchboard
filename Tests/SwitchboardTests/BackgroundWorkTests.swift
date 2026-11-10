import XCTest
@testable import Switchboard

/// Lines shaped like a Claude Code session log's, compact JSON one per line.
private enum Log {
    static let t0 = "2026-11-09T20:00:00.000Z"
    static let start = ISO8601DateFormatter().date(from: "2026-11-09T20:00:00Z")!

    static func toolUse(_ id: String, _ name: String, _ input: String, sidechain: Bool = false) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"timestamp":"\#(t0)","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}]}}"#
    }

    static func result(_ id: String, _ text: String, error: Bool = false) -> String {
        #"{"type":"user","timestamp":"\#(t0)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":\#(error),"content":\#(json(text))}]}}"#
    }

    static func notice(task: String, toolUse: String? = nil, status: String?) -> String {
        var text = "<task-notification>\n<task-id>\(task)</task-id>\n"
        if let toolUse { text += "<tool-use-id>\(toolUse)</tool-use-id>\n" }
        if let status { text += "<status>\(status)</status>\n" }
        text += "<summary>Background command finished</summary>\n</task-notification>"
        return #"{"type":"user","timestamp":"\#(t0)","message":{"role":"user","content":\#(json(text))}}"#
    }

    static func queued(task: String, status: String) -> String {
        let text = "<task-notification>\n<task-id>\(task)</task-id>\n<status>\(status)</status>\n</task-notification>"
        return #"{"type":"attachment","timestamp":"\#(t0)","attachment":{"type":"queued_command","prompt":\#(json(text))}}"#
    }

    static func json(_ s: String) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed), encoding: .utf8)!
    }

    static func state(_ lines: [String]) -> BackgroundWork.State {
        var state = BackgroundWork.State()
        state.read(Data((lines.joined(separator: "\n") + "\n").utf8))
        return state
    }
}

final class BackgroundWorkTests: XCTestCase {
    private let soon = Log.start.addingTimeInterval(60)

    func testBackgroundCommandWaitsUntilItsReportArrives() {
        let launch = [
            Log.toolUse("toolu_1", "Bash", #"{"command":"gh pr checks 12 --watch && gh pr merge 12","description":"Merge PR 12 once CI is green","run_in_background":true}"#),
            Log.result("toolu_1", "Command running in background with ID: b1abc. Output is being written to: /tmp/b1abc.output."),
        ]
        let waits = Log.state(launch).waits(at: soon)
        XCTAssertEqual(waits.map(\.kind), [.command])
        XCTAssertEqual(waits.first?.label, "Merge PR 12 once CI is green")
        XCTAssertEqual(waits.first?.until, Log.start.addingTimeInterval(3600))

        XCTAssertEqual(Log.state(launch + [Log.notice(task: "b1abc", toolUse: "toolu_1", status: "completed")]).waits(at: soon), [])
        XCTAssertEqual(Log.state(launch + [Log.notice(task: "b1abc", status: "failed")]).waits(at: soon), [])
        // A report can arrive while the chat is busy and sit in its queue.
        XCTAssertEqual(Log.state(launch + [Log.queued(task: "b1abc", status: "completed")]).waits(at: soon), [])
        // Past its time it's no longer expected.
        XCTAssertEqual(Log.state(launch).waits(at: Log.start.addingTimeInterval(3601)), [])
    }

    func testServerLeftRunningIsNotAWait() {
        let lines = [
            Log.toolUse("toolu_1", "Bash", #"{"command":"npm run dev:local < /dev/null > .local/dev.log 2>&1","description":"Start the lean local stack and dev server","run_in_background":true}"#),
            Log.result("toolu_1", "Command running in background with ID: b2def."),
            Log.toolUse("toolu_2", "Bash", #"{"command":"npm test","description":"Run the tests"}"#),
        ]
        XCTAssertEqual(Log.state(lines).waits(at: soon), [])
    }

    func testTellsServersFromJobs() {
        let service = BackgroundWork.State.isService
        XCTAssertTrue(service("npm run dev", "Run the app"))
        XCTAssertTrue(service("next dev -p 3000", ""))
        XCTAssertTrue(service("cd web && pnpm storybook", "Bring up Storybook"))
        XCTAssertTrue(service("./run.sh", "Restart the API on the board branch"))
        XCTAssertTrue(service("tail -f server.log | grep ERROR", ""))
        XCTAssertFalse(service("until curl -s localhost:3000; do sleep 2; done", "Wait for the dev server to answer"))
        XCTAssertFalse(service("gh pr checks 12 --watch", "Watch CI on PR 12"))
        XCTAssertFalse(service("vite build", "Build the web app"))
        XCTAssertFalse(service("npm test -- --run", "Run the full web test suite"))
        XCTAssertFalse(service("docker compose up -d && sleep 5", "Bring the containers up detached"))
    }

    func testExpectedDuration() {
        XCTAssertEqual(BackgroundWork.State.expectedDuration(of: "sleep 22600; bash check.sh"), 22600 + 900)
        XCTAssertEqual(BackgroundWork.State.expectedDuration(of: "until done; do sleep 30; done"), 3600)
        XCTAssertEqual(BackgroundWork.State.expectedDuration(of: "gh run watch 123"), 3600)
    }

    func testBackgroundAgentEndsByItsAgentID() {
        let lines = [
            Log.toolUse("toolu_1", "Agent", #"{"description":"Review the migration","prompt":"…","run_in_background":true}"#),
            Log.result("toolu_1", "Async agent launched successfully.\nagentId: a73a90e089a99653f (internal ID - do not mention to user.)"),
        ]
        XCTAssertEqual(Log.state(lines).waits(at: soon).map(\.label), ["Review the migration"])
        XCTAssertEqual(Log.state(lines + [Log.notice(task: "a73a90e089a99653f", status: "completed")]).waits(at: soon), [])
        // A subagent run in the foreground finishes inside the turn.
        XCTAssertEqual(Log.state([Log.toolUse("toolu_2", "Agent", #"{"description":"Look around","prompt":"…"}"#)]).waits(at: soon), [])
    }

    func testMonitorEventsDontEndTheWatch() {
        let lines = [
            Log.toolUse("toolu_1", "Monitor", #"{"command":"tail -f ci.log","description":"CI checks on PR 378","timeout_ms":600000}"#),
            Log.result("toolu_1", "Monitor started (task bu689ik6d, timeout 600000ms). You will be notified on each event."),
            Log.notice(task: "bu689ik6d", status: nil),
        ]
        let waits = Log.state(lines).waits(at: soon)
        XCTAssertEqual(waits.map(\.kind), [.monitor])
        XCTAssertEqual(waits.first?.until, Log.start.addingTimeInterval(600 + 300))
        XCTAssertEqual(Log.state(lines + [Log.notice(task: "bu689ik6d", status: "completed")]).waits(at: soon), [])
        // A standing watch isn't something it waits to finish.
        let standing = Log.toolUse("toolu_2", "Monitor", #"{"command":"tail -f app.log","description":"App errors","persistent":true}"#)
        XCTAssertEqual(Log.state([standing, Log.result("toolu_2", "Monitor started (task bx1, persistent).")]).waits(at: soon), [])
    }

    func testStoppedOrFailedToStartIsNotAWait() {
        let launch = Log.toolUse("toolu_1", "Bash", #"{"command":"npm test","description":"Run the tests","run_in_background":true}"#)
        let stopped = [launch, Log.result("toolu_1", "Command running in background with ID: b9."),
                       Log.toolUse("toolu_2", "TaskStop", #"{"task_id":"b9"}"#)]
        XCTAssertEqual(Log.state(stopped).waits(at: soon), [])
        XCTAssertEqual(Log.state([launch, Log.result("toolu_1", "Permission denied", error: true)]).waits(at: soon), [])
    }

    func testScheduledCheckIn() {
        let scheduled = Log.toolUse("toolu_1", "ScheduleWakeup", #"{"delaySeconds":1200,"reason":"watching CI","prompt":"/loop check CI"}"#)
        let waits = Log.state([scheduled]).waits(at: soon)
        XCTAssertEqual(waits.map(\.kind), [.checkIn])
        XCTAssertEqual(waits.first?.until, Log.start.addingTimeInterval(1200 + BackgroundWork.checkInGrace))
        XCTAssertEqual(Log.state([scheduled]).waits(at: Log.start.addingTimeInterval(1600)), [])
        XCTAssertEqual(Log.state([scheduled, Log.toolUse("toolu_2", "ScheduleWakeup", #"{"stop":true}"#)]).waits(at: soon), [])
    }

    func testChatItStarted() {
        let start = Log.toolUse("toolu_1", "mcp__ccd_session__start_session", #"{"title":"Redesign settings","prompt":"…"}"#)
        let started = Log.result("toolu_1", #"Started session "Redesign settings" (session_id: local_4b73c3b0-9878-4708-8279-959429cf727e). It runs on its own; you get a note here when its turn ends."#)
        let waits = Log.state([start, started]).waits(at: soon)
        XCTAssertEqual(waits.map(\.kind), [.chat])
        XCTAssertEqual(waits.first?.id, "local_4b73c3b0-9878-4708-8279-959429cf727e")
        XCTAssertEqual(waits.first?.label, "Redesign settings")
        // A proposal waits for you to start it; nothing runs yet.
        let proposed = Log.result("toolu_1", #"Proposed "Redesign settings" (task_id: task_7eddcbe9). The user sees a card and nothing runs until they start it."#)
        XCTAssertEqual(Log.state([start, proposed]).waits(at: soon), [])
    }

    func testSubagentLinesDontCount() {
        let lines = [
            Log.toolUse("toolu_1", "Bash", #"{"command":"npm test","description":"Run the tests","run_in_background":true}"#, sidechain: true),
            Log.result("toolu_1", "Command running in background with ID: b3."),
        ]
        XCTAssertEqual(Log.state(lines).waits(at: soon), [])
    }

    func testReadsTheLogAsItGrows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgwork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("chat.jsonl").path
        let launch = [
            Log.toolUse("toolu_1", "Bash", #"{"command":"npm test","description":"Run the tests","run_in_background":true}"#),
            Log.result("toolu_1", "Command running in background with ID: b4."),
        ]
        try Data((launch.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        let work = BackgroundWork()
        XCTAssertEqual(work.state(of: path).waits(at: soon).count, 1)

        // Half a line (the app is mid-write) isn't read yet; the rest of it is, once it lands.
        let report = Data((Log.notice(task: "b4", status: "completed") + "\n").utf8)
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: report.prefix(40))
        XCTAssertEqual(work.state(of: path).waits(at: soon).count, 1)
        try handle.write(contentsOf: report.dropFirst(40))
        try handle.close()
        XCTAssertEqual(work.state(of: path).waits(at: soon).count, 0)
    }

    func testWaitSummary() {
        var agent = Agent(id: "session:1", kind: .claude, cwd: "/tmp")
        agent.state = .working
        agent.task = "Ship the fix"
        XCTAssertNil(agent.waitSummary)
        XCTAssertEqual(agent.summary, "Ship the fix")
        let job = Wait(kind: .command, id: "b1", label: "Merge PR 12 once CI is green", started: Log.start, until: soon)
        agent.waits = [job]
        XCTAssertEqual(agent.summary, "Waiting on: Merge PR 12 once CI is green")
        agent.waits = [job, Wait(kind: .chat, id: "local_1", label: "Redesign settings", started: Log.start, until: soon)]
        XCTAssertEqual(agent.summary, "Waiting on: Merge PR 12 once CI is green (+1 more)")
        agent.waits = [Wait(kind: .chat, id: "local_1", label: "Redesign settings", started: Log.start, until: soon)]
        XCTAssertEqual(agent.summary, "Waiting on the “Redesign settings” chat")
    }
}

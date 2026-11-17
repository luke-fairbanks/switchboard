import XCTest
@testable import Switchboard

final class ModelTests: XCTestCase {
    func testFirstLineStripsMarkdown() {
        XCTAssertEqual(Agent.firstLine("\n\n## Summary\nMore"), "Summary")
        XCTAssertEqual(Agent.firstLine("- **Fixed** the `parser`"), "Fixed the parser")
        XCTAssertEqual(Agent.firstLine("1. See [the docs](https://x.dev) now"), "See the docs now")
        XCTAssertEqual(Agent.firstLine("> quoted"), "quoted")
        XCTAssertEqual(Agent.firstLine("plain"), "plain")
        XCTAssertEqual(Agent.firstLine("   "), "")
        XCTAssertEqual(Agent.firstLine("```\n**Yesterday**\n- shipped"), "Yesterday")
        XCTAssertEqual(Agent.firstLine("```swift\nlet x = 1\n```"), "let x = 1")
    }

    func testInjectedPrompts() {
        XCTAssertTrue(Agent.isInjected("<task-notification>\nDone"))
        XCTAssertTrue(Agent.isInjected("<system-reminder>x</system-reminder>"))
        XCTAssertFalse(Agent.isInjected("Fix the <div> layout"))
        XCTAssertFalse(Agent.isInjected("< not a tag"))
    }

    func testMarkedDisplayState() {
        var agent = Agent(id: "session:1", kind: .claude, cwd: "/tmp")
        agent.markedUnread = true
        agent.state = .done
        XCTAssertEqual(agent.displayState, .marked)
        agent.state = .needsYou
        XCTAssertEqual(agent.displayState, .needsYou)
        agent.state = .working
        XCTAssertEqual(agent.displayState, .working)
    }

    func testSnoozeKeepsItOutOfTheInbox() {
        var agent = Agent(id: "session:1", kind: .claude, cwd: "/tmp")
        agent.state = .needsYou
        XCTAssertTrue(agent.inInbox)
        agent.snoozedUntil = Date().addingTimeInterval(60)
        XCTAssertTrue(agent.isSnoozed)
        XCTAssertFalse(agent.inInbox)
        agent.snoozedUntil = Date().addingTimeInterval(-1)
        XCTAssertTrue(agent.inInbox)
    }

    func testNoteReplacesQuietSummaries() {
        var agent = Agent(id: "session:1", kind: .claude, cwd: "/tmp")
        agent.note = "Waiting on Sam's review"
        agent.lastMessage = "# Shipped"
        agent.state = .done
        XCTAssertEqual(agent.summary, "Waiting on Sam's review")
        agent.state = .needsYou
        agent.notice = "Wants to run npm test"
        XCTAssertEqual(agent.summary, "Wants to run npm test")
        agent.note = nil
        agent.state = .done
        XCTAssertEqual(agent.summary, "Shipped")
    }

    func testShortAgo() {
        let now = Date()
        XCTAssertEqual(shortAgo(now.addingTimeInterval(-10), now: now), "now")
        XCTAssertEqual(shortAgo(now.addingTimeInterval(-50), now: now), "1m")
        XCTAssertEqual(shortAgo(now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(shortAgo(now.addingTimeInterval(-3 * 86400), now: now), "3d")
    }

    @MainActor
    func testReminderDurations() {
        XCTAssertEqual(Notifier.duration(30), "1 minute")
        XCTAssertEqual(Notifier.duration(12 * 60 + 5), "12 minutes")
        XCTAssertEqual(Notifier.duration(3600), "1 hour")
        XCTAssertEqual(Notifier.duration(2 * 3600 + 60), "2 hours 1 minute")
    }
}

final class HeartbeatTests: XCTestCase {
    func testQuietCheckIn() throws {
        let reply = """
        <heartbeat> <automation_id>cuidaro-lead-routing</automation_id> <decision>DONT_NOTIFY</decision> \
        <message>All four queues remain full.</message> </heartbeat>
        """
        let heartbeat = try XCTUnwrap(Heartbeat(reply: reply))
        XCTAssertFalse(heartbeat.notify)
        XCTAssertEqual(heartbeat.message, "All four queues remain full.")
    }

    func testCheckInThatWantsYou() throws {
        let heartbeat = try XCTUnwrap(Heartbeat(reply: "\n<heartbeat><decision>notify</decision><message>\n  Queue 2 is empty  \n</message>"))
        XCTAssertTrue(heartbeat.notify)
        XCTAssertEqual(heartbeat.message, "Queue 2 is empty")
    }

    func testOnlyAnExplicitNoStaysQuiet() throws {
        let heartbeat = try XCTUnwrap(Heartbeat(reply: "<heartbeat><message>Something odd</message>"))
        XCTAssertTrue(heartbeat.notify)
        XCTAssertNil(try XCTUnwrap(Heartbeat(reply: "<heartbeat><decision>DONT_NOTIFY</decision><message></message>")).message)
    }

    func testPromptsAndOrdinaryReplies() {
        XCTAssertTrue(Heartbeat.isHeartbeat("  <heartbeat>\n  <automation_id>x</automation_id>"))
        XCTAssertFalse(Heartbeat.isHeartbeat("Here's the <heartbeat> tag you asked about"))
        XCTAssertNil(Heartbeat(reply: "Done. The queues are full."))
    }
}

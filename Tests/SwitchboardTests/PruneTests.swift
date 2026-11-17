import XCTest
@testable import Switchboard

/// Which chats stay on the strip: the cases from a night of agents.
final class PruneTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 3600

    private func agent(_ state: AgentState, quietFor hours: Double, waits: Bool = false, marked: Bool = false) -> Agent {
        var agent = Agent(id: "session:1", kind: .claude, cwd: "/tmp")
        agent.state = state
        agent.lastHookAt = now.addingTimeInterval(-hours * hour)
        agent.markedUnread = marked
        if waits { agent.waits = [Wait(kind: .command, id: "b1", label: "CI", started: now, until: now.addingTimeInterval(hour))] }
        return agent
    }

    private func fate(_ agent: Agent, alive: Bool?) -> AgentStore.Fate {
        AgentStore.fate(of: agent, processAlive: alive, now: now)
    }

    func testFinishedWorkStaysUntilSeen() {
        // Finished at midnight, still unseen in the morning, process still running.
        XCTAssertEqual(fate(agent(.done, quietFor: 9), alive: true), .keep)
        // The app ended its process; the chat stays, its process is forgotten.
        XCTAssertEqual(fate(agent(.done, quietFor: 9), alive: false), .processEnded)
        XCTAssertEqual(fate(agent(.done, quietFor: 9), alive: nil), .keep)
        // Not forever.
        XCTAssertEqual(fate(agent(.done, quietFor: 73), alive: true), .drop)
    }

    func testRunningChatStaysHoweverQuiet() {
        XCTAssertEqual(fate(agent(.working, quietFor: 10), alive: true), .keep)
        XCTAssertEqual(fate(agent(.needsYou, quietFor: 30), alive: true), .keep)
    }

    func testChatWhoseProcessEndedMidTurnIsStopped() {
        XCTAssertEqual(fate(agent(.working, quietFor: 1), alive: false), .stopped)
        XCTAssertEqual(fate(agent(.needsYou, quietFor: 1), alive: false), .stopped)
    }

    func testWithoutAProcessQuietTimeDecides() {
        XCTAssertEqual(fate(agent(.working, quietFor: 5), alive: nil), .keep)
        XCTAssertEqual(fate(agent(.working, quietFor: 7), alive: nil), .drop)
        XCTAssertEqual(fate(agent(.working, quietFor: 7, waits: true), alive: nil), .keep)
        XCTAssertEqual(fate(agent(.needsYou, quietFor: 23), alive: nil), .keep)
        XCTAssertEqual(fate(agent(.needsYou, quietFor: 25), alive: nil), .drop)
    }

    func testChatsYouveSeenLeave() {
        XCTAssertEqual(fate(agent(.idle, quietFor: 1), alive: true), .keep)
        XCTAssertEqual(fate(agent(.idle, quietFor: 5), alive: true), .drop)
        XCTAssertEqual(fate(agent(.idle, quietFor: 1), alive: false), .drop)
    }

    func testPinnedChatsStayWhateverHappens() {
        var seen = agent(.idle, quietFor: 30)
        seen.pinnedAt = now
        XCTAssertEqual(fate(seen, alive: true), .keep)
        XCTAssertEqual(fate(seen, alive: nil), .keep)
        XCTAssertEqual(fate(seen, alive: false), .processEnded)
        var old = agent(.done, quietFor: 24 * 5)
        old.pinnedAt = now
        XCTAssertEqual(fate(old, alive: nil), .keep)
        // Pinned or not, one whose process ended mid-turn shows as stopped.
        var busy = agent(.working, quietFor: 1)
        busy.pinnedAt = now
        XCTAssertEqual(fate(busy, alive: false), .stopped)
    }

    private func copy(_ session: String, app: String?, chat: String? = "local_1", spokeAt: Double) -> Agent {
        var agent = Agent(id: "session:\(session)", kind: .claude, cwd: "/tmp")
        agent.appSessionID = chat
        agent.hostApp = app.map { HostApp(pid: 1, bundlePath: $0, bundleID: "com.anthropic.claudefordesktop") }
        agent.lastHookAt = now.addingTimeInterval(spokeAt)
        return agent
    }

    func testPinBelongsToTheChatInOneApp() {
        // Followed into a new session in the same app; separate from the other app's copy.
        let first = copy("a", app: "/Applications/Claude.app", spokeAt: 0)
        let forked = copy("b", app: "/Applications/Claude.app", spokeAt: 10)
        let otherApp = copy("c", app: "/Apps/Claude micro.app", spokeAt: 20)
        XCTAssertEqual(first.pinKey, forked.pinKey)
        XCTAssertNotEqual(first.pinKey, otherApp.pinKey)
        XCTAssertEqual(copy("d", app: nil, spokeAt: 0).pinKey, "session:d")
    }

    func testOnlyCopiesInTheSameAppAreDuplicates() {
        let agents = [copy("a", app: "/Applications/Claude.app", spokeAt: 0),
                      copy("b", app: "/Applications/Claude.app", spokeAt: 10),
                      copy("c", app: "/Apps/Claude micro.app", spokeAt: 20),
                      copy("d", app: nil, spokeAt: 30)]
        XCTAssertEqual(AgentStore.staleCopies(agents), ["session:a"])
    }

    func testMarkedUnreadStaysUntilUnmarked() {
        XCTAssertEqual(fate(agent(.idle, quietFor: 100, marked: true), alive: nil), .keep)
        XCTAssertEqual(fate(agent(.idle, quietFor: 1, marked: true), alive: false), .processEnded)
    }
}

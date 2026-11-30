import XCTest
@testable import Switchboard

/// Claude chats with activity you haven't opened, read from the apps' chat lists.
final class UnseenTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ session: String, _ local: String = "local_1", active minutes: Double, task: String? = nil)
        -> (head: UnreadWatcher.ChatHead, chat: UnseenChat) {
        let at = t0.addingTimeInterval(minutes * 60)
        let head = UnreadWatcher.ChatHead(sessionID: session, title: session, cwd: "/tmp", archived: false,
                                          lastActivity: at, lastFocused: nil, scheduledTask: task)
        return (head, UnseenChat(sessionID: session, localID: local, title: session, cwd: "/tmp", host: nil, lastActivity: at))
    }

    func testActivityAfterYouLookedIsUnseen() {
        let chats = [item("a", active: 10), item("b", active: 10), item("c", active: 10)]
        let focused = ["a": t0, "b": t0.addingTimeInterval(20 * 60), "c": t0.addingTimeInterval(10 * 60 - 1)]
        // a: looked before the reply. b: looked after. c: opening it touched both times.
        XCTAssertEqual(UnreadWatcher.unseen(chats, focused: focused).map(\.sessionID), ["a"])
    }

    func testOneConversationListedInTwoProfilesCountsOnce() {
        let chats = [item("a", "local_1", active: 5), item("a", "local_2", active: 9)]
        let unseen = UnreadWatcher.unseen(chats, focused: [:])
        XCTAssertEqual(unseen.map(\.localID), ["local_2"])
        // Opened in either profile after its latest activity: seen.
        XCTAssertTrue(UnreadWatcher.unseen(chats, focused: ["a": t0.addingTimeInterval(20 * 60)]).isEmpty)
    }

    func testOnlyAScheduledTasksNewestRun() {
        let chats = [item("mon", active: 0, task: "standup"), item("tue", active: 1440, task: "standup"), item("x", active: 5)]
        XCTAssertEqual(Set(UnreadWatcher.unseen(chats, focused: [:]).map(\.sessionID)), ["tue", "x"])
    }

    func testReadsTheChatListFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("local_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"sessionId":"local_1","cliSessionId":"abc","cwd":"/w","lastFocusedAt":1800000000000,"lastActivityAt":1800000600000,"isArchived":false,"title":"Measurements","scheduledTaskId":"t1"}"#.utf8).write(to: file)
        let head = try XCTUnwrap(UnreadWatcher.readHead(file))
        XCTAssertEqual(head.sessionID, "abc")
        XCTAssertEqual(head.title, "Measurements")
        XCTAssertEqual(head.lastActivity, t0.addingTimeInterval(600))
        XCTAssertEqual(head.lastFocused, t0)
        XCTAssertEqual(head.scheduledTask, "t1")
    }

    func testOnlyAFinishedTurnCountsNotAnyActivity() {
        func head(edge: Double?, sent: Double?, activity: Double = 100) -> UnreadWatcher.ChatHead {
            UnreadWatcher.ChatHead(sessionID: "a", title: nil, cwd: "/", archived: false,
                                   lastActivity: t0.addingTimeInterval(activity), lastFocused: nil, scheduledTask: nil,
                                   lastTurnEdge: edge.map { t0.addingTimeInterval($0) }, lastUserMessage: sent.map { t0.addingTimeInterval($0) })
        }
        // Finished 25 seconds after your message.
        XCTAssertEqual(head(edge: 25, sent: 0).finishedAt, t0.addingTimeInterval(25))
        // The turn just started (edge and message together): still working.
        XCTAssertNil(head(edge: 0, sent: 0).finishedAt)
        // You've sent something since the last turn ended: working on it.
        XCTAssertNil(head(edge: 0, sent: 60).finishedAt)
        // Older app versions: activity is all there is.
        XCTAssertEqual(head(edge: nil, sent: nil).finishedAt, t0.addingTimeInterval(100))
    }

    func testReadsAProcesssArgumentsFromTheKernel() {
        XCTAssertEqual(UnreadWatcher.arguments(of: getpid()), CommandLine.arguments)
        XCTAssertNil(UnreadWatcher.arguments(of: -1))
    }

    func testAChatFoundUnseenStaysUntilSeenThenGoes() {
        // Never reported through hooks: its last change stands in for quiet time.
        var agent = Agent(id: "session:abc", kind: .claude, cwd: "/tmp")
        agent.state = .done
        agent.lastChange = t0
        XCTAssertEqual(AgentStore.fate(of: agent, processAlive: nil, now: t0.addingTimeInterval(10 * 3600)), .keep)
        agent.state = .idle
        XCTAssertEqual(AgentStore.fate(of: agent, processAlive: nil, now: t0.addingTimeInterval(5 * 3600)), .drop)
    }
}

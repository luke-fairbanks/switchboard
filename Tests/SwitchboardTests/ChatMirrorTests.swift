import XCTest
@testable import Switchboard

/// Sharing Code chats between Claude profiles: which chats are copied, what's left out of a copy,
/// and how Switchboard tells whether a running app has loaded one yet.
final class ChatMirrorTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-mirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func chat(_ id: String, session: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["sessionId": id, "cliSessionId": session, "cwd": "/Users/me/code/app", "title": "Fix login",
         "isArchived": false, "lastFocusedAt": 1791695598782,
         "remoteMcpServersConfig": [["uuid": "connector-of-account-a", "name": "Docs"]],
         "enabledMcpTools": ["connector-of-account-a:search": true]].merging(extra) { _, new in new }
    }

    /// A profile folder laid out like the app's: <data>/claude-code-sessions/<account>/<org>/.
    private func profile(_ name: String, account: String = "acct", org: String = "org") throws -> ClaudeProfile {
        let data = dir.appendingPathComponent(name)
        let chats = data.appendingPathComponent("claude-code-sessions/\(account)/\(org)")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        return ClaudeProfile(dataDir: data, chatsDir: chats)
    }

    private func save(_ chat: [String: Any], in profile: ClaudeProfile) throws {
        let id = chat["sessionId"] as! String
        try JSONSerialization.data(withJSONObject: chat).write(to: profile.chatFile(id))
    }

    private func mirror() -> ChatMirror { ChatMirror(ledgerURL: dir.appendingPathComponent("mirrored.json")) }

    // MARK: What a copy holds

    func testCopyLeavesOutPerAccountSettings() {
        let copy = ChatMirror.stripped(chat("local_1", session: "s1", ["scheduledTaskId": "daily", "isStarred": true]))
        XCTAssertNil(copy["remoteMcpServersConfig"])
        XCTAssertNil(copy["enabledMcpTools"])
        XCTAssertNil(copy["scheduledTaskId"])
        XCTAssertEqual(copy["cliSessionId"] as? String, "s1")
        XCTAssertEqual(copy["isStarred"] as? Bool, true)
    }

    /// Switchboard finds a chat's session id and focus time in the first 4 KB of its file, so a copy
    /// keeps them up front even when a big field sorts earlier.
    func testEncodedCopyKeepsHeadFieldsFirst() throws {
        let big = ["append": String(repeating: "x", count: 20_000)]
        let original = chat("local_1", session: "s1", ["promptAppendSnapshot": big, "alwaysAllowedReasons": [String]()])
        let data = try XCTUnwrap(ChatMirror.encode(original))
        let head = data.prefix(4096)
        XCTAssertNotNil(head.range(of: Data(#""cliSessionId":"s1""#.utf8)))
        XCTAssertEqual(UnreadWatcher.focusTime(in: head)?.timeIntervalSince1970 ?? 0, 1791695598.782, accuracy: 0.001)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded as NSDictionary, original as NSDictionary)
        XCTAssertNotNil(data.range(of: Data(#""cwd":"/Users/me/code/app""#.utf8)), "slashes stay unescaped")
    }

    func testWhichChatsAreShared() {
        let have: Set<String> = ["s1"]
        XCTAssertTrue(ChatMirror.shouldMirror(chat("local_1", session: "s1"), transcripts: have))
        XCTAssertFalse(ChatMirror.shouldMirror(chat("local_1", session: "s2"), transcripts: have), "no conversation on disk")
        XCTAssertFalse(ChatMirror.shouldMirror(chat("local_1", session: "s1", ["isArchived": true]), transcripts: have))
        XCTAssertFalse(ChatMirror.shouldMirror(chat("local_1", session: "s1", ["scheduledTaskId": "daily"]), transcripts: have))
        XCTAssertFalse(ChatMirror.shouldMirror(chat("local_1", session: "s1", ["transcriptUnavailable": true]), transcripts: have))
    }

    // MARK: Profiles

    func testProfileName() throws {
        XCTAssertEqual(try profile("Claude-Micro").name, "Claude Micro")
        XCTAssertTrue(try profile("Claude").isDefault)
        XCTAssertFalse(try profile("Claude-Micro").isDefault)
    }

    /// The signed-in account's folder, and within it the organization with the latest chat.
    func testChatsDirFollowsSignedInAccountAndLatestOrg() throws {
        let old = try profile("Claude", account: "acct-a", org: "org-old")
        let new = try profile("Claude", account: "acct-a", org: "org-new")
        let other = try profile("Claude", account: "acct-b", org: "org-b")
        try save(chat("local_1", session: "s1"), in: old)
        try save(chat("local_2", session: "s2"), in: new)
        try save(chat("local_3", session: "s3"), in: other)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)],
                                              ofItemAtPath: old.chatFile("local_1").path)
        let data = old.dataDir
        try Data(#"{"lastKnownAccountUuid":"acct-a"}"#.utf8).write(to: data.appendingPathComponent("config.json"))
        XCTAssertEqual(ChatMirror.chatsDir(in: data)?.standardizedFileURL, new.chatsDir.standardizedFileURL)
    }

    func testFindChatBySession() throws {
        let a = try profile("Claude")
        try save(chat("local_1", session: "s1"), in: a)
        try save(chat("local_2", session: "s2"), in: a)
        XCTAssertEqual(ChatMirror.findChat(session: "s2", in: a.chatsDir)?.lastPathComponent, "local_2.json")
        XCTAssertNil(ChatMirror.findChat(session: "s9", in: a.chatsDir))
    }

    // MARK: Mirroring

    func testPassCopiesEachWayOnceAndNeverBringsBackADeletedChat() throws {
        let a = try profile("Claude", account: "acct-a")
        let b = try profile("Claude-Micro", account: "acct-b")
        try save(chat("local_a1", session: "s1"), in: a)
        try save(chat("local_a2", session: "s2", ["isArchived": true]), in: a)
        try save(chat("local_b1", session: "s3"), in: b)
        let transcripts: Set<String> = ["s1", "s2", "s3"]
        let mirror = mirror()

        let dry = mirror.pass([a, b], transcripts: transcripts, dryRun: true)
        XCTAssertEqual(dry[b.path], ["local_a1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.chatFile("local_a1").path), "a dry run copies nothing")

        let first = mirror.pass([a, b], transcripts: transcripts)
        XCTAssertEqual(first[b.path], ["local_a1"])
        XCTAssertEqual(first[a.path], ["local_b1"])
        let copy = try XCTUnwrap(ChatMirror.readChat(b.chatFile("local_a1")))
        XCTAssertEqual(copy["cliSessionId"] as? String, "s1")
        XCTAssertNil(copy["remoteMcpServersConfig"])
        let mode = try FileManager.default.attributesOfItem(atPath: b.chatFile("local_a1").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        XCTAssertTrue(mirror.pass([a, b], transcripts: transcripts).isEmpty)
        try FileManager.default.removeItem(at: b.chatFile("local_a1"))
        XCTAssertTrue(mirror.pass([a, b], transcripts: transcripts).isEmpty, "deleted in Claude Micro, stays deleted")
        XCTAssertTrue(self.mirror().pass([a, b], transcripts: transcripts).isEmpty, "remembered across restarts")
    }

    /// An app reads its chat list at launch: a chat copied in after that waits for a restart.
    func testLoadedOnlyWhenCopiedBeforeTheAppStarted() throws {
        let a = try profile("Claude", account: "acct-a")
        let b = try profile("Claude-Micro", account: "acct-b")
        try save(chat("local_a1", session: "s1"), in: a)
        try save(chat("local_b1", session: "s2"), in: b)
        let mirror = mirror()
        let before = Date().addingTimeInterval(-60)
        XCTAssertTrue(try mirror.copy(a.chatFile("local_a1"), to: b))
        XCTAssertFalse(try mirror.copy(a.chatFile("local_a1"), to: b), "already listed")

        XCTAssertFalse(mirror.isLoaded(b.chatFile("local_a1"), appLaunched: before))
        XCTAssertEqual(mirror.pending(in: b, appLaunched: before), 1)
        XCTAssertTrue(mirror.isLoaded(b.chatFile("local_a1"), appLaunched: Date().addingTimeInterval(60)))
        XCTAssertEqual(mirror.pending(in: b, appLaunched: Date().addingTimeInterval(60)), 0)
        XCTAssertFalse(mirror.isLoaded(b.chatFile("local_a1"), appLaunched: nil), "not running")
        XCTAssertTrue(mirror.isLoaded(b.chatFile("local_b1"), appLaunched: before), "the app made it itself")
        XCTAssertFalse(mirror.isLoaded(b.chatFile("local_zz"), appLaunched: before), "not listed at all")
    }

    /// Removing copies takes only the list files Switchboard added; the originals and every
    /// conversation stay, and sharing doesn't copy them back.
    func testRemovingCopiesLeavesOriginalsAndNeverStrandsAChat() throws {
        let a = try profile("Claude", account: "acct-a")
        let b = try profile("Claude-Micro", account: "acct-b")
        try save(chat("local_a1", session: "s1"), in: a)
        try save(chat("local_a2", session: "s2"), in: a)
        try save(chat("local_b1", session: "s3"), in: b)
        let transcripts: Set<String> = ["s1", "s2", "s3"]
        let mirror = mirror()
        _ = mirror.pass([a, b], transcripts: transcripts)
        XCTAssertEqual(mirror.copies(in: b).map(\.lastPathComponent), ["local_a1.json", "local_a2.json"])

        // Deleted in Claude since: Claude Micro's copy is now the only place it's listed, so it stays.
        try FileManager.default.removeItem(at: a.chatFile("local_a2"))
        XCTAssertEqual(mirror.removeCopies(from: b, others: [a]), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.chatFile("local_a1").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.chatFile("local_a2").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.chatFile("local_b1").path), "its own chats stay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.chatFile("local_a1").path), "the original stays")
        XCTAssertTrue(mirror.pass([a, b], transcripts: transcripts)[b.path] == nil, "not copied back")
    }

    /// Finds the live processes an app has open on a conversation, from Claude Code's
    /// ~/.claude/sessions/<pid>.json registry.
    func testFindsAnAppsProcessesForAConversation() throws {
        let me = getpid()
        guard let host = HostApp.resolve(from: me) else { throw XCTSkip("the test runner isn't inside an app bundle") }
        let registry = dir.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try Data(#"{"pid":\#(me),"sessionId":"s1"}"#.utf8).write(to: registry.appendingPathComponent("\(me).json"))
        try Data(#"{"pid":999999,"sessionId":"s1"}"#.utf8).write(to: registry.appendingPathComponent("999999.json"))
        let app = HostApp(pid: 0, bundlePath: host.bundlePath)
        XCTAssertEqual(Handoff.processes(for: "s1", in: app, registry: registry), [me])
        XCTAssertEqual(Handoff.processes(for: "s2", in: app, registry: registry), [])
        XCTAssertEqual(Handoff.processes(for: "s1", in: HostApp(pid: 0, bundlePath: "/Applications/Other.app"), registry: registry), [])
    }

    // MARK: The Chats list

    /// Every chat a profile lists, quiet ones included, minus archived chats, scheduled-task runs
    /// and chats without a conversation on disk; newest first, and re-read when a file changes.
    func testChatListShowsEveryContinuableChatNewestFirst() throws {
        let a = try profile("Claude")
        try save(chat("local_old", session: "s1", ["lastActivityAt": 1_000_000.0, "title": "Old"]), in: a)
        try save(chat("local_new", session: "s2", ["lastActivityAt": 2_000_000.0, "title": "New"]), in: a)
        try save(chat("local_arch", session: "s3", ["isArchived": true]), in: a)
        try save(chat("local_task", session: "s4", ["scheduledTaskId": "daily"]), in: a)
        try save(chat("local_gone", session: "s5"), in: a)
        let mirror = mirror()
        let transcripts: Set<String> = ["s1", "s2", "s3", "s4"]
        XCTAssertEqual(mirror.chats(in: [a], transcripts: transcripts).map(\.localID), ["local_new", "local_old"])
        let first = try XCTUnwrap(mirror.chats(in: [a], transcripts: transcripts).first)
        XCTAssertEqual(first.title, "New")
        XCTAssertEqual(first.folder, "app")
        XCTAssertEqual(first.lastActivity.timeIntervalSince1970, 2000, accuracy: 0.001)

        try save(chat("local_old", session: "s1", ["lastActivityAt": 3_000_000.0, "title": "Renamed"]), in: a)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: a.chatFile("local_old").path)
        XCTAssertEqual(mirror.chats(in: [a], transcripts: transcripts).map(\.title), ["Renamed", "New"])
    }

    /// The search matches titles and folders; results stay grouped by profile, newest first in each.
    @MainActor
    func testChatSearchMatchesTitleOrFolderAndKeepsProfileOrder() throws {
        let a = try profile("Claude"), b = try profile("Claude-Micro")
        func make(_ id: String, _ title: String, _ cwd: String, _ profile: ClaudeProfile, _ ago: TimeInterval) -> ClaudeChat {
            ClaudeChat(localID: id, session: id, title: title, cwd: cwd, lastActivity: Date().addingTimeInterval(-ago), profile: profile)
        }
        // Newest first overall, as `chats(in:)` returns them.
        let chats = [make("1", "Fix login", "/code/EaveSide", b, 10), make("2", "Pricing page", "/code/site", a, 20),
                     make("3", "Login copy", "/code/site", a, 30)]
        let ui = InboxUI()
        XCTAssertEqual(ui.shownChats(chats, profiles: [a, b]).map(\.localID), ["2", "3", "1"])
        ui.chatQuery = "login"
        XCTAssertEqual(ui.shownChats(chats, profiles: [a, b]).map(\.localID), ["3", "1"])
        ui.chatQuery = "eaveside "
        XCTAssertEqual(ui.shownChats(chats, profiles: [a, b]).map(\.localID), ["1"])
    }

    // MARK: When a chat can move

    func testOnlyAChatBetweenTurnsCanMove() {
        var agent = Agent(id: "session:s1", kind: .claude, cwd: "/tmp")
        agent.state = .working
        XCTAssertNotNil(Handoff.blocker(agent, from: "Claude"))
        agent.state = .needsYou
        agent.notice = "Claude needs your permission to use Bash"
        XCTAssertNotNil(Handoff.blocker(agent, from: "Claude"))
        agent.notice = "Stopped with an error: usage limit reached"
        XCTAssertNil(Handoff.blocker(agent, from: "Claude"), "a usage limit is exactly when you'd move it")
        agent.state = .done
        XCTAssertNil(Handoff.blocker(agent, from: "Claude"))
        agent.state = .idle
        XCTAssertNil(Handoff.blocker(agent, from: "Claude"))
    }

    // MARK: A chat the app forked

    /// Writes a conversation log whose last message (yours or the agent's) is at `last`, followed by
    /// bookkeeping entries the app adds later, which don't count.
    private func conversation(_ session: String, last: String, in projects: URL) throws {
        let folder = projects.appendingPathComponent("-Users-me-code-app")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"user","timestamp":"2026-10-01T10:00:00.000Z","message":{"content":"hi"}}"#,
            #"{"type":"assistant","timestamp":"\#(last)","message":{"content":[{"type":"text","text":"ok"}]}}"#,
            #"{"type":"pr-link","timestamp":"2026-10-26T08:26:11.147Z"}"#,
            #"{"type":"custom-title","customTitle":"Fix login"}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: folder.appendingPathComponent(session + ".jsonl"))
    }

    func testListingComparesTheConversationsBothSidesPointAt() throws {
        let projects = dir.appendingPathComponent("projects")
        try conversation("old", last: "2026-10-16T05:02:00.000Z", in: projects)
        try conversation("fork", last: "2026-10-24T22:44:38.267Z", in: projects)
        let micro = try profile("Claude-Micro"), claude = try profile("Claude")
        try save(chat("local_1", session: "fork"), in: micro)
        let file = micro.chatFile("local_1")

        XCTAssertEqual(ChatMirror.listing(of: file, in: claude, projects: projects), .missing)
        try save(chat("local_1", session: "fork"), in: claude)
        XCTAssertEqual(ChatMirror.listing(of: file, in: claude, projects: projects), .current)
        try save(chat("local_1", session: "old"), in: claude)
        XCTAssertEqual(ChatMirror.listing(of: file, in: claude, projects: projects), .outdated,
                       "the link the app added today doesn't make the old conversation newer")
        // Moving the other way, from the side that's behind, leaves the newer listing alone.
        XCTAssertEqual(ChatMirror.listing(of: claude.chatFile("local_1"), in: micro, projects: projects), .ahead)
    }

    func testReplacingAnOutdatedListingKeepsTheProfilesOwnSettings() throws {
        let micro = try profile("Claude-Micro"), claude = try profile("Claude")
        try save(chat("local_1", session: "fork", ["title": "Measurements",
                                                    "remoteMcpServersConfig": [["uuid": "micro-connector"]]]), in: micro)
        try save(chat("local_1", session: "old", ["title": "Measurements (old)",
                                                   "remoteMcpServersConfig": [["uuid": "claude-connector"]]]), in: claude)
        try mirror().replace(micro.chatFile("local_1"), in: claude)
        let updated = try XCTUnwrap(ChatMirror.readChat(claude.chatFile("local_1")))
        XCTAssertEqual(updated["cliSessionId"] as? String, "fork")
        XCTAssertEqual(updated["title"] as? String, "Measurements")
        XCTAssertEqual((updated["remoteMcpServersConfig"] as? [[String: String]])?.first?["uuid"], "claude-connector")
        XCTAssertTrue(mirror().copies(in: claude).isEmpty, "an original listing isn't counted as a shared copy")
    }

    func testLastMessageTimeSkipsBookkeeping() throws {
        let projects = dir.appendingPathComponent("projects")
        try conversation("s1", last: "2026-10-24T22:44:38.267Z", in: projects)
        let file = try XCTUnwrap(ChatMirror.transcriptFile("s1", in: projects))
        let date = try XCTUnwrap(Transcript.lastMessageTime(path: file.path))
        XCTAssertEqual(date.timeIntervalSince1970, 1792881878.267, accuracy: 0.001)
        XCTAssertNil(ChatMirror.transcriptFile("missing", in: projects))
    }

    // MARK: Switching a profile to another account

    private func signIn(_ dataDir: URL, as account: String) throws {
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": account])
            .write(to: dataDir.appendingPathComponent("config.json"))
    }

    func testFindsContinuableChatsFromTheEarlierAccount() throws {
        let old = try profile("Claude-Micro", account: "old-account", org: "org-old")
        let new = try profile("Claude-Micro", account: "new-account", org: "org-new")
        try signIn(old.dataDir, as: "new-account")
        try save(chat("local_keep", session: "s-keep"), in: old)
        try save(chat("local_archived", session: "s-archived", ["isArchived": true]), in: old)
        try save(chat("local_task", session: "s-task", ["scheduledTaskId": "daily"]), in: old)
        try save(chat("local_gone", session: "s-gone"), in: old)                       // no conversation on disk
        try save(chat("local_listed", session: "s-listed"), in: old)
        try save(chat("local_listed", session: "s-listed"), in: new)                   // already in the new list
        try save(chat("local_other_id", session: "s-moved"), in: old)
        try save(chat("local_moved", session: "s-moved"), in: new)                     // same conversation, new id
        let have: Set<String> = ["s-keep", "s-archived", "s-task", "s-listed", "s-moved"]

        let found = mirror().previousAccountChats(dataDirs: [old.dataDir], transcripts: have)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.files.map(\.lastPathComponent), ["local_keep.json"])
        XCTAssertEqual(found.first?.profile?.chatsDir.lastPathComponent, "org-new")
        XCTAssertEqual(found.first?.name, "Claude Micro")
    }

    func testNewAccountWithoutAChatListYet() throws {
        let old = try profile("Claude-Micro", account: "old-account", org: "org-old")
        try signIn(old.dataDir, as: "new-account")
        try save(chat("local_keep", session: "s-keep"), in: old)
        let found = mirror().previousAccountChats(dataDirs: [old.dataDir], transcripts: ["s-keep"])
        XCTAssertEqual(found.first?.files.count, 1)
        XCTAssertNil(found.first?.profile, "nowhere to put them until the app starts the new account's list")
    }

    func testAnEmptyListForTheNewAccountCounts() throws {
        let old = try profile("Claude-Micro", account: "old-account", org: "org-old")
        let new = try profile("Claude-Micro", account: "new-account", org: "org-new")
        try save(chat("local_keep", session: "s-keep"), in: old)
        try signIn(old.dataDir, as: "new-account")
        XCTAssertEqual(ChatMirror.chatsDir(in: old.dataDir)?.lastPathComponent, new.chatsDir.lastPathComponent)
    }

    func testBringingChatsOverCopiesThemOnceAndLeavesTheOldList() throws {
        let old = try profile("Claude-Micro", account: "old-account", org: "org-old")
        let new = try profile("Claude-Micro", account: "new-account", org: "org-new")
        try signIn(old.dataDir, as: "new-account")
        try save(chat("local_1", session: "s1"), in: old)
        try save(chat("local_2", session: "s2"), in: old)
        let mirror = mirror()
        let found = try XCTUnwrap(mirror.previousAccountChats(dataDirs: [old.dataDir], transcripts: ["s1", "s2"]).first)

        XCTAssertEqual(mirror.bringOver(found.files, into: try XCTUnwrap(found.profile)), 2)
        let copy = try XCTUnwrap(ChatMirror.readChat(new.chatFile("local_1")))
        XCTAssertEqual(copy["cliSessionId"] as? String, "s1")
        XCTAssertNil(copy["remoteMcpServersConfig"], "the old account's connectors stay behind")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.chatFile("local_1").path))
        XCTAssertTrue(mirror.previousAccountChats(dataDirs: [old.dataDir], transcripts: ["s1", "s2"]).isEmpty)

        // A chat you delete from the new list afterwards isn't offered again, even after a restart.
        try FileManager.default.removeItem(at: new.chatFile("local_2"))
        XCTAssertTrue(self.mirror().previousAccountChats(dataDirs: [old.dataDir], transcripts: ["s1", "s2"]).isEmpty)
        XCTAssertTrue(self.mirror().copies(in: new).isEmpty, "not counted as chats shared from another profile")
    }

    func testProfilesSignedInToTheirOnlyAccountHaveNothingToBringOver() throws {
        let only = try profile("Claude", account: "acct", org: "org")
        try signIn(only.dataDir, as: "acct")
        try save(chat("local_1", session: "s1"), in: only)
        XCTAssertTrue(mirror().previousAccountChats(dataDirs: [only.dataDir], transcripts: ["s1"]).isEmpty)
    }
}

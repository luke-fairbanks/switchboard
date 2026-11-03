import Foundation

/// A copy of the Claude desktop app with its own data folder and account: Claude, or a second
/// profile such as Claude Micro (a copy started with --user-data-dir).
struct ClaudeProfile: Equatable {
    let dataDir: URL
    /// claude-code-sessions/<account>/<org>: where this profile's app lists its Code chats.
    let chatsDir: URL

    var path: String { dataDir.standardizedFileURL.path }
    /// "Claude-Micro" → "Claude Micro", the same name the app copy goes by.
    var name: String { dataDir.lastPathComponent.replacingOccurrences(of: "-", with: " ") }
    /// The profile the app uses when started without --user-data-dir.
    var isDefault: Bool { dataDir.lastPathComponent == "Claude" }

    func chatFile(_ localID: String) -> URL { chatsDir.appendingPathComponent(localID + ".json") }
}

/// A Code chat as one Claude profile lists it in its sidebar.
struct ClaudeChat: Identifiable, Equatable {
    let localID: String      // the app's id for the chat ("local_…"), the same in every profile listing it
    let session: String      // Claude Code's session id: the conversation on disk
    let title: String
    let cwd: String
    let lastActivity: Date
    let profile: ClaudeProfile

    var id: String { profile.path + "/" + localID }
    var folder: String {
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty || cwd == NSHomeDirectory() ? "~" : name
    }
}

/// Chats a Claude profile listed under an account it was signed in to before. The app lists only the
/// signed-in account's chats, so these drop out of sight when you switch accounts, though their
/// conversations are still on this Mac.
struct PreviousChats: Equatable {
    let dataDir: URL
    /// Chat files under the earlier accounts that can be continued and aren't listed now.
    let files: [URL]
    /// The profile as it is now; nil until the signed-in account has a chat list, which the app
    /// starts with its first Code chat.
    let profile: ClaudeProfile?

    var path: String { dataDir.standardizedFileURL.path }
    var name: String { dataDir.lastPathComponent.replacingOccurrences(of: "-", with: " ") }
}

/// Shares Code chats between Claude profiles signed in to different accounts.
///
/// Every profile keeps each chat's conversation in the same place, ~/.claude/projects/…/<session>.jsonl.
/// Only the app's list of chats is per profile: one small file per chat under
/// claude-code-sessions/<account>/<org>/local_<id>.json, which points at the conversation by its
/// `cliSessionId`. Copying that file into another profile's folder lists the chat there too, and
/// continuing it there runs on that profile's account. An app reads its list only when it starts,
/// so a copied chat shows up the next time that app opens.
///
/// Used on one queue at a time.
final class ChatMirror: @unchecked Sendable {
    /// Settings that belong to one account or one copy of the app: connectors and their tools,
    /// Remote Control, Chrome and computer-use grants, published artifacts and scheduled tasks.
    /// The app that receives the chat uses its own.
    static let perAccountFields: Set<String> = [
        "remoteMcpServersConfig", "enabledMcpTools", "bridgeSessionIds", "remoteControlUserEnabled",
        "remoteControlAutoEligible", "publishedArtifacts", "chromeTabGroupId", "cuAllowedApps", "cuGrantFlags",
        "cuSelectedDisplayId", "cuLastScreenshotDims", "peerReceipts", "scheduledTaskId", "scheduledRunContinued",
    ]

    /// Chat files Switchboard copied, by path, and when. A path stays after its file is gone, so a
    /// chat you deleted in one app isn't copied back from the other.
    private var copied: [String: Date] = [:]
    /// Chats a pass decided to leave alone, with the file's modification date at the time.
    private var skipped: [String: Date] = [:]
    private let ledgerURL: URL
    private var ledgerStamp: Date?
    /// Chats brought over from an earlier account, by the file they came from, so one you delete
    /// afterwards isn't offered again.
    private var imported: Set<String> = []
    private let importedURL: URL

    init(ledgerURL: URL = HookInstaller.directory.appendingPathComponent("mirrored.json")) {
        self.ledgerURL = ledgerURL
        importedURL = ledgerURL.deletingLastPathComponent().appendingPathComponent("imported.json")
        reloadLedger()
        if let data = try? Data(contentsOf: importedURL), let saved = try? JSONDecoder().decode([String].self, from: data) {
            imported = Set(saved)
        }
    }

    /// Picks up copies made by another run (say, `--share-chats` from the command line).
    private func reloadLedger() {
        let stamp = Self.modified(ledgerURL)
        guard stamp != ledgerStamp else { return }
        ledgerStamp = stamp
        if let data = try? Data(contentsOf: ledgerURL),
           let saved = try? JSONDecoder().decode([String: Date].self, from: data) {
            copied.merge(saved) { mine, _ in mine }
        }
    }

    // MARK: Mirroring

    /// Copies every chat one profile lists and another doesn't, in both directions. Returns the ids
    /// copied into each profile, by profile path. A dry run copies nothing and returns what it would.
    func pass(_ profiles: [ClaudeProfile], transcripts: Set<String>, dryRun: Bool = false) -> [String: [String]] {
        reloadLedger()
        var result: [String: [String]] = [:]
        for target in profiles {
            let listed = Set(Self.chatFiles(in: target.chatsDir).map(\.lastPathComponent))
            for source in profiles where source.chatsDir != target.chatsDir {
                for file in Self.chatFiles(in: source.chatsDir) where !listed.contains(file.lastPathComponent) {
                    let destination = target.chatsDir.appendingPathComponent(file.lastPathComponent)
                    guard copied[destination.path] == nil else { continue }
                    let modified = Self.modified(file)
                    if skipped[file.path] == modified { continue }
                    guard let chat = Self.readChat(file), Self.shouldMirror(chat, transcripts: transcripts) else {
                        skipped[file.path] = modified
                        continue
                    }
                    let id = file.deletingPathExtension().lastPathComponent
                    if dryRun || (try? write(chat, to: destination)) == true {
                        result[target.path, default: []].append(id)
                    }
                }
            }
        }
        if !dryRun, !result.isEmpty { save() }
        return result
    }

    /// Copies one chat into a profile for continuing it there. False when it's already listed.
    func copy(_ file: URL, to target: ClaudeProfile) throws -> Bool {
        reloadLedger()
        let destination = target.chatsDir.appendingPathComponent(file.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return false }
        guard let chat = Self.readChat(file) else { throw CocoaError(.fileReadCorruptFile) }
        let wrote = try write(chat, to: destination)
        save()
        return wrote
    }

    /// How a profile lists a chat compared with the profile it's moving from. The app now and then
    /// forks a conversation into a new one (a new `cliSessionId` that carries the history over) and
    /// points its own listing at it; a copy made in another profile before then still opens the
    /// conversation as it was.
    enum Listing: Equatable {
        case missing
        /// Points at the same conversation.
        case current
        /// Points at a conversation with older messages than the one being moved.
        case outdated
        /// Points at a conversation with newer messages: the target is ahead.
        case ahead
    }

    static func listing(of file: URL, in target: ClaudeProfile,
                        projects: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")) -> Listing {
        let destination = target.chatsDir.appendingPathComponent(file.lastPathComponent)
        guard FileManager.default.fileExists(atPath: destination.path) else { return .missing }
        guard let theirs = readChat(destination)?["cliSessionId"] as? String,
              let ours = readChat(file)?["cliSessionId"] as? String, theirs != ours else { return .current }
        func latest(_ session: String) -> Date {
            transcriptFile(session, in: projects).flatMap { Transcript.lastMessageTime(path: $0.path) } ?? .distantPast
        }
        return latest(theirs) > latest(ours) ? .ahead : .outdated
    }

    /// Points a profile's listing of a chat at the conversation `file` points at, keeping that
    /// profile's own per-account settings. Only while the profile's app is closed: a running app keeps
    /// its list in memory and would write the old listing back.
    func replace(_ file: URL, in target: ClaudeProfile) throws {
        let destination = target.chatsDir.appendingPathComponent(file.lastPathComponent)
        guard let chat = Self.readChat(file) else { throw CocoaError(.fileReadCorruptFile) }
        let own = (Self.readChat(destination) ?? [:]).filter { Self.perAccountFields.contains($0.key) }
        guard let data = Self.encode(Self.stripped(chat).merging(own) { _, mine in mine }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: destination, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Whether the app running a profile has this chat in its list: it made the chat itself, or
    /// Switchboard copied it in before the app started.
    func isLoaded(_ file: URL, appLaunched: Date?) -> Bool {
        reloadLedger()
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        guard let copiedAt = copied[file.path] else { return true }
        guard let appLaunched else { return false }
        return copiedAt < appLaunched
    }

    /// Chats copied into a profile since its app started, which it shows once it restarts.
    func pending(in profile: ClaudeProfile, appLaunched: Date) -> Int {
        reloadLedger()
        let folder = profile.chatsDir.path + "/"
        return copied.filter { path, date in
            path.hasPrefix(folder) && date > appLaunched && FileManager.default.fileExists(atPath: path)
        }.count
    }

    // MARK: Listing

    /// What the chat list needs from a chat file, kept until the file changes (they run to hundreds of KB).
    private struct Summary {
        let session: String?, title: String?, cwd: String?, lastActivity: Date?, hidden: Bool, unavailable: Bool
    }
    private var summaries: [String: (modified: Date, summary: Summary?)] = [:]

    /// Every chat each profile lists that can be continued, newest first: not archived, not a
    /// scheduled-task run, and with its conversation on this Mac.
    func chats(in profiles: [ClaudeProfile], transcripts: Set<String>) -> [ClaudeChat] {
        var result: [ClaudeChat] = []
        var seen = Set<String>()
        for profile in profiles {
            for file in Self.chatFiles(in: profile.chatsDir) {
                seen.insert(file.path)
                let modified = Self.modified(file)
                if summaries[file.path]?.modified != modified {
                    summaries[file.path] = (modified, Self.readChat(file).map(Self.summary))
                }
                guard let summary = summaries[file.path]?.summary, !summary.hidden,
                      let session = summary.session, transcripts.contains(session) else { continue }
                result.append(ClaudeChat(localID: file.deletingPathExtension().lastPathComponent, session: session,
                                         title: summary.title ?? "Untitled", cwd: summary.cwd ?? NSHomeDirectory(),
                                         lastActivity: summary.lastActivity ?? modified, profile: profile))
            }
        }
        summaries = summaries.filter { seen.contains($0.key) }
        return result.sorted { $0.lastActivity > $1.lastActivity }
    }

    private static func summary(_ chat: [String: Any]) -> Summary {
        Summary(session: chat["cliSessionId"] as? String, title: chat["title"] as? String, cwd: chat["cwd"] as? String,
                lastActivity: (chat["lastActivityAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                hidden: chat["isArchived"] as? Bool == true || chat["scheduledTaskId"] != nil,
                unavailable: chat["transcriptUnavailable"] as? Bool == true)
    }

    // MARK: Earlier accounts

    private var earlier: [String: (modified: Date, summary: Summary?)] = [:]

    /// For each profile with chats under accounts it was signed in to before: the ones that can be
    /// continued (the background mirror's rules), aren't listed under the signed-in account, and
    /// weren't brought over already.
    func previousAccountChats(dataDirs: [URL] = UnreadWatcher.dataDirectories(), transcripts: Set<String>) -> [PreviousChats] {
        var result: [PreviousChats] = []
        var seenFiles = Set<String>()
        for dataDir in dataDirs {
            guard let account = Self.signedInAccount(dataDir) else { continue }
            let current = Self.chatsDir(in: dataDir)
            let listed = current.map(Self.chatFiles) ?? []
            var names = Set(listed.map(\.lastPathComponent))
            let sessions = Set(listed.compactMap(Self.session(of:)))
            var files: [URL] = []
            for folder in Self.subfolders(dataDir.appendingPathComponent("claude-code-sessions"))
            where folder.lastPathComponent != account {
                for file in Self.subfolders(folder).flatMap(Self.chatFiles) where !imported.contains(file.path) {
                    seenFiles.insert(file.path)
                    let modified = Self.modified(file)
                    if earlier[file.path]?.modified != modified {
                        earlier[file.path] = (modified, Self.readChat(file).map(Self.summary))
                    }
                    guard let summary = earlier[file.path]?.summary, !summary.hidden, !summary.unavailable,
                          let session = summary.session, transcripts.contains(session), !sessions.contains(session),
                          names.insert(file.lastPathComponent).inserted else { continue }
                    files.append(file)
                }
            }
            if !files.isEmpty {
                let profile = current.map { ClaudeProfile(dataDir: dataDir, chatsDir: $0) }
                result.append(PreviousChats(dataDir: dataDir, files: files.sorted { $0.path < $1.path }, profile: profile))
            }
        }
        earlier = earlier.filter { seenFiles.contains($0.key) }
        return result
    }

    /// Lists chats from earlier accounts under the signed-in one, leaving out each chat's per-account
    /// settings; the earlier account keeps its own list. Run while the profile's app is closed (it
    /// reads its list when it starts). Returns how many were added.
    func bringOver(_ files: [URL], into profile: ClaudeProfile) -> Int {
        var added = 0
        for file in files {
            let destination = profile.chatsDir.appendingPathComponent(file.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: destination.path), let chat = Self.readChat(file),
                  let data = Self.encode(Self.stripped(chat)),
                  (try? data.write(to: destination, options: .atomic)) != nil else { continue }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            imported.insert(file.path)
            added += 1
        }
        if let data = try? JSONEncoder().encode(imported.sorted()) {
            try? FileManager.default.createDirectory(at: importedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: importedURL, options: .atomic)
        }
        return added
    }

    /// Chat files Switchboard copied into a profile that are still in its list.
    func copies(in profile: ClaudeProfile) -> [URL] {
        reloadLedger()
        let folder = profile.chatsDir.path + "/"
        return copied.keys.filter { $0.hasPrefix(folder) && FileManager.default.fileExists(atPath: $0) }
            .sorted().map { URL(fileURLWithPath: $0) }
    }

    /// Takes the chats Switchboard copied back out of a profile's list. Only those list files go:
    /// every conversation stays, and so does each chat in the profile it came from. A copy whose
    /// chat isn't listed in any of `others` any more is kept, so no chat drops out of every app.
    /// The copies stay in the ledger, so sharing never brings them back. Returns how many went.
    func removeCopies(from profile: ClaudeProfile, others: [ClaudeProfile]) -> Int {
        var removed = 0
        for file in copies(in: profile) {
            let listedElsewhere = others.contains {
                FileManager.default.fileExists(atPath: $0.chatsDir.appendingPathComponent(file.lastPathComponent).path)
            }
            if listedElsewhere, (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }

    private func write(_ chat: [String: Any], to destination: URL) throws -> Bool {
        guard let data = Self.encode(Self.stripped(chat)) else { return false }
        try data.write(to: destination, options: .atomic)
        // The app keeps its chat files private to you.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        copied[destination.path] = Date()
        return true
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(copied) else { return }
        try? FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: ledgerURL, options: .atomic)
        ledgerStamp = Self.modified(ledgerURL)
    }

    // MARK: Chat files

    /// The background mirror leaves out archived chats, scheduled-task runs (there are many, and
    /// their task lives in the other app) and chats whose conversation isn't on this Mac.
    static func shouldMirror(_ chat: [String: Any], transcripts: Set<String>) -> Bool {
        guard let session = chat["cliSessionId"] as? String, transcripts.contains(session) else { return false }
        return chat["isArchived"] as? Bool != true && chat["scheduledTaskId"] == nil
            && chat["transcriptUnavailable"] as? Bool != true
    }

    static func stripped(_ chat: [String: Any]) -> [String: Any] {
        chat.filter { !perAccountFields.contains($0.key) }
    }

    /// The app's own files start with the small fields Switchboard reads from a file's first few KB
    /// (`cliSessionId`, `lastFocusedAt`), so copies are written the same way; the rest follow sorted.
    static func encode(_ chat: [String: Any]) -> Data? {
        let lead = ["sessionId", "cliSessionId", "cwd", "originCwd", "lastFocusedAt", "createdAt", "lastActivityAt",
                    "model", "effort", "isArchived", "title", "titleSource", "permissionMode"]
        let keys = lead.filter { chat[$0] != nil } + chat.keys.filter { !lead.contains($0) }.sorted()
        var fields: [String] = []
        for key in keys {
            guard let value = chat[key],
                  let k = try? JSONSerialization.data(withJSONObject: key, options: .fragmentsAllowed),
                  let v = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            else { return nil }
            fields.append(String(decoding: k, as: UTF8.self) + ":" + String(decoding: v, as: UTF8.self))
        }
        return Data(("{" + fields.joined(separator: ",") + "}").utf8)
    }

    static func readChat(_ file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func chatFiles(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("local_") && $0.pathExtension == "json" }
    }

    /// A chat file's `cliSessionId`, from its first few KB.
    static func session(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        guard let start = head.range(of: Data("\"cliSessionId\":\"".utf8))?.upperBound,
              let end = head[start...].firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        return String(decoding: head[start..<end], as: UTF8.self)
    }

    /// The chat file whose `cliSessionId` is `session`; the id sits in the first few KB.
    static func findChat(session: String, in folder: URL) -> URL? {
        let marker = Data("\"cliSessionId\":\"\(session)\"".utf8)
        return chatFiles(in: folder).first { file in
            guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: 4096))?.range(of: marker) != nil
        }
    }

    // MARK: Profiles

    /// Every Claude profile with a chat list, from the same folders the unread watcher reads.
    static func profiles(in dataDirs: [URL] = UnreadWatcher.dataDirectories()) -> [ClaudeProfile] {
        dataDirs.compactMap { dir in chatsDir(in: dir).map { ClaudeProfile(dataDir: dir, chatsDir: $0) } }
    }

    /// The chat folder of the account a profile is signed in to (`lastKnownAccountUuid` in its
    /// config.json). An account can belong to several organizations; the one with the latest chat
    /// is the one in use.
    static func chatsDir(in dataDir: URL) -> URL? {
        var accounts = subfolders(dataDir.appendingPathComponent("claude-code-sessions"))
        if let account = signedInAccount(dataDir) {
            accounts = accounts.filter { $0.lastPathComponent == account }
        }
        // A new account's list may still be empty; it counts, behind any org with chats.
        let orgs = accounts.flatMap(subfolders).map { org in (org, chatFiles(in: org).map(modified).max() ?? .distantPast) }
        return orgs.max { $0.1 < $1.1 }?.0
    }

    /// The account a profile is signed in to: `lastKnownAccountUuid` in its config.json.
    static func signedInAccount(_ dataDir: URL) -> String? {
        guard let data = try? Data(contentsOf: dataDir.appendingPathComponent("config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return config["lastKnownAccountUuid"] as? String
    }

    private static func subfolders(_ folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    /// A conversation's log: ~/.claude/projects/<folder>/<session>.jsonl.
    static func transcriptFile(_ session: String, in projects: URL) -> URL? {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(atPath: projects.path)) ?? [] {
            let file = projects.appendingPathComponent(folder).appendingPathComponent(session + ".jsonl")
            if fm.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// Session ids with a conversation on this Mac.
    static func transcripts(in projects: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")) -> Set<String> {
        let fm = FileManager.default
        var ids = Set<String>()
        for folder in (try? fm.contentsOfDirectory(atPath: projects.path)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: projects.appendingPathComponent(folder).path)) ?? []
            where name.hasSuffix(".jsonl") {
                ids.insert(String(name.dropLast(".jsonl".count)))
            }
        }
        return ids
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

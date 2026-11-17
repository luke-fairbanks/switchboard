import AppKit
import Foundation

/// A chat you marked unread in a Claude desktop app's sidebar.
struct MarkedChat {
    let sessionID: String  // Claude Code's session id, the same one hooks report
    let localID: String    // the app's own id for the chat ("local_…"), used in claude:// links
    let title: String?
    let cwd: String
    let host: HostApp?
}

/// A Claude chat with activity since you last opened it.
struct UnseenChat: Equatable {
    let sessionID: String
    let localID: String
    let title: String?
    let cwd: String
    let host: HostApp?
    let lastActivity: Date
}

/// Reads which chats you marked unread in each Claude desktop app (every profile, e.g. Claude and
/// Claude Micro). The app keeps the list in its web storage under "epitaxy-unread-v1"; chats you
/// mark by hand are its `explicitUnreadIds`. Read-only: Switchboard never writes to the app's data.
final class UnreadWatcher {
    private struct Source {
        var stamp: [String: Date] = [:]  // leveldb file → modification date at last read
        var marked: Set<String> = []     // local session ids ("local_…")
    }

    private var sources: [String: Source] = [:]  // data directory path → state
    private var sessionFiles: [String: URL] = [:]
    private var hostCache: (pids: [pid_t], hosts: [String: HostApp]) = ([], [:])
    private static let savedURL = HookInstaller.directory.appendingPathComponent("unread.json")

    init() {
        // The list can sit in a compressed table after the app restarts, where it can't be read;
        // until it's written again, the last list seen stands.
        if let data = try? Data(contentsOf: Self.savedURL),
           let saved = try? JSONDecoder().decode([String: [String]].self, from: data) {
            for (dir, ids) in saved { sources[dir] = Source(marked: Set(ids)) }
        }
    }

    /// Chats currently marked unread across every Claude profile. Cheap when nothing changed.
    func markedChats() -> [MarkedChat] {
        var changed = false
        var result: [MarkedChat] = []
        var hosts: [String: HostApp]?
        for dir in Self.dataDirectories() {
            var source = sources[dir.path] ?? Source()
            let files = Self.levelDBFiles(in: dir)
            let stamp = Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, Self.modified($0)) })
            if stamp != source.stamp {
                source.stamp = stamp
                if let marked = Self.readExplicitUnread(files), marked != source.marked {
                    source.marked = marked
                    changed = true
                }
                sources[dir.path] = source
            }
            guard !source.marked.isEmpty else { continue }
            if hosts == nil { hosts = cachedHosts() }
            let host = hosts?[Self.normalized(dir.path)]
            for localID in source.marked {
                guard let chat = session(localID, in: dir, host: host) else { continue }
                result.append(chat)
            }
        }
        if changed { save() }
        return result
    }

    // MARK: Session files

    /// Session files are large (hundreds of KB) and change with every message, so each one is
    /// parsed only when its modification date moves.
    private var sessionCache: [String: (modified: Date, chat: MarkedChat?)] = [:]

    private func session(_ localID: String, in dir: URL, host: HostApp?) -> MarkedChat? {
        let key = dir.path + "/" + localID
        guard let url = sessionFiles[key] ?? Self.findSessionFile(localID, in: dir) else { return nil }
        sessionFiles[key] = url
        let modified = Self.modified(url)
        if let cached = sessionCache[key], cached.modified == modified {
            return cached.chat.map { MarkedChat(sessionID: $0.sessionID, localID: localID, title: $0.title, cwd: $0.cwd, host: host) }
        }
        var chat: MarkedChat?
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sessionID = obj["cliSessionId"] as? String,
           obj["isArchived"] as? Bool != true {
            chat = MarkedChat(sessionID: sessionID, localID: localID, title: obj["title"] as? String,
                              cwd: obj["cwd"] as? String ?? NSHomeDirectory(), host: host)
        }
        sessionCache[key] = (modified, chat)
        return chat
    }

    /// claude-code-sessions/<account>/<workspace>/local_<id>.json
    private static func findSessionFile(_ localID: String, in dir: URL) -> URL? {
        let root = dir.appendingPathComponent("claude-code-sessions")
        let fm = FileManager.default
        for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for workspace in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                let candidate = workspace.appendingPathComponent(localID + ".json")
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    // MARK: Unseen chats

    struct ChatHead: Equatable {
        var sessionID: String
        var title: String?
        var cwd: String
        var archived: Bool
        var lastActivity: Date?
        var lastFocused: Date?
        /// Set on runs of a scheduled task.
        var scheduledTask: String?
    }

    private var heads: [String: (modified: Date, head: ChatHead)] = [:]
    private var profilesCache: (at: Date, list: [ClaudeProfile]) = (.distantPast, [])

    /// Chats with activity since you last opened them, from each profile's list of the signed-in
    /// account's chats, active after `cutoff`. A chat listed in two profiles counts as seen when
    /// opened in either. Of a scheduled task's runs, only the newest counts. Each file is read only
    /// when it changes.
    func unseenChats(since cutoff: Date) -> [UnseenChat] {
        if Date().timeIntervalSince(profilesCache.at) > 60 { profilesCache = (Date(), ChatMirror.profiles()) }
        let hosts = cachedHosts()
        var chats: [(head: ChatHead, chat: UnseenChat)] = []
        var focused: [String: Date] = [:]
        for profile in profilesCache.list {
            let host = hosts[Self.normalized(profile.path)]
            let files = (try? FileManager.default.contentsOfDirectory(at: profile.chatsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                // A file changes whenever its chat does, so an old one has nothing new.
                let modified = Self.modified(file)
                guard modified > cutoff else { continue }
                let head: ChatHead
                if let cached = heads[file.path], cached.modified == modified {
                    head = cached.head
                } else {
                    // A busy chat's file can be caught half-written; try again next time.
                    guard let read = Self.readHead(file) else { continue }
                    heads[file.path] = (modified, read)
                    head = read
                }
                if let seen = head.lastFocused { focused[head.sessionID] = max(focused[head.sessionID] ?? .distantPast, seen) }
                guard !head.archived, let activity = head.lastActivity, activity > cutoff else { continue }
                chats.append((head, UnseenChat(sessionID: head.sessionID, localID: file.deletingPathExtension().lastPathComponent,
                                               title: head.title, cwd: head.cwd, host: host, lastActivity: activity)))
            }
        }
        return Self.unseen(chats, focused: focused)
    }

    /// The newest listing of each conversation that has activity after it was last opened (a couple
    /// of seconds' slack: opening a chat touches both times), keeping only a scheduled task's newest run.
    static func unseen(_ chats: [(head: ChatHead, chat: UnseenChat)], focused: [String: Date]) -> [UnseenChat] {
        var newest: [String: (head: ChatHead, chat: UnseenChat)] = [:]
        for item in chats where item.chat.lastActivity > (newest[item.chat.sessionID]?.chat.lastActivity ?? .distantPast) {
            newest[item.chat.sessionID] = item
        }
        var latestRun: [String: Date] = [:]
        for item in newest.values {
            guard let task = item.head.scheduledTask else { continue }
            latestRun[task] = max(latestRun[task] ?? .distantPast, item.chat.lastActivity)
        }
        return newest.values.filter { item in
            if let task = item.head.scheduledTask, item.chat.lastActivity < latestRun[task] ?? .distantPast { return false }
            return item.chat.lastActivity > (focused[item.chat.sessionID] ?? .distantPast).addingTimeInterval(2)
        }.map(\.chat).sorted { $0.lastActivity < $1.lastActivity }
    }

    static func readHead(_ file: URL) -> ChatHead? {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = obj["cliSessionId"] as? String else { return nil }
        func date(_ key: String) -> Date? { (obj[key] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }
        return ChatHead(sessionID: session, title: obj["title"] as? String, cwd: obj["cwd"] as? String ?? NSHomeDirectory(),
                        archived: obj["isArchived"] as? Bool ?? false, lastActivity: date("lastActivityAt"),
                        lastFocused: date("lastFocusedAt"), scheduledTask: obj["scheduledTaskId"] as? String)
    }

    // MARK: Opening a chat

    private var localIDs: [String: String] = [:]   // Claude Code session id → app chat id
    private var chatFiles: [String: [URL]] = [:]    // app chat id → its session file in each profile listing it
    private var indexed: Set<String> = []          // session files already read

    /// The app's id for a chat ("local_…"), from each profile's session files. The Claude Code session
    /// id that hooks report sits near the start of each file, so only the first few KB are read, and
    /// each file only once.
    func localID(forSession sessionID: String) -> String? {
        if let known = localIDs[sessionID] { return known }
        reindex()
        return localIDs[sessionID]
    }

    /// Debug: what the index holds.
    func debugIndex(_ sessions: [String]) -> [String: Any] {
        ["indexedFiles": indexed.count, "knownSessions": localIDs.count,
         "lookups": Dictionary(uniqueKeysWithValues: sessions.map { ($0, localIDs[$0] ?? "missing") })]
    }

    private func reindex() {
        let fm = FileManager.default
        let marker = Data("\"cliSessionId\":\"".utf8)
        for dir in Self.dataDirectories() {
            let root = dir.appendingPathComponent("claude-code-sessions")
            for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                for workspace in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                    for file in (try? fm.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)) ?? []
                    where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json"
                        && !indexed.contains(file.path) {
                        // The app rewrites a busy chat's file many times a second, so a read can land
                        // on a half-written file: try a few times, and if it still fails, try again on
                        // the next lookup instead of skipping the file for good.
                        guard let session = Self.sessionID(in: file, marker: marker) else { continue }
                        let chat = file.deletingPathExtension().lastPathComponent
                        localIDs[session] = chat
                        chatFiles[chat, default: []].append(file)
                        indexed.insert(file.path)
                    }
                }
            }
        }
    }

    /// When you last looked at each chat in a Claude app: the "lastFocusedAt" near the start of its
    /// session file. A chat listed in two profiles (see `ChatMirror`) counts when seen in either.
    func lastFocused(_ chats: [String]) -> [String: Date] {
        var result: [String: Date] = [:]
        if chats.contains(where: { chatFiles[$0] == nil }) { reindex() }
        for chat in chats {
            for file in chatFiles[chat] ?? [] {
                guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
                let head = (try? handle.read(upToCount: 4096)) ?? Data()
                try? handle.close()
                if let seen = Self.focusTime(in: head), seen > result[chat] ?? .distantPast { result[chat] = seen }
            }
        }
        return result
    }

    /// `"lastFocusedAt":1791695598782` (milliseconds) in the start of a session file.
    static func focusTime(in head: Data) -> Date? {
        guard let start = head.range(of: Data("\"lastFocusedAt\":".utf8))?.upperBound else { return nil }
        let digits = head[start...].prefix { (48...57).contains($0) }
        return Double(String(decoding: digits, as: UTF8.self)).map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    private static func sessionID(in file: URL, marker: Data) -> String? {
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.04) }
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            let head = (try? handle.read(upToCount: 4096)) ?? Data()
            try? handle.close()
            if let start = head.range(of: marker)?.upperBound,
               let end = head[start...].firstIndex(of: UInt8(ascii: "\"")) {
                return String(decoding: head[start..<end], as: UTF8.self)
            }
        }
        return nil
    }

    // MARK: Web storage

    /// Profiles live in ~/Library/Application Support/<name> and have a claude-code-sessions folder.
    static func dataDirectories() -> [URL] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? []
        return names.map { support.appendingPathComponent($0) }.filter {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("claude-code-sessions").path)
                && FileManager.default.fileExists(atPath: $0.appendingPathComponent("Local Storage/leveldb").path)
        }
    }

    private static func levelDBFiles(in dir: URL) -> [URL] {
        let db = dir.appendingPathComponent("Local Storage/leveldb")
        let files = (try? FileManager.default.contentsOfDirectory(at: db, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { ["log", "ldb"].contains($0.pathExtension) }
    }

    /// The newest value of the unread list. Writes land in the .log, which is newer than every
    /// .ldb table, and later records in the log win. nil when it can't be found or read.
    static func readExplicitUnread(_ files: [URL]) -> Set<String>? {
        let logs = files.filter { $0.pathExtension == "log" }
        let tables = files.filter { $0.pathExtension == "ldb" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for file in logs + tables {
            guard let data = try? Data(contentsOf: file), let value = lastUnreadValue(in: data) else { continue }
            return value
        }
        return nil
    }

    private static func lastUnreadValue(in data: Data) -> Set<String>? {
        let key = Data("epitaxy-unread-v1".utf8)
        let open = Data("{\"state\"".utf8)
        var found: Set<String>?
        var searchFrom = data.startIndex
        while let hit = data.range(of: key, in: searchFrom..<data.endIndex) {
            searchFrom = hit.upperBound
            let window = hit.upperBound..<min(data.endIndex, hit.upperBound + 40)
            guard let start = data.range(of: open, in: window)?.lowerBound,
                  let end = matchingBrace(in: data, from: start),
                  let obj = try? JSONSerialization.jsonObject(with: data[start...end]) as? [String: Any],
                  let state = obj["state"] as? [String: Any],
                  let ids = state["explicitUnreadIds"] as? [String] else { continue }
            found = Set(ids)
        }
        return found
    }

    private static func matchingBrace(in data: Data, from start: Data.Index) -> Data.Index? {
        var depth = 0
        var index = start
        let limit = min(data.endIndex, start + 200_000)
        while index < limit {
            switch data[index] {
            case UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
            index += 1
        }
        return nil
    }

    // MARK: Which running app owns which profile

    /// Looks up hosts again only when the set of running Claude copies changes.
    private func cachedHosts() -> [String: HostApp] {
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == "com.anthropic.claudefordesktop" }
            .map(\.processIdentifier).sorted()
        if pids != hostCache.pids { hostCache = (pids, Self.runningHosts()) }
        return hostCache.hosts
    }

    /// Running Claude desktop copies keyed by their data directory. A copy started with
    /// --user-data-dir uses that folder; the default one uses ~/Library/Application Support/Claude.
    static func runningHosts() -> [String: HostApp] {
        var hosts: [String: HostApp] = [:]
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "com.anthropic.claudefordesktop" {
            guard let bundle = app.bundleURL?.path else { continue }
            let args = Shell.run("/bin/ps", ["-o", "args=", "-p", "\(app.processIdentifier)"], timeout: 2).output
            var dir = support.appendingPathComponent("Claude").path
            if let range = args.range(of: "--user-data-dir=") {
                let rest = args[range.upperBound...]
                let value = rest.range(of: " --").map { rest[..<$0.lowerBound] } ?? rest
                dir = value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            }
            hosts[normalized(dir)] = HostApp(pid: app.processIdentifier, bundlePath: bundle)
        }
        return hosts
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func save() {
        let snapshot = sources.mapValues { Array($0.marked).sorted() }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: Self.savedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.savedURL, options: .atomic)
    }
}

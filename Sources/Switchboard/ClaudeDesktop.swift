import AppKit
import Foundation

/// A chat you marked unread in a Claude desktop app's sidebar.
struct MarkedChat {
    let sessionID: String  // Claude Code's session id, the same one hooks report
    let title: String?
    let cwd: String
    let host: HostApp?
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

    private func session(_ localID: String, in dir: URL, host: HostApp?) -> MarkedChat? {
        let key = dir.path + "/" + localID
        let url = sessionFiles[key] ?? Self.findSessionFile(localID, in: dir)
        guard let url, let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = obj["cliSessionId"] as? String,
              obj["isArchived"] as? Bool != true else { return nil }
        sessionFiles[key] = url
        return MarkedChat(sessionID: sessionID, title: obj["title"] as? String,
                          cwd: obj["cwd"] as? String ?? NSHomeDirectory(), host: host)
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
    private static func runningHosts() -> [String: HostApp] {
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

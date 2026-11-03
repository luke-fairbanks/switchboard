import Foundation

/// Pulls an agent's latest reply out of its session log.
enum Transcript {
    static func lastAssistantMessage(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 768_000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if let text = claudeText(obj) ?? codexText(obj) { return text }
        }
        return nil
    }

    /// When the conversation last had a message, yours or the agent's (not the bookkeeping entries
    /// the app adds, like links). Read from the end of the log.
    static func lastMessageTime(path: String) -> Date? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 2_000_000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  ["user", "assistant"].contains(obj["type"] as? String ?? ""),
                  let stamp = obj["timestamp"] as? String,
                  let date = parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp) else { continue }
            return date
        }
        return nil
    }

    /// The chat's title as the Claude app shows it in its sidebar (the log's latest "custom-title"
    /// entry). The app rewrites it often, so the end of the file is enough.
    static func title(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 512_000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let marker = Data("\"custom-title\"".utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: marker) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let title = (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { continue }
            return title
        }
        return nil
    }

    /// Finds the newest session log for an agent we only know from tmux.
    static func guess(kind: AgentKind, cwd: String) -> String? {
        switch kind {
        case .claude:
            let encoded = cwd.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
            return newestFile(in: "\(NSHomeDirectory())/.claude/projects/\(encoded)", maxAge: 6 * 3600)
        case .codex:
            let calendar = Calendar.current
            for dayOffset in 0...1 {
                guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
                let c = calendar.dateComponents([.year, .month, .day], from: day)
                let dir = String(format: "%@/.codex/sessions/%04d/%02d/%02d", NSHomeDirectory(), c.year!, c.month!, c.day!)
                for file in files(in: dir).prefix(30) where codexCwd(file) == cwd { return file }
            }
            return nil
        default:
            return nil
        }
    }

    private static func claudeText(_ o: [String: Any]) -> String? {
        guard o["type"] as? String == "assistant",
              let message = o["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return nil }
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func codexText(_ o: [String: Any]) -> String? {
        guard let payload = o["payload"] as? [String: Any] else { return nil }
        let type = o["type"] as? String
        if type == "event_msg", payload["type"] as? String == "agent_message",
           let message = payload["message"] as? String, !message.isEmpty {
            return message
        }
        if type == "response_item", payload["type"] as? String == "message",
           payload["role"] as? String == "assistant",
           let content = payload["content"] as? [[String: Any]] {
            let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return text.isEmpty ? nil : text
        }
        return nil
    }

    private static func codexCwd(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384),
              let firstLine = data.split(separator: UInt8(ascii: "\n")).first,
              let obj = try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return nil }
        return payload["cwd"] as? String
    }

    /// Files in a directory, newest first.
    private static func files(in dir: String) -> [String] {
        let url = URL(fileURLWithPath: dir)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items
            .filter { $0.pathExtension == "jsonl" }
            .map { ($0.path, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    private static func newestFile(in dir: String, maxAge: TimeInterval) -> String? {
        guard let newest = files(in: dir).first,
              let attrs = try? FileManager.default.attributesOfItem(atPath: newest),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge else { return nil }
        return newest
    }
}

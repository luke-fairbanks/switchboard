import Foundation

/// Something a Claude Code chat is waiting on after its turn ended: a background job it started,
/// a chat it handed work to, or a check-in it scheduled. When that ends, the chat picks up again
/// by itself, so its turn ending doesn't mean it finished or needs you.
struct Wait: Codable, Hashable {
    enum Kind: String, Codable { case command, monitor, agent, workflow, chat, checkIn }
    var kind: Kind
    /// The job's task id, or the other chat's app id ("local_…").
    var id: String
    /// In the agent's words, e.g. "Merge PR 9176 to staging once CI is green".
    var label: String
    var started: Date
    /// Stop expecting it after this: a job that hangs, or a server taken for a job, shouldn't keep
    /// a finished chat out of sight for long.
    var until: Date
}

/// Reads what a Claude Code chat started in the background and hasn't heard back from, out of its
/// session log. Logs grow to hundreds of MB, so each one is read once from near its end, then only
/// as it grows. Use from one queue.
final class BackgroundWork: @unchecked Sendable {
    /// How far back to start in a log seen for the first time. A job started earlier than that is
    /// missed, which only means its chat shows as finished, as it always did.
    static let firstWindow: UInt64 = 32_000_000
    /// How long past a scheduled check-in to keep expecting it.
    static let checkInGrace: TimeInterval = 300

    private var logs: [String: (offset: UInt64, state: State)] = [:]

    func state(of path: String) -> State {
        guard let handle = FileHandle(forReadingAtPath: path) else { return State() }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var (offset, state) = logs[path] ?? (0, State())
        var skipPartialLine = false
        if logs[path] == nil || size < offset {
            state = State()
            offset = size > Self.firstWindow ? size - Self.firstWindow : 0
            skipPartialLine = offset > 0
        }
        guard size > offset else {
            logs[path] = (offset, state)
            return state
        }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd() else { return state }
        offset += UInt64(state.read(data, skippingFirstLine: skipPartialLine))
        logs[path] = (offset, state)
        return state
    }

    /// What one log holds so far.
    struct State: Equatable {
        private(set) var jobs: [String: Wait] = [:]
        private(set) var chats: [String: Wait] = [:]
        private(set) var checkIn: Wait?
        /// Started, waiting for the tool's result to learn the job's id; by tool use id.
        private var launching: [String: Wait] = [:]
        /// The tool use id each job was started with, so a report naming either id ends it.
        private var toolUse: [String: String] = [:]

        /// Jobs and check-ins still due, newest first, then chats it handed work to.
        func waits(at now: Date = Date()) -> [Wait] {
            let due = (Array(jobs.values) + [checkIn].compactMap { $0 }).filter { $0.until > now }
            return due.sorted { $0.started > $1.started }
                + chats.values.filter { $0.until > now }.sorted { $0.started > $1.started }
        }

        /// Reads complete lines; returns how many bytes it used (up to the end of the last full line).
        @discardableResult
        mutating func read(_ data: Data, skippingFirstLine: Bool = false) -> Int {
            var used = 0
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                var start = 0
                var first = true
                while start < raw.count, let nl = memchr(base + start, 0x0A, raw.count - start) {
                    let end = base.distance(to: UnsafeRawPointer(nl))
                    if !(first && skippingFirstLine), end > start {
                        let line = UnsafeRawBufferPointer(start: base + start, count: end - start)
                        if wanted(line) { readLine(Data(line)) }
                    }
                    first = false
                    start = end + 1
                    used = start
                }
            }
            return used
        }

        private static let markers: [Data] = [
            "\"run_in_background\":true", "\"name\":\"Monitor\"", "\"name\":\"Workflow\"",
            "\"name\":\"ScheduleWakeup\"", "\"name\":\"TaskStop\"", "\"name\":\"KillShell\"", "\"name\":\"KillBash\"",
            "\"name\":\"mcp__ccd_session__start_session\"", "<task-notification>",
        ].map { Data($0.utf8) }
        private static let toolResult = Data("\"tool_result\"".utf8)

        /// Most lines are messages and tool output that can't matter; skip them without parsing.
        private func wanted(_ line: UnsafeRawBufferPointer) -> Bool {
            func has(_ marker: Data) -> Bool {
                marker.withUnsafeBytes { m in memmem(line.baseAddress, line.count, m.baseAddress, m.count) != nil }
            }
            return Self.markers.contains(where: has) || (!launching.isEmpty && has(Self.toolResult))
        }

        mutating func readLine(_ line: Data) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["isSidechain"] as? Bool != true else { return }
            let at = (obj["timestamp"] as? String).flatMap(Self.date) ?? Date()
            switch obj["type"] as? String {
            case "assistant":
                for block in Self.blocks(obj) where block["type"] as? String == "tool_use" {
                    started(block, at: at)
                }
            case "user":
                if let text = (obj["message"] as? [String: Any])?["content"] as? String { reported(text) }
                for block in Self.blocks(obj) {
                    switch block["type"] as? String {
                    case "tool_result": answered(block)
                    case "text": reported(block["text"] as? String ?? "")
                    default: break
                    }
                }
            case "attachment":
                if let prompt = (obj["attachment"] as? [String: Any])?["prompt"] as? String { reported(prompt) }
            case "queue-operation":
                reported(obj["content"] as? String ?? "")
            default:
                break
            }
        }

        private mutating func started(_ block: [String: Any], at: Date) {
            guard let use = block["id"] as? String, let name = block["name"] as? String else { return }
            let input = block["input"] as? [String: Any] ?? [:]
            let description = (input["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            func wait(_ kind: Wait.Kind, _ label: String, for duration: TimeInterval) -> Wait {
                Wait(kind: kind, id: use, label: label, started: at, until: at.addingTimeInterval(duration))
            }
            switch name {
            case "Bash" where input["run_in_background"] as? Bool == true:
                let command = input["command"] as? String ?? ""
                guard !Self.isService(command: command, description: description) else { return }
                let label = description.isEmpty ? String(command.prefix(80)) : description
                launching[use] = wait(.command, label, for: Self.expectedDuration(of: command))
            case "Agent", "Task":
                guard input["run_in_background"] as? Bool == true else { return }
                launching[use] = wait(.agent, description.isEmpty ? "A background agent" : description, for: 4 * 3600)
            case "Monitor":
                // A standing watch runs until the chat ends; the chat isn't waiting for it to.
                guard input["persistent"] as? Bool != true else { return }
                let ms = (input["timeout_ms"] ?? input["timeout"]) as? Double ?? 1_800_000
                launching[use] = wait(.monitor, description.isEmpty ? "A watch" : description, for: ms / 1000 + 300)
            case "Workflow":
                let name = (input["script"] as? String).flatMap { Self.capture(#"name:\s*['"]([^'"]+)"#, in: $0) }
                launching[use] = wait(.workflow, name.map { "Workflow \($0)" } ?? "A workflow", for: 6 * 3600)
            case "ScheduleWakeup":
                if input["stop"] as? Bool == true {
                    checkIn = nil
                } else if let delay = input["delaySeconds"] as? Double {
                    checkIn = Wait(kind: .checkIn, id: use, label: input["reason"] as? String ?? "",
                                   started: at, until: at.addingTimeInterval(delay + BackgroundWork.checkInGrace))
                }
            case "TaskStop", "KillShell", "KillBash":
                if let task = (input["task_id"] ?? input["shell_id"]) as? String { ended(task) }
            case "mcp__ccd_session__start_session":
                launching[use] = wait(.chat, "", for: 12 * 3600)
            default:
                break
            }
        }

        /// The tool's result says which job it started, or that it didn't.
        private mutating func answered(_ block: [String: Any]) {
            guard let use = block["tool_use_id"] as? String, var wait = launching.removeValue(forKey: use),
                  block["is_error"] as? Bool != true else { return }
            let text = Self.text(block["content"])
            if wait.kind == .chat {
                // "Started session "Redesign settings" (session_id: local_4b73…)". A proposal the user
                // hasn't started yet says "Proposed …" and isn't running.
                guard let chat = Self.capture(#"\(session_id: (local_[0-9a-fA-F-]+)"#, in: text) else { return }
                wait.id = chat
                wait.label = Self.capture(#"^Started session "(.+?)" \("#, in: text) ?? "another chat"
                chats[chat] = wait
                return
            }
            // "…in background with ID: b88…", "agentId: a73…", "Monitor started (task bu6…", "Task ID: wyh…"
            let task = Self.capture(#"(?:with ID: |agentId: |Monitor started \(task |Task ID: )([A-Za-z0-9_-]+)"#, in: text)
            if let task {
                wait.id = task
                toolUse[task] = use
            }
            jobs[wait.id] = wait
        }

        /// A job's report arrived, or another chat said it ended a turn.
        private mutating func reported(_ text: String) {
            if text.contains("<task-notification>") {
                // Monitor events carry no status; the watch is still on.
                guard let status = Self.capture("<status>([a-z_]+)</status>", in: text),
                      ["completed", "failed", "stopped", "killed", "error", "timeout"].contains(status) else { return }
                if let task = Self.capture("<task-id>([^<]+)</task-id>", in: text) { ended(task) }
                if let use = Self.capture("<tool-use-id>([^<]+)</tool-use-id>", in: text) { ended(use) }
            }
        }

        /// Reports name the job's task id, the tool use that started it, or both.
        private mutating func ended(_ id: String) {
            jobs.removeValue(forKey: id)
            guard let task = toolUse[id] != nil ? id : toolUse.first(where: { $0.value == id })?.key else { return }
            jobs.removeValue(forKey: task)
            toolUse.removeValue(forKey: task)
        }

        // MARK: Telling a job from a server

        /// A dev server, database or log tail left running isn't something the chat waits on: it
        /// runs until someone stops it. "Wait for the dev server to answer" waits; "Start the dev
        /// server" doesn't.
        static func isService(command: String, description: String) -> Bool {
            let d = description.trimmingCharacters(in: .whitespaces)
            let caseless: String.CompareOptions = [.regularExpression, .caseInsensitive]
            if d.range(of: #"^(wait|watch|poll|check|merge|follow|until)\b"#, options: caseless) != nil { return false }
            if d.range(of: #"^(start|restart|launch|relaunch|serve|boot|bring up|keep)\b|\b(dev|web|api|app|local|preview) server\b|\bserver on port\b|\bbundler\b|\bwatch mode\b"#,
                       options: caseless) != nil { return true }
            return command.range(of: serverCommand, options: caseless) != nil
        }

        private static let serverCommand = [
            #"\b(npm|pnpm|yarn|bun)\s+(run\s+)?(dev|start|serve|storybook)\b"#,
            #"\bnext\s+(dev|start)\b"#, #"\bvite\b(?!\s+build)"#, #"\b(expo|react-native)\s+start\b"#, #"\bmetro\b"#,
            #"\bhttp\.server\b"#, #"\bnpx\s+serve\b"#, #"\b(uvicorn|gunicorn|nodemon|ngrok|caffeinate|redis-server|mongod)\b"#,
            #"\bflask\s+run\b"#, #"\brails\s+s(erver)?\b"#, #"\bdocker[- ]compose\s+up\b(?!.*\s-d\b)"#,
            #"\btail\s+-[fF]\b"#, #"\btsc\s+(-w|--watch)\b"#,
        ].joined(separator: "|")

        /// "sleep 600 && gh pr checks …" says how long; a loop's short sleeps don't.
        static func expectedDuration(of command: String) -> TimeInterval {
            let regex = try! NSRegularExpression(pattern: #"\bsleep\s+(\d+)"#)
            let sleeps = regex.matches(in: command, range: NSRange(command.startIndex..., in: command))
                .compactMap { Range($0.range(at: 1), in: command).flatMap { Double(command[$0]) } }
            guard let longest = sleeps.max(), longest >= 300 else { return 3600 }
            return max(3600, longest + 900)
        }

        // MARK: Parsing

        private static func blocks(_ obj: [String: Any]) -> [[String: Any]] {
            (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        }

        private static func text(_ content: Any?) -> String {
            if let s = content as? String { return s }
            return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        }

        private static func capture(_ pattern: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }

        private static func date(_ stamp: String) -> Date? {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
        }
    }
}

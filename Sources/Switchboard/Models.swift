import Foundation
import SwiftUI

enum AgentKind: String, CaseIterable, Codable {
    case claude, codex, opencode, gemini, amp, other

    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .gemini: "Gemini CLI"
        case .amp: "Amp"
        case .other: "Agent"
        }
    }
}

enum AgentState: String, Codable {
    case working, needsYou, done, idle
    /// Display only: a chat you marked unread in the Claude app. Never stored in `Agent.state`.
    case marked

    var label: String {
        switch self {
        case .working: "Working"
        case .needsYou: "Needs you"
        case .done: "Done"
        case .idle: "Idle"
        case .marked: "Marked unread"
        }
    }

    /// One warm accent for "needs you"; every other state is neutral and told apart by its glyph.
    var color: Color {
        switch self {
        case .needsYou: Color(red: 1.0, green: 0.54, blue: 0.24)
        case .done: Color(red: 0.13, green: 0.66, blue: 0.36)
        case .marked: Color(red: 0.80, green: 0.25, blue: 0.26)
        case .working: Color.primary.opacity(0.6)
        case .idle: Color.gray.opacity(0.55)
        }
    }
}

struct AnswerOption: Identifiable, Hashable, Codable {
    var id: Int { number }
    let number: Int
    let label: String
    var detail: String?
}

struct AgentQuestion: Hashable, Codable {
    var text: String
    var options: [AnswerOption]
}

struct Agent: Identifiable, Equatable {
    let id: String
    var kind: AgentKind
    var cwd: String
    var label = ""

    /// The agent's own process; when it exits, the chat was closed.
    var agentPID: Int32?

    var sessionID: String?
    /// The Claude app's id for this chat ("local_…"), used to open it directly.
    var appSessionID: String?
    var transcriptPath: String?
    /// The app it runs inside (e.g. Claude vs Claude Micro, or a terminal).
    var hostApp: HostApp?
    /// The chat's title from its app, e.g. "Cuidaro UI/UX Revamp".
    var title: String?

    var state: AgentState = .idle
    /// Set when the user clears a card; reset whenever the state changes.
    var dismissedAt: Date?
    var hookQuestion: AgentQuestion?
    var notice: String?
    var lastMessage: String?
    /// You marked this chat unread in the Claude app's sidebar.
    var markedUnread = false
    /// Your note on it, e.g. what you're waiting on.
    var note: String?
    /// While snoozed, the chat stays out of the strip until this time (or until it needs you or finishes).
    var snoozedUntil: Date?
    /// Known only because it's marked unread (its process isn't running).
    var fromMark = false
    /// The request it's working on, from the last prompt you sent it.
    var task: String?
    /// What it's doing right now, e.g. "Editing Router.swift".
    var activity: String?
    /// The turn running now is a Codex automation's scheduled check-in, not something you asked for.
    var inHeartbeat = false
    /// Its turn ended, but it left work running that will wake it (a CI watch, a subagent, another
    /// chat it handed work to), so it's still in progress rather than finished.
    var waits: [Wait] = []
    /// When you pinned it. Pinned chats stay listed, in their own section, whatever their state.
    var pinnedAt: Date?
    var isPinned: Bool { pinnedAt != nil }
    /// One chat in one Claude app: the app plus its id for the chat. The id stays the same when the
    /// app carries the chat on in a new session, so a pin follows it there. A chat shared between
    /// two profiles has the same id in both, but each app's copy goes its own way, so the app is
    /// part of it. Without both, the agent's own id.
    var chatKey: String {
        guard let chat = appSessionID, let app = hostApp?.bundlePath else { return id }
        return app + "#" + chat
    }
    var pinKey: String { chatKey }

    var firstSeen = Date()
    var lastChange = Date()
    var lastHookAt: Date?

    init(id: String, kind: AgentKind, cwd: String) {
        self.id = id
        self.kind = kind
        self.cwd = cwd
    }

    var folder: String {
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty || cwd == NSHomeDirectory() ? "~" : name
    }

    var baseName: String { title ?? "\(kind.rawValue) · \(folder)" }
    var question: AgentQuestion? { hookQuestion }
    var isSnoozed: Bool { snoozedUntil.map { $0 > Date() } ?? false }
    /// What to show: a chat you marked unread stays marked until it needs you or starts working.
    var displayState: AgentState {
        markedUnread && (state == .idle || state == .done) ? .marked : state
    }

    var isWaiting: Bool { [.needsYou, .done, .marked].contains(displayState) }
    var inInbox: Bool { isWaiting && dismissedAt == nil && !isSnoozed }

    var summary: String {
        switch displayState {
        case .marked: return note ?? lastMessage.map(Agent.firstLine) ?? "Marked unread"
        case .needsYou: return question?.text ?? notice ?? "Waiting for you"
        case .done: return note ?? lastMessage.map(Agent.firstLine) ?? "Finished"
        case .working: return waitSummary ?? activity ?? task ?? "Working…"
        case .idle: return note ?? lastMessage.map(Agent.firstLine) ?? "Idle"
        }
    }

    /// "Waiting on: Merge PR 9176 to staging once CI is green", or nil while it isn't waiting.
    var waitSummary: String? {
        guard let first = waits.first else { return nil }
        let more = waits.count > 1 ? " (+\(waits.count - 1) more)" : ""
        switch first.kind {
        case .checkIn:
            let time = first.until.addingTimeInterval(-BackgroundWork.checkInGrace).formatted(date: .omitted, time: .shortened)
            return "Checks back at \(time)" + more
        case .chat:
            return "Waiting on the “\(first.label)” chat" + more
        default:
            return "Waiting on: \(first.label)" + more
        }
    }

    /// Messages the app adds to a chat on its own, like "<task-notification>" or "<system-reminder>",
    /// arrive as prompts too; they aren't what you asked for.
    static func isInjected(_ prompt: String) -> Bool {
        prompt.range(of: #"^<[a-zA-Z][\w-]*>"#, options: .regularExpression) != nil
    }

    /// The first line of a message as plain text: agents write Markdown, the strip shows words.
    static func firstLine(_ s: String) -> String {
        // A code fence ("```" or "```swift") isn't a line of text; the one after it is.
        let line = s.split(whereSeparator: \.isNewline)
            .first {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("```") && !trimmed.hasPrefix("~~~")
            }.map(String.init) ?? s
        return line
            .replacingOccurrences(of: #"^\s*(#{1,6}\s+|[-*+]\s+|>\s*|\d+[.)]\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// A Codex automation's scheduled check-in. It runs as a turn in a chat: the prompt starts with
/// "<heartbeat>", and the reply says whether it's worth telling you about:
/// `<heartbeat> <automation_id>…</automation_id> <decision>DONT_NOTIFY</decision> <message>…</message>`
struct Heartbeat: Equatable {
    var notify: Bool
    var message: String?

    static func isHeartbeat(_ text: String) -> Bool {
        text.drop { $0.isWhitespace }.hasPrefix("<heartbeat>")
    }

    init?(reply: String) {
        guard Self.isHeartbeat(reply) else { return nil }
        // Only an explicit "don't notify" stays quiet.
        notify = Self.tag("decision", in: reply)?.uppercased() != "DONT_NOTIFY"
        message = Self.tag("message", in: reply)
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

extension String {
    var abbreviatingHome: String {
        let home = NSHomeDirectory()
        return hasPrefix(home) ? "~" + dropFirst(home.count) : self
    }
}

func shortAgo(_ date: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 45 { return "now" }
    if s < 3600 { return "\(max(1, s / 60))m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

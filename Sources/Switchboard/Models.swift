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

    /// Command used to start a new interactive session with an initial prompt.
    /// Override per kind with `defaults write local.switchboard.app launchCommand.claude "claude --model opus"`.
    var launchCommand: String? {
        if let custom = UserDefaults.standard.string(forKey: "launchCommand.\(rawValue)"), !custom.isEmpty {
            return custom
        }
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .opencode: return "opencode"
        case .gemini: return "gemini"
        case .amp: return "amp"
        case .other: return nil
        }
    }

    /// Kinds whose CLI is installed and can be started from Talk.
    static var launchable: [AgentKind] {
        allCases.filter { kind in
            guard let command = kind.launchCommand?.split(separator: " ").first.map(String.init) else { return false }
            return command.hasPrefix("/") ? FileManager.default.isExecutableFile(atPath: command) : Shell.which(command) != nil
        }
    }

    /// Recognises an agent CLI from a process's argument string.
    static func detect(args: String) -> AgentKind? {
        let tokens = args.split(separator: " ", omittingEmptySubsequences: true).prefix(3).map(String.init)
        guard let first = tokens.first else { return nil }
        var candidates = [first]
        let runner = (first as NSString).lastPathComponent.lowercased()
        let interpreters: Set<String> = ["node", "bun", "deno", "sh", "bash", "zsh"]
        if interpreters.contains(runner) || runner.hasPrefix("python"), tokens.count > 1 {
            candidates.append(tokens[1])
        }
        for candidate in candidates {
            switch (candidate as NSString).lastPathComponent.lowercased() {
            case "claude": return .claude
            case "codex": return .codex
            case "opencode": return .opencode
            case "gemini": return .gemini
            case "amp": return .amp
            default: break
            }
            if candidate.contains("@anthropic-ai/claude-code") { return .claude }
            if candidate.contains("@openai/codex") { return .codex }
            if candidate.contains("opencode-ai") { return .opencode }
            if candidate.contains("@google/gemini-cli") { return .gemini }
        }
        return nil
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
        case .working, .done, .marked: Color.primary.opacity(0.6)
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

    // tmux location; nil when the agent only reports through hooks
    var paneID: String?
    var tmuxSession: String?
    var agentPID: Int32?

    var sessionID: String?
    var transcriptPath: String?
    /// The app it runs inside, for agents outside tmux (e.g. Claude vs Claude Micro).
    var hostApp: HostApp?
    /// The chat's title from its app, e.g. "Cuidaro UI/UX Revamp".
    var title: String?

    var state: AgentState = .idle
    /// Set when the user clears a card; reset whenever the state changes.
    var dismissedAt: Date?
    var screen = ""
    var screenQuestion: AgentQuestion?
    var hookQuestion: AgentQuestion?
    var needsYouFromHook = false
    var notice: String?
    var lastMessage: String?
    /// You marked this chat unread in the Claude app's sidebar.
    var markedUnread = false
    /// Your note on it, e.g. what you're waiting on.
    var note: String?
    /// Known only because it's marked unread (its process isn't running).
    var fromMark = false
    /// The request it's working on, from the last prompt you sent it.
    var task: String?
    /// What it's doing right now, e.g. "Editing Router.swift".
    var activity: String?

    var firstSeen = Date()
    var lastChange = Date()
    var lastHookAt: Date?
    var idleStreak = 0
    var seenByPoller = false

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
    var canReply: Bool { paneID != nil }
    var question: AgentQuestion? { screenQuestion ?? hookQuestion }
    /// What to show: a chat you marked unread stays marked until it needs you or starts working.
    var displayState: AgentState {
        markedUnread && (state == .idle || state == .done) ? .marked : state
    }

    var isWaiting: Bool { [.needsYou, .done, .marked].contains(displayState) }
    var inInbox: Bool { isWaiting && dismissedAt == nil }

    var summary: String {
        switch displayState {
        case .marked: return note ?? lastMessage.map(Agent.firstLine) ?? "Marked unread"
        case .needsYou: return question?.text ?? notice ?? "Waiting for you"
        case .done: return lastMessage.map(Agent.firstLine) ?? "Finished"
        case .working: return activity ?? task ?? "Working…"
        case .idle: return lastMessage.map(Agent.firstLine) ?? "Idle"
        }
    }

    /// Messages the app adds to a chat on its own, like "<task-notification>" or "<system-reminder>",
    /// arrive as prompts too; they aren't what you asked for.
    static func isInjected(_ prompt: String) -> Bool {
        prompt.range(of: #"^<[a-zA-Z][\w-]*>"#, options: .regularExpression) != nil
    }

    /// The first line of a message as plain text: agents write Markdown, the strip shows words.
    static func firstLine(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? s
        return line
            .replacingOccurrences(of: #"^\s*(#{1,6}\s+|[-*+]\s+|>\s*|\d+[.)]\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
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

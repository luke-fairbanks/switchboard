import Foundation
import Network

// MARK: - Event

/// One hook event from Claude Code or Codex, forwarded by `switchboard-hook`.
struct HookEvent {
    var agent: String
    /// Parent of the hook process: the agent itself or a shell it spawned.
    var pid: pid_t?
    var name: String
    var sessionID: String?
    var cwd: String?
    var transcriptPath: String?
    var toolName: String?
    var toolInput: [String: Any]?
    var message: String?
    var notificationType: String?
    var lastAssistantMessage: String?
    var prompt: String?
    /// Why a session ended: "clear" (/clear), "logout", "prompt_input_exit", or "other" (its app
    /// ended the process).
    var reason: String?
    /// How the agent was started: "cli", "claude-desktop", "sdk-cli" (claude -p), "sdk-ts"…
    var entrypoint: String?

    /// Scripted runs (claude -p, Agent SDK) finish on their own and never wait on anyone.
    var isHeadless: Bool { entrypoint?.hasPrefix("sdk") ?? false }

    /// The event says outright that there's no transcript. Codex runs short background threads of its
    /// own through the same hooks (next-message suggestions, safety checks); they're never saved, so
    /// they come with `"transcript_path": null`. Real chats always have one.
    var hasNoTranscript = false
    var isCodexBackgroundRun: Bool { agent == "codex" && hasNoTranscript }

    init?(headers: [String: String], body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        func string(_ keys: String...) -> String? {
            for key in keys { if let s = obj[key] as? String, !s.isEmpty { return s } }
            return nil
        }
        agent = headers["x-agent"] ?? "claude"
        pid = headers["x-pid"].flatMap { pid_t($0) }
        name = string("hook_event_name", "type", "event") ?? "unknown"
        sessionID = string("session_id", "thread_id", "thread-id", "conversation_id")
        cwd = string("cwd")
        transcriptPath = string("transcript_path", "rollout_path")
        hasNoTranscript = obj.keys.contains("transcript_path") && transcriptPath == nil
        toolName = string("tool_name")
        toolInput = obj["tool_input"] as? [String: Any]
        message = string("message")
        notificationType = string("notification_type")
        lastAssistantMessage = string("last_assistant_message", "last-assistant-message")
        prompt = string("prompt")
        reason = string("reason")
        entrypoint = headers["x-entrypoint"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What a permission prompt is asking for, e.g. "Wants to run npm test".
    var permissionAsk: String {
        let input = toolInput ?? [:]
        let file = (input["file_path"] as? String ?? input["notebook_path"] as? String).map { ($0 as NSString).lastPathComponent }
        switch toolName ?? "" {
        case "Bash", "shell", "exec_command", "local_shell":
            let cmd = (input["command"] as? String ?? (input["command"] as? [String])?.joined(separator: " ")).map(Agent.firstLine) ?? ""
            return cmd.isEmpty ? "Wants to run a command" : "Wants to run " + (cmd.count > 44 ? cmd.prefix(42) + "…" : cmd)
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            return "Wants to edit " + (file ?? "a file")
        case "apply_patch":
            return "Wants to edit files"
        case "WebFetch":
            let host = (input["url"] as? String).flatMap { URL(string: $0)?.host }
            return "Wants to open " + (host ?? "a web page")
        case "":
            return "Waiting for permission"
        case let tool where tool.hasPrefix("mcp__"):
            return "Wants to use " + (tool.split(separator: "_").last.map(String.init) ?? tool)
        case let tool:
            return "Wants to use \(tool)"
        }
    }

    /// A short live description of what a tool call is doing, e.g. "Editing Router.swift".
    var activity: String? {
        guard let tool = toolName else { return nil }
        let input = toolInput ?? [:]
        func file(_ key: String) -> String? {
            (input[key] as? String).map { ($0 as NSString).lastPathComponent }
        }
        func command() -> String? {
            if let text = input["command"] as? String { return text }
            if let parts = input["command"] as? [String] { return parts.joined(separator: " ") }
            return nil
        }
        switch tool {
        case "Bash", "shell", "exec_command", "local_shell":
            guard let cmd = command().map(Agent.firstLine), !cmd.isEmpty else { return "Running a command" }
            return "Running " + (cmd.count > 46 ? cmd.prefix(44) + "…" : cmd)
        case "Edit", "MultiEdit", "Write":
            return "Editing " + (file("file_path") ?? "a file")
        case "NotebookEdit":
            return "Editing " + (file("notebook_path") ?? "a notebook")
        case "apply_patch":
            return "Editing files"
        case "Read":
            return "Reading " + (file("file_path") ?? "a file")
        case "Grep", "Glob", "LS":
            return "Searching the code"
        case "WebFetch", "WebSearch":
            return "Searching the web"
        case "Task", "Agent":
            return "Running a subagent"
        case "TodoWrite":
            return "Planning"
        case "AskUserQuestion", "ExitPlanMode":
            return nil
        default:
            if tool.hasPrefix("mcp__"), let name = tool.split(separator: "_").last { return "Using \(name)" }
            return "Using \(tool)"
        }
    }

    /// The question from Claude Code's AskUserQuestion tool, if this event carries one.
    var askedQuestion: AgentQuestion? {
        guard toolName == "AskUserQuestion",
              let questions = toolInput?["questions"] as? [[String: Any]],
              let first = questions.first,
              let text = first["question"] as? String else { return nil }
        let options = (first["options"] as? [[String: Any]] ?? []).enumerated().map { i, o in
            AnswerOption(number: i + 1, label: o["label"] as? String ?? "Option \(i + 1)",
                         detail: o["description"] as? String)
        }
        let more = questions.count > 1 ? " (+\(questions.count - 1) more)" : ""
        return AgentQuestion(text: text + more, options: options)
    }
}

// MARK: - Local HTTP server

/// Tiny HTTP server on 127.0.0.1 that receives hook events.
/// POST /event  — hook payload (headers X-Agent, X-Pane)
/// GET  /state  — current agents as JSON (the iPhone bridge reads this)
/// POST /action — a change made on the iPhone: {"agent", "action": seen|snooze|unsnooze|note, "until", "text"}
final class HookServer {
    static let defaultPort: UInt16 = 47821

    var onEvent: ((HookEvent) -> Void)?
    var stateJSON: (() -> Data)?
    var onAction: (([String: Any]) -> Bool)?
    /// Test-only actions (POST /debug/<action>), enabled with
    /// `defaults write local.switchboard.app debugEndpoints -bool YES`.
    var onDebug: ((String, [String: Any]) -> Bool)?

    private let port: UInt16
    private var listener: NWListener?

    init(port: UInt16 = HookServer.defaultPort) {
        self.port = port
    }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { NSLog("Switchboard: hook server failed: \(error)") }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(connection, buffer: Data(), sentContinue: false)
    }

    private func receive(_ connection: NWConnection, buffer: Data, sentContinue: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPRequest.parse(buffer) {
            case .complete(let request):
                self.handle(request, on: connection)
            case .needsBody(let expectsContinue) where expectsContinue && !sentContinue:
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                self.receive(connection, buffer: buffer, sentContinue: true)
            default:
                if complete || error != nil || buffer.count > 8_000_000 {
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: buffer, sentContinue: sentContinue)
                }
            }
        }
    }

    private func handle(_ request: HTTPRequest, on connection: NWConnection) {
        switch (request.method, request.path) {
        case ("POST", "/event"):
            if let event = HookEvent(headers: request.headers, body: request.body) {
                onEvent?(event)
                respond(connection, body: Data("{}".utf8))
            } else {
                respond(connection, status: "400 Bad Request", body: Data("{\"error\":\"bad json\"}".utf8))
            }
        case ("GET", "/state"):
            respond(connection, body: stateJSON?() ?? Data("[]".utf8))
        case ("POST", "/action"):
            let args = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
            let ok = onAction?(args) ?? false
            respond(connection, status: ok ? "200 OK" : "400 Bad Request", body: Data("{\"ok\":\(ok)}".utf8))
        case ("POST", let path) where path.hasPrefix("/debug/") && UserDefaults.standard.bool(forKey: "debugEndpoints"):
            let args = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
            let ok = onDebug?(String(path.dropFirst("/debug/".count)), args) ?? false
            respond(connection, status: ok ? "200 OK" : "400 Bad Request", body: Data("{\"ok\":\(ok)}".utf8))
        case ("GET", "/health"):
            respond(connection, body: Data("{\"ok\":true}".utf8))
        default:
            respond(connection, status: "404 Not Found", body: Data("{}".utf8))
        }
    }

    private func respond(_ connection: NWConnection, status: String = "200 OK", body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

struct HTTPRequest {
    enum ParseResult {
        case incomplete
        case needsBody(expectsContinue: Bool)
        case complete(HTTPRequest)
    }

    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    static func parse(_ data: Data) -> ParseResult {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .incomplete }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else {
            return .needsBody(expectsContinue: headers["expect"]?.lowercased() == "100-continue")
        }
        let path = String(requestLine[1]).components(separatedBy: "?").first ?? "/"
        return .complete(HTTPRequest(method: String(requestLine[0]), path: path, headers: headers,
                                     body: Data(body.prefix(length))))
    }
}

// MARK: - Installer

/// Adds Switchboard's hook to Claude Code (~/.claude/settings.json) and Codex (~/.codex/hooks.json).
enum HookInstaller {
    static let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".switchboard")
    static let scriptURL = directory.appendingPathComponent("switchboard-hook")
    static let marker = "switchboard-hook"

    static let claudeSettings = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
    static let codexHooks = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/hooks.json")

    static let claudeEvents = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                               "PostToolUseFailure", "PermissionRequest", "Notification", "Stop",
                               "StopFailure", "SessionEnd"]
    static let codexEvents = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
                              "Stop", "Interrupt", "SessionEnd"]
    static let toolEvents: Set<String> = ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest"]

    static let script = """
    #!/bin/sh
    # Switchboard hook: forwards a coding agent's hook event to the Switchboard app.
    # Usage: switchboard-hook <agent> [json]   (reads the JSON from stdin when not given)
    # Always exits 0 so it never blocks the agent, even when Switchboard isn't running.
    agent="${1:-claude}"
    post() {
      /usr/bin/curl -s -m 2 -o /dev/null -X POST \\
        -H 'Content-Type: application/json' -H 'Expect:' \\
        -H "X-Agent: $agent" -H "X-Pane: ${TMUX_PANE:-}" -H "X-Pid: $PPID" \\
        -H "X-Entrypoint: ${CLAUDE_CODE_ENTRYPOINT:-}" \\
        --data-binary @- "http://127.0.0.1:${SWITCHBOARD_PORT:-47821}/event" 2>/dev/null
    }
    if [ $# -ge 2 ]; then printf '%s' "$2" | post; else post; fi
    exit 0

    """

    static func writeScript() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            NSLog("Switchboard: couldn't write hook script: \(error)")
        }
    }

    static func status() -> (claude: Bool, codex: Bool) {
        (contains(claudeSettings), contains(codexHooks))
    }

    /// Returns a short report of what changed.
    static func install() -> String {
        writeScript()
        var report: [String] = []
        report.append(update(claudeSettings, agent: "claude", events: claudeEvents, name: "Claude Code", install: true))
        if FileManager.default.fileExists(atPath: codexHooks.deletingLastPathComponent().path) {
            report.append(update(codexHooks, agent: "codex", events: codexEvents, name: "Codex", install: true)
                + " Codex may ask you to trust the new hooks the next time it starts.")
        }
        report.append("Restart running agents so they load the hooks.")
        return report.joined(separator: "\n")
    }

    static func uninstall() -> String {
        [update(claudeSettings, agent: "claude", events: claudeEvents, name: "Claude Code", install: false),
         update(codexHooks, agent: "codex", events: codexEvents, name: "Codex", install: false)]
            .joined(separator: "\n")
    }

    private static func contains(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains(marker)
    }

    private static func update(_ url: URL, agent: String, events: [String], name: String, install: Bool) -> String {
        if !install && !contains(url) { return "\(name): nothing to remove." }
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "\(name): left \(url.path.abbreviatingHome) alone because it isn't valid JSON."
            }
            root = parsed
        } else if !install {
            return "\(name): nothing to remove."
        }

        var hooks = root["hooks"] as? [String: Any] ?? [:]
        // Drop any earlier Switchboard entries so installing twice doesn't duplicate them.
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            let kept = groups.compactMap { group -> [String: Any]? in
                var group = group
                let inner = (group["hooks"] as? [[String: Any]] ?? []).filter {
                    !(($0["command"] as? String) ?? "").contains(marker)
                }
                if inner.isEmpty { return nil }
                group["hooks"] = inner
                return group
            }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        if install {
            let command = "\(Shell.quote(scriptURL.path)) \(agent)"
            for event in events {
                var group: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 5]]]
                if agent == "claude", toolEvents.contains(event) { group["matcher"] = "*" }
                hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + [group]
            }
        }
        root["hooks"] = hooks.isEmpty ? nil : hooks

        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let backup = url.deletingLastPathComponent()
                    .appendingPathComponent(".\(url.lastPathComponent).switchboard-backup-\(stamp)")
                try FileManager.default.copyItem(at: url, to: backup)
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
        } catch {
            return "\(name): couldn't update \(url.path.abbreviatingHome): \(error.localizedDescription)"
        }
        return install
            ? "\(name): hooks added to \(url.path.abbreviatingHome) (backup saved next to it)."
            : "\(name): hooks removed from \(url.path.abbreviatingHome)."
    }
}

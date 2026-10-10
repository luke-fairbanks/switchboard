import Foundation

struct TmuxPane {
    let id: String
    let pid: Int32
    let session: String
    let windowIndex: String
    let windowName: String
    let cwd: String
    let command: String
}

struct PaneSnapshot {
    let pane: TmuxPane
    let kind: AgentKind?
    let agentPID: Int32?
    let screen: String
}

struct PollSnapshot {
    var tmuxInstalled = false
    var serverRunning = false
    var panes: [PaneSnapshot] = []
}

enum TmuxError: LocalizedError {
    case notInstalled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "tmux isn't installed. Run: brew install tmux"
        case .failed(let message): message
        }
    }
}

enum Tmux {
    /// Session that holds agents started from Switchboard.
    static let agentSession = "agents"

    static var path: String? { Shell.which("tmux") }

    /// tmux's default server socket: $TMUX_TMPDIR (or /tmp)/tmux-<uid>/default.
    static var serverSocketExists: Bool {
        let base = Shell.environment["TMUX_TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        return FileManager.default.fileExists(atPath: "\(base)/tmux-\(getuid())/default")
    }

    @discardableResult
    static func run(_ args: [String], timeout: TimeInterval = 5) -> CommandResult {
        guard let tmux = path else { return CommandResult(status: 127, output: "tmux not installed") }
        return Shell.run(tmux, args, timeout: timeout, mergeStderr: false)
    }

    static func listPanes() -> [TmuxPane]? {
        let fields = ["#{pane_id}", "#{pane_pid}", "#{session_name}", "#{window_index}",
                      "#{window_name}", "#{pane_current_path}", "#{pane_current_command}"]
        let result = run(["list-panes", "-a", "-F", fields.joined(separator: "\t")])
        guard result.ok else { return nil }
        return result.output.split(separator: "\n").compactMap { line in
            let f = line.components(separatedBy: "\t")
            guard f.count >= 7, let pid = Int32(f[1]) else { return nil }
            return TmuxPane(id: f[0], pid: pid, session: f[2], windowIndex: f[3],
                            windowName: f[4], cwd: f[5], command: f[6])
        }
    }

    static func capture(_ pane: String, lines: Int = 80) -> String {
        run(["capture-pane", "-p", "-J", "-t", pane, "-S", "-\(lines)"]).output
    }

    /// Finds every pane running an agent CLI, plus any extra panes hooks told us about.
    static func snapshot(including extra: Set<String>) -> PollSnapshot {
        var snap = PollSnapshot()
        snap.tmuxInstalled = path != nil
        // No socket means no tmux server, so there's nothing to list; skip launching tmux every poll.
        guard snap.tmuxInstalled, serverSocketExists, let panes = listPanes() else { return snap }
        snap.serverRunning = true
        let table = ProcessTable.load()
        for pane in panes {
            let found = table.findAgent(under: pane.pid)
            guard found != nil || extra.contains(pane.id) else { continue }
            snap.panes.append(PaneSnapshot(pane: pane, kind: found?.kind, agentPID: found?.pid,
                                           screen: capture(pane.id)))
        }
        return snap
    }

    // MARK: Input

    /// Sends tmux key names, e.g. "1", "Enter", "Escape", "Up".
    @discardableResult
    static func sendKeys(_ pane: String, _ keys: [String]) -> Bool {
        run(["send-keys", "-t", pane] + keys).ok
    }

    /// Types text into the agent's prompt and submits it.
    @discardableResult
    static func sendText(_ pane: String, _ text: String, submit: Bool = true) -> Bool {
        let typed: Bool
        if text.contains("\n") {
            // Bracketed paste keeps multi-line text in one prompt instead of submitting each line.
            typed = run(["set-buffer", "-b", "switchboard", "--", text]).ok
                && run(["paste-buffer", "-p", "-d", "-b", "switchboard", "-t", pane]).ok
        } else {
            typed = run(["send-keys", "-t", pane, "-l", "--", text]).ok
        }
        guard typed else { return false }
        guard submit else { return true }
        // Agent TUIs treat an Enter that arrives with the text as part of a paste.
        Thread.sleep(forTimeInterval: 0.4)
        return sendKeys(pane, ["Enter"])
    }

    /// Starts an agent in a new window of the `agents` session and returns its pane id.
    static func startAgent(kind: AgentKind, cwd: String, prompt: String) throws -> String {
        guard path != nil else { throw TmuxError.notInstalled }
        guard let command = kind.launchCommand else { throw TmuxError.failed("Can't start \(kind.displayName) agents") }
        let name = "\(kind.rawValue)-\((cwd as NSString).lastPathComponent)"
        let created: CommandResult
        if run(["has-session", "-t", "=\(agentSession)"]).ok {
            created = run(["new-window", "-d", "-t", "=\(agentSession):", "-c", cwd, "-n", name, "-P", "-F", "#{pane_id}"])
        } else {
            created = run(["new-session", "-d", "-s", agentSession, "-c", cwd, "-n", name,
                           "-x", "200", "-y", "50", "-P", "-F", "#{pane_id}"])
        }
        let pane = created.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard created.ok, pane.hasPrefix("%") else { throw TmuxError.failed("tmux couldn't open a window in \(cwd)") }
        // Typed into the pane's login shell so the agent gets the same environment as in Terminal,
        // and the shell stays open after the agent exits.
        let line = prompt.isEmpty ? command : "\(command) \(Shell.quote(prompt))"
        guard run(["send-keys", "-t", pane, "-l", "--", line]).ok, sendKeys(pane, ["Enter"]) else {
            throw TmuxError.failed("tmux couldn't start \(command)")
        }
        return pane
    }

    /// Shell command that attaches a terminal to the agent's pane.
    static func attachCommand(session: String, pane: String) -> String? {
        guard let tmux = path else { return nil }
        let t = Shell.quote(tmux)
        return "\(t) attach-session -t \(Shell.quote("=" + session)) ';' select-window -t \(Shell.quote(pane)) ';' select-pane -t \(Shell.quote(pane))"
    }
}

struct ProcessTable {
    private var children: [Int32: [Int32]] = [:]
    private var args: [Int32: String] = [:]

    static func load() -> ProcessTable {
        var table = ProcessTable()
        let result = Shell.run("/bin/ps", ["-axo", "pid=,ppid=,args="], timeout: 5)
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            table.args[pid] = String(parts[2])
            table.children[ppid, default: []].append(pid)
        }
        return table
    }

    /// Breadth-first search below a pane's shell for the first agent CLI.
    func findAgent(under root: Int32, maxDepth: Int = 6) -> (kind: AgentKind, pid: Int32)? {
        var queue: [(Int32, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count {
            let (pid, depth) = queue[index]
            index += 1
            if let a = args[pid], let kind = AgentKind.detect(args: a) { return (kind, pid) }
            if depth < maxDepth {
                for child in children[pid] ?? [] { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }
}

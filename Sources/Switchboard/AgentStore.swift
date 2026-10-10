import AppKit
import ApplicationServices
import Foundation
import SwiftUI

enum SendPayload {
    case key(String, label: String)
    case text(String)
    case newAgent(kind: AgentKind, cwd: String, prompt: String)
}

struct PendingSend: Identifiable {
    let id = UUID()
    let agentID: String?
    let target: String
    let payload: SendPayload
    let deadline: Date
    let onCommit: (() -> Void)?

    var summary: String {
        switch payload {
        case .key(_, let label): return label
        case .text(let text): return "“\(text.count > 60 ? text.prefix(57) + "…" : text)”"
        case .newAgent(let kind, _, let prompt):
            return "“\(prompt.count > 48 ? prompt.prefix(45) + "…" : prompt)” to a new \(kind.displayName) agent"
        }
    }
}

/// Every agent Switchboard knows about, merged from tmux polling and hook events.
@MainActor
final class AgentStore: ObservableObject {
    static let undoDelay: TimeInterval = 2
    static let pollInterval: TimeInterval = 1.5

    @Published private(set) var agents: [Agent] = []
    @Published var selectedID: String?
    @Published private(set) var pending: PendingSend?
    @Published private(set) var tmuxInstalled = true
    @Published private(set) var hooksInstalled = (claude: false, codex: false)
    @Published var toast: String?
    /// Your notes, by agent id. Kept after a chat is unmarked so they come back if you mark it again.
    private var notes: [String: String] = [:]
    private static let notesURL = HookInstaller.directory.appendingPathComponent("notes.json")

    /// Called when an agent starts needing the user or finishes.
    var onAttention: ((Agent) -> Void)?
    /// Debug only: which note is being typed and whether the strip has keyboard focus.
    var noteDebug: (() -> [String: Any])?

    private var byID: [String: Agent] = [:]
    private let work = DispatchQueue(label: "switchboard.work", qos: .userInitiated)
    private let pollQueue = DispatchQueue(label: "switchboard.poll", qos: .utility)
    private var timer: Timer?
    private var polling = false
    private var pendingWork: DispatchWorkItem?
    private var toastWork: DispatchWorkItem?
    private var titleCheckedAt: [String: Date] = [:]
    /// Used only on the poll queue.
    private nonisolated let unreadWatcher = UnreadWatcher()
    private var recentEvents: [String] = []

    var inbox: [Agent] {
        agents.filter(\.inInbox).sorted { a, b in
            if a.state != b.state { return a.state == .needsYou }
            return a.lastChange > b.lastChange
        }
    }

    var needsYouCount: Int { agents.filter { $0.state == .needsYou }.count }

    /// Agents waiting on you first (longest wait at the top), then working, then idle.
    var byPriority: [Agent] {
        func rank(_ state: AgentState) -> Int {
            switch state {
            case .needsYou: 0
            case .done, .marked: 1
            case .working: 2
            case .idle: 3
            }
        }
        return agents.sorted { a, b in
            let (sa, sb) = (a.displayState, b.displayState)
            if rank(sa) != rank(sb) { return rank(sa) < rank(sb) }
            if a.isWaiting { return a.lastChange < b.lastChange }
            return a.firstSeen < b.firstSeen
        }
    }
    var selected: Agent? { selectedID.flatMap { byID[$0] } }
    func agent(_ id: String) -> Agent? { byID[id] }

    func start() {
        if let data = try? Data(contentsOf: Self.notesURL),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            notes = saved
        }
        Shell.refineInBackground()
        refreshHookStatus()
        restore()
        poll()
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func refreshHookStatus() {
        hooksInstalled = HookInstaller.status()
    }

    // MARK: Polling

    func poll() {
        guard !polling else { return }
        polling = true
        let hookPanes = Set(byID.values.compactMap { $0.lastHookAt != nil ? $0.paneID : nil })
        let watcher = unreadWatcher
        pollQueue.async { [weak self] in
            let snapshot = Tmux.snapshot(including: hookPanes)
            let marked = watcher.markedChats()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.apply(snapshot)
                    self?.applyMarked(marked)
                    self?.polling = false
                }
            }
        }
    }

    private func apply(_ snapshot: PollSnapshot) {
        tmuxInstalled = snapshot.tmuxInstalled
        let now = Date()
        var seen = Set<String>()

        for pane in snapshot.panes {
            let id = "tmux:\(pane.pane.id)"
            seen.insert(id)
            var agent = byID[id] ?? Agent(id: id, kind: pane.kind ?? .other, cwd: pane.pane.cwd)
            let isNew = !agent.seenByPoller
            agent.seenByPoller = true
            if let kind = pane.kind { agent.kind = kind }
            agent.paneID = pane.pane.id
            agent.tmuxSession = pane.pane.session
            agent.agentPID = pane.agentPID
            if agent.lastHookAt == nil { agent.cwd = pane.pane.cwd }
            agent.screen = pane.screen

            let parsed = ScreenParser.parse(pane.screen)
            agent.screenQuestion = parsed.question
            let old = agent.state
            var new = old
            switch parsed.state {
            case .needsYou:
                new = .needsYou
                agent.needsYouFromHook = false
                agent.idleStreak = 0
            case .working:
                new = .working
                agent.idleStreak = 0
            case .idle, .done, .marked:
                agent.idleStreak += 1
                // Wait for two quiet polls so a redraw between steps doesn't count as finished.
                let hookQuiet = agent.lastHookAt.map { now.timeIntervalSince($0) > 2 } ?? true
                if agent.idleStreak >= 2 && hookQuiet {
                    if old == .working { new = .done }
                    if old == .needsYou && !agent.needsYouFromHook { new = .idle }
                }
            }
            if isNew && new == .done { new = .idle }
            byID[id] = agent
            if new != old { setState(id, new, at: now) }
        }

        for (id, agent) in byID where agent.paneID != nil && !seen.contains(id) {
            byID.removeValue(forKey: id)
        }
        // Agents known only from hooks leave when their process exits (the chat was closed),
        // or after a long silence if we never learned their process.
        var pruned = false
        for (id, agent) in byID where agent.paneID == nil {
            let silence = agent.lastHookAt.map { now.timeIntervalSince($0) } ?? 0
            let gone = agent.agentPID.map { !HostApp.isAlive($0) } ?? false
            if gone && agent.markedUnread {
                byID[id]?.agentPID = nil
                byID[id]?.state = .idle
                continue
            }
            if gone || silence > 24 * 3600 || (silence > 4 * 3600 && agent.state != .needsYou) {
                byID.removeValue(forKey: id)
                pruned = true
            }
        }
        if pruned { scheduleSave() }
        publish()
    }

    // MARK: Hooks

    func ingest(_ event: HookEvent) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        recentEvents.append("\(stamp) \(event.agent) \((event.sessionID ?? event.pane ?? "?").prefix(8)) \(event.name)"
                            + (event.toolName.map { " \($0)" } ?? "") + (event.notificationType.map { " [\($0)]" } ?? "")
                            + (event.isHeadless ? " (headless, ignored)" : ""))
        if recentEvents.count > 120 { recentEvents.removeFirst(recentEvents.count - 120) }
        if event.isHeadless { return }
        let id: String
        if let pane = event.pane {
            id = "tmux:\(pane)"
        } else if let session = event.sessionID {
            id = "session:\(session)"
        } else {
            return
        }

        var agent = byID[id] ?? Agent(id: id, kind: AgentKind(rawValue: event.agent) ?? .other, cwd: event.cwd ?? NSHomeDirectory())
        if let pane = event.pane { agent.paneID = pane }
        if let kind = AgentKind(rawValue: event.agent) { agent.kind = kind }
        if let session = event.sessionID { agent.sessionID = session }
        if let path = event.transcriptPath { agent.transcriptPath = path }
        if let cwd = event.cwd { agent.cwd = cwd }
        if agent.paneID == nil, agent.hostApp == nil, let pid = event.pid {
            agent.hostApp = HostApp.resolve(from: pid)
            agent.agentPID = HostApp.agentProcess(from: pid)
        }
        agent.lastHookAt = Date()

        var new = agent.state
        switch event.name {
        case "SessionStart":
            if agent.state == .working { new = .idle }
        case "UserPromptSubmit":
            new = .working
            agent.hookQuestion = nil
            agent.notice = nil
            agent.activity = nil
            if let prompt = event.prompt.map(Agent.firstLine), !prompt.isEmpty, !Agent.isInjected(prompt) {
                agent.task = prompt.count > 90 ? prompt.prefix(88) + "…" : prompt
            }
        case "PreToolUse":
            if let question = event.askedQuestion {
                agent.hookQuestion = question
                agent.needsYouFromHook = true
                new = .needsYou
            } else if event.toolName == "ExitPlanMode" {
                agent.hookQuestion = AgentQuestion(text: "Approve the plan?", options: [])
                agent.needsYouFromHook = true
                new = .needsYou
            } else if agent.state != .needsYou {
                new = .working
            }
            if let activity = event.activity { agent.activity = activity }
        case "PostToolUse", "PostToolUseFailure":
            agent.hookQuestion = nil
            agent.notice = nil
            agent.needsYouFromHook = false
            new = .working
        case "Notification":
            let type = event.notificationType ?? ""
            let message = event.message ?? ""
            if type == "permission_prompt" || type == "elicitation_dialog"
                || message.localizedCaseInsensitiveContains("permission") {
                // Keep a specific ask from PermissionRequest over Claude's generic "needs your permission".
                if agent.notice == nil { agent.notice = message.isEmpty ? "Waiting for permission" : message }
                agent.needsYouFromHook = true
                new = .needsYou
            }
        case "PermissionRequest":
            agent.notice = event.permissionAsk
            agent.needsYouFromHook = true
            new = .needsYou
        case "Stop", "agent-turn-complete":
            agent.hookQuestion = nil
            agent.notice = nil
            agent.needsYouFromHook = false
            agent.activity = nil
            if let message = event.lastAssistantMessage { agent.lastMessage = message }
            new = .done
        case "StopFailure":
            agent.activity = nil
            agent.notice = "Stopped with an error" + (event.message.map { ": \($0)" } ?? "")
            agent.needsYouFromHook = true
            new = .needsYou
        case "Interrupt":
            new = .idle
        case "SessionEnd":
            if agent.paneID == nil {
                byID.removeValue(forKey: id)
                publish()
                scheduleSave()
                return
            }
            new = .idle
        default:
            break
        }

        let old = agent.state
        byID[id] = agent
        if new != old { setState(id, new, at: Date()) }
        publish()
        if agent.paneID == nil { scheduleSave() }
        // Titles appear after the first exchange and get renamed, so check again now and then.
        if agent.title == nil || ["UserPromptSubmit", "Stop"].contains(event.name) { refreshTitle(id) }
    }

    private func refreshTitle(_ id: String) {
        guard let path = byID[id]?.transcriptPath,
              titleCheckedAt[id].map({ Date().timeIntervalSince($0) > 10 }) ?? true else { return }
        titleCheckedAt[id] = Date()
        work.async { [weak self] in
            let title = Transcript.title(path: path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let title, var agent = self.byID[id], agent.title != title else { return }
                    agent.title = title
                    self.byID[id] = agent
                    self.publish()
                    if agent.paneID == nil { self.scheduleSave() }
                }
            }
        }
    }

    /// Syncs chats you marked unread in the Claude app; ones it didn't know about are added.
    private func applyMarked(_ marked: [MarkedChat]) {
        var changed = false
        let ids = Set(marked.map { "session:\($0.sessionID)" })
        for chat in marked {
            let id = "session:\(chat.sessionID)"
            var agent = byID[id] ?? {
                var new = Agent(id: id, kind: .claude, cwd: chat.cwd)
                new.fromMark = true
                return new
            }()
            if byID[id] == nil { changed = true }
            if !agent.markedUnread {
                agent.markedUnread = true
                agent.lastChange = Date()
                agent.dismissedAt = nil
                changed = true
            }
            if agent.title == nil, let title = chat.title { agent.title = title; changed = true }
            if agent.hostApp == nil, let host = chat.host { agent.hostApp = host; changed = true }
            var needsMessage = false
            if agent.transcriptPath == nil {
                // Claude Code keeps each chat's log at ~/.claude/projects/<cwd, non-alphanumerics as "-">/<session>.jsonl.
                let folder = chat.cwd.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
                let path = "\(NSHomeDirectory())/.claude/projects/\(folder)/\(chat.sessionID).jsonl"
                if FileManager.default.fileExists(atPath: path) {
                    agent.transcriptPath = path
                    needsMessage = agent.lastMessage == nil
                }
            }
            byID[id] = agent
            if needsMessage { loadLastMessage(id, thenNotify: false) }
        }
        for (id, agent) in byID where agent.markedUnread && !ids.contains(id) {
            if agent.fromMark && agent.lastHookAt == nil {
                byID.removeValue(forKey: id)
            } else {
                byID[id]?.markedUnread = false
                byID[id]?.lastChange = Date()
            }
            changed = true
        }
        if changed { publish() }
    }

    func setNote(_ id: String, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[id] = trimmed.isEmpty ? nil : String(trimmed.prefix(240))
        publish()
        let snapshot = notes
        let url = Self.notesURL
        work.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Marks every finished agent as seen.
    func clearAllFinished() {
        for (id, agent) in byID where agent.state == .done {
            byID[id]?.state = .idle
            byID[id]?.lastChange = Date()
            if agent.paneID == nil { scheduleSave() }
        }
        publish()
    }

    // MARK: State changes

    private func setState(_ id: String, _ new: AgentState, at date: Date) {
        guard var agent = byID[id] else { return }
        agent.state = new
        agent.lastChange = date
        agent.dismissedAt = nil
        agent.idleStreak = 0
        if new == .working { agent.notice = nil }
        byID[id] = agent

        switch new {
        case .needsYou:
            onAttention?(agent)
        case .done:
            if agent.lastMessage == nil || agent.lastHookAt.map({ date.timeIntervalSince($0) > 1 }) ?? true {
                loadLastMessage(id, thenNotify: true)
            } else {
                onAttention?(agent)
            }
        default:
            break
        }
    }

    private func loadLastMessage(_ id: String, thenNotify: Bool) {
        guard let agent = byID[id] else { return }
        let kind = agent.kind
        let cwd = agent.cwd
        let known = agent.transcriptPath
        work.async { [weak self] in
            let path = known ?? Transcript.guess(kind: kind, cwd: cwd)
            let message = path.flatMap(Transcript.lastAssistantMessage)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, var agent = self.byID[id] else { return }
                    if let message { agent.lastMessage = message }
                    if agent.transcriptPath == nil { agent.transcriptPath = path }
                    self.byID[id] = agent
                    self.publish()
                    if thenNotify && agent.state == .done { self.onAttention?(agent) }
                }
            }
        }
    }

    private func publish() {
        var list = byID.values.sorted { $0.firstSeen < $1.firstSeen }
        var counts: [String: Int] = [:]
        for agent in list { counts[agent.baseName, default: 0] += 1 }
        var seen: [String: Int] = [:]
        for i in list.indices {
            let base = list[i].baseName
            seen[base, default: 0] += 1
            list[i].label = counts[base, default: 0] > 1 ? "\(base) \(seen[base]!)" : base
            byID[list[i].id]?.label = list[i].label
            list[i].note = notes[list[i].id]
            byID[list[i].id]?.note = list[i].note
        }
        if list != agents { agents = list }
    }

    // MARK: Actions

    func answer(_ id: String, option: AnswerOption) {
        queue(.key("\(option.number)", label: "option \(option.number), \(option.label)"), to: id)
    }

    func reply(_ id: String, text: String, onCommit: (() -> Void)? = nil) {
        queue(.text(text), to: id, onCommit: onCommit)
    }

    func startAgent(kind: AgentKind, cwd: String, prompt: String, onCommit: (() -> Void)? = nil) {
        queue(.newAgent(kind: kind, cwd: cwd, prompt: prompt), to: nil, onCommit: onCommit)
    }

    /// Raw keys go straight through: they're for steering a menu, not answering.
    func sendKey(_ id: String, _ key: String) {
        guard let pane = byID[id]?.paneID else { return }
        work.async { [weak self] in
            Tmux.sendKeys(pane, [key])
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.poll() } }
        }
    }

    /// Every answer waits a moment so Escape can take it back.
    private func queue(_ payload: SendPayload, to id: String?, onCommit: (() -> Void)? = nil) {
        if pending != nil { commitPending() }
        let target = id.flatMap { byID[$0]?.label } ?? "new agent"
        pending = PendingSend(agentID: id, target: target, payload: payload,
                              deadline: Date().addingTimeInterval(Self.undoDelay), onCommit: onCommit)
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.commitPending() }
        }
        pendingWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.undoDelay, execute: item)
    }

    @discardableResult
    func undo() -> PendingSend? {
        pendingWork?.cancel()
        pendingWork = nil
        let undone = pending
        pending = nil
        return undone
    }

    func commitPending() {
        pendingWork?.cancel()
        pendingWork = nil
        guard let send = pending else { return }
        pending = nil
        send.onCommit?()

        if let id = send.agentID {
            guard var agent = byID[id], let pane = agent.paneID else {
                showToast("That agent isn't in tmux, so Switchboard can't type into it.")
                return
            }
            agent.dismissedAt = Date()
            byID[id] = agent
            publish()
            work.async { [weak self] in
                let ok: Bool
                switch send.payload {
                case .key(let key, _): ok = Tmux.sendKeys(pane, [key])
                case .text(let text): ok = Tmux.sendText(pane, text)
                case .newAgent: ok = false
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if !ok { self?.showToast("Couldn't reach \(send.target). Is its tmux pane still open?") }
                        self?.poll()
                    }
                }
            }
        } else if case .newAgent(let kind, let cwd, let prompt) = send.payload {
            work.async { [weak self] in
                let result = Result { try Tmux.startAgent(kind: kind, cwd: cwd, prompt: prompt) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch result {
                        case .success(let pane):
                            self?.selectedID = "tmux:\(pane)"
                            self?.showToast("Started \(kind.displayName) in \(cwd.abbreviatingHome)")
                        case .failure(let error):
                            self?.showToast(error.localizedDescription)
                        }
                        self?.poll()
                    }
                }
            }
        }
    }

    /// Clears a card: finished work is marked seen; a question is hidden until something changes.
    func clear(_ id: String) {
        guard var agent = byID[id] else { return }
        if agent.state == .done {
            agent.state = .idle
            agent.lastChange = Date()
        } else {
            agent.dismissedAt = Date()
        }
        byID[id] = agent
        publish()
        if agent.paneID == nil { scheduleSave() }
    }

    func moveSelection(_ delta: Int, in list: [Agent]) {
        guard !list.isEmpty else { return }
        let current = list.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : list.count)
        selectedID = list[max(0, min(list.count - 1, current + delta))].id
    }

    /// Takes you to the agent: its tmux pane in Terminal, or the app it runs in.
    func open(_ id: String) {
        guard let agent = byID[id] else { return }
        if agent.canReply {
            openInTerminal(id)
        } else if let host = agent.hostApp {
            if !host.activate() { showToast("\(host.name) isn't running anymore.") }
        } else {
            showToast("Switch to the terminal this agent is running in.")
        }
    }

    func openInTerminal(_ id: String) {
        guard let agent = byID[id], let pane = agent.paneID, let session = agent.tmuxSession,
              let command = Tmux.attachCommand(session: session, pane: pane) else {
            showToast("This agent isn't in tmux. Switch to the terminal it's running in.")
            return
        }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            showToast("Couldn't open Terminal: \(error[NSAppleScript.errorMessage] ?? "permission denied")")
        }
    }

    func installHooks() -> String {
        let report = HookInstaller.install()
        refreshHookStatus()
        return report
    }

    func removeHooks() -> String {
        let report = HookInstaller.uninstall()
        refreshHookStatus()
        return report
    }

    func showToast(_ message: String) {
        toast = message
        toastWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.toast = nil }
        }
        toastWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: item)
    }

    // MARK: Persistence
    // Agents seen through hooks (desktop apps, plain terminals) are saved so a restart of
    // Switchboard doesn't forget who's waiting. tmux agents are rediscovered by polling.

    private static let saveURL = HookInstaller.directory.appendingPathComponent("agents.json")
    private var saveWork: DispatchWorkItem?

    private struct Saved: Codable {
        var id: String
        var kind: AgentKind
        var cwd: String
        var sessionID: String?
        var transcriptPath: String?
        var hostApp: HostApp?
        var title: String?
        var agentPID: Int32?
        var state: AgentState
        var hookQuestion: AgentQuestion?
        var notice: String?
        var lastMessage: String?
        var task: String?
        var firstSeen: Date
        var lastChange: Date
        var lastHookAt: Date?
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.save() }
        }
        saveWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    private func save() {
        let saved = byID.values.filter { $0.paneID == nil }.map {
            Saved(id: $0.id, kind: $0.kind, cwd: $0.cwd, sessionID: $0.sessionID, transcriptPath: $0.transcriptPath,
                  hostApp: $0.hostApp, title: $0.title, agentPID: $0.agentPID, state: $0.state, hookQuestion: $0.hookQuestion,
                  notice: $0.notice, lastMessage: $0.lastMessage.map { String($0.prefix(4000)) }, task: $0.task,
                  firstSeen: $0.firstSeen, lastChange: $0.lastChange, lastHookAt: $0.lastHookAt)
        }
        let url = Self.saveURL
        work.async {
            guard let data = try? JSONEncoder().encode(saved) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func restore() {
        guard let data = try? Data(contentsOf: Self.saveURL),
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return }
        for s in saved {
            // Skip chats that closed while Switchboard wasn't running.
            if let pid = s.agentPID, !HostApp.isAlive(pid) { continue }
            var agent = Agent(id: s.id, kind: s.kind, cwd: s.cwd)
            agent.sessionID = s.sessionID
            agent.transcriptPath = s.transcriptPath
            agent.hostApp = s.hostApp
            agent.title = s.title
            agent.agentPID = s.agentPID
            agent.state = s.state
            agent.hookQuestion = s.hookQuestion
            agent.needsYouFromHook = s.state == .needsYou
            agent.notice = s.notice
            agent.lastMessage = s.lastMessage
            agent.task = s.task.flatMap { Agent.isInjected($0) ? nil : $0 }
            agent.firstSeen = s.firstSeen
            agent.lastChange = s.lastChange
            agent.lastHookAt = s.lastHookAt
            byID[s.id] = agent
        }
        publish()
        for id in byID.keys { refreshTitle(id) }
    }

    // MARK: Debug

    func stateJSON() -> Data {
        let list: [[String: Any]] = agents.map { a in
            var d: [String: Any] = [
                "id": a.id, "label": a.label, "kind": a.kind.rawValue, "state": a.state.rawValue,
                "cwd": a.cwd, "inInbox": a.inInbox, "canReply": a.canReply,
                "shown": a.displayState.rawValue, "markedUnread": a.markedUnread,
            ]
            if let q = a.question {
                d["question"] = ["text": q.text, "options": q.options.map { ["n": $0.number, "label": $0.label] }]
            }
            if let n = a.notice { d["notice"] = n }
            if let m = a.lastMessage { d["lastMessage"] = String(m.prefix(400)) }
            if let n = a.note { d["note"] = n }
            if let p = a.paneID { d["pane"] = p }
            if let h = a.hostApp { d["host"] = h.name; d["hostPid"] = Int(h.pid) }
            return d
        }
        return (try? JSONSerialization.data(withJSONObject: ["tmuxInstalled": tmuxInstalled, "agents": list,
                                                             "accessibility": AXIsProcessTrusted(),
                                                             "noteEditing": noteDebug?() ?? [:],
                                                             "recentEvents": recentEvents],
                                            options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

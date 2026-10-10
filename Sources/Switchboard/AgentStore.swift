import AppKit
import ApplicationServices
import Foundation
import SwiftUI

/// Every agent Switchboard knows about, from hook events and the Claude apps' unread lists.
@MainActor
final class AgentStore: ObservableObject {
    static let pollInterval: TimeInterval = 1.5

    @Published private(set) var agents: [Agent] = []
    @Published var selectedID: String?
    @Published private(set) var hooksInstalled = (claude: false, codex: false)
    @Published var toast: String?
    /// Your notes, by agent id. Kept after a chat is unmarked so they come back if you mark it again.
    private var notes: [String: String] = [:]
    /// When each snoozed chat comes back, by agent id.
    private var snoozes: [String: Date] = [:]
    private static let notesURL = HookInstaller.directory.appendingPathComponent("notes.json")
    private static let snoozesURL = HookInstaller.directory.appendingPathComponent("snoozes.json")

    /// Called when an agent starts needing the user or finishes.
    var onAttention: ((Agent) -> Void)?
    /// Called when a snoozed chat comes back.
    var onSnoozeEnded: ((Agent) -> Void)?
    /// Debug only: which note is being typed and whether the strip has keyboard focus.
    var noteDebug: (() -> [String: Any])?

    private var byID: [String: Agent] = [:]
    private let work = DispatchQueue(label: "switchboard.work", qos: .userInitiated)
    private let pollQueue = DispatchQueue(label: "switchboard.poll", qos: .utility)
    private var timer: Timer?
    private var polling = false
    private var toastWork: DispatchWorkItem?
    private var titleCheckedAt: [String: Date] = [:]
    /// Used only on the poll queue.
    private nonisolated let claudeApps = UnreadWatcher()
    private var recentEvents: [String] = []

    var inbox: [Agent] {
        agents.filter(\.inInbox).sorted { a, b in
            if a.state != b.state { return a.state == .needsYou }
            return a.lastChange > b.lastChange
        }
    }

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
        notes = Self.load(Self.notesURL) ?? [:]
        snoozes = Self.load(Self.snoozesURL) ?? [:]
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

    /// Reads the Claude apps' unread lists, drops chats that closed, and wakes snoozed chats.
    func poll() {
        guard !polling else { return }
        polling = true
        let apps = claudeApps
        pollQueue.async { [weak self] in
            let marked = apps.markedChats()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyMarked(marked)
                    self.prune()
                    self.wakeSnoozed()
                    self.polling = false
                }
            }
        }
    }

    /// Agents leave when their process exits (the chat was closed), or after a long silence
    /// if we never learned their process. Marked chats stay until they're unmarked.
    private func prune() {
        let now = Date()
        var changed = false
        for (id, agent) in byID {
            let silence = agent.lastHookAt.map { now.timeIntervalSince($0) } ?? 0
            let gone = agent.agentPID.map { !HostApp.isAlive($0) } ?? false
            if gone && agent.markedUnread {
                byID[id]?.agentPID = nil
                byID[id]?.state = .idle
                changed = true
                continue
            }
            if gone || silence > 24 * 3600 || (silence > 4 * 3600 && agent.state != .needsYou) {
                byID.removeValue(forKey: id)
                changed = true
            }
        }
        if changed { scheduleSave() }
        publish()
    }

    // MARK: Hooks

    func ingest(_ event: HookEvent) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        recentEvents.append("\(stamp) \(event.agent) \((event.sessionID ?? "?").prefix(8)) \(event.name)"
                            + (event.toolName.map { " \($0)" } ?? "") + (event.notificationType.map { " [\($0)]" } ?? "")
                            + (event.isHeadless ? " (headless, ignored)" : ""))
        if recentEvents.count > 120 { recentEvents.removeFirst(recentEvents.count - 120) }
        guard !event.isHeadless, let session = event.sessionID else { return }
        let id = "session:\(session)"

        var agent = byID[id] ?? Agent(id: id, kind: AgentKind(rawValue: event.agent) ?? .other, cwd: event.cwd ?? NSHomeDirectory())
        if let kind = AgentKind(rawValue: event.agent) { agent.kind = kind }
        agent.sessionID = session
        if let path = event.transcriptPath { agent.transcriptPath = path }
        if let cwd = event.cwd { agent.cwd = cwd }
        if agent.hostApp == nil, let pid = event.pid {
            agent.hostApp = HostApp.resolve(from: pid)
            agent.agentPID = HostApp.agentProcess(from: pid)
        }
        if agent.appSessionID == nil, agent.hostApp?.isClaudeDesktop == true { prefetchAppSession(id, session: session) }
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
                new = .needsYou
            } else if event.toolName == "ExitPlanMode" {
                agent.hookQuestion = AgentQuestion(text: "Approve the plan?", options: [])
                new = .needsYou
            } else if agent.state != .needsYou {
                new = .working
            }
            if let activity = event.activity { agent.activity = activity }
        case "PostToolUse", "PostToolUseFailure":
            agent.hookQuestion = nil
            agent.notice = nil
            new = .working
        case "Notification":
            let type = event.notificationType ?? ""
            let message = event.message ?? ""
            if type == "permission_prompt" || type == "elicitation_dialog"
                || message.localizedCaseInsensitiveContains("permission") {
                // Keep a specific ask from PermissionRequest over Claude's generic "needs your permission".
                if agent.notice == nil { agent.notice = message.isEmpty ? "Waiting for permission" : message }
                new = .needsYou
            }
        case "PermissionRequest":
            agent.notice = event.permissionAsk
            new = .needsYou
        case "Stop", "agent-turn-complete":
            agent.hookQuestion = nil
            agent.notice = nil
            agent.activity = nil
            if let message = event.lastAssistantMessage { agent.lastMessage = message }
            new = .done
        case "StopFailure":
            agent.activity = nil
            agent.notice = "Stopped with an error" + (event.message.map { ": \($0)" } ?? "")
            new = .needsYou
        case "Interrupt":
            new = .idle
        case "SessionEnd":
            byID.removeValue(forKey: id)
            publish()
            scheduleSave()
            return
        default:
            break
        }

        let old = agent.state
        byID[id] = agent
        if new != old { setState(id, new, at: Date()) }
        publish()
        scheduleSave()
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
                    self.scheduleSave()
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
                new.sessionID = chat.sessionID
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
            if agent.appSessionID == nil { agent.appSessionID = chat.localID; changed = true }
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

    // MARK: Notes and snoozes

    func setNote(_ id: String, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[id] = trimmed.isEmpty ? nil : String(trimmed.prefix(240))
        publish()
        save(notes, to: Self.notesURL)
    }

    /// Hides a marked chat until `date`, then brings it back with a nudge and a notification.
    func snooze(_ id: String, until date: Date) {
        snoozes[id] = date
        publish()
        save(snoozes, to: Self.snoozesURL)
    }

    func unsnooze(_ id: String) {
        guard snoozes.removeValue(forKey: id) != nil else { return }
        publish()
        save(snoozes, to: Self.snoozesURL)
    }

    private func wakeSnoozed() {
        let now = Date()
        let due = snoozes.filter { $0.value <= now }.map(\.key)
        guard !due.isEmpty else { return }
        for id in due {
            snoozes.removeValue(forKey: id)
            guard var agent = byID[id] else { continue }
            agent.lastChange = now
            agent.dismissedAt = nil
            byID[id] = agent
        }
        publish()
        save(snoozes, to: Self.snoozesURL)
        for id in due { if let agent = byID[id] { onSnoozeEnded?(agent) } }
    }

    /// Marks every finished agent as seen.
    func clearAllFinished() {
        for (id, agent) in byID where agent.state == .done {
            byID[id]?.state = .idle
            byID[id]?.lastChange = Date()
            _ = agent
        }
        publish()
        scheduleSave()
    }

    // MARK: State changes

    private func setState(_ id: String, _ new: AgentState, at date: Date) {
        guard var agent = byID[id] else { return }
        agent.state = new
        agent.lastChange = date
        agent.dismissedAt = nil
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
            list[i].note = notes[list[i].id]
            list[i].snoozedUntil = snoozes[list[i].id]
            byID[list[i].id] = list[i]
        }
        if list != agents { agents = list }
    }

    // MARK: Actions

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
        scheduleSave()
    }

    func moveSelection(_ delta: Int, in list: [Agent]) {
        guard !list.isEmpty else { return }
        let current = list.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : list.count)
        selectedID = list[max(0, min(list.count - 1, current + delta))].id
    }

    private var prefetched: Set<String> = []

    /// Finds the Claude app's id for a chat in the background, so a click can open it right away.
    private func prefetchAppSession(_ id: String, session: String) {
        guard prefetched.insert(id).inserted else { return }
        let apps = claudeApps
        pollQueue.async { [weak self] in
            guard let localID = apps.localID(forSession: session) else {
                DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.prefetched.remove(id) } }
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.byID[id]?.appSessionID == nil else { return }
                    self.byID[id]?.appSessionID = localID
                    self.publish()
                }
            }
        }
    }

    /// Debug: find the app's chat id for an agent without opening anything.
    func debugLookup(_ id: String) {
        guard let session = byID[id]?.sessionID else { return }
        let apps = claudeApps
        pollQueue.async { [weak self] in
            let localID = apps.localID(forSession: session)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.byID[id]?.appSessionID = localID
                    self?.publish()
                }
            }
        }
    }

    /// Takes you to the agent: the exact chat in the Claude app, or the app or terminal it runs in.
    func open(_ id: String) {
        guard let agent = byID[id] else { return }
        guard let host = agent.hostApp else {
            showToast("Switch to the terminal this agent is running in.")
            return
        }
        guard host.isClaudeDesktop, agent.appSessionID == nil, let session = agent.sessionID else {
            host.open(chat: agent.appSessionID)
            return
        }
        // Look up the app's id for this chat once (it lives in the app's session files), then open it.
        let apps = claudeApps
        pollQueue.async { [weak self] in
            let localID = apps.localID(forSession: session)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let localID { self?.byID[id]?.appSessionID = localID }
                    host.open(chat: localID)
                }
            }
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
    // Agents are saved so a restart of Switchboard doesn't forget who's waiting.

    private static let saveURL = HookInstaller.directory.appendingPathComponent("agents.json")
    private var saveWork: DispatchWorkItem?

    private struct Saved: Codable {
        var id: String
        var kind: AgentKind
        var cwd: String
        var sessionID: String?
        var appSessionID: String?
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
            MainActor.assumeIsolated { self?.saveAgents() }
        }
        saveWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    private func saveAgents() {
        let saved = byID.values.filter { !$0.fromMark }.map {
            Saved(id: $0.id, kind: $0.kind, cwd: $0.cwd, sessionID: $0.sessionID, appSessionID: $0.appSessionID,
                  transcriptPath: $0.transcriptPath, hostApp: $0.hostApp, title: $0.title, agentPID: $0.agentPID,
                  state: $0.state, hookQuestion: $0.hookQuestion, notice: $0.notice,
                  lastMessage: $0.lastMessage.map { String($0.prefix(4000)) }, task: $0.task,
                  firstSeen: $0.firstSeen, lastChange: $0.lastChange, lastHookAt: $0.lastHookAt)
        }
        save(saved, to: Self.saveURL)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) {
        work.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func load<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func restore() {
        guard let saved: [Saved] = Self.load(Self.saveURL) else { return }
        // tmux agents from older versions ("tmux:%N") aren't tracked anymore.
        for s in saved where s.id.hasPrefix("session:") {
            // Skip chats that closed while Switchboard wasn't running.
            if let pid = s.agentPID, !HostApp.isAlive(pid) { continue }
            var agent = Agent(id: s.id, kind: s.kind, cwd: s.cwd)
            agent.sessionID = s.sessionID
            agent.appSessionID = s.appSessionID
            agent.transcriptPath = s.transcriptPath
            agent.hostApp = s.hostApp
            agent.title = s.title
            agent.agentPID = s.agentPID
            agent.state = s.state
            agent.hookQuestion = s.hookQuestion
            agent.notice = s.notice
            agent.lastMessage = s.lastMessage
            agent.task = s.task.flatMap { Agent.isInjected($0) ? nil : $0 }
            agent.firstSeen = s.firstSeen
            agent.lastChange = s.lastChange
            agent.lastHookAt = s.lastHookAt
            byID[s.id] = agent
        }
        publish()
        for (id, agent) in byID {
            refreshTitle(id)
            if agent.appSessionID == nil, agent.hostApp?.isClaudeDesktop == true, let session = agent.sessionID {
                prefetchAppSession(id, session: session)
            }
        }
    }

    // MARK: Debug

    private func debugIndex() -> [String: Any] {
        guard UserDefaults.standard.bool(forKey: "debugEndpoints") else { return [:] }
        let sessions = agents.compactMap(\.sessionID)
        let apps = claudeApps
        return pollQueue.sync { apps.debugIndex(sessions) }
    }

    func stateJSON() -> Data {
        let list: [[String: Any]] = agents.map { a in
            var d: [String: Any] = [
                "id": a.id, "label": a.label, "kind": a.kind.rawValue, "state": a.state.rawValue,
                "cwd": a.cwd, "inInbox": a.inInbox,
                "shown": a.displayState.rawValue, "markedUnread": a.markedUnread,
            ]
            if let q = a.question { d["question"] = q.text }
            if let n = a.notice { d["notice"] = n }
            if let m = a.lastMessage { d["lastMessage"] = String(m.prefix(400)) }
            if let n = a.note { d["note"] = n }
            if let s = a.snoozedUntil { d["snoozedUntil"] = ISO8601DateFormatter().string(from: s) }
            if let l = a.appSessionID { d["appSessionID"] = l }
            if let sid = a.sessionID { d["sessionID"] = sid }
            if let h = a.hostApp { d["host"] = h.name; d["hostPid"] = Int(h.pid) }
            return d
        }
        return (try? JSONSerialization.data(withJSONObject: ["agents": list,
                                                             "accessibility": AXIsProcessTrusted(),
                                                             "noteEditing": noteDebug?() ?? [:],
                                                             "recentEvents": recentEvents,
                                                             "index": debugIndex()],
                                            options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

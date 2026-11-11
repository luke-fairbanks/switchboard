import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import SystemConfiguration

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
    /// Called when an agent has been waiting on you longer than `remindAfter`, then every half hour.
    var onStillWaiting: ((Agent) -> Void)?

    /// Minutes an agent can wait on you before Switchboard reminds you; 0 turns reminders off.
    static var remindAfter: Int {
        get { UserDefaults.standard.object(forKey: "remindAfterMinutes") as? Int ?? 10 }
        set { UserDefaults.standard.set(newValue, forKey: "remindAfterMinutes") }
    }
    static let remindAgain: TimeInterval = 30 * 60
    /// When each waiting agent was last reminded about.
    private var reminded: [String: Date] = [:]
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
    /// Used only on the work queue.
    private nonisolated let background = BackgroundWork()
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

    /// Reads the Claude apps' unread lists, clears finished chats you've since opened, drops chats
    /// that closed, wakes snoozed chats, and reminds you about long waits.
    func poll() {
        guard !polling else { return }
        polling = true
        let apps = claudeApps
        let finished = byID.values.filter { $0.state == .done && $0.hostApp?.isClaudeDesktop == true }
            .compactMap(\.appSessionID)
        pollQueue.async { [weak self] in
            let marked = apps.markedChats()
            let focused = finished.isEmpty ? [:] : apps.lastFocused(finished)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyMarked(marked)
                    self.clearSeen(focused)
                    self.settleWaits()
                    self.prune()
                    self.wakeSnoozed()
                    self.remind()
                    self.polling = false
                }
            }
        }
    }

    /// A finished chat you've opened in its Claude app since it finished has been seen.
    private func clearSeen(_ focused: [String: Date]) {
        guard !focused.isEmpty else { return }
        var changed = false
        for (id, agent) in byID where agent.state == .done {
            guard let chat = agent.appSessionID, let seen = focused[chat],
                  seen > agent.lastChange.addingTimeInterval(1) else { continue }
            byID[id]?.state = .idle
            byID[id]?.lastChange = seen
            log("seen in app \(id.dropFirst("session:".count).prefix(8))")
            changed = true
        }
        if changed {
            publish()
            scheduleSave()
        }
    }

    /// Reminds you once an agent has been waiting on you for `remindAfter` minutes, then every half hour.
    private func remind() {
        let after = Self.remindAfter
        guard after > 0 else { return }
        let now = Date()
        for agent in agents where agent.displayState == .needsYou && agent.inInbox {
            guard now.timeIntervalSince(agent.lastChange) >= TimeInterval(after * 60) else { continue }
            if let last = reminded[agent.id], last > agent.lastChange,
               now.timeIntervalSince(last) < Self.remindAgain { continue }
            reminded[agent.id] = now
            log("reminded \(agent.id.dropFirst("session:".count).prefix(8))")
            onStillWaiting?(agent)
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
            if gone || silence > 24 * 3600 || (silence > 4 * 3600 && agent.state != .needsYou && agent.waits.isEmpty) {
                byID.removeValue(forKey: id)
                changed = true
            }
        }
        if changed { scheduleSave() }
        publish()
    }

    // MARK: Hooks

    /// Keeps the last 120 lines for /state.
    private func log(_ line: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        recentEvents.append("\(stamp) \(line)")
        if recentEvents.count > 120 { recentEvents.removeFirst(recentEvents.count - 120) }
    }

    func ingest(_ event: HookEvent) {
        log("\(event.agent) \((event.sessionID ?? "?").prefix(8)) \(event.name)"
            + (event.toolName.map { " \($0)" } ?? "") + (event.notificationType.map { " [\($0)]" } ?? "")
            + (event.isHeadless ? " (headless, ignored)" : "")
            + (event.isCodexBackgroundRun ? " (Codex background run, ignored)" : ""))
        guard !event.isHeadless, let session = event.sessionID else { return }
        let id = "session:\(session)"
        // A chat we already know keeps its transcript even if one event leaves it out.
        if event.isCodexBackgroundRun, byID[id]?.transcriptPath == nil { return }
        let process = event.pid.flatMap(HostApp.agentProcess)
        // A process that no longer speaks for this chat (say, ending after it moved to another app).
        if let process, retired[id]?.contains(process) == true { return }

        var agent = byID[id] ?? Agent(id: id, kind: AgentKind(rawValue: event.agent) ?? .other, cwd: event.cwd ?? NSHomeDirectory())
        if let kind = AgentKind(rawValue: event.agent) { agent.kind = kind }
        agent.sessionID = session
        if let path = event.transcriptPath { agent.transcriptPath = path }
        if let cwd = event.cwd { agent.cwd = cwd }
        // A new process for a known chat means it was reopened, maybe in another app: follow it.
        if let pid = event.pid, agent.hostApp == nil || (process != nil && process != agent.agentPID) {
            agent.hostApp = HostApp.resolve(from: pid)
            agent.agentPID = process
        }
        if agent.appSessionID == nil, agent.hostApp?.isClaudeDesktop == true { prefetchAppSession(id, session: session) }
        agent.lastHookAt = Date()

        // A Codex automation's check-in stays out of sight: the chat doesn't start working or finish
        // for it. It shows only if it needs you or its reply says you should hear about it.
        if event.name == "UserPromptSubmit" { agent.inHeartbeat = event.prompt.map(Heartbeat.isHeartbeat) ?? false }
        let heartbeat = event.lastAssistantMessage.flatMap(Heartbeat.init(reply:))
        if agent.inHeartbeat || heartbeat != nil {
            switch event.name {
            case "SessionStart", "UserPromptSubmit", "PostToolUse", "PostToolUseFailure":
                byID[id] = agent
                return
            case "PreToolUse" where event.askedQuestion == nil && event.toolName != "ExitPlanMode":
                byID[id] = agent
                return
            case "Stop", "agent-turn-complete":
                agent.inHeartbeat = false
                if heartbeat?.notify != true {
                    byID[id] = agent
                    scheduleSave()
                    return
                }
            default:
                break  // a permission prompt or an error needs you all the same
            }
        }

        // Anything it does means it isn't just waiting anymore; a turn that ends looks again below.
        if event.name != "Notification" { agent.waits = [] }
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
                agent.waits = []
                new = .needsYou
            }
        case "PermissionRequest":
            agent.notice = event.permissionAsk
            new = .needsYou
        case "Stop", "agent-turn-complete":
            agent.hookQuestion = nil
            agent.notice = nil
            agent.activity = nil
            if let heartbeat {
                agent.lastMessage = heartbeat.message ?? "An automation has an update"
            } else if let message = event.lastAssistantMessage {
                agent.lastMessage = message
            }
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
        // A Claude Code turn can end with work running that will wake it; look before calling it finished.
        if new == .done, event.name == "Stop", agent.kind == .claude, heartbeat == nil, let path = agent.transcriptPath {
            finishTurn(id, transcript: path)
        } else if new != old {
            setState(id, new, at: Date())
        }
        publish()
        scheduleSave()
        // Titles appear after the first exchange and get renamed, so check again now and then.
        if agent.title == nil || ["UserPromptSubmit", "Stop"].contains(event.name) { refreshTitle(id) }
    }

    /// A Claude Code turn ended. If it left work running that will wake it (a CI watch, a subagent,
    /// another chat it handed work to), it isn't finished: it stays in progress, showing what it's
    /// waiting on, and finishes the next time it stops with nothing left to wait for.
    private func finishTurn(_ id: String, transcript path: String) {
        let stoppedAt = Date()
        let stop = byID[id]?.lastHookAt
        let background = background
        work.async { [weak self] in
            let found = background.state(of: path).waits(at: stoppedAt)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // It did something since (started again, asked you something): that wins.
                    guard let self, self.byID[id]?.lastHookAt == stop else { return }
                    let waits = found.filter { self.stillRunning($0, at: Date()) }
                    if waits.isEmpty {
                        if self.byID[id]?.state != .done { self.setState(id, .done, at: stoppedAt) }
                    } else {
                        self.byID[id]?.waits = waits
                        self.log("waiting on \(waits.count): \(waits[0].label.prefix(60))")
                        if self.byID[id]?.state != .working { self.setState(id, .working, at: stoppedAt) }
                    }
                    self.publish()
                    self.scheduleSave()
                }
            }
        }
    }

    /// Whether a wait still holds: it isn't past its time, and a chat it handed work to is still at
    /// it. That chat's note wakes this one when it stops; `grace` gives the note time to arrive.
    private func stillRunning(_ wait: Wait, at now: Date, grace: TimeInterval = 0) -> Bool {
        guard wait.until > now else { return false }
        guard wait.kind == .chat else { return true }
        guard let other = byID.values.first(where: { $0.appSessionID == wait.id }) else { return false }
        return other.state == .working || now.timeIntervalSince(other.lastChange) < grace
    }

    /// A waiting chat whose waits ran out (a job that hung, a chat that stopped without waking it)
    /// is finished after all.
    private func settleWaits() {
        let now = Date()
        for (id, agent) in byID where !agent.waits.isEmpty {
            let left = agent.waits.filter { stillRunning($0, at: now, grace: 120) }
            guard left.count < agent.waits.count else { continue }
            byID[id]?.waits = left
            if left.isEmpty {
                log("nothing left to wait on \(id.dropFirst("session:".count).prefix(8))")
                setState(id, .done, at: now)
            }
            scheduleSave()
        }
    }

    private func refreshTitle(_ id: String) {
        guard let agent = byID[id] else { return }
        // Codex keeps thread names in its own database; Claude Code writes them into the transcript.
        let thread = agent.kind == .codex ? agent.sessionID : nil
        let path = agent.transcriptPath
        guard thread != nil || path != nil,
              titleCheckedAt[id].map({ Date().timeIntervalSince($0) > 10 }) ?? true else { return }
        titleCheckedAt[id] = Date()
        work.async { [weak self] in
            let title = thread.flatMap(CodexThreads.title) ?? path.flatMap(Transcript.title)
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

    /// Hides a chat until `date`, then brings it back with a nudge and a notification. A chat that
    /// starts needing you or finishes comes back sooner.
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
        if new == .needsYou || new == .done, snoozes.removeValue(forKey: id) != nil {
            publish()
            save(snoozes, to: Self.snoozesURL)
        }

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

    /// A change made on the iPhone (`POST /action`).
    func perform(_ args: [String: Any]) -> Bool {
        guard let id = args["agent"] as? String, let agent = byID[id] else { return false }
        switch args["action"] as? String {
        case "seen":
            guard agent.state == .done else { return false }
            clear(id)
        case "snooze":
            guard let until = (args["until"] as? Double).map(Date.init(timeIntervalSince1970:)), until > Date() else { return false }
            snooze(id, until: until)
        case "unsnooze":
            unsnooze(id)
        case "note":
            setNote(id, args["text"] as? String ?? "")
        default:
            return false
        }
        log("from iPhone: \(args["action"] as? String ?? "?") \(id.dropFirst("session:".count).prefix(8))")
        return true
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

    /// Debug: pretend an agent's last change happened `seconds` earlier.
    func debugAge(_ id: String, by seconds: TimeInterval) {
        byID[id]?.lastChange.addTimeInterval(-seconds)
        publish()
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
        if host.isCodexDesktop {
            host.open(codexThread: agent.sessionID)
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

    /// Processes that no longer speak for a chat, by agent id: the one left in the app a chat moved
    /// out of, and old ones ended so an app starts afresh. Their events (like ending) are ignored.
    private var retired: [String: Set<pid_t>] = [:]

    func retire(_ id: String, processes: [pid_t]) {
        retired[id, default: []].formUnion(processes)
    }

    /// The chat now continues in another Claude app (another profile); open it there from now on.
    /// It keeps its app chat id, which is the same in every profile that lists it. Its process in the
    /// old app may linger; the chat follows whichever process the new app starts for it.
    func moveChat(_ id: String, to host: HostApp) {
        guard var agent = byID[id] else { return }
        if let old = agent.agentPID, agent.hostApp?.bundlePath != host.bundlePath { retire(id, processes: [old]) }
        agent.agentPID = nil
        agent.hostApp = host
        byID[id] = agent
        publish()
        scheduleSave()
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
        var waits: [Wait]?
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
                  firstSeen: $0.firstSeen, lastChange: $0.lastChange, lastHookAt: $0.lastHookAt,
                  waits: $0.waits.isEmpty ? nil : $0.waits)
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
            // Codex background runs saved by older versions: a real thread's log is named after it.
            if s.kind == .codex, let session = s.sessionID, s.transcriptPath?.contains(session) != true { continue }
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
            // Saved by older versions: a quiet automation check-in counted as finished.
            if let heartbeat = s.lastMessage.flatMap(Heartbeat.init(reply:)) {
                agent.lastMessage = heartbeat.notify ? heartbeat.message : nil
                if !heartbeat.notify, agent.state == .done { agent.state = .idle }
            }
            agent.task = s.task.flatMap { Agent.isInjected($0) ? nil : $0 }
            agent.firstSeen = s.firstSeen
            agent.lastChange = s.lastChange
            agent.lastHookAt = s.lastHookAt
            agent.waits = s.waits ?? []
            byID[s.id] = agent
            // Waits from before a restart were already reminded about; start the half-hour clock over.
            if agent.state == .needsYou { reminded[s.id] = Date() }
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

    /// "Luke's MacBook Pro", as set in System Settings.
    private static let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"

    /// Everything the strip shows, plus `alerts` (the notifications the iPhone app should get).
    func stateJSON(alerts: [[String: Any]] = []) -> Data {
        let list: [[String: Any]] = agents.map { a in
            var d: [String: Any] = [
                "id": a.id, "label": a.label, "kind": a.kind.rawValue, "state": a.state.rawValue,
                "cwd": a.cwd, "folder": a.folder, "inInbox": a.inInbox,
                "shown": a.displayState.rawValue, "markedUnread": a.markedUnread,
                "summary": a.summary, "lastChange": a.lastChange.timeIntervalSince1970,
            ]
            if let q = a.question {
                d["question"] = q.text
                if !q.options.isEmpty { d["options"] = q.options.map(\.label) }
            }
            if let n = a.notice { d["notice"] = n }
            if let m = a.lastMessage { d["lastMessage"] = String(m.prefix(3000)) }
            if let n = a.note { d["note"] = n }
            if !a.waits.isEmpty { d["waits"] = a.waits.map { "\($0.kind.rawValue): \($0.label)" } }
            if let s = a.snoozedUntil { d["snoozedUntil"] = ISO8601DateFormatter().string(from: s) }
            if let l = a.appSessionID { d["appSessionID"] = l }
            if let sid = a.sessionID { d["sessionID"] = sid }
            if let h = a.hostApp { d["host"] = h.name; d["hostPid"] = Int(h.pid) }
            return d
        }
        return (try? JSONSerialization.data(withJSONObject: ["agents": list, "alerts": alerts,
                                                             "mac": Self.computerName,
                                                             "accessibility": AXIsProcessTrusted(),
                                                             "noteEditing": noteDebug?() ?? [:],
                                                             "recentEvents": recentEvents,
                                                             "index": debugIndex()],
                                            options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

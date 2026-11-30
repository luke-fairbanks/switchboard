import AppKit
import Foundation

/// Continues a Claude chat in another Claude profile, so it runs on that profile's account, and
/// keeps every profile's chat list mirrored in the background. See `ChatMirror` for how.
@MainActor
final class Handoff: ObservableObject {
    static let mirrorInterval: TimeInterval = 60

    /// Copy every chat between Claude profiles in the background. Off unless turned on in settings;
    /// moving one chat with "Continue in…" works either way.
    static var mirrorEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "mirrorChats") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "mirrorChats") }
    }

    /// Claude profiles with a chat list, refreshed on every pass.
    @Published private(set) var profiles: [ClaudeProfile] = []
    /// Chats copied into a running profile that its app will show once it restarts, by profile path.
    @Published private(set) var pending: [String: Int] = [:]
    /// Chats Switchboard copied into each profile that are still in its list, by profile path.
    @Published private(set) var copies: [String: Int] = [:]
    /// Chats profiles listed under accounts they were signed in to before (see `bringOver`).
    @Published private(set) var previous: [PreviousChats] = []

    /// Shows a problem in an alert: title, then details.
    var report: ((String, String) -> Void)?
    /// Asks before something disruptive: message, details, confirm button. True to go ahead.
    var confirm: ((String, String, String) -> Bool)?

    private let store: AgentStore
    private nonisolated let mirror = ChatMirror()
    private let queue = DispatchQueue(label: "switchboard.handoff", qos: .utility)
    private var timer: Timer?
    private var syncing = false
    /// The app bundle each profile runs from, by profile path, remembered from when it was last open.
    private var apps: [String: String] = UserDefaults.standard.dictionary(forKey: "claudeProfileApps") as? [String: String] ?? [:]

    init(store: AgentStore) {
        self.store = store
    }

    func start() {
        sync()
        let timer = Timer(timeInterval: Self.mirrorInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Finds the profiles, notes which app each runs from, and (when mirroring is on) copies chats
    /// one profile lists and another doesn't.
    func sync() {
        guard !syncing else { return }
        syncing = true
        let mirror = self.mirror
        let enabled = Self.mirrorEnabled
        queue.async { [weak self] in
            let profiles = ChatMirror.profiles()
            let transcripts = ChatMirror.transcripts()
            if enabled { _ = mirror.pass(profiles, transcripts: transcripts) }
            let previous = mirror.previousAccountChats(transcripts: transcripts)
            let hosts = UnreadWatcher.runningHosts().hosts
            var pending: [String: Int] = [:]
            var copies: [String: Int] = [:]
            for profile in profiles {
                let copied = mirror.copies(in: profile).count
                if copied > 0 { copies[profile.path] = copied }
                guard let host = hosts[profile.path],
                      let launched = NSRunningApplication(processIdentifier: host.pid)?.launchDate else { continue }
                let count = mirror.pending(in: profile, appLaunched: launched)
                if count > 0 { pending[profile.path] = count }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (path, host) in hosts where self.apps[path] != host.bundlePath { self.apps[path] = host.bundlePath }
                    UserDefaults.standard.set(self.apps, forKey: "claudeProfileApps")
                    if self.profiles != profiles { self.profiles = profiles }
                    if self.pending != pending { self.pending = pending }
                    if self.copies != copies { self.copies = copies }
                    if self.previous != previous { self.previous = previous }
                    self.syncing = false
                    // Kept fresh for the settings menu's "Continue a chat in…" lists.
                    self.refreshChats()
                }
            }
        }
    }

    // MARK: Which profile

    /// The profile a Claude app copy runs: matched by where its bundle lives.
    func profile(of host: HostApp) -> ClaudeProfile? {
        guard host.isClaudeDesktop else { return nil }
        return profiles.first { appPath(for: $0) == host.bundlePath }
    }

    /// Profiles a chat can move to: every other Claude profile, when the chat runs in a Claude app.
    func targets(for agent: Agent) -> [ClaudeProfile] {
        guard agent.kind == .claude, let host = agent.hostApp, let source = profile(of: host) else { return [] }
        return profiles.filter { $0 != source }
    }

    /// "Continue in Claude Micro", for a button or menu item.
    nonisolated static func label(_ targets: [ClaudeProfile]) -> String {
        targets.count == 1 ? "Continue in \(targets[0].name)" : "Continue in another Claude profile"
    }

    private func appPath(for profile: ClaudeProfile) -> String? {
        apps[profile.path] ?? (profile.isDefault ? "/Applications/Claude.app" : nil)
    }

    // MARK: Continuing a chat elsewhere

    /// Why a chat can't move right now, if it can't: two apps writing one conversation at once
    /// would split it. A chat that stopped with an error (say, a usage limit) is free to move.
    nonisolated static func blocker(_ agent: Agent, from source: String) -> String? {
        switch agent.state {
        case .working where !agent.waits.isEmpty:
            return "It's waiting on background work in \(source). Continue it elsewhere once that finishes, or stop it first."
        case .working:
            return "It's still working in \(source). Continue it elsewhere once it finishes, or stop it first."
        case .needsYou where agent.notice?.hasPrefix("Stopped with an error") != true:
            return "It's waiting on you in \(source). Answer or stop it there first, so only one app writes to it."
        default:
            return nil
        }
    }

    /// Moves a chat Switchboard is tracking (one on the strip or in the Inbox) to `target`.
    func continueChat(_ agentID: String, in target: ClaudeProfile) {
        guard let agent = store.agent(agentID), let host = agent.hostApp, let source = profile(of: host),
              let session = agent.sessionID else { return }
        if let reason = Self.blocker(agent, from: source.name) {
            report?("Can't move “\(agent.label)” yet", reason)
            return
        }
        move(session: session, localID: agent.appSessionID, label: agent.label, from: source, to: target)
    }

    /// Moves a chat picked from a profile's full chat list, quiet ones included. If Switchboard has
    /// seen it working or asking something, the same rule applies: only between turns.
    func continueChat(_ chat: ClaudeChat, in target: ClaudeProfile) {
        if let agent = store.agent("session:\(chat.session)"), let reason = Self.blocker(agent, from: chat.profile.name) {
            report?("Can't move “\(chat.title)” yet", reason)
            return
        }
        move(session: chat.session, localID: chat.localID, label: chat.title, from: chat.profile, to: target)
    }

    /// Opens a chat in its own profile's app, starting the app if it isn't open.
    func open(_ chat: ClaudeChat) {
        queue.async { [weak self] in
            let running = UnreadWatcher.runningHosts().hosts[chat.profile.path]
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let running { running.open(chat: chat.localID) }
                    else { self?.launch(chat.profile, thenOpen: chat.localID, agentID: nil) }
                }
            }
        }
    }

    /// Every chat in every Claude profile's list, newest first (see `ChatMirror.chats`).
    @Published private(set) var chats: [ClaudeChat] = []

    func refreshChats() {
        let mirror = self.mirror
        queue.async { [weak self] in
            let chats = mirror.chats(in: ChatMirror.profiles(), transcripts: ChatMirror.transcripts())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.chats != chats else { return }
                    self.chats = chats
                }
            }
        }
    }

    /// Lists the chat in `target` (copying it if needed) and opens it there. If that app is open but
    /// hasn't loaded the chat yet, it restarts it first, asking when it has chats in progress.
    private func move(session: String, localID known: String?, label: String, from source: ClaudeProfile,
                      to target: ClaudeProfile) {
        let agentID = "session:\(session)"
        let mirror = self.mirror
        let known = known.map(source.chatFile)
        queue.async { [weak self] in
            let file = known.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? ChatMirror.findChat(session: session, in: source.chatsDir)
            var failure: String?
            var outdated = false
            if let file {
                switch ChatMirror.listing(of: file, in: target) {
                case .missing:
                    do { _ = try mirror.copy(file, to: target) } catch { failure = error.localizedDescription }
                case .outdated:
                    outdated = true
                case .current, .ahead:
                    break  // the target already has this conversation, or a later one
                }
            } else {
                failure = "Couldn't find it in \(source.name)'s chat list."
            }
            let localID = file?.deletingPathExtension().lastPathComponent
            let running = UnreadWatcher.runningHosts().hosts[target.path]
            let launched = running.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.launchDate }
            let loaded = localID.map { mirror.isLoaded(target.chatFile($0), appLaunched: launched) } ?? false
            let stale = running.map { Self.processes(for: session, in: $0) } ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let failure {
                        self.report?("Couldn't move “\(label)” to \(target.name)", failure)
                        return
                    }
                    guard let localID else { return }
                    defer { self.refreshChats() }
                    if outdated, let file {
                        self.update(file, in: target, running: running, thenOpen: localID, agentID: agentID, label: label)
                        return
                    }
                    if let running, loaded {
                        self.store.moveChat(agentID, to: running)
                        guard !stale.isEmpty else {
                            running.open(chat: localID)
                            return
                        }
                        // The app still has the process it ran this chat with before it moved away,
                        // holding the conversation as it was then. End it, and the app starts a fresh
                        // one that reads everything, including what was said in the other app since.
                        self.store.retire(agentID, processes: stale)
                        self.queue.async {
                            Self.end(stale)
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated { self.reloadAndOpen(localID, in: target, running: running) }
                            }
                        }
                    } else if let running {
                        self.restart(target, running: running, thenOpen: localID, agentID: agentID)
                    } else {
                        self.launch(target, thenOpen: localID, agentID: agentID)
                    }
                }
            }
        }
    }

    /// The target lists this chat but points at an older conversation, from before the app forked it:
    /// it would open the chat as it was then. Its listing is brought up to date while its app is
    /// closed (restarting it if it's open), then the chat opens there.
    private func update(_ file: URL, in target: ClaudeProfile, running: HostApp?, thenOpen localID: String,
                        agentID: String, label: String) {
        let mirror = self.mirror
        let replace = { [weak self] in
            do { try mirror.replace(file, in: target) } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.report?("Couldn't update “\(label)” in \(target.name)", error.localizedDescription)
                    }
                }
            }
        }
        guard let running else {
            queue.async { [weak self] in
                replace()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.launch(target, thenOpen: localID, agentID: agentID) }
                }
            }
            return
        }
        restart(target, running: running, whileQuit: replace, thenOpen: localID, agentID: agentID)
    }

    /// The app's window keeps its own copy of each chat's messages, so after the chat was used
    /// elsewhere it would show only what it had before. Reloading the window (View → Reload, ⌘R)
    /// reads the conversation again; running chats carry on. Then the chat opens.
    private func reloadAndOpen(_ localID: String, in profile: ClaudeProfile, running: HostApp) {
        guard running.chooseMenuItem("View", "Reload", commandKey: "R"),
              let app = NSRunningApplication(processIdentifier: running.pid) else {
            running.open(chat: localID)
            report?("Press ⌘R in \(profile.name) to see the latest messages",
                    "\(profile.name) has the whole conversation, but its window still shows the messages it had "
                    + "before the chat moved. View → Reload shows the rest. With Accessibility turned on for "
                    + "Switchboard, it does this for you.")
            return
        }
        openWhenReady(localID, in: profile, host: running, app: app)
    }

    /// Claude Code processes a running app has open on a conversation, from the ~/.claude/sessions/<pid>.json
    /// each one writes. A process keeps the conversation in memory as it was when it started.
    nonisolated static func processes(for session: String, in app: HostApp,
                                      registry: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/sessions")) -> [pid_t] {
        let files = (try? FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file -> pid_t? in
            guard file.pathExtension == "json", let pid = pid_t(file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  entry["sessionId"] as? String == session, HostApp.isAlive(pid),
                  HostApp.resolve(from: pid)?.bundlePath == app.bundlePath else { return nil }
            return pid
        }
    }

    /// Asks idle Claude Code processes to quit and waits (up to 5 seconds) for them to go. The chat
    /// is between turns, so nothing is lost; its app starts a new process for it on its own.
    private nonisolated static func end(_ pids: [pid_t]) {
        for pid in pids { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(5)
        while pids.contains(where: HostApp.isAlive), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
    }

    /// After a profile switched accounts, lists the chats it had under the earlier account under the
    /// new one, after asking. Each keeps its whole conversation; its app reads its list only when it
    /// starts, so it restarts if it's open.
    func bringOver(_ previous: PreviousChats) {
        guard let profile = previous.profile, !previous.files.isEmpty else { return }
        let chats = previous.files.count == 1 ? "1 chat" : "\(previous.files.count) chats"
        let running = UnreadWatcher.runningHosts().hosts[profile.path]
        var details = "Each keeps its whole conversation and continues on the account \(profile.name) is signed in to now. "
            + "Connectors, scheduled tasks and published artifacts stay with the old account. "
            + "Nothing is removed from the old account's list."
        if let running { details += " \(profile.name) restarts to show them." + busyNote(running) }
        guard confirm?("Bring \(chats) into \(profile.name)?", details,
                       running == nil ? "Bring Over" : "Bring Over and Restart") == true else { return }
        let mirror = self.mirror
        let files = previous.files
        let work = { [weak self] in
            let added = mirror.bringOver(files, into: profile)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if added < files.count {
                        self.report?("Brought over \(added) of \(files.count) chats",
                                     "The rest couldn't be read or written. Try again from the settings menu.")
                    }
                    self.sync()
                }
            }
        }
        if let running {
            restart(profile, running: running, confirmed: true, whileQuit: work, thenOpen: nil, agentID: nil)
        } else {
            queue.async(execute: work)
        }
    }

    /// Restarts a profile's app so it lists the chats copied in since it started.
    func showPending(in profile: ClaudeProfile) {
        guard let running = UnreadWatcher.runningHosts().hosts[profile.path] else {
            launch(profile, thenOpen: nil, agentID: nil)
            return
        }
        restart(profile, running: running, thenOpen: nil, agentID: nil)
    }

    /// Takes the chats Switchboard copied into a profile back out of its list, after asking. The app
    /// keeps its list in memory and writes chats back to it, so it's quit first and opened again after.
    func removeCopies(from profile: ClaudeProfile) {
        let count = copies[profile.path] ?? 0
        guard count > 0 else { return }
        let running = UnreadWatcher.runningHosts().hosts[profile.path]
        let chats = count == 1 ? "1 shared chat" : "\(count) shared chats"
        var details = "Only \(profile.name)'s list changes: the chats stay in the apps they came from, "
            + "and no conversation is deleted."
        if let running {
            details += " \(profile.name) restarts to do it." + busyNote(running)
        }
        guard confirm?("Remove \(chats) from \(profile.name)?", details,
                       running == nil ? "Remove" : "Remove and Restart") == true else { return }
        let mirror = self.mirror
        let others = profiles.filter { $0 != profile }
        let remove = { _ = mirror.removeCopies(from: profile, others: others) }
        if let running {
            restart(profile, running: running, confirmed: true, whileQuit: remove, thenOpen: nil, agentID: nil)
        } else {
            queue.async { [weak self] in
                remove()
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.sync() } }
            }
        }
    }

    /// " It has 2 chats in progress; …", or nothing when none are.
    private func busyNote(_ running: HostApp) -> String {
        let busy = store.agents.filter {
            $0.hostApp?.bundlePath == running.bundlePath && [.working, .needsYou].contains($0.state)
        }.count
        guard busy > 0 else { return "" }
        let chats = busy == 1 ? "1 chat that's" : "\(busy) chats that are"
        return " It has \(chats) in progress; restarting stops them, and you can pick them up again after."
    }

    /// Quits a profile's app, runs `whileQuit` (on the work queue) while it's closed, and opens it
    /// again. Unless `confirmed`, asks first when the app has chats in progress.
    private func restart(_ profile: ClaudeProfile, running: HostApp, confirmed: Bool = false,
                         whileQuit: (() -> Void)? = nil, thenOpen localID: String?, agentID: String?) {
        guard let app = NSRunningApplication(processIdentifier: running.pid), !app.isTerminated else {
            launch(profile, thenOpen: localID, agentID: agentID)
            return
        }
        let busy = busyNote(running)
        if !confirmed, !busy.isEmpty {
            guard confirm?("Restart \(profile.name)?", "\(profile.name) has to restart to show the chat." + busy,
                           "Restart \(profile.name)") == true else { return }
        }
        app.terminate()
        waitUntil(timeout: 20, { app.isTerminated }) { [weak self] quit in
            guard let self else { return }
            guard quit else {
                self.report?("\(profile.name) didn't quit",
                             "It may be showing a dialog. Quit it yourself, then try again.")
                return
            }
            guard let whileQuit else {
                self.launch(profile, thenOpen: localID, agentID: agentID)
                return
            }
            self.queue.async { [weak self] in
                whileQuit()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.launch(profile, thenOpen: localID, agentID: agentID) }
                }
            }
        }
    }

    /// Opens a profile's app the way its launcher does (with its data folder), then the chat.
    private func launch(_ profile: ClaudeProfile, thenOpen localID: String?, agentID: String?) {
        guard let bundle = appPath(for: profile) else {
            report?("Open \(profile.name) once first",
                    "Switchboard learns where \(profile.name) lives while it's open. Open it, then try again.")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        if !profile.isDefault { configuration.arguments = ["--user-data-dir=\(profile.dataDir.path)"] }
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: bundle), configuration: configuration) { app, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    guard let app else {
                        self.report?("Couldn't open \(profile.name)", error?.localizedDescription ?? "")
                        return
                    }
                    let host = HostApp(pid: app.processIdentifier, bundlePath: bundle, bundleID: "com.anthropic.claudefordesktop")
                    if let agentID { self.store.moveChat(agentID, to: host) }
                    if let localID { self.openWhenReady(localID, in: profile, host: host, app: app) }
                    self.sync()
                }
            }
        }
    }

    /// A freshly started app may miss a link that arrives before its window is up, so the link is
    /// sent again until the chat file shows it was focused (a few tries, a few seconds apart).
    private func openWhenReady(_ localID: String, in profile: ClaudeProfile, host: HostApp, app: NSRunningApplication,
                               attempt: Int = 0, since: Date = Date()) {
        let file = profile.chatFile(localID)
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 3 : 2.5)) { [weak self] in
            MainActor.assumeIsolated {
                guard !app.isTerminated else { return }
                host.open(chat: localID)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    guard attempt < 4, Self.focusTime(file).map({ $0 < since }) ?? true else { return }
                    self?.openWhenReady(localID, in: profile, host: host, app: app, attempt: attempt + 1, since: since)
                }
            }
        }
    }

    private nonisolated static func focusTime(_ file: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        return UnreadWatcher.focusTime(in: (try? handle.read(upToCount: 4096)) ?? Data())
    }

    /// Checks `condition` every quarter second on the main thread until it holds or time runs out.
    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool, then done: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func check() {
            if condition() { return done(true) }
            if Date() > deadline { return done(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { MainActor.assumeIsolated { check() } }
        }
        check()
    }
}

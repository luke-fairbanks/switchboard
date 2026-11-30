import AppKit
import ApplicationServices
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class InboxWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let ui = InboxUI()
    private let store: AgentStore
    private let handoff: Handoff
    private var keyMonitor: Any?

    init(store: AgentStore, handoff: Handoff, actions: InboxActions) {
        self.store = store
        self.handoff = handoff
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 660),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Switchboard"
        // Content runs under a transparent, toolbar-height title bar, like Mail or Notes.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "inbox")
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: InboxView(store: store, handoff: handoff, ui: ui, actions: actions))
        window.center()
        window.setFrameAutosaveName("SwitchboardInbox")
        window.delegate = self
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return event }
                return self.handle(event) ? nil : event
            }
        }
    }

    var isKey: Bool { window.isKeyWindow && NSApp.isActive }

    func showAll() {
        ui.tab = .all
        show()
    }

    func show(select id: String? = nil) {
        if let id {
            if store.agent(id)?.inInbox != true { ui.tab = .all } else if ui.tab == .chats { ui.tab = .inbox }
            store.selectedID = id
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Inbox shortcuts: J/K or arrows move, O or Return opens the chat, E clears, C continues a
    /// Claude chat in the other Claude profile (with more than one, use the button).
    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let typing = window.firstResponder is NSTextView  // the Chats search field has focus
        if ui.tab == .chats { return handleChats(event, typing: typing) }
        if typing { return false }
        let list = ui.tab == .inbox ? store.inbox : store.agents
        let selected = store.selected
        switch event.keyCode {
        case 125: store.moveSelection(1, in: list); return true   // down
        case 126: store.moveSelection(-1, in: list); return true  // up
        case 36: if let selected { store.open(selected.id) }; return true  // return
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "j": store.moveSelection(1, in: list)
        case "k": store.moveSelection(-1, in: list)
        case "e": if let selected { store.clear(selected.id) }
        case "o": if let selected { store.open(selected.id) }
        case "c":
            if let selected, case let targets = handoff.targets(for: selected), targets.count == 1 {
                handoff.continueChat(selected.id, in: targets[0])
            }
        default: return false
        }
        return true
    }

    /// The Chats tab: arrows and Return work while typing a search; J/K, O and C when not.
    private func handleChats(_ event: NSEvent, typing: Bool) -> Bool {
        let chats = ui.shownChats(handoff.chats, profiles: handoff.profiles)
        let index = ui.chatID.flatMap { id in chats.firstIndex { $0.id == id } }
        let selected = index.map { chats[$0] }
        func move(_ delta: Int) {
            guard !chats.isEmpty else { return }
            let next = index.map { $0 + delta } ?? (delta > 0 ? 0 : chats.count - 1)
            ui.chatID = chats[max(0, min(chats.count - 1, next))].id
        }
        switch event.keyCode {
        case 125: move(1); return true   // down
        case 126: move(-1); return true  // up
        case 36: if let selected { handoff.open(selected) }; return true  // return
        default: break
        }
        guard !typing else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "j": move(1)
        case "k": move(-1)
        case "o": if let selected { handoff.open(selected) }
        case "c":
            if let selected, case let targets = handoff.profiles.filter({ $0 != selected.profile }), targets.count == 1 {
                handoff.continueChat(selected, in: targets[0])
            }
        default: return false
        }
        return true
    }

    /// Opens the Inbox on the Chats tab: every chat in every Claude profile, to open or move.
    func showChats() {
        ui.tab = .chats
        show()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = AgentStore()
    private lazy var handoff = Handoff(store: store)
    private let server = HookServer()
    private let notifier = Notifier()
    private let phone = PhoneLink()
    private lazy var notes = NotesWindowController()
    private var inbox: InboxWindowController!
    private var toolbar: EdgeToolbarController!
    private var hotkey: HotkeyMonitor!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        HookInstaller.writeScript()

        let actions = InboxActions(connectHooks: { [weak self] in self?.connectHooks() },
                                   menu: { [weak self] in self?.showMenu() },
                                   openStrip: { [weak self] in self?.toolbar.toggleKeyboard() })
        inbox = InboxWindowController(store: store, handoff: handoff, actions: actions)
        toolbar = EdgeToolbarController(store: store, handoff: handoff,
                                        onSelect: { [weak self] id in self?.select(id) },
                                        menu: { [weak self] in self?.settingsMenu() ?? NSMenu() },
                                        openAll: { [weak self] in self?.inbox.showAll() })
        if !UserDefaults.standard.bool(forKey: "toolbarHidden") { toolbar.show() }

        notifier.onOpen = { [weak self] id in self?.select(id) }
        notifier.shouldSuppress = { [weak self] in self?.inbox.isKey ?? false }
        notifier.onPost = { [weak self] title, body, agent in self?.phone.alert(title, body, agent: agent.id) }
        notifier.setup()
        store.onAttention = { [weak self] agent in self?.notifier.post(agent) }
        store.onSnoozeEnded = { [weak self] agent in
            self?.notifier.postSnoozeEnded(agent)
            self?.toolbar.nudge()
        }
        store.onStillWaiting = { [weak self] agent in
            self?.notifier.postStillWaiting(agent)
            self?.toolbar.nudge()
        }

        server.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.store.ingest(event) }
        }
        server.stateJSON = { [weak self] in
            MainActor.assumeIsolated { self?.store.stateJSON(alerts: self?.phone.json ?? []) ?? Data() }
        }
        server.onAction = { [weak self] args in
            MainActor.assumeIsolated { self?.store.perform(args) ?? false }
        }
        store.noteDebug = { [weak self] in self?.toolbar.debugNoteState ?? [:] }
        server.onDebug = { [weak self] action, args in
            MainActor.assumeIsolated { self?.debugAction(action, args) ?? false }
        }
        do {
            try server.start()
        } catch {
            NSLog("Switchboard: couldn't listen on port \(HookServer.defaultPort): \(error)")
        }

        // Double-tap ⌥ (or ⌃⌥Space) opens the strip for the keyboard.
        hotkey = HotkeyMonitor { [weak self] in self?.toolbar.toggleKeyboard() }
        hotkey.onNewNote = { [weak self] in self?.notes.show(newNote: true) }
        toolbar.openNotes = { [weak self] in self?.notes.show() }
        hotkey.start()

        store.start()
        phone.start()

        handoff.report = { [weak self] title, text in self?.report(text, title: title) }
        handoff.confirm = { [weak self] message, text, button in self?.confirm(message, text, button: button) ?? false }
        handoff.start()

        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            inbox.show()
        }
    }

    private func debugAction(_ action: String, _ args: [String: Any]) -> Bool {
        let id = args["agent"] as? String
        switch action {
        case "clear":
            guard let id else { return false }
            store.clear(id)
        case "inbox":
            inbox.show(select: id)
        case "open":
            guard let id else { return false }
            store.open(id)
        case "lookup":
            guard let id else { return false }
            store.debugLookup(id)
        case "age":
            guard let id else { return false }
            store.debugAge(id, by: args["seconds"] as? Double ?? 600)
        case "keyboard":
            toolbar.toggleKeyboard()
        case "notes":
            notes.show()
            if let look = args["appearance"] as? String {
                notes.window.appearance = look == "system" ? nil : NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
            if let note = args["select"] as? String { notes.ui.open(note, in: notes.store) }
        case "snooze":
            guard let id else { return false }
            store.snooze(id, until: Date().addingTimeInterval((args["seconds"] as? Double) ?? 3600))
        case "expand":
            toolbar.setForceExpanded(args["on"] as? Bool ?? true)
        case "drag":
            toolbar.debugDrag(by: CGFloat(args["dy"] as? Double ?? 0))
        case "mouse":
            toolbar.debugMouse(dy: CGFloat(args["dy"] as? Double ?? 0))
        case "note":
            guard let id else { return false }
            store.setNote(id, args["text"] as? String ?? "")
        case "editnote":
            guard let id else { return false }
            toolbar.debugEditNote(id)
        case "type":
            // Posts key presses to Switchboard's own event queue; they go to its key window.
            guard let window = NSApp.keyWindow else { return false }
            func key(_ characters: String, _ code: UInt16) {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
            }
            for ch in (args["text"] as? String ?? "") { key(String(ch), 0) }
            for code in (args["keys"] as? [Int] ?? []) { key("", UInt16(code)) }
            if let finish = args["finish"] as? String { finish == "return" ? key("\r", 36) : key("\u{1b}", 53) }
        case "handoff":
            guard let id, let agent = store.agent(id),
                  let target = handoff.targets(for: agent).first(where: { $0.name == args["to"] as? String }) else { return false }
            handoff.continueChat(id, in: target)
        case "mirror":
            handoff.sync()
        case "menu":
            DispatchQueue.main.async { self.showMenu() }
        case "menuclose":
            openMenu?.cancelTracking()
        default:
            return false
        }
        return true
    }

    /// Takes you to the chat in the app it runs in; agents without a known app open in the Inbox.
    private func select(_ id: String) {
        let agent = store.agent(id)
        if let agent, agent.hostApp != nil {
            if !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: "askedAccessibilityForSwitching") {
                // Needed to press the app's Dock icon, which is what takes you to the right desktop.
                UserDefaults.standard.set(true, forKey: "askedAccessibilityForSwitching")
                hotkey.requestAccessibility()
            }
            store.open(id)
            if agent.state == .done { store.clear(id) }
        } else {
            inbox.show(select: id)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        inbox.show()
        return true
    }

    // MARK: Settings menu
    // There's no menu-bar icon: this menu opens from the ⋯ on the open edge strip,
    // a right-click on the strip, and the ⋯ in the Inbox.

    private var openMenu: NSMenu?

    func showMenu() {
        let menu = settingsMenu()
        openMenu = menu
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        openMenu = nil
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let finished = store.agents.filter { $0.state == .done }.count
        if finished > 0 {
            menu.addItem(item(finished == 1 ? "Mark finished as seen" : "Mark all \(finished) finished as seen",
                              #selector(clearFinished), key: ""))
            menu.addItem(.separator())
        }
        if handoff.profiles.count > 1 {
            for target in handoff.profiles { menu.addItem(continueMenu(in: target)) }
            menu.addItem(.separator())
        }
        if !handoff.previous.isEmpty {
            for previous in handoff.previous { menu.addItem(bringOverItem(previous)) }
            menu.addItem(.separator())
        }
        menu.addItem(item("Open Inbox", #selector(openInbox), key: ""))
        menu.addItem(item("Notes  (⌃⌥N for a new one)", #selector(openNotes), key: ""))
        menu.addItem(item("Open strip  (double-tap ⌥ or ⌃⌥Space)", #selector(openStrip), key: ""))
        menu.addItem(.separator())
        let toolbarItem = item("Show edge toolbar", #selector(toggleToolbar), key: "")
        toolbarItem.state = toolbar.isVisible ? .on : .off
        toolbarItem.toolTip = "Hidden? Open Switchboard again to bring up the Inbox, then turn this back on."
        menu.addItem(toolbarItem)
        let sideItem = item("Prefer left edge", #selector(toggleSide), key: "")
        sideItem.state = toolbar.onLeft ? .on : .off
        menu.addItem(sideItem)
        if !hotkey.accessibilityTrusted {
            menu.addItem(item("Enable double-tap ⌥ (Accessibility)…", #selector(enableAccessibility), key: ""))
        }
        menu.addItem(.separator())
        let notifyAsk = item("Notify when an agent needs you", #selector(toggleNotifyNeedsYou), key: "")
        notifyAsk.state = Notifier.notifyNeedsYou ? .on : .off
        menu.addItem(notifyAsk)
        let notifyDone = item("Notify when an agent finishes", #selector(toggleNotifyDone), key: "")
        notifyDone.state = Notifier.notifyDone ? .on : .off
        menu.addItem(notifyDone)
        menu.addItem(remindMenu())
        let unseen = item("Show Claude chats you haven't opened", #selector(toggleUnseen), key: "")
        unseen.state = AgentStore.showUnseen ? .on : .off
        unseen.toolTip = "Finished Claude chats from the last day that you haven't opened, even ones Switchboard "
            + "didn't hear about (it wasn't running). They leave once you open them in Claude."
        menu.addItem(unseen)
        if phone.isInstalled {
            let mirror = item("Mirror to the Switchboard iPhone app", #selector(togglePhone), key: "")
            mirror.state = PhoneLink.enabled ? .on : .off
            mirror.toolTip = "Copies the strip to your private iCloud database so the iPhone app can show it, "
                + "and sends its notifications to your phone while you're away from this Mac."
            menu.addItem(mirror)
        }
        let login = item("Open at login", #selector(toggleOpenAtLogin), key: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if handoff.profiles.count > 1 {
            menu.addItem(.separator())
            let mirror = item("Share chats between Claude profiles", #selector(toggleMirror), key: "")
            mirror.state = Handoff.mirrorEnabled ? .on : .off
            mirror.toolTip = "Lists every Claude profile's Code chats in the others too, so any chat can continue "
                + "on either account. An app shows chats added this way the next time it starts. "
                + "Without it, Continue in… still moves one chat at a time."
            menu.addItem(mirror)
            for profile in handoff.profiles {
                guard let count = handoff.pending[profile.path] else { continue }
                let title = "Show \(count) new chat\(count == 1 ? "" : "s") in \(profile.name) (restarts it)"
                menu.addItem(ClosureMenuItem(title: title) { [weak self] in
                    MainActor.assumeIsolated { self?.handoff.showPending(in: profile) }
                })
            }
            for profile in handoff.profiles {
                guard let count = handoff.copies[profile.path] else { continue }
                let title = "Remove \(count) shared chat\(count == 1 ? "" : "s") from \(profile.name)…"
                let remove = ClosureMenuItem(title: title) { [weak self] in
                    MainActor.assumeIsolated { self?.handoff.removeCopies(from: profile) }
                }
                remove.toolTip = "Takes the chats Switchboard copied in back out of \(profile.name)'s list. "
                    + "They stay in the app they came from; no conversation is deleted."
                menu.addItem(remove)
            }
        }
        menu.addItem(.separator())
        let hooks = store.hooksInstalled
        menu.addItem(item(hooks.claude ? "Reconnect agent hooks" : "Connect Claude Code & Codex hooks…", #selector(connectHooksAction), key: ""))
        if hooks.claude || hooks.codex {
            menu.addItem(item("Remove agent hooks", #selector(removeHooksAction), key: ""))
        }
        menu.addItem(.separator())
        menu.addItem(item("Quit Switchboard", #selector(NSApplication.terminate(_:)), key: "", target: NSApp))
        return menu
    }

    /// "Continue a chat in Claude Micro ▸": the latest chats from the other profiles, quiet ones
    /// included, each moved and opened there in one click; the rest are in the Inbox's Chats tab.
    private func continueMenu(in target: ClaudeProfile) -> NSMenuItem {
        let parent = NSMenuItem(title: "Continue a chat in \(target.name)", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        var seen = Set<String>()
        let latest = handoff.chats.filter { $0.profile != target && seen.insert($0.localID).inserted }.prefix(12)
        for chat in latest {
            let choice = ClosureMenuItem(title: chat.title) { [weak self] in
                MainActor.assumeIsolated { self?.handoff.continueChat(chat, in: target) }
            }
            let detail = "\(chat.folder) · \(shortAgo(chat.lastActivity)) · from \(chat.profile.name)"
            if #available(macOS 14.4, *) { choice.subtitle = detail } else { choice.toolTip = detail }
            submenu.addItem(choice)
        }
        if latest.isEmpty {
            let none = NSMenuItem(title: "No chats yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            submenu.addItem(none)
        }
        submenu.addItem(.separator())
        submenu.addItem(item("All chats…", #selector(openChats), key: ""))
        parent.submenu = submenu
        return parent
    }

    /// "Bring 98 chats from your previous account into Claude Micro…", once a profile switched
    /// accounts. Until the new account has a chat list, it says how to start one.
    private func bringOverItem(_ previous: PreviousChats) -> NSMenuItem {
        let chats = previous.files.count == 1 ? "1 chat" : "\(previous.files.count) chats"
        guard previous.profile != nil else {
            let waiting = NSMenuItem(title: "Start a Code chat in \(previous.name) to bring over \(chats) from its previous account",
                                     action: nil, keyEquivalent: "")
            waiting.isEnabled = false
            return waiting
        }
        let bring = ClosureMenuItem(title: "Bring \(chats) from the previous account into \(previous.name)…") { [weak self] in
            MainActor.assumeIsolated { self?.handoff.bringOver(previous) }
        }
        bring.toolTip = "\(previous.name) is signed in to a different account than before, and its app lists only "
            + "the signed-in account's chats. This lists the earlier ones too, with their whole conversations."
        return bring
    }

    /// How long an agent can wait on you before you're reminded (then every half hour).
    private func remindMenu() -> NSMenuItem {
        let current = AgentStore.remindAfter
        let parent = NSMenuItem(title: "Remind me when an agent waits", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for (title, minutes) in [("After 5 minutes", 5), ("After 10 minutes", 10), ("After 30 minutes", 30), ("Never", 0)] {
            let choice = ClosureMenuItem(title: title) { AgentStore.remindAfter = minutes }
            choice.state = current == minutes ? .on : .off
            submenu.addItem(choice)
        }
        parent.submenu = submenu
        return parent
    }

    private func item(_ title: String, _ action: Selector, key: String, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        return item
    }

    @objc private func openInbox() { inbox.show() }
    @objc private func openNotes() { notes.show() }
    @objc private func openChats() { inbox.showChats() }
    @objc private func clearFinished() { store.clearAllFinished() }
    @objc private func openStrip() { toolbar.toggleKeyboard() }
    @objc private func toggleSide() { toolbar.toggleSide() }
    @objc private func enableAccessibility() { hotkey.requestAccessibility() }
    @objc private func connectHooksAction() { connectHooks() }
    @objc private func removeHooksAction() { removeHooks() }

    @objc private func toggleMirror() {
        Handoff.mirrorEnabled.toggle()
        if Handoff.mirrorEnabled { handoff.sync() }
    }

    @objc private func toggleNotifyNeedsYou() { Notifier.notifyNeedsYou.toggle() }
    @objc private func togglePhone() { phone.setEnabled(!PhoneLink.enabled) }
    @objc private func toggleUnseen() { AgentStore.showUnseen.toggle() }
    @objc private func toggleNotifyDone() { Notifier.notifyDone.toggle() }

    @objc private func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            report("macOS didn't allow it: \(error.localizedDescription)", title: "Couldn't change Open at login")
        }
    }

    @objc private func toggleToolbar() {
        toolbar.isVisible ? toolbar.hide() : toolbar.show()
    }

    private func connectHooks() {
        let alert = NSAlert()
        alert.messageText = "Connect Claude Code and Codex?"
        alert.informativeText = """
        Switchboard will add a small hook to ~/.claude/settings.json and ~/.codex/hooks.json. \
        It sends each agent event (questions, permission prompts, finished turns) to this app on 127.0.0.1 only. \
        A backup of each file is saved next to it.
        """
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        report(store.installHooks(), title: "Hooks connected")
    }

    private func removeHooks() {
        report(store.removeHooks(), title: "Hooks removed")
    }

    private func report(_ text: String, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func confirm(_ message: String, _ text: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Accessory apps have no visible menu bar, but text fields still need ⌘C/⌘V/⌘A/⌘Z.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit Switchboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        edit.addItem(.separator())
        // Find in the open note (the Notes editor's find bar).
        let find = NSMenuItem(title: "Find…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        edit.addItem(find)
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }
}

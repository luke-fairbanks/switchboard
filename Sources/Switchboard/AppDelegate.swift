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
    private let onTalk: () -> Void
    private var keyMonitor: Any?

    init(store: AgentStore, actions: InboxActions) {
        self.store = store
        self.onTalk = actions.talk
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
        window.contentView = NSHostingView(rootView: InboxView(store: store, ui: ui, actions: actions))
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
            if store.agent(id)?.inInbox != true { ui.tab = .all }
            store.selectedID = id
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Inbox shortcuts. Letters only act when the reply field isn't being edited.
    private func handle(_ event: NSEvent) -> Bool {
        if event.keyCode == 53, let undone = store.undo() {
            if case .text(let text) = undone.payload { ui.replyText = text }
            return true
        }
        let editing = (window.firstResponder as? NSTextView)?.isFieldEditor == true
        if editing {
            if event.keyCode == 53 { window.makeFirstResponder(nil); return true }
            return false
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let list = ui.tab == .inbox ? store.inbox : store.agents
        let selected = store.selected

        switch event.keyCode {
        case 125: store.moveSelection(1, in: list); return true   // down
        case 126: store.moveSelection(-1, in: list); return true  // up
        case 36:  ui.focusReply += 1; return true                 // return
        default: break
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "j": store.moveSelection(1, in: list)
        case "k": store.moveSelection(-1, in: list)
        case "e": if let selected { store.clear(selected.id) }
        case "r": ui.focusReply += 1
        case "o": if let selected { store.open(selected.id) }
        case "t": onTalk()
        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
            guard let selected, let number = Int(key),
                  let option = selected.question?.options.first(where: { $0.number == number }) else { return false }
            store.answer(selected.id, option: option)
        default:
            return false
        }
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = AgentStore()
    private let server = HookServer()
    private let notifier = Notifier()
    private var inbox: InboxWindowController!
    private var toolbar: EdgeToolbarController!
    private var router: RouterController!
    private var hotkey: HotkeyMonitor!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        HookInstaller.writeScript()

        router = RouterController(store: store)
        let actions = InboxActions(talk: { [weak self] in self?.router.toggle() },
                                   connectHooks: { [weak self] in self?.connectHooks() },
                                   menu: { [weak self] in self?.showMenu() })
        inbox = InboxWindowController(store: store, actions: actions)
        toolbar = EdgeToolbarController(store: store,
                                        onSelect: { [weak self] id in self?.select(id) },
                                        menu: { [weak self] in self?.settingsMenu() ?? NSMenu() },
                                        openAll: { [weak self] in self?.inbox.showAll() })
        if !UserDefaults.standard.bool(forKey: "toolbarHidden") { toolbar.show() }

        notifier.onOpen = { [weak self] id in self?.select(id) }
        notifier.shouldSuppress = { [weak self] in self?.inbox.isKey ?? false }
        notifier.setup()
        store.onAttention = { [weak self] agent in self?.notifier.post(agent) }

        server.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.store.ingest(event) }
        }
        server.stateJSON = { [weak self] in
            MainActor.assumeIsolated { self?.store.stateJSON() ?? Data() }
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

        hotkey = HotkeyMonitor { [weak self] in self?.router.toggle() }
        hotkey.start()

        store.start()

        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            inbox.show()
        }
    }

    private func debugAction(_ action: String, _ args: [String: Any]) -> Bool {
        let id = args["agent"] as? String
        switch action {
        case "answer":
            guard let id, let n = args["option"] as? Int,
                  let option = store.agent(id)?.question?.options.first(where: { $0.number == n }) else { return false }
            store.answer(id, option: option)
        case "reply":
            guard let id, let text = args["text"] as? String else { return false }
            store.reply(id, text: text)
        case "start":
            guard let cwd = args["cwd"] as? String, let prompt = args["prompt"] as? String,
                  let kind = AgentKind(rawValue: args["kind"] as? String ?? "claude") else { return false }
            store.startAgent(kind: kind, cwd: cwd, prompt: prompt)
        case "undo":
            return store.undo() != nil
        case "clear":
            guard let id else { return false }
            store.clear(id)
        case "inbox":
            inbox.show(select: id)
        case "open":
            guard let id else { return false }
            store.open(id)
        case "talk":
            router.toggle()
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
            if let finish = args["finish"] as? String { finish == "return" ? key("\r", 36) : key("\u{1b}", 53) }
        case "menu":
            DispatchQueue.main.async { self.showMenu() }
        case "menuclose":
            openMenu?.cancelTracking()
        default:
            return false
        }
        return true
    }

    /// Agents you can answer from here open in the Inbox; the rest open in the app they run in.
    private func select(_ id: String) {
        let agent = store.agent(id)
        if let agent, !agent.canReply, agent.hostApp != nil {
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
        menu.addItem(item("Open Inbox", #selector(openInbox), key: ""))
        menu.addItem(item("Talk…  (double-tap ⌥ or ⌃⌥Space)", #selector(openTalk), key: ""))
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
        let login = item("Open at login", #selector(toggleOpenAtLogin), key: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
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

    private func item(_ title: String, _ action: Selector, key: String, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        return item
    }

    @objc private func openInbox() { inbox.show() }
    @objc private func clearFinished() { store.clearAllFinished() }
    @objc private func openTalk() { router.toggle() }
    @objc private func toggleSide() { toolbar.toggleSide() }
    @objc private func enableAccessibility() { hotkey.requestAccessibility() }
    @objc private func connectHooksAction() { connectHooks() }
    @objc private func removeHooksAction() { removeHooks() }

    @objc private func toggleNotifyNeedsYou() { Notifier.notifyNeedsYou.toggle() }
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

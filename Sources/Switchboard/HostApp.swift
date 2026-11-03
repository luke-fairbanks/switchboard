import AppKit
import ApplicationServices
import Carbon
import Darwin

/// The app an agent runs inside: a desktop app like Claude or Codex, or a terminal like Terminal or Ghostty.
/// Two copies of the same app (say, two Claude profiles) share a bundle ID, so they are told apart by
/// where the bundle lives and brought forward by process ID.
struct HostApp: Equatable, Codable {
    let pid: pid_t
    let bundlePath: String
    var bundleID: String? = nil

    /// "Claude micro.app" → "Claude Micro". Later words are capitalised; the first is left alone ("iTerm").
    /// The Codex desktop app ships as ChatGPT.app, so it's named by its bundle id instead.
    var name: String {
        if isCodexDesktop { return "Codex" }
        let base = ((bundlePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let words = base.split(separator: " ").enumerated().map { i, word in
            i == 0 ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }
        return words.joined(separator: " ")
    }

    /// The running copy this refers to: by process id, or by bundle location if it restarted.
    private var running: NSRunningApplication? {
        NSRunningApplication(processIdentifier: pid).flatMap { $0.isTerminated ? nil : $0 }
            ?? NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == bundlePath }
    }

    var isClaudeDesktop: Bool { (bundleID ?? running?.bundleIdentifier) == "com.anthropic.claudefordesktop" }
    var isCodexDesktop: Bool { (bundleID ?? running?.bundleIdentifier) == "com.openai.codex" }

    /// Opens a Codex thread by its id (the session id hooks report), then brings Codex forward.
    @MainActor
    @discardableResult
    func open(codexThread id: String?) -> Bool {
        if let id, let url = URL(string: "codex://threads/\(id)") { NSWorkspace.shared.open(url) }
        return activate()
    }

    /// Opens a specific chat in this exact copy of the Claude app (`chat` is its "local_…" id),
    /// then brings the app forward on its desktop. Without a chat id it just brings the app forward.
    @MainActor
    @discardableResult
    func open(chat localID: String?) -> Bool {
        if let localID, isClaudeDesktop, let url = URL(string: "claude://claude.ai/epitaxy/\(localID)") {
            let pid = running?.processIdentifier ?? self.pid
            DispatchQueue.global(qos: .userInitiated).async { Self.sendOpenURL(url, to: pid) }
        }
        return activate()
    }

    /// Both Claude copies answer claude:// links, so `open` would pick one at random; instead the link
    /// goes to one process by id as a "get URL" Apple Event. macOS asks once for permission to let
    /// Switchboard control Claude; until then (or if declined) the click just brings the app forward.
    private static func sendOpenURL(_ url: URL, to pid: pid_t) {
        let getURL: FourCharCode = 0x4755_524C  // 'GURL', class and id of the "open this URL" event
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let address = target.aeDesc,
              AEDeterminePermissionToAutomateTarget(address, getURL, getURL, true) == noErr else { return }
        let event = NSAppleEventDescriptor(eventClass: getURL, eventID: getURL, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: url.absoluteString), forKeyword: AEKeyword(keyDirectObject))
        _ = try? event.sendEvent(options: [.noReply], timeout: 3)
    }

    /// Brings this exact app instance to the front, on whichever desktop its window is.
    @MainActor
    func activate() -> Bool {
        // A Dock click is the one thing that reliably switches to the desktop holding the app's
        // window; plain activation leaves you where you are. Pressing the icon needs Accessibility.
        pressDockIcon() || activateByPID()
    }

    /// Chooses an item from this app's menu bar, e.g. View → Reload, without bringing it forward.
    /// The item is found by title, or by its ⌘ key when the menus are in another language.
    /// Needs Accessibility; false when that's missing or the item isn't there.
    @MainActor
    func chooseMenuItem(_ menuTitle: String, _ itemTitle: String, commandKey: String) -> Bool {
        guard AXIsProcessTrusted(), let app = running else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar: AXUIElement = Dock.attribute(element, kAXMenuBarAttribute) else { return false }
        func press(_ item: AXUIElement) -> Bool { AXUIElementPerformAction(item, kAXPressAction as CFString) == .success }
        var byKey: AXUIElement?
        for barItem in (Dock.attribute(bar, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
            let inMenu = (Dock.attribute(barItem, kAXTitleAttribute) as String?) == menuTitle
            let menus: [AXUIElement] = Dock.attribute(barItem, kAXChildrenAttribute) ?? []
            for item in menus.flatMap({ (Dock.attribute($0, kAXChildrenAttribute) as [AXUIElement]?) ?? [] }) {
                if inMenu, (Dock.attribute(item, kAXTitleAttribute) as String?) == itemTitle { return press(item) }
                if byKey == nil, (Dock.attribute(item, kAXMenuItemCmdCharAttribute) as String?) == commandKey,
                   (Dock.attribute(item, kAXMenuItemCmdModifiersAttribute) as Int?) == 0 {
                    byKey = item  // ⌘ alone
                }
            }
        }
        return byKey.map(press) ?? false
    }

    /// Presses the Dock icon whose app bundle is this exact copy, the same as clicking it.
    @MainActor
    private func pressDockIcon() -> Bool {
        guard AXIsProcessTrusted(), let item = Dock.item(forBundlePath: bundlePath) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    @MainActor
    private func activateByPID() -> Bool {
        guard let app = running else { return false }
        // Never activate Switchboard itself here: after a real click on the strip macOS grants that
        // request a moment later, and it would land on top of the app we just brought forward.
        NSApp.yieldActivation(to: app)  // only matters when Switchboard is already active (the Inbox)
        let requested = app.activate(from: .current, options: [.activateAllWindows])
        // If Switchboard still ends up in front, hand focus back to the target.
        for delay in [0.15, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !app.isActive, !app.isTerminated else { return }
                if NSApp.isActive { NSApp.yieldActivation(to: app) }
                _ = app.activate(from: .current, options: [.activateAllWindows])
            }
        }
        return requested
    }

    /// Walks up from `pid` and returns the outermost app bundle among its ancestors.
    static func resolve(from pid: pid_t) -> HostApp? {
        var found: HostApp?
        var current: pid_t? = pid
        var depth = 0
        while let p = current, depth < 32 {
            if let path = executablePath(p), let bundle = outerBundle(of: path) {
                found = HostApp(pid: p, bundlePath: bundle, bundleID: Bundle(path: bundle)?.bundleIdentifier)
            }
            current = parent(of: p)
            depth += 1
        }
        return found
    }

    /// The agent process behind a hook: the first ancestor that isn't a shell. Each Claude
    /// desktop chat runs its own Claude Code process, so when it exits the chat is gone.
    static func agentProcess(from pid: pid_t) -> pid_t? {
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env"]
        var current: pid_t? = pid
        var depth = 0
        while let p = current, depth < 8 {
            guard let path = executablePath(p) else { return nil }
            if !shells.contains((path as NSString).lastPathComponent) { return p }
            current = parent(of: p)
            depth += 1
        }
        return nil
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// "/Applications/Claude.app/Contents/Frameworks/Helper.app/…" → "/Applications/Claude.app".
    /// Agent binaries that happen to ship as bundles (Claude Code's own claude.app) don't count.
    private static func outerBundle(of path: String) -> String? {
        guard !path.contains("/claude-code/"), let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let ppid = pid_t(info.pbi_ppid)
        return ppid > 1 ? ppid : nil
    }
}

/// Reads the Dock's icons through the Accessibility API.
enum Dock {
    struct Item {
        let element: AXUIElement
        let title: String
        let path: String?
    }

    static func items() -> [Item] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        let lists = (attribute(app, kAXChildrenAttribute) as [AXUIElement]?) ?? []
        return lists.flatMap { list -> [Item] in
            let children = (attribute(list, kAXChildrenAttribute) as [AXUIElement]?) ?? []
            return children.map { element in
                let url: URL? = attribute(element, kAXURLAttribute)
                return Item(element: element, title: attribute(element, kAXTitleAttribute) ?? "",
                            path: url.map { normalized($0.path) })
            }
        }
    }

    static func item(forBundlePath path: String) -> AXUIElement? {
        let wanted = normalized(path)
        return items().first { $0.path == wanted }?.element
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}

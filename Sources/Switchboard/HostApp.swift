import AppKit
import ApplicationServices
import Darwin

/// The app an agent runs inside: a desktop app like Claude or Codex, or a terminal like Terminal or Ghostty.
/// Two copies of the same app (say, two Claude profiles) share a bundle ID, so they are told apart by
/// where the bundle lives and brought forward by process ID.
struct HostApp: Equatable, Codable {
    let pid: pid_t
    let bundlePath: String

    /// "Claude micro.app" → "Claude Micro". Later words are capitalised; the first is left alone ("iTerm").
    var name: String {
        let base = ((bundlePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let words = base.split(separator: " ").enumerated().map { i, word in
            i == 0 ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }
        return words.joined(separator: " ")
    }

    /// Brings this exact app instance to the front, on whichever desktop its window is.
    @MainActor
    func activate() -> Bool {
        // A Dock click is the one thing that reliably switches to the desktop holding the app's
        // window; plain activation leaves you where you are. Pressing the icon needs Accessibility.
        pressDockIcon() || activateByPID()
    }

    /// Presses the Dock icon whose app bundle is this exact copy, the same as clicking it.
    @MainActor
    private func pressDockIcon() -> Bool {
        guard AXIsProcessTrusted(), let item = Dock.item(forBundlePath: bundlePath) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    @MainActor
    private func activateByPID() -> Bool {
        let running = NSRunningApplication(processIdentifier: pid).flatMap { $0.isTerminated ? nil : $0 }
            ?? NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == bundlePath }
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
                found = HostApp(pid: p, bundlePath: bundle)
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

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}

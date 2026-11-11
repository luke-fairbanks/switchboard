import AppKit

/// Mirrors the strip to the Switchboard iPhone app. The iCloud side lives in Switchboard Bridge, a
/// helper inside this app: it reads `/state`, copies it to your private iCloud database, sends the
/// phone the notifications listed here (only while you're away from the Mac), and brings back what
/// you tap on the phone through `POST /action`. This side keeps those notifications and starts and
/// stops the helper.
@MainActor
final class PhoneLink {
    static let helperID = "com.lukefairbanks.switchboard.bridge"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "phoneLink") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "phoneLink") }
    }

    struct Alert {
        let id = UUID().uuidString
        let title: String
        let body: String
        let agent: String
        let at = Date()
    }

    /// The latest notifications, newest last. The helper remembers which it has sent.
    private(set) var alerts: [Alert] = []

    private var helperURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Switchboard Bridge.app") }
    var isInstalled: Bool { FileManager.default.fileExists(atPath: helperURL.path) }

    func alert(_ title: String, _ body: String, agent: String) {
        alerts.append(Alert(title: title, body: body, agent: agent))
        if alerts.count > 30 { alerts.removeFirst(alerts.count - 30) }
    }

    func start() {
        guard Self.enabled, isInstalled else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: helperURL, configuration: config) { _, error in
            if let error { NSLog("Switchboard: couldn't start the iPhone bridge: \(error.localizedDescription)") }
        }
    }

    func stop() {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.helperID).forEach { $0.terminate() }
    }

    func setEnabled(_ on: Bool) {
        Self.enabled = on
        on ? start() : stop()
    }

    var json: [[String: Any]] {
        alerts.map { ["id": $0.id, "title": $0.title, "body": $0.body, "agent": $0.agent,
                      "at": $0.at.timeIntervalSince1970] }
    }
}

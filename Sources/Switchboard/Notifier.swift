import AppKit
import UserNotifications

/// Posts a notification when an agent needs the user or finishes.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static var notifyNeedsYou: Bool {
        get { UserDefaults.standard.object(forKey: "notifyNeedsYou") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "notifyNeedsYou") }
    }
    static var notifyDone: Bool {
        get { UserDefaults.standard.object(forKey: "notifyDone") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "notifyDone") }
    }

    var onOpen: ((String) -> Void)?
    var shouldSuppress: () -> Bool = { false }
    private var enabled = false

    func setup() {
        // UNUserNotificationCenter needs a real app bundle; skip when running the bare binary.
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundlePath.hasSuffix(".app") else { return }
        enabled = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(_ agent: Agent) {
        guard enabled, !shouldSuppress() else { return }
        let content = UNMutableNotificationContent()
        let name = agent.hostApp.map { "\(agent.label) in \($0.name)" } ?? agent.label
        switch agent.state {
        case .needsYou:
            guard Self.notifyNeedsYou else { return }
            content.title = "\(name) needs you"
            content.body = agent.question?.text ?? agent.notice ?? "Waiting for your answer"
        case .done:
            guard Self.notifyDone else { return }
            content.title = "\(name) finished"
            content.body = agent.lastMessage.map { String(Agent.firstLine($0).prefix(180)) } ?? "Ready for review"
        default:
            return
        }
        content.sound = .default
        content.userInfo = ["agent": agent.id]
        content.threadIdentifier = agent.id
        let request = UNNotificationRequest(identifier: "\(agent.id)-\(agent.state.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// An agent has been waiting on you a while.
    func postStillWaiting(_ agent: Agent) {
        guard enabled, Self.notifyNeedsYou, !shouldSuppress() else { return }
        let content = UNMutableNotificationContent()
        let name = agent.hostApp.map { "\(agent.label) in \($0.name)" } ?? agent.label
        content.title = "\(name) is still waiting"
        let waited = Self.duration(Date().timeIntervalSince(agent.lastChange))
        content.body = "\(waited): " + (agent.question?.text ?? agent.notice ?? "Waiting for your answer")
        content.sound = .default
        content.userInfo = ["agent": agent.id]
        content.threadIdentifier = agent.id
        // Replaces the first "needs you" notification instead of piling up.
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "\(agent.id)-needsYou", content: content, trigger: nil))
    }

    /// "12 minutes", "1 hour 5 minutes".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds) / 60)
        let (h, m) = (minutes / 60, minutes % 60)
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if h == 0 { return unit(m, "minute") }
        return m == 0 ? unit(h, "hour") : unit(h, "hour") + " " + unit(m, "minute")
    }

    /// A snoozed chat is back.
    func postSnoozeEnded(_ agent: Agent) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(agent.label) is back"
        content.body = agent.note ?? "You snoozed this chat. It's on the strip again."
        content.sound = .default
        content.userInfo = ["agent": agent.id]
        content.threadIdentifier = agent.id
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "\(agent.id)-snooze-\(Date().timeIntervalSince1970)", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["agent"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated { if let id { self.onOpen?(id) } }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

import CloudKit
import SwiftUI
import UserNotifications

@main
struct SwitchboardPhoneApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var push
    @StateObject private var cloud = CloudStore()
    @ObservedObject private var live = LiveActivityController.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            AgentListView()
                .environmentObject(cloud)
                .environmentObject(live)
                .tint(Theme.accent)
                // Links from the Live Activity: switchboard://agent/<id>, or switchboard://list.
                .onOpenURL { url in
                    guard url.host == "agent" else { return }
                    cloud.openAgent = String(url.path.dropFirst())
                }
                .task {
                    push.cloud = cloud
                    await cloud.subscribe()
                }
        }
        .onChange(of: phase) { _, phase in cloud.setActive(phase == .active) }
    }
}

/// Asks for notifications, registers for the pushes iCloud sends when the Mac saves an alert, and
/// opens the chat a tapped notification is about.
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var cloud: CloudStore?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Sample data (-demo) is for screenshots; it doesn't ask.
        if !ProcessInfo.processInfo.arguments.contains("-demo") {
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in
                DispatchQueue.main.async { application.registerForRemoteNotifications() }
            }
        }
        MainActor.assumeIsolated { LiveActivityController.shared.begin() }
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let agent = (CKNotification(fromRemoteNotificationDictionary: info) as? CKQueryNotification)?
            .recordFields?["agent"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let agent, !agent.isEmpty { self.cloud?.openAgent = agent }
            }
        }
        completionHandler()
    }
}

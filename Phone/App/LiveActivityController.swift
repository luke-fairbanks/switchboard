import ActivityKit
import CloudKit
import SwiftUI

/// Runs the Live Activity. While the app is open it starts one and keeps it current; the rest of
/// the time Switchboard Bridge updates it through Apple's push service, using the push tokens this
/// hands it through iCloud. iOS ends a Live Activity after 8 hours at most; the start token lets
/// the Mac begin a new one then.
@MainActor
final class LiveActivityController: ObservableObject {
    static let shared = LiveActivityController()

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "liveActivity") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "liveActivity") }
    }

    @Published private(set) var isOn = LiveActivityController.enabled

    private let db = CKContainer(identifier: Wire.container).privateCloudDatabase
    private var device = PhoneDevice()
    private var watched: Set<String> = []
    /// Which activity the token in `device` belongs to.
    private var tokenOwner: String?
    private var shown: ActivityState?
    private var saveTask: Task<Void, Never>?
    private var begun = false

    /// Called at launch, including when iOS launches the app in the background because the Mac
    /// started an activity: picks up tokens for that one and for activities started later.
    func begin() {
        guard !begun else { return }
        begun = true
        device.liveActivity = Self.enabled
        Task {
            for await token in Activity<AgentsActivityAttributes>.pushToStartTokenUpdates {
                device.startToken = Self.hex(token)
                save()
            }
        }
        Task {
            for await activity in Activity<AgentsActivityAttributes>.activityUpdates { watch(activity) }
        }
        Activity<AgentsActivityAttributes>.activities.forEach(watch)
        save()
    }

    /// While the app is open: start an activity if there's none, and keep it current.
    func show(_ snapshot: PhoneSnapshot, macAwake: Bool) {
        guard Self.enabled, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = ActivityState(snapshot: snapshot, macAwake: macAwake)
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60))
        if let activity = Activity<AgentsActivityAttributes>.activities.first(where: { $0.activityState == .active }) {
            guard state.timeless != shown?.timeless else { return }
            shown = state
            Task { await activity.update(content) }
        } else {
            do {
                let activity = try Activity.request(attributes: AgentsActivityAttributes(mac: snapshot.mac),
                                                    content: content, pushType: .token)
                shown = state
                watch(activity)
            } catch {
                print("Switchboard: couldn't start the Live Activity: \(error)")
            }
        }
    }

    func setEnabled(_ on: Bool) {
        Self.enabled = on
        isOn = on
        device.liveActivity = on
        if !on {
            device.activityToken = nil
            tokenOwner = nil
            shown = nil
            Task {
                for activity in Activity<AgentsActivityAttributes>.activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        save()
    }

    private func watch(_ activity: Activity<AgentsActivityAttributes>) {
        guard watched.insert(activity.id).inserted else { return }
        let started = Date()
        Task {
            for await token in activity.pushTokenUpdates {
                device.activityToken = Self.hex(token)
                device.activityStarted = started
                tokenOwner = activity.id
                save()
            }
        }
        Task {
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                guard tokenOwner == activity.id else { continue }
                device.activityToken = nil
                tokenOwner = nil
                shown = nil
                save()
            }
        }
    }

    /// The Mac reads this record about every 30 seconds. Only this phone writes it.
    private func save() {
        saveTask?.cancel()
        let device = device
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let json = try? Wire.encoder.encode(device) else { return }
            let record = CKRecord(recordType: Wire.deviceType, recordID: CKRecord.ID(recordName: Wire.deviceName))
            record[Wire.field] = String(decoding: json, as: UTF8.self)
            do {
                _ = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
            } catch {
                print("Switchboard: couldn't save the Live Activity tokens: \(error)")
            }
        }
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

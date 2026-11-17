import CloudKit
import SwiftUI

/// The Mac's strip, read from your private iCloud database, and what you tap sent back the same way.
@MainActor
final class CloudStore: ObservableObject {
    enum Status: Equatable {
        case loading
        case noAccount
        /// The Mac hasn't written anything yet: Switchboard Bridge isn't running there.
        case neverConnected
        case failed(String)
        case ok
    }

    @Published private(set) var snapshot: PhoneSnapshot?
    @Published private(set) var status: Status = .loading
    /// Sent but not yet applied on the Mac; shown as if done.
    @Published private(set) var pending: [PhoneCommand] = []
    /// Set when you open a notification, to show that chat.
    @Published var openAgent: String?

    private let db = CKContainer(identifier: Wire.container).privateCloudDatabase
    private var timer: Timer?
    private var fetching = false
    let demo = ProcessInfo.processInfo.arguments.contains("-demo")

    init() {
        if demo { loadDemo() }
    }

    // MARK: Reading

    /// The rows to show: the Mac's snapshot with your pending taps applied.
    var agents: [PhoneAgent] {
        guard var agents = snapshot?.agents else { return [] }
        for command in pending {
            guard let i = agents.firstIndex(where: { $0.id == command.agent }) else { continue }
            switch command.action {
            case .seen:
                agents[i].state = "idle"
                agents[i].inInbox = false
            case .snooze:
                agents[i].snoozedUntil = command.until
            case .unsnooze:
                agents[i].snoozedUntil = nil
            case .note:
                agents[i].note = command.text.flatMap { $0.isEmpty ? nil : $0 }
            case .pin, .unpin:
                agents[i].pinned = command.action == .pin
            }
        }
        return agents
    }

    /// The Mac has written lately and Switchboard is running.
    var macIsLive: Bool {
        guard let snapshot else { return false }
        return snapshot.online && Date().timeIntervalSince(snapshot.updatedAt) < Wire.staleAfter
    }

    /// Checks every few seconds while the app is open.
    func setActive(_ active: Bool) {
        timer?.invalidate()
        timer = nil
        guard active, !demo else { return }
        Task { await refresh() }
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { Task { await self?.refresh() } }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func refresh() async {
        guard !demo, !fetching else { return }
        fetching = true
        defer { fetching = false }
        do {
            let record = try await db.record(for: CKRecord.ID(recordName: Wire.snapshotName))
            guard let json = record[Wire.field] as? String else { return }
            let snapshot = try Wire.decoder.decode(PhoneSnapshot.self, from: Data(json.utf8))
            self.snapshot = snapshot
            pending.removeAll { snapshot.applied.contains($0.id) || Date().timeIntervalSince($0.at) > 120 }
            status = .ok
            LiveActivityController.shared.show(snapshot, macAwake: macIsLive)
        } catch let error as CKError where error.code == .unknownItem {
            status = .neverConnected
        } catch let error as CKError where error.code == .notAuthenticated {
            status = .noAccount
        } catch {
            if snapshot == nil { status = .failed(error.localizedDescription) }
        }
    }

    // MARK: Writing

    func send(_ command: PhoneCommand) {
        guard !demo else {
            pending.append(command)
            return
        }
        pending.append(command)
        Task {
            do {
                try await append(command, retries: 2)
            } catch {
                pending.removeAll { $0.id == command.id }
                status = .failed("Couldn't send that to your Mac: \(error.localizedDescription)")
            }
        }
    }

    /// Adds to the one commands record, dropping ones the Mac already applied.
    private func append(_ command: PhoneCommand, retries: Int) async throws {
        let id = CKRecord.ID(recordName: Wire.commandsName)
        let record: CKRecord
        do {
            record = try await db.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: Wire.commandsType, recordID: id)
        }
        let existing = (record[Wire.field] as? String)
            .flatMap { try? Wire.decoder.decode([PhoneCommand].self, from: Data($0.utf8)) } ?? []
        let applied = Set(snapshot?.applied ?? [])
        let kept = existing.filter { !applied.contains($0.id) && Date().timeIntervalSince($0.at) < 86400 }
        record[Wire.field] = String(decoding: try Wire.encoder.encode(kept + [command]), as: UTF8.self)
        do {
            _ = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
        } catch let error as CKError where error.code == .serverRecordChanged && retries > 0 {
            try await append(command, retries: retries - 1)
        }
    }

    // MARK: Notifications

    /// Each alert record the Mac saves becomes a push with its title and text. Subscriptions belong
    /// to your iCloud account, so this only has to succeed once.
    func subscribe() async {
        guard !demo, !UserDefaults.standard.bool(forKey: "subscribed-\(Wire.alertSubscription)") else { return }
        let subscription = CKQuerySubscription(recordType: Wire.alertType, predicate: NSPredicate(value: true),
                                               subscriptionID: Wire.alertSubscription, options: [.firesOnRecordCreation])
        let info = CKSubscription.NotificationInfo()
        info.titleLocalizationKey = "%1$@"
        info.titleLocalizationArgs = ["title"]
        info.alertLocalizationKey = "%1$@"
        info.alertLocalizationArgs = ["body"]
        info.desiredKeys = ["agent"]
        info.soundName = "default"
        subscription.notificationInfo = info
        do {
            _ = try await db.modifySubscriptions(saving: [subscription], deleting: [])
            UserDefaults.standard.set(true, forKey: "subscribed-\(Wire.alertSubscription)")
        } catch {
            // Tried again at the next launch.
            print("Switchboard: couldn't subscribe to alerts: \(error)")
        }
    }

    // MARK: Demo

    /// `-demo`: sample rows, for screenshots without iCloud.
    private func loadDemo() {
        let now = Date()
        func agent(_ id: String, _ label: String, _ state: String, _ summary: String, host: String = "Claude",
                   folder: String, ago: TimeInterval, question: String? = nil, options: [String] = [],
                   waits: [String] = [], message: String? = nil, note: String? = nil, pinned: Bool = false) -> PhoneAgent {
            PhoneAgent(id: id, label: label, kind: "claude", state: state, summary: summary, host: host, folder: folder,
                       question: question, options: options, notice: nil, lastMessage: message, note: note, waits: waits,
                       lastChange: now.addingTimeInterval(-ago), snoozedUntil: nil,
                       inInbox: state == "needsYou" || state == "done", pinned: pinned)
        }
        snapshot = PhoneSnapshot(mac: "Luke's MacBook Pro", agents: [
            agent("1", "Calendar sharing migration", "needsYou", "Should imported calendars stay private by default?",
                  host: "Claude Micro", folder: "EaveSide", ago: 240,
                  question: "Should imported calendars stay private by default?",
                  options: ["Private until shared", "Visible to the whole team", "Ask each time"]),
            agent("2", "Fix flaky Storybook job", "done", "Merged PR 9446 to staging; the deploy is live.",
                  folder: "EaveSide", ago: 900,
                  message: "Merged **PR 9446** to staging; the deploy is live.\n\n1. Storybook passed on the third run\n2. Staging serves the new build"),
            agent("3", "Redesign My Account settings", "working", "Waiting on: Merge PR 9450 when green, then follow the staging deploy",
                  folder: "EaveSide", ago: 300, waits: ["Merge PR 9450 when green, then follow the staging deploy"],
                  pinned: true),
            agent("4", "Weekly schedule audit", "working", "Editing ScheduleGrid.tsx", host: "Claude Micro",
                  folder: "summit-scheduler", ago: 60),
            agent("5", "Switchboard iPhone app", "working", "Building the bridge", folder: "switchboard", ago: 30,
                  note: "Waiting on the iCloud container"),
        ], updatedAt: now, online: true)
        status = .ok
        if let snapshot { LiveActivityController.shared.show(snapshot, macAwake: true) }
        // `-demo -open 1` starts on that chat.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-open"), args.indices.contains(i + 1) { openAgent = args[i + 1] }
    }
}

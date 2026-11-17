import AppKit
import CloudKit

/// Switchboard Bridge: a helper inside Switchboard.app with no window or Dock icon. Every couple of
/// seconds it reads Switchboard's `/state`, copies it to your private iCloud database for the
/// iPhone app, sends the phone Switchboard's notifications while you're away from this Mac, and
/// applies what you tapped on the phone (`POST /action`). It quits soon after Switchboard does.
@main
@MainActor
final class BridgeApp: NSObject, NSApplicationDelegate {
    private let bridge = Bridge()

    static func main() {
        let app = NSApplication.shared
        let delegate = BridgeApp()
        app.delegate = delegate
        app.setActivationPolicy(.prohibited)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bridge.start()
    }
}

@MainActor
final class Bridge {
    private let db = CKContainer(identifier: Wire.container).privateCloudDatabase
    private let local = URL(string: "http://127.0.0.1:47821")!
    private var timer: Timer?
    private var running = false
    private var passStarted = Date.distantPast
    private var ticks = 0

    /// The last snapshot sent, without its time, to skip uploads when nothing changed.
    private var lastSent: Data?
    private var lastSentAt = Date.distantPast
    private var latest: PhoneSnapshot?
    /// When Switchboard stopped answering.
    private var unreachableSince: Date?

    private let defaults = UserDefaults.standard
    /// Notifications already handled (sent, or skipped because you were at the Mac).
    private var handledAlerts: Set<String>
    /// Alert records in iCloud, by id, with when they were made; cleaned up after a few hours.
    private var alertRecords: [String: Double]
    /// Phone commands already applied, newest last.
    private var applied: [String]
    private var firstPass = true

    /// Sends the phone's Live Activity its updates; nil until ~/.switchboard/apns.json is set up.
    private let push = LiveActivityPush()
    /// The phone's Live Activity tokens, read from iCloud about every 30 seconds.
    private var device: PhoneDevice?
    /// What the Live Activity was last sent, and when.
    private var pushed: ActivityState?
    private var pushedAt = Date.distantPast
    private var startedAt = Date.distantPast
    /// A token Apple said no longer works (its activity ended).
    private var deadToken: String?

    init() {
        handledAlerts = Set(defaults.stringArray(forKey: "handledAlerts") ?? [])
        alertRecords = defaults.dictionary(forKey: "alertRecords") as? [String: Double] ?? [:]
        applied = defaults.stringArray(forKey: "appliedCommands") ?? []
    }

    func start() {
        log("started" + (push == nil ? " (Live Activity updates off: no ~/.switchboard/apns.json)" : ""))
        Task {
            let status = try? await CKContainer(identifier: Wire.container).accountStatus()
            log("iCloud account: \(status.map { "\($0.rawValue)" } ?? "unknown") (1 = available)")
            await seedSchema()
        }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        // A pass that hasn't finished in a minute is stuck; don't let it hold up the rest.
        guard !running || Date().timeIntervalSince(passStarted) > 60 else { return }
        running = true
        passStarted = Date()
        ticks += 1
        Task {
            await pass()
            running = false
        }
    }

    private func pass() async {
        guard let state = await fetchState() else {
            let since = unreachableSince ?? Date()
            unreachableSince = since
            if Date().timeIntervalSince(since) > 45 {
                log("Switchboard isn't running; going offline")
                if var last = latest {
                    last.online = false
                    last.updatedAt = Date()
                    await upload(last, force: true)
                    await updateLiveActivity(last, force: true)
                }
                exit(0)
            }
            return
        }
        unreachableSince = nil
        let snapshot = Self.snapshot(from: state, applied: applied)
        latest = snapshot
        await upload(snapshot)
        await sendAlerts(state["alerts"] as? [[String: Any]] ?? [])
        if ticks % 2 == 0 { await applyCommands() }
        if ticks % 300 == 0 { await cleanUpAlerts() }
        if ticks % 15 == 1 { await readDevice() }
        await updateLiveActivity(snapshot)
    }

    // MARK: Live Activity

    /// Keeps the phone's Live Activity current: right away when a count changes (urgently when
    /// something new needs you), at most every 20 seconds for other changes, and every 10 minutes
    /// regardless so it doesn't look stale while the Mac is awake. With no activity running, starts
    /// one when there's something to watch.
    private func updateLiveActivity(_ snapshot: PhoneSnapshot, force: Bool = false) async {
        guard let push, let device, device.liveActivity else { return }
        let state = ActivityState(snapshot: snapshot)
        let token = device.activityToken.flatMap { $0 == deadToken ? nil : $0 }
        // iOS ends an activity after 8 hours; near that, start a fresh one instead.
        let expired = device.activityStarted.map { Date().timeIntervalSince($0) > 7.5 * 3600 } ?? false
        if let token, !expired {
            let counts = pushed.map { ($0.needsYou, $0.finished, $0.working, $0.waiting, $0.macAwake) }
            let countsChanged = counts.map { $0 != (state.needsYou, state.finished, state.working, state.waiting, state.macAwake) } ?? true
            let changed = pushed?.timeless != state.timeless
            let since = Date().timeIntervalSince(pushedAt)
            guard force || countsChanged || (changed && since > 20) || since > 600 else { return }
            switch await push.update(state, to: token, urgent: state.needsYou > (pushed?.needsYou ?? 0)) {
            case .sent:
                pushed = state
            case .gone:
                deadToken = token
                log("the Live Activity ended on the phone")
            case .failed(let reason):
                log("couldn't update the Live Activity: \(reason)")
            }
            pushedAt = Date()
            return
        }
        guard let startToken = device.startToken, snapshot.online,
              state.needsYou + state.finished + state.working > 0,
              Date().timeIntervalSince(startedAt) > 15 * 60 else { return }
        startedAt = Date()
        if let token, expired {
            _ = await push.end(state, to: token)
            deadToken = token
        }
        switch await push.start(state, mac: snapshot.mac, to: startToken) {
        case .sent:
            log("started a Live Activity on the phone")
            pushed = state
            pushedAt = Date()
        case .gone:
            log("the phone's Live Activity start token no longer works")
        case .failed(let reason):
            log("couldn't start a Live Activity: \(reason)")
        }
    }

    private func readDevice() async {
        do {
            let record = try await cloud { try await $0.record(for: CKRecord.ID(recordName: Wire.deviceName)) }
            guard let json = record[Wire.field] as? String,
                  let device = try? Wire.decoder.decode(PhoneDevice.self, from: Data(json.utf8)) else { return }
            // A new activity: send it the current state on the next pass.
            if device.activityToken != self.device?.activityToken {
                pushed = nil
                if device.activityToken != nil { log("the phone has a Live Activity") }
            }
            self.device = device
        } catch let error as CKError where error.code == .unknownItem {
            device = nil
        } catch {
            if ticks % 300 == 1 { log("couldn't read the phone's Live Activity tokens: \(Self.describe(error))") }
        }
    }

    /// CloudKit calls that give up instead of waiting forever on a slow or unready iCloud.
    private func cloud<T>(_ work: (CKDatabase) async throws -> T) async throws -> T {
        let config = CKOperation.Configuration()
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return try await db.configuredWith(configuration: config) { try await work($0) }
    }

    private static func describe(_ error: Error) -> String {
        guard let error = error as? CKError else { return error.localizedDescription }
        return "\(Self.describe(error)) [CKError \(error.code.rawValue)]"
    }

    // MARK: Switchboard

    private func fetchState() async -> [String: Any]? {
        var request = URLRequest(url: local.appendingPathComponent("state"))
        request.timeoutInterval = 3
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func post(_ command: PhoneCommand) async -> Bool {
        var body: [String: Any] = ["agent": command.agent, "action": command.action.rawValue]
        if let until = command.until { body["until"] = until.timeIntervalSince1970 }
        if let text = command.text { body["text"] = text }
        var request = URLRequest(url: local.appendingPathComponent("action"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 3
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    static func snapshot(from state: [String: Any], applied: [String]) -> PhoneSnapshot {
        let agents = (state["agents"] as? [[String: Any]] ?? []).compactMap { a -> PhoneAgent? in
            guard let id = a["id"] as? String, let label = a["label"] as? String else { return nil }
            return PhoneAgent(
                id: id, label: label,
                kind: a["kind"] as? String ?? "other",
                state: a["shown"] as? String ?? "idle",
                summary: a["summary"] as? String ?? "",
                host: a["host"] as? String,
                folder: a["folder"] as? String ?? "",
                question: a["question"] as? String,
                options: a["options"] as? [String] ?? [],
                notice: a["notice"] as? String,
                lastMessage: a["lastMessage"] as? String,
                note: a["note"] as? String,
                waits: (a["waits"] as? [String] ?? []).map(waitText),
                lastChange: Date(timeIntervalSince1970: a["lastChange"] as? Double ?? 0),
                snoozedUntil: (a["snoozedUntil"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                inInbox: a["inInbox"] as? Bool ?? false,
                pinned: a["pinned"] as? Bool)
        }
        return PhoneSnapshot(mac: state["mac"] as? String ?? "Mac", agents: agents, updatedAt: Date(), online: true,
                             applied: Array(applied.suffix(100)))
    }

    /// "chat: Redesign settings" → "the “Redesign settings” chat".
    private static func waitText(_ raw: String) -> String {
        guard let colon = raw.firstIndex(of: ":") else { return raw }
        let kind = raw[..<colon]
        let label = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        switch kind {
        case "chat": return "the “\(label)” chat"
        case "checkIn": return "a check-in it scheduled"
        default: return label
        }
    }

    // MARK: iCloud

    /// Uploads when something changed, and once a minute regardless so the phone knows the Mac is awake.
    private func upload(_ snapshot: PhoneSnapshot, force: Bool = false) async {
        var timeless = snapshot
        timeless.updatedAt = .distantPast
        let fingerprint = try? Wire.encoder.encode(timeless)
        guard force || fingerprint != lastSent || Date().timeIntervalSince(lastSentAt) > 60,
              let json = try? Wire.encoder.encode(snapshot) else { return }
        let record = CKRecord(recordType: Wire.snapshotType, recordID: CKRecord.ID(recordName: Wire.snapshotName))
        record[Wire.field] = String(decoding: json, as: UTF8.self)
        do {
            _ = try await cloud { try await $0.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys) }
            if lastSent == nil { log("sending to iCloud: \(snapshot.agents.count) agents") }
            lastSent = fingerprint
            lastSentAt = Date()
        } catch {
            log("couldn't save the snapshot: \(Self.describe(error))")
        }
    }

    /// Sends the phone each new notification, but only while you're away from this Mac: idle for two
    /// minutes or locked. Ones from before the bridge started aren't sent late.
    private func sendAlerts(_ alerts: [[String: Any]]) async {
        let fresh = alerts.filter { ($0["id"] as? String).map { !handledAlerts.contains($0) } ?? false }
        defer { firstPass = false }
        guard !fresh.isEmpty else { return }
        let away = Self.userIsAway()
        for alert in fresh {
            guard let id = alert["id"] as? String else { continue }
            handledAlerts.insert(id)
            guard !firstPass, away else { continue }
            let record = CKRecord(recordType: Wire.alertType, recordID: CKRecord.ID(recordName: id))
            record["title"] = alert["title"] as? String ?? "Switchboard"
            record["body"] = alert["body"] as? String ?? ""
            record["agent"] = alert["agent"] as? String ?? ""
            do {
                _ = try await cloud { try await $0.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys) }
                alertRecords[id] = Date().timeIntervalSince1970
                log("sent to phone: \(record["title"] as? String ?? "")")
            } catch {
                log("couldn't send a notification: \(Self.describe(error))")
            }
        }
        defaults.set(Array(handledAlerts.suffix(200)), forKey: "handledAlerts")
        defaults.set(alertRecords, forKey: "alertRecords")
    }

    private static func userIsAway() -> Bool {
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        return locked || idle >= 120
    }

    private func applyCommands() async {
        let record: CKRecord
        do {
            record = try await cloud { try await $0.record(for: CKRecord.ID(recordName: Wire.commandsName)) }
        } catch let error as CKError where error.code == .unknownItem {
            return
        } catch {
            if ticks % 30 == 0 { log("couldn't read commands: \(Self.describe(error))") }
            return
        }
        guard let json = record[Wire.field] as? String,
              let commands = try? Wire.decoder.decode([PhoneCommand].self, from: Data(json.utf8)) else { return }
        var changed = false
        for command in commands where !applied.contains(command.id) && Date().timeIntervalSince(command.at) < 86400 {
            let ok = await post(command)
            log("from phone: \(command.action.rawValue) \(command.agent.prefix(16)) → \(ok ? "done" : "refused")")
            applied.append(command.id)
            changed = true
        }
        guard changed else { return }
        applied = Array(applied.suffix(200))
        defaults.set(applied, forKey: "appliedCommands")
        // Tell the phone right away, with the change applied.
        if let state = await fetchState() {
            let snapshot = Self.snapshot(from: state, applied: applied)
            latest = snapshot
            await upload(snapshot, force: true)
        }
    }

    /// Alerts have done their job once pushed; keep the database small.
    private func cleanUpAlerts() async {
        let cutoff = Date().addingTimeInterval(-6 * 3600).timeIntervalSince1970
        let old = alertRecords.filter { $0.value < cutoff }.map(\.key)
        guard !old.isEmpty else { return }
        _ = try? await cloud { try await $0.modifyRecords(saving: [], deleting: old.map { CKRecord.ID(recordName: $0) }) }
        old.forEach { alertRecords.removeValue(forKey: $0) }
        defaults.set(alertRecords, forKey: "alertRecords")
    }

    /// The phone can only subscribe to alerts once iCloud knows the record type, which it learns
    /// from the first one saved. Save and remove a placeholder so that's true from the start.
    private func seedSchema() async {
        guard !defaults.bool(forKey: "schemaSeeded") else { return }
        let id = CKRecord.ID(recordName: "schema-seed")
        let record = CKRecord(recordType: Wire.alertType, recordID: id)
        record["title"] = "Switchboard"
        record["body"] = ""
        record["agent"] = ""
        do {
            _ = try await cloud { try await $0.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys) }
            _ = try await cloud { try await $0.modifyRecords(saving: [], deleting: [id]) }
            defaults.set(true, forKey: "schemaSeeded")
            log("set up the alert record type")
        } catch {
            log("couldn't set up the alert record type: \(Self.describe(error))")
        }
    }

    // MARK: Log

    private func log(_ line: String) {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".switchboard/bridge.log")
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate, .withSpaceBetweenDateAndTime])
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lines.append("\(stamp) \(line)")
        try? lines.suffix(300).joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

import Foundation

/// What travels between Switchboard Bridge (on the Mac) and the iPhone app, through your private
/// iCloud database. Nothing else reads it, and nothing runs on a server.
enum Wire {
    static let container = "iCloud.com.lukefairbanks.switchboard"

    /// One record the Mac rewrites as the strip changes, and at least every minute while it's awake.
    static let snapshotType = "Snapshot"
    static let snapshotName = "snapshot"
    /// One record the phone appends what you tap to; the Mac applies each command once.
    static let commandsType = "Commands"
    static let commandsName = "commands"
    /// One record per notification. The phone's subscription turns each new one into a push.
    static let alertType = "Alert"
    static let alertSubscription = "alerts-v1"
    /// Snapshot and commands are JSON in this field.
    static let field = "json"

    /// After this long without a word from the Mac, the phone says it's asleep or off.
    static let staleAfter: TimeInterval = 150

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}

/// One row of the strip.
struct PhoneAgent: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    /// claude, codex, …
    var kind: String
    /// As the strip shows it: needsYou, done, working, idle or marked.
    var state: String
    /// The strip's second line: the question, what it's doing, or its last reply.
    var summary: String
    /// The app it runs in, e.g. "Claude Micro".
    var host: String?
    var folder: String
    var question: String?
    var options: [String] = []
    var notice: String?
    var lastMessage: String?
    var note: String?
    /// What it's waiting on after its turn ended (a CI watch, another chat).
    var waits: [String] = []
    var lastChange: Date
    var snoozedUntil: Date?
    var inInbox: Bool
    /// Pinned on the Mac: listed first, whatever its state. Missing from older snapshots.
    var pinned: Bool?

    var isPinned: Bool { pinned == true }
    var isWaitingOnWork: Bool { state == "working" && !waits.isEmpty }
}

struct PhoneSnapshot: Codable {
    /// The Mac's name, e.g. "Luke's MacBook Pro".
    var mac: String
    var agents: [PhoneAgent]
    var updatedAt: Date
    /// False once Switchboard quit; the phone also treats an old `updatedAt` as offline.
    var online: Bool
    /// Commands the Mac has applied, so the phone can stop showing them as pending.
    var applied: [String] = []
}

/// Something you did on the phone, for the Mac to apply.
struct PhoneCommand: Codable, Identifiable, Hashable {
    enum Action: String, Codable { case seen, snooze, unsnooze, note, pin, unpin }

    var id = UUID().uuidString
    var agent: String
    var action: Action
    var until: Date?
    var text: String?
    var at = Date()
}

// MARK: Live Activity

extension Wire {
    /// One record the phone keeps current with its Live Activity push tokens, so the Mac can update
    /// the activity (and start a new one when iOS ends the old) through Apple's push service.
    static let deviceType = "Device"
    static let deviceName = "device"
}

struct PhoneDevice: Codable, Equatable {
    /// Turned off in the app: the Mac sends nothing and starts nothing.
    var liveActivity = true
    /// The running activity's update token (hex), and when that activity started.
    var activityToken: String?
    var activityStarted: Date?
    /// Lets the Mac start a new activity once iOS ends one (after 8 hours at most).
    var startToken: String?
}

/// What the Live Activity shows. Times are seconds since 1970, not `Date`: ActivityKit decodes a
/// pushed state with its own date format, and plain numbers read the same everywhere.
struct ActivityState: Codable, Hashable {
    var needsYou: Int
    var finished: Int
    var working: Int
    /// Of `working`, the ones waiting on background work (CI, another chat).
    var waiting: Int
    var rows: [ActivityRow]
    var updated: Double
    var macAwake: Bool

    /// The counts and the three chats most worth a look: what needs you, then what finished, then
    /// what's busy.
    init(snapshot: PhoneSnapshot, macAwake: Bool = true) {
        let awake = snapshot.agents.filter { $0.snoozedUntil.map { $0 <= Date() } ?? true }
        let needs = awake.filter { $0.state == "needsYou" }.sorted { $0.lastChange < $1.lastChange }
        let done = awake.filter { $0.state == "done" }.sorted { $0.lastChange < $1.lastChange }
        let busy = awake.filter { $0.state == "working" }
            .sorted { ($0.isWaitingOnWork ? 1 : 0, $1.lastChange) < ($1.isWaitingOnWork ? 1 : 0, $0.lastChange) }
        needsYou = needs.count
        finished = done.count
        working = busy.count
        waiting = busy.filter(\.isWaitingOnWork).count
        // Apple's limit for a Live Activity push is 4 KB; keep each row short.
        rows = (needs + done + busy).prefix(3).map {
            ActivityRow(id: $0.id, label: String($0.label.prefix(40)), detail: String($0.summary.prefix(70)),
                        state: $0.isWaitingOnWork ? "waiting" : $0.state, since: $0.lastChange.timeIntervalSince1970)
        }
        updated = snapshot.updatedAt.timeIntervalSince1970
        self.macAwake = macAwake && snapshot.online
    }

    /// For telling whether anything changed besides the time.
    var timeless: ActivityState {
        var state = self
        state.updated = 0
        return state
    }
}

struct ActivityRow: Codable, Hashable {
    var id: String
    var label: String
    var detail: String
    /// needsYou, done, working or waiting.
    var state: String
    var since: Double
}

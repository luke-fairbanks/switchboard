import SwiftUI

/// The Mac strip's one warm accent, for "needs you"; everything else stays neutral.
enum Theme {
    static let ember = Color(red: 1.0, green: 0.54, blue: 0.24)
    /// Ember dark enough to read as text on light backgrounds, bright on dark ones.
    static let emberText = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 1.0, green: 0.62, blue: 0.36, alpha: 1)
        : UIColor(red: 0.80, green: 0.36, blue: 0.08, alpha: 1) })
    static let accent = emberText
    /// Marked unread: softer than finished, more than idle.
    static let unread = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.95, green: 0.42, blue: 0.42, alpha: 1)
        : UIColor(red: 0.74, green: 0.20, blue: 0.22, alpha: 1) })
    /// Finished, waiting on your next prompt.
    static let done = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.30, green: 0.84, blue: 0.52, alpha: 1)
        : UIColor(red: 0.10, green: 0.56, blue: 0.30, alpha: 1) })
}

/// A small rounded tile with the agent's state, like the strip's.
struct StateGlyph: View {
    let agent: PhoneAgent
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .fill(agent.state == "needsYou" ? Theme.ember.opacity(0.18)
                      : agent.state == "done" ? Theme.done.opacity(0.16)
                      : agent.state == "marked" ? Theme.unread.opacity(0.12) : Color(.tertiarySystemFill))
            glyph
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glyph: some View {
        switch agent.state {
        case "needsYou":
            PulseDot(color: Theme.ember).frame(width: size * 0.3, height: size * 0.3)
        case "done":
            symbol("checkmark", weight: .bold, color: Theme.done)
        case "working" where agent.isWaitingOnWork:
            symbol("hourglass")
        case "working":
            ProgressView().controlSize(.small).tint(.secondary)
        case "marked":
            symbol("bookmark.fill", color: Theme.unread.opacity(0.85))
        default:
            symbol("moon").opacity(0.6)
        }
    }

    private func symbol(_ name: String, weight: Font.Weight = .semibold, color: Color? = nil) -> some View {
        Image(systemName: name)
            .font(.system(size: size * 0.4, weight: weight))
            .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
    }
}

/// A dot with a slow ring around it: something is waiting on you.
struct PulseDot: View {
    let color: Color
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(on ? 0 : 0.6), lineWidth: 1.5).scaleEffect(on ? 2.2 : 1)
            Circle().fill(color)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { on = true }
        }
    }
}

extension PhoneAgent {
    var stateLabel: String {
        switch state {
        case "needsYou": "Needs you"
        case "done": "Finished"
        case "working": isWaitingOnWork ? "Waiting on work" : "Working"
        case "marked": "Marked unread"
        default: "Idle"
        }
    }

    /// "Claude Micro · EaveSide"
    var place: String { [host, folder.isEmpty ? nil : folder].compactMap { $0 }.joined(separator: " · ") }

    var isSnoozed: Bool { snoozedUntil.map { $0 > Date() } ?? false }
}

/// "now", "4m", "2h", "3d".
func shortAgo(_ date: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 45 { return "now" }
    if s < 3600 { return "\(max(1, s / 60))m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

/// When "Snooze" options end, from now.
enum SnoozeChoice: CaseIterable, Identifiable {
    case hour, threeHours, evening, tomorrow

    var id: Self { self }

    var title: String {
        switch self {
        case .hour: "1 hour"
        case .threeHours: "3 hours"
        case .evening: "This evening"
        case .tomorrow: "Tomorrow morning"
        }
    }

    func date(from now: Date = Date()) -> Date? {
        let calendar = Calendar.current
        switch self {
        case .hour: return now.addingTimeInterval(3600)
        case .threeHours: return now.addingTimeInterval(3 * 3600)
        case .evening:
            let six = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now)!
            return six.timeIntervalSince(now) > 1800 ? six : nil
        case .tomorrow:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
        }
    }
}

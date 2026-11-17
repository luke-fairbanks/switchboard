import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SwitchboardWidgets: WidgetBundle {
    var body: some Widget { AgentsLiveActivity() }
}

/// The agents on the Lock Screen and in the Dynamic Island: how many need you, finished and are
/// working, and the three chats most worth a look. Dark, like the Mac's edge tab, with one warm
/// accent for "needs you".
struct AgentsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentsActivityAttributes.self) { context in
            LockScreenView(mac: context.attributes.mac, state: context.state, stale: context.isStale)
                .activityBackgroundTint(Palette.tab)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "switchboard://list"))
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Counts(state: state).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.attributes.mac)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ForEach(state.rows.prefix(2), id: \.id) { row in RowView(row: row) }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                if state.needsYou > 0 {
                    HStack(spacing: 4) {
                        Circle().fill(Palette.ember).frame(width: 7, height: 7)
                        Text("\(state.needsYou)").font(.caption.weight(.bold)).foregroundStyle(Palette.ember)
                    }
                } else {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.85))
                        .opacity(state.finished > 0 ? 1 : 0.4)
                }
            } compactTrailing: {
                HStack(spacing: 3) {
                    Image(systemName: state.working > state.waiting ? "circle.dotted" : "hourglass")
                    Text("\(state.working)")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(state.working > 0 ? 0.85 : 0.4))
            } minimal: {
                if state.needsYou > 0 {
                    Text("\(state.needsYou)").font(.caption.weight(.bold)).foregroundStyle(Palette.ember)
                } else {
                    Text("\(state.working)").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
                }
            }
            .keylineTint(state.needsYou > 0 ? Palette.ember : .white)
            .widgetURL(URL(string: "switchboard://list"))
        }
    }
}

enum Palette {
    static let ember = Color(red: 1.0, green: 0.54, blue: 0.24)
    static let tab = Color(red: 0.07, green: 0.075, blue: 0.09)
    static let done = Color(red: 0.30, green: 0.84, blue: 0.52)
}

private struct LockScreenView: View {
    let mac: String
    let state: ActivityState
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Counts(state: state)
                Spacer(minLength: 8)
                Text(asleep ? "Mac asleep?" : mac)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
            if state.rows.isEmpty {
                Text("All quiet. Nothing needs you.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
            } else {
                VStack(spacing: 7) {
                    ForEach(state.rows, id: \.id) { row in
                        Link(destination: URL(string: "switchboard://agent/\(row.id)")!) { RowView(row: row) }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .opacity(asleep ? 0.6 : 1)
    }

    /// Switchboard quit, or the Mac stopped sending (asleep, lid closed).
    private var asleep: Bool { stale || !state.macAwake }
}

/// "● 1 needs you   ✓ 2   ◌ 3"
private struct Counts: View {
    let state: ActivityState

    var body: some View {
        HStack(spacing: 12) {
            if state.needsYou > 0 {
                HStack(spacing: 5) {
                    Circle().fill(Palette.ember).frame(width: 7, height: 7)
                    Text("\(state.needsYou) need\(state.needsYou == 1 ? "s" : "") you")
                        .foregroundStyle(Palette.ember)
                }
                .font(.subheadline.weight(.bold))
            }
            count("checkmark", state.finished, state.needsYou == 0 ? "finished" : nil)
            count(state.working > state.waiting ? "circle.dotted" : "hourglass", state.working,
                  state.needsYou == 0 && state.finished == 0 ? "working" : nil)
        }
    }

    @ViewBuilder
    private func count(_ symbol: String, _ n: Int, _ word: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.caption.weight(.bold))
            Text(word.map { "\(n) \($0)" } ?? "\(n)")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white.opacity(n > 0 ? 0.85 : 0.35))
    }
}

private struct RowView: View {
    let row: ActivityRow

    var body: some View {
        HStack(spacing: 9) {
            glyph.frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(row.state == "needsYou" ? Palette.ember : .white.opacity(0.6))
            }
            .lineLimit(1)
            Spacer(minLength: 6)
            if row.state == "needsYou" || row.state == "done" {
                Text(Date(timeIntervalSince1970: row.since), style: .relative)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.45))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 64, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private var glyph: some View {
        switch row.state {
        case "needsYou": Circle().fill(Palette.ember).frame(width: 8, height: 8)
        case "done": Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(Palette.done)
        case "waiting": Image(systemName: "hourglass").font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
        default: Image(systemName: "circle.dotted").font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
        }
    }
}

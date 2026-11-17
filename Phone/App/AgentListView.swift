import SwiftUI

/// The strip, on the phone: what needs you first, then finished work, then what's still going.
struct AgentListView: View {
    @EnvironmentObject private var cloud: CloudStore
    @EnvironmentObject private var live: LiveActivityController
    @State private var path: [String] = []
    @State private var snoozing: PhoneAgent?

    private var agents: [PhoneAgent] { cloud.agents }
    /// Pinned on the Mac: first, whatever their state, and not repeated below.
    private var pinned: [PhoneAgent] { agents.filter(\.isPinned) }
    private var awake: [PhoneAgent] { agents.filter { !$0.isSnoozed && !$0.isPinned } }
    private var needsYou: [PhoneAgent] { awake.filter { $0.state == "needsYou" }.sorted { $0.lastChange < $1.lastChange } }
    private var finished: [PhoneAgent] { awake.filter { $0.state == "done" }.sorted { $0.lastChange < $1.lastChange } }
    private var working: [PhoneAgent] {
        // Busy ones above ones waiting on CI or another chat.
        awake.filter { $0.state == "working" }.sorted { ($0.isWaitingOnWork ? 1 : 0, $1.lastChange) < ($1.isWaitingOnWork ? 1 : 0, $0.lastChange) }
    }
    private var marked: [PhoneAgent] { awake.filter { $0.state == "marked" }.sorted { $0.lastChange > $1.lastChange } }
    private var snoozed: [PhoneAgent] { agents.filter { $0.isSnoozed && !$0.isPinned }.sorted { ($0.snoozedUntil ?? .distantFuture) < ($1.snoozedUntil ?? .distantFuture) } }
    private var idleCount: Int { awake.filter { $0.state == "idle" }.count }
    private var isEmpty: Bool { pinned.isEmpty && needsYou.isEmpty && finished.isEmpty && working.isEmpty && marked.isEmpty && snoozed.isEmpty }

    var body: some View {
        NavigationStack(path: $path) {
            TimelineView(.periodic(from: .now, by: 20)) { context in
                List {
                    Section { MacStatusRow(idle: idleCount, now: context.date) }
                    group("Pinned", pinned, now: context.date)
                    group("Needs you", needsYou, now: context.date)
                    group("Finished", finished, now: context.date)
                    group("Working", working, now: context.date)
                    group("Marked unread", marked, now: context.date)
                    group("Snoozed", snoozed, now: context.date)
                }
                .listStyle(.insetGrouped)
                .opacity(cloud.snapshot == nil || cloud.macIsLive ? 1 : 0.55)
                .overlay {
                    if isEmpty && cloud.status == .ok {
                        ContentUnavailableView("All quiet", systemImage: "checkmark.circle",
                                               description: Text("Nothing needs you on \(cloud.snapshot?.mac ?? "your Mac")."))
                            .padding(.top, 80)
                    }
                }
            }
            .navigationTitle(needsYou.isEmpty ? "Switchboard" : "\(needsYou.count) need\(needsYou.count == 1 ? "s" : "") you")
            .refreshable { await cloud.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle(isOn: Binding(get: { live.isOn }, set: { live.setEnabled($0) })) {
                            Label("Live Activity", systemImage: "rectangle.badge.checkmark")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Options")
                }
            }
            .navigationDestination(for: String.self) { id in AgentDetailView(id: id) }
            .confirmationDialog("Snooze until", isPresented: Binding(get: { snoozing != nil }, set: { if !$0 { snoozing = nil } }),
                                titleVisibility: .visible, presenting: snoozing) { agent in
                ForEach(SnoozeChoice.allCases) { choice in
                    if let until = choice.date() {
                        Button(choice.title) { cloud.send(PhoneCommand(agent: agent.id, action: .snooze, until: until)) }
                    }
                }
            } message: { agent in
                Text(agent.label)
            }
        }
        .onChange(of: cloud.openAgent) { _, id in open(id) }
        // A notification tapped while the app wasn't running arrives before the list exists.
        .onAppear { open(cloud.openAgent) }
    }

    private func open(_ id: String?) {
        guard let id else { return }
        path = [id]
        cloud.openAgent = nil
    }

    @ViewBuilder
    private func group(_ title: String, _ rows: [PhoneAgent], now: Date) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { agent in
                    NavigationLink(value: agent.id) { AgentRow(agent: agent, now: now) }
                        .swipeActions(edge: .leading) {
                            if agent.state == "done" {
                                Button { cloud.send(PhoneCommand(agent: agent.id, action: .seen)) } label: {
                                    Label("Seen", systemImage: "checkmark")
                                }
                                .tint(.green)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if agent.isSnoozed {
                                Button { cloud.send(PhoneCommand(agent: agent.id, action: .unsnooze)) } label: {
                                    Label("Wake", systemImage: "sun.max")
                                }
                                .tint(.orange)
                            } else {
                                Button { snoozing = agent } label: { Label("Snooze", systemImage: "moon.zzz") }
                                    .tint(.indigo)
                            }
                            Button {
                                cloud.send(PhoneCommand(agent: agent.id, action: agent.isPinned ? .unpin : .pin))
                            } label: {
                                Label(agent.isPinned ? "Unpin" : "Pin", systemImage: agent.isPinned ? "pin.slash" : "pin")
                            }
                            .tint(.gray)
                        }
                }
            }
        }
    }
}

struct AgentRow: View {
    let agent: PhoneAgent
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StateGlyph(agent: agent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(agent.label)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    trailing
                }
                if let note = agent.note, agent.state != "needsYou", agent.state != "working" {
                    Label(note, systemImage: "note.text")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    Text(agent.summary)
                        .font(.subheadline)
                        .foregroundStyle(agent.state == "needsYou" ? AnyShapeStyle(Theme.emberText) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                }
                if !agent.place.isEmpty {
                    Text(agent.place)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityValue(agent.stateLabel)
    }

    @ViewBuilder
    private var trailing: some View {
        if let until = agent.snoozedUntil, agent.isSnoozed {
            Text(until, format: .dateTime.hour().minute())
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        } else if agent.state == "needsYou" || agent.state == "done" {
            Text(shortAgo(agent.lastChange, now: now))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(agent.state == "needsYou" ? AnyShapeStyle(Theme.emberText)
                                 : agent.state == "done" ? AnyShapeStyle(Theme.done) : AnyShapeStyle(.secondary))
        }
    }
}

/// Which Mac this is and whether it's awake, or what's in the way.
struct MacStatusRow: View {
    @EnvironmentObject private var cloud: CloudStore
    let idle: Int
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var live: Bool { cloud.macIsLive }

    private var icon: String {
        switch cloud.status {
        case .ok: live ? "laptopcomputer" : "moon.zzz"
        case .loading: "arrow.triangle.2.circlepath"
        case .noAccount: "icloud.slash"
        case .neverConnected: "laptopcomputer.slash"
        case .failed: "exclamationmark.triangle"
        }
    }

    private var tint: Color {
        switch cloud.status {
        case .ok: live ? .green : .secondary
        case .failed: .orange
        default: .secondary
        }
    }

    private var title: String {
        switch cloud.status {
        case .ok: cloud.snapshot?.mac ?? "Your Mac"
        case .loading: "Connecting to iCloud…"
        case .noAccount: "Sign in to iCloud"
        case .neverConnected: "Waiting for your Mac"
        case .failed: "Can't reach iCloud"
        }
    }

    private var detail: String {
        switch cloud.status {
        case .ok:
            guard let snapshot = cloud.snapshot else { return "" }
            if live { return idle > 0 ? "Live · \(idle) idle" : "Live" }
            let when = snapshot.updatedAt.formatted(date: Calendar.current.isDateInToday(snapshot.updatedAt) ? .omitted : .abbreviated,
                                                    time: .shortened)
            return snapshot.online ? "Asleep or offline · last seen \(when)" : "Switchboard quit at \(when)"
        case .loading: return "Reading what your Mac last sent"
        case .noAccount: return "Use the same Apple Account as your Mac, in Settings."
        case .neverConnected: return "On the Mac, turn on ⋯ → Mirror to the Switchboard iPhone app."
        case .failed(let message): return message
        }
    }
}

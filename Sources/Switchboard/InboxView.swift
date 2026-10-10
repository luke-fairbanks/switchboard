import AppKit
import SwiftUI

@MainActor
final class InboxUI: ObservableObject {
    enum Tab: Hashable { case inbox, all }
    @Published var tab: Tab = .inbox
}

struct InboxActions {
    var connectHooks: () -> Void
    var menu: () -> Void
    var openStrip: () -> Void
}

/// The full list: everything waiting on you, or every agent, with details for the selected one.
struct InboxView: View {
    @ObservedObject var store: AgentStore
    @ObservedObject var ui: InboxUI
    let actions: InboxActions

    private var list: [Agent] { ui.tab == .inbox ? store.inbox : store.agents }

    static let titlebarHeight: CGFloat = 52

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 290)
                .background(VisualEffect(material: .sidebar))
            Divider()
            VStack(spacing: 0) {
                topBar
                Divider()
                Group {
                    if store.agents.isEmpty {
                        SetupView(store: store, actions: actions)
                    } else {
                        detail
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                footer
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            if let toast = store.toast {
                ToastView(message: toast).padding(.top, 64).transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.toast)
        .frame(minWidth: 760, minHeight: 500)
        .onAppear(perform: fixSelection)
        .onChange(of: list.map(\.id)) { _, _ in fixSelection() }
        .onChange(of: ui.tab) { _, _ in fixSelection() }
    }

    private func fixSelection() {
        if let id = store.selectedID, list.contains(where: { $0.id == id }) { return }
        store.selectedID = list.first?.id
    }

    // MARK: Top bar (shares the title bar with the traffic lights)

    private var topBar: some View {
        HStack(spacing: 10) {
            Spacer()
            Button(action: actions.menu) {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings")
        }
        .padding(.horizontal, 16)
        .frame(height: Self.titlebarHeight)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            // Room for the traffic lights.
            Color.clear.frame(height: Self.titlebarHeight)
            Picker("", selection: $ui.tab) {
                Text(store.inbox.isEmpty ? "Waiting" : "Waiting  \(store.inbox.count)").tag(InboxUI.Tab.inbox)
                Text("All  \(store.agents.count)").tag(InboxUI.Tab.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            sidebarList
        }
    }

    private var sidebarList: some View {
        Group {
            if list.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(ui.tab == .inbox ? "Nothing's waiting on you" : "No agents yet")
                        .font(.system(size: 13, weight: .semibold))
                    Text(ui.tab == .inbox ? "Questions and finished work show up here." : "Start a chat in Claude to see it here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        TimelineView(.periodic(from: .now, by: 20)) { context in
                            LazyVStack(spacing: 2) {
                                ForEach(list) { agent in
                                    AgentRow(agent: agent, selected: agent.id == store.selectedID, now: context.date)
                                        .id(agent.id)
                                        .onTapGesture { store.selectedID = agent.id }
                                }
                            }
                            .padding(8)
                        }
                    }
                    .onChange(of: store.selectedID) { _, id in
                        if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                    }
                }
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let agent = store.selected, list.contains(where: { $0.id == agent.id }) {
            AgentDetailView(agent: agent, store: store)
                .id(agent.id)
        } else {
            VStack(spacing: 6) {
                Text(ui.tab == .inbox ? "You're all caught up" : "Select an agent")
                    .font(.system(size: 15, weight: .semibold))
                Text(ui.tab == .inbox ? "Switch to All to see everything that's running." : "")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 16) {
            hint(["J", "K"], "move")
            hint(["O"], "open chat")
            hint(["E"], "clear")
            Spacer()
            Text(store.hooksInstalled.claude ? "Hooks connected" : "Hooks not connected")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func hint(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { KeyCap(key: $0) }
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

struct AgentRow: View {
    let agent: Agent
    let selected: Bool
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusTile(state: agent.displayState, size: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.label)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let host = agent.hostApp { HostTag(name: host.name) }
                    Spacer(minLength: 4)
                    Text(shortAgo(agent.lastChange, now: now))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Text(agent.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.17) : .clear))
        .contentShape(Rectangle())
    }
}

struct AgentDetailView: View {
    let agent: Agent
    @ObservedObject var store: AgentStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if agent.state == .needsYou, let notice = agent.notice {
                    callout(notice, systemImage: "hand.raised.fill", tint: AgentState.needsYou.color)
                }
                if agent.state == .needsYou, let question = agent.question {
                    questionView(question)
                }
                if let note = agent.note {
                    callout(note, systemImage: "note.text", tint: Color.primary)
                }
                if let until = agent.snoozedUntil, agent.isSnoozed {
                    HStack(spacing: 10) {
                        Label("Snoozed until \(until.formatted(date: .omitted, time: .shortened))", systemImage: "moon.zzz")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Button("Bring back now") { store.unsnooze(agent.id) }
                            .controlSize(.small)
                    }
                }
                if agent.state != .needsYou, let message = agent.lastMessage {
                    lastReply(message)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(agent.label).font(.system(size: 19, weight: .bold)).lineLimit(2)
                StateBadge(state: agent.displayState)
                Spacer()
                if agent.hostApp != nil {
                    Button { store.open(agent.id) } label: {
                        Label("Open chat", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if agent.inInbox && agent.state == .done {
                    Button { store.clear(agent.id) } label: {
                        Label("Mark as seen", systemImage: "checkmark")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Text([agent.hostApp.map { "In \($0.name)" }, agent.cwd.abbreviatingHome].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(agent.cwd)
        }
    }

    private func callout(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 13, weight: .medium))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(tint.opacity(0.1)))
    }

    /// Questions are answered in the agent's app; this shows what it's asking.
    private func questionView(_ question: AgentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.text)
                .font(.system(size: 16, weight: .semibold))
                .textSelection(.enabled)
            ForEach(question.options) { option in
                HStack(alignment: .top, spacing: 10) {
                    KeyCap(key: "\(option.number)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label).font(.system(size: 13, weight: .medium))
                        if let detail = option.detail {
                            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func lastReply(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Last reply")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(message.count > 2400 ? message.prefix(2400) + "…" : message)
                .font(.system(size: 13))
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
        }
    }
}

struct SetupView: View {
    @ObservedObject var store: AgentStore
    let actions: InboxActions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Put your agents on the board")
                        .font(.system(size: 24, weight: .bold))
                    Text("Two steps. After that, chats show up on the strip on their own.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }

                step(1, done: store.hooksInstalled.claude, title: "Connect hooks",
                     detail: "Claude Code and Codex report questions, permission prompts and finished work the moment they happen.") {
                    if !store.hooksInstalled.claude {
                        Button("Connect hooks", action: actions.connectHooks).controlSize(.small)
                    }
                }

                step(2, done: false, title: "Start a chat",
                     detail: "New chats in the Claude app, Claude Code in a terminal, or Codex appear on the strip at the edge of your screen. Double-tap ⌥ (or press ⌃⌥Space) to open it from the keyboard.") {
                    Button("Show the strip", action: actions.openStrip).controlSize(.small)
                }
            }
            .padding(36)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func step<Extra: View>(_ n: Int, done: Bool, title: String, detail: String,
                                   @ViewBuilder extra: () -> Extra) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(done ? Color.primary.opacity(0.75) : Color.primary.opacity(0.08))
                if done {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                } else {
                    Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(detail).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                extra()
            }
        }
    }
}

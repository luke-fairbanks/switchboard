import AppKit
import SwiftUI

@MainActor
final class InboxUI: ObservableObject {
    enum Tab: Hashable { case inbox, all, chats }
    @Published var tab: Tab = .inbox
    /// The Chats tab: what's typed in its search field, and the chosen chat (`ClaudeChat.id`).
    @Published var chatQuery = ""
    @Published var chatID: String?

    /// Chats matching the search, grouped by profile in `profiles` order, newest first within each:
    /// the order they're listed in, which the keyboard follows.
    func shownChats(_ chats: [ClaudeChat], profiles: [ClaudeProfile]) -> [ClaudeChat] {
        let query = chatQuery.trimmingCharacters(in: .whitespaces)
        let matching = query.isEmpty ? chats : chats.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.folder.localizedCaseInsensitiveContains(query)
        }
        let order = Dictionary(uniqueKeysWithValues: profiles.enumerated().map { ($1.path, $0) })
        return matching.enumerated().sorted { a, b in
            let (pa, pb) = (order[a.element.profile.path] ?? .max, order[b.element.profile.path] ?? .max)
            return pa != pb ? pa < pb : a.offset < b.offset
        }.map(\.element)
    }
}

struct InboxActions {
    var connectHooks: () -> Void
    var menu: () -> Void
    var openStrip: () -> Void
}

/// The full list: everything waiting on you, or every agent, with details for the selected one.
struct InboxView: View {
    @ObservedObject var store: AgentStore
    @ObservedObject var handoff: Handoff
    @ObservedObject var ui: InboxUI
    let actions: InboxActions

    private var list: [Agent] { ui.tab == .inbox ? store.inbox : ui.tab == .all ? store.agents : [] }
    private var chats: [ClaudeChat] { ui.shownChats(handoff.chats, profiles: handoff.profiles) }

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
                    if ui.tab == .chats {
                        chatDetail
                    } else if store.agents.isEmpty {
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
        .onAppear {
            fixSelection()
            if ui.tab == .chats { handoff.refreshChats() }
        }
        .onChange(of: list.map(\.id)) { _, _ in fixSelection() }
        .onChange(of: chats.map(\.id)) { _, _ in fixSelection() }
        .onChange(of: ui.tab) { _, tab in
            fixSelection()
            if tab == .chats { handoff.refreshChats() }
        }
    }

    private func fixSelection() {
        if ui.tab == .chats {
            if let id = ui.chatID, chats.contains(where: { $0.id == id }) { return }
            ui.chatID = chats.first?.id
            return
        }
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
                // Always there: a segmented control keeps the segments it was first drawn with.
                Text("Chats").tag(InboxUI.Tab.chats)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if ui.tab == .chats {
                chatList
            } else {
                sidebarList
            }
        }
    }

    // MARK: Chats: every chat in every Claude profile, quiet ones included

    /// Chat id → the other profiles that list the same chat.
    private var alsoListed: [String: [String]] {
        var byLocalID: [String: [String]] = [:]
        for chat in handoff.chats { byLocalID[chat.localID, default: []].append(chat.profile.name) }
        return Dictionary(uniqueKeysWithValues: handoff.chats.map { chat in
            (chat.id, (byLocalID[chat.localID] ?? []).filter { $0 != chat.profile.name })
        })
    }

    private var chatList: some View {
        VStack(spacing: 0) {
            TextField("Search chats", text: $ui.chatQuery)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            if chats.isEmpty {
                Text(ui.chatQuery.isEmpty ? "No chats yet" : "No chats match")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let also = alsoListed
                ScrollViewReader { proxy in
                    ScrollView {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(handoff.profiles, id: \.path) { profile in
                                    let section = chats.filter { $0.profile == profile }
                                    if !section.isEmpty {
                                        Text("\(profile.name)  \(section.count)")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 8)
                                            .padding(.top, 8)
                                        ForEach(section) { chat in
                                            ChatRow(chat: chat, alsoIn: also[chat.id] ?? [],
                                                    selected: chat.id == ui.chatID, now: context.date)
                                                .id(chat.id)
                                                .onTapGesture { ui.chatID = chat.id }
                                        }
                                    }
                                }
                            }
                            .padding(8)
                        }
                    }
                    .onChange(of: ui.chatID) { _, id in
                        if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var chatDetail: some View {
        if let chat = chats.first(where: { $0.id == ui.chatID }) {
            ChatDetailView(chat: chat, alsoIn: alsoListed[chat.id] ?? [], handoff: handoff)
                .id(chat.id)
        } else {
            Text(handoff.chats.isEmpty ? "No chats yet" : "Select a chat")
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            AgentDetailView(agent: agent, store: store, handoff: handoff)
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
            hint(ui.tab == .chats ? ["↑", "↓"] : ["J", "K"], "move")
            hint(["O"], "open chat")
            if ui.tab != .chats { hint(["E"], "clear") }
            if handoff.profiles.count > 1 { hint(["C"], "continue in other profile") }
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
            StatusTile(state: agent.displayState, size: 20, symbol: agent.waits.isEmpty ? nil : "hourglass")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.label)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if agent.isPinned {
                        Image(systemName: "pin.fill").font(.system(size: 9.5)).foregroundStyle(.secondary).help("Pinned")
                    }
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

/// A chat in the Chats tab: its title, folder and when it was last active.
struct ChatRow: View {
    let chat: ClaudeChat
    /// Other profiles that list the same chat.
    let alsoIn: [String]
    let selected: Bool
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(chat.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(chat.folder).lineLimit(1)
                Text("·")
                Text(shortAgo(chat.lastActivity, now: now))
                if !alsoIn.isEmpty {
                    Image(systemName: "arrow.triangle.swap")
                        .font(.system(size: 9, weight: .semibold))
                        .help("Also in \(alsoIn.joined(separator: ", "))")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.17) : .clear))
        .contentShape(Rectangle())
    }
}

/// A chosen chat from the Chats tab: open it, or continue it in another Claude profile.
struct ChatDetailView: View {
    let chat: ClaudeChat
    let alsoIn: [String]
    @ObservedObject var handoff: Handoff

    private var targets: [ClaudeProfile] { handoff.profiles.filter { $0 != chat.profile } }

    private var active: String {
        let ago = shortAgo(chat.lastActivity)
        return ago == "now" ? "active just now" : "active \(ago) ago"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(chat.title).font(.system(size: 19, weight: .bold)).lineLimit(2)
                        Spacer()
                        Button { handoff.open(chat) } label: {
                            Label("Open in \(chat.profile.name)", systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        ForEach(targets, id: \.path) { target in
                            Button { handoff.continueChat(chat, in: target) } label: {
                                Label("Continue in \(target.name)", systemImage: "arrow.triangle.swap")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    Text("In \(chat.profile.name) · \(chat.cwd.abbreviatingHome) · \(active)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(chat.cwd)
                }
                if let target = targets.first {
                    Label(alsoIn.isEmpty
                          ? "Continue in \(target.name) lists this chat there and opens it, with the whole conversation, on that app's account. If \(target.name) hasn't loaded it yet, it restarts first."
                          : "Also listed in \(alsoIn.joined(separator: ", ")). Continue in \(target.name) opens it there with everything said here so far.",
                          systemImage: "info.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AgentDetailView: View {
    let agent: Agent
    @ObservedObject var store: AgentStore
    @ObservedObject var handoff: Handoff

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
                if !agent.waits.isEmpty {
                    callout(waitDetail, systemImage: "hourglass", tint: Color.primary)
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
                StateBadge(state: agent.displayState, label: agent.waits.isEmpty ? nil : "Waiting")
                Spacer()
                if agent.hostApp != nil {
                    Button { store.open(agent.id) } label: {
                        Label("Open chat", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                continueButton
                Button { store.togglePin(agent.id) } label: {
                    Label(agent.isPinned ? "Unpin" : "Pin", systemImage: agent.isPinned ? "pin.slash" : "pin")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(agent.isPinned ? "Stop always listing it" : "Always list it on the strip, under Pinned")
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

    /// Moves a Claude app chat to another Claude profile (another account) and opens it there.
    @ViewBuilder
    private var continueButton: some View {
        let targets = handoff.targets(for: agent)
        if targets.count == 1 {
            Button { handoff.continueChat(agent.id, in: targets[0]) } label: {
                Label(Handoff.label(targets), systemImage: "arrow.triangle.swap")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Lists the chat in \(targets[0].name) and opens it there, restarting that app if it has to")
        } else if targets.count > 1 {
            Menu {
                ForEach(targets, id: \.path) { target in
                    Button(target.name) { handoff.continueChat(agent.id, in: target) }
                }
            } label: {
                Label("Continue in…", systemImage: "arrow.triangle.swap")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()
        }
    }

    /// Its turn ended with work still running; it picks up again by itself when that finishes.
    private var waitDetail: String {
        let items = agent.waits.map { wait -> String in
            switch wait.kind {
            case .chat: return "the “\(wait.label)” chat"
            case .checkIn: return "a check-in at \(wait.until.addingTimeInterval(-BackgroundWork.checkInGrace).formatted(date: .omitted, time: .shortened))"
            default: return wait.label
            }
        }
        return "Not finished yet. It picks up again by itself when this is done:\n" + items.map { "• \($0)" }.joined(separator: "\n")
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

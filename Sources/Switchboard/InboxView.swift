import AppKit
import SwiftUI

@MainActor
final class InboxUI: ObservableObject {
    enum Tab: Hashable { case inbox, all }
    @Published var tab: Tab = .inbox
    @Published var replyText = ""
    /// Bumped to move keyboard focus into the reply field.
    @Published var focusReply = 0
}

struct InboxActions {
    var talk: () -> Void
    var connectHooks: () -> Void
    var menu: () -> Void
}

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
        .overlay(alignment: .bottom) {
            if let pending = store.pending {
                PendingBanner(pending: pending)
                    .padding(.bottom, 46)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let toast = store.toast {
                ToastView(message: toast).padding(.top, 64).transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.pending?.id)
        .animation(.easeOut(duration: 0.18), value: store.toast)
        .frame(minWidth: 860, minHeight: 540)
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
            if !store.tmuxInstalled {
                Label("tmux not installed", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
            }
            Button(action: actions.talk) {
                Label("Talk", systemImage: "text.bubble")
            }
            .buttonStyle(.bordered)
            .help("Talk to your agents (double-tap ⌥ or ⌃⌥Space)")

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
                    Text(ui.tab == .inbox ? "Questions and finished work show up here." : "Run claude or codex inside tmux.")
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
            AgentDetailView(agent: agent, store: store, ui: ui)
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
            hint(["1–9"], "answer")
            hint(["R"], "reply")
            hint(["E"], "clear")
            hint(["O"], "open in Terminal")
            hint(["esc"], "undo")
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
                    if let host = agent.hostApp {
                        HostTag(name: host.name)
                    } else if !agent.canReply {
                        Image(systemName: "eye")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .help("Read-only: not running in tmux")
                    }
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
    @ObservedObject var ui: InboxUI
    @FocusState private var replyFocused: Bool

    private let keys: [(String, String)] = [("⏎", "Enter"), ("esc", "Escape"), ("↑", "Up"), ("↓", "Down"),
                                            ("tab", "Tab"), ("y", "y"), ("n", "n")]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if agent.state == .needsYou, let notice = agent.notice {
                        Label(notice, systemImage: "hand.raised.fill")
                            .font(.system(size: 13, weight: .medium))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(AgentState.needsYou.color.opacity(0.14)))
                    }
                    if agent.state == .needsYou, let question = agent.question {
                        questionView(question)
                    }
                    if let note = agent.note {
                        Label(note, systemImage: "note.text")
                            .font(.system(size: 13, weight: .medium))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(AgentState.marked.color.opacity(0.14)))
                    }
                    if agent.state != .needsYou, let message = agent.lastMessage {
                        finishedView(message)
                    }
                    if agent.canReply && !agent.screen.isEmpty {
                        TerminalExcerpt(screen: agent.screen)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            replyBar.padding(14)
        }
        .onChange(of: ui.focusReply) { _, _ in replyFocused = true }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(agent.label).font(.system(size: 19, weight: .bold))
                StateBadge(state: agent.displayState)
                Spacer()
                if agent.canReply || agent.hostApp != nil {
                    Button { store.open(agent.id) } label: {
                        Label(agent.hostApp.map { "Open in \($0.name)" } ?? "Open in Terminal",
                              systemImage: agent.canReply ? "terminal" : "arrow.up.forward.app")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if agent.inInbox {
                    Button { store.clear(agent.id) } label: {
                        Label("Clear", systemImage: "checkmark")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Text("\(agent.kind.displayName) · \(agent.cwd.abbreviatingHome)")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(agent.cwd)
        }
    }

    private func questionView(_ question: AgentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.text)
                .font(.system(size: 16, weight: .semibold))
                .textSelection(.enabled)
            ForEach(question.options) { option in
                Button { store.answer(agent.id, option: option) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        KeyCap(key: "\(option.number)")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(.system(size: 13, weight: .medium))
                            if let detail = option.detail {
                                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!agent.canReply)
            }
        }
    }

    private func finishedView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(agent.state == .done ? "FINISHED" : "LAST REPLY")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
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

    @ViewBuilder
    private var replyBar: some View {
        if agent.canReply {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Reply to \(agent.label)…", text: $ui.replyText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .lineLimit(1...6)
                        .focused($replyFocused)
                        .onSubmit(send)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
                    Button("Send", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(ui.replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack(spacing: 5) {
                    Text("Send key").font(.system(size: 11)).foregroundStyle(.secondary)
                    ForEach(keys, id: \.1) { key in
                        Button(key.0) { store.sendKey(agent.id, key.1) }
                            .buttonStyle(KeyButtonStyle())
                    }
                    Spacer()
                    if agent.state == .done {
                        Button("Continue") { store.reply(agent.id, text: "Continue") }
                            .buttonStyle(KeyButtonStyle())
                    }
                }
            }
        } else {
            if let host = agent.hostApp {
                HStack(spacing: 10) {
                    Label("This agent runs in \(host.name). Answer it there.", systemImage: "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open \(host.name)") { store.open(agent.id) }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                Label("This agent isn't running in tmux, so Switchboard can show it but can't type into it. Answer in its own terminal, or start agents from Talk so they run in tmux.",
                      systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func send() {
        let text = ui.replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        store.reply(agent.id, text: text)
        ui.replyText = ""
        replyFocused = false
    }
}

struct TerminalExcerpt: View {
    let screen: String

    private var tail: String {
        var lines = screen.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.suffix(24).joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("TERMINAL")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Circle().fill(AgentState.done.color).frame(width: 5, height: 5)
                Text("live").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(tail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(white: 0.86))
                    .lineSpacing(1.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 0.07, green: 0.08, blue: 0.10)))
        }
    }
}

struct SetupView: View {
    @ObservedObject var store: AgentStore
    let actions: InboxActions
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Put your agents on the board")
                        .font(.system(size: 24, weight: .bold))
                    Text("Three steps. After that, agents show up here on their own.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }

                step(1, done: store.tmuxInstalled, title: "Install tmux",
                     detail: "Switchboard types answers into agents through tmux, so agents need to run inside it.") {
                    if !store.tmuxInstalled {
                        HStack(spacing: 8) {
                            Text("brew install tmux")
                                .font(.system(size: 12, design: .monospaced))
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
                            Button(copied ? "Copied" : "Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("brew install tmux", forType: .string)
                                copied = true
                            }
                            .controlSize(.small)
                        }
                    }
                }

                step(2, done: store.hooksInstalled.claude, title: "Connect hooks",
                     detail: "Claude Code and Codex report questions and finished work the moment they happen. Optional, but sharper than screen-reading alone.") {
                    if !store.hooksInstalled.claude {
                        Button("Connect hooks", action: actions.connectHooks).controlSize(.small)
                    }
                }

                step(3, done: false, title: "Start an agent",
                     detail: "Double-tap ⌥ (or press ⌃⌥Space), type a task and press Return. Or run claude or codex in any tmux session.") {
                    Button("Open Talk", action: actions.talk).controlSize(.small)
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
                Circle().fill(done ? AgentState.done.color : Color.primary.opacity(0.08))
                if done {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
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

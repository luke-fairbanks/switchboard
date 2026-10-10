import AppKit
import Combine
import SwiftUI

enum RouteTarget: Hashable {
    case agent(String)
    case newAgent
}

/// Picks the agent a request most likely belongs to, by word overlap with its folder and recent output.
enum RouteRanker {
    private static let stopwords: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "into", "your",
                                                 "you", "can", "please", "add", "make", "fix", "now", "then", "it's"]

    static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 && !stopwords.contains($0) })
    }

    static func score(_ request: String, _ agent: Agent) -> Double {
        let words = tokens(request)
        guard !words.isEmpty else { return 0 }
        let lower = request.lowercased()
        var score = 0.0
        if lower.contains(agent.folder.lowercased()) && agent.folder.count >= 3 { score += 4 }
        if lower.contains(agent.label.lowercased()) { score += 6 }
        score += 2.5 * Double(words.intersection(tokens(agent.folder)).count)
        let context = [agent.question?.text, agent.notice, agent.lastMessage.map { String($0.prefix(2000)) },
                       String(agent.screen.suffix(1500))].compactMap { $0 }.joined(separator: " ")
        score += Double(words.intersection(tokens(context)).count)
        if agent.state == .needsYou { score += 0.4 }
        return score
    }

    static func rank(_ request: String, _ agents: [Agent]) -> [(agent: Agent, score: Double)] {
        agents
            .filter(\.canReply)
            .map { ($0, score(request, $0)) }
            .sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.0.lastChange > b.0.lastChange }
    }
}

@MainActor
final class RouterModel: ObservableObject {
    @Published var text = "" { didSet { if !userPicked { selection = bestIndex } } }
    @Published var selection = 0
    @Published var kind: AgentKind
    @Published var folder: String
    @Published var sending = false
    let kinds: [AgentKind]
    private var userPicked = false
    private let store: AgentStore

    init(store: AgentStore) {
        self.store = store
        let available = AgentKind.launchable
        kinds = available
        let savedKind = UserDefaults.standard.string(forKey: "newAgentKind").flatMap(AgentKind.init(rawValue:))
        kind = savedKind.flatMap { available.contains($0) ? $0 : nil } ?? available.first ?? .claude
        let mostRecent = store.agents.max { $0.lastChange < $1.lastChange }?.cwd
        folder = UserDefaults.standard.string(forKey: "newAgentFolder") ?? mostRecent ?? NSHomeDirectory()
        selection = bestIndex
    }

    var ranked: [(agent: Agent, score: Double)] { Array(RouteRanker.rank(text, store.agents).prefix(5)) }

    var targets: [RouteTarget] { ranked.map { .agent($0.agent.id) } + [.newAgent] }

    /// The best-matching agent when the request clearly points at one, otherwise a new agent.
    private var bestIndex: Int {
        if let top = ranked.first, top.score >= 2 { return 0 }
        return ranked.count
    }

    func move(_ delta: Int) {
        userPicked = true
        selection = max(0, min(targets.count - 1, selection + delta))
    }

    func cycleKind() {
        guard let i = kinds.firstIndex(of: kind), kinds.count > 1 else { return }
        kind = kinds[(i + 1) % kinds.count]
        UserDefaults.standard.set(kind.rawValue, forKey: "newAgentKind")
    }

    func setFolder(_ path: String) {
        folder = path
        UserDefaults.standard.set(path, forKey: "newAgentFolder")
    }

    func send(onCommit: @escaping () -> Void) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !sending else { return }
        let target = targets.indices.contains(selection) ? targets[selection] : .newAgent
        switch target {
        case .agent(let id):
            store.reply(id, text: request, onCommit: onCommit)
        case .newAgent:
            guard kinds.contains(kind) else {
                store.showToast("No agent CLI found. Install claude or codex first.")
                return
            }
            store.startAgent(kind: kind, cwd: folder, prompt: request, onCommit: onCommit)
        }
        sending = true
    }
}

final class RouterPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The Talk panel: type a request, Switchboard sends it to the right agent or starts a new one.
@MainActor
final class RouterController: NSObject, NSWindowDelegate {
    private let store: AgentStore
    private var panel: RouterPanel?
    private var model: RouterModel?
    private var keyMonitor: Any?
    private var choosingFolder = false

    init(store: AgentStore) {
        self.store = store
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() {
        isVisible ? close() : open()
    }

    func open() {
        let model = RouterModel(store: store)
        self.model = model
        let panel = RouterPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        let host = NSHostingController(rootView: RouterView(model: model, store: store,
                                                           chooseFolder: { [weak self] in self?.chooseFolder() },
                                                           send: { [weak self] in self?.send() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        position(panel)
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func close() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        if model?.sending == true, store.pending != nil { store.commitPending() }
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        // Clicking elsewhere dismisses the panel, except while a folder picker is up.
        guard !choosingFolder else { return }
        close()
    }

    func windowDidResize(_ notification: Notification) {
        if let panel { position(panel) }
    }

    private func position(_ panel: NSPanel) {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * 0.72 - size.height))
        panel.invalidateShadow()
    }

    private func send() {
        model?.send { [weak self] in self?.close() }
    }

    private func chooseFolder() {
        guard let model else { return }
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.allowsMultipleSelection = false
        open.directoryURL = URL(fileURLWithPath: model.folder)
        open.prompt = "Use Folder"
        choosingFolder = true
        NSApp.activate(ignoringOtherApps: true)
        if open.runModal() == .OK, let url = open.url { model.setFolder(url.path) }
        choosingFolder = false
        panel?.makeKeyAndOrderFront(nil)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let model = self.model, event.window === self.panel else { return event }
                switch event.keyCode {
                case 53: // escape
                    if model.sending, let undone = self.store.undo() {
                        model.sending = false
                        if case .text(let text) = undone.payload { model.text = text }
                    } else {
                        self.close()
                    }
                    return nil
                case 125: model.move(1); return nil   // down
                case 126: model.move(-1); return nil  // up
                case 48: model.cycleKind(); return nil // tab
                default:
                    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "o" {
                        self.chooseFolder()
                        return nil
                    }
                    return event
                }
            }
        }
    }
}

struct RouterView: View {
    @ObservedObject var model: RouterModel
    @ObservedObject var store: AgentStore
    let chooseFolder: () -> Void
    let send: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                TextField("What do you need?", text: $model.text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($focused)
                    .onSubmit(send)
                    .disabled(model.sending)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Divider()

            if model.sending, let pending = store.pending {
                HStack {
                    PendingBanner(pending: pending)
                    Spacer()
                }
                .padding(14)
            } else {
                VStack(spacing: 2) {
                    ForEach(Array(model.targets.enumerated()), id: \.element) { index, target in
                        targetRow(target, selected: index == model.selection)
                            .onTapGesture {
                                model.selection = index
                                send()
                            }
                    }
                }
                .padding(8)
            }

            Divider()

            HStack(spacing: 14) {
                hint("↑↓", "choose")
                hint("⏎", "send")
                hint("tab", "agent type")
                hint("⌘O", "folder")
                hint("esc", model.sending ? "undo" : "close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .frame(width: 640)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
        .onAppear { focused = true }
    }

    @ViewBuilder
    private func targetRow(_ target: RouteTarget, selected: Bool) -> some View {
        HStack(spacing: 10) {
            switch target {
            case .agent(let id):
                if let agent = store.agent(id) {
                    StatusTile(state: agent.displayState, size: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.label).font(.system(size: 13, weight: .semibold))
                        Text(agent.summary).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(agent.cwd.abbreviatingHome).font(.system(size: 11)).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.head).frame(maxWidth: 240, alignment: .trailing)
                }
            case .newAgent:
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                Text("New \(model.kind.displayName) agent").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(action: chooseFolder) {
                    Label(model.folder.abbreviatingHome, systemImage: "folder")
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 260, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            KeyCap(key: key)
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

import AppKit
import Combine
import SwiftUI

final class EdgePanel: NSPanel {
    /// Only while you type a note: the strip takes keyboard focus like Spotlight does,
    /// without activating Switchboard, then hands it back.
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
}

/// Reports when a strip panel loses keyboard focus (you clicked elsewhere mid-note).
final class FocusWatcher: NSObject, NSWindowDelegate {
    var onResignKey: (() -> Void)?
    func windowDidResignKey(_ notification: Notification) { onResignKey?() }
}

/// Pointer height on screen as a drag of the whole strip begins, moves and ends.
enum StripDrag {
    case began(CGFloat)
    case moved(CGFloat)
    case ended(CGFloat)
}

final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    var onRightClick: (() -> Void)?
    /// Whether a press at this screen point lands on the open strip, so it may start a drag.
    var canDrag: ((NSPoint) -> Bool)?
    var onDrag: ((StripDrag) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick { onRightClick() } else { super.rightMouseDown(with: event) }
    }

    /// Press and move to slide the strip along the edge; press and release in place to click as usual.
    /// Handled here rather than with a SwiftUI gesture because the strip's panel never becomes key.
    override func mouseDown(with event: NSEvent) {
        guard let window, let onDrag else { return super.mouseDown(with: event) }
        // Each event's own position, in screen coordinates. The panel moves during the drag, so this
        // is converted with the window's frame as it is when the event arrives.
        func screenPoint(_ e: NSEvent) -> NSPoint { window.convertPoint(toScreen: e.locationInWindow) }
        let start = screenPoint(event)
        guard canDrag?(start) == true else { return super.mouseDown(with: event) }
        var dragging = false
        var release: NSEvent?
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                           mode: .eventTracking) { next, stop in
            guard let next else { return }
            let point = screenPoint(next)
            if next.type == .leftMouseUp {
                release = next
                if dragging { onDrag(.ended(point.y)) }
                stop.pointee = true
                return
            }
            if !dragging, hypot(point.x - start.x, point.y - start.y) >= 4 {
                dragging = true
                NSCursor.closedHand.push()
                onDrag(.began(start.y))
            }
            if dragging { onDrag(.moved(point.y)) }
        }
        if dragging {
            NSCursor.pop()
            return
        }
        // A click: hand SwiftUI the press with the release queued right behind it.
        if let release { NSApp.postEvent(release, atStart: true) }
        super.mouseDown(with: event)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Sizes shared by the SwiftUI pill and the panel/hover geometry in the controller.
enum EdgeMetrics {
    static let compactWidth: CGFloat = 20
    static let expandedWidth: CGFloat = 320
    /// Flush to the screen edge.
    static let edgeInset: CGFloat = 0
    static let shadowPad: CGFloat = 32
    /// One tally mark per row on the closed tab.
    static let compactRow: CGFloat = 10
    static let expandedRow: CGFloat = 48
    static let compactPad: CGFloat = 10
    static let header: CGFloat = 60
    static let sectionHeader: CGFloat = 26

    static func compactHeight(_ rows: Int) -> CGFloat { compactPad * 2 + CGFloat(max(rows, 1)) * compactRow }
    static func expandedHeight(_ rows: Int, sections: Int = 0) -> CGFloat {
        header + CGFloat(max(rows, 1)) * expandedRow + CGFloat(sections) * sectionHeader + compactPad
    }

    static let expand = Animation.spring(response: 0.38, dampingFraction: 0.84)
}

/// Which agents the strip lists, and in what order, given how many rows fit on the display.
/// Shared by the view and the keyboard so both agree on what's on screen.
struct StripLayout {
    /// Chats you pinned, oldest pin first, whatever their state: always listed while the strip is
    /// open, and on the closed tab too while they need you, finished or are working.
    let pinned: [Agent]
    /// What the closed tab shows: agents that need you, finished, or are working. Idle and snoozed
    /// ones stay out, and pinned ones are listed under Pinned instead.
    let active: [Agent]
    /// Active agents that fit; when they don't all fit, the last slot becomes "+N more".
    let rows: [Agent]
    let hidden: Int
    /// Chats you marked unread (and didn't snooze): listed only while the strip is open.
    let marked: [Agent]
    let hiddenMarked: Int

    @MainActor
    init(store: AgentStore, maxRows: Int) {
        pinned = store.agents.filter(\.isPinned).sorted { ($0.pinnedAt ?? .distantPast) < ($1.pinnedAt ?? .distantPast) }
        active = store.byPriority.filter { !$0.isPinned && ![.idle, .marked].contains($0.displayState) && !$0.isSnoozed }
        let allMarked = store.agents.filter { !$0.isPinned && $0.displayState == .marked && !$0.isSnoozed }
            .sorted { $0.lastChange > $1.lastChange }
        // Pinned chats come first and always get their rows.
        let budget = max(2, maxRows - pinned.count)
        rows = active.count > budget ? Array(active.prefix(budget - 1)) : active
        hidden = active.count - rows.count
        let room = budget - (active.isEmpty ? 1 : rows.count + (hidden > 0 ? 1 : 0))
        marked = allMarked.count > room ? Array(allMarked.prefix(max(0, room - 1))) : allMarked
        hiddenMarked = room > 0 ? allMarked.count - marked.count : 0
    }

    var waiting: [Agent] { rows.filter { $0.displayState == .needsYou || $0.displayState == .done } }
    var working: [Agent] { rows.filter { $0.displayState == .working } }
    /// Rows in the order they appear, for the keyboard.
    var ordered: [Agent] { pinned + waiting + working + marked }

    /// Nothing going on: listed only while the strip is open.
    static func isQuiet(_ agent: Agent) -> Bool {
        [.idle, .marked].contains(agent.displayState) || agent.isSnoozed
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}

@MainActor
final class EdgeToolbarModel: ObservableObject {
    @Published var expanded = false
    @Published var onLeft: Bool
    /// Bumped when something new starts waiting, to draw the eye.
    @Published var nudge = 0
    /// Rows that fit on this display; extra agents fold into a "+N more" row.
    @Published var maxRows = 99
    /// The agent whose note is being typed on this strip, and the text so far.
    @Published var editingID: String?
    @Published var draft = ""
    /// Opened from the keyboard (double-tap ⌥): arrow keys move `selection`.
    @Published var keyboard = false
    @Published var selection: String?

    init(onLeft: Bool) {
        self.onLeft = onLeft
    }
}

/// A pill of status dots on the edge of every display. It sits still until you need it,
/// opens on hover to show who's waiting and for how long, and opens the Inbox on click.
@MainActor
final class EdgeToolbarController {
    /// One panel per display, so the toolbar is reachable wherever you're working.
    private final class Strip {
        let id: CGDirectDisplayID
        let panel: EdgePanel
        let model: EdgeToolbarModel
        var enteredAt: Date?
        var leftAt: Date?
        let focus = FocusWatcher()

        init(id: CGDirectDisplayID, panel: EdgePanel, model: EdgeToolbarModel) {
            self.id = id
            self.panel = panel
            self.model = model
        }
    }

    private(set) var onLeft = UserDefaults.standard.bool(forKey: "toolbarOnLeft")
    private(set) var isVisible = false
    private let store: AgentStore
    private let handoff: Handoff
    private let onSelect: (String) -> Void
    private let menu: () -> NSMenu
    private let openAll: () -> Void
    /// Opens the Notes window.
    var openNotes: (() -> Void)?
    /// Vertical offset from the middle of each display, set by dragging the strip's header.
    private var offsets: [CGDirectDisplayID: CGFloat] = [:]
    private var drag: (id: CGDirectDisplayID, mouseY: CGFloat, startOffset: CGFloat)?
    /// The strip stays open while its menu is up, even though the pointer is over the menu.
    private var menuOpen = false
    private var strips: [CGDirectDisplayID: Strip] = [:]
    private var hoverTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    /// Agents with a dot on the closed strip (needs you, finished, working).
    private var activeCount = 0
    /// Rows listed only while the strip is open: chats marked unread, and quiet pinned ones.
    private var markedCount = 0
    /// Section names in the open panel ("Pinned", "Working", "Marked unread").
    private var sectionCount = 0
    private var waitingCount = 0
    private var forceExpanded = false

    init(store: AgentStore, handoff: Handoff, onSelect: @escaping (String) -> Void, menu: @escaping () -> NSMenu,
         openAll: @escaping () -> Void) {
        self.store = store
        self.handoff = handoff
        self.onSelect = onSelect
        self.menu = menu
        self.openAll = openAll
        let saved = UserDefaults.standard.dictionary(forKey: "stripOffsets") as? [String: Double] ?? [:]
        for (key, value) in saved { if let id = CGDirectDisplayID(key) { offsets[id] = value } }

        store.$agents
            .receive(on: RunLoop.main)
            .sink { [weak self] agents in self?.agentsChanged(agents) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncScreens() }
            .store(in: &cancellables)
    }

    func show() {
        UserDefaults.standard.set(false, forKey: "toolbarHidden")
        isVisible = true
        syncScreens()
        // Hover is read from the pointer position, so the panel can ignore clicks while collapsed
        // and never blocks the windows underneath its transparent area.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer?.invalidate()
        hoverTimer = timer
    }

    func hide() {
        UserDefaults.standard.set(true, forKey: "toolbarHidden")
        isVisible = false
        hoverTimer?.invalidate()
        hoverTimer = nil
        strips.values.forEach { $0.panel.orderOut(nil) }
    }

    func toggleSide() {
        onLeft.toggle()
        UserDefaults.standard.set(onLeft, forKey: "toolbarOnLeft")
        layoutAll()
    }

    /// Debug: drag the main display's strip by `dy` points (positive is down), bypassing the mouse.
    func debugDrag(by dy: CGFloat) {
        guard let id = NSScreen.screens.first?.displayID else { return }
        let y = NSEvent.mouseLocation.y
        dragged(id, .began(y))
        dragged(id, .moved(y - dy / 2))
        dragged(id, .ended(y - dy))
    }

    /// Debug: drives the real press → drag → release path on the main display's strip, using
    /// pointer warps and events posted to the app's own queue (no Accessibility permission needed).
    /// With `dy == 0` it's a click on the first row instead. Everything is scheduled with run-loop
    /// timers, which keep firing inside the drag's tracking loop (main-queue blocks would not).
    func debugMouse(dy: CGFloat) {
        func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
            let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { block() } }
            RunLoop.main.add(timer, forMode: .common)
        }
        after(0.05) { [self] in
            guard let id = NSScreen.screens.first?.displayID, let strip = strips[id], let screen = screen(id) else { return }
            setForceExpanded(true)
            let pill = pillRect(screen, id: id, left: strip.model.onLeft, expanded: true)
            let start = NSPoint(x: pill.midX - 40,
                                y: dy == 0 ? pill.maxY - EdgeMetrics.header - EdgeMetrics.expandedRow / 2 : pill.maxY - 28)
            let original = NSEvent.mouseLocation
            let panel = strip.panel
            let top = NSScreen.screens[0].frame.maxY
            func warp(_ p: NSPoint) { CGWarpMouseCursorPosition(CGPoint(x: p.x, y: top - p.y)) }
            func event(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: p), modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            }
            // A warp takes a moment to land, so each event follows its warp by 20 ms.
            warp(start)
            after(0.15) {
                let steps = 12
                if dy != 0 {
                    for i in 1...steps {
                        let p = NSPoint(x: start.x, y: start.y - dy * CGFloat(i) / CGFloat(steps))
                        after(0.04 * Double(i)) { warp(p) }
                        after(0.04 * Double(i) + 0.02) {
                            if let e = event(.leftMouseDragged, p) { NSApp.postEvent(e, atStart: false) }
                        }
                    }
                }
                after(0.04 * Double(steps + 1)) {
                    if let e = event(.leftMouseUp, NSPoint(x: start.x, y: start.y - dy)) { NSApp.postEvent(e, atStart: false) }
                    after(0.4) {
                        warp(original)
                        self.setForceExpanded(false)
                    }
                }
                if let down = event(.leftMouseDown, start) { panel.sendEvent(down) }
            }
        }
    }

    /// Debug: hold every strip open (or release it).
    func setForceExpanded(_ on: Bool) {
        forceExpanded = on
        strips.values.forEach { setExpanded($0, on) }
    }

    private func agentsChanged(_ agents: [Agent]) {
        // Marked-unread chats are reminders, not alerts: they don't nudge.
        let waiting = agents.filter { ($0.displayState == .needsYou || $0.displayState == .done) && !$0.isSnoozed }.count
        if waiting > waitingCount { strips.values.forEach { $0.model.nudge += 1 } }
        waitingCount = waiting
        let active = agents.filter { ![.idle, .marked].contains($0.displayState) && !$0.isSnoozed }.count
        let markedOnly = agents.filter { !$0.isPinned && $0.displayState == .marked && !$0.isSnoozed }.count
        let marked = markedOnly + agents.filter { $0.isPinned && StripLayout.isQuiet($0) }.count
        let pinned = agents.contains(where: \.isPinned)
        let waitingUnpinned = agents.contains { !$0.isPinned && [.needsYou, .done].contains($0.displayState) && !$0.isSnoozed }
        let sections = (agents.contains { !$0.isPinned && $0.displayState == .working && !$0.isSnoozed } ? 1 : 0)
            + (markedOnly > 0 ? 1 : 0) + (pinned ? 1 : 0) + (pinned && waitingUnpinned ? 1 : 0)
        if active != activeCount || marked != markedCount || sections != sectionCount {
            (activeCount, markedCount, sectionCount) = (active, marked, sections)
            layoutAll()
        }
    }

    // MARK: Screens

    /// Adds a strip for each new display and removes strips for displays that went away.
    private func syncScreens() {
        let current = Set(NSScreen.screens.compactMap(\.displayID))
        for (id, strip) in strips where !current.contains(id) {
            strip.panel.orderOut(nil)
            strips.removeValue(forKey: id)
        }
        for id in current where strips[id] == nil {
            strips[id] = makeStrip(id)
        }
        layoutAll()
        if isVisible { strips.values.forEach { $0.panel.orderFrontRegardless() } }
    }

    private func makeStrip(_ id: CGDirectDisplayID) -> Strip {
        let model = EdgeToolbarModel(onLeft: onLeft)
        let panel = EdgePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the pill draws its own shadow so it animates with it
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        let view = EdgeToolbarView(store: store, handoff: handoff, model: model, onSelect: onSelect,
                                   onMenu: { [weak self] in self?.showMenu() },
                                   onMore: openAll,
                                   onNotes: { [weak self] in self?.openNotes?() },
                                   onEditNote: { [weak self] agentID in self?.beginNote(agentID, display: id) },
                                   onFinishNote: { [weak self] save in self?.endNote(display: id, save: save) },
                                   onSnooze: { [weak self] agentID in self?.showSnoozeMenu(agentID, display: id) },
                                   onHandoff: { [weak self] agentID in self?.handOff(agentID, display: id) })
        let host = FirstClickHostingView(rootView: view)
        host.onRightClick = { [weak self] in self?.showMenu() }
        host.canDrag = { [weak self, weak model] point in
            guard let self, let model, model.expanded, let screen = self.screen(id) else { return false }
            return self.pillRect(screen, id: id, left: model.onLeft, expanded: true).contains(point)
        }
        host.onDrag = { [weak self] phase in self?.dragged(id, phase) }
        panel.contentView = host
        let strip = Strip(id: id, panel: panel, model: model)
        strip.focus.onResignKey = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let strip = self.strips[id] else { return }
                self.endNote(display: id, save: true)
                self.endKeyboard(strip)
            }
        }
        panel.delegate = strip.focus
        return strip
    }

    // MARK: Keyboard

    private var keyMonitor: Any?

    /// Double-tap ⌥: opens the strip on the display with the pointer, for the keyboard.
    /// ↑↓ (or J/K) choose, Return opens the chat, N edits a note, S snoozes, E marks finished work
    /// as seen, C continues a Claude chat in another Claude profile, Esc closes.
    func toggleKeyboard() {
        if let open = strips.values.first(where: { $0.model.keyboard }) {
            endKeyboard(open)
            return
        }
        if !isVisible { show() }
        let pointer = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        guard let id = pointer?.displayID ?? NSScreen.screens.first?.displayID, let strip = strips[id] else { return }
        strip.model.keyboard = true
        strip.model.selection = layout(strip).ordered.first?.id
        setExpanded(strip, true)
        strip.panel.acceptsKey = true
        strip.panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    private func endKeyboard(_ strip: Strip) {
        guard strip.model.keyboard else { return }
        strip.model.keyboard = false
        strip.model.selection = nil
        guard strip.model.editingID == nil else { return }
        strip.panel.acceptsKey = false
        if strip.panel.isKeyWindow {
            strip.panel.orderOut(nil)
            strip.panel.orderFrontRegardless()
        }
        // It closes on the next hover check unless the pointer is over it.
    }

    private func layout(_ strip: Strip) -> StripLayout {
        StripLayout(store: store, maxRows: strip.model.maxRows)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self,
                      let strip = self.strips.values.first(where: { $0.panel === event.window && $0.model.keyboard }),
                      strip.model.editingID == nil else { return event }
                return self.handleKey(event, on: strip) ? nil : event
            }
        }
    }

    private func handleKey(_ event: NSEvent, on strip: Strip) -> Bool {
        let rows = layout(strip).ordered
        let index = strip.model.selection.flatMap { id in rows.firstIndex { $0.id == id } }
        func move(_ delta: Int) {
            guard !rows.isEmpty else { return }
            let next = index.map { $0 + delta } ?? (delta > 0 ? 0 : rows.count - 1)
            strip.model.selection = rows[max(0, min(rows.count - 1, next))].id
        }
        let selected = index.map { rows[$0] }
        switch event.keyCode {
        case 125: move(1); return true                     // down
        case 126: move(-1); return true                    // up
        case 36, 76:                                       // return, enter
            if let selected {
                endKeyboard(strip)
                onSelect(selected.id)
            }
            return true
        case 53: endKeyboard(strip); return true           // escape
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "j": move(1)
        case "k": move(-1)
        case "n":
            guard let selected else { return true }
            beginNote(selected.id, display: strip.id)
        case "s":
            guard let selected else { return true }
            showSnoozeMenu(selected.id, display: strip.id)
        case "e":
            guard let selected, selected.displayState == .done else { return true }
            move(1)
            store.clear(selected.id)
        case "p":
            guard let selected else { return true }
            store.togglePin(selected.id)
        case "c":
            guard let selected, !handoff.targets(for: selected).isEmpty else { return true }
            endKeyboard(strip)
            handOff(selected.id, display: strip.id)
        default: return false
        }
        return true
    }

    // MARK: Snooze

    /// Hides a chat until a time you pick; it comes back with a nudge and a notification, or sooner
    /// if it needs you or finishes.
    func showSnoozeMenu(_ agentID: String, display: CGDirectDisplayID) {
        let menu = NSMenu()
        menu.addItem(NSMenuItem.sectionHeader(title: "Bring it back"))
        for (title, date) in Self.snoozeChoices() {
            menu.addItem(ClosureMenuItem(title: title) { [weak self] in
                MainActor.assumeIsolated { self?.store.snooze(agentID, until: date) }
            })
        }
        if store.agent(agentID)?.displayState != .marked {
            menu.addItem(.separator())
            let footnote = NSMenuItem(title: "Sooner if it needs you or finishes", action: nil, keyEquivalent: "")
            footnote.isEnabled = false
            menu.addItem(footnote)
        }
        popUp(menu, on: display)
    }

    /// From the keyboard the pointer may be anywhere, so a row's menu opens over the strip.
    private func popUp(_ menu: NSMenu, on display: CGDirectDisplayID) {
        var point = NSEvent.mouseLocation
        if let panel = strips[display]?.panel, !panel.frame.contains(point) {
            point = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        }
        menuOpen = true
        menu.popUp(positioning: nil, at: point, in: nil)
        menuOpen = false
    }

    // MARK: Continue in another Claude profile

    /// Moves a Claude chat to another profile's app (another account) and opens it there; with
    /// several other profiles, asks which.
    func handOff(_ agentID: String, display: CGDirectDisplayID) {
        guard let agent = store.agent(agentID) else { return }
        let targets = handoff.targets(for: agent)
        if targets.count == 1 {
            handoff.continueChat(agentID, in: targets[0])
            return
        }
        guard !targets.isEmpty else { return }
        let menu = NSMenu()
        menu.addItem(NSMenuItem.sectionHeader(title: "Continue in"))
        for target in targets {
            menu.addItem(ClosureMenuItem(title: target.name) { [weak self] in
                MainActor.assumeIsolated { self?.handoff.continueChat(agentID, in: target) }
            })
        }
        popUp(menu, on: display)
    }

    static func snoozeChoices(now: Date = Date()) -> [(String, Date)] {
        let calendar = Calendar.current
        var choices: [(String, Date)] = [("In 1 hour", now.addingTimeInterval(3600)),
                                         ("In 3 hours", now.addingTimeInterval(3 * 3600))]
        if let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now),
           evening.timeIntervalSince(now) > 3600 {
            choices.append(("This evening, 6 PM", evening))
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) {
            choices.append(("Tomorrow, 9 AM", morning))
        }
        if let monday = calendar.nextDate(after: now, matching: DateComponents(hour: 9, minute: 0, weekday: 2),
                                          matchingPolicy: .nextTime),
           monday.timeIntervalSince(now) > 36 * 3600 {
            choices.append(("Monday, 9 AM", monday))
        }
        return choices
    }

    /// A small hop away from the edge on every display, to draw the eye.
    func nudge() {
        strips.values.forEach { $0.model.nudge += 1 }
    }

    // MARK: Notes

    /// Opens a note for typing in place, on the strip where it was clicked.
    func beginNote(_ agentID: String, display: CGDirectDisplayID) {
        guard let strip = strips[display] else { return }
        if strip.model.editingID != nil { endNote(display: display, save: true) }
        strip.model.draft = store.agent(agentID)?.note ?? ""
        strip.model.editingID = agentID
        strip.panel.acceptsKey = true
        strip.panel.makeKeyAndOrderFront(nil)
    }

    /// Saves (or drops) the note and hands keyboard focus back to the app you were in.
    func endNote(display: CGDirectDisplayID, save: Bool) {
        guard let strip = strips[display], let agentID = strip.model.editingID else { return }
        strip.model.editingID = nil
        if save { store.setNote(agentID, strip.model.draft) }
        guard !strip.model.keyboard else { return }  // keep the keyboard on the strip
        strip.panel.acceptsKey = false
        if strip.panel.isKeyWindow {
            strip.panel.orderOut(nil)
            strip.panel.orderFrontRegardless()
        }
    }

    /// Debug: start typing a note on the main display's strip.
    func debugEditNote(_ agentID: String) {
        guard let id = NSScreen.screens.first?.displayID else { return }
        setForceExpanded(true)
        beginNote(agentID, display: id)
    }

    var debugNoteState: [String: Any] {
        ["editing": strips.values.compactMap(\.model.editingID).first ?? "",
         "key": strips.values.contains { $0.panel.isKeyWindow },
         "keyboard": strips.values.contains { $0.model.keyboard },
         "selection": strips.values.compactMap(\.model.selection).first ?? "",
         "expanded": strips.values.contains { $0.model.expanded }]
    }

    /// Slides the strip along the edge while it's dragged; the spot is remembered per display.
    private func dragged(_ id: CGDirectDisplayID, _ phase: StripDrag) {
        guard let screen = screen(id), let strip = strips[id] else { return }
        switch phase {
        case .began(let y):
            drag = (id, y, centerY(screen, id: id) - screen.visibleFrame.midY)
        case .moved(let y), .ended(let y):
            guard let drag, drag.id == id else { return }
            offsets[id] = drag.startOffset + (y - drag.mouseY)
            // Store the clamped value so dragging past the end doesn't bank invisible distance.
            offsets[id] = centerY(screen, id: id) - screen.visibleFrame.midY
            strip.panel.setFrame(panelFrame(screen, id: id, left: strip.model.onLeft), display: true)
            if case .ended = phase {
                self.drag = nil
                let saved = Dictionary(uniqueKeysWithValues: offsets.map { (String($0.key), Double($0.value)) })
                UserDefaults.standard.set(saved, forKey: "stripOffsets")
            }
        }
    }

    private func showMenu() {
        menuOpen = true
        menu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        menuOpen = false
    }

    private func screen(_ id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == id }
    }

    /// The preferred edge, unless another display sits against it; then the outer edge,
    /// so the strip isn't on the seam the pointer crosses between screens.
    private func usesLeftEdge(_ screen: NSScreen) -> Bool {
        let frame = screen.frame
        let others = NSScreen.screens.filter { $0 != screen }.map(\.frame)
        func touchesOther(leftEdge: Bool) -> Bool {
            others.contains { other in
                let adjacent = leftEdge ? abs(other.maxX - frame.minX) < 1 : abs(other.minX - frame.maxX) < 1
                return adjacent && other.maxY > frame.minY && other.minY < frame.maxY
            }
        }
        if touchesOther(leftEdge: onLeft) && !touchesOther(leftEdge: !onLeft) { return !onLeft }
        return onLeft
    }

    // MARK: Geometry

    private func layoutAll() {
        for (id, strip) in strips {
            guard let screen = screen(id) else { continue }
            let left = usesLeftEdge(screen)
            if strip.model.onLeft != left { strip.model.onLeft = left }
            let fit = maxRows(screen)
            if strip.model.maxRows != fit { strip.model.maxRows = fit }
            strip.panel.setFrame(panelFrame(screen, id: id, left: left), display: true)
        }
    }

    /// How many open rows fit on a display.
    private func maxRows(_ screen: NSScreen) -> Int {
        let room = screen.visibleFrame.height - EdgeMetrics.header - EdgeMetrics.compactPad - 24
            - 2 * EdgeMetrics.sectionHeader
        return max(2, Int(room / EdgeMetrics.expandedRow))
    }

    /// Rows when closed: one per active agent (or the single placeholder row).
    private func compactRows(_ screen: NSScreen) -> Int { min(max(activeCount, 1), maxRows(screen)) }
    /// Rows when open: active agents, then marked-unread chats.
    private func rows(_ screen: NSScreen) -> Int { min(max(activeCount, 1) + markedCount, maxRows(screen)) }

    /// Middle of the strip: the display's middle plus the dragged offset, kept on screen when open.
    private func centerY(_ screen: NSScreen, id: CGDirectDisplayID) -> CGFloat {
        let visible = screen.visibleFrame
        let half = EdgeMetrics.expandedHeight(rows(screen), sections: sectionCount) / 2 + 8
        let wanted = visible.midY + (offsets[id] ?? 0)
        return min(max(wanted, visible.minY + half), visible.maxY - half)
    }

    /// The panel is sized for the open state; the pill animates inside it.
    private func panelFrame(_ screen: NSScreen, id: CGDirectDisplayID, left: Bool) -> NSRect {
        let visible = screen.visibleFrame
        let height = EdgeMetrics.expandedHeight(rows(screen), sections: sectionCount) + EdgeMetrics.shadowPad * 2
        let width = EdgeMetrics.expandedWidth + EdgeMetrics.edgeInset + EdgeMetrics.shadowPad
        let x = left ? visible.minX : visible.maxX - width
        return NSRect(x: x, y: centerY(screen, id: id) - height / 2, width: width, height: height)
    }

    private func pillRect(_ screen: NSScreen, id: CGDirectDisplayID, left: Bool, expanded: Bool) -> NSRect {
        let visible = screen.visibleFrame
        let width = expanded ? EdgeMetrics.expandedWidth : EdgeMetrics.compactWidth
        let height = expanded ? EdgeMetrics.expandedHeight(rows(screen), sections: sectionCount) : EdgeMetrics.compactHeight(compactRows(screen))
        let x = left ? visible.minX + EdgeMetrics.edgeInset : visible.maxX - EdgeMetrics.edgeInset - width
        return NSRect(x: x, y: centerY(screen, id: id) - height / 2, width: width, height: height)
    }

    /// The pill plus the gap to the screen edge, so slamming the pointer into the edge works.
    private func hoverRect(_ screen: NSScreen, id: CGDirectDisplayID, left: Bool, expanded: Bool) -> NSRect {
        let pill = pillRect(screen, id: id, left: left, expanded: expanded).insetBy(dx: 0, dy: expanded ? -10 : -4)
        let slack: CGFloat = expanded ? 12 : 3
        if left {
            return NSRect(x: screen.frame.minX, y: pill.minY, width: pill.maxX + slack - screen.frame.minX, height: pill.height)
        }
        let minX = pill.minX - slack
        return NSRect(x: minX, y: pill.minY, width: screen.frame.maxX - minX, height: pill.height)
    }

    // MARK: Hover

    private func trackHover() {
        guard !forceExpanded else { return }
        let mouse = NSEvent.mouseLocation
        let now = Date()
        for (id, strip) in strips {
            guard let screen = screen(id) else { continue }
            let expanded = strip.model.expanded
            if hoverRect(screen, id: id, left: strip.model.onLeft, expanded: expanded).contains(mouse) || drag?.id == id {
                strip.leftAt = nil
                guard !expanded else { continue }
                // A short dwell, so sweeping past the edge doesn't pop it open.
                if let entered = strip.enteredAt {
                    if now.timeIntervalSince(entered) >= 0.07 { setExpanded(strip, true) }
                } else {
                    strip.enteredAt = now
                }
            } else {
                strip.enteredAt = nil
                // Stay open while its menu is up or a note is being typed.
                guard expanded, !menuOpen, strip.model.editingID == nil, !strip.model.keyboard else { continue }
                if let left = strip.leftAt {
                    if now.timeIntervalSince(left) >= 0.22 { setExpanded(strip, false) }
                } else {
                    strip.leftAt = now
                }
            }
        }
    }

    private func setExpanded(_ strip: Strip, _ expanded: Bool) {
        strip.enteredAt = nil
        strip.leftAt = nil
        strip.panel.ignoresMouseEvents = !expanded
        strip.model.expanded = expanded
    }
}

// MARK: - Views

/// The strip's colors: a dark tab when closed, light frosted glass when open. One warm accent is
/// reserved for agents that need you; every other state is neutral and told apart by its shape.
enum StripPalette {
    static let ember = Color(red: 1.0, green: 0.54, blue: 0.24)       // marks on the dark tab
    static let emberInk = Color(red: 0.85, green: 0.40, blue: 0.11)   // accent text on light glass
    /// Finished, waiting on your next prompt: green, so it stands apart from "needs you".
    static let done = Color(red: 0.24, green: 0.80, blue: 0.48)       // marks on the dark tab
    static let doneInk = Color(red: 0.10, green: 0.56, blue: 0.30)    // accent on light glass
    /// Marked unread: a softer red, above idle and working but below finished and "needs you".
    static let unread = Color(red: 0.86, green: 0.30, blue: 0.30)
    static let unreadInk = Color(red: 0.74, green: 0.20, blue: 0.22)
    static let ink = Color(red: 0.11, green: 0.11, blue: 0.13)
    static let ink2 = Color(red: 0.24, green: 0.24, blue: 0.27)
    static let secondary = Color(red: 0.38, green: 0.38, blue: 0.42)
    static let tertiary = Color(red: 0.45, green: 0.45, blue: 0.49)
    static let tab = Color(red: 0.055, green: 0.06, blue: 0.07)
}

struct EdgeToolbarView: View {
    @ObservedObject var store: AgentStore
    @ObservedObject var handoff: Handoff
    @ObservedObject var model: EdgeToolbarModel
    let onSelect: (String) -> Void
    let onMenu: () -> Void
    let onMore: () -> Void
    let onNotes: () -> Void
    let onEditNote: (String) -> Void
    let onFinishNote: (Bool) -> Void
    let onSnooze: (String) -> Void
    let onHandoff: (String) -> Void
    @State private var nudgeOffset: CGFloat = 0
    @State private var menuHover = false
    @State private var notesHover = false

    private var expanded: Bool { model.expanded }
    private var layout: StripLayout { StripLayout(store: store, maxRows: model.maxRows) }
    /// Everything live on the strip, pinned or not: what the counts and the placeholder go by.
    private var agents: [Agent] { layout.active + layout.pinned.filter { !StripLayout.isQuiet($0) } }
    private var idle: Int { store.agents.filter { $0.displayState == .idle && !$0.isSnoozed }.count }
    private var needsYou: Int { agents.filter { $0.displayState == .needsYou }.count }
    private var finished: Int { agents.filter { $0.displayState == .done }.count }
    private var marked: Int { store.agents.filter { $0.displayState == .marked && !$0.isSnoozed }.count }
    private var snoozed: Int { store.agents.filter(\.isSnoozed).count }
    private var working: Int { agents.filter { $0.displayState == .working && $0.waits.isEmpty }.count }
    private var inBackground: Int { agents.filter { $0.displayState == .working && !$0.waits.isEmpty }.count }
    private var wantsAttention: Bool { needsYou + finished > 0 }

    private func isSelected(_ agent: Agent) -> Bool { model.keyboard && model.selection == agent.id }

    /// Flush to the screen edge: only the inner corners are rounded.
    private var shape: UnevenRoundedRectangle {
        let r: CGFloat = expanded ? 16 : 9
        return model.onLeft
            ? UnevenRoundedRectangle(bottomTrailingRadius: r, topTrailingRadius: r, style: .continuous)
            : UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: r, style: .continuous)
    }

    var body: some View {
        ZStack(alignment: model.onLeft ? .leading : .trailing) {
            Color.clear
            pill.offset(x: nudgeOffset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .light)
        .onChange(of: model.nudge) { _, _ in nudge() }
    }

    private var pill: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let layout = self.layout
            VStack(spacing: 0) {
                header
                    .frame(height: expanded ? EdgeMetrics.header : EdgeMetrics.compactPad, alignment: .top)
                    .clipped()
                if !layout.pinned.isEmpty {
                    // Its own card, so the chats below don't read as pinned too.
                    VStack(spacing: 0) {
                        SectionLabel(title: "Pinned", expanded: expanded, onLeft: model.onLeft, symbol: "pin.fill")
                        ForEach(layout.pinned) { agent in
                            row(agent, now: context.date, compactHidden: StripLayout.isQuiet(agent),
                                clear: agent.displayState == .done ? { store.clear(agent.id) } : nil)
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.045))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
                            .padding(.horizontal, 6)
                            .padding(.top, 3)
                            .opacity(expanded ? 1 : 0)
                    )
                }
                if agents.isEmpty {
                    EdgeRow(agent: nil, expanded: expanded, onLeft: model.onLeft, now: context.date,
                            placeholder: placeholder, placeholderSymbol: placeholderSymbol,
                            action: {}, clear: nil)
                }
                if !layout.pinned.isEmpty && !layout.waiting.isEmpty {
                    SectionLabel(title: waitingTitle(layout.waiting), expanded: expanded, onLeft: model.onLeft)
                }
                ForEach(layout.waiting) { agent in
                    row(agent, now: context.date,
                        clear: agent.displayState == .done ? { store.clear(agent.id) } : nil)
                }
                if !layout.working.isEmpty {
                    SectionLabel(title: "Working", expanded: expanded, onLeft: model.onLeft)
                }
                ForEach(layout.working) { agent in
                    row(agent, now: context.date)
                }
                if layout.hidden > 0 {
                    MoreRow(count: layout.hidden, expanded: expanded, onLeft: model.onLeft, action: onMore)
                }
                if !layout.marked.isEmpty {
                    SectionLabel(title: "Marked unread", expanded: expanded, onLeft: model.onLeft)
                }
                ForEach(layout.marked) { agent in
                    row(agent, now: context.date, compactHidden: true)
                }
                if layout.hiddenMarked > 0 {
                    MoreRow(count: layout.hiddenMarked, expanded: expanded, onLeft: model.onLeft, compactHidden: true,
                            action: onMore)
                }
                Color.clear.frame(height: EdgeMetrics.compactPad)
            }
            .frame(width: EdgeMetrics.expandedWidth)
        }
        // Content is laid out at full width and revealed as the tab grows into the panel.
        .frame(width: expanded ? EdgeMetrics.expandedWidth : EdgeMetrics.compactWidth,
               alignment: model.onLeft ? .leading : .trailing)
        .background(background)
        .clipShape(shape)
        .overlay(shape.strokeBorder(expanded ? Color.black.opacity(0.08) : Color.white.opacity(0.1), lineWidth: 0.5))
        // Depth: a tight contact shadow plus one soft lift, both well inside the panel's margin.
        .shadow(color: .black.opacity(expanded ? 0.16 : 0.25), radius: 1, y: 1)
        .shadow(color: .black.opacity(expanded ? 0.24 : 0.2), radius: expanded ? 14 : 5, y: expanded ? 8 : 2)
        .opacity(expanded || wantsAttention ? 1 : (agents.isEmpty ? 0.5 : 0.72))
        .animation(EdgeMetrics.expand, value: expanded)
        .animation(.spring(response: 0.45, dampingFraction: 0.82), value: layout.ordered.map(\.id))
        .animation(.easeInOut(duration: 0.35), value: wantsAttention)
    }

    /// Every row can take a note and be snoozed; finished ones can also be marked seen, and Claude
    /// app chats can continue in another Claude profile.
    private func row(_ agent: Agent, now: Date, compactHidden: Bool = false, clear: (() -> Void)? = nil) -> EdgeRow {
        let targets = handoff.targets(for: agent)
        return EdgeRow(agent: agent, expanded: expanded, onLeft: model.onLeft, now: now,
                       selected: isSelected(agent), compactHidden: compactHidden,
                       noteEditing: model.editingID == agent.id, draft: $model.draft,
                       onEditNote: { onEditNote(agent.id) }, onFinishNote: onFinishNote,
                       onSnooze: { onSnooze(agent.id) },
                       onPin: { store.togglePin(agent.id) },
                       onHandoff: targets.isEmpty ? nil : { onHandoff(agent.id) },
                       handoffHelp: Handoff.label(targets),
                       action: { onSelect(agent.id) }, clear: clear)
    }

    /// Closed: a dark tab. Open: light frosted glass. The two cross-fade as the tab grows.
    private var background: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            Rectangle().fill(Color.white.opacity(0.42))
            Rectangle().fill(StripPalette.tab.opacity(0.9)).opacity(expanded ? 0 : 1)
        }
    }

    private var placeholder: String {
        if !store.hooksInstalled.claude { return "Connect hooks in ⋯ to see Claude app chats" }
        return store.agents.isEmpty ? "Run claude or codex to see it here" : "Nothing is waiting or running"
    }

    private var placeholderSymbol: String {
        if !store.hooksInstalled.claude { return "link" }
        return store.agents.isEmpty ? "sparkle" : "moon"
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(headline)
                    .font(.system(size: 15, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(StripPalette.ink)
                Text(model.keyboard ? keyboardHint : detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(StripPalette.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onNotes) {
                Image(systemName: "note.text")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(notesHover ? StripPalette.ink : StripPalette.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.black.opacity(notesHover ? 0.07 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { notesHover = $0 }
            .animation(.easeOut(duration: 0.12), value: notesHover)
            .help("Notes (⌃⌥N for a new one)")
            Button(action: onMenu) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(menuHover ? StripPalette.ink : StripPalette.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.black.opacity(menuHover ? 0.07 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { menuHover = $0 }
            .animation(.easeOut(duration: 0.12), value: menuHover)
            .help("Settings")
        }
        .padding(.leading, model.onLeft ? EdgeMetrics.compactWidth + 16 : 16)
        .padding(.trailing, model.onLeft ? 10 : EdgeMetrics.compactWidth + 6)
        .padding(.top, 15)
        // Grab handle: the whole open strip can be dragged along the edge.
        .overlay(alignment: .top) {
            Capsule()
                .fill(Color.black.opacity(0.13))
                .frame(width: 30, height: 3.5)
                .padding(.top, 6)
        }
        .opacity(expanded ? 1 : 0)
        .animation(expanded ? .easeOut(duration: 0.22).delay(0.07) : .easeOut(duration: 0.1), value: expanded)
    }

    /// Keys that apply to the chosen row.
    private var keyboardHint: String {
        let selected = store.agents.first { $0.id == model.selection }
        let movable = selected.map { !handoff.targets(for: $0).isEmpty } ?? false
        switch selected?.displayState {
        case nil: return "↑↓ choose · return opens · esc closes"
        case .done: return movable ? "return opens · E seen · N note · P pin · C move" : "return opens · E seen · N note · P pin · S snooze"
        default: return movable ? "return opens · N note · P pin · S snooze · C move" : "return opens · N note · P pin · S snooze"
        }
    }

    private var headline: String {
        if store.agents.isEmpty { return "No agents yet" }
        if agents.isEmpty { return marked > 0 ? "Nothing needs you" : "All quiet" }
        if needsYou > 0 { return needsYou == 1 ? "1 agent needs you" : "\(needsYou) agents need you" }
        if finished > 0 { return finished == 1 ? "1 agent finished" : "\(finished) agents finished" }
        return "Nothing needs you"
    }

    private var detail: String {
        if store.agents.isEmpty { return "Waiting for your first agent" }
        var parts: [String] = []
        if needsYou > 0 && finished > 0 { parts.append("\(finished) finished") }
        if working > 0 { parts.append("\(working) working") }
        if inBackground > 0 { parts.append("\(inBackground) waiting on background work") }
        if marked > 0 { parts.append("\(marked) marked unread") }
        if snoozed > 0 { parts.append("\(snoozed) snoozed") }
        if idle > 0 { parts.append("\(idle) idle") }
        return parts.isEmpty ? (agents.count == 1 ? "1 agent" : "\(agents.count) agents") : parts.joined(separator: " · ")
    }

    /// Under Pinned, the rest of what's waiting on you gets a name of its own.
    private func waitingTitle(_ rows: [Agent]) -> String {
        let asks = rows.contains { $0.displayState == .needsYou }
        let done = rows.contains { $0.displayState == .done }
        return asks && done ? "Needs you & finished" : asks ? "Needs you" : "Finished"
    }

    private func isWaiting(_ agent: Agent) -> Bool {
        agent.displayState == .needsYou || agent.displayState == .done
    }

    /// A small hop away from the edge when something new starts waiting.
    private func nudge() {
        guard !expanded else { return }
        let direction: CGFloat = model.onLeft ? 1 : -1
        withAnimation(.spring(response: 0.16, dampingFraction: 0.6)) { nudgeOffset = 7 * direction }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.45)) { nudgeOffset = 0 }
        }
    }
}

/// A quiet group name inside the open panel; takes no space on the closed tab.
struct SectionLabel: View {
    let title: String
    let expanded: Bool
    let onLeft: Bool
    var symbol: String?

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
            Text(title)
        }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(StripPalette.tertiary)
            .padding(.leading, onLeft ? EdgeMetrics.compactWidth + 16 : 16)
            .padding(.bottom, 3)
            .frame(width: EdgeMetrics.expandedWidth, height: expanded ? EdgeMetrics.sectionHeader : 0,
                   alignment: .bottomLeading)
            .opacity(expanded ? 1 : 0)
            .clipped()
    }
}

struct EdgeRow: View {
    let agent: Agent?
    let expanded: Bool
    let onLeft: Bool
    let now: Date
    /// Chosen with the keyboard.
    var selected = false
    var placeholder = ""
    var placeholderSymbol = "moon"
    /// Takes no space on the closed tab (marked-unread chats).
    var compactHidden = false
    /// Your note on the chat: what you're waiting on.
    var noteEditing = false
    var draft: Binding<String>?
    var onEditNote: (() -> Void)?
    var onFinishNote: ((Bool) -> Void)?
    var onSnooze: (() -> Void)?
    var onPin: (() -> Void)?
    /// Continues the chat in another Claude profile; nil when there's nowhere to move it.
    var onHandoff: (() -> Void)?
    var handoffHelp = ""
    let action: () -> Void
    /// Marks finished work as seen; shown in place of the wait time while hovering.
    let clear: (() -> Void)?
    @State private var hovering = false
    @FocusState private var noteFocused: Bool

    private var state: AgentState { agent?.displayState ?? .idle }

    var body: some View {
        // While typing a note the row isn't a button, so clicks reach the text field.
        Group {
            if noteEditing {
                row
            } else {
                Button(action: action) { row }
                    .buttonStyle(.plain)
                    .disabled(agent == nil)
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var row: some View {
        HStack(spacing: 0) {
            if onLeft { mark }
            content
            if !onLeft { mark }
        }
        .frame(width: EdgeMetrics.expandedWidth,
               height: expanded ? EdgeMetrics.expandedRow : (compactHidden ? 0 : EdgeMetrics.compactRow))
        .opacity(compactHidden && !expanded ? 0 : 1)
        .clipped()
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(selected && expanded ? 0.08 : hovering && expanded && agent != nil ? 0.05 : 0))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
        )
        .contentShape(Rectangle())
    }

    /// Row actions show on hover, or on the row chosen with the keyboard.
    private var showsActions: Bool { expanded && (hovering || selected) }

    /// The tally mark on the closed tab, set against its inner edge. Fades as the panel opens.
    private var mark: some View {
        TallyMark(state: agent == nil ? .idle : state, waiting: agent?.waits.isEmpty == false)
            .padding(onLeft ? .trailing : .leading, 5)
            .frame(width: EdgeMetrics.compactWidth, height: EdgeMetrics.compactRow,
                   alignment: onLeft ? .trailing : .leading)
            .opacity(expanded ? 0 : 1)
    }

    private var content: some View {
        HStack(spacing: 10) {
            StatusTile(state: state, symbol: agent == nil ? placeholderSymbol : agent?.waits.isEmpty == false ? "hourglass" : nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(agent?.label ?? (placeholder.hasPrefix("Nothing") ? "All quiet" : "No agents yet"))
                    .font(.system(size: 13, weight: .medium))
                    .tracking(-0.1)
                    .foregroundStyle(StripPalette.ink)
                subtitleLine
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            accessory
        }
        .padding(.leading, 14)
        .padding(.trailing, onLeft ? 14 : 4)
        .blur(radius: expanded ? 0 : 3)
        .opacity(expanded ? 1 : 0)
        .offset(x: expanded ? 0 : (onLeft ? -14 : 14))
        .animation(expanded ? .easeOut(duration: 0.28).delay(0.06) : .easeOut(duration: 0.1), value: expanded)
    }

    private var subtitleLine: some View {
        HStack(spacing: 4) {
            if let host = agent?.hostApp {
                Text(host.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(StripPalette.tertiary)
                Text("·")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.25))
            }
            if noteEditing, let draft {
                TextField("", text: draft,
                          prompt: Text("What are you waiting on?").foregroundStyle(StripPalette.tertiary))
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(StripPalette.ink)
                    .focused($noteFocused)
                    .onSubmit { onFinishNote?(true) }
                    .onExitCommand { onFinishNote?(false) }
                    .onAppear { DispatchQueue.main.async { noteFocused = true } }
            } else if let note = agent?.note, [.marked, .done, .idle].contains(state) {
                // Nothing live to say: your note is the most useful line.
                noteIcon
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(StripPalette.ink2)
            } else {
                // A live question or activity wins; the icon says a note is there.
                if agent?.note != nil { noteIcon.help(agent?.note ?? "") }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(StripPalette.secondary)
            }
        }
    }

    private var noteIcon: some View {
        Image(systemName: "note.text")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(StripPalette.secondary)
    }

    @ViewBuilder
    private var accessory: some View {
        if noteEditing {
            HStack(spacing: 3) {
                Image(systemName: "return").font(.system(size: 9, weight: .semibold))
                Text("save").font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(StripPalette.tertiary)
        } else if showsActions, agent != nil, onEditNote != nil || clear != nil {
            HStack(spacing: 6) {
                if let onHandoff {
                    CircleButton(symbol: "arrow.triangle.swap", action: onHandoff).help(handoffHelp)
                }
                if let onPin {
                    CircleButton(symbol: agent?.isPinned == true ? "pin.slash" : "pin", action: onPin)
                        .help(agent?.isPinned == true ? "Unpin" : "Pin: always list it here")
                }
                if let onSnooze {
                    CircleButton(symbol: "moon.zzz", action: onSnooze).help("Snooze")
                }
                if let onEditNote {
                    CircleButton(symbol: agent?.note == nil ? "square.and.pencil" : "pencil", action: onEditNote)
                        .help(agent?.note == nil ? "Add a note" : "Edit note")
                }
                if let clear {
                    CircleButton(symbol: "checkmark", action: clear).help("Mark as seen")
                }
            }
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        } else if let waited {
            Text(waited)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(state == .needsYou ? StripPalette.emberInk : state == .done ? StripPalette.doneInk : StripPalette.tertiary)
                .transition(.opacity)
        }
    }

    private var subtitle: String {
        guard let agent else { return placeholder }
        switch agent.displayState {
        // The section name already says it's marked; show what the chat last said.
        case .marked: return agent.lastMessage.map(Agent.firstLine) ?? "Marked unread"
        case .needsYou: return agent.question?.text ?? agent.notice ?? "Waiting for your answer"
        case .done: return agent.lastMessage.map(Agent.firstLine) ?? "Finished, ready for review"
        case .working: return agent.waitSummary ?? agent.activity ?? agent.task ?? "Working…"
        case .idle: return "Idle"
        }
    }

    /// How long it has been waiting on you.
    private var waited: String? {
        guard let agent, agent.displayState == .needsYou || agent.displayState == .done else { return nil }
        return shortAgo(agent.lastChange, now: now)
    }
}

/// A small round action on a row (continue elsewhere, snooze, note, mark as seen).
struct CircleButton: View {
    let symbol: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hovering ? Color.white : StripPalette.ink2)
                .frame(width: 22, height: 22)
                .background(Circle().fill(hovering ? StripPalette.ink : Color.black.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// The last slot when more agents are active than fit on the display.
struct MoreRow: View {
    let count: Int
    let expanded: Bool
    let onLeft: Bool
    var compactHidden = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                if onLeft { badge }
                Text("\(count) more agent\(count == 1 ? "" : "s")…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StripPalette.secondary)
                    .padding(.leading, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(expanded ? 1 : 0)
                if !onLeft { badge }
            }
            .frame(width: EdgeMetrics.expandedWidth,
                   height: expanded ? EdgeMetrics.expandedRow : (compactHidden ? 0 : EdgeMetrics.compactRow))
            .opacity(compactHidden && !expanded ? 0 : 1)
            .clipped()
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(hovering && expanded ? 0.05 : 0))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var badge: some View {
        Text("+\(count)")
            .font(.system(size: 8, weight: .bold).monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.6))
            .frame(width: EdgeMetrics.compactWidth, height: EdgeMetrics.compactRow)
            .opacity(expanded ? 0 : 1)
    }
}

/// One short mark per agent on the closed tab: longer and warm when it needs you, solid when
/// finished, gently breathing while it works, still while it waits on a background job.
struct TallyMark: View {
    let state: AgentState
    var waiting = false

    var body: some View {
        switch state {
        case .needsYou:
            LayerGlyph(kind: .bar(breathing: false), color: NSColor(StripPalette.ember)).frame(width: 12, height: 3)
        case .done:
            LayerGlyph(kind: .bar(breathing: false), color: NSColor(StripPalette.done)).frame(width: 9, height: 3)
        case .working where waiting:
            LayerGlyph(kind: .bar(breathing: false), color: NSColor.white.withAlphaComponent(0.6)).frame(width: 9, height: 3)
        case .working:
            LayerGlyph(kind: .bar(breathing: true), color: .white).frame(width: 9, height: 3)
        case .marked, .idle:
            LayerGlyph(kind: .bar(breathing: false), color: NSColor.white.withAlphaComponent(0.35)).frame(width: 6, height: 3)
        }
    }
}

/// A small rounded tile showing an agent's state with a drawn glyph. Adapts to light and dark,
/// so the Inbox and Talk use it too.
struct StatusTile: View {
    let state: AgentState
    var size: CGFloat = 22
    /// Overrides the glyph, for placeholder rows.
    var symbol: String?
    @Environment(\.colorScheme) private var scheme

    private var ink: Color { scheme == .dark ? .white.opacity(0.8) : StripPalette.ink2 }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                .fill(state == .needsYou && symbol == nil ? StripPalette.ember.opacity(0.2)
                      : state == .done && symbol == nil ? StripPalette.done.opacity(scheme == .dark ? 0.22 : 0.2)
                      : state == .marked && symbol == nil ? StripPalette.unread.opacity(scheme == .dark ? 0.16 : 0.12)
                      : Color.primary.opacity(scheme == .dark ? 0.1 : 0.06))
            glyph
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var glyph: some View {
        if let symbol {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(ink.opacity(0.7))
        } else {
            switch state {
            case .needsYou:
                LayerGlyph(kind: .pulse, color: NSColor(scheme == .dark ? StripPalette.ember : StripPalette.emberInk))
                    .frame(width: size * 0.36, height: size * 0.36)
            case .working:
                LayerGlyph(kind: .spinner, color: NSColor(ink))
                    .frame(width: size * 0.5, height: size * 0.5)
            case .done:
                Image(systemName: "checkmark").font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(scheme == .dark ? StripPalette.done : StripPalette.doneInk)
            case .marked:
                Image(systemName: "bookmark.fill").font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle((scheme == .dark ? StripPalette.unread : StripPalette.unreadInk).opacity(0.85))
            case .idle:
                Image(systemName: "moon").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(ink.opacity(0.55))
            }
        }
    }
}

/// Looping glyphs drawn with Core Animation, which runs the loops in the window server so a
/// strip full of busy agents costs the app no CPU.
struct LayerGlyph: NSViewRepresentable {
    enum Kind: Equatable {
        case pulse
        case spinner
        case bar(breathing: Bool)
    }

    let kind: Kind
    let color: NSColor

    func makeNSView(context: Context) -> GlyphLayerView { GlyphLayerView() }

    func updateNSView(_ view: GlyphLayerView, context: Context) {
        view.configure(kind: kind, color: color)
    }
}

final class GlyphLayerView: NSView {
    private let shape = CAShapeLayer()
    private let halo = CAShapeLayer()
    private var kind: LayerGlyph.Kind?
    private var color: NSColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(halo)
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(kind: LayerGlyph.Kind, color: NSColor) {
        guard kind != self.kind || color != self.color else { return }
        self.kind = kind
        self.color = color
        redraw()
    }

    override func layout() {
        super.layout()
        redraw()
    }

    /// Animations are dropped when the view leaves a window, so restart them when it comes back.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { redraw() }
    }

    private func redraw() {
        guard let kind, let color, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.removeAllAnimations()
        halo.removeAllAnimations()
        shape.frame = bounds
        halo.frame = bounds
        shape.transform = CATransform3DIdentity
        shape.opacity = 1
        shape.strokeEnd = 1
        shape.lineWidth = 0
        shape.strokeColor = nil
        halo.isHidden = true
        let cg = color.cgColor
        let side = min(bounds.width, bounds.height)
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)

        switch kind {
        case .pulse:
            shape.path = CGPath(ellipseIn: square, transform: nil)
            shape.fillColor = cg
            halo.isHidden = false
            halo.path = shape.path
            halo.fillColor = cg.copy(alpha: 0.45)
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 2.4
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 1.6
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.repeatCount = .infinity
            halo.add(group, forKey: "pulse")
        case .spinner:
            let line: CGFloat = 1.6
            shape.path = CGPath(ellipseIn: square.insetBy(dx: line / 2, dy: line / 2), transform: nil)
            shape.fillColor = nil
            shape.strokeColor = cg
            shape.lineWidth = line
            shape.lineCap = .round
            shape.strokeEnd = 0.7
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 1.1
            spin.repeatCount = .infinity
            shape.add(spin, forKey: "spin")
        case .bar(let breathing):
            shape.path = CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2, cornerHeight: bounds.height / 2,
                                transform: nil)
            shape.fillColor = cg
            if breathing {
                let breathe = CABasicAnimation(keyPath: "opacity")
                breathe.fromValue = 0.3
                breathe.toValue = 0.9
                breathe.duration = 0.9
                breathe.autoreverses = true
                breathe.repeatCount = .infinity
                breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                // Out of step with its neighbours, so a column of working agents shimmers.
                breathe.timeOffset = Double.random(in: 0..<1.8)
                shape.add(breathe, forKey: "breathe")
            }
        }
        CATransaction.commit()
    }
}

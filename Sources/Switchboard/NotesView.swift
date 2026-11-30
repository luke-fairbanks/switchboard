import AppKit
import SwiftUI

/// The Notes window: your notes down the left, grouped by when you last changed them (pinned
/// first), and the open note on the right.
@MainActor
final class NotesWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let store = NotesStore()
    let ui = NotesUI()

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Notes"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "notes")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 420)
        window.contentView = NSHostingView(rootView: NotesView(store: store, ui: ui))
        window.center()
        window.setFrameAutosaveName("SwitchboardNotes")
        window.delegate = self
    }

    func show(newNote: Bool = false) {
        store.watch(true)
        if newNote { ui.newNote(in: store) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        ui.settle(store)
        store.watch(false)
    }
}

/// What's open and what just happened, shared by the list and the editor.
@MainActor
final class NotesUI: ObservableObject {
    @Published var selection: String? {
        didSet { UserDefaults.standard.set(selection, forKey: "lastNote") }
    }
    @Published var query = ""
    /// Bumped to put the cursor in the open note's title, or in its text.
    @Published var focusTitle = 0
    @Published var focusText = 0
    /// The note just deleted, for Undo.
    @Published private(set) var deleted: (id: String, title: String, file: URL)?
    private var deletedTimer: Timer?

    init() {
        // Reopen the note you had open, not whichever changed last.
        selection = UserDefaults.standard.string(forKey: "lastNote")
    }

    func newNote(in store: NotesStore) {
        settle(store)
        selection = store.create().id
        focusTitle += 1
    }

    func open(_ id: String?, in store: NotesStore) {
        guard id != selection else { return }
        settle(store)
        selection = id
    }

    /// Done with the open note: an empty one isn't kept, one without a title takes its first line,
    /// and the file takes the title's name.
    func settle(_ store: NotesStore) {
        guard let id = selection else { return }
        store.editing = nil
        if store.discardIfEmpty(id) {
            selection = nil
            return
        }
        store.titleFromFirstLine(id)
        let settled = store.settleName(id)
        if settled != id { selection = settled }
    }

    func delete(_ id: String, in store: NotesStore, next: String?) {
        let title = store.note(id)?.title ?? ""
        store.editing = nil
        guard let file = store.trash(id) else { return }
        if selection == id { selection = next }
        deleted = (id, title.isEmpty ? "Untitled" : title, file)
        deletedTimer?.invalidate()
        let timer = Timer(timeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.deleted = nil }
        }
        RunLoop.main.add(timer, forMode: .common)
        deletedTimer = timer
    }

    func undoDelete(in store: NotesStore) {
        guard let deleted, let id = store.restore(deleted.file, as: deleted.id) else { return }
        self.deleted = nil
        selection = id
    }
}

// MARK: List

struct NotesView: View {
    @ObservedObject var store: NotesStore
    @ObservedObject var ui: NotesUI

    private var searching: Bool { !ui.query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var matches: [Note] {
        let query = ui.query.trimmingCharacters(in: .whitespaces)
        return store.sorted.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.body.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 420)
                .toolbar {
                    ToolbarItem {
                        Button { ui.newNote(in: store) } label: { Label("New Note", systemImage: "square.and.pencil") }
                            .keyboardShortcut("n", modifiers: .command)
                            .help("New note (⌘N, or ⌃⌥N from anywhere)")
                    }
                }
        } detail: {
            if let id = ui.selection, store.note(id) != nil {
                NoteEditor(store: store, ui: ui, id: id).id(id)
            } else {
                ContentUnavailableView {
                    Label(store.notes.isEmpty ? "No Notes Yet" : "No Note Open", systemImage: "note.text")
                } description: {
                    Text(store.notes.isEmpty
                         ? "Notes are Markdown files in \(store.folder.lastPathComponent)/, so agents can read them too."
                         : "Pick one on the left, or start a new one.")
                } actions: {
                    Button("New Note") { ui.newNote(in: store) }
                    Text("⌘N here · ⌃⌥N from anywhere").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            if ui.selection.flatMap(store.note) == nil { ui.selection = store.sorted.first?.id }
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { ui.selection }, set: { ui.open($0, in: store) })) {
            if searching {
                Section(matches.count == 1 ? "1 Note" : "\(matches.count) Notes") {
                    ForEach(matches) { row($0) }
                }
            } else {
                ForEach(groups, id: \.title) { group in
                    Section(group.title) { ForEach(group.notes) { row($0) } }
                }
            }
        }
        .searchable(text: $ui.query, placement: .sidebar, prompt: "Search")
        .overlay {
            if searching && matches.isEmpty {
                ContentUnavailableView.search(text: ui.query)
            }
        }
        .onKeyPress(.return) {
            guard ui.selection != nil else { return .ignored }
            ui.focusText += 1
            return .handled
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    /// Pinned, then by when you last changed them, the way Notes groups them.
    private var groups: [(title: String, notes: [Note])] {
        let calendar = Calendar.current
        let now = Date()
        var buckets: [(String, [Note])] = [("Pinned", []), ("Today", []), ("Yesterday", []),
                                           ("Previous 7 Days", []), ("Previous 30 Days", []), ("Older", [])]
        for note in store.sorted {
            let index: Int
            if store.pinned.contains(note.id) { index = 0 }
            else if calendar.isDateInToday(note.modified) { index = 1 }
            else if calendar.isDateInYesterday(note.modified) { index = 2 }
            else if now.timeIntervalSince(note.modified) < 7 * 86400 { index = 3 }
            else if now.timeIntervalSince(note.modified) < 30 * 86400 { index = 4 }
            else { index = 5 }
            buckets[index].1.append(note)
        }
        return buckets.filter { !$0.1.isEmpty }.map { (title: $0.0, notes: $0.1) }
    }

    @ViewBuilder
    private var footer: some View {
        Group {
            if let deleted = ui.deleted {
                HStack(spacing: 8) {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                    Text("Deleted “\(deleted.title)”").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("Undo") { ui.undoDelete(in: store) }
                        .buttonStyle(.borderless)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                Text(store.notes.count == 1 ? "1 note" : "\(store.notes.count) notes")
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .animation(.easeOut(duration: 0.2), value: ui.deleted?.id)
    }

    private func row(_ note: Note) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(note.title.isEmpty ? "New Note" : note.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(note.title.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                let list = note.checklist
                if list.open + list.done > 0 {
                    Text("\(list.done)/\(list.open + list.done)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(list.open == 0 ? AnyShapeStyle(StripPalette.doneInk) : AnyShapeStyle(.secondary))
                        .help(list.open == 0 ? "Everything checked off" : "\(list.done) of \(list.open + list.done) checked off")
                }
            }
            HStack(spacing: 6) {
                Text(Self.when(note.modified))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(note.excerpt.isEmpty ? "No additional text" : note.excerpt)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .font(.system(size: 11.5))
        }
        .padding(.vertical, 4)
        .tag(note.id)
        .contextMenu {
            Button(store.pinned.contains(note.id) ? "Unpin Note" : "Pin Note") { store.togglePin(note.id) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.file(note.id)]) }
            Divider()
            Button("Delete", role: .destructive) { delete(note.id) }
        }
    }

    private func delete(_ id: String) {
        let list = searching ? matches : store.sorted
        let index = list.firstIndex { $0.id == id } ?? 0
        let next = list.indices.contains(index + 1) ? list[index + 1].id : (index > 0 ? list[index - 1].id : nil)
        ui.delete(id, in: store, next: next)
    }

    /// "3:41 PM" today, "Yesterday", "Monday" this week, then "11/12/26".
    static func when(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if now.timeIntervalSince(date) < 6 * 86400 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

// MARK: Note

/// One note: its title, then its text, saved as you type.
private struct NoteEditor: View {
    @ObservedObject var store: NotesStore
    @ObservedObject var ui: NotesUI
    let id: String
    @State private var title = ""
    @State private var text = ""
    @State private var pending: DispatchWorkItem?
    @State private var markChecklist = 0
    @FocusState private var titleFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let inset = MarkdownEditor.sideInset(for: geometry.size.width)
            VStack(alignment: .leading, spacing: 0) {
                TextField("Title", text: $title)
                    .font(.system(size: 26, weight: .bold))
                    .tracking(-0.3)
                    .textFieldStyle(.plain)
                    .focused($titleFocused)
                    .onSubmit { ui.focusText += 1 }
                    .onKeyPress(.tab) {
                        ui.focusText += 1
                        return .handled
                    }
                    .padding(.horizontal, inset)
                    .padding(.top, 18)
                subtitle
                    .padding(.horizontal, inset)
                    .padding(.top, 5)
                    .padding(.bottom, 10)
                MarkdownEditor(text: $text, makeChecklist: markChecklist, focus: ui.focusText)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { markChecklist += 1 } label: { Label("Checklist", systemImage: "checklist") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .help("Turn the line into a checklist item (⇧⌘L)")
                Button { store.togglePin(id) } label: {
                    Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
                }
                .help(pinned ? "Unpin this note" : "Pin it to the top of the list")
                Button { deleteNote() } label: { Label("Delete", systemImage: "trash") }
                    .help("Delete this note (you can undo)")
            }
        }
        .onAppear {
            guard let note = store.note(id) else { return }
            title = note.title
            text = note.body
            if ui.focusTitle > 0 || note.title.isEmpty && note.body.isEmpty {
                titleFocused = true
                ui.focusTitle = 0
            }
        }
        .onChange(of: title) { _, _ in saveSoon() }
        .onChange(of: text) { _, _ in saveSoon() }
        .onChange(of: titleFocused) { _, focused in
            // Leaving the title: the file takes its name.
            guard !focused, !title.isEmpty else { return }
            flush()
            let settled = store.settleName(id)
            if settled != id { ui.selection = settled }
        }
        .onChange(of: store.notes) { _, _ in
            // Changed outside while not being typed in: show the new text.
            guard store.editing != id, let note = store.note(id), note.title != title || note.body != text else { return }
            title = note.title
            text = note.body
        }
        .onDisappear { flush() }
    }

    private var pinned: Bool { store.pinned.contains(id) }

    private var subtitle: some View {
        let list = Note(id: id, title: title, body: text, modified: Date()).checklist
        return HStack(spacing: 6) {
            if let note = store.note(id) {
                Text("Edited ") + Text(note.modified, format: .relative(presentation: .named))
            }
            if list.open + list.done > 0 {
                Text("·")
                Text("\(list.done) of \(list.open + list.done) checked off")
                    .foregroundStyle(list.open == 0 ? AnyShapeStyle(StripPalette.doneInk) : AnyShapeStyle(.tertiary))
            }
            if pinned {
                Text("·")
                Label("Pinned", systemImage: "pin.fill").labelStyle(.titleAndIcon)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.tertiary)
    }

    private func deleteNote() {
        flush()
        let list = store.sorted
        let index = list.firstIndex { $0.id == id } ?? 0
        let next = list.indices.contains(index + 1) ? list[index + 1].id : (index > 0 ? list[index - 1].id : nil)
        ui.delete(id, in: store, next: next)
    }

    private func saveSoon() {
        guard let note = store.note(id), note.title != title || note.body != text else { return }
        store.editing = id
        pending?.cancel()
        let work = DispatchWorkItem { [store, id, title, text] in
            MainActor.assumeIsolated {
                guard let note = store.note(id) else { return }
                store.save(Note(id: id, title: title, body: text, modified: note.modified))
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func flush() {
        guard let work = pending else { return }
        work.cancel()
        pending = nil
        if let note = store.note(id) { store.save(Note(id: id, title: title, body: text, modified: note.modified)) }
    }
}

// MARK: Editor

/// Plain Markdown, styled as you type: headings, lists, checklists drawn as boxes you click to
/// tick, links and inline code. Return carries a list or checklist on; Return on an empty item
/// ends it. The text keeps to a readable width, centered in wide windows.
struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    /// Bumped to turn the lines at the cursor into checklist items.
    var makeChecklist: Int
    /// Bumped to put the cursor in the text.
    var focus: Int

    static let measure: CGFloat = 680

    /// The side margin that keeps a line at most `measure` wide; the title uses the same.
    static func sideInset(for width: CGFloat) -> CGFloat { max(32, (width - measure) / 2) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1, for the layout manager that draws the checkboxes.
        let storage = NSTextStorage()
        let layout = MarkdownLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = MarkdownTextView(frame: .zero, textContainer: container)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.isRichText = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = MarkdownStyle.body
        view.drawsBackground = false
        view.insertionPointColor = .controlAccentColor
        view.delegate = context.coordinator
        view.string = text

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        MarkdownStyle.apply(to: view)
        context.coordinator.lastChecklist = makeChecklist
        context.coordinator.lastFocus = focus
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? MarkdownTextView else { return }
        context.coordinator.parent = self
        if view.string != text {
            view.string = text
            MarkdownStyle.apply(to: view)
        }
        if makeChecklist != context.coordinator.lastChecklist {
            context.coordinator.lastChecklist = makeChecklist
            view.toggleChecklist()
        }
        if focus != context.coordinator.lastFocus {
            context.coordinator.lastFocus = focus
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
                if view.selectedRange().location == 0 && !view.string.isEmpty { view.setSelectedRange(NSRange(location: 0, length: 0)) }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        var lastChecklist = 0
        var lastFocus = 0

        init(_ parent: MarkdownEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            MarkdownStyle.apply(to: view)
            parent.text = view.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), let view = textView as? MarkdownTextView else { return false }
            return view.continueList()
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return false }
            NSWorkspace.shared.open(url)
            return true
        }
    }
}

final class MarkdownTextView: NSTextView {
    private static let placeholder = "Start writing. ⇧⌘L makes a checklist."

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        let side = MarkdownEditor.sideInset(for: size.width)
        if textContainerInset.width != side { textContainerInset = NSSize(width: side, height: 2) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: MarkdownStyle.body, .foregroundColor: NSColor.placeholderTextColor]
        (Self.placeholder as NSString).draw(at: NSPoint(x: textContainerOrigin.x, y: textContainerOrigin.y), withAttributes: attributes)
    }

    override func didChangeText() {
        super.didChangeText()
        if string.count <= 1 { needsDisplay = true }
    }

    /// A click on a checklist's box ("[ ]" or "[x]") ticks or unticks it.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let text = string as NSString
        if text.length > 0 {
            let line = text.lineRange(for: NSRange(location: min(index, text.length - 1), length: 0))
            if let box = MarkdownStyle.checkbox(in: text.substring(with: line)) {
                let boxRange = NSRange(location: line.location + box.location, length: box.length)
                // The drawn box and a little around it.
                if index >= boxRange.location - 1 && index <= NSMaxRange(boxRange) + 1 {
                    let done = text.substring(with: boxRange).lowercased() == "[x]"
                    replace(boxRange, with: done ? "[ ]" : "[x]")
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }

    /// Return on a list line starts the next item; on an empty item, ends the list.
    func continueList() -> Bool {
        let text = string as NSString
        let cursor = selectedRange().location
        let line = text.lineRange(for: NSRange(location: cursor, length: 0))
        let current = text.substring(with: line).trimmingCharacters(in: .newlines)
        guard let match = current.range(of: #"^(\s*)([-*+] (\[[ xX]\] )?|\d+[.)] )"#, options: .regularExpression) else { return false }
        let marker = String(current[match])
        if current.trimmingCharacters(in: .whitespaces) == marker.trimmingCharacters(in: .whitespaces) {
            // An empty item: drop the marker instead of adding another.
            replace(NSRange(location: line.location, length: (current as NSString).length), with: "")
            return true
        }
        var next = marker.replacingOccurrences(of: "[x]", with: "[ ]").replacingOccurrences(of: "[X]", with: "[ ]")
        if let number = Int(marker.trimmingCharacters(in: .whitespaces).dropLast(1).filter(\.isNumber)) {
            next = marker.replacingOccurrences(of: "\(number)", with: "\(number + 1)")
        }
        insertText("\n" + next, replacementRange: selectedRange())
        return true
    }

    /// Makes the lines at the cursor checklist items, or plain lines again if they all are.
    func toggleChecklist() {
        let text = string as NSString
        let lines = text.lineRange(for: selectedRange())
        let original = text.substring(with: lines)
        var parts = original.components(separatedBy: "\n")
        let trailing = parts.last == "" ? parts.removeLast() : nil
        let all = parts.allSatisfy { $0.range(of: #"^\s*[-*+] \[[ xX]\] "#, options: .regularExpression) != nil }
        parts = parts.map { line in
            if all { return line.replacingOccurrences(of: #"^(\s*)[-*+] \[[ xX]\] "#, with: "$1", options: .regularExpression) }
            if line.range(of: #"^\s*[-*+] \[[ xX]\] "#, options: .regularExpression) != nil { return line }
            if line.range(of: #"^\s*[-*+] "#, options: .regularExpression) != nil {
                return line.replacingOccurrences(of: #"^(\s*)[-*+] "#, with: "$1- [ ] ", options: .regularExpression)
            }
            return "- [ ] " + line
        }
        replace(lines, with: parts.joined(separator: "\n") + (trailing != nil ? "\n" : ""))
        window?.makeFirstResponder(self)
    }

    /// An edit that undo and the text's delegate both see.
    private func replace(_ range: NSRange, with replacement: String) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }
}

/// Draws a checklist's "[ ]" / "[x]" as a box: outlined while open, filled green with a check once
/// done. The Markdown underneath stays plain text.
final class MarkdownLayoutManager: NSLayoutManager {
    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(MarkdownStyle.checkboxKey, in: characters) { value, range, _ in
            guard let done = value as? Bool else { return }
            var rect = boundingRect(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
            rect = rect.offsetBy(dx: origin.x, dy: origin.y)
            let side: CGFloat = 14
            let box = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2 + 0.5, width: side, height: side)
            let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: 4, yRadius: 4)
            if done {
                NSColor(StripPalette.doneInk).setFill()
                path.fill()
                let check = NSBezierPath()
                check.move(to: NSPoint(x: box.minX + 3.8, y: box.midY + 0.3))
                check.line(to: NSPoint(x: box.minX + 6.1, y: box.maxY - 4))
                check.line(to: NSPoint(x: box.maxX - 3.4, y: box.minY + 4))
                check.lineWidth = 1.8
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                NSColor.white.setStroke()
                check.stroke()
            } else {
                NSColor.secondaryLabelColor.withAlphaComponent(0.7).setStroke()
                path.lineWidth = 1.3
                path.stroke()
            }
        }
    }
}

enum MarkdownStyle {
    static let body = NSFont.systemFont(ofSize: 14)
    static let checkboxKey = NSAttributedString.Key("SwitchboardCheckbox")
    private static let code = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    /// A faint tint in both light and dark.
    private static let codeBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.05)
    }

    /// "[ ]" or "[x]" in a checklist line ("- [ ] milk"), as a range within the line.
    static func checkbox(in line: String) -> NSRange? {
        guard let match = line.range(of: #"^\s*[-*+] \[[ xX]\]"#, options: .regularExpression) else { return nil }
        let end = line.distance(from: line.startIndex, to: match.upperBound)
        return NSRange(location: end - 3, length: 3)
    }

    static func apply(to view: NSTextView) {
        guard let storage = view.textStorage else { return }
        let text = storage.string as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.25
        paragraph.paragraphSpacing = 3
        storage.beginEditing()
        storage.setAttributes([.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph],
                              range: NSRange(location: 0, length: text.length))
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byLines) { line, range, _, _ in
            guard let line else { return }
            style(line: line, at: range, in: storage)
        }
        storage.endEditing()
        view.typingAttributes = [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }

    private static func style(line: String, at range: NSRange, in storage: NSTextStorage) {
        let ns = line as NSString
        func sub(_ r: NSRange) -> NSRange { NSRange(location: range.location + r.location, length: r.length) }
        // Headings: more space above than below, and the marks faded.
        if let match = line.range(of: #"^#{1,3} "#, options: .regularExpression) {
            let level = line.distance(from: match.lowerBound, to: match.upperBound) - 1
            let size: CGFloat = [20, 17, 15][min(level, 3) - 1]
            let heading = NSMutableParagraphStyle()
            heading.lineHeightMultiple = 1.15
            heading.paragraphSpacingBefore = level == 1 ? 10 : 6
            heading.paragraphSpacing = 2
            storage.addAttributes([.font: NSFont.systemFont(ofSize: size, weight: .bold), .paragraphStyle: heading], range: range)
            storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: sub(NSRange(location: 0, length: level)))
        }
        // Checklists: the box is drawn by MarkdownLayoutManager; a done item is struck through.
        if let box = checkbox(in: line) {
            let done = ns.substring(with: box).lowercased() == "[x]"
            // The "- " before the box takes no room, so boxes line up with the text around them.
            let marker = NSRange(location: 0, length: box.location)
            storage.addAttributes([.foregroundColor: NSColor.clear, .font: NSFont.systemFont(ofSize: 0.1)], range: sub(marker))
            storage.addAttributes([.foregroundColor: NSColor.clear, checkboxKey: done, .font: code], range: sub(box))
            if done {
                // Strike the words, not the space before them.
                var start = NSMaxRange(box)
                while start < ns.length, ns.character(at: start) == 32 { start += 1 }
                let rest = NSRange(location: start, length: ns.length - start)
                storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                       .strikethroughColor: NSColor.tertiaryLabelColor,
                                       .foregroundColor: NSColor.secondaryLabelColor], range: sub(rest))
            }
        } else if let bullet = line.range(of: #"^\s*([-*+]|\d+[.)]) "#, options: .regularExpression) {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: sub(NSRange(bullet, in: line)))
        }
        // Block quotes.
        if line.hasPrefix(">") {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range)
        }
        // Inline code.
        for match in matches(#"`[^`\n]+`"#, in: line) {
            storage.addAttributes([.font: code, .backgroundColor: codeBackground], range: sub(match))
        }
        // Links.
        for match in matches(#"https?://[^\s)>\]]+"#, in: line) {
            if let url = URL(string: ns.substring(with: match)) {
                storage.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand],
                                      range: sub(match))
            }
        }
        // **bold** and *italic*.
        for match in matches(#"\*\*[^*\n]+\*\*"#, in: line) {
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .semibold), range: sub(match))
        }
        for match in matches(#"(?<![*\w])\*[^*\n]+\*(?![*\w])"#, in: line) {
            storage.addAttribute(.font, value: NSFontManager.shared.convert(body, toHaveTrait: .italicFontMask), range: sub(match))
        }
    }

    private static func matches(_ pattern: String, in line: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length)).map(\.range)
    }
}

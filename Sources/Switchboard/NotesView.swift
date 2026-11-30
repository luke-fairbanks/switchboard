import AppKit
import SwiftUI

/// The Notes window: your notes down the left (pinned first, then the latest), the note on the right.
@MainActor
final class NotesWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let store = NotesStore()
    let ui = NotesUI()

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Notes"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "notes")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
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

/// What's selected and being typed, shared by the list and the editor.
@MainActor
final class NotesUI: ObservableObject {
    @Published var selection: String?
    @Published var query = ""
    /// Set to put the cursor in the title of a new note.
    @Published var focusTitle = 0

    func newNote(in store: NotesStore) {
        settle(store)
        selection = store.create().id
        focusTitle += 1
    }

    /// Done with the selected note: its file takes its title's name.
    func settle(_ store: NotesStore) {
        guard let id = selection else { return }
        let settled = store.settleName(id)
        if settled != id { selection = settled }
        store.editing = nil
    }
}

struct NotesView: View {
    @ObservedObject var store: NotesStore
    @ObservedObject var ui: NotesUI

    private var shown: [Note] {
        let query = ui.query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return store.sorted }
        return store.sorted.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.body.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { ui.selection }, set: { id in
                guard id != ui.selection else { return }
                ui.settle(store)
                ui.selection = id
            })) {
                let pinned = shown.filter { store.pinned.contains($0.id) }
                let rest = shown.filter { !store.pinned.contains($0.id) }
                if pinned.isEmpty {
                    ForEach(rest) { row($0) }
                } else {
                    Section("Pinned") { ForEach(pinned) { row($0) } }
                    Section("Notes") { ForEach(rest) { row($0) } }
                }
            }
            .searchable(text: $ui.query, placement: .sidebar, prompt: "Search notes")
            .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
            .toolbar {
                ToolbarItem {
                    Button { ui.newNote(in: store) } label: { Label("New note", systemImage: "square.and.pencil") }
                        .keyboardShortcut("n", modifiers: .command)
                        .help("New note (⌘N, or ⌃⌥N from anywhere)")
                }
            }
        } detail: {
            if let id = ui.selection, store.note(id) != nil {
                NoteEditor(store: store, ui: ui, id: id).id(id)
            } else {
                ContentUnavailableView {
                    Label(store.notes.isEmpty ? "No notes yet" : "No note selected", systemImage: "note.text")
                } description: {
                    Text("⌘N starts one here; ⌃⌥N starts one from anywhere.")
                } actions: {
                    Button("New note") { ui.newNote(in: store) }
                }
            }
        }
        .onAppear { if ui.selection == nil { ui.selection = store.sorted.first?.id } }
    }

    private func row(_ note: Note) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if store.pinned.contains(note.id) {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary)
                }
                Text(note.title.isEmpty ? "Untitled" : note.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                let list = note.checklist
                if list.open + list.done > 0 {
                    Text("\(list.done)/\(list.open + list.done)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(list.open == 0 ? StripPalette.doneInk : .secondary)
                }
            }
            HStack(spacing: 6) {
                Text(shortAgo(note.modified)).foregroundStyle(.tertiary)
                Text(note.excerpt.isEmpty ? "No text" : note.excerpt).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.system(size: 11.5))
        }
        .padding(.vertical, 3)
        .tag(note.id)
        .contextMenu {
            Button(store.pinned.contains(note.id) ? "Unpin" : "Pin") { store.togglePin(note.id) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.file(note.id)]) }
            Divider()
            Button("Delete", role: .destructive) { delete(note.id) }
        }
    }

    private func delete(_ id: String) {
        let next = shown.first { $0.id != id }?.id
        store.trash(id)
        if ui.selection == id { ui.selection = next }
    }
}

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
        VStack(alignment: .leading, spacing: 0) {
            TextField("Title", text: $title)
                .font(.system(size: 24, weight: .bold))
                .textFieldStyle(.plain)
                .focused($titleFocused)
                .padding(.horizontal, 28)
                .padding(.top, 14)
                .onSubmit { titleFocused = false }
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 28)
                .padding(.top, 4)
                .padding(.bottom, 8)
            MarkdownEditor(text: $text, makeChecklist: markChecklist)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .toolbar {
            ToolbarItemGroup {
                Button { markChecklist += 1 } label: { Label("Checklist", systemImage: "checklist") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .help("Make the line a checklist item (⇧⌘L)")
                Button { store.togglePin(id) } label: {
                    Label(store.pinned.contains(id) ? "Unpin" : "Pin", systemImage: store.pinned.contains(id) ? "pin.slash" : "pin")
                }
                .help(store.pinned.contains(id) ? "Unpin" : "Pin to the top of the list")
            }
        }
        .onAppear {
            guard let note = store.note(id) else { return }
            title = note.title
            text = note.body
            if note.title.isEmpty || ui.focusTitle > 0 { titleFocused = true; ui.focusTitle = 0 }
        }
        .onChange(of: title) { _, _ in saveSoon() }
        .onChange(of: text) { _, _ in saveSoon() }
        .onChange(of: titleFocused) { _, focused in if !focused { flush(); ui.settle(store) } }
        .onChange(of: store.notes) { _, _ in
            // Changed outside while not being typed in: show the new text.
            guard store.editing != id, let note = store.note(id), note.title != title || note.body != text else { return }
            title = note.title
            text = note.body
        }
        .onDisappear { flush() }
    }

    private var detail: String {
        let list = Note(id: id, title: title, body: text, modified: Date()).checklist
        let edited = store.note(id).map { "Edited \(shortAgo($0.modified)) ago" } ?? ""
        let checklist = list.open + list.done > 0 ? " · \(list.done) of \(list.open + list.done) done" : ""
        return (edited == "Edited now ago" ? "Edited just now" : edited) + checklist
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

/// Plain Markdown, styled as you type: headings, lists, checklists (click a box to tick it), links
/// and inline code. Return carries a list or checklist on; Return on an empty item ends it.
struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    /// Bumped to turn the lines at the cursor into checklist items.
    var makeChecklist: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let view = MarkdownTextView(frame: .zero)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isHorizontallyResizable = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = MarkdownStyle.body
        view.textContainerInset = NSSize(width: 24, height: 6)
        view.drawsBackground = false
        view.delegate = context.coordinator
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.string = text
        scroll.documentView = view
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        MarkdownStyle.apply(to: view)
        context.coordinator.lastChecklist = makeChecklist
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
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        var lastChecklist = 0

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
    /// A click on a checklist's box ("[ ]" or "[x]") ticks or unticks it.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let text = string as NSString
        if index <= text.length {
            let line = text.lineRange(for: NSRange(location: min(index, max(0, text.length - 1)), length: 0))
            if let box = MarkdownStyle.checkbox(in: text.substring(with: line)) {
                let boxRange = NSRange(location: line.location + box.location, length: box.length)
                // Generous: the box or the space around it.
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
        if let number = Int(marker.trimmingCharacters(in: .whitespaces).dropLast(2)) {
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
    }

    /// An edit that undo and the text's delegate both see.
    private func replace(_ range: NSRange, with replacement: String) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }
}

enum MarkdownStyle {
    static let body = NSFont.systemFont(ofSize: 14)
    private static let code = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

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
        paragraph.lineHeightMultiple = 1.2
        paragraph.paragraphSpacing = 2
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
        // Headings.
        if let match = line.range(of: #"^#{1,3} "#, options: .regularExpression) {
            let level = line.distance(from: match.lowerBound, to: match.upperBound) - 1
            let size: CGFloat = [20, 17, 15][min(level, 3) - 1]
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .bold), range: range)
            storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: sub(NSRange(location: 0, length: level)))
        }
        // Checklists: the box in the accent color, a done item struck through.
        if let box = checkbox(in: line) {
            let done = ns.substring(with: box).lowercased() == "[x]"
            storage.addAttribute(.font, value: code, range: sub(box))
            storage.addAttribute(.foregroundColor, value: done ? NSColor(StripPalette.doneInk) : NSColor.controlAccentColor, range: sub(box))
            if done {
                let rest = NSRange(location: NSMaxRange(box), length: ns.length - NSMaxRange(box))
                storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                       .foregroundColor: NSColor.secondaryLabelColor], range: sub(rest))
            }
        } else if let bullet = line.range(of: #"^\s*([-*+]|\d+[.)]) "#, options: .regularExpression) {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: sub(NSRange(bullet, in: line)))
        }
        // Inline code.
        for match in matches(#"`[^`\n]+`"#, in: line) {
            storage.addAttributes([.font: code, .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.25)], range: sub(match))
        }
        // Links.
        for match in matches(#"https?://[^\s)>\]]+"#, in: line) {
            if let url = URL(string: ns.substring(with: match)) {
                storage.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue], range: sub(match))
            }
        }
        // **bold**
        for match in matches(#"\*\*[^*\n]+\*\*"#, in: line) {
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .semibold), range: sub(match))
        }
    }

    private static func matches(_ pattern: String, in line: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length)).map(\.range)
    }
}

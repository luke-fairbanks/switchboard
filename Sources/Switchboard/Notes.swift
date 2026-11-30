import Foundation

/// A note: one Markdown file whose first "# " line is its title. The file is named after the title
/// ("To do tonight" → to-do-tonight.md), the way the EaveSide taskboard named them, so agents,
/// Obsidian and any editor read the same files.
struct Note: Identifiable, Equatable {
    /// The file name without ".md".
    let id: String
    var title: String
    var body: String
    var modified: Date

    var excerpt: String {
        body.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            .map { $0.replacingOccurrences(of: #"^([-*+]\s+(\[[ xX]\]\s+)?|#+\s+)"#, with: "", options: .regularExpression) } ?? ""
    }

    /// Open and done checklist items ("- [ ]" and "- [x]").
    var checklist: (open: Int, done: Int) {
        var open = 0, done = 0
        for line in body.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- [ ]") || t.hasPrefix("* [ ]") { open += 1 }
            if t.hasPrefix("- [x]") || t.hasPrefix("- [X]") || t.hasPrefix("* [x]") { done += 1 }
        }
        return (open, done)
    }

    /// "# Title\n\nbody", ending in a newline.
    var fileText: String {
        let text = "# \(title.isEmpty ? "Untitled" : title)\n\n" + body.replacingOccurrences(of: #"^\s*\n"#, with: "", options: .regularExpression)
        return text.hasSuffix("\n") ? text : text + "\n"
    }

    static func parse(id: String, text: String, modified: Date) -> Note {
        var lines = text.components(separatedBy: "\n")
        var title = id
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[first].hasPrefix("# ") {
            title = String(lines[first].dropFirst(2)).trimmingCharacters(in: .whitespaces)
            lines.removeSubrange(0...first)
        }
        let body = lines.joined(separator: "\n").replacingOccurrences(of: #"^\s*\n"#, with: "", options: .regularExpression)
        return Note(id: id, title: title, body: body.hasSuffix("\n") ? String(body.dropLast()) : body, modified: modified)
    }

    /// The taskboard's file names: lowercase letters, digits and dashes, at most 60 characters.
    static func slug(_ title: String) -> String {
        let folded = title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        let kept = folded.unicodeScalars.filter { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789 \t-").contains($0) }
        let slug = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"[\s-]+"#, with: "-", options: .regularExpression)
        let trimmed = String(slug.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "untitled" : trimmed
    }
}

/// Your notes, read from and saved to a folder of Markdown files. Changes made outside (an agent,
/// Obsidian) show up within a couple of seconds while the Notes window is open.
@MainActor
final class NotesStore: ObservableObject {
    @Published private(set) var notes: [Note] = []
    @Published private(set) var pinned: Set<String>
    let folder: URL

    /// The EaveSide taskboard's notes folder when it's there (agents already know to look in it),
    /// otherwise ~/Documents/Notes. Change it with `defaults write local.switchboard.app notesFolder <path>`.
    nonisolated static var defaultFolder: URL {
        if let custom = UserDefaults.standard.string(forKey: "notesFolder") { return URL(fileURLWithPath: custom) }
        let taskboard = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Programming/EaveSide/taskboard/notes")
        if FileManager.default.fileExists(atPath: taskboard.path) { return taskboard }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Notes")
    }

    private var stamps: [String: Date] = [:]
    private var timer: Timer?
    /// The note being typed in, which outside changes don't overwrite.
    var editing: String?

    init(folder: URL = NotesStore.defaultFolder) {
        self.folder = folder
        pinned = Set(UserDefaults.standard.stringArray(forKey: "pinnedNotes") ?? [])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    /// Pinned first (in the order pinned), then the most recently changed.
    var sorted: [Note] {
        notes.sorted { a, b in
            let (pa, pb) = (pinned.contains(a.id), pinned.contains(b.id))
            return pa != pb ? pa : a.modified > b.modified
        }
    }

    func note(_ id: String) -> Note? { notes.first { $0.id == id } }

    /// Checks the folder for changes every two seconds while something is watching.
    func watch(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        guard on else { return }
        reload()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var found: [String: Date] = [:]
        for file in files where file.pathExtension == "md" {
            found[file.deletingPathExtension().lastPathComponent] =
                (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        guard found != stamps else { return }
        var updated = notes.filter { found[$0.id] != nil }
        for (id, modified) in found where stamps[id] != modified && id != editing {
            guard let text = try? String(contentsOf: file(id), encoding: .utf8) else { continue }
            let note = Note.parse(id: id, text: text, modified: modified)
            if let i = updated.firstIndex(where: { $0.id == id }) { updated[i] = note } else { updated.append(note) }
        }
        stamps = found
        notes = updated
    }

    @discardableResult
    func create(title: String = "") -> Note {
        let id = freeID(Note.slug(title.isEmpty ? "untitled" : title))
        let note = Note(id: id, title: title, body: "", modified: Date())
        write(note)
        notes.append(note)
        return note
    }

    /// Saves as you type. The file keeps its name until `settleName` (so a title being typed doesn't
    /// rename the file on every key).
    func save(_ note: Note) {
        var note = note
        note.modified = Date()
        if let i = notes.firstIndex(where: { $0.id == note.id }) { notes[i] = note } else { notes.append(note) }
        write(note)
    }

    /// Renames the file to match its title, once you're done with the title. Returns the new id.
    @discardableResult
    func settleName(_ id: String) -> String {
        guard let note = note(id), !note.title.isEmpty else { return id }
        // Already named after it (or after it plus "-2"): leave it, as the taskboard did.
        let wanted = Note.slug(note.title)
        guard !id.hasPrefix(wanted) else { return id }
        let target = freeID(wanted, current: id)
        guard target != id else { return id }
        do {
            try FileManager.default.moveItem(at: file(id), to: file(target))
        } catch {
            return id
        }
        if let i = notes.firstIndex(where: { $0.id == id }) {
            notes[i] = Note(id: target, title: note.title, body: note.body, modified: note.modified)
        }
        if pinned.remove(id) != nil { pinned.insert(target); savePins() }
        stamps[target] = stamps.removeValue(forKey: id)
        return target
    }

    /// Moves the file to .trash in the same folder, like the taskboard did.
    func trash(_ id: String) {
        let trash = folder.appendingPathComponent(".trash")
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? FileManager.default.moveItem(at: file(id), to: trash.appendingPathComponent("\(id)-\(stamp).md"))
        notes.removeAll { $0.id == id }
        stamps.removeValue(forKey: id)
        if pinned.remove(id) != nil { savePins() }
    }

    func togglePin(_ id: String) {
        if pinned.remove(id) == nil { pinned.insert(id) }
        savePins()
    }

    func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".md") }

    private func write(_ note: Note) {
        try? note.fileText.write(to: file(note.id), atomically: true, encoding: .utf8)
        stamps[note.id] = (try? file(note.id).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
    }

    private func freeID(_ base: String, current: String? = nil) -> String {
        var id = base
        var n = 2
        while id != current, FileManager.default.fileExists(atPath: file(id).path) {
            id = "\(base)-\(n)"
            n += 1
        }
        return id
    }

    private func savePins() { UserDefaults.standard.set(Array(pinned), forKey: "pinnedNotes") }
}

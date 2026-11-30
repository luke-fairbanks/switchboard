import XCTest
@testable import Switchboard

final class NotesTests: XCTestCase {
    func testReadsAndWritesTheTaskboardsFormat() {
        let text = "# to do\n\nPriorities:\n- agentic workflow\n- simple mode\n"
        let note = Note.parse(id: "to-do", text: text, modified: Date())
        XCTAssertEqual(note.title, "to do")
        XCTAssertEqual(note.body, "Priorities:\n- agentic workflow\n- simple mode")
        XCTAssertEqual(note.fileText, text)
        XCTAssertEqual(note.excerpt, "Priorities:")
        // No title line: the file name stands in.
        XCTAssertEqual(Note.parse(id: "scratch", text: "just text", modified: Date()).title, "scratch")
    }

    func testFileNamesMatchTheTaskboards() {
        XCTAssertEqual(Note.slug("To do tonight"), "to-do-tonight")
        XCTAssertEqual(Note.slug("Supplements / RoofSide"), "supplements-roofside")
        XCTAssertEqual(Note.slug("Café  plans -- v2"), "cafe-plans-v2")
        XCTAssertEqual(Note.slug("!!!"), "untitled")
        XCTAssertEqual(Note.slug(String(repeating: "a", count: 80)).count, 60)
    }

    func testCountsChecklistItems() {
        let note = Note(id: "x", title: "x", body: "- [ ] milk\n- [x] eggs\n- [X] bread\n- plain", modified: Date())
        XCTAssertEqual(note.checklist.open, 1)
        XCTAssertEqual(note.checklist.done, 2)
        XCTAssertEqual(note.excerpt, "milk")
    }

    @MainActor
    func testEmptyNotesGoAndUntitledOnesTakeTheirFirstLine() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NotesStore(folder: folder)
        let empty = store.create()
        XCTAssertTrue(store.discardIfEmpty(empty.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file(empty.id).path))

        let note = store.create()
        store.save(Note(id: note.id, title: "", body: "Call the roofer\n- [ ] get a quote", modified: note.modified))
        store.titleFromFirstLine(note.id)
        XCTAssertEqual(store.note(note.id)?.title, "Call the roofer")
        XCTAssertEqual(store.note(note.id)?.body, "- [ ] get a quote")
        // A list first isn't a title.
        let list = store.create()
        store.save(Note(id: list.id, title: "", body: "- [ ] milk", modified: list.modified))
        store.titleFromFirstLine(list.id)
        XCTAssertEqual(store.note(list.id)?.title, "")
    }

    @MainActor
    func testDeleteCanBeUndone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NotesStore(folder: folder)
        let note = store.create(title: "Keep me")
        let trashed = try XCTUnwrap(store.trash(note.id))
        XCTAssertNil(store.note(note.id))
        XCTAssertEqual(store.restore(trashed, as: note.id), note.id)
        XCTAssertEqual(store.note(note.id)?.title, "Keep me")
    }

    func testListDates() {
        let now = Date()
        let calendar = Calendar.current
        XCTAssertEqual(NotesView.when(now, now: now), now.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(NotesView.when(calendar.date(byAdding: .day, value: -1, to: now)!, now: now), "Yesterday")
        let old = calendar.date(byAdding: .day, value: -40, to: now)!
        XCTAssertEqual(NotesView.when(old, now: now), old.formatted(date: .numeric, time: .omitted))
    }

    @MainActor
    func testCreateRenameAndTrash() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NotesStore(folder: folder)
        let note = store.create()
        XCTAssertEqual(note.id, "untitled")
        store.save(Note(id: note.id, title: "Vexcel call", body: "- [ ] send the deck", modified: note.modified))
        let renamed = store.settleName(note.id)
        XCTAssertEqual(renamed, "vexcel-call")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("vexcel-call.md"), encoding: .utf8),
                       "# Vexcel call\n\n- [ ] send the deck\n")
        // A second note with the same title gets its own file.
        let second = store.create(title: "Vexcel call")
        XCTAssertEqual(second.id, "vexcel-call-2")
        store.trash(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("vexcel-call.md").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".trash").path).count, 1)
        // Written outside (an agent, Obsidian): picked up on the next look.
        try "# From an agent\n\nhello\n".write(to: folder.appendingPathComponent("from-an-agent.md"), atomically: true, encoding: .utf8)
        store.reload()
        XCTAssertEqual(store.note("from-an-agent")?.body, "hello")
    }
}

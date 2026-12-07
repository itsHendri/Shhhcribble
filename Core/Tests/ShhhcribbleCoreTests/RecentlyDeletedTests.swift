import XCTest
@testable import ShhhcribbleCore
import SQLite3

/// The Recently Deleted bin: a binned note leaves every live list, waits 30
/// days, and can come back.
@MainActor
final class RecentlyDeletedTests: XCTestCase {

    private var folder: URL!
    private var path: String { folder.appendingPathComponent("library.sqlite").path }

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shhhcribble-bin-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private let day: TimeInterval = 86_400
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func raw(_ sql: String) {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return }
        sqlite3_exec(handle, sql, nil, nil, nil)
        sqlite3_close(handle)
    }

    private func hasColumn(_ name: String) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(notes);", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1), String(cString: c) == name { return true }
        }
        return false
    }

    func testBinningTakesANoteOutOfEveryLiveList() {
        let store = TranscriptStore(path: ":memory:")
        let keep = Note(text: "Keep me")
        var bin = Note(text: "Bin me")
        bin.stuck = true
        store.addNote(keep)
        store.addNote(bin)
        let written = store.notes[1].modifiedAt

        store.trashNote(id: bin.id, now: base)

        XCTAssertEqual(store.notes.map(\.id), [keep.id])
        XCTAssertEqual(store.trashedNotes.map(\.id), [bin.id])
        XCTAssertEqual(store.trashedNotes[0].deletedAt, base)
        XCTAssertEqual(store.trashedNotes[0].trashChangedAt, base)
        XCTAssertFalse(store.trashedNotes[0].stuck, "a binned note leaves the screen")
        XCTAssertEqual(store.trashedNotes[0].modifiedAt, written, "binning is not an edit")
        XCTAssertTrue(store.stuckNotes.isEmpty)
        XCTAssertTrue(store.notes(matching: "Bin").isEmpty)
    }

    func testABinnedTaskHasNoAlert() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "Call the bank", dueAt: base)
        store.trashNote(id: task.id, now: base)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertTrue(ReminderPlanner.dueNotes(in: store.notes, asOf: base.addingTimeInterval(60)).isEmpty)
    }

    func testRestoreBringsItBackAndItSurvivesAReopen() {
        let id: UUID
        do {
            let store = TranscriptStore(path: path)
            store.addNote(Note(text: "First"))
            let note = Note(text: "Second")
            store.addNote(note)
            id = note.id
            store.trashNote(id: id, now: base)
            store.addNote(Note(text: "Third"))
        }
        do {
            let reopened = TranscriptStore(path: path)
            XCTAssertEqual(reopened.notes.map(\.text), ["First", "Third"])
            XCTAssertEqual(reopened.trashedNotes.map(\.id), [id])
            reopened.restoreNote(id: id, now: base.addingTimeInterval(60))
            XCTAssertEqual(reopened.notes.map(\.text), ["First", "Third", "Second"])
            XCTAssertNil(reopened.notes.last?.deletedAt)
            XCTAssertEqual(reopened.notes.last?.trashChangedAt, base.addingTimeInterval(60))
            XCTAssertTrue(reopened.trashedNotes.isEmpty)
        }
        let again = TranscriptStore(path: path)
        XCTAssertEqual(again.notes.map(\.text), ["First", "Third", "Second"], "order holds across a launch")
    }

    func testOrderHoldsAcrossBinningAndAddingAndDeleting() {
        let store = TranscriptStore(path: path)
        store.addNote(Note(text: "A"))
        let b = Note(text: "B")
        store.addNote(b)
        store.trashNote(id: b.id)
        store.addNote(Note(text: "C"))
        let d = Note(text: "D")
        store.addNote(d)
        store.addNote(Note(text: "E"))
        store.deleteNote(id: d.id)
        store.restoreNote(id: b.id)
        XCTAssertEqual(store.notes.map(\.text), ["A", "C", "E", "B"])
        for _ in 0..<5 {
            XCTAssertEqual(TranscriptStore(path: path).notes.map(\.text), ["A", "C", "E", "B"])
        }
    }

    func testAStaleSaveCannotTakeANoteOutOfTheBin() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "Old copy")
        store.addNote(note)
        let stale = store.notes[0]
        store.trashNote(id: note.id)
        var edited = stale
        edited.text = "Saved late"
        store.updateNote(edited)
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertEqual(store.trashedNotes.first?.text, "Old copy")
    }

    func testEmptyingTheBinDeletesOnlyTheBin() {
        let store = TranscriptStore(path: ":memory:")
        let live = Note(text: "Live")
        let gone = Note(text: "Gone")
        store.addNote(live)
        store.addNote(gone)
        store.trashNote(id: gone.id)
        store.emptyTrash()
        XCTAssertEqual(store.notes.map(\.id), [live.id])
        XCTAssertTrue(store.trashedNotes.isEmpty)
        XCTAssertEqual(store.liveCounts().notes, 1)
    }

    func testDeleteForGoodFromTheBin() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "Gone")
        store.addNote(note)
        store.trashNote(id: note.id)
        store.deleteNote(id: note.id)
        XCTAssertTrue(store.trashedNotes.isEmpty)
        XCTAssertEqual(store.liveCounts().notes, 0)
    }

    func testOnlyNotesBinnedLongerThanThirtyDaysExpire() {
        let store = TranscriptStore(path: ":memory:")
        let old = Note(text: "Old")
        let recent = Note(text: "Recent")
        store.addNote(old)
        store.addNote(recent)
        store.trashNote(id: old.id, now: base)
        store.trashNote(id: recent.id, now: base.addingTimeInterval(20 * day))

        XCTAssertEqual(store.purgeTrash(now: base.addingTimeInterval(29 * day)), 0)
        XCTAssertEqual(store.purgeTrash(now: base.addingTimeInterval(31 * day)), 1)
        XCTAssertEqual(store.trashedNotes.map(\.id), [recent.id])
        XCTAssertEqual(store.liveCounts().notes, 1)
    }

    func testOpeningTheLibraryPurgesExpiredNotes() {
        do {
            let store = TranscriptStore(path: path)
            let note = Note(text: "Long gone")
            store.addNote(note)
            store.trashNote(id: note.id, now: Date().addingTimeInterval(-40 * day))
        }
        let opened = TranscriptStore.makeDefault(at: URL(fileURLWithPath: path), runLegacyMacMigrations: false)
        XCTAssertTrue(opened.trashedNotes.isEmpty)
    }

    func testABinnedRecordingIsNotAddedAgain() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "From the recorder")
        store.addNote(note)
        store.trashNote(id: note.id)
        XCTAssertFalse(store.addNoteIfAbsent(note))
        XCTAssertTrue(store.notes.isEmpty)
    }

    func testAnImportedBinnedNoteLandsInTheBin() {
        let store = TranscriptStore(path: ":memory:")
        var note = Note(text: "Binned elsewhere")
        note.deletedAt = base
        note.trashChangedAt = base
        store.addNote(note)
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertEqual(store.trashedNotes.map(\.id), [note.id])
    }

    func testTheWidgetCannotSeeOrTickABinnedTask() {
        let store = TranscriptStore(path: path)
        let task = store.addTask(text: "Binned task", dueAt: base)
        let note = Note(text: "Binned note")
        store.addNote(note)
        store.trashNote(id: task.id)
        store.trashNote(id: note.id)

        let reader = LibraryReader(path: path)
        XCTAssertTrue(reader.isUsable)
        XCTAssertEqual(reader.openTasks(), [])
        XCTAssertEqual(reader.openTaskCount(), 0)
        XCTAssertEqual(reader.overdueTaskCount(asOf: base.addingTimeInterval(10 * day)), 0)
        XCTAssertEqual(reader.recentNotes(), [])
        XCTAssertNil(reader.note(id: note.id))
        XCTAssertFalse(reader.setTaskDone(id: task.id, done: true))
    }

    func testALibraryFromVersion18KeepsItsNotesLive() {
        let id: UUID
        do {
            let store = TranscriptStore(path: path)
            let note = Note(text: "Before the bin")
            store.addNote(note)
            id = note.id
        }
        raw("ALTER TABLE notes DROP COLUMN deletedAt;")
        raw("ALTER TABLE notes DROP COLUMN trashChangedAt;")
        raw("PRAGMA user_version = 18;")
        XCTAssertFalse(hasColumn("deletedAt"), "the column really was dropped")
        let upgraded = TranscriptStore(path: path)
        XCTAssertTrue(upgraded.schemaIsCurrent)
        XCTAssertEqual(upgraded.notes.map(\.id), [id])
        XCTAssertTrue(upgraded.trashedNotes.isEmpty)
    }

    func testABackupCarriesTheBin() throws {
        let store = TranscriptStore(path: path)
        let note = Note(text: "In the bin")
        store.addNote(note)
        store.trashNote(id: note.id)
        let copy = folder.appendingPathComponent("copy.sqlite")
        try store.backup(to: copy)
        XCTAssertEqual(try TranscriptStore.verifiedCounts(at: copy).notes, 1)

        let fresh = TranscriptStore(path: folder.appendingPathComponent("fresh.sqlite").path)
        try fresh.mergeLibrary(from: copy)
        XCTAssertTrue(fresh.notes.isEmpty)
        XCTAssertEqual(fresh.trashedNotes.map(\.id), [note.id])
    }

    func testImportingIntoALibraryWithABinKeepsLiveOrderStable() throws {
        let otherPath = folder.appendingPathComponent("other.sqlite").path
        do {
            let other = TranscriptStore(path: otherPath)
            other.addNote(Note(text: "P"))
            let q = Note(text: "Q")
            other.addNote(q)
            other.trashNote(id: q.id)
            other.addNote(Note(text: "R"))
        }
        let store = TranscriptStore(path: path)
        store.addNote(Note(text: "A"))
        let x = Note(text: "X")
        store.addNote(x)
        store.trashNote(id: x.id)
        store.addNote(Note(text: "B"))
        try store.mergeLibrary(from: URL(fileURLWithPath: otherPath))
        store.addNote(Note(text: "M"))
        let order = store.notes.map(\.text)
        XCTAssertEqual(order, ["A", "B", "P", "R", "M"])
        for _ in 0..<5 {
            XCTAssertEqual(TranscriptStore(path: path).notes.map(\.text), order)
        }
        XCTAssertEqual(Set(store.trashedNotes.map(\.text)), ["X", "Q"])
    }

    func testEmptyingLeavesARowBinnedElsewhereSinceTheListWasShown() {
        let store = TranscriptStore(path: path)
        let seen = Note(text: "Seen in the bin")
        store.addNote(seen)
        store.trashNote(id: seen.id)
        let late = Note(text: "Binned by another process")
        store.addNote(late)
        // Another process bins `late` without telling this store.
        raw("UPDATE notes SET deletedAt = 1, trashChangedAt = 1 WHERE id = '\(late.id.uuidString)';")
        store.emptyTrash()
        XCTAssertEqual(store.liveCounts().notes, 1, "only what the user was shown is deleted")
    }

    func testTheBinStaysNewestFirst() {
        let store = TranscriptStore(path: ":memory:")
        let a = Note(text: "A")
        let b = Note(text: "B")
        store.addNote(a)
        store.addNote(b)
        store.trashNote(id: a.id, now: base.addingTimeInterval(100))
        store.trashNote(id: b.id, now: base)
        XCTAssertEqual(store.trashedNotes.map(\.text), ["A", "B"])
    }

    // MARK: Old done tasks (2026-12-07)

    /// A task done for more than 30 days is deleted for good, not binned;
    /// one done more recently, an open task and a plain note stay.
    func testOldDoneTasksAreDeleted() {
        let store = TranscriptStore(path: ":memory:")
        let old = store.addTask(text: "Old done")
        let recent = store.addTask(text: "Recent done")
        _ = store.addTask(text: "Still open")
        store.addNote(Note(text: "A plain note"))
        store.toggleNoteDone(id: old.id, now: base)
        store.toggleNoteDone(id: recent.id, now: base.addingTimeInterval(20 * day))

        let gone = store.retireDoneTasks(now: base.addingTimeInterval(31 * day))

        XCTAssertEqual(gone, 1)
        XCTAssertTrue(store.trashedNotes.isEmpty, "Done is the task's safety net; it skips the bin.")
        XCTAssertEqual(Set(store.notes.map(\.text)), ["Recent done", "Still open", "A plain note"])
    }

    /// The call every device already makes does it.
    func testPurgeTrashDeletesOldDoneTasks() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "Done long ago")
        store.toggleNoteDone(id: task.id, now: base)
        store.purgeTrash(now: base.addingTimeInterval(29 * day))
        XCTAssertEqual(store.notes.map(\.id), [task.id])
        store.purgeTrash(now: base.addingTimeInterval(31 * day))
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertTrue(store.trashedNotes.isEmpty)
    }

    /// Gone from the file too, so reopening does not bring it back.
    func testTheDeleteReachesTheFile() {
        let store = TranscriptStore(path: path)
        let task = store.addTask(text: "Done long ago")
        store.toggleNoteDone(id: task.id, now: base)
        store.retireDoneTasks(now: base.addingTimeInterval(31 * day))
        let reopened = TranscriptStore(path: path)
        XCTAssertFalse(reopened.notes.contains { $0.id == task.id })
        XCTAssertFalse(reopened.trashedNotes.contains { $0.id == task.id })
    }

    /// Un-ticking and ticking again starts the 30 days over.
    func testRetickingRestartsTheClock() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "Ticked twice")
        store.toggleNoteDone(id: task.id, now: base)
        store.toggleNoteDone(id: task.id, now: base.addingTimeInterval(25 * day))
        store.toggleNoteDone(id: task.id, now: base.addingTimeInterval(26 * day))

        XCTAssertEqual(store.retireDoneTasks(now: base.addingTimeInterval(40 * day)), 0)
        XCTAssertEqual(store.retireDoneTasks(now: base.addingTimeInterval(57 * day)), 1)
    }

    // MARK: Tasks have no bin (2026-12-07)

    /// Recently Deleted lists notes and transcripts, never tasks, even while a
    /// deleted task waits out its Undo.
    func testTheBinListsNoTasks() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "A task")
        let note = Note(text: "A note")
        store.addNote(note)
        store.trashNote(id: task.id, now: base)
        store.trashNote(id: note.id, now: base)
        XCTAssertEqual(store.binItems.map(\.id), [note.id])
        XCTAssertEqual(store.binCount, 1)
    }

    /// After Undo the task is back and nothing deletes it; without Undo it goes.
    func testADeletedTaskGoesUnlessUndone() {
        let store = TranscriptStore(path: ":memory:")
        let kept = store.addTask(text: "Undone")
        let gone = store.addTask(text: "Deleted")
        store.trashNote(id: kept.id, now: base)
        store.trashNote(id: gone.id, now: base)
        store.restoreNote(id: kept.id, now: base.addingTimeInterval(2))

        store.deleteTaskIfStillBinned(id: kept.id)
        store.deleteTaskIfStillBinned(id: gone.id)

        XCTAssertEqual(store.notes.map(\.id), [kept.id])
        XCTAssertTrue(store.trashedNotes.isEmpty)
    }

    /// Only tasks: a binned note is never deleted this way.
    func testDeleteTaskIfStillBinnedLeavesNotes() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "A note")
        store.addNote(note)
        store.trashNote(id: note.id, now: base)
        store.deleteTaskIfStillBinned(id: note.id)
        XCTAssertEqual(store.trashedNotes.map(\.id), [note.id])
    }

    /// purgeTrash clears a task left in the bin, but not one still inside
    /// its Undo time, and never a binned note.
    func testPurgeTrashClearsLeftoverTasks() {
        let store = TranscriptStore(path: ":memory:")
        let leftover = store.addTask(text: "Left behind")
        let fresh = store.addTask(text: "Just deleted")
        let note = Note(text: "A note")
        store.addNote(note)
        store.trashNote(id: leftover.id, now: base)
        store.trashNote(id: note.id, now: base)
        store.trashNote(id: fresh.id, now: base.addingTimeInterval(95))

        store.purgeTrash(now: base.addingTimeInterval(100))

        XCTAssertEqual(Set(store.trashedNotes.map(\.id)), [fresh.id, note.id])
    }
}

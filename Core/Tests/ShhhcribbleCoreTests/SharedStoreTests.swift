import XCTest
@testable import ShhhcribbleCore
import SQLite3

/// The library as more than one process sees it: the new note fields, the
/// logging mode, the light reader a widget uses, and the app noticing what
/// the widget wrote. Every test works on a real file in its own temp folder,
/// because two connections to `:memory:` are two different databases.
@MainActor
final class SharedStoreTests: XCTestCase {

    private var folder: URL!
    private var path: String { folder.appendingPathComponent("library.sqlite").path }

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shhhcribble-shared-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// Run SQL on its own connection, the way another process would.
    @discardableResult
    private func raw(_ sql: String, at file: String? = nil) -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file ?? path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    // MARK: - The new note fields

    func testNewNoteFieldsSurviveAReopen() {
        let id: UUID
        let generated = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let store = TranscriptStore(path: path)
            var note = Note(text: "Spoken on the phone")
            note.tags = ["work", "bank"]
            note.summary = "A short summary."
            note.actionItems = [ActionItem(text: "Call the bank", owner: .me, quote: "I will call the bank")]
            note.summaryGeneratedAt = generated
            note.doneChangedAt = generated
            store.addNote(note)
            id = note.id
        }
        let reopened = TranscriptStore(path: path)
        let note = reopened.notes.first { $0.id == id }
        XCTAssertEqual(note?.tags, ["work", "bank"])
        XCTAssertEqual(note?.summary, "A short summary.")
        XCTAssertEqual(note?.actionItems.first?.quote, "I will call the bank")
        XCTAssertEqual(note?.summaryGeneratedAt, generated)
        XCTAssertEqual(note?.doneChangedAt, generated)
    }

    func testALibraryFromBeforeTheStepKeepsItsNotes() {
        let id: UUID
        do {
            let store = TranscriptStore(path: path)
            let note = Note(text: "Written before the step")
            store.addNote(note)
            id = note.id
        }
        // Put the file back to how version 17 left it.
        for column in ["tags", "summary", "actionItems", "summaryGeneratedAt"] {
            raw("ALTER TABLE notes DROP COLUMN \(column);")
        }
        raw("PRAGMA user_version = 17;")

        let upgraded = TranscriptStore(path: path)
        XCTAssertTrue(upgraded.schemaIsCurrent)
        XCTAssertEqual(upgraded.notes.first { $0.id == id }?.text, "Written before the step")
        XCTAssertEqual(upgraded.notes.first { $0.id == id }?.tags, [])
    }

    func testTickingStampsTheTickTimeBothWays() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "Water the plants")
        let ticked = Date(timeIntervalSince1970: 1_800_000_100)
        let unticked = Date(timeIntervalSince1970: 1_800_000_200)
        store.toggleNoteDone(id: task.id, now: ticked)
        XCTAssertEqual(store.notes.first?.doneChangedAt, ticked)
        store.toggleNoteDone(id: task.id, now: unticked)
        XCTAssertEqual(store.notes.first?.doneChangedAt, unticked)
        XCTAssertNil(store.notes.first?.completedAt)
    }

    func testASummaryIsNotAnEdit() {
        let store = TranscriptStore(path: ":memory:")
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        store.addNote(Note(createdAt: written, modifiedAt: written, text: "A long spoken note"))
        let id = store.notes[0].id
        store.updateNoteSummary(id: id, summary: "Short.", actionItems: [], generatedAt: Date())
        XCTAssertEqual(store.notes[0].summary, "Short.")
        XCTAssertEqual(store.notes[0].modifiedAt, written, "a summary must not reorder lists or win a conflict")
    }

    func testAppendAddsAParagraphAndDropsStaleStyling() {
        let store = TranscriptStore(path: ":memory:")
        var note = Note(text: "First part. \n")
        note.richText = Data([1, 2, 3])
        store.addNote(note)
        store.appendToNote(id: note.id, text: "  Second part.\n")
        XCTAssertEqual(store.notes[0].text, "First part.\n\nSecond part.")
        XCTAssertNil(store.notes[0].richText)

        store.appendToNote(id: note.id, text: "   ")
        XCTAssertEqual(store.notes[0].text, "First part.\n\nSecond part.", "nothing to add changes nothing")
    }

    func testAppendToAnEmptyNoteHasNoLeadingGap() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "")
        store.addNote(note)
        store.appendToNote(id: note.id, text: "Only part.")
        XCTAssertEqual(store.notes[0].text, "Only part.")
    }

    func testAddIfAbsentAddsOnce() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "From the recorder")
        XCTAssertTrue(store.addNoteIfAbsent(note))
        var again = note
        again.text = "The same recording, heard a little differently"
        XCTAssertFalse(store.addNoteIfAbsent(again))
        XCTAssertEqual(store.notes.count, 1)
        XCTAssertEqual(store.notes[0].text, "From the recorder")
    }

    // MARK: - Logging mode

    func testAFileLibraryUsesWriteAheadLogging() {
        _ = TranscriptStore(path: path)
        XCTAssertEqual(raw("PRAGMA journal_mode;")?.lowercased(), "wal")
    }

    func testABackupIsOnePlainFile() throws {
        let store = TranscriptStore(path: path)
        store.addNote(Note(text: "Keep me"))
        let copy = folder.appendingPathComponent("copy.sqlite")
        try store.backup(to: copy)

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(names.contains("copy.sqlite-wal"), "a backup must not leave a log beside it")
        XCTAssertFalse(names.contains("copy.sqlite-shm"))
        XCTAssertEqual(raw("PRAGMA journal_mode;", at: copy.path)?.lowercased(), "delete")
        XCTAssertEqual(try TranscriptStore.verifiedCounts(at: copy).notes, 1)
        // Checking it must not have left anything behind either.
        let after = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(after.contains { $0.hasPrefix("copy.sqlite-") })
    }

    // MARK: - The light reader

    func testTheReaderRefusesAMissingFileAndDoesNotCreateIt() {
        let reader = LibraryReader(path: path)
        XCTAssertFalse(reader.isUsable)
        XCTAssertEqual(reader.openTasks(), [])
        XCTAssertFalse(reader.addDictation(text: "Hello", rawText: "hello"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testTheReaderRefusesAnotherSchema() {
        let task: Note
        do {
            let store = TranscriptStore(path: path)
            task = store.addTask(text: "Left alone")
        }
        raw("PRAGMA user_version = 17;")
        let reader = LibraryReader(path: path)
        XCTAssertFalse(reader.isUsable)
        XCTAssertFalse(reader.setTaskDone(id: task.id, done: true))
        XCTAssertEqual(raw("SELECT done FROM notes;"), "0")
    }

    func testTheReaderOrdersUndatedTasksLikeTheTaskList() {
        let store = TranscriptStore(path: path)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var older = Note(createdAt: base, modifiedAt: base, text: "Older")
        older.isTask = true
        var newer = Note(createdAt: base.addingTimeInterval(60), modifiedAt: base, text: "Newer")
        newer.isTask = true
        store.addNote(older)
        store.addNote(newer)
        let expected = TaskSections.sections(of: store.notes, now: base, calendar: .current).noDate.map(\.id)
        XCTAssertEqual(LibraryReader(path: path).openTasks().map(\.id), expected)
        XCTAssertEqual(expected, [newer.id, older.id])
    }

    func testOpenTasksComeSoonestFirstThenUndated() {
        let store = TranscriptStore(path: path)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let undated = store.addTask(text: "Some day")
        let later = store.addTask(text: "Later", dueAt: base.addingTimeInterval(7200))
        let sooner = store.addTask(text: "Sooner", dueAt: base.addingTimeInterval(3600))
        let done = store.addTask(text: "Already done", dueAt: base)
        store.toggleNoteDone(id: done.id)
        store.addNote(Note(text: "Not a task"))

        let reader = LibraryReader(path: path)
        XCTAssertTrue(reader.isUsable)
        XCTAssertEqual(reader.openTasks().map(\.id), [sooner.id, later.id, undated.id])
        XCTAssertEqual(reader.openTasks(limit: 1).map(\.id), [sooner.id])
        XCTAssertEqual(reader.openTaskCount(), 3)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(reader.overdueTaskCount(asOf: base.addingTimeInterval(5000), calendar: utc), 0,
                       "due earlier today is today, not overdue, as in the app's sections")
        XCTAssertEqual(reader.overdueTaskCount(asOf: base.addingTimeInterval(86_400 * 2), calendar: utc), 2)
        XCTAssertEqual(reader.recentNotes().map(\.text), ["Not a task"])
        XCTAssertEqual(reader.note(id: later.id)?.text, "Later")
    }

    func testAWidgetTickSetsAllFourFieldsAndTheAppSeesIt() {
        let store = TranscriptStore(path: path)
        let task = store.addTask(text: "Call the bank")
        let other = Note(text: "Just a note")
        store.addNote(other)
        let reader = LibraryReader(path: path)
        let when = Date(timeIntervalSince1970: 1_800_000_500)

        XCTAssertFalse(store.reloadIfChangedElsewhere(), "nothing was written elsewhere yet")
        XCTAssertTrue(reader.setTaskDone(id: task.id, done: true, now: when))
        XCTAssertFalse(reader.setTaskDone(id: task.id, done: true, now: when.addingTimeInterval(9)),
                       "a second tap must not stamp again")
        XCTAssertFalse(reader.setTaskDone(id: other.id, done: true), "a plain note cannot be ticked")

        XCTAssertEqual(store.notes.first { $0.id == task.id }?.done, false, "not reloaded yet")
        XCTAssertTrue(store.reloadIfChangedElsewhere())
        let seen = store.notes.first { $0.id == task.id }
        XCTAssertEqual(seen?.done, true)
        XCTAssertEqual(seen?.completedAt, when)
        XCTAssertEqual(seen?.doneChangedAt, when)
        XCTAssertEqual(seen?.modifiedAt, when)
        XCTAssertFalse(store.reloadIfChangedElsewhere(), "already up to date")

        XCTAssertTrue(reader.setTaskDone(id: task.id, done: false, now: when.addingTimeInterval(60)))
        store.reloadIfChangedElsewhere()
        XCTAssertNil(store.notes.first { $0.id == task.id }?.completedAt)
    }

    func testAStaleSaveDoesNotUndoAWidgetTick() {
        let store = TranscriptStore(path: path)
        let task = store.addTask(text: "Call the bank")
        let stale = store.notes[0]
        let when = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded() + 5)
        XCTAssertTrue(LibraryReader(path: path).setTaskDone(id: task.id, done: true, now: when))

        // The app, not yet told, saves an edit of the text from its old copy.
        var edited = stale
        edited.text = "Call the bank about the card"
        store.updateNote(edited)

        let saved = store.notes[0]
        XCTAssertEqual(saved.text, "Call the bank about the card")
        XCTAssertTrue(saved.done, "the tick made in the widget must survive the save")
        XCTAssertEqual(saved.doneChangedAt, when)
        XCTAssertEqual(saved.completedAt, when)
    }

    func testAPhoneNoteKeepsWhereItCameFrom() {
        let id: UUID
        do {
            let store = TranscriptStore(path: path)
            var note = Note(text: "Cleaned words.")
            note.origin = .phone
            note.originDetail = "controlCenter"
            note.rawText = "um cleaned words"
            note.durationSec = 12.5
            store.addNote(note)
            id = note.id
            var edited = store.notes[0]
            edited.text = "Cleaned words, edited."
            store.updateNote(edited)
        }
        let reopened = TranscriptStore(path: path).notes.first { $0.id == id }
        XCTAssertEqual(reopened?.origin, .phone)
        XCTAssertEqual(reopened?.originDetail, "controlCenter")
        XCTAssertEqual(reopened?.rawText, "um cleaned words")
        XCTAssertEqual(reopened?.durationSec, 12.5)
        XCTAssertEqual(reopened?.text, "Cleaned words, edited.")
        // The widget's "latest note" line shows the duration.
        XCTAssertEqual(LibraryReader(path: path).recentNotes(limit: 1).first?.durationSec, 12.5)
        XCTAssertEqual(Note(text: "Typed").origin, .typed)
    }

    func testTheReaderLeavesStylingBehind() {
        let store = TranscriptStore(path: path)
        var note = Note(text: "With a picture")
        note.richText = Data(repeating: 7, count: 4096)
        store.addNote(note)
        let reader = LibraryReader(path: path)
        XCTAssertEqual(reader.recentNotes().first?.text, "With a picture")
        XCTAssertNil(reader.recentNotes().first?.richText)
        XCTAssertNil(reader.note(id: note.id)?.richText)
    }

    func testAReaderOpenedBeforeTheAppMigratedStartsWorking() {
        do { _ = TranscriptStore(path: path) }
        raw("PRAGMA user_version = 17;")
        let reader = LibraryReader(path: path)
        XCTAssertFalse(reader.isUsable)
        raw("PRAGMA user_version = \(LibrarySchema.version);")
        XCTAssertTrue(reader.isUsable)
    }

    func testImportBringsAlongRowsStillInTheLog() throws {
        // A library copied by hand while its app is running: main file plus `-wal`.
        let sourceFolder = folder.appendingPathComponent("other-mac", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let live = sourceFolder.appendingPathComponent("live.sqlite")
        let other = TranscriptStore(path: live.path)
        other.addNote(Note(text: "Only in the log so far"))
        let copied = sourceFolder.appendingPathComponent("copied.sqlite")
        try FileManager.default.copyItem(at: live, to: copied)
        try FileManager.default.copyItem(atPath: live.path + "-wal", toPath: copied.path + "-wal")

        let mine = TranscriptStore(path: path)
        let report = try mine.mergeLibrary(from: copied)
        XCTAssertEqual(report.notes, 1)
        XCTAssertEqual(mine.notes.map(\.text), ["Only in the log so far"])
        _ = other
    }

    func testTurningATaskBackIntoANoteStampsTheTick() {
        let store = TranscriptStore(path: ":memory:")
        let task = store.addTask(text: "Was a task")
        store.toggleNoteDone(id: task.id, now: Date(timeIntervalSince1970: 1_800_000_000))
        let later = Date(timeIntervalSince1970: 1_800_000_900)
        store.setNoteIsTask(id: task.id, isTask: false, now: later)
        XCTAssertFalse(store.notes[0].done)
        XCTAssertEqual(store.notes[0].doneChangedAt, later)
    }

    func testTheAppsOwnWritesDoNotCountAsElsewhere() {
        let store = TranscriptStore(path: path)
        store.addNote(Note(text: "Typed here"))
        store.addDictation(text: "Said here.", rawText: "said here")
        XCTAssertFalse(store.reloadIfChangedElsewhere())
    }

    func testAKeyboardDictationLandsInTheStream() {
        let store = TranscriptStore(path: path)
        let reader = LibraryReader(path: path)
        let id = UUID()
        XCTAssertTrue(reader.addDictation(id: id, text: "Typed by voice.", rawText: "typed by voice"))
        XCTAssertFalse(reader.addDictation(id: id, text: "Again.", rawText: "again"), "the same id is left alone")

        XCTAssertTrue(store.reloadIfChangedElsewhere())
        let saved = store.transcripts.first { $0.id == id }
        XCTAssertEqual(saved?.source, .dictation)
        XCTAssertEqual(saved?.text, "Typed by voice.")
        XCTAssertEqual(saved?.title, "Typed by voice.")
    }

    func testTheSignalReloadsAnObservingStore() {
        let store = TranscriptStore(path: path)
        let task = store.addTask(text: "Ticked from the widget")
        let reloaded = expectation(description: "the store reloads after the signal")
        reloaded.assertForOverFulfill = false
        store.onChangeFromOtherProcess = { reloaded.fulfill() }
        store.observeOtherProcesses()

        LibraryReader(path: path).setTaskDone(id: task.id, done: true)
        wait(for: [reloaded], timeout: 5)
        XCTAssertEqual(store.notes.first { $0.id == task.id }?.done, true)
    }
}

import XCTest
@testable import ShhhcribbleCore
import SQLite3

/// Tasks in the store (back on 2026-11-19) and the pure section rules.
@MainActor
final class TaskStoreTests: XCTestCase {

    private func makeStore() -> TranscriptStore { TranscriptStore(path: ":memory:") }

    private var lisbon: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        lisbon.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    // MARK: - Store

    func testToggleDoneStampsAndClearsCompletedAt() {
        let store = makeStore()
        let task = store.addTask(text: "Call the bank")
        store.toggleNoteDone(id: task.id)
        XCTAssertTrue(store.notes[0].done)
        XCTAssertNotNil(store.notes[0].completedAt)
        store.toggleNoteDone(id: task.id)
        XCTAssertFalse(store.notes[0].done)
        XCTAssertNil(store.notes[0].completedAt)
    }

    func testAPlainNoteCannotBeCheckedOff() {
        let store = makeStore()
        store.addNote(Note(text: "just a note"))
        store.toggleNoteDone(id: store.notes[0].id)
        XCTAssertFalse(store.notes[0].done)
    }

    func testSnoozeReArmsAFiredReminderAndIsNotAnEdit() {
        let store = makeStore()
        let task = store.addTask(text: "t", dueAt: Date(timeIntervalSince1970: 100))
        let edited = store.notes[0].modifiedAt
        store.markNoteReminderFired(id: task.id, at: Date(timeIntervalSince1970: 101))
        XCTAssertFalse(store.notes[0].hasArmedReminder)

        let until = Date(timeIntervalSince1970: 700)
        store.snoozeNote(id: task.id, until: until)
        XCTAssertEqual(store.notes[0].dueAt, until)
        XCTAssertNil(store.notes[0].reminderFiredAt)
        XCTAssertTrue(store.notes[0].hasArmedReminder)
        XCTAssertEqual(store.notes[0].modifiedAt, edited, "an alert and a snooze are not edits")
    }

    func testANewDueTimeReArms() {
        let store = makeStore()
        let task = store.addTask(text: "t", dueAt: Date(timeIntervalSince1970: 100))
        store.markNoteReminderFired(id: task.id)
        store.setNoteDue(id: task.id, dueAt: Date(timeIntervalSince1970: 900))
        XCTAssertTrue(store.notes[0].hasArmedReminder)
        store.setNoteDue(id: task.id, dueAt: nil, allDay: true)
        XCTAssertFalse(store.notes[0].dueAllDay, "no date means no all-day flag either")
        XCTAssertFalse(store.notes[0].hasArmedReminder)
    }

    func testUncheckingDoesNotAlertAgain() {
        let store = makeStore()
        let task = store.addTask(text: "t", dueAt: Date(timeIntervalSince1970: 100))
        store.markNoteReminderFired(id: task.id)
        store.toggleNoteDone(id: task.id)
        store.toggleNoteDone(id: task.id)
        XCTAssertFalse(store.notes[0].hasArmedReminder)
    }

    func testTurningATaskBackIntoANoteClearsTaskState() {
        let store = makeStore()
        let task = store.addTask(text: "t", dueAt: Date(timeIntervalSince1970: 100), dueAllDay: true)
        store.toggleNoteDone(id: task.id)
        store.setNoteIsTask(id: task.id, isTask: false)
        let note = store.notes[0]
        XCTAssertFalse(note.isTask)
        XCTAssertFalse(note.done)
        XCTAssertNil(note.dueAt)
        XCTAssertFalse(note.dueAllDay)
        XCTAssertNil(note.completedAt)
        XCTAssertEqual(note.text, "t")
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testTaskFieldsSurviveAReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tasks-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        var id: UUID!
        do {
            let store = TranscriptStore(path: url.path)
            id = store.addTask(text: "Renew the domain", dueAt: due, dueAllDay: true).id
            store.toggleNoteDone(id: id, now: Date(timeIntervalSince1970: 1_800_000_500))
            store.markNoteReminderFired(id: id, at: Date(timeIntervalSince1970: 1_800_000_100))
        }
        let reopened = TranscriptStore(path: url.path)
        let task = try XCTUnwrap(reopened.notes.first { $0.id == id })
        XCTAssertTrue(task.isTask)
        XCTAssertTrue(task.done)
        XCTAssertTrue(task.dueAllDay)
        XCTAssertEqual(task.dueAt, due)
        XCTAssertEqual(task.completedAt, Date(timeIntervalSince1970: 1_800_000_500))
        XCTAssertEqual(task.reminderFiredAt, Date(timeIntervalSince1970: 1_800_000_100))
    }

    /// A library at schema v14 (every install before 2026-11-19) gains the
    /// one new column and keeps its rows.
    func testAVersion14LibraryMigratesAndKeepsItsNotes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v14-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let store = TranscriptStore(path: url.path)
            store.addNote(Note(text: "from before"))
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE notes DROP COLUMN dueAllDay; PRAGMA user_version = 14;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = TranscriptStore(path: url.path)
        XCTAssertTrue(store.schemaIsCurrent)
        XCTAssertEqual(store.notes.map(\.text), ["from before"])
        XCTAssertFalse(store.notes[0].isTask)
        XCTAssertEqual(store.addTask(text: "new", dueAt: Date(), dueAllDay: true).dueAllDay, true)
    }

    // MARK: - Sections

    func testSectionsSplitByDayInTheGivenCalendar() {
        let now = date(2026, 11, 19, 14, 0)
        var notes: [Note] = []
        func task(_ text: String, due: Date?, done: Date? = nil) {
            var n = Note(text: text)
            n.isTask = true
            n.dueAt = due
            if let done { n.done = true; n.completedAt = done }
            notes.append(n)
        }
        task("overdue", due: date(2026, 11, 18, 23, 59))
        task("earlier today", due: date(2026, 11, 19, 9, 0))
        task("later today", due: date(2026, 11, 19, 23, 59))
        task("tomorrow", due: date(2026, 11, 20, 0, 0))
        task("next week", due: date(2026, 11, 27, 9, 0))
        task("someday", due: nil)
        task("done old", due: nil, done: date(2026, 11, 10))
        task("done new", due: date(2026, 11, 19, 9, 0), done: date(2026, 11, 19, 10))
        notes.append(Note(text: "a plain note"))

        let s = TaskSections.sections(of: notes, now: now, calendar: lisbon)
        XCTAssertEqual(s.overdue.map(\.text), ["overdue"])
        XCTAssertEqual(s.today.map(\.text), ["earlier today", "later today"],
                       "a task due earlier today is still today's, not overdue")
        XCTAssertEqual(s.upcoming.map(\.text), ["tomorrow", "next week"])
        XCTAssertEqual(s.noDate.map(\.text), ["someday"])
        XCTAssertEqual(s.done.map(\.text), ["done new", "done old"])
        XCTAssertEqual(s.dueCount, 3)
    }

    func testAllDayAlertIsNineInTheMorningThatDay() {
        let alert = ReminderPlanner.allDayAlertDate(onSameDayAs: date(2026, 11, 27, 17, 30), calendar: lisbon)
        XCTAssertEqual(alert, date(2026, 11, 27, 9, 0))
    }
}

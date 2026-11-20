import XCTest
@testable import ShhhcribbleCore

@MainActor
final class TaskColumnTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return c
    }()

    /// Thursday 19 November 2026, 10:00 in Lisbon.
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 10))!
    }

    func testATypedTaskReadsItsDayAndTime() {
        let parsed = TaskInput.parse("Call the bank Friday at three", now: now, calendar: calendar)
        XCTAssertEqual(parsed?.text, "Call the bank Friday at three")
        XCTAssertEqual(parsed?.allDay, false)
        XCTAssertEqual(parsed?.due, calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 15)))
    }

    func testADayWithNoTimeIsAllDayAndAlertsInTheMorning() {
        let parsed = TaskInput.parse("Renew the domain tomorrow", now: now, calendar: calendar)
        XCTAssertEqual(parsed?.allDay, true)
        XCTAssertEqual(parsed?.due, calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: ReminderPlanner.allDayAlertHour)))
    }

    func testNoDateAndNothing() {
        XCTAssertEqual(TaskInput.parse("Order filament", now: now, calendar: calendar),
                       TaskInput.Parsed(text: "Order filament", due: nil, allDay: false))
        XCTAssertNil(TaskInput.parse("   ", now: now, calendar: calendar))
    }

    func testTasksAndPendingMeetingsAreOffTheShelf() {
        let store = TranscriptStore(path: ":memory:")
        store.addNote(Note(text: "A plain note"))
        _ = store.addTask(text: "A task")
        var meeting = Note(text: "Meeting with Ana")
        meeting.eventState = .pending
        meeting.eventStart = now
        meeting.eventEnd = now.addingTimeInterval(3600)
        store.addNote(meeting)

        XCTAssertEqual(store.notes(matching: "").map(\.text), ["A plain note"])
        XCTAssertEqual(store.pendingMeetings.map(\.text), ["Meeting with Ana"])

        store.setNoteEventState(id: meeting.id, .dismissed)
        XCTAssertTrue(store.pendingMeetings.isEmpty)
        XCTAssertEqual(Set(store.notes(matching: "").map(\.text)), ["A plain note", "Meeting with Ana"])
    }

    func testChangingAPendingMeeting() {
        let store = TranscriptStore(path: ":memory:")
        var meeting = Note(text: "Meeting Ana")
        meeting.eventState = .pending
        store.addNote(meeting)
        let start = now.addingTimeInterval(86_400)
        store.setNoteEvent(id: meeting.id, title: "Ana, about the site", start: start, end: start.addingTimeInterval(-60), allDay: false)
        let changed = store.notes[0]
        XCTAssertEqual(changed.text, "Ana, about the site")
        XCTAssertEqual(changed.eventEnd, start, "an end before the start is pulled up to it")
        XCTAssertEqual(changed.eventState, .pending)
    }

    func testAPromotedActionItemIsATask() {
        let store = TranscriptStore(path: ":memory:")
        let id = UUID()
        let note = store.promoteActionItem(transcriptID: id, item: "Send the invoice")
        XCTAssertTrue(note.isTask)
        XCTAssertEqual(note.origin, .actionItem)
        XCTAssertEqual(store.tasks.map(\.text), ["Send the invoice"])
        XCTAssertEqual(store.promoteActionItem(transcriptID: id, item: "Send the invoice").id, note.id)
    }
}

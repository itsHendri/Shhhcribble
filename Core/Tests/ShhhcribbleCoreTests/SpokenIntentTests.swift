import XCTest
@testable import ShhhcribbleCore

/// The keyword router and the spoken-date reader, on phrases written the way
/// the speech model actually returns them (see `Testing/asr/README.md`: no
/// hyphen in "To do", digits or words for the hour, a comma that is sometimes
/// missing).
final class SpokenIntentTests: XCTestCase {

    private var lisbon: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        lisbon.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    /// Thursday 19 November 2026, 14:00.
    private var now: Date { date(2026, 11, 19, 14, 0) }

    private func parse(_ text: String) -> SpokenIntent.Routed {
        SpokenIntent.parse(text, now: now, calendar: lisbon)
    }

    // MARK: - Routing

    func testPlainSpeechIsANote() {
        XCTAssertEqual(parse("The hinge needs another half millimeter of clearance."),
                       .note(text: "The hinge needs another half millimeter of clearance."))
        XCTAssertEqual(parse("  Thanks, Tuesday at three works for me.  "),
                       .note(text: "Thanks, Tuesday at three works for me."))
    }

    func testAKeywordMustBeAWholeFirstWord() {
        for text in ["Meetings are tiring.", "Reminders app is too fiddly.", "Todos pile up.",
                     "I have a meeting on Tuesday.", "The reminder went off."] {
            guard case .note = parse(text) else { return XCTFail("should be a note: \(text)") }
        }
    }

    func testAKeywordAloneIsKeptAsANote() {
        XCTAssertEqual(parse("Reminder."), .note(text: "Reminder."))
        XCTAssertEqual(parse("Meeting"), .note(text: "Meeting"))
    }

    func testEverySpellingOfTheTaskKeywords() {
        for text in ["Reminder, order filament", "reminder order filament", "Remind me to order filament",
                     "To do, order filament", "To-do: order filament", "Todo order filament",
                     "TO DO. order filament", "Add task to order filament", "Add a task, order filament",
                     "Set reminder to order filament", "Set a reminder to order filament",
                     "Create a task to order filament", "Create tasks to order filament",
                     "New task: order filament"] {
            XCTAssertEqual(parse(text), .task(text: "Order filament", due: nil, allDay: false), text)
        }
    }

    // MARK: - Tasks with a day and a time

    func testReminderWithWeekdayAndSpokenHour() {
        XCTAssertEqual(parse("Reminder, call the bank Friday at three about the card."),
                       .task(text: "Call the bank Friday at three about the card.",
                             due: date(2026, 11, 20, 15, 0), allDay: false))
    }

    func testADayWithNoTimeAlertsAtNineThatDay() {
        XCTAssertEqual(parse("To do, send Ana the invoice on Monday."),
                       .task(text: "Send Ana the invoice on Monday.", due: date(2026, 11, 23, 9, 0), allDay: true))
        XCTAssertEqual(parse("Reminder, renew the domain tomorrow"),
                       .task(text: "Renew the domain tomorrow", due: date(2026, 11, 20, 9, 0), allDay: true))
    }

    func testTomorrowMorningIsADayNotATime() {
        XCTAssertEqual(parse("Reminder, book the dentist tomorrow morning."),
                       .task(text: "Book the dentist tomorrow morning.", due: date(2026, 11, 20, 9, 0), allDay: true))
    }

    func testAWeekdayNameNeverMeansToday() {
        // Said on a Thursday.
        XCTAssertEqual(SpokenDate.parse("thursday at ten", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 26, 10, 0), hasTime: true))
        XCTAssertEqual(SpokenDate.parse("next Tuesday", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 24), hasTime: false))
    }

    func testATimeAlreadyPastTodayMeansTomorrow() {
        XCTAssertEqual(SpokenDate.parse("at ten", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 20, 10, 0), hasTime: true))
        XCTAssertEqual(SpokenDate.parse("at five", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 19, 17, 0), hasTime: true))
    }

    func testClockForms() {
        func time(_ text: String) -> Date? { SpokenDate.parse("tomorrow " + text, now: now, calendar: lisbon)?.date }
        XCTAssertEqual(time("at 3"), date(2026, 11, 20, 15, 0))
        XCTAssertEqual(time("at 3 pm"), date(2026, 11, 20, 15, 0))
        XCTAssertEqual(time("at 3 p.m."), date(2026, 11, 20, 15, 0))
        XCTAssertEqual(time("at 9"), date(2026, 11, 20, 9, 0))
        XCTAssertEqual(time("at 9 pm"), date(2026, 11, 20, 21, 0))
        XCTAssertEqual(time("at 15:00"), date(2026, 11, 20, 15, 0))
        XCTAssertEqual(time("at 3:30"), date(2026, 11, 20, 15, 30))
        XCTAssertEqual(time("at half past ten"), date(2026, 11, 20, 10, 30))
        XCTAssertEqual(time("at quarter past three"), date(2026, 11, 20, 15, 15))
        XCTAssertEqual(time("at quarter to four"), date(2026, 11, 20, 15, 45))
        XCTAssertEqual(time("at three thirty"), date(2026, 11, 20, 15, 30))
        XCTAssertEqual(time("at noon"), date(2026, 11, 20, 12, 0))
        XCTAssertEqual(time("at eight in the evening"), date(2026, 11, 20, 20, 0))
        XCTAssertEqual(time("at 12 am"), date(2026, 11, 20, 0, 0))
    }

    func testRelativeOffsets() {
        XCTAssertEqual(SpokenDate.parse("in 20 minutes", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 19, 14, 20), hasTime: true))
        XCTAssertEqual(SpokenDate.parse("in two hours", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 19, 16, 0), hasTime: true))
        XCTAssertEqual(SpokenDate.parse("in three days", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 22), hasTime: false))
        XCTAssertEqual(SpokenDate.parse("in a week", now: now, calendar: lisbon),
                       SpokenDate.Result(date: date(2026, 11, 26), hasTime: false))
    }

    func testCalendarDates() {
        XCTAssertEqual(SpokenDate.parse("on the 27th of November", now: now, calendar: lisbon)?.date, date(2026, 11, 27))
        XCTAssertEqual(SpokenDate.parse("27 November at 10", now: now, calendar: lisbon)?.date, date(2026, 11, 27, 10, 0))
        XCTAssertEqual(SpokenDate.parse("December 1st", now: now, calendar: lisbon)?.date, date(2026, 12, 1))
        XCTAssertEqual(SpokenDate.parse("3 March", now: now, calendar: lisbon)?.date, date(2027, 3, 3),
                       "a date already behind us is next year's")
    }

    /// Things that look a little like a time and are not. A wrong date is
    /// worse than no date.
    func testWhatItDoesNotKnowItLeavesAlone() {
        for text in ["order two more spools of grey filament", "the total came to 1,240 including the 23% tax",
                     "it may rain", "call Ana at the studio", "at twenty past three", "buy 3 lemons"] {
            XCTAssertNil(SpokenDate.parse(text, now: now, calendar: lisbon), text)
        }
    }

    // MARK: - Meetings

    func testMeetingWithATimeRunsAnHour() {
        XCTAssertEqual(parse("Meeting, Ana Tuesday at three, at the studio."),
                       .meeting(title: "Ana Tuesday at three, at the studio.",
                                start: date(2026, 11, 24, 15, 0), end: date(2026, 11, 24, 16, 0), allDay: false))
    }

    /// As the speech model returned it in the regression corpus: no comma, the
    /// name misheard, a digit for the hour.
    func testMeetingAsActuallyTranscribed() {
        XCTAssertEqual(parse("Meeting on a Tuesday at 3 at the studio."),
                       .meeting(title: "On a Tuesday at 3 at the studio.",
                                start: date(2026, 11, 24, 15, 0), end: date(2026, 11, 24, 16, 0), allDay: false))
    }

    func testMeetingWithOnlyADayIsAllDay() {
        XCTAssertEqual(parse("Meeting, call with the printer supplier next Thursday"),
                       .meeting(title: "Call with the printer supplier next Thursday",
                                start: date(2026, 11, 26), end: date(2026, 11, 27), allDay: true))
    }

    func testMeetingWithNoDateStillRoutes() {
        XCTAssertEqual(parse("Meeting, catch up with Tiuri"),
                       .meeting(title: "Catch up with Tiuri", start: nil, end: nil, allDay: false))
    }

    func testHalfPastInAMeeting() {
        XCTAssertEqual(parse("Meeting, call with the printer supplier next Thursday at half past ten."),
                       .meeting(title: "Call with the printer supplier next Thursday at half past ten.",
                                start: date(2026, 11, 26, 10, 30), end: date(2026, 11, 26, 11, 30), allDay: false))
    }
}

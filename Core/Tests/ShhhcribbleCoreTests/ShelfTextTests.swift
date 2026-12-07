import XCTest
@testable import ShhhcribbleCore

/// The shelf's row words and the shared colours (Hendri's picks, 2026-11-24).
/// The expected strings are the iPhone's, so the two apps cannot drift.
final class ShelfTextTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return c
    }()
    private let locale = Locale(identifier: "en_GB")

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testSourceLabels() {
        XCTAssertEqual(ShelfText.sourceLabel(.phone), "iPhone")
        XCTAssertEqual(ShelfText.sourceLabel(.recorder), "Recorder")
        XCTAssertEqual(ShelfText.sourceLabel(.typed), "Typed")
        XCTAssertEqual(ShelfText.sourceLabel(.actionItem), "Summary")
    }

    func testMetaLeavesOutLengthUnderASecond() {
        XCTAssertEqual(ShelfText.meta(time: "13:05", source: "iPhone", duration: 8.2), "13:05 · iPhone · 0:08")
        XCTAssertEqual(ShelfText.meta(time: "10:02", source: "Typed", duration: nil), "10:02 · Typed")
        XCTAssertEqual(ShelfText.meta(time: "10:02", source: "iPhone", duration: 0.6), "10:02 · iPhone")
        XCTAssertEqual(ShelfText.meta(time: "09:00", source: "Call", duration: 3725), "09:00 · Call · 62:05")
    }

    func testDayTitles() {
        let now = at(2026, 11, 24, 15)
        XCTAssertEqual(ShelfText.dayTitle(for: at(2026, 11, 24, 0, 1), now: now, calendar: calendar, locale: locale), "Today")
        XCTAssertEqual(ShelfText.dayTitle(for: at(2026, 11, 23, 23, 59), now: now, calendar: calendar, locale: locale), "Yesterday")
        let friday = ShelfText.dayTitle(for: at(2026, 11, 20), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(friday.contains("Friday") && friday.contains("20") && friday.contains("November"), friday)
        XCTAssertFalse(friday.contains("2026"), friday)
        let lastYear = ShelfText.dayTitle(for: at(2025, 12, 31), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(lastYear.contains("2025"), lastYear)
    }

    func testDaysKeepOrderAndSplitAtMidnight() {
        let now = at(2026, 11, 24, 15)
        let dates = [at(2026, 11, 24, 13), at(2026, 11, 24, 0, 5), at(2026, 11, 23, 23, 55), at(2026, 11, 20)]
        let days = ShelfText.days(dates, by: { $0 }, now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(days.map(\.items.count), [2, 1, 1])
        XCTAssertEqual(days.prefix(2).map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(days.flatMap(\.items), dates)
    }

    func testFlattenedRowText() {
        XCTAssertEqual(ShelfText.flattened("First line\n\nsecond   line"), "First line second line")
        let long = String(repeating: "word ", count: 200)
        let out = ShelfText.flattened(long, limit: 50)
        XCTAssertTrue(out.hasSuffix("…"))
        XCTAssertEqual(out.count, 51)
        var note = Note(text: "  \n ")
        XCTAssertEqual(NoteOrDocument.note(note).rowText, "New note")
        note.origin = .recorder
        note.durationSec = 4
        XCTAssertEqual(NoteOrDocument.note(note).sourceLabel, "Recorder")
        XCTAssertEqual(NoteOrDocument.note(note).length, 4)
    }

    func testSharedColoursKeepTheirContrast() {
        // Accent on the system backgrounds (white, the Mac's and iPhone's dark ones).
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accent.light, 0xFFFFFF), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accent.light, 0xF2F2F7), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accent.light, 0xEFEEF2), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accent.dark, 0x1E1E1E), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accent.dark, 0x000000), 4.5)
        // White on the accent (the record button, a filled tick).
        XCTAssertGreaterThanOrEqual(Look.contrast(0xFFFFFF, Look.accent.light), 4.5)
        // White words on a filled button, both modes; blue words on dark grey.
        XCTAssertGreaterThanOrEqual(Look.contrast(0xFFFFFF, Look.accentFill.light), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(0xFFFFFF, Look.accentFill.dark), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accentOnGrey.dark, 0x2C2C2E), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accentOnGrey.light, 0xEDEDEF), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.accentOnGrey.light, 0xE5E5EA), 4.5)
        // Overdue words on their fill.
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.overdueText.light, Look.overdueFill.light), 4.5)
        XCTAssertGreaterThanOrEqual(Look.contrast(Look.overdueText.dark, Look.overdueFill.dark), 4.5)
    }
}

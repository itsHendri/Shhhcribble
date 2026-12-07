import Foundation

/// The words around a row on the notes shelf, the same on the Mac and the
/// iPhone (Hendri's pick C, 2026-11-24): up to two lines of the note, then
/// "13:05 · iPhone · 0:08", grouped under "Today", "Yesterday",
/// "Friday, 20 November".
///
/// Matches what the iPhone built first (ShhhcribbleiOS `NoteDay`), so the two
/// apps say the same thing about the same note.
public enum ShelfText {

    /// Where a note came from, in words.
    public static func sourceLabel(_ origin: NoteOrigin) -> String {
        switch origin {
        case .phone:      return "iPhone"
        case .recorder:   return "Recorder"
        case .typed:      return "Typed"
        case .actionItem: return "Summary"
        }
    }

    /// "13:05 · iPhone · 0:08". No length under one second, so a typed note
    /// reads "10:02 · Typed".
    public static func meta(time: String, source: String, duration: Double?) -> String {
        var parts = [time, source]
        if let duration, duration >= 1 {
            let seconds = Int(duration.rounded())
            parts.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
        return parts.joined(separator: " · ")
    }

    /// "Today", "Yesterday", then the weekday and date, with the year only
    /// when it isn't this year.
    public static func dayTitle(for day: Date, now: Date = Date(),
                                calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.wide).day().month(.wide)
        if !sameYear { style = style.year() }
        return day.formatted(style)
    }

    /// One group per calendar day, in the order the items come (the shelf is
    /// already newest first), each with its heading.
    public static func days<Item>(_ items: [Item], by date: (Item) -> Date,
                                  now: Date = Date(), calendar: Calendar = .current,
                                  locale: Locale = .current) -> [(start: Date, title: String, items: [Item])] {
        var out: [(start: Date, title: String, items: [Item])] = []
        for item in items {
            let start = calendar.startOfDay(for: date(item))
            if let last = out.last, last.start == start {
                out[out.count - 1].items.append(item)
            } else {
                out.append((start, dayTitle(for: start, now: now, calendar: calendar, locale: locale), [item]))
            }
        }
        return out
    }

    /// A note's text as one run for a two-line row: line breaks become spaces,
    /// repeated spaces fold, capped so a long note never builds a huge string
    /// per visible row.
    public static func flattened(_ text: String, limit: Int = 240) -> String {
        let head = text.prefix(limit * 2)
        let words = head.split(whereSeparator: { $0.isWhitespace })
        let joined = words.joined(separator: " ")
        guard joined.count > limit else { return joined }
        return String(joined.prefix(limit)) + "…"
    }
}

extension NoteOrDocument {
    /// The row's words: up to two lines' worth of the note, or a document's
    /// title (its transcript when it has none).
    public var rowText: String {
        switch self {
        case .note(let n):
            let text = ShelfText.flattened(n.text)
            return text.isEmpty ? "New note" : text
        case .document(let t):
            return ShelfText.flattened(t.title.isEmpty ? t.text : t.title)
        }
    }

    /// Where it came from, in words: iPhone, Recorder, Typed, Summary for a
    /// note; Imported or Call for a document.
    public var sourceLabel: String {
        switch self {
        case .note(let n):     return ShelfText.sourceLabel(n.origin)
        case .document(let t): return t.source.label
        }
    }

    /// How long it was, when it was spoken.
    public var length: Double? {
        switch self {
        case .note(let n):     return n.durationSec
        case .document(let t): return t.durationSec
        }
    }
}

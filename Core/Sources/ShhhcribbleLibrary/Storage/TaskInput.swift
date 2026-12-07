import Foundation

/// What the task column's "Add a task" field makes of a line of text. The day
/// and time are read with the same reader as spoken notes (`SpokenDate`), so
/// "Call the bank Friday at three" typed and said become the same task.
///
/// The words stay as typed: cutting the date out of a sentence is how titles
/// get mangled (the same rule as `SpokenIntent`).
public enum TaskInput {

    public struct Parsed: Equatable {
        public var text: String
        public var due: Date?
        public var allDay: Bool
        public init(text: String, due: Date?, allDay: Bool) {
            self.text = text
            self.due = due
            self.allDay = allDay
        }
    }

    /// Nil for a line with nothing in it.
    public static func parse(_ line: String, now: Date = Date(), calendar: Calendar = .current) -> Parsed? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let when = SpokenDate.parse(text, now: now, calendar: calendar) else {
            return Parsed(text: text, due: nil, allDay: false)
        }
        if when.hasTime { return Parsed(text: text, due: when.date, allDay: false) }
        return Parsed(text: text,
                      due: ReminderPlanner.allDayAlertDate(onSameDayAs: when.date, calendar: calendar),
                      allDay: true)
    }
}

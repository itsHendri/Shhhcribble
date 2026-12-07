import Foundation

/// The rules for when a task's reminder alerts. Pure, so they are tested
/// without a timer or a store. Brought back from commit `21df6da` (July 2026).
public enum ReminderPlanner {

    /// Tasks whose reminder should alert now: armed, and due at or before
    /// `now`. Earliest first.
    public static func dueNotes(in notes: [Note], asOf now: Date) -> [Note] {
        notes
            .filter { $0.hasArmedReminder && ($0.dueAt ?? .distantFuture) <= now }
            .sorted { ($0.dueAt ?? .distantPast) < ($1.dueAt ?? .distantPast) }
    }

    /// The earliest alert time still in the future, or nil when nothing is
    /// waiting. This is what the one timer is set for.
    public static func nextFireDate(in notes: [Note], after now: Date) -> Date? {
        notes
            .compactMap { $0.hasArmedReminder ? $0.dueAt : nil }
            .filter { $0 > now }
            .min()
    }

    public static let snoozeInterval: TimeInterval = 10 * 60

    public static func snoozeDate(from now: Date = Date()) -> Date {
        now.addingTimeInterval(snoozeInterval)
    }

    /// The hour a task due on a day, with no time, alerts.
    public static let allDayAlertHour = 9

    /// The alert moment for "due on this day": 09:00 that day in `calendar`.
    public static func allDayAlertDate(onSameDayAs day: Date, calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: day)
        return calendar.date(bySettingHour: allDayAlertHour, minute: 0, second: 0, of: start) ?? start
    }
}

/// The task list's sections. Pure, with the clock and the calendar handed in:
/// "is this due today" is wrong by an hour twice a year if the machine's zone
/// decides (the lesson `Timeline` recorded).
public enum TaskSections {

    public struct Sections: Equatable {
        /// Not done, due before the start of today. Shown with today.
        public var overdue: [Note] = []
        public var today: [Note] = []
        public var upcoming: [Note] = []
        public var noDate: [Note] = []
        /// Newest completion first.
        public var done: [Note] = []

        public init() {}

        /// What the rail's count shows: things that want attention today.
        public var dueCount: Int { overdue.count + today.count }
    }

    public static func sections(of notes: [Note], now: Date, calendar: Calendar) -> Sections {
        var result = Sections()
        let startOfToday = calendar.startOfDay(for: now)
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now

        for note in notes where note.isTask {
            if note.done {
                result.done.append(note)
            } else if let due = note.dueAt {
                if due < startOfToday { result.overdue.append(note) }
                else if due < startOfTomorrow { result.today.append(note) }
                else { result.upcoming.append(note) }
            } else {
                result.noDate.append(note)
            }
        }

        let byDue: (Note, Note) -> Bool = { a, b in
            let (x, y) = (a.dueAt ?? .distantFuture, b.dueAt ?? .distantFuture)
            return x != y ? x < y : a.id.uuidString < b.id.uuidString
        }
        result.overdue.sort(by: byDue)
        result.today.sort(by: byDue)
        result.upcoming.sort(by: byDue)
        result.noDate.sort { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString }
        result.done.sort {
            let (x, y) = ($0.completedAt ?? .distantPast, $1.completedAt ?? .distantPast)
            return x != y ? x > y : $0.id.uuidString < $1.id.uuidString
        }
        return result
    }
}

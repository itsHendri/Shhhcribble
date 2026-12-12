import Foundation

/// Sorts a spoken note by its first word, and reads a spoken day and time.
///
/// "Reminder, call the bank Friday at three" is a task due Friday 15:00.
/// "Meeting, Ana Tuesday at three" is a meeting. Anything else is a note.
///
/// **Keywords, not a model, on purpose** (the recorder spec's decision): a
/// keyword never guesses, costs nothing, and every routed item can be turned
/// back into the plain note it was spoken as. Pure, with the clock and the
/// calendar handed in, so "next Tuesday" is tested, not hoped for.
///
/// The date reader is hand-written rather than `NSDataDetector` because the
/// detector reads the system clock and cannot be given a reference date, so
/// nothing it returns can be tested.
public enum SpokenIntent {

    public enum Routed: Equatable {
        case note(text: String)
        /// `due` is the alert moment. With `allDay`, a day was understood and
        /// no time, and `due` is 09:00 that day (see `ReminderPlanner`).
        case task(text: String, due: Date?, allDay: Bool)
        /// `start` nil means no day was understood at all. With `allDay`, a
        /// day and no time.
        case meeting(title: String, start: Date?, end: Date?, allDay: Bool)
    }

    public enum Keyword: Equatable { case task, meeting }

    /// How long a meeting is assumed to last when only its start was spoken.
    public static let defaultMeetingLength: TimeInterval = 60 * 60

    public static func parse(_ text: String, now: Date, calendar: Calendar) -> Routed {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (keyword, rest) = splitKeyword(trimmed) else { return .note(text: trimmed) }
        let body = sentenceCased(rest)
        // A keyword with nothing after it is not an instruction; keep the words.
        guard !body.isEmpty else { return .note(text: trimmed) }

        let when = SpokenDate.parse(rest, now: now, calendar: calendar)
        switch keyword {
        case .task:
            guard let when else { return .task(text: body, due: nil, allDay: false) }
            if when.hasTime { return .task(text: body, due: when.date, allDay: false) }
            return .task(text: body,
                         due: ReminderPlanner.allDayAlertDate(onSameDayAs: when.date, calendar: calendar),
                         allDay: true)
        case .meeting:
            guard let when else { return .meeting(title: body, start: nil, end: nil, allDay: false) }
            if when.hasTime {
                return .meeting(title: body, start: when.date,
                                end: when.date.addingTimeInterval(defaultMeetingLength), allDay: false)
            }
            let start = calendar.startOfDay(for: when.date)
            return .meeting(title: body, start: start,
                            end: calendar.date(byAdding: .day, value: 1, to: start), allDay: true)
        }
    }

    /// The leading keyword and what follows it, or nil when the note does not
    /// start with one.
    ///
    /// Spellings are the ones the speech model actually produces: "To do",
    /// "To-do" and "Todo" all occur, and a keyword is not always followed by a
    /// comma ("Meeting on a Tuesday"). The keyword must be a whole word at the
    /// very start, so "Meetings are tiring" and "Reminders app" stay notes.
    static func splitKeyword(_ text: String) -> (Keyword, String)? {
        let forms: [(String, Keyword)] = [
            // Spoken as an instruction to the app (2026-12-12: "Add task to
            // finish potting plants", "Set reminder to go to airport"). Longer
            // forms first, so "to" is taken with the keyword.
            ("set a reminder to", .task), ("set reminder to", .task),
            ("set a reminder", .task), ("set reminder", .task),
            ("add a reminder to", .task), ("add reminder to", .task),
            ("add a task to", .task), ("add task to", .task),
            ("add a task", .task), ("add task", .task),
            ("create a task to", .task), ("create task to", .task), ("create tasks to", .task),
            ("create a task", .task), ("create task", .task),
            ("new task", .task),
            ("remind me to", .task), ("remind me", .task), ("reminder", .task),
            ("to-do", .task), ("to do", .task), ("todo", .task),
            ("meeting", .meeting),
        ]
        let lower = text.lowercased()
        for (form, keyword) in forms where lower.hasPrefix(form) {
            let after = text.dropFirst(form.count)
            if let next = after.first, next.isLetter || next.isNumber { continue }
            let rest = after.drop { $0.isWhitespace || ",.:;-–—".contains($0) }
            return (keyword, String(rest))
        }
        return nil
    }

    static func sentenceCased(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return first.uppercased() + trimmed.dropFirst()
    }
}

/// Reads a day and a time out of ordinary spoken English.
///
/// Deliberately small. It knows: today, tonight, tomorrow, weekday names (the
/// next one, never today), "next" before a weekday, "in N minutes, hours, days
/// or weeks", a day of the month with a month name, and clock times as digits
/// ("3", "3 pm", "15:00", "3:30") or words ("three", "half past ten", "quarter
/// to four", "noon"). What it does not recognise it leaves alone, and the
/// caller gets a task or a meeting with no date rather than a wrong one.
public enum SpokenDate {

    public struct Result: Equatable {
        public var date: Date
        public var hasTime: Bool
        public init(date: Date, hasTime: Bool) {
            self.date = date
            self.hasTime = hasTime
        }
    }

    public static func parse(_ text: String, now: Date, calendar: Calendar) -> Result? {
        let words = tokens(text)
        guard !words.isEmpty else { return nil }

        // "in 20 minutes", "in two hours", "in three days"
        if let relative = relativeOffset(words, now: now, calendar: calendar) { return relative }

        let day = spokenDay(words, now: now, calendar: calendar)
        let time = spokenTime(words)
        guard day != nil || time != nil else { return nil }

        let startOfToday = calendar.startOfDay(for: now)
        var base = day ?? startOfToday
        guard let time else { return Result(date: base, hasTime: false) }

        var moment = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: base) ?? base
        // A time with no day that has already passed today means tomorrow.
        if day == nil, moment <= now {
            base = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? base
            moment = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: base) ?? moment
        }
        return Result(date: moment, hasTime: true)
    }

    // MARK: - Words

    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "p.m.", with: "pm")
            .replacingOccurrences(of: "a.m.", with: "am")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ":")).inverted)
            .filter { !$0.isEmpty }
    }

    static let numberWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "fifteen": 15, "twenty": 20, "thirty": 30,
        "forty": 40, "forty-five": 45, "a": 1, "an": 1,
    ]

    static func number(_ word: String) -> Int? {
        if let n = Int(word) { return n }
        let ordinal = word.replacingOccurrences(of: "st", with: "").replacingOccurrences(of: "nd", with: "")
            .replacingOccurrences(of: "rd", with: "").replacingOccurrences(of: "th", with: "")
        if let n = Int(ordinal), word.first?.isNumber == true { return n }
        return numberWords[word]
    }

    static let weekdays = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4,
                           "thursday": 5, "friday": 6, "saturday": 7]
    static let months = ["january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7,
                         "august": 8, "september": 9, "october": 10, "november": 11, "december": 12]

    // MARK: - Relative

    static func relativeOffset(_ words: [String], now: Date, calendar: Calendar) -> Result? {
        for (i, word) in words.enumerated() where word == "in" && i + 2 < words.count {
            guard let n = number(words[i + 1]), n > 0 else { continue }
            let unit = words[i + 2]
            if unit.hasPrefix("minute") { return Result(date: now.addingTimeInterval(Double(n) * 60), hasTime: true) }
            if unit.hasPrefix("hour") { return Result(date: now.addingTimeInterval(Double(n) * 3600), hasTime: true) }
            if unit.hasPrefix("day"), let d = calendar.date(byAdding: .day, value: n, to: calendar.startOfDay(for: now)) {
                return Result(date: d, hasTime: false)
            }
            if unit.hasPrefix("week"), let d = calendar.date(byAdding: .day, value: 7 * n, to: calendar.startOfDay(for: now)) {
                return Result(date: d, hasTime: false)
            }
        }
        return nil
    }

    // MARK: - Day

    static func spokenDay(_ words: [String], now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        func adding(_ days: Int) -> Date? { calendar.date(byAdding: .day, value: days, to: today) }

        for (i, word) in words.enumerated() {
            if word == "today" || word == "tonight" { return today }
            if word == "tomorrow" { return adding(1) }
            if let target = weekdays[word] {
                let current = calendar.component(.weekday, from: today)
                var ahead = (target - current + 7) % 7
                // A weekday name never means today: said on a Tuesday,
                // "Tuesday" is next week's.
                if ahead == 0 { ahead = 7 }
                return adding(ahead)
            }
            if let month = months[word] {
                // "27 November", "the 27th of November", "November 27"
                // "may" is also a verb; it only counts with a day beside it.
                var dayNumber: Int?
                if i > 0, let n = number(words[i - 1]), (1...31).contains(n), words[i - 1].first?.isNumber == true { dayNumber = n }
                if dayNumber == nil, i > 1, words[i - 1] == "of", let n = number(words[i - 2]), (1...31).contains(n),
                   words[i - 2].first?.isNumber == true { dayNumber = n }
                if dayNumber == nil, i + 1 < words.count, let n = number(words[i + 1]), (1...31).contains(n),
                   words[i + 1].first?.isNumber == true { dayNumber = n }
                guard let dayNumber else { continue }
                var parts = calendar.dateComponents([.year], from: today)
                parts.month = month
                parts.day = dayNumber
                guard var date = calendar.date(from: parts) else { continue }
                // A date already behind us means next year's.
                if date < today, let next = calendar.date(byAdding: .year, value: 1, to: date) { date = next }
                return date
            }
        }
        return nil
    }

    // MARK: - Time

    struct Clock: Equatable { var hour: Int; var minute: Int }

    static func spokenTime(_ words: [String]) -> Clock? {
        if words.contains("noon") || words.contains("midday") { return Clock(hour: 12, minute: 0) }
        if words.contains("midnight") { return Clock(hour: 0, minute: 0) }

        let morning = words.contains("morning") || words.contains("am")
        let later = words.contains("afternoon") || words.contains("evening") || words.contains("tonight") || words.contains("pm")

        func resolved(_ hour: Int, _ minute: Int, marker: String?) -> Clock? {
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            var h = hour
            let isPM = marker == "pm" || (marker == nil && later)
            let isAM = marker == "am" || (marker == nil && morning)
            if h <= 12 {
                if isPM { if h < 12 { h += 12 } }
                else if isAM { if h == 12 { h = 0 } }
                // No hint at all: an hour from 1 to 7 is the afternoon. Nobody
                // says "at three" and means the middle of the night.
                else if (1...7).contains(h) { h += 12 }
            }
            return Clock(hour: h, minute: minute)
        }

        for (i, word) in words.enumerated() {
            // "15:00", "3:30"
            if word.contains(":") {
                let parts = word.split(separator: ":")
                if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) {
                    let marker = i + 1 < words.count && ["am", "pm"].contains(words[i + 1]) ? words[i + 1] : nil
                    if let clock = resolved(h, m, marker: marker) { return clock }
                }
            }
            // "half past ten", "quarter past three", "quarter to four"
            if (word == "half" || word == "quarter"), i + 2 < words.count,
               let h = number(words[i + 2]), (1...12).contains(h) {
                let joiner = words[i + 1]
                if word == "half", joiner == "past" { return resolved(h, 30, marker: nil) }
                if word == "quarter", joiner == "past" { return resolved(h, 15, marker: nil) }
                if word == "quarter", joiner == "to", let base = resolved(h, 0, marker: nil) {
                    let total = (base.hour * 60 - 15 + 24 * 60) % (24 * 60)
                    return Clock(hour: total / 60, minute: total % 60)
                }
            }
            // "at three", "at 3", "at 3 pm", "at three thirty", "3 pm"
            let isAt = word == "at" && i + 1 < words.count
            let hourIndex = isAt ? i + 1 : i
            guard hourIndex < words.count, let h = number(words[hourIndex]), (0...23).contains(h),
                  words[hourIndex] != "a", words[hourIndex] != "an" else { continue }
            var minute = 0
            var next = hourIndex + 1
            // "at twenty past three" is not eight in the evening; leave what
            // this reader does not know alone.
            if next < words.count, ["past", "to", "percent", "euros", "minutes", "hours", "days"].contains(words[next]) { continue }
            if next < words.count, let m = number(words[next]), [15, 20, 30, 40, 45].contains(m), words[next] != "a" {
                minute = m
                next += 1
            }
            let marker = next < words.count && ["am", "pm"].contains(words[next]) ? words[next] : nil
            if isAt || marker != nil {
                if next < words.count, words[next] == "o", next + 1 < words.count, words[next + 1] == "clock" { /* "three o'clock" */ }
                if let clock = resolved(h, minute, marker: marker) { return clock }
            }
        }
        return nil
    }
}

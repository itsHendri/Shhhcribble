import EventKit
import ShhhcribbleCore

/// Writes a confirmed spoken meeting to the user's default calendar. Only
/// ever called from Add to Calendar on a pending meeting's card: nothing is
/// written, and nobody invited, before that click.
///
/// Needs calendar access, which macOS asks for the first time, and under
/// Hardened Runtime the `com.apple.security.personal-information.calendars`
/// entitlement. Like the Apple Events one, its absence is invisible in Debug
/// builds; see CLAUDE.md.
@MainActor
enum CalendarWriter {
    private static let eventStore = EKEventStore()

    /// Nil on success, else words to show.
    static func add(_ meeting: Note) async -> String? {
        guard let start = meeting.eventStart else { return "This meeting has no day or time yet. Use Change to set one." }
        do {
            guard try await eventStore.requestFullAccessToEvents() else {
                return "Shhhcribble is not allowed to use your calendars. Turn it on in System Settings, Privacy & Security, Calendars."
            }
        } catch {
            return "Calendar access could not be asked for: \(error.localizedDescription)"
        }
        guard let calendar = eventStore.defaultCalendarForNewEvents else {
            return "There is no default calendar to add it to. Choose one in the Calendar app's settings."
        }
        let event = EKEvent(eventStore: eventStore)
        event.calendar = calendar
        event.title = Note.preview(meeting.text)
        event.isAllDay = meeting.eventAllDay
        event.startDate = start
        // An all-day event ends on its start day; an end at the next midnight
        // (how the spoken-date reader stores one) shows as two days.
        event.endDate = meeting.eventAllDay ? start : (meeting.eventEnd ?? start.addingTimeInterval(SpokenIntent.defaultMeetingLength))
        if let raw = meeting.rawText, !raw.isEmpty { event.notes = "Said: \u{201C}\(raw)\u{201D}" }
        do {
            try eventStore.save(event, span: .thisEvent)
            return nil
        } catch {
            return "The calendar did not accept it: \(error.localizedDescription)"
        }
    }
}

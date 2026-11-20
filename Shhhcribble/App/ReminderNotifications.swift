import Foundation
import UserNotifications
import ShhhcribbleCore
import os

/// The backstop for a task that comes due while Shhhcribble is not running: a
/// macOS notification scheduled for its due time (Hendri's ruling, 2026-11-19:
/// "in-app banner plus system notification").
///
/// While the app runs, its own banner (`ReminderPanel`) is the alert and the
/// system copy is suppressed in `willPresent`, so there is never a double
/// alert. A task that alerted while the app was quit is marked as alerted at
/// the next launch by the scheduler's quiet first pass, with no banner.
///
/// **Known weak spot, recorded in CLAUDE.md:** on a Mac whose Notification
/// Center database is broken, this does nothing at all and says nothing. The
/// in-app banner is unaffected, which is why it stays the first surface.
@MainActor
final class ReminderNotifications: NSObject, UNUserNotificationCenterDelegate {

    private let center = UNUserNotificationCenter.current()
    private let store: TranscriptStore
    private static let log = Logger(subsystem: "com.shhhcribble.app", category: "reminder")
    nonisolated static let category = "TASK_DUE"
    nonisolated static let doneAction = "TASK_DONE"
    nonisolated static let snoozeAction = "TASK_SNOOZE"
    nonisolated private static let prefix = "task-"
    private var asked = false
    private var run: Task<Void, Never>?

    /// The system copy is scheduled this long after the due time. While the
    /// app runs, its banner fires at the due time and the next reschedule
    /// removes the system copy well before it would show, because a menu-bar
    /// app is rarely "in front" and `willPresent` alone would not stop it.
    /// When the app is quit, the notification is a minute late; accepted.
    nonisolated static let systemDelay: TimeInterval = 60

    /// Whether the system may show our notifications, for the scheduler's
    /// quiet first pass.
    static func authorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    init(store: TranscriptStore) {
        self.store = store
        super.init()
        center.delegate = self
        let done = UNNotificationAction(identifier: Self.doneAction, title: "Done")
        let snooze = UNNotificationAction(identifier: Self.snoozeAction, title: "Snooze 10 min")
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category,
                                                                  actions: [done, snooze],
                                                                  intentIdentifiers: [])])
    }

    /// Bring the scheduled notifications in line with the armed tasks. Asks
    /// for permission the first time there is something to schedule.
    func reschedule() {
        // One run at a time, reading the tasks after its awaits: an older run
        // finishing last must not put back alerts for tasks done meanwhile.
        run?.cancel()
        run = Task { @MainActor in
            if !asked, store.notes.contains(where: \.hasArmedReminder) {
                asked = true
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Self.prefix) }
            guard !Task.isCancelled else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending)
            let now = Date()
            let armed = store.notes.filter { $0.hasArmedReminder && ($0.dueAt ?? .distantPast).addingTimeInterval(Self.systemDelay) > now }
            for task in armed {
                guard !Task.isCancelled else { return }
                guard let due = task.dueAt?.addingTimeInterval(Self.systemDelay) else { continue }
                let content = UNMutableNotificationContent()
                content.title = "Reminder"
                content.body = Note.preview(task.text)
                content.sound = .default
                content.categoryIdentifier = Self.category
                let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: due)
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
                let request = UNNotificationRequest(identifier: Self.prefix + task.id.uuidString, content: content, trigger: trigger)
                do { try await center.add(request) } catch {
                    Self.log.error("Could not schedule a reminder notification: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Delegate

    /// The app is running, so its own banner is showing: no second alert.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        guard identifier.hasPrefix(Self.prefix),
              let id = UUID(uuidString: String(identifier.dropFirst(Self.prefix.count))) else { return }
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case Self.doneAction:
                if let task = store.notes.first(where: { $0.id == id }), !task.done { store.toggleNoteDone(id: id) }
            case Self.snoozeAction:
                store.snoozeNote(id: id, until: ReminderPlanner.snoozeDate())
            default:
                break
            }
        }
    }
}

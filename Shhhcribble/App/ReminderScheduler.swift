import AppKit
import Combine
import ShhhcribbleCore

// `ReminderPlanner` (the fire and skip rules) lives in the shared core now.

/// Fires task reminders while the app runs (which, for a menu-bar app, is
/// always). The in-app banner is the first surface because the OS
/// notification path silently fails on machines with a broken Notification
/// Center database (the reason `CallOfferPanel` exists). Since 2026-11-20 a
/// macOS notification is scheduled as well, as the backstop for when the app
/// is not running (`ReminderNotifications`; Hendri's ruling).
///
/// One `Timer` armed for the earliest upcoming `dueAt`; re-armed whenever the
/// store's notes change and on wake from sleep (a timer sleeps with the
/// machine, so a reminder that came due mid-sleep fires on wake). Firing marks
/// the note (`reminderFiredAt`) *before* invoking `onFire`, so a relaunch or a
/// re-entrant rearm can't double-fire the same `dueAt`; Snooze clears the mark
/// with a fresh due time.
@MainActor
final class ReminderScheduler {

    private let store: TranscriptStore
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var wakeObserver: NSObjectProtocol?

    /// Called once per firing reminder (already marked fired in the store).
    /// AppDelegate presents the banner + menu-bar tint here. Taken at init —
    /// `rearm()` runs before init returns (anything overdue at launch fires
    /// immediately), so a set-after-init property would drop those.
    /// Called once per rearm with every task that came due together (already
    /// marked fired). Several at once is common: every all-day task alerts at
    /// 09:00, and a launch can find several overdue.
    private let onFire: ([Note]) -> Void

    /// Tasks due before this moment were already announced by the macOS
    /// notification while the app was not running; the first pass marks them
    /// without a banner. Nil when notifications are not allowed, so the
    /// banner is the only alert and must show.
    private var announcedBefore: Date?

    init(store: TranscriptStore, announcedBefore: Date?, onFire: @escaping ([Note]) -> Void) {
        self.store = store
        self.onFire = onFire
        self.announcedBefore = announcedBefore

        // Re-arm on any notes change. `@Published` emits on willSet — the
        // store's array is not yet updated when the sink runs — so hop to the
        // next runloop tick before reading `store.notes`, or an overdue note
        // marked fired during this very rearm would be seen unmarked and fire
        // twice.
        store.$notes
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.rearm() }
            }
            .store(in: &cancellables)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rearm() }
        }

        // Anything already overdue at launch fires once, now.
        rearm()
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        timer?.invalidate()
    }

    /// Fire everything due, then arm one timer for the next upcoming due time.
    /// Idempotent — safe to call from any trigger (store change, wake, timer).
    func rearm() {
        timer?.invalidate()
        timer = nil

        let now = Date()
        let quietBefore = announcedBefore
        announcedBefore = nil
        var fired: [Note] = []
        for note in ReminderPlanner.dueNotes(in: store.notes, asOf: now) {
            store.markNoteReminderFired(id: note.id, at: now)
            if let quietBefore, let due = note.dueAt,
               due.addingTimeInterval(ReminderNotifications.systemDelay) < quietBefore { continue }
            // Still a live, open task after the write (another process or
            // sync could have changed it while this pass ran).
            if let current = store.notes.first(where: { $0.id == note.id }), current.isTask, !current.done {
                fired.append(current)
            }
        }
        if !fired.isEmpty { onFire(fired) }

        guard let next = ReminderPlanner.nextFireDate(in: store.notes, after: now) else { return }
        let t = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.rearm() }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

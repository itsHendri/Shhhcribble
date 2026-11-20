import Foundation
import SQLite3
import notify

/// The signal one process sends when it has written to the shared library, so
/// the others can read it again. It carries nothing: a listener asks the
/// database what changed (see `TranscriptStore.reloadIfChangedElsewhere`).
public enum LibraryChangeSignal {
    public static let name = "com.shhhcribble.library.changed"

    public static func post() {
        notify_post(name)
    }
}

/// A light door into the library for a second process: the iPhone's widget and
/// its keyboard.
///
/// `TranscriptStore` cannot serve them. It lives on the main actor, loads every
/// row at start, and runs migrations. A widget has a few megabytes and a few
/// milliseconds, and must never change the schema under the app. So this type
/// loads nothing at start, asks only limited questions, and offers the two
/// writes an extension needs: tick a task, and save a dictation.
///
/// Notes in the Recently Deleted bin are invisible here, in every read and
/// to the tick: to a widget a binned task is gone.
///
/// A note read here never carries `richText` (the Mac's styling, which can
/// hold whole pictures): a widget has no use for it and no memory to spare.
///
/// Rules it keeps:
/// - **It never creates the file and never migrates.** Only the app does, at
///   launch. If the file is missing or its schema is not the one this build
///   knows, `isUsable` is false, every read is empty and every write is
///   refused. An extension from one build must not write into a schema from
///   another.
/// - **Every write posts `LibraryChangeSignal`**, so the running app reloads
///   and reschedules that task's alert.
/// - **A tick sets `done`, `completedAt`, `doneChangedAt` and `modifiedAt`
///   together**, in one statement. Sync judges the tick by `doneChangedAt`; a
///   caller that could set half of them would lose it.
///
/// Safe to use from any thread: one connection, one lock around each call.
public final class LibraryReader: @unchecked Sendable {

    /// False when there is no library to read or it is not at this build's
    /// schema. Show the widget's "open the app" state in that case.
    ///
    /// Asked again on every call while it is false: a keyboard can be alive
    /// before the app has first run a new build and brought the file up to
    /// date, and must start working once it has.
    public var isUsable: Bool { withLock { checkUsable() } }

    private var usable = false
    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String) {
        var handle: OpaquePointer?
        // No SQLITE_OPEN_CREATE: an empty file made here would have no schema,
        // and the app would then find a database it did not make.
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return
        }
        sqlite3_busy_timeout(handle, 2000)
        db = handle
        _ = checkUsable()
    }

    /// Call with the lock held (or from `init`).
    private func checkUsable() -> Bool {
        if usable { return true }
        guard db != nil else { return false }
        var version: Int32 = -1
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int(stmt, 0)
        }
        sqlite3_finalize(stmt)
        usable = version == LibrarySchema.version
        return usable
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Reads

    /// Tasks that are not done, the ones due soonest first, then the ones
    /// with no date newest first: the same order as `TaskSections`, so the
    /// widget and the app's task list agree. Ties break on id, as there.
    public func openTasks(limit: Int = 20) -> [Note] {
        notes(where: "isTask = 1 AND done = 0 AND deletedAt IS NULL",
              orderBy: "dueAt IS NULL, dueAt ASC, CASE WHEN dueAt IS NULL THEN -createdAt ELSE 0 END ASC, id ASC", limit: limit)
    }

    /// How many tasks are not done.
    public func openTaskCount() -> Int {
        count("SELECT COUNT(*) FROM notes WHERE isTask = 1 AND done = 0 AND deletedAt IS NULL;")
    }

    /// How many open tasks were due before today began. The same line the
    /// app's Overdue section draws (`TaskSections`): a task due earlier today
    /// is "today", not "overdue", in both places.
    public func overdueTaskCount(asOf now: Date = Date(), calendar: Calendar = .current) -> Int {
        let startOfToday = calendar.startOfDay(for: now).timeIntervalSince1970
        return count("SELECT COUNT(*) FROM notes WHERE isTask = 1 AND done = 0 AND deletedAt IS NULL AND dueAt IS NOT NULL AND dueAt < \(startOfToday);")
    }

    /// Plain notes (not tasks), the most recently changed first.
    public func recentNotes(limit: Int = 10) -> [Note] {
        notes(where: "isTask = 0 AND deletedAt IS NULL AND (eventState IS NULL OR eventState != 'pending')", orderBy: "modifiedAt DESC, id DESC", limit: limit)
    }

    public func note(id: UUID) -> Note? {
        withLock {
            guard checkUsable() else { return nil }
            var found: Note?
            query("SELECT \(NoteRow.columnsWithoutRichText) FROM notes WHERE id = ? AND deletedAt IS NULL LIMIT 1;", bind: { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }) { found = NoteRow.decode($0) }
            return found
        }
    }

    // MARK: - Writes

    /// Tick a task, or un-tick it. Returns whether a row changed: false when
    /// the id is not a task or it already was in that state, so a double tap
    /// does not stamp a second time.
    @discardableResult
    public func setTaskDone(id: UUID, done: Bool, now: Date = Date()) -> Bool {
        let changed = withLock {
            guard checkUsable() else { return false }
            return run("""
            UPDATE notes SET done = ?, completedAt = ?, doneChangedAt = ?, modifiedAt = ?
            WHERE id = ? AND isTask = 1 AND done != ? AND deletedAt IS NULL;
            """) { stmt in
                let stamp = now.timeIntervalSince1970
                sqlite3_bind_int(stmt, 1, done ? 1 : 0)
                if done { sqlite3_bind_double(stmt, 2, stamp) } else { sqlite3_bind_null(stmt, 2) }
                sqlite3_bind_double(stmt, 3, stamp)
                sqlite3_bind_double(stmt, 4, stamp)
                sqlite3_bind_text(stmt, 5, id.uuidString, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 6, done ? 1 : 0)
            }
        }
        if changed { LibraryChangeSignal.post() }
        return changed
    }

    /// Save something dictated through the keyboard: a transcript in the
    /// throwaway stream, the same thing the Mac's hotkey makes. Returns
    /// whether it was saved. An id that is already there is left alone.
    @discardableResult
    public func addDictation(id: UUID = UUID(), text: String, rawText: String, date: Date = Date()) -> Bool {
        let added = withLock {
            guard checkUsable() else { return false }
            return run("""
            INSERT OR IGNORE INTO transcripts (id, createdAt, source, title, text, rawText)
            VALUES (?, ?, ?, ?, ?, ?);
            """) { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, TranscriptSource.dictation.rawValue, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, TranscriptStore.title(from: text), -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, text, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 6, rawText, -1, Self.SQLITE_TRANSIENT)
            }
        }
        if added { LibraryChangeSignal.post() }
        return added
    }

    // MARK: - Plumbing

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func notes(where filter: String, orderBy: String, limit: Int) -> [Note] {
        withLock {
            guard checkUsable() else { return [] }
            var rows: [Note] = []
            query("SELECT \(NoteRow.columnsWithoutRichText) FROM notes WHERE \(filter) ORDER BY \(orderBy) LIMIT \(max(0, limit));", bind: nil) {
                if let note = NoteRow.decode($0) { rows.append(note) }
            }
            return rows
        }
    }

    private func count(_ sql: String) -> Int {
        withLock {
            guard checkUsable() else { return 0 }
            var n = 0
            query(sql, bind: nil) { n = Int(sqlite3_column_int64($0, 0)) }
            return n
        }
    }

    private func query(_ sql: String, bind: ((OpaquePointer?) -> Void)?, _ handle: (OpaquePointer?) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW { handle(stmt) }
    }

    /// Run one write. True only when it ran and changed at least one row.
    private func run(_ sql: String, bind: (OpaquePointer?) -> Void) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }
}

/// The schema version, as a plain number any thread can read. The store's own
/// `latestSchemaVersion` is the same value; it is defined from this one so the
/// two cannot drift.
public enum LibrarySchema {
    public static let version: Int32 = 20
}

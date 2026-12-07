import Foundation
import SQLite3
import os
import notify

/// Where a transcript came from — a live hotkey dictation, or a file the user
/// dropped/opened. Drives the icon in the Transcriptions list and whether a
/// source file exists on disk.
/// Where a transcript came from — and, since the redesign, which half of the app
/// it belongs to. **`.dictation` is the quick, semi-throwaway half** (kept for
/// recovery and reuse, never a document); `.file` and `.call` are long-form
/// material you keep, and are what `TranscriptStore.documents(matching:)`
/// returns. Add a new case on the document side of that predicate deliberately.
public enum TranscriptSource: String, Codable, Equatable {
    case dictation
    case file
    /// Your side of a detected call, captured to the library. Stored as
    /// `.dictation` before schema v12 — see the migration there.
    case call

    /// True for the long-form sources that live in the Documents tab.
    public var isDocument: Bool { self != .dictation }

    /// How this source shows up in chrome. Here rather than in a view because
    /// three surfaces now need the same answer (the reader header, the Today
    /// stream, the Pinned board) and a fourth would otherwise invent a fifth.
    public var icon: String {
        switch self {
        case .dictation: return "mic"
        case .file:      return "waveform"
        case .call:      return "phone"
        }
    }

    public var label: String {
        switch self {
        case .dictation: return "Dictated"
        case .file:      return "Imported"
        case .call:      return "Call"
        }
    }
}

/// One stored transcript. `text` is the cleaned/final version (what Copy and
/// Save write); `rawText` is the pre-cleanup transcript kept separately so the
/// original is never lost (Granola's raw-vs-enhanced split — see ROADMAP Phase B).
public struct Transcript: Identifiable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public var source: TranscriptSource
    public var title: String
    public var text: String
    public var rawText: String
    public var fileName: String?
    public var sourcePath: String?
    public var durationSec: Double?

    /// On-device AI summary of `text`, generated on demand from the Studio
    /// Summary tab. `nil` until the user generates one. `actionItems` is the
    /// parallel list of extracted to-dos (empty when there are none), and
    /// `summaryGeneratedAt` timestamps the current summary (Regenerate replaces
    /// all three). Full version history is deferred — see CLAUDE.md.
    public var summary: String? = nil
    public var actionItems: [ActionItem] = []
    public var summaryGeneratedAt: Date? = nil

    /// Free-text notes the user writes themselves in the Studio Notes tab.
    /// Empty string = no notes. Independent of `summary` (AI) and `rawText`.
    public var notes: String = ""

    /// The transform style that shaped this dictation. `styleID` is the live link
    /// (the UI shows the style's *current* name, so a rename propagates to old
    /// tags); `styleName` is a snapshot fallback for when the style is later
    /// deleted. Both `nil` for Default clean-up / Off / file transcripts — so a
    /// tag shows only when a real style was applied.
    public var styleName: String? = nil
    public var styleID: String? = nil

    /// **Retired column — nothing reads or writes this** (2026-08-28). Pin was a
    /// second, "importance" lifecycle alongside stick; it was removed because it
    /// never meant anything separate in practice. Schema v11 added the column and
    /// it stays for rollback only, exactly like `Note.pinX`/`pinY` — same
    /// discipline as the legacy UserDefaults keys. Don't reintroduce a pin
    /// feature from the presence of this field.
    ///
    /// **Deliberately NOT reused as the new on-screen flag** (2026-08-30), even
    /// though it was sitting empty and the temptation was obvious: overloading a
    /// retired column with a second meaning is precisely the confusion the
    /// pin/stick split was removed to end, and a rolled-back build would read
    /// these rows as pinned. `stuck` (v14) is its own column.
    public var pinned: Bool = false

    /// On screen as a sticky. Documents joined this lifecycle 2026-08-30 —
    /// Hendri's ruling that a document can be pinned, where "pin" is now the
    /// UI's word for exactly this flag. A stuck document shows its **summary**
    /// (falling back to the transcript when none has been generated): a
    /// 40-minute transcript is unreadable in a small card, and the summary is
    /// the part worth having in front of you.
    public var stuck: Bool = false

    /// In the Recently Deleted bin since. Nil for a live transcript. The same
    /// bin as notes (Hendri, 2026-11-20: "if I delete notes or dictations or
    /// anything really, it can go into one environment"). See `Note.deletedAt`.
    public var deletedAt: Date? = nil
    /// When it last went into the bin or came out. Sync judges the bin by it.
    public var trashChangedAt: Date? = nil

    public var isTrashed: Bool { deletedAt != nil }

    public init(id: UUID, createdAt: Date, source: TranscriptSource, title: String, text: String, rawText: String,
                fileName: String? = nil, sourcePath: String? = nil, durationSec: Double? = nil,
                summary: String? = nil, actionItems: [ActionItem] = [], summaryGeneratedAt: Date? = nil,
                notes: String = "", styleName: String? = nil, styleID: String? = nil,
                pinned: Bool = false, stuck: Bool = false) {
        self.id = id
        self.createdAt = createdAt
        self.source = source
        self.title = title
        self.text = text
        self.rawText = rawText
        self.fileName = fileName
        self.sourcePath = sourcePath
        self.durationSec = durationSec
        self.summary = summary
        self.actionItems = actionItems
        self.summaryGeneratedAt = summaryGeneratedAt
        self.notes = notes
        self.styleName = styleName
        self.styleID = styleID
        self.pinned = pinned
        self.stuck = stuck
    }

    /// `m:ss` for a duration in seconds — the one place the app formats one.
    public static func durationString(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Menu / list title, truncated for one-line display.
    public var menuTitle: String {
        let base = title.isEmpty ? text : title
        let prefix = String(base.prefix(60))
        return base.count > 60 ? "\(prefix)…" : prefix
    }
}

/// One note — the Notes module's single entity (2026-07-23).
///
/// `text` is the **plain-text mirror** (search, list previews, copy, .txt
/// export); `richText` is the RTF blob carrying bold/italic/underline and link
/// runs, `nil` until the note is saved from the rich editor. `text` is always
/// kept in sync with the rich content, so every read-only surface can ignore
/// `richText` entirely.
///
/// **`stuck` is a note's only lifecycle**: the note is on screen right now as a
/// floating sticky, and is meant to come down when it's done. Stuck notes group
/// under "On your screen" at the top of the list.
///
/// There *was* a second lifecycle — `pinned`, "importance" — split out on
/// 2026-07-25 and **retired on 2026-08-28**, because it never meant anything
/// separate in practice: the user kept reaching for pin when what he wanted was
/// the note on his screen. `pinned` is now a dead column (see the field).
///
/// A note added from a transcript's AI action items carries
/// `sourceTranscriptID` + the verbatim `sourceActionItem` string, which is how
/// the Summary tab resolves "already added" even after the note's `text` is
/// edited. CloudKit-migration friendly by design: every column optional or
/// defaulted, no unique constraints beyond the PK.
///
/// **Tasks and reminders were cut from the UI on 2026-07-23 and came back on
/// 2026-11-19.** Their columns never left the table, so no row was lost in
/// between. See the fields below and the CLAUDE.md tasks decision.
public struct Note: Identifiable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public var modifiedAt: Date
    public var text: String
    /// RTF encoding of the styled body — see `RichText`.
    public var richText: Data? = nil
    /// **Retired column: no feature reads it.** It is still carried through
    /// `addNote`, `updateNote` and the loader, so a row keeps whatever value an
    /// older build wrote (that is what "kept for rollback" needs). See the
    /// type doc.
    public var pinned: Bool = false
    /// On screen as a floating sticky right now — a note's only lifecycle.
    public var stuck: Bool = false
    /// Persisted sticky-panel origin (bottom-left, screen coordinates) and
    /// size (the sticky is user-resizable; nil = default size).
    public var pinX: Double? = nil
    public var pinY: Double? = nil
    public var pinW: Double? = nil
    public var pinH: Double? = nil
    public var sourceTranscriptID: UUID? = nil
    public var sourceActionItem: String? = nil

    // Tasks and reminders. Cut from the UI on 2026-07-23, back on 2026-11-19
    // as Hendri's own replacement for Apple Reminders. The first version is
    // lean on purpose: a title (the note's text), an optional due day and
    // time, done, and snooze. No repeating, no lists.

    /// A task rather than a plain note. Tasks have their own list and do not
    /// show on the Notes shelf.
    public var isTask: Bool = false
    public var done: Bool = false
    public var completedAt: Date? = nil
    /// When `done` last changed, in either direction. Sync judges the tick by
    /// this and not by the row's edit time: a task ticked in the phone's
    /// widget can wait hours to upload, and meanwhile its text may be edited
    /// on the Mac. Both must survive.
    public var doneChangedAt: Date? = nil
    /// When the task is due, which is also the moment it alerts. For a task
    /// due on a day with no time (`dueAllDay`), this is 09:00 that day, so
    /// "the alert time" never has to be worked out anywhere else.
    public var dueAt: Date? = nil
    /// Due on a day, no time spoken or chosen. Display only: show the day and
    /// leave the time off. See `dueAt` for when it alerts.
    public var dueAllDay: Bool = false
    /// Set when the reminder for the current `dueAt` has alerted **on this
    /// device**. Device-local by design: each device alerts by itself, so this
    /// never syncs. Cleared whenever `dueAt` changes, which re-arms it.
    public var reminderFiredAt: Date? = nil

    // Where a note came from, and what a spoken "Meeting" carries (2026-11-19).

    /// How the note was made. `typed` covers everything written by hand.
    public var origin: NoteOrigin = .typed
    /// The recorder's name, or on the iPhone which trigger started the note.
    public var originDetail: String? = nil
    /// What was said, before the keyword was stripped and the text cleaned.
    /// It is what "Make it a plain note" restores.
    public var rawText: String? = nil
    public var durationSec: Double? = nil
    /// A spoken meeting. `eventState` nil means this note is not one.
    /// `pending` waits for a yes inside the app; nothing is in the calendar
    /// and nobody is invited until it is confirmed.
    public var eventState: NoteEventState? = nil
    public var eventStart: Date? = nil
    public var eventEnd: Date? = nil
    public var eventAllDay: Bool = false

    // Recently Deleted (Hendri's ruling, 2026-11-20, from the iPhone app).
    // A deleted note waits in a bin for 30 days on every device before it is
    // really gone. Both fields are written only by `trashNote` and
    // `restoreNote`, never by `updateNote`, so saving an edit from an old
    // copy can never take a note out of the bin or put it in.

    /// When the note was put in the bin. Nil for a live note.
    public var deletedAt: Date? = nil
    /// When it last went into the bin or came out, in either direction. Sync
    /// judges the bin by this and not by the row's edit time, the same way it
    /// judges a tick by `doneChangedAt`: a note binned on the phone and edited
    /// on the Mac keeps the edit and stays in the bin.
    public var trashChangedAt: Date? = nil

    public var isTrashed: Bool { deletedAt != nil }

    /// Free labels. The iPhone app shows and edits them; the Mac carries them
    /// and does not show them yet.
    public var tags: [String] = []

    // A spoken note can be summarised, the way a document can (Hendri's
    // ruling, 2026-11-20). Same three fields as on `Transcript`, and like
    // there the summary is judged by its own time: writing one is not an edit
    // to the note.
    public var summary: String? = nil
    public var actionItems: [ActionItem] = []
    public var summaryGeneratedAt: Date? = nil

    /// A not-done task with a due time that has not alerted yet.
    public var hasArmedReminder: Bool { isTask && !done && dueAt != nil && reminderFiredAt == nil }

    public init(id: UUID = UUID(), createdAt: Date = Date(), modifiedAt: Date = Date(), text: String) {
        self.id = id
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.text = text
    }
}

/// How a note came to be.
public enum NoteOrigin: String, Equatable, Sendable {
    case typed, phone, recorder, actionItem
}

/// Where a spoken meeting stands.
public enum NoteEventState: String, Equatable, Sendable {
    /// Heard, waiting for a yes.
    case pending
    /// Written to the calendar.
    case confirmed
    /// "Not a meeting": kept as a plain note.
    case dismissed
}

/// One thing in the Recently Deleted bin: a note, or a transcript (a
/// dictation or a document).
public enum BinItem: Identifiable, Equatable {
    case note(Note)
    case transcript(Transcript)

    public var id: UUID {
        switch self {
        case .note(let n): return n.id
        case .transcript(let t): return t.id
        }
    }

    public var deletedAt: Date {
        switch self {
        case .note(let n): return n.deletedAt ?? .distantPast
        case .transcript(let t): return t.deletedAt ?? .distantPast
        }
    }

    /// What it was, in words, so a row never relies on an icon or a colour.
    public var kindLabel: String {
        switch self {
        case .note(let n): return n.isTask ? "Task" : "Note"
        case .transcript(let t):
            switch t.source {
            case .dictation: return "Dictation"
            case .file: return "Transcribed file"
            case .call: return "Transcribed call"
            }
        }
    }

    public var title: String {
        switch self {
        case .note(let n): let p = Note.preview(n.text); return p.isEmpty ? "Empty note" : p
        case .transcript(let t): return t.menuTitle.isEmpty ? "Empty" : t.menuTitle
        }
    }

    public var text: String {
        switch self {
        case .note(let n): return n.text
        case .transcript(let t): return t.text
        }
    }

    /// Days left before it goes for good, never below zero.
    public func daysLeft(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let expires = deletedAt.addingTimeInterval(Double(TranscriptStore.trashRetentionDays) * 86_400)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: expires)).day ?? 0
        return max(0, days)
    }
}

/// Row counts per table: what a backup is verified against and what the
/// Backup page shows.
public struct LibraryCounts: Equatable {
    public init(transcripts: Int = 0, notes: Int = 0, dictionaryEntries: Int = 0, styles: Int = 0) {
        self.transcripts = transcripts
        self.notes = notes
        self.dictionaryEntries = dictionaryEntries
        self.styles = styles
    }

    public var transcripts = 0
    public var notes = 0
    public var dictionaryEntries = 0
    public var styles = 0
}

/// What an import added. Rows already in the library are never touched, so
/// these are additions only.
public struct MergeReport: Equatable {
    public init(transcripts: Int = 0, notes: Int = 0, dictionaryEntries: Int = 0, styles: Int = 0) {
        self.transcripts = transcripts
        self.notes = notes
        self.dictionaryEntries = dictionaryEntries
        self.styles = styles
    }

    public var transcripts = 0
    public var notes = 0
    public var dictionaryEntries = 0
    public var styles = 0
    public var total: Int { transcripts + notes + dictionaryEntries + styles }
}

public enum LibraryBackupError: LocalizedError, Equatable {
    case noDatabase
    case copyFailed(String)
    case verificationFailed(String)
    case unreadable(String)
    case newerVersion
    case mergeFailed

    public var errorDescription: String? {
        switch self {
        case .noDatabase:
            return "The library is not open."
        case .copyFailed(let why):
            return "The copy could not be written (\(why))."
        case .verificationFailed(let why):
            return "The copy did not pass its check (\(why)), so it was not kept."
        case .unreadable(let why):
            return "That file is not a Shhhcribble library (\(why))."
        case .newerVersion:
            return "That file was made by a newer version of Shhhcribble. Update the app, then import it."
        case .mergeFailed:
            return "The import could not be completed. Nothing was changed."
        }
    }
}

/// SQLite-backed store for all transcripts (dictation + file), replacing the
/// cap-10 UserDefaults history. Deliberately a thin wrapper over the system
/// `libsqlite3` (imported via the `SQLite3` module, which auto-links the system
/// dylib through its module map) — **no external dependency and no embedded
/// dynamic framework**, which is what keeps the ad-hoc DMG shippable without a
/// Developer ID cert (see CLAUDE.md "Sparkle auto-update"). Search is `LIKE`
/// today; FTS5 is a cheap later upgrade.
///
/// `@MainActor` + `ObservableObject`: the whole store lives on the main thread
/// (inserts are sub-millisecond) and publishes `transcripts` for SwiftUI. File
/// transcription does its heavy work off-main and hops back here only to persist.
@MainActor
public final class TranscriptStore: ObservableObject {

    /// Newest first. The single source of truth the UI binds to.
    @Published public private(set) var transcripts: [Transcript] = []

    /// Personal Dictionary entries, in apply order (position ascending). The
    /// dictation / file / live-preview paths snapshot this on the main actor and
    /// pass it into the off-main `TranscriptPipeline`; Settings binds to it live.
    @Published public private(set) var dictionaryEntries: [DictionaryEntry] = []

    /// User/seeded transform styles. The Styles UI binds to this live; the
    /// dictation path snapshots it to resolve the active/per-app style. The
    /// synthetic Off + Default clean-up entries are NOT in here (see `ActiveStyle`).
    @Published public private(set) var styles: [Style] = []

    /// Notes/tasks/stickies, in position order (creation order; dense, like the
    /// dictionary). The Notes tab, sticky panels, and reminder scheduler all
    /// bind to this.
    @Published public private(set) var notes: [Note] = []

    /// The Recently Deleted bin, most recently binned first. Never part of
    /// `notes`: everything that reads `notes` (the shelf, stickies, alerts,
    /// search, the widget) sees live notes only, with no filter to forget.
    @Published public private(set) var trashedNotes: [Note] = []

    /// Dictations and documents in the bin, most recently binned first. Never
    /// part of `transcripts`, for the same reason as `trashedNotes`.
    @Published public private(set) var trashedTranscripts: [Transcript] = []

    /// How long a binned note waits before it is really deleted.
    public nonisolated static let trashRetentionDays = 30

    /// Styles in case-insensitive alphabetical order — the display order for the
    /// picker, the Styles list, and the menu-bar quick-pick. (Ordering is purely a
    /// display choice; the stored array is unordered as far as the UI is concerned.)
    public var stylesAlphabetical: [Style] {
        styles.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var db: OpaquePointer?
    let log = Logger(subsystem: "com.shhhcribble.app", category: "store")

    /// SQLite wants a copy of bound strings — its default is to reference the
    /// caller's buffer, which is freed before `step`. Force a transient copy.
    static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// - Parameter path: on-disk DB location. Pass `":memory:"` (the default in
    ///   tests) for an ephemeral DB; production uses `defaultDatabaseURL`.
    public init(path: String) {
        openDatabase(at: path)
        createSchema()
        migrateSchema()
        // Before the loads, not after: a write from another process that
        // lands in between must count as not seen yet.
        lastDataVersion = dataVersion()
        reload()
        reloadDictionary()
        reloadStyles()
        reloadNotesTable()
    }

    /// The app's library, opened and brought up to date.
    ///
    /// - `url`: where the database lives. The Mac uses Application Support;
    ///   the iPhone app passes a path in its own container.
    /// - `runLegacyMacMigrations`: the one-shot imports of data that only ever
    ///   existed on a Mac (the pre-SQLite history and dictionary in
    ///   UserDefaults, per-transcript notes, the two built-in style rewrites).
    ///   The iPhone app passes `false`: it has none of that, and starts from
    ///   an empty file that the schema ladder takes straight to current.
    ///
    /// Seeding (example dictionary, built-in styles) and the built-in prompt
    /// sync run on every platform.
    public static func makeDefault(at url: URL? = nil,
                                   runLegacyMacMigrations: Bool = true) -> TranscriptStore {
        let store = TranscriptStore(path: (url ?? defaultDatabaseURL()).path)
        if runLegacyMacMigrations {
            store.migrateLegacyHistoryIfNeeded()
            store.migrateLegacyDictionaryIfNeeded()
            store.migrateTranscriptNotesIfNeeded()
        }
        store.seedExampleDictionaryIfNeeded()
        store.adoptFixedExampleIDs()
        store.seedBuiltInStylesIfNeeded()
        if runLegacyMacMigrations {
            store.refreshBuiltInStylePromptsIfNeeded()
            store.migrateBuiltInStylesV3IfNeeded()
        }
        store.syncBuiltInStylePromptsIfChanged()
        store.purgeTrash()
        return store
    }

    public static func defaultDatabaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Shhhcribble", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("transcripts.sqlite")
    }

    deinit {
        if changeToken != NOTIFY_TOKEN_INVALID { notify_cancel(changeToken) }
        if let db { sqlite3_close(db) }
    }

    // MARK: - Other processes
    //
    // On the iPhone the same file is open in the app, its widget and its
    // keyboard. The widget and keyboard use `LibraryReader`, which posts
    // `LibraryChangeSignal` after a write. The app's store answers by reading
    // the tables again. The Mac has one process, so none of this ever fires
    // there.

    private var changeToken: Int32 = NOTIFY_TOKEN_INVALID
    private var lastDataVersion: Int32 = 0

    /// Called on the main actor after the arrays were reloaded because another
    /// process wrote to the library. The app uses it to reschedule alerts.
    public var onChangeFromOtherProcess: (() -> Void)?

    /// Start answering `LibraryChangeSignal`. Call once, from an app that
    /// shares its library with an extension.
    public func observeOtherProcesses() {
        guard changeToken == NOTIFY_TOKEN_INVALID else { return }
        notify_register_dispatch(LibraryChangeSignal.name, &changeToken, DispatchQueue.main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.reloadIfChangedElsewhere() }
        }
    }

    /// Read the tables again if another connection has written since the last
    /// look. Cheap when nothing changed, so it is also the fallback to call
    /// when the app comes to the front. Returns whether it reloaded.
    ///
    /// SQLite's `data_version` moves only for writes made by *other*
    /// connections, which is exactly the question: this store's own writes
    /// are already in its arrays, and reloading for them would be wasted work
    /// on every keystroke.
    @discardableResult
    public func reloadIfChangedElsewhere() -> Bool {
        guard db != nil, schemaIsCurrent else { return false }
        let now = dataVersion()
        guard now != lastDataVersion else { return false }
        lastDataVersion = now
        reload()
        reloadDictionary()
        reloadStyles()
        reloadNotesTable()
        onChangeFromOtherProcess?()
        return true
    }

    private func dataVersion() -> Int32 {
        var version: Int32 = 0
        forEachRow("PRAGMA data_version;") { version = sqlite3_column_int($0, 0) }
        return version
    }

    // MARK: - Public API

    /// Insert a new transcript at the top and persist it.
    public func add(_ t: Transcript) {
        guard insert(t) else { return }
        if t.isTrashed {
            trashedTranscripts = Self.byBinnedTime([t] + trashedTranscripts)
            return
        }
        transcripts.insert(t, at: 0)
    }

    /// Write a transcript that arrived from another device: replace the row if
    /// it is here, add it in date order if it is not. Only the sync layer
    /// calls this; a user edit never round-trips a whole row (see the note on
    /// `insert`).
    func upsertFromSync(_ t: Transcript) {
        guard insert(t) else { return }
        transcripts.removeAll { $0.id == t.id }
        trashedTranscripts.removeAll { $0.id == t.id }
        if t.isTrashed {
            trashedTranscripts = Self.byBinnedTime([t] + trashedTranscripts)
        } else {
            let index = transcripts.firstIndex { $0.createdAt < t.createdAt } ?? transcripts.endIndex
            transcripts.insert(t, at: index)
        }
    }

    /// Convenience for the dictation path: build a `.dictation` transcript from
    /// cleaned + raw text and store it. Returns the stored record.
    @discardableResult
    public func addDictation(text: String, rawText: String, styleName: String? = nil, styleID: String? = nil, date: Date = Date()) -> Transcript {
        var t = Transcript(
            id: UUID(), createdAt: date, source: .dictation,
            title: Self.title(from: text), text: text, rawText: rawText,
            fileName: nil, sourcePath: nil, durationSec: nil
        )
        t.styleName = styleName
        t.styleID = styleID
        add(t)
        return t
    }

    /// Delete a transcript for good, live or in the bin. To put one in the
    /// bin, use `trashTranscript`.
    public func delete(_ id: UUID) {
        guard exec("DELETE FROM transcripts WHERE id = ?;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }) else { return }
        transcripts.removeAll { $0.id == id }
        trashedTranscripts.removeAll { $0.id == id }
    }

    /// Put a dictation or a document in the bin. It leaves `transcripts` at
    /// once, so the stream, the shelf, search and its sticky. Not an edit.
    public func trashTranscript(id: UUID, now: Date = Date()) {
        reloadIfChangedElsewhere()
        guard let idx = transcripts.firstIndex(where: { $0.id == id }) else { return }
        guard setTranscriptTrashState(id: id, deletedAt: now, changedAt: now, clearStuck: true) else { return }
        var t = transcripts.remove(at: idx)
        t.deletedAt = now
        t.trashChangedAt = now
        t.stuck = false
        trashedTranscripts = Self.byBinnedTime([t] + trashedTranscripts)
    }

    /// Take a dictation or a document out of the bin. It goes back to its own
    /// day: the stream is ordered by when it was made.
    public func restoreTranscript(id: UUID, now: Date = Date()) {
        reloadIfChangedElsewhere()
        guard let idx = trashedTranscripts.firstIndex(where: { $0.id == id }) else { return }
        guard setTranscriptTrashState(id: id, deletedAt: nil, changedAt: now, clearStuck: false) else { return }
        var t = trashedTranscripts.remove(at: idx)
        t.deletedAt = nil
        t.trashChangedAt = now
        let index = transcripts.firstIndex { ($0.createdAt, $0.id.uuidString) < (t.createdAt, t.id.uuidString) } ?? transcripts.endIndex
        transcripts.insert(t, at: index)
    }

    func setTranscriptTrashState(id: UUID, deletedAt: Date?, changedAt: Date, clearStuck: Bool) -> Bool {
        exec("""
        UPDATE transcripts SET deletedAt = ?, trashChangedAt = ?,
        stuck = CASE WHEN ? THEN 0 ELSE stuck END
        WHERE id = ?;
        """, bind: { stmt in
            self.bindOptionalDate(stmt, 1, deletedAt)
            sqlite3_bind_double(stmt, 2, changedAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 3, clearStuck ? 1 : 0)
            sqlite3_bind_text(stmt, 4, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }) && sqlite3_changes(db) > 0
    }

    /// Everything in the bin, notes and transcripts together, most recently
    /// binned first. What the Recently Deleted page lists.
    ///
    /// **No tasks** (Hendri, 2026-12-07: "Recently Deleted is for notes, Done
    /// is for tasks"). A deleted task sits in the bin only for its Undo line,
    /// then `deleteTaskIfStillBinned` removes it for good.
    public var binItems: [BinItem] {
        let all = trashedNotes.filter { !$0.isTask }.map(BinItem.note)
            + trashedTranscripts.map(BinItem.transcript)
        return all.sorted { ($0.deletedAt, $0.id.uuidString) > ($1.deletedAt, $1.id.uuidString) }
    }

    public var binCount: Int { trashedNotes.filter { !$0.isTask }.count + trashedTranscripts.count }

    /// How long a deleted task may sit in the bin waiting for Undo before
    /// `purgeTrash` treats it as left behind. Well past the Undo line's six
    /// seconds, so a purge never takes a task the user can still bring back.
    public nonisolated static let taskUndoGrace: TimeInterval = 60

    /// Delete a binned task for good, once its Undo line is gone. Does
    /// nothing if Undo brought it back, or if it is not a task.
    public func deleteTaskIfStillBinned(id: UUID) {
        reloadIfChangedElsewhere()
        guard let note = trashedNotes.first(where: { $0.id == id }), note.isTask else { return }
        deleteNote(id: id)
    }

    public func clearAll() {
        exec("DELETE FROM transcripts;", bind: nil)
        transcripts.removeAll()
    }

    /// Persist a generated (or regenerated) summary + action items for a
    /// transcript and update the in-memory copy so the UI refreshes. No-op if the
    /// id isn't found.
    public func updateSummary(id: UUID, summary: String, actionItems: [ActionItem], generatedAt: Date = Date()) {
        // A long call takes minutes to summarise; if it was binned meanwhile,
        // keep the result with it so a restore brings the summary back too.
        if let idx = trashedTranscripts.firstIndex(where: { $0.id == id }) {
            guard exec("UPDATE transcripts SET summary = ?, actionItems = ?, summaryGeneratedAt = ? WHERE id = ?;", bind: { stmt in
                sqlite3_bind_text(stmt, 1, summary, -1, Self.SQLITE_TRANSIENT)
                self.bindOptionalText(stmt, 2, Self.encodeActionItems(actionItems))
                sqlite3_bind_double(stmt, 3, generatedAt.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 4, id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }) else { return }
            trashedTranscripts[idx].summary = summary
            trashedTranscripts[idx].actionItems = actionItems
            trashedTranscripts[idx].summaryGeneratedAt = generatedAt
            return
        }
        guard let idx = transcripts.firstIndex(where: { $0.id == id }) else { return }
        exec("UPDATE transcripts SET summary = ?, actionItems = ?, summaryGeneratedAt = ? WHERE id = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, summary, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalText(stmt, 2, Self.encodeActionItems(actionItems))
            sqlite3_bind_double(stmt, 3, generatedAt.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 4, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        transcripts[idx].summary = summary
        transcripts[idx].actionItems = actionItems
        transcripts[idx].summaryGeneratedAt = generatedAt
    }

    /// Persist the user's free-text notes for a transcript and update the
    /// in-memory copy so the UI refreshes. No-op if the id isn't found.
    public func updateNotes(id: UUID, notes: String) {
        guard let idx = transcripts.firstIndex(where: { $0.id == id }) else { return }
        exec("UPDATE transcripts SET notes = ? WHERE id = ?;") { stmt in
            self.bindOptionalText(stmt, 1, notes.isEmpty ? nil : notes)
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        transcripts[idx].notes = notes
    }

    // MARK: - Personal Dictionary
    //
    // Mirrors the `updateNotes` template: every mutation does a SQL write plus an
    // in-memory `@Published` mutation so the Settings UI refreshes. `position` is
    // kept equal to the array index (0-based, dense) — the simplest robust scheme
    // for small lists, and `reloadDictionary`'s `ORDER BY position ASC` reproduces
    // the array exactly.

    /// Append a new entry at the end of the list. Guards the INSERT before the
    /// in-memory mutation so we never show a row the DB doesn't have.
    public func addDictionaryEntry(_ entry: DictionaryEntry) {
        let position = dictionaryEntries.count
        guard exec("""
        INSERT INTO dictionary_entries (id, phrase, replacement, caseSensitive, position)
        VALUES (?, ?, ?, ?, ?);
        """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, entry.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, entry.phrase, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, entry.replacement, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 4, entry.caseSensitive ? 1 : 0)
            sqlite3_bind_int(stmt, 5, Int32(position))
        }) else { return }
        dictionaryEntries.append(entry)
    }

    /// Bulk-append entries in order (the "paste a word list" import). Each goes
    /// through `addDictionaryEntry`, so positions stay dense and the `@Published`
    /// array updates per row.
    public func addDictionaryEntries(_ entries: [DictionaryEntry]) {
        for entry in entries { addDictionaryEntry(entry) }
    }

    private static let dictionarySeedFlagKey = "didSeedExampleDictionary"

    /// One-shot on first launch: drop a few starter entries into an *empty*
    /// dictionary so the feature isn't a blank slate. Runs once ever (flag) and
    /// only while empty, so a returning user (or the legacy migration) keeps their
    /// own entries and nothing is re-seeded after they delete the examples. These
    /// are ordinary entries — real mis-hearings the model tends to produce, plus a
    /// couple of names — meant to be edited or removed freely.
    public func seedExampleDictionaryIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.dictionarySeedFlagKey) else { return }
        guard db != nil else { return }   // DB not open — retry next launch
        // A stale schema leaves the in-memory arrays empty, and these
        // routines set a flag that never runs again — see `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.dictionarySeedFlagKey) }
        guard dictionaryEntries.isEmpty else { return }

        addDictionaryEntries(Self.exampleDictionary.map {
            DictionaryEntry(id: $0.id, phrase: $0.phrase, replacement: $0.replacement, caseSensitive: false)
        })
        log.notice("Seeded \(Self.exampleDictionary.count) example dictionary entries.")
    }

    /// The seeded examples, with ids that are the same on every device, so a
    /// Mac and an iPhone that each seed them end up with one row each and not
    /// two once they sync (found on the first real sync, 2026-11-20). Never
    /// change an id here: it would double the examples again.
    public nonisolated static let exampleDictionary: [(id: UUID, phrase: String, replacement: String)] = [
        (UUID(uuidString: "5EED0001-5C21-4B1E-9D1C-000000000001")!, "scribble, shribble, shcribble", "Shhhcribble"),
        (UUID(uuidString: "5EED0001-5C21-4B1E-9D1C-000000000002")!, "henry, hendry, henri", "Hendri"),
        (UUID(uuidString: "5EED0001-5C21-4B1E-9D1C-000000000003")!, "tury, turi, tewri", "Tiuri"),
    ]

    /// Give examples seeded before the ids were fixed their fixed id, and
    /// drop an exact copy of one when the fixed row is already here. Only
    /// rows that are still word for word the example are touched: an example
    /// the user edited is theirs and keeps its id. Runs at every open; it does
    /// nothing once the ids are settled.
    public func adoptFixedExampleIDs() {
        guard db != nil, schemaIsCurrent else { return }
        var changed = false
        for example in Self.exampleDictionary {
            let copies = dictionaryEntries.filter {
                $0.id != example.id && $0.phrase == example.phrase
                    && $0.replacement == example.replacement && !$0.caseSensitive
            }
            guard !copies.isEmpty else { continue }
            var rest = copies[...]
            if !dictionaryEntries.contains(where: { $0.id == example.id }), let first = rest.popFirst() {
                if exec("UPDATE dictionary_entries SET id = ? WHERE id = ?;", bind: { stmt in
                    sqlite3_bind_text(stmt, 1, example.id.uuidString, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, first.id.uuidString, -1, Self.SQLITE_TRANSIENT)
                }) { changed = true }
            }
            for copy in rest {
                if exec("DELETE FROM dictionary_entries WHERE id = ?;", bind: { stmt in
                    sqlite3_bind_text(stmt, 1, copy.id.uuidString, -1, Self.SQLITE_TRANSIENT)
                }) { changed = true }
            }
        }
        guard changed else { return }
        reloadDictionary()
        let count = dictionaryEntries.count
        for index in 0..<count {
            let id = dictionaryEntries[index].id
            exec("UPDATE dictionary_entries SET position = ? WHERE id = ?;", bind: { stmt in
                sqlite3_bind_int(stmt, 1, Int32(index))
                sqlite3_bind_text(stmt, 2, id.uuidString, -1, Self.SQLITE_TRANSIENT)
            })
        }
        log.notice("Gave the example dictionary entries their fixed ids.")
    }

    /// Update an existing entry's editable fields (id + position unchanged).
    public func updateDictionaryEntry(id: UUID, phrase: String, replacement: String, caseSensitive: Bool) {
        guard let idx = dictionaryEntries.firstIndex(where: { $0.id == id }) else { return }
        exec("UPDATE dictionary_entries SET phrase = ?, replacement = ?, caseSensitive = ? WHERE id = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, phrase, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, replacement, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 3, caseSensitive ? 1 : 0)
            sqlite3_bind_text(stmt, 4, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        dictionaryEntries[idx].phrase = phrase
        dictionaryEntries[idx].replacement = replacement
        dictionaryEntries[idx].caseSensitive = caseSensitive
    }

    /// Delete an entry, then renumber the remaining rows so positions stay a
    /// dense 0..<count sequence (no gaps).
    public func deleteDictionaryEntry(id: UUID) {
        guard let idx = dictionaryEntries.firstIndex(where: { $0.id == id }) else { return }
        exec("DELETE FROM dictionary_entries WHERE id = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        dictionaryEntries.remove(at: idx)
        renumberDictionaryPositions(from: idx)
    }

    /// Move an entry up (`offset == -1`) or down (`offset == +1`), matching the
    /// Settings up/down buttons. No-op if the target index is out of range.
    public func moveDictionaryEntry(at index: Int, by offset: Int) {
        let target = index + offset
        guard dictionaryEntries.indices.contains(index),
              dictionaryEntries.indices.contains(target) else { return }
        dictionaryEntries.swapAt(index, target)
        persistDictionaryPosition(at: index)
        persistDictionaryPosition(at: target)
    }

    /// Write one array slot's index as its stored `position`.
    private func persistDictionaryPosition(at index: Int) {
        guard dictionaryEntries.indices.contains(index) else { return }
        let entry = dictionaryEntries[index]
        exec("UPDATE dictionary_entries SET position = ? WHERE id = ?;") { stmt in
            sqlite3_bind_int(stmt, 1, Int32(index))
            sqlite3_bind_text(stmt, 2, entry.id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
    }

    /// After a delete, rewrite `position` = array index for every entry from
    /// `start` onward so stored positions stay contiguous and match array order.
    private func renumberDictionaryPositions(from start: Int) {
        guard start < dictionaryEntries.count else { return }
        for i in start..<dictionaryEntries.count { persistDictionaryPosition(at: i) }
    }

    // MARK: - Custom Styles
    //
    // Mirrors the Personal Dictionary CRUD template exactly: guard the SQL write,
    // then mutate the `@Published styles` array; `position` == array index
    // (0-based, dense); `reloadStyles`' `ORDER BY position ASC` reproduces the
    // array. Only difference is `activationApps`, serialized as a JSON string.

    /// Append a new style at the end of the list.
    public func addStyle(_ style: Style) {
        let position = styles.count
        guard exec("""
        INSERT INTO styles (id, name, prompt, activationApps, isBuiltIn, position, guardProfile)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, style.name, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, style.prompt, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, Self.encodeApps(style.activationApps), -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 5, style.isBuiltIn ? 1 : 0)
            sqlite3_bind_int(stmt, 6, Int32(position))
            sqlite3_bind_text(stmt, 7, style.guardProfile.rawValue, -1, Self.SQLITE_TRANSIENT)
        }) else { return }
        styles.append(style)
    }

    /// Update an existing style's editable fields (id + position unchanged).
    public func updateStyle(id: UUID, name: String, prompt: String, activationApps: [String]) {
        guard let idx = styles.firstIndex(where: { $0.id == id }) else { return }
        exec("UPDATE styles SET name = ?, prompt = ?, activationApps = ? WHERE id = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, name, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, prompt, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, Self.encodeApps(activationApps), -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        styles[idx].name = name
        styles[idx].prompt = prompt
        styles[idx].activationApps = activationApps
    }

    /// Delete a style, then renumber remaining rows so positions stay dense.
    public func deleteStyle(id: UUID) {
        guard let idx = styles.firstIndex(where: { $0.id == id }) else { return }
        exec("DELETE FROM styles WHERE id = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
        styles.remove(at: idx)
        renumberStylePositions(from: idx)
    }

    /// Move a style up (`offset == -1`) or down (`offset == +1`).
    public func moveStyle(at index: Int, by offset: Int) {
        let target = index + offset
        guard styles.indices.contains(index), styles.indices.contains(target) else { return }
        styles.swapAt(index, target)
        persistStylePosition(at: index)
        persistStylePosition(at: target)
    }

    private func persistStylePosition(at index: Int) {
        guard styles.indices.contains(index) else { return }
        let style = styles[index]
        exec("UPDATE styles SET position = ? WHERE id = ?;") { stmt in
            sqlite3_bind_int(stmt, 1, Int32(index))
            sqlite3_bind_text(stmt, 2, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
    }

    private func renumberStylePositions(from start: Int) {
        guard start < styles.count else { return }
        for i in start..<styles.count { persistStylePosition(at: i) }
    }

    private static let stylesSeedFlagKey = "didSeedBuiltInStyles"

    /// One-shot on first launch: drop the editable preset styles into an *empty*
    /// styles table. Runs once ever (flag) and only while empty, so a returning
    /// user keeps their own styles and nothing is re-seeded after they delete a
    /// preset. Presets are ordinary rows (`isBuiltIn = true`) — fully editable
    /// and deletable. Prompts frame the transcript as content to reformat.
    public func seedBuiltInStylesIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.stylesSeedFlagKey) else { return }
        guard db != nil else { return }   // DB not open — retry next launch
        // A stale schema leaves the in-memory arrays empty, and these
        // routines set a flag that never runs again — see `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.stylesSeedFlagKey) }
        guard styles.isEmpty else { return }

        for style in Style.seededPresets { addStyle(style) }
        log.notice("Seeded \(Style.seededPresets.count) built-in styles.")
    }

    private static let stylesPromptRefreshFlagKey = "didRefreshBuiltInStylePromptsV2"

    /// One-shot: upgrade the *prompt text* of the built-in preset styles to the
    /// current `Style.seededPresets` bodies (matched by name), in place. Lets an
    /// existing install pick up improved preset prompts without re-seeding or
    /// disturbing positions, activation apps, or the user's own custom styles
    /// (only `isBuiltIn` rows are touched). Runs once (flag); a fresh seed already
    /// has the latest text, so this is then a no-op.
    public func refreshBuiltInStylePromptsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.stylesPromptRefreshFlagKey) else { return }
        guard db != nil else { return }
        defer { defaults.set(true, forKey: Self.stylesPromptRefreshFlagKey) }

        let byName = Dictionary(uniqueKeysWithValues: Style.seededPresets.map { ($0.name, $0.prompt) })
        var updated = 0
        for (idx, style) in styles.enumerated() where style.isBuiltIn {
            guard let prompt = byName[style.name], prompt != style.prompt else { continue }
            exec("UPDATE styles SET prompt = ? WHERE id = ?;") { stmt in
                sqlite3_bind_text(stmt, 1, prompt, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }
            styles[idx].prompt = prompt
            updated += 1
        }
        if updated > 0 { log.notice("Refreshed \(updated) built-in style prompts.") }
    }

    private static let stylesV3FlagKey = "didMigrateBuiltInStylesV3"
    /// Built-in styles renamed by the v3 pass, old name → new name.
    private static let stylesV3Renames = ["Coding": "Agent"]
    /// Presets that did not exist before the v3 pass, so a missing row means
    /// "never had it" rather than "deleted it". Anything not listed here is left
    /// alone if absent — deleting a preset is a decision we don't undo.
    private static let stylesV3NewPresets = ["Action items"]

    /// One-shot: carry existing installs onto the slimmed preset prompts
    /// (2026-08-11) — rename `Coding` → `Agent`, replace every built-in prompt
    /// body, apply each preset's guard profile, and seed the genuinely-new
    /// `Action items` preset.
    ///
    /// **Why this is a separate pass and not a bump of the V2 flag.** V2 matches
    /// by *name*, so it cannot rename: the moment `Coding` became `Agent` in
    /// `seededPresets`, V2's name lookup would miss the user's `Coding` row and
    /// silently leave it on the old prompt, under the old name, forever. The
    /// rename has to happen first, and only then does the name match.
    ///
    /// Renaming keeps the row's **id**, so `ModelManager.activeStyleID` and any
    /// transcript's stored `styleID` still resolve — a user whose active style
    /// was `Coding` stays on it, and old transcripts keep their live style tag.
    ///
    /// Only `isBuiltIn` rows are touched, so a user's own styles and their
    /// positions and activation apps are untouched. A preset the user deleted
    /// stays deleted (nothing here inserts by name except `stylesV3NewPresets`).
    public func migrateBuiltInStylesV3IfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.stylesV3FlagKey) else { return }
        guard db != nil else { return }
        // A stale schema leaves `styles` empty and this flag would then burn
        // against nothing, permanently skipping the migration — see the note on
        // `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.stylesV3FlagKey) }

        // 1. Rename first, so the name-keyed prompt refresh below can find them.
        for (oldName, newName) in Self.stylesV3Renames {
            for (idx, style) in styles.enumerated() where style.isBuiltIn && style.name == oldName {
                exec("UPDATE styles SET name = ? WHERE id = ?;") { stmt in
                    sqlite3_bind_text(stmt, 1, newName, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
                }
                styles[idx].name = newName
                log.notice("Renamed built-in style '\(oldName, privacy: .public)' to '\(newName, privacy: .public)'.")
            }
        }

        // 2. Replace prompt bodies and guard profiles, matched by (new) name.
        let presetsByName = Dictionary(uniqueKeysWithValues: Style.seededPresets.map { ($0.name, $0) })
        var updated = 0
        for (idx, style) in styles.enumerated() where style.isBuiltIn {
            guard let preset = presetsByName[style.name] else { continue }
            guard preset.prompt != style.prompt || preset.guardProfile != style.guardProfile else { continue }
            exec("UPDATE styles SET prompt = ?, guardProfile = ? WHERE id = ?;") { stmt in
                sqlite3_bind_text(stmt, 1, preset.prompt, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, preset.guardProfile.rawValue, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }
            styles[idx].prompt = preset.prompt
            styles[idx].guardProfile = preset.guardProfile
            updated += 1
        }

        // 3. Seed only the presets that are new in this version.
        let existingNames = Set(styles.map(\.name))
        for name in Self.stylesV3NewPresets where !existingNames.contains(name) {
            guard let preset = presetsByName[name] else { continue }
            addStyle(preset)
            log.notice("Seeded new built-in style '\(name, privacy: .public)'.")
        }

        if updated > 0 { log.notice("Upgraded \(updated) built-in style prompts to the slimmed set.") }
    }

    private static let stylesFingerprintKey = "builtInStylePromptsFingerprint"

    /// Keep built-in style prompts in step with `Style.seededPresets`, keyed on a
    /// **fingerprint of the preset text** rather than a one-shot flag.
    ///
    /// **Why this exists — a real failure, not a hypothetical (2026-08-11).** The
    /// V3 migration ran on the live database, wrote the preset prompts current at
    /// that moment, and set its flag. The Agent prompt was then reverted. Because
    /// the flag was already set, V3 could never run again, so that install was
    /// stranded on a prompt the project had abandoned — silently, and permanently.
    ///
    /// Every one-shot flag has this shape: it records "this ran", not "this ran
    /// against *that* content". So each future preset edit would need yet another
    /// flag, and forgetting one strands users again with no signal. A fingerprint
    /// records the content, so any change to a preset body re-applies exactly
    /// once and nothing needs remembering.
    ///
    /// **Only `isBuiltIn` rows are touched**, and the cost is stated plainly: a
    /// user who edits a *preset* loses that edit when we ship a new version of it.
    /// That was already true of V2 and V3. A style they authored themselves is
    /// never touched, which is the case that matters.
    public func syncBuiltInStylePromptsIfChanged() {
        guard db != nil, schemaIsCurrent else { return }
        let fingerprint = Self.presetFingerprint()
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.stylesFingerprintKey) != fingerprint else { return }
        defer { defaults.set(fingerprint, forKey: Self.stylesFingerprintKey) }

        let presets = Dictionary(uniqueKeysWithValues: Style.seededPresets.map { ($0.name, $0) })
        var updated = 0
        for (idx, style) in styles.enumerated() where style.isBuiltIn {
            guard let preset = presets[style.name] else { continue }
            guard preset.prompt != style.prompt || preset.guardProfile != style.guardProfile else { continue }
            exec("UPDATE styles SET prompt = ?, guardProfile = ? WHERE id = ?;") { stmt in
                sqlite3_bind_text(stmt, 1, preset.prompt, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, preset.guardProfile.rawValue, -1, Self.SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, style.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }
            styles[idx].prompt = preset.prompt
            styles[idx].guardProfile = preset.guardProfile
            updated += 1
        }
        if updated > 0 {
            log.notice("Synced \(updated) built-in style prompt(s) to the current presets.")
        }
    }

    /// A stable digest of every preset's name, prompt and guard profile. Changing
    /// any of them changes this, which is the whole mechanism.
    ///
    /// **FNV-1a, not `hashValue`.** Swift's `Hashable` is seeded per process, so
    /// a fingerprint built from it differs on every launch — the sync would run
    /// forever, re-applying preset text over any edit each time the app started.
    /// This has to be deterministic across processes and across releases.
    public static func presetFingerprint() -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325          // FNV-1a 64-bit offset basis
        var bytes = 0
        for preset in Style.seededPresets {
            for byte in "\(preset.name)\u{1}\(preset.prompt)\u{1}\(preset.guardProfile.rawValue)\u{2}".utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3      // FNV prime
                bytes += 1
            }
        }
        return String(format: "%016llx-%d", hash, bytes)
    }

    // MARK: - Notes / Tasks / Stickies
    //
    // Mirrors the dictionary/styles CRUD template: guard the SQL write, then
    // mutate the `@Published notes` array; `position` == array index (0-based,
    // dense); `reloadNotesTable`'s `ORDER BY position ASC` reproduces the array.
    // Dates are stored as epoch REALs, matching the transcripts table.

    /// Append a new note at the end of the list.
    public func addNote(_ note: Note) {
        // Dense among live notes only. A binned row keeps its old position and
        // may share it with a live one; that is harmless, because the loader
        // splits the two before order matters.
        let position = notes.count
        guard exec("""
        INSERT INTO notes
        (id, createdAt, modifiedAt, text, richText,
         pinned, pinX, pinY, pinW, pinH, sourceTranscriptID, sourceActionItem, position, stuck,
         isTask, done, completedAt, dueAt, dueAllDay, reminderFiredAt, doneChangedAt,
         tags, summary, actionItems, summaryGeneratedAt,
         origin, originDetail, rawText, durationSec, eventState, eventStart, eventEnd, eventAllDay,
         deletedAt, trashChangedAt)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, note.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, note.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 3, note.modifiedAt.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 4, note.text, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalBlob(stmt, 5, note.richText)
            sqlite3_bind_int(stmt, 6, note.pinned ? 1 : 0)
            self.bindOptionalDouble(stmt, 7, note.pinX)
            self.bindOptionalDouble(stmt, 8, note.pinY)
            self.bindOptionalDouble(stmt, 9, note.pinW)
            self.bindOptionalDouble(stmt, 10, note.pinH)
            self.bindOptionalText(stmt, 11, note.sourceTranscriptID?.uuidString)
            self.bindOptionalText(stmt, 12, note.sourceActionItem)
            sqlite3_bind_int(stmt, 13, Int32(position))
            sqlite3_bind_int(stmt, 14, note.stuck ? 1 : 0)
            sqlite3_bind_int(stmt, 15, note.isTask ? 1 : 0)
            sqlite3_bind_int(stmt, 16, note.done ? 1 : 0)
            self.bindOptionalDate(stmt, 17, note.completedAt)
            self.bindOptionalDate(stmt, 18, note.dueAt)
            sqlite3_bind_int(stmt, 19, note.dueAllDay ? 1 : 0)
            self.bindOptionalDate(stmt, 20, note.reminderFiredAt)
            self.bindOptionalDate(stmt, 21, note.doneChangedAt)
            self.bindOptionalText(stmt, 22, TagCoding.encode(note.tags))
            self.bindOptionalText(stmt, 23, note.summary)
            self.bindOptionalText(stmt, 24, ActionItemCoding.encode(note.actionItems))
            self.bindOptionalDate(stmt, 25, note.summaryGeneratedAt)
            sqlite3_bind_text(stmt, 26, note.origin.rawValue, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalText(stmt, 27, note.originDetail)
            self.bindOptionalText(stmt, 28, note.rawText)
            self.bindOptionalDouble(stmt, 29, note.durationSec)
            self.bindOptionalText(stmt, 30, note.eventState?.rawValue)
            self.bindOptionalDate(stmt, 31, note.eventStart)
            self.bindOptionalDate(stmt, 32, note.eventEnd)
            sqlite3_bind_int(stmt, 33, note.eventAllDay ? 1 : 0)
            self.bindOptionalDate(stmt, 34, note.deletedAt)
            self.bindOptionalDate(stmt, 35, note.trashChangedAt)
        }) else { return }
        if note.isTrashed {
            trashedNotes.insert(note, at: 0)
            trashedNotes = Self.byBinnedTime(trashedNotes)
        } else {
            notes.append(note)
        }
    }

    /// Persist every mutable field of an existing note (id, createdAt, position
    /// unchanged) and stamp `modifiedAt`. The one write path for edits from the
    /// Notes tab, stickies, check-offs, and the reminder scheduler — a whole-row
    /// update is simpler and safer here than per-field variants, because callers
    /// hold a full `Note` value anyway.
    public func updateNote(_ note: Note, modifiedAt: Date = Date()) {
        // The caller's copy may be older than the row: a widget in another
        // process can have ticked this task since the copy was read. Look
        // first, and keep the newer tick. Without this a save of the text, a
        // snooze or an alert firing would write `done` back to what it was
        // and the tick would be gone.
        reloadIfChangedElsewhere()
        guard let idx = notes.firstIndex(where: { $0.id == note.id }) else { return }
        var updated = note
        updated.modifiedAt = modifiedAt
        let stored = notes[idx]
        if let theirs = stored.doneChangedAt, theirs > (updated.doneChangedAt ?? .distantPast) {
            updated.done = stored.done
            updated.completedAt = stored.completedAt
            updated.doneChangedAt = stored.doneChangedAt
        }
        // Guarded like `addNote`: if the write fails (full disk, locked DB) the
        // in-memory row must NOT change, or the editor would keep showing text
        // that is already gone from disk and the loss would only surface at the
        // next launch.
        guard exec("""
        UPDATE notes SET modifiedAt = ?, text = ?, richText = ?,
        pinned = ?, pinX = ?, pinY = ?, pinW = ?, pinH = ?,
        sourceTranscriptID = ?, sourceActionItem = ?, stuck = ?,
        isTask = ?, done = ?, completedAt = ?, dueAt = ?, dueAllDay = ?, reminderFiredAt = ?,
        doneChangedAt = ?, tags = ?, summary = ?, actionItems = ?, summaryGeneratedAt = ?,
        origin = ?, originDetail = ?, rawText = ?, durationSec = ?,
        eventState = ?, eventStart = ?, eventEnd = ?, eventAllDay = ?
        WHERE id = ?;
        """, bind: { stmt in
            sqlite3_bind_double(stmt, 1, updated.modifiedAt.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, updated.text, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalBlob(stmt, 3, updated.richText)
            sqlite3_bind_int(stmt, 4, updated.pinned ? 1 : 0)
            self.bindOptionalDouble(stmt, 5, updated.pinX)
            self.bindOptionalDouble(stmt, 6, updated.pinY)
            self.bindOptionalDouble(stmt, 7, updated.pinW)
            self.bindOptionalDouble(stmt, 8, updated.pinH)
            self.bindOptionalText(stmt, 9, updated.sourceTranscriptID?.uuidString)
            self.bindOptionalText(stmt, 10, updated.sourceActionItem)
            sqlite3_bind_int(stmt, 11, updated.stuck ? 1 : 0)
            sqlite3_bind_int(stmt, 12, updated.isTask ? 1 : 0)
            sqlite3_bind_int(stmt, 13, updated.done ? 1 : 0)
            self.bindOptionalDate(stmt, 14, updated.completedAt)
            self.bindOptionalDate(stmt, 15, updated.dueAt)
            sqlite3_bind_int(stmt, 16, updated.dueAllDay ? 1 : 0)
            self.bindOptionalDate(stmt, 17, updated.reminderFiredAt)
            self.bindOptionalDate(stmt, 18, updated.doneChangedAt)
            self.bindOptionalText(stmt, 19, TagCoding.encode(updated.tags))
            self.bindOptionalText(stmt, 20, updated.summary)
            self.bindOptionalText(stmt, 21, ActionItemCoding.encode(updated.actionItems))
            self.bindOptionalDate(stmt, 22, updated.summaryGeneratedAt)
            sqlite3_bind_text(stmt, 23, updated.origin.rawValue, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalText(stmt, 24, updated.originDetail)
            self.bindOptionalText(stmt, 25, updated.rawText)
            self.bindOptionalDouble(stmt, 26, updated.durationSec)
            self.bindOptionalText(stmt, 27, updated.eventState?.rawValue)
            self.bindOptionalDate(stmt, 28, updated.eventStart)
            self.bindOptionalDate(stmt, 29, updated.eventEnd)
            sqlite3_bind_int(stmt, 30, updated.eventAllDay ? 1 : 0)
            sqlite3_bind_text(stmt, 31, updated.id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }) else { return }
        notes[idx] = updated
    }

    /// Add `note` unless a row with its id is already here. Returns whether
    /// it was added. For anything that can arrive twice: the same recorder
    /// note fetched by two devices, or a retried save.
    @discardableResult
    public func addNoteIfAbsent(_ note: Note) -> Bool {
        // The bin counts: a recorder note the user already binned must not
        // come back as new when the other device delivers it again.
        guard !notes.contains(where: { $0.id == note.id }),
              !trashedNotes.contains(where: { $0.id == note.id }) else { return false }
        let before = notes.count + trashedNotes.count
        addNote(note)
        return notes.count + trashedNotes.count > before
    }

    /// Add more text to the end of a note, as its own paragraph. One rule for
    /// both apps, so "continue recording into this note" reads the same
    /// wherever it was done.
    ///
    /// Clears the Mac-only styling: plain `text` is the truth, and styling
    /// that no longer matches it would hide the new words on the Mac.
    /// **Known cost:** a picture pasted into the note on the Mac lives only
    /// in that styling, so it is lost with it. Nothing on the Mac calls this
    /// yet; before something does, the Mac must append inside its own editor.
    public func appendToNote(id: UUID, text addition: String, now: Date = Date()) {
        let addition = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty, var note = notes.first(where: { $0.id == id }) else { return }
        let existing = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        note.text = existing.isEmpty ? addition : existing + "\n\n" + addition
        note.richText = nil
        updateNote(note, modifiedAt: now)
    }

    /// Replace a note's tags. An edit, so it stamps the note.
    public func setNoteTags(id: UUID, tags: [String], now: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.tags = tags
        updateNote(note, modifiedAt: now)
    }

    /// Store a generated summary on a note. Like a document's summary it is
    /// judged by its own time, so this leaves `modifiedAt` alone: making a
    /// summary does not reorder lists or win a conflict over the note's text.
    public func updateNoteSummary(id: UUID, summary: String, actionItems: [ActionItem], generatedAt: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.summary = summary
        note.actionItems = actionItems
        note.summaryGeneratedAt = generatedAt
        updateNote(note, modifiedAt: note.modifiedAt)
    }

    // MARK: Tasks
    //
    // Each of these goes through `updateNote`, the one write path, but with
    // the note's own `modifiedAt` handed back where the change is not an edit
    // to what the note says (an alert firing, a snooze). Checking a task off
    // *is* a change the user made, so it stamps.

    /// Tasks in the order they were made. The shelf and the task list both
    /// start from here and from its opposite.
    public var tasks: [Note] { notes.filter(\.isTask) }

    /// Add a task. `dueAt` is the alert moment; see `Note.dueAt` for a day
    /// with no time.
    @discardableResult
    public func addTask(text: String, dueAt: Date? = nil, dueAllDay: Bool = false) -> Note {
        var note = Note(text: text)
        note.isTask = true
        note.dueAt = dueAt
        note.dueAllDay = dueAt != nil && dueAllDay
        addNote(note)
        return note
    }

    /// Check a task off, or un-check it. Un-checking leaves `reminderFiredAt`
    /// alone, so a task that already alerted does not alert again just for
    /// being un-checked; give it a new time for that.
    public func toggleNoteDone(id: UUID, now: Date = Date()) {
        reloadIfChangedElsewhere()
        guard var note = notes.first(where: { $0.id == id }), note.isTask else { return }
        note.done.toggle()
        note.completedAt = note.done ? now : nil
        note.doneChangedAt = now
        updateNote(note, modifiedAt: now)
    }

    /// Set or clear a task's due time. **A new time re-arms the reminder.**
    public func setNoteDue(id: UUID, dueAt: Date?, allDay: Bool = false, now: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.dueAt = dueAt
        note.dueAllDay = dueAt != nil && allDay
        note.reminderFiredAt = nil
        updateNote(note, modifiedAt: now)
    }

    /// Turn a note into a task or back. Turning a task back into a note
    /// clears everything that only a task has.
    public func setNoteIsTask(id: UUID, isTask: Bool, now: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }), note.isTask != isTask else { return }
        note.isTask = isTask
        if !isTask {
            if note.done { note.doneChangedAt = now }
            note.done = false
            note.completedAt = nil
            note.dueAt = nil
            note.dueAllDay = false
            note.reminderFiredAt = nil
        }
        updateNote(note, modifiedAt: now)
    }

    /// Record that the reminder for the current due time has alerted here.
    /// Not an edit: `modifiedAt` is kept.
    public func markNoteReminderFired(id: UUID, at date: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.reminderFiredAt = date
        updateNote(note, modifiedAt: note.modifiedAt)
    }

    /// Snooze: move the due time and re-arm. Not an edit to what the task
    /// says, so `modifiedAt` is kept. A snoozed all-day task now has a time.
    public func snoozeNote(id: UUID, until date: Date) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.dueAt = date
        note.dueAllDay = false
        note.reminderFiredAt = nil
        updateNote(note, modifiedAt: note.modifiedAt)
    }

    /// Delete a note, then renumber remaining rows so positions stay dense.
    /// Delete a note for good, live or in the bin. The bin's own way out, and
    /// what expiry uses. To put a note in the bin, use `trashNote`.
    public func deleteNote(id: UUID) {
        if let idx = notes.firstIndex(where: { $0.id == id }) {
            guard exec("DELETE FROM notes WHERE id = ?;", bind: { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }) else { return }
            notes.remove(at: idx)
            renumberNotePositions(from: idx)
        } else if let idx = trashedNotes.firstIndex(where: { $0.id == id }) {
            guard exec("DELETE FROM notes WHERE id = ?;", bind: { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
            }) else { return }
            trashedNotes.remove(at: idx)
        }
    }

    // MARK: Recently Deleted

    /// Put a note in the bin. It leaves `notes` at once, so it leaves every
    /// list, its sticky and its alert with it. Taken off the screen as well:
    /// a note that comes back out of the bin should not reappear as a sticky.
    ///
    /// Not an edit: `modifiedAt` stays, so binning does not win a conflict
    /// over a text edit made elsewhere (see `trashChangedAt`).
    public func trashNote(id: UUID, now: Date = Date()) {
        reloadIfChangedElsewhere()
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard setTrashState(id: id, deletedAt: now, changedAt: now, clearStuck: true) else { return }
        var note = notes.remove(at: idx)
        note.deletedAt = now
        note.trashChangedAt = now
        note.stuck = false
        renumberNotePositions(from: idx)
        trashedNotes = Self.byBinnedTime([note] + trashedNotes)
    }

    /// Take a note out of the bin. It comes back at the end of the list, as
    /// if just added; lists that sort by date put it where it was.
    public func restoreNote(id: UUID, now: Date = Date()) {
        reloadIfChangedElsewhere()
        guard let idx = trashedNotes.firstIndex(where: { $0.id == id }) else { return }
        guard setTrashState(id: id, deletedAt: nil, changedAt: now, clearStuck: false, position: notes.count) else { return }
        var note = trashedNotes.remove(at: idx)
        note.deletedAt = nil
        note.trashChangedAt = now
        notes.append(note)
    }

    /// Delete everything in the bin, for good. Ask first: there is no undo.
    ///
    /// Deletes only the notes in `trashedNotes`, the list the user confirmed
    /// against, never a row another process binned a moment ago.
    public func emptyTrash() {
        let noteIDs = trashedNotes.map(\.id)
        let transcriptIDs = trashedTranscripts.map(\.id)
        guard !noteIDs.isEmpty || !transcriptIDs.isEmpty else { return }
        let deleted = withTransaction {
            for (table, ids) in [("notes", noteIDs), ("transcripts", transcriptIDs)] {
                for id in ids {
                    guard exec("DELETE FROM \(table) WHERE id = ? AND deletedAt IS NOT NULL;", bind: { stmt in
                        sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.SQLITE_TRANSIENT)
                    }) else { return false }
                }
            }
            return true
        }
        guard deleted else { return }
        let goneNotes = Set(noteIDs)
        let goneTranscripts = Set(transcriptIDs)
        trashedNotes.removeAll { goneNotes.contains($0.id) }
        trashedTranscripts.removeAll { goneTranscripts.contains($0.id) }
    }

    /// How long a ticked task stays in Done before it is deleted.
    public nonisolated static let doneTaskRetentionDays = 30

    /// Delete for good tasks that have been done for longer than `days`, so
    /// Done does not grow into a thousand items. **Done is a task's safety
    /// net, the way Recently Deleted is a note's** (Hendri, 2026-12-07): a
    /// ticked task can be un-ticked for 30 days, then it goes. It does not
    /// pass through the bin. Open tasks and plain notes are never touched.
    ///
    /// "Done since" is the tick's own time (`doneChangedAt`), falling back to
    /// `completedAt`; a done task with neither is left alone rather than
    /// guessed at. A real delete, so sync sends it as one (a large batch is
    /// held for a yes, like any other).
    /// Returns how many were deleted.
    @discardableResult
    public func retireDoneTasks(olderThan days: Int = TranscriptStore.doneTaskRetentionDays, now: Date = Date()) -> Int {
        reloadIfChangedElsewhere()
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let old = notes.filter { note in
            guard note.isTask, note.done, let since = note.doneChangedAt ?? note.completedAt else { return false }
            return since < cutoff
        }
        for note in old { deleteNote(id: note.id) }
        return old.count
    }

    /// Delete for good what has been in the bin longer than `days`. Every
    /// device does this when it opens the library; the first one to get
    /// there does it for all of them once sync carries the delete.
    /// Returns how many were deleted.
    ///
    /// Runs `retireDoneTasks` first and clears tasks left in the bin, so the
    /// one call every device already makes covers both.
    @discardableResult
    public func purgeTrash(olderThan days: Int = TranscriptStore.trashRetentionDays, now: Date = Date()) -> Int {
        retireDoneTasks(now: now)
        // A task has no bin: one left in it (deleted before tasks left the
        // bin, or the app quit inside the Undo seconds) goes for good.
        let graceCutoff = now.addingTimeInterval(-TranscriptStore.taskUndoGrace)
        for task in trashedNotes where task.isTask && (task.deletedAt ?? now) < graceCutoff {
            deleteNote(id: task.id)
        }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let expiredNotes = trashedNotes.filter { ($0.deletedAt ?? now) < cutoff }
        let expiredTranscripts = trashedTranscripts.filter { ($0.deletedAt ?? now) < cutoff }
        var count = 0
        if !expiredNotes.isEmpty, exec("DELETE FROM notes WHERE deletedAt IS NOT NULL AND deletedAt < ?;", bind: { stmt in
            sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        }) {
            let gone = Set(expiredNotes.map(\.id))
            trashedNotes.removeAll { gone.contains($0.id) }
            count += expiredNotes.count
        }
        if !expiredTranscripts.isEmpty, exec("DELETE FROM transcripts WHERE deletedAt IS NOT NULL AND deletedAt < ?;", bind: { stmt in
            sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        }) {
            let gone = Set(expiredTranscripts.map(\.id))
            trashedTranscripts.removeAll { gone.contains($0.id) }
            count += expiredTranscripts.count
        }
        return count
    }

    func setTrashState(id: UUID, deletedAt: Date?, changedAt: Date, clearStuck: Bool, position: Int? = nil) -> Bool {
        exec("""
        UPDATE notes SET deletedAt = ?, trashChangedAt = ?,
        stuck = CASE WHEN ? THEN 0 ELSE stuck END,
        position = COALESCE(?, position)
        WHERE id = ?;
        """, bind: { stmt in
            self.bindOptionalDate(stmt, 1, deletedAt)
            sqlite3_bind_double(stmt, 2, changedAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 3, clearStuck ? 1 : 0)
            if let position { sqlite3_bind_int(stmt, 4, Int32(position)) } else { sqlite3_bind_null(stmt, 4) }
            sqlite3_bind_text(stmt, 5, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }) && sqlite3_changes(db) > 0
    }

    private static func byBinnedTime(_ items: [Transcript]) -> [Transcript] {
        items.sorted { ($0.deletedAt ?? .distantPast, $0.id.uuidString) > ($1.deletedAt ?? .distantPast, $1.id.uuidString) }
    }

    private static func byBinnedTime(_ notes: [Note]) -> [Note] {
        notes.sorted { ($0.deletedAt ?? .distantPast, $0.id.uuidString) > ($1.deletedAt ?? .distantPast, $1.id.uuidString) }
    }

    /// Put a note on screen as a floating sticky, or take it down. Sticking may
    /// carry an initial origin (bottom-left screen coords); unsticking keeps the
    /// last origin so re-sticking restores the old spot.
    ///
    /// **This is the only lifecycle a note has.** Sticking used to auto-pin, back
    /// when pin was a second, "importance" lifecycle; pin was retired on
    /// 2026-08-28 because it never meant anything separate in practice — Hendri
    /// kept reaching for pin when what he wanted was the note on his screen. The
    /// `pinned` column is left alone here on purpose (see `Note.pinned`).
    ///
    /// `modifiedAt` is preserved: putting a note on screen is not a change to
    /// what it says, and bumping it would label an untouched note "Edited" and
    /// reorder it in the list (`updateNotePinFrame` does the same).
    public func setNoteStuck(id: UUID, stuck: Bool, origin: CGPoint? = nil) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.stuck = stuck
        if let origin {
            note.pinX = origin.x
            note.pinY = origin.y
        }
        updateNote(note, modifiedAt: note.modifiedAt)
    }

    /// Put a document on screen as a sticky, or take it down — the same
    /// lifecycle notes have, extended to documents on Hendri's 2026-08-30
    /// ruling that a document can be pinned ("pin" being the UI's word for this
    /// flag now that the importance lifecycle is gone).
    ///
    /// Writes `stuck` (v14) and pointedly **not** the retired `pinned` column,
    /// which is left holding whatever a pre-2026-08-28 build put there.
    ///
    /// Unlike a note there is no origin to carry: a document has never had the
    /// legacy `pinX`/`pinY` columns, and placement is the panel's job anyway.
    public func setTranscriptStuck(id: UUID, stuck: Bool) {
        guard let index = transcripts.firstIndex(where: { $0.id == id }) else { return }
        guard exec("UPDATE transcripts SET stuck = ? WHERE id = ?;", bind: { stmt in
            sqlite3_bind_int(stmt, 1, stuck ? 1 : 0)
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }) else { return }
        // Mutate in place rather than reload: same pattern as `updateSummary` /
        // `updateNotes`, and it keeps the `@Published` array's identity stable
        // so the list doesn't churn under the pointer.
        transcripts[index].stuck = stuck
    }

    /// Documents currently on screen, newest first. Notes have `stuckNotes`;
    /// the sticky panel consumes both through `stuckItemsInTabOrder`.
    public var stuckDocuments: [Transcript] {
        transcripts.filter { $0.stuck && $0.source.isDocument }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Everything on screen, in **stable tab order**.
    ///
    /// Ordered by `createdAt` ascending, which is creation order — the property
    /// `stuckNotesInTabOrder` already relied on, now stated explicitly because
    /// two kinds have to interleave. It is deliberately **not** recency:
    /// `modifiedAt` changes on every keystroke, so recency-ordered tabs would
    /// reshuffle under the pointer mid-sentence. `createdAt` never moves.
    public var stuckItemsInTabOrder: [StickyItem] {
        let items = stuckNotesInTabOrder.map(StickyItem.note)
            + stuckDocuments.map(StickyItem.document)
        return items.sorted {
            // Same id tie-break as `Timeline.items` / `NotesLibrary.merged`: a
            // note promoted from a document can share its second, and an
            // unstable sort churns `ForEach` identity.
            ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString)
        }
    }

    /// Persist a sticky's dragged/resized frame without touching `modifiedAt`
    /// semantics elsewhere (it's still an update; frame moves aren't edits
    /// worth surfacing, but the single write path keeps the code simple).
    public func updateNotePinFrame(id: UUID, frame: CGRect) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.pinX = frame.origin.x
        note.pinY = frame.origin.y
        note.pinW = frame.size.width
        note.pinH = frame.size.height
        updateNote(note, modifiedAt: note.modifiedAt)
    }

    /// The note previously added from this transcript action item, if any.
    /// Matches on the *verbatim* item string captured at the time, so the link
    /// survives later edits of the note's own `text`.
    public func noteForActionItem(transcriptID: UUID, item: String) -> Note? {
        notes.first { $0.sourceTranscriptID == transcriptID && $0.sourceActionItem == item }
    }

    /// Start a note from a dictation, quoting it as an embedded block.
    ///
    /// **Not idempotent, unlike `promoteActionItem`** — and that's deliberate.
    /// An action item is one fixed thing that either is or isn't in Notes; a
    /// dictation is raw material you might legitimately want to start two
    /// different notes from. It's linked back by `sourceTranscriptID` all the
    /// same, so the note can say where its text came from.
    @discardableResult
    public func addNoteFromDictation(_ transcript: Transcript) -> Note {
        var note = Note(text: transcript.text)
        note.sourceTranscriptID = transcript.id
        addNote(note)
        return note
    }

    /// Add a summary's action item as a task. Idempotent: if the item was
    /// already added, returns the existing note untouched. `transcriptID` is
    /// the id of what was summarised: a transcript, or (since 2026-11-24) a
    /// note, whose summary now offers Add task too.
    @discardableResult
    public func promoteActionItem(transcriptID: UUID, item: String) -> Note {
        if let existing = noteForActionItem(transcriptID: transcriptID, item: item) {
            return existing
        }
        var note = Note(text: item)
        note.sourceTranscriptID = transcriptID
        note.sourceActionItem = item
        // An action item is something to do, so it lands in the task column
        // (it did in July, and does again since tasks came back).
        note.isTask = true
        note.origin = .actionItem
        addNote(note)
        return note
    }

    private func persistNotePosition(at index: Int) {
        guard notes.indices.contains(index) else { return }
        let note = notes[index]
        exec("UPDATE notes SET position = ? WHERE id = ?;") { stmt in
            sqlite3_bind_int(stmt, 1, Int32(index))
            sqlite3_bind_text(stmt, 2, note.id.uuidString, -1, Self.SQLITE_TRANSIENT)
        }
    }

    func renumberNotePositions(from start: Int) {
        guard start < notes.count else { return }
        for i in start..<notes.count { persistNotePosition(at: i) }
    }

    /// Case-insensitive substring match over title + text, newest first.
    /// Empty query returns everything (already newest-first in `transcripts`).
    ///
    /// `notes` is deliberately **not** searched: per-transcript notes moved out
    /// into the Notes module (which has its own search), so matching a
    /// transcript on text the reader no longer shows would be a dead end.
    public func matching(_ query: String) -> [Transcript] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return transcripts }
        let needle = q.lowercased()
        return transcripts.filter {
            $0.title.lowercased().contains(needle) || $0.text.lowercased().contains(needle)
        }
    }

    /// Transcripts that belong on the **Notes shelf** — long-form material you
    /// keep (file and video imports, call captures), as opposed to the quick
    /// dictations that pass through the day stream. One tested place, rather
    /// than a predicate spread across the views: a new long-form source joins
    /// the shelf by flipping `TranscriptSource.isDocument`.
    public func documents(matching query: String) -> [Transcript] {
        matching(query).filter(\.source.isDocument)
    }

    /// Notes matching a query, newest first — the written half of the shelf.
    /// Lifted out of the view so both halves of the merged list apply their
    /// predicate in the same tested place.
    public func notes(matching query: String) -> [Note] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tasks live in the task column and a meeting waiting for a yes sits
        // at its top, so neither shows on the Notes shelf (2026-11-20).
        let ordered = shelfNotes.sorted { $0.createdAt > $1.createdAt }
        guard !q.isEmpty else { return ordered }
        let needle = q.lowercased()
        return ordered.filter { $0.text.lowercased().contains(needle) }
    }

    /// Notes currently on screen as floating stickies, newest-touched first.
    ///
    /// **Not what draws the Notes list's "On your screen" group** — that comes
    /// from `NotesLibrary.partitioned`, over the merged shelf, in date order.
    /// This is the recency-ordered view, used for the legacy panel-placement
    /// lookup and by tests.
    public var stuckNotes: [Note] { Self.byRecency(notes.filter(\.stuck)) }

    /// Notes that belong on the Notes shelf: not tasks, and not a spoken
    /// meeting still waiting for a yes.
    public var shelfNotes: [Note] { notes.filter { !$0.isTask && $0.eventState != .pending } }

    /// Spoken meetings waiting for a yes, oldest first: the To confirm group
    /// at the top of the task column.
    public var pendingMeetings: [Note] {
        notes.filter { $0.eventState == .pending }.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    /// Change what a pending meeting will say before it is confirmed.
    public func setNoteEvent(id: UUID, title: String, start: Date, end: Date, allDay: Bool, now: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.text = title
        note.richText = nil
        note.eventStart = start
        note.eventEnd = max(end, start)
        note.eventAllDay = allDay
        updateNote(note, modifiedAt: now)
    }

    /// Settle a pending meeting: `.confirmed` once it is in the calendar,
    /// `.dismissed` for "Not a meeting". Either way it becomes a plain note on
    /// the shelf, so nothing that was said is lost.
    public func setNoteEventState(id: UUID, _ state: NoteEventState, now: Date = Date()) {
        guard var note = notes.first(where: { $0.id == id }) else { return }
        note.eventState = state
        updateNote(note, modifiedAt: now)
    }

    /// The same notes, in **stable tab order** for the sticky panel — creation
    /// order, which is what `notes` already carries (`position` is dense and
    /// assigned on insert, so a plain filter preserves it).
    ///
    /// **Deliberately not `stuckNotes`.** That one is recency-ordered, and
    /// recency changes on *every keystroke* — as tabs, they
    /// would reshuffle under the pointer while you typed in one, and the tab you
    /// were editing would jump to the front. Tabs must not move. New tabs
    /// therefore append on the right, which is also what every tabbed interface
    /// does.
    public var stuckNotesInTabOrder: [Note] { notes.filter(\.stuck) }

    /// Tie-break on id: `sorted(by:)` isn't stable, so equal timestamps could
    /// otherwise reorder between renders and churn `ForEach` identity.
    private static func byRecency(_ notes: [Note]) -> [Note] {
        notes.sorted { ($0.modifiedAt, $0.id.uuidString) > ($1.modifiedAt, $1.id.uuidString) }
    }

    /// First ~60 chars of the first line, for use as a dictation title.
    public nonisolated static func title(from text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        let prefix = String(trimmed.prefix(60))
        return trimmed.count > 60 ? "\(prefix)…" : prefix
    }

    // MARK: - Migration

    private static let migrationFlagKey = "didMigrateHistoryToSQLite"

    /// One-shot import of the legacy `transcriptionHistory` UserDefaults JSON
    /// (`[{text,date}]`) into the DB as `.dictation` rows. The old key is left
    /// in place (harmless) so a rollback build still finds its history.
    public func migrateLegacyHistoryIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.migrationFlagKey) else { return }
        // If the DB failed to open, don't mark migrated — retry next launch so
        // the legacy history isn't silently marked done and lost.
        guard db != nil else { return }
        // A stale schema leaves the in-memory arrays empty, and these
        // routines set a flag that never runs again — see `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.migrationFlagKey) }

        guard let data = defaults.data(forKey: "transcriptionHistory"),
              let legacy = try? JSONDecoder().decode([LegacyEntry].self, from: data),
              !legacy.isEmpty else { return }

        // Legacy stored newest-first; insert oldest-first so the newest ends up
        // at the top of `transcripts` after each prepend.
        for entry in legacy.reversed() {
            let t = Transcript(
                id: UUID(), createdAt: entry.date, source: .dictation,
                title: Self.title(from: entry.text), text: entry.text, rawText: entry.text,
                fileName: nil, sourcePath: nil, durationSec: nil
            )
            add(t)
        }
        log.notice("Migrated \(legacy.count) legacy history entries into SQLite.")
    }

    private struct LegacyEntry: Codable {
        public let text: String
        public let date: Date
    }

    private static let transcriptNotesMigrationFlagKey = "didMigrateTranscriptNotesToNotes"

    /// One-shot: lift any per-transcript notes (the retired third tab in the
    /// transcript reader) out into standalone `Note` rows, linked back by
    /// `sourceTranscriptID`. Notes became their own module 2026-07-23, so
    /// leaving this text reachable only through a tab that no longer exists
    /// would silently hide it.
    ///
    /// The `transcripts.notes` column is **not** cleared — same rollback
    /// discipline as the legacy UserDefaults keys, and it's what makes a
    /// re-run harmless: the flag plus the `sourceActionItem` sentinel below
    /// keep an interrupted-then-retried migration from duplicating rows.
    public func migrateTranscriptNotesIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.transcriptNotesMigrationFlagKey) else { return }
        guard db != nil else { return }   // DB not open — retry next launch
        // A stale schema leaves the in-memory arrays empty, and these
        // routines set a flag that never runs again — see `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.transcriptNotesMigrationFlagKey) }

        let withNotes = transcripts.filter { !$0.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !withNotes.isEmpty else { return }

        // Oldest first so the resulting notes read in the same order as the
        // transcripts they came from.
        for transcript in withNotes.reversed() {
            // Sentinel marks "this came from the transcript notes tab", and
            // doubles as the idempotency key if this ever runs twice.
            let sentinel = "__transcriptNotes__"
            guard noteForActionItem(transcriptID: transcript.id, item: sentinel) == nil else { continue }
            var note = Note(createdAt: transcript.createdAt, modifiedAt: transcript.createdAt,
                            text: transcript.notes)
            note.sourceTranscriptID = transcript.id
            note.sourceActionItem = sentinel
            addNote(note)
        }
        log.notice("Migrated \(withNotes.count) transcript notes into standalone notes.")
    }

    private static let dictionaryMigrationFlagKey = "didMigrateDictionaryToSQLite"

    /// One-shot import of the legacy `dictionaryEntries` UserDefaults JSON
    /// (`[DictionaryEntry]`) into the `dictionary_entries` table, order preserved.
    /// The old key is left in place (harmless) so a rollback build still finds it.
    ///
    /// Unlike history migration (which mints fresh UUIDs each attempt), dictionary
    /// entries carry stable ids from the JSON, so a retried-after-interruption
    /// import would hit PRIMARY KEY conflicts. Clearing the table (+ the in-memory
    /// array) first makes a retry start clean — safe because this only runs before
    /// the dictionary is ever used.
    public func migrateLegacyDictionaryIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.dictionaryMigrationFlagKey) else { return }
        // If the DB failed to open, don't mark migrated — retry next launch.
        guard db != nil else { return }
        // A stale schema leaves the in-memory arrays empty, and these
        // routines set a flag that never runs again — see `schemaIsCurrent`.
        guard schemaIsCurrent else { return }
        defer { defaults.set(true, forKey: Self.dictionaryMigrationFlagKey) }

        guard let data = defaults.data(forKey: "dictionaryEntries"),
              let legacy = try? JSONDecoder().decode([DictionaryEntry].self, from: data),
              !legacy.isEmpty else { return }

        // Start clean so an interrupted-then-retried import can't collide on ids.
        exec("DELETE FROM dictionary_entries;", bind: nil)
        dictionaryEntries.removeAll()

        // Legacy JSON is already in apply-order; insert in order so position = index.
        for entry in legacy { addDictionaryEntry(entry) }
        log.notice("Migrated \(legacy.count) legacy dictionary entries into SQLite.")
    }

    // MARK: - SQLite plumbing

    private func openDatabase(at path: String) {
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            log.error("Failed to open SQLite DB at \(path, privacy: .public): \(String(cString: sqlite3_errmsg(self.db)))")
            sqlite3_close(db)
            db = nil
            return
        }
        // More than one process can have this file open: the iPhone app, its
        // widget and its keyboard. Wait for a lock for a moment and do not
        // fail at once, and use write-ahead logging so that a reader in one
        // process never blocks a writer in another. An in-memory database
        // (tests) has no journal to change.
        sqlite3_busy_timeout(db, Self.busyTimeoutMS)
        if path != ":memory:" {
            exec("PRAGMA journal_mode = WAL;", bind: nil, expectRow: true)
        }
    }

    /// How long a connection waits on another process's lock. A write is well
    /// under a millisecond, so this is only ever reached when something is
    /// wrong, and then failing is better than hanging the main thread.
    static let busyTimeoutMS: Int32 = 2000

    private func createSchema() {
        exec("""
        CREATE TABLE IF NOT EXISTS transcripts (
            id TEXT PRIMARY KEY,
            createdAt REAL NOT NULL,
            source TEXT NOT NULL,
            title TEXT NOT NULL,
            text TEXT NOT NULL,
            rawText TEXT NOT NULL,
            fileName TEXT,
            sourcePath TEXT,
            durationSec REAL
        );
        """, bind: nil)
        exec("CREATE INDEX IF NOT EXISTS idx_transcripts_createdAt ON transcripts(createdAt DESC);", bind: nil)

        // Personal Dictionary lives in its own table (position-ordered). Created
        // idempotently here so a fresh DB and an upgraded one take the same path;
        // `migrateSchema` only records the version bump (see v3 there).
        exec("""
        CREATE TABLE IF NOT EXISTS dictionary_entries (
            id TEXT PRIMARY KEY,
            phrase TEXT NOT NULL,
            replacement TEXT NOT NULL,
            caseSensitive INTEGER NOT NULL DEFAULT 0,
            position INTEGER NOT NULL
        );
        """, bind: nil)
        exec("CREATE INDEX IF NOT EXISTS idx_dictionary_position ON dictionary_entries(position ASC);", bind: nil)

        // Custom Styles live in their own table (position-ordered), created
        // idempotently here for the same reason as dictionary_entries; the v4
        // `migrateSchema` step only records the version bump. `activationApps`
        // is a JSON array of bundle IDs in one TEXT column.
        exec("""
        CREATE TABLE IF NOT EXISTS styles (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            prompt TEXT NOT NULL,
            activationApps TEXT NOT NULL DEFAULT '[]',
            isBuiltIn INTEGER NOT NULL DEFAULT 0,
            position INTEGER NOT NULL,
            guardProfile TEXT NOT NULL DEFAULT 'reshape'
        );
        """, bind: nil)
        exec("CREATE INDEX IF NOT EXISTS idx_styles_position ON styles(position ASC);", bind: nil)

        // Notes/tasks/stickies live in their own table (position-ordered),
        // created idempotently here like dictionary_entries and styles; the v7
        // `migrateSchema` step only records the version bump. Dates are epoch
        // REALs; every column beyond the PK is optional or defaulted (CloudKit-
        // migration friendly — see ROADMAP Phase B).
        exec("""
        CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY,
            createdAt REAL NOT NULL,
            modifiedAt REAL NOT NULL,
            text TEXT NOT NULL,
            isTask INTEGER NOT NULL DEFAULT 0,
            done INTEGER NOT NULL DEFAULT 0,
            completedAt REAL,
            dueAt REAL,
            reminderFiredAt REAL,
            richText BLOB,
            pinned INTEGER NOT NULL DEFAULT 0,
            stuck INTEGER NOT NULL DEFAULT 0,
            pinX REAL,
            pinY REAL,
            pinW REAL,
            pinH REAL,
            sourceTranscriptID TEXT,
            sourceActionItem TEXT,
            position INTEGER NOT NULL
        );
        """, bind: nil)
        exec("CREATE INDEX IF NOT EXISTS idx_notes_position ON notes(position ASC);", bind: nil)
    }

    /// Additive schema migrations, versioned via `PRAGMA user_version`. Runs on
    /// every launch but is a no-op once the DB is up to date. A fresh DB starts
    /// at version 0, so it takes the same `ALTER TABLE` path as an upgrade —
    /// one code path, no CREATE/ALTER divergence.
    ///
    /// Each column is added only if it's missing (checked via `PRAGMA
    /// table_info`), and `user_version` is bumped **only once every required
    /// column is present**. So a migration interrupted partway (e.g. an `ALTER`
    /// failing on a full disk) leaves the version unbumped and *heals* on the
    /// next launch instead of either deadlocking on "duplicate column name" or
    /// marking a half-migrated DB done — which would break every later
    /// insert/reload with "no such column".
    ///
    /// v1: summary columns (summary, actionItems JSON, summaryGeneratedAt).
    /// v2: notes column.
    /// v3: dictionary_entries table (created in `createSchema`; this step only
    ///     records the version bump — the data import is a separate one-shot
    ///     UserDefaults flag, see `migrateLegacyDictionaryIfNeeded`).
    /// v4: styles table (created in `createSchema`; bump-only, like v3; presets
    ///     are seeded via a separate one-shot flag, see `seedBuiltInStylesIfNeeded`).
    ///
    /// Each version is an independent, self-committing step: it adds only its
    /// missing columns, then bumps `user_version` **only once they're all
    /// present** — a step interrupted partway (e.g. an `ALTER` failing on a full
    /// disk) leaves the version unbumped and `return`s, so the whole sequence
    /// retries and heals on the next launch instead of half-migrating.
    /// The version `migrateSchema` brings a DB up to. The loaders name columns
    /// from this version, so anything short of it means the loaded arrays can't
    /// be trusted — see `schemaIsCurrent`.
    public nonisolated static let latestSchemaVersion: Int32 = LibrarySchema.version

    /// False when a migration step failed and the DB is behind
    /// `latestSchemaVersion`. **Every one-shot migration guards on this**: they
    /// filter the in-memory arrays, which a stale schema leaves empty (the
    /// loaders' `SELECT` names a column the DB doesn't have and returns no
    /// rows), and then set a UserDefaults flag that never runs again — so
    /// running one against an unloaded store would permanently skip real work
    /// (a user's per-transcript notes, say) while reporting success.
    public private(set) var schemaIsCurrent = false

    private func migrateSchema() {
        guard db != nil else { return }
        var version: Int32 = 0
        forEachRow("PRAGMA user_version;") { stmt in version = sqlite3_column_int(stmt, 0) }

        if version < 1 {
            guard addColumns([("summary", "TEXT"), ("actionItems", "TEXT"), ("summaryGeneratedAt", "REAL")]) else {
                log.error("Schema v1 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 1;", bind: nil)
            log.notice("Migrated schema to v1 (summary columns).")
            version = 1
        }

        if version < 2 {
            guard addColumns([("notes", "TEXT")]) else {
                log.error("Schema v2 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 2;", bind: nil)
            log.notice("Migrated schema to v2 (notes column).")
            version = 2
        }

        if version < 3 {
            // No DDL: `dictionary_entries` is created idempotently in
            // `createSchema`. This step only records the version so the
            // migration sequence stays monotonic for future changes.
            exec("PRAGMA user_version = 3;", bind: nil)
            log.notice("Migrated schema to v3 (dictionary_entries table).")
            version = 3
        }

        if version < 4 {
            // No DDL: `styles` is created idempotently in `createSchema`. Like
            // v3, this step only records the version bump.
            exec("PRAGMA user_version = 4;", bind: nil)
            log.notice("Migrated schema to v4 (styles table).")
            version = 4
        }

        if version < 5 {
            guard addColumns([("styleName", "TEXT")]) else {
                log.error("Schema v5 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 5;", bind: nil)
            log.notice("Migrated schema to v5 (styleName column).")
            version = 5
        }

        if version < 6 {
            guard addColumns([("styleID", "TEXT")]) else {
                log.error("Schema v6 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 6;", bind: nil)
            log.notice("Migrated schema to v6 (styleID column).")
            version = 6
        }

        if version < 7 {
            // No DDL: `notes` is created idempotently in `createSchema`. Like
            // v3/v4, this step only records the version bump.
            exec("PRAGMA user_version = 7;", bind: nil)
            log.notice("Migrated schema to v7 (notes table).")
            version = 7
        }

        if version < 8 {
            // Sticky size columns. A fresh DB already has them from
            // `createSchema`; a v7 DB (the notes table's first cut) gets them
            // ALTERed in here.
            guard addColumns([("pinW", "REAL"), ("pinH", "REAL")], to: "notes") else {
                log.error("Schema v8 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 8;", bind: nil)
            log.notice("Migrated schema to v8 (sticky size columns).")
            version = 8
        }

        if version < 9 {
            // Rich-text blob for notes (bold/italic/underline + link runs).
            guard addColumns([("richText", "BLOB")], to: "notes") else {
                log.error("Schema v9 migration incomplete; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("PRAGMA user_version = 9;", bind: nil)
            log.notice("Migrated schema to v9 (note rich text).")
            version = 9
        }

        if version < 10 {
            // Pin/stick split. `pinned` used to mean "on screen as a sticky";
            // from here it means "favourite", and the new `stuck` carries the
            // sticky. Seeding `stuck` from `pinned` therefore leaves every
            // existing sticky both stuck AND pinned — which is exactly what the
            // auto-pin rule says it should be, so no row needs correcting.
            //
            // **This step must be all-or-nothing**, which is why it's the first
            // one wrapped in a transaction. The backfill is a one-time read of
            // `pinned` as if it still meant "stuck": if the column landed but
            // the backfill or the version bump didn't, the *next launch* would
            // re-run it over a session's worth of the user's own pin and stick
            // choices — popping every favourite onto the screen and taking down
            // any sticky they'd deliberately unpinned. A whole session sits
            // between the failure and the retry, so "nothing can have diverged"
            // is not true here. SQLite DDL and `PRAGMA user_version` are both
            // transactional, so one commit covers all three.
            let hadStuckAlready = existingColumns(of: "notes").contains("stuck")
            let migrated = withTransaction {
                guard addColumns([("stuck", "INTEGER NOT NULL DEFAULT 0")], to: "notes") else { return false }
                // Belt and braces against a partial state written by an earlier
                // build of this migration: if the column was already there, we
                // can't tell a pre-upgrade `pinned` from a post-upgrade one, and
                // silently losing stickies beats overwriting deliberate choices.
                if !hadStuckAlready {
                    guard exec("UPDATE notes SET stuck = pinned;", bind: nil) else { return false }
                }
                return exec("PRAGMA user_version = 10;", bind: nil)
            }
            guard migrated else {
                log.error("Schema v10 migration rolled back; leaving user_version at \(version) to retry next launch.")
                return
            }
            log.notice("Migrated schema to v10 (pin/stick split).")
            version = 10
        }

        if version < 11 {
            // Transcripts join the pin (importance) lifecycle. (The "no `stuck`
            // counterpart, since a document isn't something you put on screen"
            // reasoning this comment used to carry was reversed on 2026-08-30 —
            // see v14. This step itself is unchanged and must stay that way.)
            let migrated = withTransaction {
                guard addColumns([("pinned", "INTEGER NOT NULL DEFAULT 0")]) else { return false }
                return exec("PRAGMA user_version = 11;", bind: nil)
            }
            guard migrated else {
                log.error("Schema v11 migration rolled back; leaving user_version at \(version) to retry next launch.")
                return
            }
            log.notice("Migrated schema to v11 (pinned transcripts).")
            version = 11
        }

        if version < 12 {
            // Call captures shipped before there was a source for them: they
            // were stored as `.dictation` with a "Call — App, time" title (the
            // v1 gap). Reclassify them so they land in Documents with the rest
            // of the long-form material.
            //
            // The predicate is deliberately narrow. `addDictation` never sets
            // `durationSec` (it's nil on every dictation ever written), while a
            // call capture always does — so the duration, not the title, is the
            // real discriminator; the title prefix is a second lock. A user
            // whose dictation happens to start "Call — " is left alone because
            // it has no duration.
            let migrated = withTransaction {
                guard exec("""
                UPDATE transcripts SET source = 'call'
                WHERE source = 'dictation' AND durationSec IS NOT NULL
                  AND fileName IS NULL AND title LIKE 'Call — %';
                """, bind: nil) else { return false }
                return exec("PRAGMA user_version = 12;", bind: nil)
            }
            guard migrated else {
                log.error("Schema v12 migration rolled back; leaving user_version at \(version) to retry next launch.")
                return
            }
            log.notice("Migrated schema to v12 (call transcripts get their own source).")
            version = 12
        }

        if version < 13 {
            // Styles gain a guard profile. Defaulting to 'reshape' in SQL is the
            // safe direction: an existing row — including a user's own style —
            // comes out on the STRICT guard, and only `Style.seededPresets` ever
            // hands out the looser 'extract'. See StyleGuard.Profile.
            guard addColumns([("guardProfile", "TEXT NOT NULL DEFAULT 'reshape'")], to: "styles") else {
                log.error("Schema v13 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 13;", bind: nil) else { return }
            log.notice("Migrated schema to v13 (styles carry a guard profile).")
            version = 13
        }

        if version < 14 {
            // Documents join the on-screen lifecycle: "pin" (the UI's word for
            // stuck, now that the importance lifecycle is gone) applies to
            // documents as well as notes.
            //
            // A plain column add with no backfill — deliberately. `pinned` (v11)
            // is sitting right there holding nothing, and seeding from it would
            // have been one line, but that column was written under the *old*
            // meaning by builds that had a pin-the-favourite feature; a user who
            // favourited ten documents would find all ten thrown onto their
            // screen at once. Nothing on screen unless the user puts it there.
            guard addColumns([("stuck", "INTEGER NOT NULL DEFAULT 0")]) else {
                log.error("Schema v14 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 14;", bind: nil) else { return }
            log.notice("Migrated schema to v14 (documents can go on screen).")
            version = 14
        }

        if version < 15 {
            // Tasks are back. The five task columns have been in the table
            // since v7 and never left; the one thing missing is a way to say
            // "due on Friday" without a time.
            guard addColumns([("dueAllDay", "INTEGER NOT NULL DEFAULT 0")], to: "notes") else {
                log.error("Schema v15 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 15;", bind: nil) else { return }
            log.notice("Migrated schema to v15 (tasks can be due on a day).")
            version = 15
        }

        if version < 16 {
            // Sync bookkeeping (see Sync/SyncStore.swift). Two tables that hold
            // nothing of the user's: what the server last had for each row, and
            // the sync engine's saved state. Both are created idempotently and
            // both are safe to empty, which is what turning sync off does.
            let created = withTransaction {
                // The tick gets its own time, so sync can keep a tick and a
                // text edit made on two devices (see `Note.doneChangedAt`).
                guard addColumns([("doneChangedAt", "REAL")], to: "notes") else { return false }
                guard exec("""
                CREATE TABLE IF NOT EXISTS sync_records (
                    recordName TEXT PRIMARY KEY,
                    recordType TEXT NOT NULL,
                    systemFields BLOB,
                    contentHash TEXT,
                    localHash TEXT,
                    modifiedAt REAL
                );
                """, bind: nil) else { return false }
                guard exec("""
                CREATE TABLE IF NOT EXISTS sync_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    data BLOB NOT NULL
                );
                """, bind: nil) else { return false }
                return exec("PRAGMA user_version = 16;", bind: nil)
            }
            guard created else {
                log.error("Schema v16 migration rolled back; leaving user_version at \(version) to retry next launch.")
                return
            }
            log.notice("Migrated schema to v16 (sync bookkeeping).")
            version = 16
        }

        if version < 17 {
            // Notes learn where they came from (the recorder, the phone) and
            // can carry a spoken meeting waiting for a yes.
            guard addColumns([("origin", "TEXT NOT NULL DEFAULT 'typed'"), ("originDetail", "TEXT"),
                              ("rawText", "TEXT"), ("durationSec", "REAL"),
                              ("eventState", "TEXT"), ("eventStart", "REAL"), ("eventEnd", "REAL"),
                              ("eventAllDay", "INTEGER NOT NULL DEFAULT 0")], to: "notes") else {
                log.error("Schema v17 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 17;", bind: nil) else { return }
            log.notice("Migrated schema to v17 (note origin and spoken meetings).")
            version = 17
        }

        if version < 18 {
            // What the iPhone app needs on a note before it adopts the shared
            // library: tags, and a summary on a spoken note.
            guard addColumns([
                ("tags", "TEXT"),
                ("summary", "TEXT"),
                ("actionItems", "TEXT"),
                ("summaryGeneratedAt", "REAL"),
            ], to: "notes") else {
                log.error("Schema v18 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 18;", bind: nil) else { return }
            log.notice("Migrated schema to v18 (tags and summaries on notes).")
            version = 18
        }

        if version < 19 {
            // Recently Deleted: a note waits in a bin before it is really gone.
            guard addColumns([("deletedAt", "REAL"), ("trashChangedAt", "REAL")], to: "notes") else {
                log.error("Schema v19 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 19;", bind: nil) else { return }
            log.notice("Migrated schema to v19 (Recently Deleted).")
            version = 19
        }

        if version < 20 {
            // The bin holds dictations and documents too.
            guard addColumns([("deletedAt", "REAL"), ("trashChangedAt", "REAL")], to: "transcripts") else {
                log.error("Schema v20 column add failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            guard exec("PRAGMA user_version = 20;", bind: nil) else { return }
            log.notice("Migrated schema to v20 (dictations and documents in the bin).")
            version = 20
        }

        if version < 21 {
            // Repair. Found on Hendri's own library, 2026-11-21: its v16 ran
            // during early branch tests, before `doneChangedAt` was added to
            // that step, so the column never arrived and every note insert
            // failed. Every column the later steps add is checked again here;
            // `addColumns` only adds what is missing, so on a library that
            // took the steps as released this does nothing.
            guard addColumns([
                ("doneChangedAt", "REAL"), ("dueAllDay", "INTEGER NOT NULL DEFAULT 0"),
                ("origin", "TEXT NOT NULL DEFAULT 'typed'"), ("originDetail", "TEXT"),
                ("rawText", "TEXT"), ("durationSec", "REAL"),
                ("eventState", "TEXT"), ("eventStart", "REAL"), ("eventEnd", "REAL"),
                ("eventAllDay", "INTEGER NOT NULL DEFAULT 0"),
                ("tags", "TEXT"), ("summary", "TEXT"), ("actionItems", "TEXT"), ("summaryGeneratedAt", "REAL"),
                ("deletedAt", "REAL"), ("trashChangedAt", "REAL"),
            ], to: "notes"),
            addColumns([("deletedAt", "REAL"), ("trashChangedAt", "REAL")], to: "transcripts") else {
                log.error("Schema v21 repair failed; leaving user_version at \(version) to retry next launch.")
                return
            }
            exec("""
            CREATE TABLE IF NOT EXISTS sync_records (
                recordName TEXT PRIMARY KEY, recordType TEXT NOT NULL, systemFields BLOB,
                contentHash TEXT, localHash TEXT, modifiedAt REAL
            );
            """, bind: nil)
            exec("CREATE TABLE IF NOT EXISTS sync_state (id INTEGER PRIMARY KEY CHECK (id = 1), data BLOB NOT NULL);", bind: nil)
            guard exec("PRAGMA user_version = 21;", bind: nil) else { return }
            log.notice("Migrated schema to v21 (repair: columns a test run had skipped).")
            version = 21
        }

        schemaIsCurrent = version == Self.latestSchemaVersion
    }

    /// Run `body` inside a transaction, committing only if it returns true.
    /// Used by migration steps that must not land halfway — see v10.
    func withTransaction(_ body: () -> Bool) -> Bool {
        guard exec("BEGIN IMMEDIATE;", bind: nil) else { return false }
        guard body() else {
            exec("ROLLBACK;", bind: nil)
            return false
        }
        guard exec("COMMIT;", bind: nil) else {
            exec("ROLLBACK;", bind: nil)
            return false
        }
        return true
    }

    /// Add each column to `table` only if it's missing (idempotent, so a
    /// retried migration doesn't fail on "duplicate column name"). Returns true
    /// only when every requested column is present afterward. Names/types are
    /// code literals, not user input — safe to inline.
    private func addColumns(_ columns: [(name: String, type: String)], to table: String = "transcripts") -> Bool {
        let existing = existingColumns(of: table)
        var allAdded = true
        for column in columns where !existing.contains(column.name) {
            if !exec("ALTER TABLE \(table) ADD COLUMN \(column.name) \(column.type);", bind: nil) {
                allAdded = false
            }
        }
        return allAdded
    }

    /// Column names currently present on a table, via `PRAGMA table_info` (name
    /// is column index 1). Used to make `ALTER TABLE ADD COLUMN` idempotent.
    private func existingColumns(of table: String, schema: String = "main") -> Set<String> {
        var names: Set<String> = []
        forEachRow("PRAGMA \(schema).table_info(\(table));") { stmt in
            if let name = Self.columnText(stmt, 1) { names.insert(name) }
        }
        return names
    }

    // NOTE: `INSERT OR REPLACE` writes every column, so calling this with an
    // already-stored `id` overwrites its summary, notes AND the retired pinned
    // column with the passed Transcript's values (nil/empty/false for a freshly
    // built one). Safe today — every `add()` path mints a new UUID, and those
    // fields are written via `updateSummary` / `updateNotes` (UPDATE, not
    // insert). A future "edit/re-save" path must NOT round-trip an
    // existing row through `add()`/`insert()` or it will wipe them; add a
    // dedicated update instead. **Keep this list in step with the columns** —
    // a field that's silently not written here is a field that vanishes.
    @discardableResult
    func insert(_ t: Transcript) -> Bool {
        exec("""
        INSERT OR REPLACE INTO transcripts
        (id, createdAt, source, title, text, rawText, fileName, sourcePath, durationSec, summary, actionItems, summaryGeneratedAt, notes, styleName, styleID, pinned, stuck, deletedAt, trashChangedAt)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """) { stmt in
            sqlite3_bind_text(stmt, 1, t.id.uuidString, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, t.createdAt.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, t.source.rawValue, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, t.title, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, t.text, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, t.rawText, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalText(stmt, 7, t.fileName)
            self.bindOptionalText(stmt, 8, t.sourcePath)
            if let d = t.durationSec { sqlite3_bind_double(stmt, 9, d) } else { sqlite3_bind_null(stmt, 9) }
            self.bindOptionalText(stmt, 10, t.summary)
            self.bindOptionalText(stmt, 11, Self.encodeActionItems(t.actionItems))
            if let g = t.summaryGeneratedAt { sqlite3_bind_double(stmt, 12, g.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, 12) }
            self.bindOptionalText(stmt, 13, t.notes.isEmpty ? nil : t.notes)
            self.bindOptionalText(stmt, 14, t.styleName)
            self.bindOptionalText(stmt, 15, t.styleID)
            sqlite3_bind_int(stmt, 16, t.pinned ? 1 : 0)
            sqlite3_bind_int(stmt, 17, t.stuck ? 1 : 0)
            self.bindOptionalDate(stmt, 18, t.deletedAt)
            self.bindOptionalDate(stmt, 19, t.trashChangedAt)
        }
    }

    private func reload() {
        var rows: [Transcript] = []
        var binned: [Transcript] = []
        forEachRow("""
        SELECT id, createdAt, source, title, text, rawText, fileName, sourcePath, durationSec, summary, actionItems, summaryGeneratedAt, notes, styleName, styleID, pinned, stuck, deletedAt, trashChangedAt
        FROM transcripts ORDER BY createdAt DESC, id DESC;
        """) { stmt in
            guard let idStr = Self.columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return }
            let source = TranscriptSource(rawValue: Self.columnText(stmt, 2) ?? "") ?? .dictation
            let duration: Double? = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 8)
            let generatedAt: Date? = sqlite3_column_type(stmt, 11) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
            var t = Transcript(
                id: id,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                source: source,
                title: Self.columnText(stmt, 3) ?? "",
                text: Self.columnText(stmt, 4) ?? "",
                rawText: Self.columnText(stmt, 5) ?? "",
                fileName: Self.columnText(stmt, 6),
                sourcePath: Self.columnText(stmt, 7),
                durationSec: duration,
                summary: Self.columnText(stmt, 9),
                actionItems: Self.decodeActionItems(Self.columnText(stmt, 10)),
                summaryGeneratedAt: generatedAt,
                notes: Self.columnText(stmt, 12) ?? "",
                styleName: Self.columnText(stmt, 13),
                styleID: Self.columnText(stmt, 14),
                pinned: sqlite3_column_int(stmt, 15) != 0,
                stuck: sqlite3_column_int(stmt, 16) != 0
            )
            t.deletedAt = Self.columnDate(stmt, 17)
            t.trashChangedAt = Self.columnDate(stmt, 18)
            if t.isTrashed { binned.append(t) } else { rows.append(t) }
        }
        transcripts = rows
        trashedTranscripts = Self.byBinnedTime(binned)
    }

    /// Hydrate `dictionaryEntries` from the `dictionary_entries` table in apply
    /// order. `position` drives the ORDER BY; the array index is the effective
    /// position afterward (see the CRUD note), so it isn't read into the struct.
    private func reloadDictionary() {
        var rows: [DictionaryEntry] = []
        forEachRow("""
        SELECT id, phrase, replacement, caseSensitive
        FROM dictionary_entries ORDER BY position ASC;
        """) { stmt in
            guard let idStr = Self.columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return }
            rows.append(DictionaryEntry(
                id: id,
                phrase: Self.columnText(stmt, 1) ?? "",
                replacement: Self.columnText(stmt, 2) ?? "",
                caseSensitive: sqlite3_column_int(stmt, 3) != 0
            ))
        }
        dictionaryEntries = rows
    }

    /// Hydrate `notes` from the `notes` table in position order. (Named
    /// `reloadNotesTable` to avoid colliding with the transcript-notes column
    /// vocabulary — `updateNotes(id:notes:)` writes a transcript's free-text
    /// notes, an unrelated concept.)
    func reloadNotesTable() {
        var rows: [Note] = []
        var binned: [Note] = []
        // The id breaks a tie in position, so the order cannot change between
        // launches if two rows ever share one.
        forEachRow("SELECT \(NoteRow.columns) FROM notes ORDER BY position ASC, id ASC;") { stmt in
            guard let note = NoteRow.decode(stmt) else { return }
            if note.isTrashed { binned.append(note) } else { rows.append(note) }
        }
        notes = rows
        trashedNotes = Self.byBinnedTime(binned)
    }

    /// Hydrate `styles` from the `styles` table in display order.
    private func reloadStyles() {
        var rows: [Style] = []
        forEachRow("""
        SELECT id, name, prompt, activationApps, isBuiltIn, guardProfile
        FROM styles ORDER BY position ASC;
        """) { stmt in
            guard let idStr = Self.columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return }
            rows.append(Style(
                id: id,
                name: Self.columnText(stmt, 1) ?? "",
                prompt: Self.columnText(stmt, 2) ?? "",
                activationApps: Self.decodeApps(Self.columnText(stmt, 3)),
                isBuiltIn: sqlite3_column_int(stmt, 4) != 0,
                // An unrecognized value falls back to the STRICT profile — a
                // corrupt or future-written row must never decode looser.
                guardProfile: StyleGuard.Profile(rawValue: Self.columnText(stmt, 5) ?? "") ?? .reshape
            ))
        }
        styles = rows
    }

    // MARK: - Backup, export, import
    //
    // One file format for all three: a verified copy of this database. A backup
    // is that file in a folder the user chose; an export is the same file
    // through a save panel; an import merges such a file back in.

    /// Row counts straight from the database, not from the published arrays.
    /// Those are empty when a migration left the schema behind, and a backup
    /// checked against empty arrays would "verify" a copy of nothing.
    public func liveCounts() -> LibraryCounts {
        var counts = LibraryCounts()
        forEachRow("SELECT COUNT(*) FROM transcripts;") { counts.transcripts = Int(sqlite3_column_int64($0, 0)) }
        forEachRow("SELECT COUNT(*) FROM notes;") { counts.notes = Int(sqlite3_column_int64($0, 0)) }
        forEachRow("SELECT COUNT(*) FROM dictionary_entries;") { counts.dictionaryEntries = Int(sqlite3_column_int64($0, 0)) }
        forEachRow("SELECT COUNT(*) FROM styles;") { counts.styles = Int(sqlite3_column_int64($0, 0)) }
        return counts
    }

    /// Write a verified copy of the whole library to `destination`.
    ///
    /// **SQLite's online backup, never a file copy**: the app may be mid-write,
    /// and a `cp` of a live database can capture a torn page that only fails on
    /// the day it is restored (the lesson `Tools/backup-db.sh` recorded). The
    /// copy lands beside the destination as `.partial`, is checked (integrity,
    /// then row counts equal to the live library) and only then moved into
    /// place, so the folder never holds a file that has not passed.
    @discardableResult
    public func backup(to destination: URL) throws -> LibraryCounts {
        guard let db else { throw LibraryBackupError.noDatabase }
        let fm = FileManager.default
        let partial = destination.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)

        var dest: OpaquePointer?
        guard sqlite3_open_v2(partial.path, &dest, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let why = dest.map { String(cString: sqlite3_errmsg($0)) } ?? "could not create the file"
            sqlite3_close(dest)
            try? fm.removeItem(at: partial)
            throw LibraryBackupError.copyFailed(why)
        }
        var rc = SQLITE_ERROR
        if let handle = sqlite3_backup_init(dest, "main", db, "main") {
            rc = sqlite3_backup_step(handle, -1)
            sqlite3_backup_finish(handle)
        }
        let why = String(cString: sqlite3_errmsg(dest))
        // The live library uses write-ahead logging and the copy inherits
        // that mark. A backup must be one file that opens anywhere, with no
        // `-wal` and `-shm` beside it in the user's folder, so the copy goes
        // back to a plain journal before it is closed.
        if rc == SQLITE_DONE { sqlite3_exec(dest, "PRAGMA journal_mode = DELETE;", nil, nil, nil) }
        sqlite3_close(dest)
        guard rc == SQLITE_DONE else {
            try? fm.removeItem(at: partial)
            throw LibraryBackupError.copyFailed(why)
        }

        let live = liveCounts()
        do {
            let copied = try Self.verifiedCounts(at: partial)
            guard copied == live else {
                throw LibraryBackupError.verificationFailed("its row counts differ from the library")
            }
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        // Swap, never remove-then-move: an export over an existing file must
        // not be able to lose the old file and the new one both. If the swap
        // fails the verified `.partial` is left where it is, so the copy is
        // not thrown away with the error.
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: partial)
            } else {
                try fm.moveItem(at: partial, to: destination)
            }
        } catch {
            throw LibraryBackupError.copyFailed(error.localizedDescription)
        }
        return live
    }

    /// Open a library file read-only, run SQLite's integrity check, and count
    /// its rows. Throws when the file is not a healthy Shhhcribble library.
    public nonisolated static func verifiedCounts(at url: URL) throws -> LibraryCounts {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw LibraryBackupError.verificationFailed("it could not be opened")
        }
        defer { sqlite3_close(handle) }
        guard scalarText(handle, "PRAGMA integrity_check;") == "ok" else {
            throw LibraryBackupError.verificationFailed("the integrity check failed")
        }
        guard let transcripts = scalarInt(handle, "SELECT COUNT(*) FROM transcripts;"),
              let notes = scalarInt(handle, "SELECT COUNT(*) FROM notes;"),
              let dictionary = scalarInt(handle, "SELECT COUNT(*) FROM dictionary_entries;"),
              let styles = scalarInt(handle, "SELECT COUNT(*) FROM styles;") else {
            throw LibraryBackupError.verificationFailed("a table is missing")
        }
        return LibraryCounts(transcripts: transcripts, notes: notes, dictionaryEntries: dictionary, styles: styles)
    }

    /// Add everything in the library file at `source` that this library does
    /// not already have. **Never overwrites and never deletes**: a row whose id
    /// is already here is left exactly as it is, so importing the same file
    /// twice adds nothing, and on an empty library this is a full restore.
    ///
    /// The file is treated as untrusted. It is copied to a temp folder first,
    /// and the *copy* is brought up to the current schema (by opening it as a
    /// store, which runs the migration ladder). The user's own file is never
    /// written to. Rows are then copied by SQL inside one transaction; a
    /// failure anywhere changes nothing.
    ///
    /// Three deliberate adjustments on the way in:
    /// - `stuck` is cleared. Nothing goes on screen unless the user puts it
    ///   there (the v14 rule); a restore must not throw old stickies up.
    /// - Imported styles get the strict guard profile. The looser one is
    ///   code-owned (see `StyleGuard.Profile`) and a file must not be able to
    ///   hand it out.
    /// - Built-in styles are skipped (they come from code), and a dictionary
    ///   entry or style that matches one already here by content is skipped, so
    ///   the seeded examples do not double.
    @discardableResult
    public func mergeLibrary(from source: URL) throws -> MergeReport {
        guard db != nil, schemaIsCurrent else { throw LibraryBackupError.noDatabase }
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("shhhcribble-import-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            throw LibraryBackupError.unreadable(error.localizedDescription)
        }
        defer { try? fm.removeItem(at: tempDir) }
        let copy = tempDir.appendingPathComponent("incoming.sqlite")
        do {
            // Resolve links first: `copyItem` copies a symlink as a symlink,
            // and the "copy" would then be the user's own file, migrated in
            // place.
            let resolved = source.resolvingSymlinksInPath()
            try fm.copyItem(at: resolved, to: copy)
            // A library copied by hand while its app was running keeps its
            // newest rows in a `-wal` file beside it. Bring that along, or
            // the import would quietly leave those rows out.
            let log = URL(fileURLWithPath: resolved.path + "-wal")
            if fm.fileExists(atPath: log.path) {
                try fm.copyItem(at: log, to: URL(fileURLWithPath: copy.path + "-wal"))
            }
        } catch {
            throw LibraryBackupError.unreadable(error.localizedDescription)
        }

        let version = try Self.schemaVersion(at: copy)
        guard version <= Self.latestSchemaVersion else { throw LibraryBackupError.newerVersion }

        // Bring the copy up to date. Scoped so its connection is closed before
        // the file is attached below.
        do {
            let incoming = TranscriptStore(path: copy.path)
            guard incoming.schemaIsCurrent else {
                throw LibraryBackupError.unreadable("it could not be brought up to date")
            }
        }

        guard exec("ATTACH DATABASE ? AS incoming;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, copy.path, -1, Self.SQLITE_TRANSIENT)
        }) else {
            throw LibraryBackupError.unreadable("it could not be opened")
        }
        defer { exec("DETACH DATABASE incoming;", bind: nil) }

        let before = liveCounts()
        var report = MergeReport()
        let merged = withTransaction {
            guard let transcripts = insertFromIncoming(
                table: "transcripts",
                overrides: ["stuck": "0"],
                filter: Self.newRowFilter(table: "transcripts")) else { return false }

            guard let notes = insertFromIncoming(
                table: "notes",
                overrides: ["stuck": "0",
                            "position": "\(before.notes) + ROW_NUMBER() OVER (ORDER BY src.position, src.id) - 1"],
                filter: Self.newRowFilter(table: "notes")) else { return false }

            guard let dictionary = insertFromIncoming(
                table: "dictionary_entries",
                overrides: ["position": "\(before.dictionaryEntries) + ROW_NUMBER() OVER (ORDER BY src.position, src.id) - 1"],
                filter: """
                \(Self.newRowFilter(table: "dictionary_entries"))
                AND NOT EXISTS (SELECT 1 FROM main.dictionary_entries d
                                WHERE d.phrase = src.phrase AND d.replacement = src.replacement)
                """) else { return false }

            guard let styles = insertFromIncoming(
                table: "styles",
                overrides: ["guardProfile": "'reshape'",
                            "isBuiltIn": "0",
                            "position": "\(before.styles) + ROW_NUMBER() OVER (ORDER BY src.position, src.id) - 1"],
                filter: """
                src.isBuiltIn = 0
                AND \(Self.newRowFilter(table: "styles"))
                AND NOT EXISTS (SELECT 1 FROM main.styles s
                                WHERE s.name = src.name AND s.prompt = src.prompt)
                """) else { return false }

            report = MergeReport(transcripts: transcripts, notes: notes,
                                 dictionaryEntries: dictionary, styles: styles)
            return true
        }
        guard merged else { throw LibraryBackupError.mergeFailed }

        reload()
        reloadDictionary()
        reloadStyles()
        reloadNotesTable()
        // The imported rows were numbered after every row here, binned ones
        // included, so live positions can have gaps that the next add would
        // land on. Close them, and let an old backup's long-expired bin go.
        renumberNotePositions(from: 0)
        purgeTrash()
        log.notice("Imported \(report.transcripts) transcripts, \(report.notes) notes, \(report.dictionaryEntries) dictionary entries, \(report.styles) styles.")
        return report
    }

    /// Copy rows from the attached `incoming` database into the same table
    /// here, returning how many were added (nil on failure).
    ///
    /// **The column list is read from the table, not written out by hand**, so
    /// a column added by a later migration is carried by import without anyone
    /// remembering to add it here. A hand-kept list is exactly how a field
    /// silently stops surviving a restore. `overrides` replaces a column's
    /// value with an SQL expression. Table and column names come from the
    /// schema and from code, never from the file's contents.
    private func insertFromIncoming(table: String, overrides: [String: String], filter: String) -> Int? {
        let incomingColumns = existingColumns(of: table, schema: "incoming")
        let columns = existingColumns(of: table).sorted()
            .filter { overrides[$0] != nil || incomingColumns.contains($0) }
        guard !columns.isEmpty else { return nil }
        let names = columns.joined(separator: ", ")
        // Ids are written in the app's own canonical form (upper case), so a
        // file cannot plant a second row for an id that is already here by
        // changing its case.
        let values = columns.map { $0 == "id" ? "UPPER(src.id)" : (overrides[$0] ?? "src.\($0)") }
            .joined(separator: ", ")
        // Plain INSERT, not OR IGNORE: the filter already leaves out rows that
        // are here, so the only thing OR IGNORE would add is silently dropping
        // a malformed row. A bad row must fail the whole import instead.
        guard exec("""
        INSERT INTO main.\(table) (\(names))
        SELECT \(values) FROM incoming.\(table) AS src WHERE \(filter);
        """, bind: nil) else { return nil }
        return Int(sqlite3_changes(db))
    }

    /// The rows of an incoming table that are new here: a well-formed UUID
    /// whose id, compared without regard to case, is not already in the
    /// library. A row with any other kind of id is left out, because the
    /// loaders skip it and it would sit in the table for good, unseen and
    /// undeletable, throwing the dense positions off.
    private static func newRowFilter(table: String) -> String {
        """
        length(src.id) = 36
        AND src.id GLOB '????????-????-????-????-????????????'
        AND NOT src.id GLOB '*[^0-9A-Fa-f-]*'
        AND UPPER(src.id) NOT IN (SELECT UPPER(id) FROM main.\(table))
        """
    }

    /// `PRAGMA user_version` of a library file, after checking it is an SQLite
    /// database that has a `transcripts` table at all.
    public nonisolated static func schemaVersion(at url: URL) throws -> Int32 {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw LibraryBackupError.unreadable("it could not be opened")
        }
        defer { sqlite3_close(handle) }
        guard scalarInt(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'transcripts';") == 1 else {
            throw LibraryBackupError.unreadable("it has no transcripts")
        }
        guard let version = scalarInt(handle, "PRAGMA user_version;") else {
            throw LibraryBackupError.unreadable("its version could not be read")
        }
        return Int32(version)
    }

    private nonisolated static func scalarInt(_ handle: OpaquePointer?, _ sql: String) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private nonisolated static func scalarText(_ handle: OpaquePointer?, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    // MARK: - Low-level helpers

    /// Prepare, bind, step-to-done, finalize. Returns true on SQLITE_DONE.
    @discardableResult
    func exec(_ sql: String, bind: ((OpaquePointer?) -> Void)?, expectRow: Bool = false) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log.error("prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        let rc = sqlite3_step(stmt)
        if expectRow && rc == SQLITE_ROW { return true }
        if rc != SQLITE_DONE {
            log.error("step failed (rc \(rc)): \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        return true
    }

    /// Returns false when the statement couldn't even be prepared — which for a
    /// loader means "no rows" and "the table wouldn't answer" are the same
    /// silence, and an intact library reads as empty. Callers that populate a
    /// `@Published` array check it so the failure is at least in the log.
    @discardableResult
    func forEachRow(_ sql: String, _ handle: (OpaquePointer?) -> Void) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log.error("prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { handle(stmt) }
        return true
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, Self.SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer?, _ index: Int32, _ value: Double?) {
        if let value { sqlite3_bind_double(stmt, index, value) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private func bindOptionalDate(_ stmt: OpaquePointer?, _ index: Int32, _ value: Date?) {
        bindOptionalDouble(stmt, index, value?.timeIntervalSince1970)
    }

    private static func columnDate(_ stmt: OpaquePointer?, _ index: Int32) -> Date? {
        columnDouble(stmt, index).map { Date(timeIntervalSince1970: $0) }
    }

    func bindOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32, _ value: Data?) {
        if let value, !value.isEmpty {
            _ = value.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), Self.SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    static func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    static func columnDouble(_ stmt: OpaquePointer?, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }

    /// Action items are stored as a JSON array of strings in one TEXT column.
    /// An empty list encodes to `nil` (stored as SQL NULL) so "no summary yet"
    /// and "summary with no action items" stay distinguishable via `summary`.
    private static func encodeActionItems(_ items: [ActionItem]) -> String? {
        ActionItemCoding.encode(items)
    }

    /// Tolerant of the older bare-strings form. See `ActionItemCoding`.
    private static func decodeActionItems(_ json: String?) -> [ActionItem] {
        ActionItemCoding.decode(json)
    }

    /// A style's activation bundle IDs are stored as a JSON array in one TEXT
    /// column. Empty encodes to `"[]"` (the column's NOT NULL default), so an
    /// empty list and a missing value both decode to `[]`.
    private static func encodeApps(_ apps: [String]) -> String {
        guard let data = try? CanonicalJSON.encode(apps),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    private static func decodeApps(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let apps = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return apps
    }
}

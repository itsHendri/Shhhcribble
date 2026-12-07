import Foundation
import CryptoKit

/// The four kinds of row that sync. The raw value is the CloudKit record type.
public enum SyncKind: String, CaseIterable, Sendable {
    case note = "Note"
    case transcript = "Transcript"
    case dictionaryEntry = "DictionaryEntry"
    case style = "Style"
}

/// One field's value in the form that crosses devices.
public enum SyncValue: Equatable, Sendable {
    case string(String)
    /// Every number, a yes or no included (1 or 0). One number case on
    /// purpose: CloudKit hands numbers back untyped, and a value that came
    /// back as a different case would hash differently and look like a change.
    case double(Double)
    case data(Data)

    /// A stable text form, used only for hashing.
    var canonical: String {
        switch self {
        case .string(let s): return "s:" + s
        case .double(let d): return "d:" + String(d.bitPattern)
        case .data(let d):   return "b:" + d.base64EncodedString()
        }
    }
}

/// A row as sync sees it: its kind, its id, when it was last edited, and the
/// fields that travel. **This is the whole contract between the two apps.** A
/// field that is not listed in a `fields(of:)` function below never leaves the
/// device; that is how sticky state, alert state and file paths stay local.
public struct SyncRow: Equatable, Sendable {
    public var kind: SyncKind
    public var id: UUID
    public var modifiedAt: Date
    public var fields: [String: SyncValue]

    public init(kind: SyncKind, id: UUID, modifiedAt: Date, fields: [String: SyncValue]) {
        self.kind = kind
        self.id = id
        self.modifiedAt = modifiedAt
        self.fields = fields
    }

    /// CloudKit record names are the row's UUID in the app's canonical form.
    public var recordName: String { id.uuidString }

    /// A fingerprint of the fields that travel. Two rows with the same hash
    /// would upload identical records, so nothing needs sending. `modifiedAt`
    /// is deliberately not in it: a change of timestamp alone is not a change.
    public var contentHash: String { Self.hash(fields) }

    /// The hash without the bin fields. A row's edit time is stamped from
    /// this one, so putting something in the bin or taking it out is never
    /// an edit and never wins a conflict over a real change made elsewhere.
    public var editHash: String {
        Self.hash(fields.filter { $0.key != "deletedAt" && $0.key != "trashChangedAt" })
    }

    private static func hash(_ fields: [String: SyncValue]) -> String {
        let text = fields.keys.sorted().map { "\($0)=\(fields[$0]!.canonical)" }.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Turns library rows into `SyncRow`s and back.
public enum SyncMapper {

    // MARK: Notes

    public static func row(for note: Note) -> SyncRow {
        var f: [String: SyncValue] = [
            "text": .string(note.text),
            "createdAt": .double(note.createdAt.timeIntervalSince1970),
            "isTask": .double(note.isTask ? 1 : 0),
            "done": .double(note.done ? 1 : 0),
            "dueAllDay": .double(note.dueAllDay ? 1 : 0),
        ]
        if let v = note.richText { f["richText"] = .data(v) }
        if let v = note.completedAt { f["completedAt"] = .double(v.timeIntervalSince1970) }
        if let v = note.dueAt { f["dueAt"] = .double(v.timeIntervalSince1970) }
        if let v = note.doneChangedAt { f["doneChangedAt"] = .double(v.timeIntervalSince1970) }
        if let v = note.sourceTranscriptID { f["sourceTranscriptID"] = .string(v.uuidString) }
        if let v = note.sourceActionItem { f["sourceActionItem"] = .string(v) }
        f["origin"] = .string(note.origin.rawValue)
        if let v = note.originDetail { f["originDetail"] = .string(v) }
        if let v = note.rawText { f["rawText"] = .string(v) }
        if let v = note.durationSec { f["durationSec"] = .double(v) }
        if let v = note.eventState { f["eventState"] = .string(v.rawValue) }
        if let v = note.eventStart { f["eventStart"] = .double(v.timeIntervalSince1970) }
        if let v = note.eventEnd { f["eventEnd"] = .double(v.timeIntervalSince1970) }
        f["eventAllDay"] = .double(note.eventAllDay ? 1 : 0)
        if let json = TagCoding.encode(note.tags) { f["tags"] = .string(json) }
        // Where the note came from and what was heard. Missing from the
        // mapping until 2026-11-21, so the first sync wrote them back as
        // defaults on the phone and its raw words and lengths were lost.
        f["origin"] = .string(note.origin.rawValue)
        if let v = note.originDetail { f["originDetail"] = .string(v) }
        if let v = note.rawText { f["rawText"] = .string(v) }
        if let v = note.durationSec { f["durationSec"] = .double(v) }
        if let v = note.eventState { f["eventState"] = .string(v.rawValue) }
        if let v = note.eventStart { f["eventStart"] = .double(v.timeIntervalSince1970) }
        if let v = note.eventEnd { f["eventEnd"] = .double(v.timeIntervalSince1970) }
        f["eventAllDay"] = .double(note.eventAllDay ? 1 : 0)
        if let v = note.deletedAt { f["deletedAt"] = .double(v.timeIntervalSince1970) }
        if let v = note.trashChangedAt { f["trashChangedAt"] = .double(v.timeIntervalSince1970) }
        if let v = note.summary { f["summary"] = .string(v) }
        if !note.actionItems.isEmpty, let json = try? CanonicalJSON.encode(note.actionItems) { f["actionItems"] = .data(json) }
        if let v = note.summaryGeneratedAt { f["summaryGeneratedAt"] = .double(v.timeIntervalSince1970) }
        return SyncRow(kind: .note, id: note.id, modifiedAt: note.modifiedAt, fields: f)
    }

    /// Build the note a remote row describes, keeping what is device-local
    /// from `existing` (the sticky state, its frame, and whether this device
    /// has already alerted for the due time).
    ///
    /// **Rich text.** The Mac's styling is an archive the iPhone cannot read,
    /// so plain `text` is the truth. If the incoming text differs from the
    /// text this device's styling was made for, the styling is dropped rather
    /// than shown over words it no longer matches.
    public static func note(from row: SyncRow, existing: Note?) -> Note {
        var note = Note(id: row.id,
                        createdAt: date(row, "createdAt") ?? existing?.createdAt ?? row.modifiedAt,
                        modifiedAt: row.modifiedAt,
                        text: string(row, "text") ?? "")
        note.isTask = int(row, "isTask") == 1
        note.done = int(row, "done") == 1
        note.dueAllDay = int(row, "dueAllDay") == 1
        note.completedAt = date(row, "completedAt")
        note.dueAt = date(row, "dueAt")
        note.doneChangedAt = date(row, "doneChangedAt")
        note.sourceTranscriptID = string(row, "sourceTranscriptID").flatMap(UUID.init(uuidString:))
        note.sourceActionItem = string(row, "sourceActionItem")
        note.richText = data(row, "richText")
        note.origin = string(row, "origin").flatMap(NoteOrigin.init(rawValue:)) ?? .typed
        note.originDetail = string(row, "originDetail")
        note.rawText = string(row, "rawText")
        note.durationSec = double(row, "durationSec")
        note.eventState = string(row, "eventState").flatMap(NoteEventState.init(rawValue:))
        note.eventStart = date(row, "eventStart")
        note.eventEnd = date(row, "eventEnd")
        note.eventAllDay = int(row, "eventAllDay") == 1
        note.tags = TagCoding.decode(string(row, "tags"))
        note.origin = string(row, "origin").flatMap(NoteOrigin.init(rawValue:)) ?? .typed
        note.originDetail = string(row, "originDetail")
        note.rawText = string(row, "rawText")
        note.durationSec = double(row, "durationSec")
        note.eventState = string(row, "eventState").flatMap(NoteEventState.init(rawValue:))
        note.eventStart = date(row, "eventStart")
        note.eventEnd = date(row, "eventEnd")
        note.eventAllDay = int(row, "eventAllDay") == 1
        note.deletedAt = date(row, "deletedAt")
        note.trashChangedAt = date(row, "trashChangedAt")
        note.summary = string(row, "summary")
        note.actionItems = data(row, "actionItems").flatMap { try? JSONDecoder().decode([ActionItem].self, from: $0) } ?? []
        note.summaryGeneratedAt = date(row, "summaryGeneratedAt")
        if let existing {
            // Facts about how the note was made never change once set. A
            // record from a build that did not send them must not wipe them
            // here: keep what this device has.
            if row.fields["origin"] == nil { note.origin = existing.origin }
            if row.fields["originDetail"] == nil { note.originDetail = existing.originDetail }
            if row.fields["rawText"] == nil { note.rawText = existing.rawText }
            if row.fields["durationSec"] == nil { note.durationSec = existing.durationSec }
            // A note that arrives in the bin leaves the screen here too.
            note.stuck = note.isTrashed ? false : existing.stuck
            note.pinned = existing.pinned
            note.pinX = existing.pinX; note.pinY = existing.pinY
            note.pinW = existing.pinW; note.pinH = existing.pinH
            // A new due time re-arms the alert on this device too.
            note.reminderFiredAt = existing.dueAt == note.dueAt ? existing.reminderFiredAt : nil
        }
        return note
    }

    // MARK: Transcripts

    public static func row(for t: Transcript, modifiedAt: Date) -> SyncRow {
        var f: [String: SyncValue] = [
            "createdAt": .double(t.createdAt.timeIntervalSince1970),
            "source": .string(t.source.rawValue),
            "title": .string(t.title),
            "text": .string(t.text),
            "rawText": .string(t.rawText),
        ]
        if let v = t.fileName { f["fileName"] = .string(v) }
        if let v = t.durationSec { f["durationSec"] = .double(v) }
        if let v = t.summary { f["summary"] = .string(v) }
        if !t.actionItems.isEmpty, let json = try? CanonicalJSON.encode(t.actionItems) { f["actionItems"] = .data(json) }
        if let v = t.summaryGeneratedAt { f["summaryGeneratedAt"] = .double(v.timeIntervalSince1970) }
        if let v = t.styleName { f["styleName"] = .string(v) }
        if let v = t.styleID { f["styleID"] = .string(v) }
        if let v = t.deletedAt { f["deletedAt"] = .double(v.timeIntervalSince1970) }
        if let v = t.trashChangedAt { f["trashChangedAt"] = .double(v.timeIntervalSince1970) }
        return SyncRow(kind: .transcript, id: t.id, modifiedAt: modifiedAt, fields: f)
    }

    public static func transcript(from row: SyncRow, existing: Transcript?) -> Transcript? {
        guard let source = string(row, "source").flatMap(TranscriptSource.init(rawValue:)) else { return nil }
        var t = Transcript(id: row.id,
                           createdAt: date(row, "createdAt") ?? existing?.createdAt ?? row.modifiedAt,
                           source: source,
                           title: string(row, "title") ?? "",
                           text: string(row, "text") ?? "",
                           rawText: string(row, "rawText") ?? "")
        t.fileName = string(row, "fileName")
        t.durationSec = double(row, "durationSec")
        t.summary = string(row, "summary")
        t.actionItems = data(row, "actionItems").flatMap { try? JSONDecoder().decode([ActionItem].self, from: $0) } ?? []
        t.summaryGeneratedAt = date(row, "summaryGeneratedAt")
        t.styleName = string(row, "styleName")
        t.styleID = string(row, "styleID")
        t.deletedAt = date(row, "deletedAt")
        t.trashChangedAt = date(row, "trashChangedAt")
        if let existing {
            // Device-local: where the source file was on this Mac, and whether
            // it is on this screen.
            t.sourcePath = existing.sourcePath
            t.stuck = t.isTrashed ? false : existing.stuck
            t.pinned = existing.pinned
            t.notes = existing.notes
        }
        return t
    }

    // MARK: Dictionary and styles

    public static func row(for entry: DictionaryEntry, modifiedAt: Date) -> SyncRow {
        SyncRow(kind: .dictionaryEntry, id: entry.id, modifiedAt: modifiedAt, fields: [
            "phrase": .string(entry.phrase),
            "replacement": .string(entry.replacement),
            "caseSensitive": .double(entry.caseSensitive ? 1 : 0),
        ])
    }

    public static func dictionaryEntry(from row: SyncRow) -> DictionaryEntry {
        DictionaryEntry(id: row.id, phrase: string(row, "phrase") ?? "",
                        replacement: string(row, "replacement") ?? "",
                        caseSensitive: int(row, "caseSensitive") == 1)
    }

    /// Only styles the user made sync. Built-in ones come from code on every
    /// device, and syncing them would let one device's old build overwrite
    /// another's newer prompts.
    public static func row(for style: Style, modifiedAt: Date) -> SyncRow? {
        guard !style.isBuiltIn else { return nil }
        let apps = (try? CanonicalJSON.encode(style.activationApps)) ?? Data("[]".utf8)
        return SyncRow(kind: .style, id: style.id, modifiedAt: modifiedAt, fields: [
            "name": .string(style.name),
            "prompt": .string(style.prompt),
            "activationApps": .data(apps),
        ])
    }

    /// A synced style always comes in with the strict guard and never as a
    /// built-in: the looser guard is code-owned (see `StyleGuard.Profile`) and
    /// neither a file nor another device may hand it out.
    public static func style(from row: SyncRow) -> Style {
        let apps = data(row, "activationApps").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        return Style(id: row.id, name: string(row, "name") ?? "", prompt: string(row, "prompt") ?? "",
                     activationApps: apps, isBuiltIn: false, guardProfile: .reshape)
    }

    // MARK: Field access

    static func string(_ row: SyncRow, _ key: String) -> String? {
        if case .string(let v)? = row.fields[key] { return v }
        return nil
    }
    static func double(_ row: SyncRow, _ key: String) -> Double? {
        if case .double(let v)? = row.fields[key] { return v }
        return nil
    }
    static func int(_ row: SyncRow, _ key: String) -> Int? {
        double(row, key).map { Int($0) }
    }
    static func data(_ row: SyncRow, _ key: String) -> Data? {
        if case .data(let v)? = row.fields[key] { return v }
        return nil
    }
    static func date(_ row: SyncRow, _ key: String) -> Date? {
        double(row, key).map { Date(timeIntervalSince1970: $0) }
    }
}

extension SyncKind {
    /// Every field a record of this kind can carry. A record is rebuilt from
    /// scratch on each save, and CloudKit only sends the keys that were set,
    /// so a field that has been cleared (a due date removed) must be written
    /// as nil explicitly or the server keeps the old value.
    public var allFieldKeys: [String] {
        switch self {
        case .note:
            return ["text", "createdAt", "isTask", "done", "dueAllDay", "richText", "completedAt", "dueAt",
                    "doneChangedAt",
                    "sourceTranscriptID", "sourceActionItem", "origin", "originDetail", "rawText", "durationSec",
                    "eventState", "eventStart", "eventEnd", "eventAllDay",
                    "tags", "summary", "actionItems", "summaryGeneratedAt",
                    "deletedAt", "trashChangedAt"]
        case .transcript:
            return ["createdAt", "source", "title", "text", "rawText", "fileName", "durationSec", "summary",
                    "actionItems", "summaryGeneratedAt", "styleName", "styleID", "deletedAt", "trashChangedAt"]
        case .dictionaryEntry:
            return ["phrase", "replacement", "caseSensitive"]
        case .style:
            return ["name", "prompt", "activationApps"]
        }
    }
}

/// Who wins when the same row was changed in two places.
public enum SyncConflict {

    public enum Winner: Equatable { case local, remote }

    /// **The later edit wins, whole row. A tie goes to the server's copy**, so
    /// two devices that disagree at the same instant settle on one answer
    /// instead of swapping forever.
    public static func winner(local: SyncRow, remote: SyncRow) -> Winner {
        local.modifiedAt > remote.modifiedAt ? .local : .remote
    }

    /// The row to keep. Two exceptions to whole-row, each a group of fields
    /// that is judged by its own timestamp and survives whichever row wins
    /// the rest:
    ///
    /// - **A summary** (on a transcript or on a note), so regenerating a summary on one device
    ///   never loses a title edited on the other.
    /// - **A task's tick**, so a task ticked in the phone's widget (which can
    ///   wait hours to upload) and the same task's text edited on the Mac in
    ///   the meantime both survive. Without this, one of the two is lost every
    ///   time, and it is the common case, not an edge.
    public static func merged(local: SyncRow, remote: SyncRow) -> (row: SyncRow, winner: Winner) {
        let winner = winner(local: local, remote: remote)
        var keep = winner == .local ? local : remote
        let other = winner == .local ? remote : local
        func carry(_ keys: [String], judgedBy stamp: String) {
            let keptAt = SyncMapper.double(keep, stamp) ?? -.infinity
            let otherAt = SyncMapper.double(other, stamp) ?? -.infinity
            if otherAt > keptAt { for key in keys { keep.fields[key] = other.fields[key] } }
        }
        switch keep.kind {
        case .transcript:
            carry(["summary", "actionItems", "summaryGeneratedAt"], judgedBy: "summaryGeneratedAt")
            carry(["deletedAt", "trashChangedAt"], judgedBy: "trashChangedAt")
        case .note:
            carry(["done", "completedAt", "doneChangedAt"], judgedBy: "doneChangedAt")
            // A spoken note can carry a summary too, judged the same way.
            carry(["summary", "actionItems", "summaryGeneratedAt"], judgedBy: "summaryGeneratedAt")
            // The bin, so a note binned on one device and edited on another
            // keeps the edit and stays in the bin (or comes out, if that was
            // the later move).
            carry(["deletedAt", "trashChangedAt"], judgedBy: "trashChangedAt")
        case .dictionaryEntry, .style: break
        }
        return (keep, winner)
    }
}

/// Works out what has to be sent, by comparing what the library holds with
/// what the server was last known to hold.
///
/// **The bookkeeping is the source of truth, not a list of "things I meant to
/// send".** A pending list is lost by a crash between a change and its save;
/// a comparison cannot lose anything, because it is redone from the rows
/// themselves on every launch and after every change.
public enum SyncPlanner {

    public struct Plan: Equatable {
        public var saves: [String] = []
        public var deletes: [String] = []
        public init(saves: [String] = [], deletes: [String] = []) {
            self.saves = saves
            self.deletes = deletes
        }
    }

    /// Whether a plan's deletes are too many to send without asking.
    ///
    /// A delete is inferred from a row that is gone. That is right for one
    /// row and dangerous for many: a Clear All, an old backup restored over a
    /// live library or a bad migration would all read as "the user deleted
    /// everything", and would then empty the library on every other device.
    /// The Mac lost its library once already. So a large delete is held and
    /// the user is asked; nothing is sent until they say so.
    ///
    /// Large means more than fifty rows, or more than five when that is over
    /// a quarter of what the server has.
    public static func deletesNeedConfirmation(_ plan: Plan, knownCount: Int) -> Bool {
        let n = plan.deletes.count
        return n > 50 || (n > 5 && n * 4 > knownCount)
    }

    /// - `local`: content hash by record name, for every row that should sync.
    /// - `known`: the hash the server last had, by record name. A nil hash
    ///   means the row is known to the server but its content is not recorded.
    /// - `kept`: record names the server has that this device is choosing not
    ///   to sync any more (dictations, with that switch off). They are left
    ///   alone on the server, never deleted.
    public static func plan(local: [String: String], known: [String: String?], kept: Set<String> = []) -> Plan {
        var plan = Plan()
        for (name, hash) in local {
            if let recorded = known[name], recorded == hash { continue }
            plan.saves.append(name)
        }
        for name in known.keys where local[name] == nil && !kept.contains(name) {
            plan.deletes.append(name)
        }
        plan.saves.sort()
        plan.deletes.sort()
        return plan
    }
}

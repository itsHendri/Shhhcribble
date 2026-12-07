import Foundation
import SQLite3

/// How a `notes` row is read. One place, because two types read it: the full
/// `TranscriptStore` in the app, and the light `LibraryReader` a widget or a
/// keyboard uses from its own process. If the two had their own column lists
/// they would drift, and the widget would show a task the app reads otherwise.
///
/// Not tied to the main actor, on purpose: the light reader is not.
enum NoteRow {

    /// The columns `decode` expects, in its order. A new column is appended
    /// here and read at the end of `decode`; nothing is ever inserted in the
    /// middle, so the indexes above it never move.
    static let columns = """
    id, createdAt, modifiedAt, text, richText,
    pinned, pinX, pinY, pinW, pinH, sourceTranscriptID, sourceActionItem, stuck,
    isTask, done, completedAt, dueAt, dueAllDay, reminderFiredAt, doneChangedAt,
    tags, summary, actionItems, summaryGeneratedAt,
    origin, originDetail, rawText, durationSec, eventState, eventStart, eventEnd, eventAllDay,
    deletedAt, trashChangedAt
    """

    /// The same columns with nothing read for `richText`, for a reader that
    /// must stay small.
    static let columnsWithoutRichText = columns.replacingOccurrences(of: "text, richText,", with: "text, NULL,")

    /// Nil when the row's id is not a UUID. Such a row is left out, as before.
    static func decode(_ stmt: OpaquePointer?) -> Note? {
        guard let idStr = SQLiteColumn.text(stmt, 0), let id = UUID(uuidString: idStr) else { return nil }
        var note = Note(
            id: id,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
            text: SQLiteColumn.text(stmt, 3) ?? ""
        )
        note.richText = SQLiteColumn.blob(stmt, 4)
        note.pinned = sqlite3_column_int(stmt, 5) != 0
        note.pinX = SQLiteColumn.double(stmt, 6)
        note.pinY = SQLiteColumn.double(stmt, 7)
        note.pinW = SQLiteColumn.double(stmt, 8)
        note.pinH = SQLiteColumn.double(stmt, 9)
        note.sourceTranscriptID = SQLiteColumn.text(stmt, 10).flatMap(UUID.init(uuidString:))
        note.sourceActionItem = SQLiteColumn.text(stmt, 11)
        note.stuck = sqlite3_column_int(stmt, 12) != 0
        note.isTask = sqlite3_column_int(stmt, 13) != 0
        note.done = sqlite3_column_int(stmt, 14) != 0
        note.completedAt = SQLiteColumn.date(stmt, 15)
        note.dueAt = SQLiteColumn.date(stmt, 16)
        note.dueAllDay = sqlite3_column_int(stmt, 17) != 0
        note.reminderFiredAt = SQLiteColumn.date(stmt, 18)
        note.doneChangedAt = SQLiteColumn.date(stmt, 19)
        note.tags = TagCoding.decode(SQLiteColumn.text(stmt, 20))
        note.summary = SQLiteColumn.text(stmt, 21)
        note.actionItems = ActionItemCoding.decode(SQLiteColumn.text(stmt, 22))
        note.summaryGeneratedAt = SQLiteColumn.date(stmt, 23)
        note.origin = SQLiteColumn.text(stmt, 24).flatMap(NoteOrigin.init(rawValue:)) ?? .typed
        note.originDetail = SQLiteColumn.text(stmt, 25)
        note.rawText = SQLiteColumn.text(stmt, 26)
        note.durationSec = SQLiteColumn.double(stmt, 27)
        note.eventState = SQLiteColumn.text(stmt, 28).flatMap(NoteEventState.init(rawValue:))
        note.eventStart = SQLiteColumn.date(stmt, 29)
        note.eventEnd = SQLiteColumn.date(stmt, 30)
        note.eventAllDay = sqlite3_column_int(stmt, 31) != 0
        note.deletedAt = SQLiteColumn.date(stmt, 32)
        note.trashChangedAt = SQLiteColumn.date(stmt, 33)
        return note
    }
}

/// Reading one column of the current row, with NULL as nil.
enum SQLiteColumn {
    static func text(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }

    static func double(_ stmt: OpaquePointer?, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    static func date(_ stmt: OpaquePointer?, _ index: Int32) -> Date? {
        double(stmt, index).map { Date(timeIntervalSince1970: $0) }
    }

    static func blob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }
}

/// The one JSON encoder for anything that is stored or synced: keys sorted,
/// so the same value gives the same bytes on every platform. Found on the
/// first two-device run (2026-11-21): the iPhone wrote action items back with
/// their keys in another order, so the same transcript hashed differently on
/// the two devices and would have bounced between them for ever.
public enum CanonicalJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

/// Action items are stored as a JSON array in one TEXT column, on transcripts
/// and on notes alike.
enum ActionItemCoding {
    /// An empty list encodes to nil (SQL NULL), so "no summary yet" and
    /// "summary with no action items" stay distinguishable through `summary`.
    static func encode(_ items: [ActionItem]) -> String? {
        guard !items.isEmpty, let data = try? CanonicalJSON.encode(items) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Tolerant on purpose: summaries generated before action items carried an
    /// owner and a quote are stored as a bare JSON array of strings. Decoding
    /// those as unowned, unquoted items keeps every existing summary readable.
    static func decode(_ json: String?) -> [ActionItem] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        if let items = try? JSONDecoder().decode([ActionItem].self, from: data) { return items }
        if let legacy = try? JSONDecoder().decode([String].self, from: data) {
            return legacy.map { ActionItem(text: $0) }
        }
        return []
    }
}

/// A note's tags: a JSON array of strings in one TEXT column. No tags is NULL.
enum TagCoding {
    static func encode(_ tags: [String]) -> String? {
        guard !tags.isEmpty, let data = try? CanonicalJSON.encode(tags) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let tags = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return tags
    }
}

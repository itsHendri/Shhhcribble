import Foundation
import SQLite3

/// What the store remembers about one synced row. Nothing here is the user's
/// content: it can all be thrown away and rebuilt by syncing again.
public struct SyncBookkeeping: Equatable {
    public var kind: SyncKind
    /// CloudKit's own metadata for the record (its change tag), needed to
    /// save over it without a conflict.
    public var systemFields: Data?
    /// The content the server was last known to hold.
    public var contentHash: String?
    /// The content this device last stamped an edit time for.
    public var localHash: String?
    /// When the row was last changed, here or elsewhere.
    public var modifiedAt: Date?
}

/// The store's side of sync: what should travel, what has travelled, and how
/// a row from another device is written in.
extension TranscriptStore {

    // MARK: Bookkeeping

    public func syncBookkeeping() -> [String: SyncBookkeeping] {
        var result: [String: SyncBookkeeping] = [:]
        forEachRow("SELECT recordName, recordType, systemFields, contentHash, localHash, modifiedAt FROM sync_records;") { stmt in
            guard let name = Self.columnText(stmt, 0),
                  let kind = Self.columnText(stmt, 1).flatMap(SyncKind.init(rawValue:)) else { return }
            result[name] = SyncBookkeeping(
                kind: kind,
                systemFields: Self.columnBlob(stmt, 2),
                contentHash: Self.columnText(stmt, 3),
                localHash: Self.columnText(stmt, 4),
                modifiedAt: Self.columnDouble(stmt, 5).map { Date(timeIntervalSince1970: $0) })
        }
        return result
    }

    public func setSyncBookkeeping(_ recordName: String, _ value: SyncBookkeeping) {
        exec("""
        INSERT OR REPLACE INTO sync_records (recordName, recordType, systemFields, contentHash, localHash, modifiedAt)
        VALUES (?, ?, ?, ?, ?, ?);
        """) { stmt in
            sqlite3_bind_text(stmt, 1, recordName, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, value.kind.rawValue, -1, Self.SQLITE_TRANSIENT)
            self.bindOptionalBlob(stmt, 3, value.systemFields)
            if let h = value.contentHash { sqlite3_bind_text(stmt, 4, h, -1, Self.SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 4) }
            if let h = value.localHash { sqlite3_bind_text(stmt, 5, h, -1, Self.SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 5) }
            if let m = value.modifiedAt { sqlite3_bind_double(stmt, 6, m.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, 6) }
        }
    }

    public func removeSyncBookkeeping(_ recordName: String) {
        exec("DELETE FROM sync_records WHERE recordName = ?;") { stmt in
            sqlite3_bind_text(stmt, 1, recordName, -1, Self.SQLITE_TRANSIENT)
        }
    }

    /// Forget everything about what has synced. The library itself is not
    /// touched. This is what turning sync off, or signing out of iCloud, does.
    public func clearSyncBookkeeping() {
        exec("DELETE FROM sync_records;", bind: nil)
        exec("DELETE FROM sync_state;", bind: nil)
    }

    public var syncEngineState: Data? {
        get {
            var data: Data?
            forEachRow("SELECT data FROM sync_state WHERE id = 1;") { data = Self.columnBlob($0, 0) }
            return data
        }
        set {
            guard let newValue else {
                exec("DELETE FROM sync_state;", bind: nil)
                return
            }
            exec("INSERT OR REPLACE INTO sync_state (id, data) VALUES (1, ?);") { stmt in
                self.bindOptionalBlob(stmt, 1, newValue)
            }
        }
    }

    // MARK: What should travel

    /// Every row that should sync, as it stands now.
    ///
    /// Notes carry their own edit time. The other three kinds do not have one
    /// in their tables, so theirs is kept in the bookkeeping: the first time a
    /// row's content is seen to differ from what was last stamped, it is
    /// stamped `now`. That write is why this is not a pure read.
    ///
    /// With `includeDictations` off, dictations are left out. Documents (files
    /// and calls), notes, tasks, the dictionary and styles still sync.
    public func syncRows(includeDictations: Bool, now: Date = Date()) -> [SyncRow] {
        var book = syncBookkeeping()
        // The bin too. A binned note is still a row on the server; leaving it
        // out here would read it as deleted and send a real delete.
        var rows: [SyncRow] = (notes + trashedNotes).map(SyncMapper.row(for:))

        func stamped(_ draft: SyncRow) -> SyncRow {
            var row = draft
            let hash = row.editHash
            var entry = book[row.recordName] ?? SyncBookkeeping(kind: row.kind)
            if entry.localHash != hash {
                entry.localHash = hash
                // A row whose content already matches the server's was changed
                // by the server, not here: keep the time that came with it.
                // The bin fields are left out of `hash` (see `editHash`).
                if entry.contentHash != row.contentHash || entry.modifiedAt == nil { entry.modifiedAt = now }
                setSyncBookkeeping(row.recordName, entry)
                book[row.recordName] = entry
            }
            row.modifiedAt = entry.modifiedAt ?? now
            return row
        }

        // The bin too, for the same reason as notes above.
        for t in transcripts + trashedTranscripts where includeDictations || t.source.isDocument {
            rows.append(stamped(SyncMapper.row(for: t, modifiedAt: now)))
        }
        for entry in dictionaryEntries {
            rows.append(stamped(SyncMapper.row(for: entry, modifiedAt: now)))
        }
        for style in styles {
            if let row = SyncMapper.row(for: style, modifiedAt: now) { rows.append(stamped(row)) }
        }
        return rows
    }

    /// The current row for one record name, if it is still here.
    public func syncRow(named recordName: String, includeDictations: Bool, now: Date = Date()) -> SyncRow? {
        syncRows(includeDictations: includeDictations, now: now).first { $0.recordName == recordName }
    }

    // MARK: Writing in what arrived

    /// Write a row from another device into the library and record that the
    /// server and this device now agree on it.
    public func applyRemote(_ row: SyncRow, systemFields: Data?) {
        switch row.kind {
        case .note:
            applyRemoteNote(row)
        case .transcript:
            let existing = transcripts.first { $0.id == row.id } ?? trashedTranscripts.first { $0.id == row.id }
            guard let transcript = SyncMapper.transcript(from: row, existing: existing) else { return }
            upsertFromSync(transcript)
        case .dictionaryEntry:
            let entry = SyncMapper.dictionaryEntry(from: row)
            if dictionaryEntries.contains(where: { $0.id == entry.id }) {
                updateDictionaryEntry(id: entry.id, phrase: entry.phrase, replacement: entry.replacement,
                                      caseSensitive: entry.caseSensitive)
            } else if !dictionaryEntries.contains(where: { $0.phrase == entry.phrase && $0.replacement == entry.replacement }) {
                // The seeded examples have a different id on every device;
                // matching on content stops them doubling.
                addDictionaryEntry(entry)
            }
        case .style:
            let style = SyncMapper.style(from: row)
            if styles.contains(where: { $0.id == style.id }) {
                updateStyle(id: style.id, name: style.name, prompt: style.prompt, activationApps: style.activationApps)
            } else {
                addStyle(style)
            }
        }
        // Only a row that is really here counts as received. If the write
        // failed (found 2026-11-21: a library missing a column refused every
        // insert), recording it would make the next pass read it as deleted
        // here and delete it on every device. Leave it unrecorded instead: it
        // is neither sent nor deleted, and arrives again after a fix.
        guard isHereLocally(row) else {
            log.error("A row from another device could not be written; it is left out of the bookkeeping.")
            return
        }
        // The server has `row`. What is here can differ from it: a device
        // keeps facts the record did not carry (see `SyncMapper.note`). Record
        // the server's hash as the server's, and the row as it is here as the
        // local one, so a difference is seen and sent up rather than hidden.
        // Found 2026-11-21: notes whose origin was restored on the phone
        // were recorded as matching the server and never sent.
        let here = rowAsHere(row)
        setSyncBookkeeping(row.recordName, SyncBookkeeping(kind: row.kind, systemFields: systemFields,
                                                            contentHash: row.contentHash,
                                                            localHash: here?.editHash ?? row.editHash,
                                                            modifiedAt: row.modifiedAt))
    }

    /// This device's copy of the row, built straight from the library (not
    /// through `syncRows`, which stamps bookkeeping and walks every row).
    private func rowAsHere(_ row: SyncRow) -> SyncRow? {
        switch row.kind {
        case .note:
            return (notes + trashedNotes).first { $0.id == row.id }.map(SyncMapper.row(for:))
        case .transcript:
            return (transcripts + trashedTranscripts).first { $0.id == row.id }.map { SyncMapper.row(for: $0, modifiedAt: row.modifiedAt) }
        case .dictionaryEntry:
            return dictionaryEntries.first { $0.id == row.id }.map { SyncMapper.row(for: $0, modifiedAt: row.modifiedAt) }
        case .style:
            return styles.first { $0.id == row.id }.flatMap { SyncMapper.row(for: $0, modifiedAt: row.modifiedAt) }
        }
    }

    private func isHereLocally(_ row: SyncRow) -> Bool {
        switch row.kind {
        case .note: return (notes + trashedNotes).contains { $0.id == row.id }
        case .transcript: return (transcripts + trashedTranscripts).contains { $0.id == row.id }
        case .dictionaryEntry: return dictionaryEntries.contains { $0.id == row.id }
        case .style: return styles.contains { $0.id == row.id }
        }
    }

    /// A note from another device, which may be going into the bin, coming
    /// out of it, or staying where it is.
    ///
    /// `updateNote` only edits live notes and never touches the bin columns,
    /// so a binned note is brought out for the edit and the bin state is set
    /// last, from the row.
    private func applyRemoteNote(_ row: SyncRow) {
        let live = notes.first { $0.id == row.id }
        let binned = trashedNotes.first { $0.id == row.id }
        let note = SyncMapper.note(from: row, existing: live ?? binned)
        guard live != nil || binned != nil else {
            addNote(note)
            return
        }
        if binned != nil {
            _ = setTrashState(id: note.id, deletedAt: nil, changedAt: note.trashChangedAt ?? row.modifiedAt, clearStuck: false)
            reloadNotesTable()
        }
        updateNote(note, modifiedAt: row.modifiedAt)
        if note.isTrashed || binned != nil {
            _ = setTrashState(id: note.id, deletedAt: note.deletedAt,
                              changedAt: note.trashChangedAt ?? row.modifiedAt, clearStuck: note.isTrashed)
            reloadNotesTable()
            renumberNotePositions(from: 0)
        }
    }

    /// A row was deleted on another device. Delete beats edit: it goes here
    /// too, whatever state it was in.
    public func applyRemoteDeletion(recordName: String) {
        guard let id = UUID(uuidString: recordName) else { return }
        let kind = syncBookkeeping()[recordName]?.kind
        if kind == .note || (kind == nil && (notes + trashedNotes).contains { $0.id == id }) { deleteNote(id: id) }
        if kind == .transcript || (kind == nil && (transcripts + trashedTranscripts).contains { $0.id == id }) { delete(id) }
        if kind == .dictionaryEntry || (kind == nil && dictionaryEntries.contains { $0.id == id }) { deleteDictionaryEntry(id: id) }
        if kind == .style || (kind == nil && styles.contains { $0.id == id }) { deleteStyle(id: id) }
        removeSyncBookkeeping(recordName)
    }

    /// The server now holds exactly this row (after a successful save).
    public func recordSynced(_ row: SyncRow, systemFields: Data?) {
        var entry = syncBookkeeping()[row.recordName] ?? SyncBookkeeping(kind: row.kind)
        entry.systemFields = systemFields ?? entry.systemFields
        entry.contentHash = row.contentHash
        entry.modifiedAt = row.modifiedAt
        if entry.localHash == nil { entry.localHash = row.contentHash }
        setSyncBookkeeping(row.recordName, entry)
    }
}

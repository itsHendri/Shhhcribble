import XCTest
import CloudKit
@testable import ShhhcribbleCore
import SQLite3

/// Everything about sync that can be proven without an iCloud account: what
/// travels, what never does, how a record survives the trip through a real
/// `CKRecord`, who wins a conflict, and what gets queued.
@MainActor
final class SyncTests: XCTestCase {

    private func makeStore() -> TranscriptStore { TranscriptStore(path: ":memory:") }
    private let zone = CKRecordZone.ID(zoneName: "Library", ownerName: CKCurrentUserDefaultName)
    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }

    private func roundTrip(_ row: SyncRow) -> SyncRow? {
        SyncRecordCoder.row(from: SyncRecordCoder.record(for: row, zoneID: zone, systemFields: nil))
    }

    // MARK: - What travels and what does not

    func testANoteRoundTripsThroughARecord() throws {
        var note = Note(id: UUID(), createdAt: at(100), modifiedAt: at(200), text: "Call the bank")
        note.isTask = true
        note.dueAt = at(900)
        note.dueAllDay = true
        note.richText = Data([1, 2, 3])
        note.sourceActionItem = "Call the bank"
        let row = SyncMapper.row(for: note)
        let back = try XCTUnwrap(roundTrip(row))
        XCTAssertEqual(back, row)
        XCTAssertEqual(back.contentHash, row.contentHash, "a record that comes back unchanged must not look like a change")
        XCTAssertEqual(SyncMapper.note(from: back, existing: nil).text, "Call the bank")
        XCTAssertEqual(SyncMapper.note(from: back, existing: nil).dueAt, at(900))
    }

    func testDeviceLocalNoteStateNeverLeaves() {
        var note = Note(text: "on my screen")
        let before = SyncMapper.row(for: note)
        note.stuck = true
        note.pinX = 10; note.pinY = 20
        note.reminderFiredAt = at(5)
        note.pinned = true
        let after = SyncMapper.row(for: note)
        XCTAssertEqual(before.contentHash, after.contentHash)
        XCTAssertNil(after.fields["stuck"])
        XCTAssertNil(after.fields["reminderFiredAt"])
    }

    func testArrivingNoteKeepsThisDevicesStickyAndAlertState() {
        var mine = Note(id: UUID(), createdAt: at(1), modifiedAt: at(2), text: "old")
        mine.isTask = true
        mine.dueAt = at(900)
        mine.stuck = true
        mine.reminderFiredAt = at(901)

        var theirs = mine
        theirs.text = "new words"
        theirs.modifiedAt = at(50)
        let sameDue = SyncMapper.note(from: SyncMapper.row(for: theirs), existing: mine)
        XCTAssertEqual(sameDue.text, "new words")
        XCTAssertTrue(sameDue.stuck)
        XCTAssertEqual(sameDue.reminderFiredAt, at(901), "same due time: this device has already alerted")

        theirs.dueAt = at(2_000)
        let movedDue = SyncMapper.note(from: SyncMapper.row(for: theirs), existing: mine)
        XCTAssertNil(movedDue.reminderFiredAt, "a new due time re-arms the alert here too")
    }

    func testATranscriptRoundTripsAndKeepsLocalPathAndScreenState() throws {
        var t = Transcript(id: UUID(), createdAt: at(10), source: .file, title: "Call", text: "Clean.", rawText: "raw")
        t.durationSec = 61.5
        t.summary = "Short."
        t.actionItems = [ActionItem(text: "Send it", owner: .me, quote: "I will send it")]
        t.summaryGeneratedAt = at(77)
        t.sourcePath = "/Users/me/call.m4a"
        t.stuck = true
        let row = SyncMapper.row(for: t, modifiedAt: at(80))
        XCTAssertNil(row.fields["sourcePath"])
        let back = try XCTUnwrap(roundTrip(row))
        XCTAssertEqual(back, row)
        let rebuilt = try XCTUnwrap(SyncMapper.transcript(from: back, existing: t))
        XCTAssertEqual(rebuilt, t)
        let fresh = try XCTUnwrap(SyncMapper.transcript(from: back, existing: nil))
        XCTAssertNil(fresh.sourcePath)
        XCTAssertFalse(fresh.stuck)
        XCTAssertEqual(fresh.actionItems, t.actionItems)
    }

    func testBuiltInStylesNeverSyncAndSyncedStylesAreStrict() throws {
        XCTAssertNil(SyncMapper.row(for: Style(name: "Email", prompt: "p", isBuiltIn: true), modifiedAt: at(1)))
        let loose = Style(name: "Mine", prompt: "p", activationApps: ["com.apple.mail"], guardProfile: .extract)
        let row = try XCTUnwrap(SyncMapper.row(for: loose, modifiedAt: at(1)))
        let back = SyncMapper.style(from: try XCTUnwrap(roundTrip(row)))
        XCTAssertEqual(back.guardProfile, .reshape)
        XCTAssertFalse(back.isBuiltIn)
        XCTAssertEqual(back.activationApps, ["com.apple.mail"])
    }

    func testALargeFieldTravelsAsAFileAndComesBackWhole() throws {
        let long = String(repeating: "word ", count: 60_000)
        let t = Transcript(id: UUID(), createdAt: at(1), source: .call, title: "Long", text: long, rawText: "r")
        let row = SyncMapper.row(for: t, modifiedAt: at(2))
        let record = SyncRecordCoder.record(for: row, zoneID: zone, systemFields: nil)
        XCTAssertNil(record.encryptedValues["text"])
        XCTAssertNotNil(record["textTextAsset"] as? CKAsset)
        XCTAssertEqual(SyncRecordCoder.row(from: record), row)
    }

    /// A cleared field must be written as nil, or the server keeps the old value.
    func testAClearedFieldIsClearedOnTheRecord() throws {
        var note = Note(id: UUID(), createdAt: at(1), modifiedAt: at(2), text: "t")
        note.isTask = true
        note.dueAt = at(900)
        let first = SyncRecordCoder.record(for: SyncMapper.row(for: note), zoneID: zone, systemFields: nil)
        XCTAssertNotNil(first.encryptedValues["dueAt"])
        let saved = SyncRecordCoder.systemFields(of: first)

        note.dueAt = nil
        let second = SyncRecordCoder.record(for: SyncMapper.row(for: note), zoneID: zone, systemFields: saved)
        XCTAssertNil(second.encryptedValues["dueAt"])
        XCTAssertEqual(second.recordID, first.recordID)
        XCTAssertNil(try XCTUnwrap(SyncRecordCoder.row(from: second)).fields["dueAt"])
    }

    // MARK: - Conflicts

    private func row(_ text: String, at time: TimeInterval, id: UUID) -> SyncRow {
        SyncRow(kind: .note, id: id, modifiedAt: at(time), fields: ["text": .string(text)])
    }

    func testTheLaterEditWinsAndATieGoesToTheServer() {
        let id = UUID()
        XCTAssertEqual(SyncConflict.winner(local: row("a", at: 10, id: id), remote: row("b", at: 5, id: id)), .local)
        XCTAssertEqual(SyncConflict.winner(local: row("a", at: 5, id: id), remote: row("b", at: 10, id: id)), .remote)
        XCTAssertEqual(SyncConflict.winner(local: row("a", at: 7, id: id), remote: row("b", at: 7, id: id)), .remote)
    }

    func testANewerSummarySurvivesALosingRow() {
        let id = UUID()
        var local = SyncRow(kind: .transcript, id: id, modifiedAt: at(100), fields: [
            "title": .string("Renamed here"), "summary": .string("old summary"), "summaryGeneratedAt": .double(10)])
        let remote = SyncRow(kind: .transcript, id: id, modifiedAt: at(50), fields: [
            "title": .string("Original"), "summary": .string("new summary"), "summaryGeneratedAt": .double(40)])
        var merged = SyncConflict.merged(local: local, remote: remote)
        XCTAssertEqual(merged.winner, .local)
        XCTAssertEqual(merged.row.fields["title"], .string("Renamed here"))
        XCTAssertEqual(merged.row.fields["summary"], .string("new summary"))

        // And the other way: the remote row wins, this device's newer summary stays.
        local.modifiedAt = at(1)
        local.fields["summaryGeneratedAt"] = .double(99)
        merged = SyncConflict.merged(local: local, remote: remote)
        XCTAssertEqual(merged.winner, .remote)
        XCTAssertEqual(merged.row.fields["title"], .string("Original"))
        XCTAssertEqual(merged.row.fields["summary"], .string("old summary"))
    }

    /// The common case, not an edge: a task is ticked in the phone's widget
    /// and waits hours to upload; meanwhile its text is edited on the Mac.
    func testATickAndATextEditOnTwoDevicesBothSurvive() {
        let id = UUID()
        func task(text: String, edited: TimeInterval, done: Bool, ticked: TimeInterval?) -> SyncRow {
            var note = Note(id: id, createdAt: at(1), modifiedAt: at(edited), text: text)
            note.isTask = true
            note.done = done
            note.completedAt = done ? ticked.map(at) : nil
            note.doneChangedAt = ticked.map(at)
            return SyncMapper.row(for: note)
        }
        // Phone: ticked at 100 (and the tick stamped the row at 100). Mac: text edited at 500.
        let phone = task(text: "Call the bank", edited: 100, done: true, ticked: 100)
        let mac = task(text: "Call the bank about the card", edited: 500, done: false, ticked: nil)

        for (local, remote) in [(phone, mac), (mac, phone)] {
            let merged = SyncMapper.note(from: SyncConflict.merged(local: local, remote: remote).row, existing: nil)
            XCTAssertEqual(merged.text, "Call the bank about the card")
            XCTAssertTrue(merged.done, "the tick survives the later text edit")
            XCTAssertEqual(merged.completedAt, at(100))
        }

        // And an un-tick made later beats an earlier tick, whichever row wins the text.
        let unticked = task(text: "Call the bank", edited: 50, done: false, ticked: 900)
        let merged = SyncMapper.note(from: SyncConflict.merged(local: unticked, remote: phone).row, existing: nil)
        XCTAssertFalse(merged.done)
        XCTAssertNil(merged.completedAt)
    }

    func testTickingStampsItsOwnTime() {
        let store = makeStore()
        let task = store.addTask(text: "t")
        XCTAssertNil(store.notes[0].doneChangedAt)
        store.toggleNoteDone(id: task.id, now: at(300))
        XCTAssertEqual(store.notes[0].doneChangedAt, at(300))
        store.toggleNoteDone(id: task.id, now: at(400))
        XCTAssertEqual(store.notes[0].doneChangedAt, at(400))
        XCTAssertFalse(store.notes[0].done)
    }

    // MARK: - Planning

    /// A library that vanished is not a user deleting things one by one.
    func testALargeDeleteIsHeldForConfirmation() {
        func plan(_ deletes: Int) -> SyncPlanner.Plan { SyncPlanner.Plan(deletes: (0..<deletes).map(String.init)) }
        XCTAssertFalse(SyncPlanner.deletesNeedConfirmation(plan(1), knownCount: 3), "deleting one note of three is ordinary")
        XCTAssertFalse(SyncPlanner.deletesNeedConfirmation(plan(5), knownCount: 5), "a handful never asks")
        XCTAssertFalse(SyncPlanner.deletesNeedConfirmation(plan(20), knownCount: 1_000), "a tidy-up in a big library")
        XCTAssertTrue(SyncPlanner.deletesNeedConfirmation(plan(6), knownCount: 6), "everything gone")
        XCTAssertTrue(SyncPlanner.deletesNeedConfirmation(plan(300), knownCount: 1_000), "Clear All, or a restore of an old backup")
        XCTAssertTrue(SyncPlanner.deletesNeedConfirmation(plan(51), knownCount: 100_000), "more than fifty always asks")
    }

    /// The scenario itself: sync is on, then the notes table is emptied.
    func testAnEmptiedLibraryPlansDeletesThatWouldBeHeld() {
        let store = makeStore()
        for i in 0..<12 { store.addNote(Note(text: "note \(i)")) }
        for row in store.syncRows(includeDictations: true) { store.recordSynced(row, systemFields: nil) }
        for note in store.notes { store.deleteNote(id: note.id) }

        let rows = store.syncRows(includeDictations: true)
        let known = store.syncBookkeeping().mapValues { $0.contentHash }
        let plan = SyncPlanner.plan(local: Dictionary(uniqueKeysWithValues: rows.map { ($0.recordName, $0.contentHash) }), known: known)
        XCTAssertEqual(plan.deletes.count, 12)
        XCTAssertTrue(SyncPlanner.deletesNeedConfirmation(plan, knownCount: known.count))
    }

    func testPlanSendsWhatDiffersAndDeletesWhatIsGone() {
        let plan = SyncPlanner.plan(
            local: ["same": "h1", "changed": "h2-new", "new": "h3"],
            known: ["same": "h1", "changed": "h2", "gone": "h4", "unsent-setting": "h5"],
            kept: ["unsent-setting"])
        XCTAssertEqual(plan, SyncPlanner.Plan(saves: ["changed", "new"], deletes: ["gone"]))
    }

    func testAnUnchangedLibraryPlansNothing() {
        XCTAssertEqual(SyncPlanner.plan(local: ["a": "1"], known: ["a": "1"]), SyncPlanner.Plan())
    }

    // MARK: - The store

    func testFirstSwitchOnQueuesEverythingExceptBuiltIns() {
        let store = makeStore()
        store.addDictation(text: "Hello.", rawText: "hello")
        store.addNote(Note(text: "note"))
        store.addDictionaryEntry(DictionaryEntry(phrase: "a", replacement: "b"))
        store.addStyle(Style(name: "Mine", prompt: "p"))
        store.addStyle(Style(name: "Email", prompt: "p", isBuiltIn: true))
        let rows = store.syncRows(includeDictations: true)
        XCTAssertEqual(rows.map(\.kind).sorted { $0.rawValue < $1.rawValue }, [.dictionaryEntry, .note, .style, .transcript])
        XCTAssertEqual(store.syncRows(includeDictations: false).filter { $0.kind == .transcript }.count, 0,
                       "with the switch off, dictations stay on this device")
    }

    func testAnEditTimeIsStampedOnceAndOnlyWhenContentChanges() {
        let store = makeStore()
        let t = store.addDictation(text: "Hello.", rawText: "hello")
        let first = store.syncRows(includeDictations: true, now: at(1_000)).first { $0.id == t.id }
        XCTAssertEqual(first?.modifiedAt, at(1_000))
        let again = store.syncRows(includeDictations: true, now: at(2_000)).first { $0.id == t.id }
        XCTAssertEqual(again?.modifiedAt, at(1_000), "nothing changed, so the time must not move")

        store.updateSummary(id: t.id, summary: "S", actionItems: [], generatedAt: at(5))
        let changed = store.syncRows(includeDictations: true, now: at(3_000)).first { $0.id == t.id }
        XCTAssertEqual(changed?.modifiedAt, at(3_000))
    }

    func testAnArrivingRowIsWrittenInAndNotSentStraightBack() {
        let other = makeStore()
        var theirs = Note(id: UUID(), createdAt: at(1), modifiedAt: at(2), text: "from the phone")
        theirs.isTask = true
        other.addNote(theirs)
        let t = other.addDictation(text: "Phone dictation.", rawText: "phone dictation")
        other.addDictionaryEntry(DictionaryEntry(phrase: "x", replacement: "y"))
        other.addStyle(Style(name: "Theirs", prompt: "p"))

        let mine = makeStore()
        for row in other.syncRows(includeDictations: true, now: at(10)) { mine.applyRemote(row, systemFields: Data([9])) }

        XCTAssertEqual(mine.notes.map(\.text), ["from the phone"])
        XCTAssertTrue(mine.notes[0].isTask)
        XCTAssertEqual(mine.notes[0].modifiedAt, at(2))
        XCTAssertEqual(mine.transcripts.map(\.id), [t.id])
        XCTAssertEqual(mine.dictionaryEntries.map(\.replacement), ["y"])
        XCTAssertEqual(mine.styles.map(\.name), ["Theirs"])

        let rows = mine.syncRows(includeDictations: true, now: at(99))
        let local = Dictionary(uniqueKeysWithValues: rows.map { ($0.recordName, $0.contentHash) })
        let plan = SyncPlanner.plan(local: local, known: mine.syncBookkeeping().mapValues { $0.contentHash })
        XCTAssertEqual(plan, SyncPlanner.Plan(), "what just arrived must not be queued to go back")
        XCTAssertEqual(rows.first { $0.kind == .transcript }?.modifiedAt, at(10), "it keeps the time it arrived with")
    }

    func testALocalEditAfterArrivalIsQueued() {
        let mine = makeStore()
        let remote = SyncMapper.row(for: Note(id: UUID(), createdAt: at(1), modifiedAt: at(2), text: "arrived"))
        mine.applyRemote(remote, systemFields: nil)
        var note = mine.notes[0]
        note.text = "edited here"
        mine.updateNote(note, modifiedAt: at(50))

        let rows = mine.syncRows(includeDictations: true)
        let plan = SyncPlanner.plan(local: Dictionary(uniqueKeysWithValues: rows.map { ($0.recordName, $0.contentHash) }),
                                    known: mine.syncBookkeeping().mapValues { $0.contentHash })
        XCTAssertEqual(plan.saves, [remote.recordName])
    }

    func testAnArrivingTranscriptReplacesItsRowAndKeepsThisMacsPath() {
        let mine = makeStore()
        var t = Transcript(id: UUID(), createdAt: at(10), source: .file, title: "Old", text: "t", rawText: "r")
        t.sourcePath = "/tmp/a.m4a"
        mine.add(t)
        var theirs = t
        theirs.title = "Renamed on the phone"
        theirs.sourcePath = nil
        mine.applyRemote(SyncMapper.row(for: theirs, modifiedAt: at(20)), systemFields: nil)
        XCTAssertEqual(mine.transcripts.count, 1)
        XCTAssertEqual(mine.transcripts[0].title, "Renamed on the phone")
        XCTAssertEqual(mine.transcripts[0].sourcePath, "/tmp/a.m4a")
    }

    func testSeededDictionaryExamplesDoNotDoubleAcrossDevices() {
        let mine = makeStore()
        mine.addDictionaryEntry(DictionaryEntry(phrase: "hendry", replacement: "Hendri"))
        let theirs = DictionaryEntry(phrase: "hendry", replacement: "Hendri")   // same words, another id
        mine.applyRemote(SyncMapper.row(for: theirs, modifiedAt: at(1)), systemFields: nil)
        XCTAssertEqual(mine.dictionaryEntries.count, 1)
    }

    func testARemoteDeletionRemovesTheRowAndItsBookkeeping() {
        let mine = makeStore()
        let row = SyncMapper.row(for: Note(id: UUID(), createdAt: at(1), modifiedAt: at(2), text: "going"))
        mine.applyRemote(row, systemFields: nil)
        mine.applyRemoteDeletion(recordName: row.recordName)
        XCTAssertTrue(mine.notes.isEmpty)
        XCTAssertNil(mine.syncBookkeeping()[row.recordName])
    }

    func testTurningSyncOffForgetsBookkeepingAndKeepsTheLibrary() {
        let mine = makeStore()
        mine.addNote(Note(text: "kept"))
        _ = mine.syncRows(includeDictations: true)
        mine.syncEngineState = Data([1, 2, 3])
        XCTAssertEqual(mine.syncEngineState, Data([1, 2, 3]))
        mine.clearSyncBookkeeping()
        XCTAssertNil(mine.syncEngineState)
        XCTAssertTrue(mine.syncBookkeeping().isEmpty)
        XCTAssertEqual(mine.notes.map(\.text), ["kept"])
    }

    /// The bookkeeping tables hold nothing of the user's and must not leak
    /// into an export's merge, or one Mac's sync state would land on another.
    func testImportDoesNotCarrySyncBookkeeping() throws {
        let other = makeStore()
        other.addNote(Note(text: "n"))
        _ = other.syncRows(includeDictations: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try other.backup(to: url)
        let mine = makeStore()
        try mine.mergeLibrary(from: url)
        XCTAssertEqual(mine.notes.count, 1)
        XCTAssertTrue(mine.syncBookkeeping().isEmpty)
    }

    func testThisBuildCannotUseCloudKitAndSaysSo() async {
        // The test host has no iCloud entitlement, like every Debug and CI build.
        XCTAssertFalse(LibrarySync.buildCanUseCloudKit)
        let sync = LibrarySync(store: makeStore(), containerID: "iCloud.com.shhhcribble.library")
        await sync.enable()
        guard case .unavailable = sync.status else { return XCTFail("expected unavailable, got \(sync.status)") }
    }

    // MARK: - Tags and a summary on a note (2026-11-20)

    func testANotesTagsAndSummaryTravel() {
        var note = Note(text: "Spoken on the phone")
        note.tags = ["work"]
        note.summary = "Short."
        note.actionItems = [ActionItem(text: "Call the bank", owner: .me, quote: "I will call the bank")]
        note.summaryGeneratedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let back = SyncMapper.note(from: SyncMapper.row(for: note), existing: nil)
        XCTAssertEqual(back.tags, ["work"])
        XCTAssertEqual(back.summary, "Short.")
        XCTAssertEqual(back.actionItems, note.actionItems)
        XCTAssertEqual(back.summaryGeneratedAt, note.summaryGeneratedAt)
        XCTAssertTrue(Set(SyncMapper.row(for: note).fields.keys).isSubset(of: Set(SyncKind.note.allFieldKeys)))
    }

    func testANotesSummarySurvivesALaterTextEditElsewhere() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var summarised = Note(createdAt: base, modifiedAt: base, text: "Original words")
        summarised.summary = "Made on the phone."
        summarised.summaryGeneratedAt = base.addingTimeInterval(50)
        var edited = Note(id: summarised.id, createdAt: base, modifiedAt: base.addingTimeInterval(100), text: "Edited on the Mac")

        let merged = SyncConflict.merged(local: SyncMapper.row(for: summarised), remote: SyncMapper.row(for: edited)).row
        let note = SyncMapper.note(from: merged, existing: nil)
        XCTAssertEqual(note.text, "Edited on the Mac")
        XCTAssertEqual(note.summary, "Made on the phone.")
        edited.summary = nil
    }

    // MARK: - Recently Deleted (2026-11-20)

    func testABinnedNoteIsStillARowNotADelete() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "In the bin")
        store.addNote(note)
        store.trashNote(id: note.id)
        let rows = store.syncRows(includeDictations: true)
        let row = rows.first { $0.id == note.id }
        XCTAssertNotNil(row, "a binned note must not read as deleted")
        XCTAssertNotNil(row?.fields["deletedAt"])
    }

    func testTheBinTravelsBothWays() {
        let store = TranscriptStore(path: ":memory:")
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let note = Note(createdAt: base, modifiedAt: base, text: "Shared")
        store.addNote(note)

        var binned = note
        binned.deletedAt = base.addingTimeInterval(10)
        binned.trashChangedAt = base.addingTimeInterval(10)
        store.applyRemote(SyncMapper.row(for: binned), systemFields: nil)
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertEqual(store.trashedNotes.map(\.id), [note.id])

        var restored = binned
        restored.deletedAt = nil
        restored.trashChangedAt = base.addingTimeInterval(20)
        restored.text = "Shared, edited while out"
        restored.modifiedAt = base.addingTimeInterval(20)
        store.applyRemote(SyncMapper.row(for: restored), systemFields: nil)
        XCTAssertEqual(store.notes.map(\.text), ["Shared, edited while out"])
        XCTAssertTrue(store.trashedNotes.isEmpty)
    }

    func testABinOnOneDeviceAndAnEditOnAnotherBothSurvive() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var binnedHere = Note(createdAt: base, modifiedAt: base, text: "Original")
        binnedHere.deletedAt = base.addingTimeInterval(50)
        binnedHere.trashChangedAt = base.addingTimeInterval(50)
        let editedThere = Note(id: binnedHere.id, createdAt: base, modifiedAt: base.addingTimeInterval(100), text: "Edited")

        let merged = SyncConflict.merged(local: SyncMapper.row(for: binnedHere), remote: SyncMapper.row(for: editedThere)).row
        let note = SyncMapper.note(from: merged, existing: nil)
        XCTAssertEqual(note.text, "Edited")
        XCTAssertTrue(note.isTrashed)
    }

    func testATestBuildCannotReachCloudKit() {
        // Neither this test host nor `swift test` carries the iCloud
        // entitlement, so sync must refuse before touching CloudKit.
        XCTAssertFalse(LibrarySync.buildCanUseCloudKit)
    }

    // MARK: - A failed write is not a received row (2026-11-21)

    func testARowThatCouldNotBeWrittenIsNotRecordedOrDeleted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("l.sqlite").path
        do { _ = TranscriptStore(path: path) }
        // A library missing a column, as Hendri's was.
        var handle: OpaquePointer?
        sqlite3_open(path, &handle)
        sqlite3_exec(handle, "ALTER TABLE notes DROP COLUMN doneChangedAt;", nil, nil, nil)
        sqlite3_close(handle)
        // Opened without the repair: write a remote note and look.
        let store = TranscriptStore(path: path)
        XCTAssertTrue(store.schemaIsCurrent, "the repair step has already run on a fresh file")
        // Simulate the broken insert by removing the column again after open.
        sqlite3_open(path, &handle)
        sqlite3_exec(handle, "ALTER TABLE notes DROP COLUMN doneChangedAt;", nil, nil, nil)
        sqlite3_close(handle)
        let remote = Note(text: "From the phone")
        store.applyRemote(SyncMapper.row(for: remote), systemFields: nil)
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertNil(store.syncBookkeeping()[remote.id.uuidString], "a row that is not here must not count as received")
        let plan = SyncPlanner.plan(local: [:], known: store.syncBookkeeping().mapValues { $0.contentHash })
        XCTAssertFalse(plan.deletes.contains(remote.id.uuidString))
    }

    func testTheRepairStepAddsAColumnALibraryMissed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("l.sqlite").path
        do { _ = TranscriptStore(path: path) }
        var handle: OpaquePointer?
        sqlite3_open(path, &handle)
        sqlite3_exec(handle, "ALTER TABLE notes DROP COLUMN doneChangedAt; PRAGMA user_version = 20;", nil, nil, nil)
        sqlite3_close(handle)
        let store = TranscriptStore(path: path)
        XCTAssertTrue(store.schemaIsCurrent)
        store.addNote(Note(text: "Written after the repair"))
        XCTAssertEqual(TranscriptStore(path: path).notes.map(\.text), ["Written after the repair"])
    }

    // MARK: - Where a note came from travels (2026-11-21)

    func testANotesOriginRawWordsAndLengthTravel() {
        var note = Note(text: "Cleaned words.")
        note.origin = .phone
        note.originDetail = "widget"
        note.rawText = "um cleaned words"
        note.durationSec = 14.4
        note.eventState = .pending
        note.eventStart = Date(timeIntervalSince1970: 1_800_000_000)
        note.eventEnd = Date(timeIntervalSince1970: 1_800_003_600)
        let row = SyncMapper.row(for: note)
        XCTAssertTrue(Set(row.fields.keys).isSubset(of: Set(SyncKind.note.allFieldKeys)))
        let back = SyncMapper.note(from: row, existing: nil)
        XCTAssertEqual(back.origin, .phone)
        XCTAssertEqual(back.originDetail, "widget")
        XCTAssertEqual(back.rawText, "um cleaned words")
        XCTAssertEqual(back.durationSec, 14.4)
        XCTAssertEqual(back.eventState, .pending)
        XCTAssertEqual(back.eventEnd, note.eventEnd)
    }

    func testARecordWithoutThemKeepsWhatThisDeviceKnows() {
        var here = Note(text: "Said on the phone")
        here.origin = .phone
        here.originDetail = "widget"
        here.rawText = "said on the phone"
        here.durationSec = 3
        var older = SyncMapper.row(for: here)
        for key in ["origin", "originDetail", "rawText", "durationSec"] { older.fields[key] = nil }
        let merged = SyncMapper.note(from: older, existing: here)
        XCTAssertEqual(merged.origin, .phone)
        XCTAssertEqual(merged.rawText, "said on the phone")
        XCTAssertEqual(merged.durationSec, 3)
    }

    func testAKeptFieldIsSeenAsDifferentFromTheServerAndSent() {
        let store = TranscriptStore(path: ":memory:")
        var here = Note(text: "Said on the phone")
        here.origin = .phone
        here.rawText = "said on the phone"
        here.durationSec = 3
        store.addNote(here)
        // The server's copy came from a build that did not send these.
        var server = SyncMapper.row(for: here)
        for key in ["origin", "originDetail", "rawText", "durationSec"] { server.fields[key] = nil }
        store.applyRemote(server, systemFields: nil)
        XCTAssertEqual(store.notes.first?.rawText, "said on the phone", "kept")
        let local = Dictionary(uniqueKeysWithValues: store.syncRows(includeDictations: true).map { ($0.recordName, $0.contentHash) })
        let known = store.syncBookkeeping().mapValues { $0.contentHash }
        XCTAssertTrue(SyncPlanner.plan(local: local, known: known).saves.contains(here.id.uuidString),
                      "the kept fields must go up to the server")
    }

    func testActionItemsEncodeTheSameWhateverOrderTheirKeysCameIn() {
        let items = [ActionItem(text: "Call the bank", owner: .me, quote: "I will call the bank")]
        let bytes = String(decoding: try! CanonicalJSON.encode(items), as: UTF8.self)
        XCTAssertEqual(bytes, #"[{"owner":"me","quote":"I will call the bank","text":"Call the bank"}]"#)
        var t = Transcript(id: UUID(), createdAt: Date(timeIntervalSince1970: 1_800_000_000), source: .call,
                           title: "Call", text: "words", rawText: "words")
        t.actionItems = items
        let row = SyncMapper.row(for: t, modifiedAt: Date(timeIntervalSince1970: 1_800_000_000))
        // A record whose bytes came in another key order reads back to the same hash.
        var other = row
        other.fields["actionItems"] = .data(Data(#"[{"text":"Call the bank","owner":"me","quote":"I will call the bank"}]"#.utf8))
        let back = SyncMapper.transcript(from: other, existing: nil)!
        XCTAssertEqual(SyncMapper.row(for: back, modifiedAt: row.modifiedAt).contentHash, row.contentHash)
    }
}

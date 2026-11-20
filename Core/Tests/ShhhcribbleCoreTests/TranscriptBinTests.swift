import XCTest
@testable import ShhhcribbleCore

/// Dictations and documents share the notes' Recently Deleted bin.
@MainActor
final class TranscriptBinTests: XCTestCase {

    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private func transcript(_ text: String, source: TranscriptSource = .dictation, at offset: TimeInterval = 0) -> Transcript {
        Transcript(id: UUID(), createdAt: base.addingTimeInterval(offset), source: source,
                   title: text, text: text, rawText: text)
    }

    func testBinningAndRestoringADictation() {
        let store = TranscriptStore(path: ":memory:")
        let early = transcript("Early", at: 0)
        let middle = transcript("Middle", at: 60)
        let late = transcript("Late", at: 120)
        store.add(early); store.add(middle); store.add(late)

        store.trashTranscript(id: middle.id, now: base.addingTimeInterval(500))
        XCTAssertEqual(store.transcripts.map(\.text), ["Late", "Early"])
        XCTAssertEqual(store.trashedTranscripts.map(\.text), ["Middle"])
        XCTAssertEqual(store.binCount, 1)

        store.restoreTranscript(id: middle.id, now: base.addingTimeInterval(600))
        XCTAssertEqual(store.transcripts.map(\.text), ["Late", "Middle", "Early"], "back on its own place in time")
        XCTAssertTrue(store.trashedTranscripts.isEmpty)
        XCTAssertEqual(store.transcripts[1].trashChangedAt, base.addingTimeInterval(600))
    }

    func testABinnedDocumentLeavesTheShelfAndTheScreen() {
        let store = TranscriptStore(path: ":memory:")
        var doc = transcript("A long call", source: .call)
        doc.stuck = true
        store.add(doc)
        store.trashTranscript(id: doc.id)
        XCTAssertTrue(store.documents(matching: "").isEmpty)
        XCTAssertFalse(store.trashedTranscripts[0].stuck)
    }

    func testTheBinListsEverythingNewestFirstWithItsKindInWords() {
        let store = TranscriptStore(path: ":memory:")
        let note = Note(text: "A note")
        store.addNote(note)
        let dictation = transcript("Said once")
        let call = transcript("A call", source: .call)
        store.add(dictation); store.add(call)
        store.trashNote(id: note.id, now: base)
        store.trashTranscript(id: dictation.id, now: base.addingTimeInterval(10))
        store.trashTranscript(id: call.id, now: base.addingTimeInterval(20))

        XCTAssertEqual(store.binItems.map(\.kindLabel), ["Transcribed call", "Dictation", "Note"])
        XCTAssertEqual(store.binCount, 3)
        XCTAssertEqual(store.binItems.last?.daysLeft(now: base.addingTimeInterval(2 * day)), 28)
        XCTAssertEqual(store.binItems.last?.daysLeft(now: base.addingTimeInterval(40 * day)), 0)
    }

    func testEmptyAndPurgeCoverTranscripts() {
        let store = TranscriptStore(path: ":memory:")
        let old = transcript("Old")
        let recent = transcript("Recent")
        let live = transcript("Live")
        store.add(old); store.add(recent); store.add(live)
        store.trashTranscript(id: old.id, now: base)
        store.trashTranscript(id: recent.id, now: base.addingTimeInterval(20 * day))
        XCTAssertEqual(store.purgeTrash(now: base.addingTimeInterval(31 * day)), 1)
        XCTAssertEqual(store.trashedTranscripts.map(\.text), ["Recent"])
        store.emptyTrash()
        XCTAssertTrue(store.trashedTranscripts.isEmpty)
        XCTAssertEqual(store.transcripts.map(\.text), ["Live"])
        XCTAssertEqual(store.liveCounts().transcripts, 1)
    }

    func testTheBinSurvivesAReopen() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tbin-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("l.sqlite").path
        let t = transcript("Binned")
        do {
            let store = TranscriptStore(path: path)
            store.add(t)
            store.trashTranscript(id: t.id)
        }
        let reopened = TranscriptStore(path: path)
        XCTAssertTrue(reopened.transcripts.isEmpty)
        XCTAssertEqual(reopened.trashedTranscripts.map(\.id), [t.id])
    }

    func testABinnedDictationIsARowForSyncAndTravelsBothWays() {
        let store = TranscriptStore(path: ":memory:")
        let t = transcript("Shared")
        store.add(t)
        store.trashTranscript(id: t.id, now: base)
        XCTAssertNotNil(store.syncRows(includeDictations: true).first { $0.id == t.id }?.fields["deletedAt"])

        var restored = store.trashedTranscripts[0]
        restored.deletedAt = nil
        restored.trashChangedAt = base.addingTimeInterval(60)
        store.applyRemote(SyncMapper.row(for: restored, modifiedAt: base.addingTimeInterval(60)), systemFields: nil)
        XCTAssertEqual(store.transcripts.map(\.id), [t.id])
        XCTAssertTrue(store.trashedTranscripts.isEmpty)
    }

    func testBinningIsNotAnEditForSync() {
        let store = TranscriptStore(path: ":memory:")
        let t = transcript("Kept")
        store.add(t)
        let first = store.syncRows(includeDictations: true, now: base).first { $0.id == t.id }!
        store.trashTranscript(id: t.id, now: base.addingTimeInterval(100))
        let after = store.syncRows(includeDictations: true, now: base.addingTimeInterval(200)).first { $0.id == t.id }!
        XCTAssertEqual(after.modifiedAt, first.modifiedAt, "binning must not win a conflict over a real edit elsewhere")
        XCTAssertNotEqual(after.contentHash, first.contentHash, "but the bin still travels")
    }

    func testASummaryThatLandsWhileBinnedIsKept() {
        let store = TranscriptStore(path: ":memory:")
        let t = transcript("A long call", source: .call)
        store.add(t)
        store.trashTranscript(id: t.id)
        store.updateSummary(id: t.id, summary: "Short.", actionItems: [])
        store.restoreTranscript(id: t.id)
        XCTAssertEqual(store.transcripts.first?.summary, "Short.")
    }
}

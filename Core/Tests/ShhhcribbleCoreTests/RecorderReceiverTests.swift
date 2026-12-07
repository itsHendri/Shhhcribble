import XCTest
@testable import ShhhcribbleCore

/// A mailbox that lives in memory, with switches to make it misbehave.
private final class FakeMailbox: Mailbox, @unchecked Sendable {
    var files: [String: Data] = [:]
    var items: [MailboxItem] = []
    var deleted: [String] = []
    var failList = false
    var failDeleteOnce = false
    var corruptDownloads = false

    func add(_ id: String, _ data: Data, recordedAt: Date? = nil, clockSet: Bool = true,
             uploadedAt: Date? = nil, checksum: Bool = true) {
        files[id] = data
        items.append(MailboxItem(id: id, size: data.count, sha256: checksum ? data.sha256Hex : nil,
                                 recordedAt: recordedAt, clockWasSet: clockSet, uploadedAt: uploadedAt,
                                 device: "Pocket"))
    }

    func list() async throws -> [MailboxItem] {
        if failList { throw MailboxError.server(500) }
        return items.filter { files[$0.id] != nil }
    }

    func download(_ item: MailboxItem, to destination: URL) async throws {
        guard var data = files[item.id] else { throw MailboxError.server(404) }
        if corruptDownloads { data[data.count - 1] ^= 0xFF }
        try data.write(to: destination)
    }

    func delete(id: String) async throws {
        if failDeleteOnce { failDeleteOnce = false; throw MailboxError.server(503) }
        files[id] = nil
        deleted.append(id)
    }
}

@MainActor
final class RecorderReceiverTests: XCTestCase {

    private var folder: URL!
    private var lisbon: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        lisbon.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    /// Thursday 19 November 2026, 14:00.
    private var now: Date { date(2026, 11, 19, 14, 0) }

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-\(UUID().uuidString)")
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func wav(_ seconds: Double = 1) -> Data {
        let samples = Data(count: Int(16_000 * seconds) * 2)
        return WAVRepair.header(dataSize: UInt32(samples.count)) + samples
    }

    /// A receiver whose "speech model" returns a scripted line per recording.
    private func receiver(_ store: TranscriptStore, _ mailbox: FakeMailbox, says: [String: String],
                          keepAudio: Bool = true, transcribeFails: Bool = false,
                          seconds: Double = 2.5) -> RecorderReceiver {
        RecorderReceiver(
            store: store, mailbox: mailbox, audioFolder: folder, keepAudio: { keepAudio },
            transcribe: { url in
                if transcribeFails { throw MailboxError.badResponse }
                let id = url.deletingPathExtension().lastPathComponent
                return (says[id] ?? "", seconds)
            },
            clean: { text, _ in text },
            now: { [now] in now }, calendar: lisbon)
    }

    private func store() -> TranscriptStore { TranscriptStore(path: ":memory:") }

    // MARK: - Routing

    func testPlainSpeechLandsAsAnEditableNoteFromTheRecorder() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav(), recordedAt: date(2026, 11, 19, 9, 12))
        let report = await receiver(s, box, says: [id.uuidString: "The hinge needs more clearance."]).checkNow()

        XCTAssertEqual(report.received, 1)
        let note = s.notes[0]
        XCTAssertEqual(note.id, id, "the recording id is the note id")
        XCTAssertEqual(note.text, "The hinge needs more clearance.")
        XCTAssertEqual(note.origin, .recorder)
        XCTAssertEqual(note.originDetail, "Pocket")
        XCTAssertEqual(note.createdAt, date(2026, 11, 19, 9, 12))
        XCTAssertEqual(note.durationSec, 2.5)
        XCTAssertFalse(note.isTask)
        XCTAssertNil(note.eventState)
        XCTAssertEqual(box.deleted, [id.uuidString], "deleted from the mailbox only after it was saved")
    }

    func testAReminderGoesStraightToATaskWithItsDueTime() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        await receiver(s, box, says: [id.uuidString: "Reminder, call the bank Friday at three."]).checkNow()

        let task = s.notes[0]
        XCTAssertTrue(task.isTask)
        XCTAssertEqual(task.text, "Call the bank Friday at three.")
        XCTAssertEqual(task.dueAt, date(2026, 11, 20, 15, 0))
        XCTAssertFalse(task.dueAllDay)
        XCTAssertEqual(task.rawText, "Reminder, call the bank Friday at three.")
        XCTAssertTrue(task.hasArmedReminder)
        XCTAssertEqual(s.tasks.count, 1)
    }

    func testAMeetingWaitsAsPendingAndNothingElse() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        await receiver(s, box, says: [id.uuidString: "Meeting, Ana Tuesday at three."]).checkNow()

        let meeting = s.notes[0]
        XCTAssertEqual(meeting.eventState, .pending)
        XCTAssertEqual(meeting.eventStart, date(2026, 11, 24, 15, 0))
        XCTAssertEqual(meeting.eventEnd, date(2026, 11, 24, 16, 0))
        XCTAssertFalse(meeting.isTask)
    }

    func testUndoRestoresTheFullSpokenWords() async {
        let s = store(), box = FakeMailbox()
        let a = UUID(), b = UUID()
        box.add(a.uuidString, wav())
        box.add(b.uuidString, wav())
        let r = receiver(s, box, says: [a.uuidString: "To do, order filament tomorrow.",
                                        b.uuidString: "Meeting, Ana Tuesday at three."])
        await r.checkNow()
        r.makePlainNote(id: a)
        r.makePlainNote(id: b)

        let task = s.notes.first { $0.id == a }!
        XCTAssertFalse(task.isTask)
        XCTAssertNil(task.dueAt)
        XCTAssertEqual(task.text, "To do, order filament tomorrow.")
        let meeting = s.notes.first { $0.id == b }!
        XCTAssertEqual(meeting.eventState, .dismissed)
        XCTAssertEqual(meeting.text, "Meeting, Ana Tuesday at three.")
    }

    func testALongRecordingWithNoSpeechStillEndsAsANote() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        let report = await receiver(s, box, says: [:], seconds: 11).checkNow()
        XCTAssertEqual(report.received, 1)
        XCTAssertEqual(s.notes[0].text, RecorderReceiver.nothingHeard)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(id.uuidString).wav").path))
    }

    /// Under three seconds with no speech is a press by mistake: no note,
    /// the mailbox is cleared, the audio stays on the device.
    func testAShortRecordingWithNoSpeechMakesNoNote() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        let report = await receiver(s, box, says: [:], seconds: 2.5).checkNow()
        XCTAssertEqual(report.received, 0)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertTrue(s.notes.isEmpty)
        let waiting = try? await box.list()
        XCTAssertEqual(waiting?.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(id.uuidString).wav").path))
    }

    /// A short recording that did say something is kept, however short.
    func testAShortRecordingWithSpeechIsKept() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        let report = await receiver(s, box, says: [id.uuidString: "Yeah."], seconds: 0.6).checkNow()
        XCTAssertEqual(report.received, 1)
        XCTAssertEqual(s.notes.map(\.text), ["Yeah."])
    }

    /// With no length from the transcriber, the file's own length decides.
    func testTheFileLengthDecidesWhenNoneIsGiven() async {
        let s = store(), box = FakeMailbox()
        let short = UUID(), long = UUID()
        box.add(short.uuidString, wav(1))
        box.add(long.uuidString, wav(5))
        let report = await receiver(s, box, says: [:], seconds: 0).checkNow()
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(s.notes.map(\.id), [long])
    }

    // MARK: - Nothing lost, nothing doubled

    func testANoteAlreadyHereIsNotMadeTwiceAndTheMailboxIsCleared() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        // The iPhone got it first and sync delivered the note.
        s.addNote(Note(id: id, createdAt: now, modifiedAt: now, text: "from the phone's copy"))
        box.add(id.uuidString, wav())
        let report = await receiver(s, box, says: [id.uuidString: "would be a second copy"]).checkNow()

        XCTAssertEqual(report.alreadyHere, 1)
        XCTAssertEqual(report.received, 0)
        XCTAssertEqual(s.notes.map(\.text), ["from the phone's copy"])
        XCTAssertEqual(box.deleted, [id.uuidString])
    }

    func testARecordingAlreadyInTheBinIsNotMadeAgain() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        // The phone saved it, the user deleted it, sync brought the bin here.
        s.addNote(Note(id: id, createdAt: now, modifiedAt: now, text: "deleted on the phone"))
        s.trashNote(id: id)
        box.add(id.uuidString, wav())
        let report = await receiver(s, box, says: [id.uuidString: "would come back"]).checkNow()

        XCTAssertEqual(report.alreadyHere, 1)
        XCTAssertTrue(s.notes.isEmpty)
        XCTAssertEqual(s.trashedNotes.map(\.text), ["deleted on the phone"])
        XCTAssertEqual(box.deleted, [id.uuidString])
    }

    /// Saved, then the delete failed (the Mac slept). The next run must clear
    /// the mailbox and must not make a second note.
    func testACrashBetweenSaveAndDeleteLeavesOneNote() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        box.failDeleteOnce = true
        let r = receiver(s, box, says: [id.uuidString: "Only once."])
        let first = await r.checkNow()
        XCTAssertEqual(first.failed.count, 1)
        XCTAssertEqual(s.notes.count, 1, "the note was saved before the delete was tried")
        XCTAssertTrue(box.deleted.isEmpty)

        let second = await r.checkNow()
        XCTAssertEqual(second.alreadyHere, 1)
        XCTAssertEqual(s.notes.count, 1)
        XCTAssertEqual(box.deleted, [id.uuidString])
    }

    func testADamagedDownloadIsLeftInTheMailboxToTryAgain() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        box.corruptDownloads = true
        let r = receiver(s, box, says: [id.uuidString: "text"])
        let report = await r.checkNow()
        XCTAssertEqual(report.received, 0)
        XCTAssertEqual(report.failed.count, 1)
        XCTAssertTrue(s.notes.isEmpty)
        XCTAssertTrue(box.deleted.isEmpty, "never delete what was not saved")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.count ?? 0, 0,
                       "no half file is left behind")

        box.corruptDownloads = false
        let retry = await r.checkNow()
        XCTAssertEqual(retry.received, 1)
    }

    func testAFailedTranscriptionLeavesTheRecordingInTheMailbox() async {
        let s = store(), box = FakeMailbox()
        box.add(UUID().uuidString, wav())
        let report = await receiver(s, box, says: [:], transcribeFails: true).checkNow()
        XCTAssertEqual(report.failed.count, 1)
        XCTAssertTrue(s.notes.isEmpty)
        XCTAssertTrue(box.deleted.isEmpty)
    }

    func testOneBadRecordingDoesNotStopTheOthers() async {
        let s = store(), box = FakeMailbox()
        let good = UUID()
        box.add("broken", Data([1, 2, 3]))
        box.items[0].sha256 = "not the real checksum"
        box.add(good.uuidString, wav())
        let report = await receiver(s, box, says: [good.uuidString: "Fine."]).checkNow()
        XCTAssertEqual(report.received, 1)
        XCTAssertEqual(report.failed.count, 1)
        XCTAssertEqual(s.notes.map(\.text), ["Fine."])
    }

    func testAnUnreachableMailboxIsReportedAndChangesNothing() async {
        let s = store(), box = FakeMailbox()
        box.failList = true
        let report = await receiver(s, box, says: [:]).checkNow()
        XCTAssertEqual(report.failed.count, 1)
        XCTAssertTrue(s.notes.isEmpty)
    }

    // MARK: - Ids, time and audio

    func testANonUUIDRecordingIdGivesTheSameNoteIdEverywhere() {
        let a = RecorderReceiver.noteID(forRecording: "rec-000123")
        XCTAssertEqual(a, RecorderReceiver.noteID(forRecording: "rec-000123"))
        XCTAssertNotEqual(a, RecorderReceiver.noteID(forRecording: "rec-000124"))
        let real = UUID()
        XCTAssertEqual(RecorderReceiver.noteID(forRecording: real.uuidString.lowercased()), real)
    }

    func testAnUnsetRecorderClockFallsBackToTheUploadTime() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav(), recordedAt: Date(timeIntervalSince1970: 0), clockSet: false,
                uploadedAt: date(2026, 11, 19, 13, 0))
        await receiver(s, box, says: [id.uuidString: "Hello."]).checkNow()
        XCTAssertEqual(s.notes[0].createdAt, date(2026, 11, 19, 13, 0))
    }

    func testAudioIsKeptOrNotAsTheSwitchSays() async {
        let s = store(), box = FakeMailbox()
        let id = UUID()
        box.add(id.uuidString, wav())
        await receiver(s, box, says: [id.uuidString: "Hello."], keepAudio: false).checkNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(id.uuidString).wav").path))
        XCTAssertEqual(s.notes.count, 1)
    }

    func testOldAudioIsPurgedAndNotesAreNot() async throws {
        let s = store(), box = FakeMailbox()
        let old = UUID(), recent = UUID()
        box.add(old.uuidString, wav())
        box.add(recent.uuidString, wav())
        let r = receiver(s, box, says: [old.uuidString: "Old.", recent.uuidString: "Recent."])
        await r.checkNow()
        let oldAudio = r.audioURL(for: old), recentAudio = r.audioURL(for: recent)
        let fm = FileManager.default
        try fm.setAttributes([.creationDate: now.addingTimeInterval(-40 * 86_400)], ofItemAtPath: oldAudio.path)
        try fm.setAttributes([.creationDate: now.addingTimeInterval(-5 * 86_400)], ofItemAtPath: recentAudio.path)

        r.purgeExpiredAudio(olderThan: 30)

        XCTAssertFalse(fm.fileExists(atPath: oldAudio.path))
        XCTAssertTrue(fm.fileExists(atPath: recentAudio.path))
        XCTAssertEqual(s.notes.count, 2, "purging audio never touches a note")
    }

    // MARK: - WAV repair

    func testAHeaderWithZeroSizesIsRepaired() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = Data(repeating: 7, count: 32_000)
        try (WAVRepair.header(dataSize: 0) + samples).write(to: url)
        var broken = try Data(contentsOf: url)
        broken.replaceSubrange(4..<8, with: Data([0, 0, 0, 0]))
        try broken.write(to: url)

        XCTAssertEqual(try WAVRepair.repairIfNeeded(at: url), .repaired)
        XCTAssertEqual(try Data(contentsOf: url), WAVRepair.header(dataSize: 32_000) + samples)
        XCTAssertEqual(try WAVRepair.repairIfNeeded(at: url), .untouched)
    }

    func testRawSamplesGetAHeader() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = Data(repeating: 3, count: 1_000)
        try samples.write(to: url)
        XCTAssertEqual(try WAVRepair.repairIfNeeded(at: url), .headerAdded)
        XCTAssertEqual(try Data(contentsOf: url), WAVRepair.header(dataSize: 1_000) + samples)
    }

    // MARK: - The mailbox's list

    func testTheListIsReadTolerantly() throws {
        let json = """
        {"recordings": [
          {"id": "0F8B0C5E-6C0A-4F4E-9C39-0B8C3F3E2A11", "size": 64044, "sha256": "ABCDEF", "recordedAt": "2026-11-19T09:12:00Z", "clockSet": true, "uploadedAt": 1795000000, "device": "Pocket"},
          {"id": "second"},
          {"size": 12},
          {"id": ""},
          "nonsense"
        ]}
        """
        let items = try MailboxClient.decodeList(Data(json.utf8))
        XCTAssertEqual(items.map(\.id), ["0F8B0C5E-6C0A-4F4E-9C39-0B8C3F3E2A11", "second"])
        XCTAssertEqual(items[0].sha256, "abcdef")
        XCTAssertEqual(items[0].size, 64044)
        XCTAssertEqual(items[0].uploadedAt, Date(timeIntervalSince1970: 1_795_000_000))
        XCTAssertNotNil(items[0].recordedAt)
        XCTAssertTrue(items[1].clockWasSet)
        XCTAssertThrowsError(try MailboxClient.decodeList(Data("not json".utf8)))
    }

    /// The live mailbox's list, as its README gives it (2026-12-07): the upload
    /// time is `receivedAt`, times carry milliseconds, and `recordedAt` is null
    /// when the recorder's clock was never set.
    func testTheLiveMailboxListIsRead() throws {
        let json = """
        {"recordings": [
          {"id": "3f2b8c1e-9a4d-4e7b-8c21-5d6f7a8b9c0d", "size": 480044, "sha256": "9c1f",
           "recordedAt": "2026-11-19T14:22:33.000Z", "receivedAt": "2026-11-19T14:23:05.120Z",
           "durationMs": 15000, "markers": [], "device": "recorder-1", "firmware": "0.1.0"},
          {"id": "a1b2c3d4-0000-4000-8000-000000000001", "size": 32044, "sha256": "ab",
           "recordedAt": null, "receivedAt": "2026-12-07T10:00:00.500Z",
           "durationMs": null, "markers": [], "device": null, "firmware": null}
        ], "truncated": false}
        """
        let items = try MailboxClient.decodeList(Data(json.utf8))
        XCTAssertEqual(items.count, 2)
        let recorded = try XCTUnwrap(items[0].recordedAt)
        XCTAssertEqual(recorded.timeIntervalSince1970, 1_795_098_153, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(items[0].uploadedAt).timeIntervalSince1970, 1_795_098_185.12, accuracy: 0.001)
        XCTAssertEqual(items[0].device, "recorder-1")
        XCTAssertNil(items[1].recordedAt)
        XCTAssertEqual(try XCTUnwrap(items[1].uploadedAt).timeIntervalSince1970, 1_796_637_600.5, accuracy: 0.001)
        XCTAssertNil(items[1].device)
    }

    func testAnIdCannotEscapeItsPathSegment() {
        XCTAssertEqual(MailboxClient.escaped("../../admin?x=1"), "%2E%2E%2F%2E%2E%2Fadmin%3Fx%3D1")
        XCTAssertEqual(MailboxClient.escaped("0F8B0C5E-6C0A"), "0F8B0C5E-6C0A")
    }
}

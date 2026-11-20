import Foundation
import CryptoKit
import os

/// Fetches what the pocket recorder left in the mailbox, transcribes it on
/// this device, and files it in the library.
///
/// **The order is the safety.** A recording is deleted from the mailbox only
/// after its note is saved, and the first thing done with any recording is to
/// check whether its note is already here. So a crash, a sleep or a second
/// receiver at any point either repeats work or skips it; it never loses a
/// note and never makes two. No ledger of stages is kept, because the note's
/// own existence is the record that it arrived.
///
/// Lives in the core so the iPhone app runs the same flow; each app hands in
/// its own way of transcribing a file.
@MainActor
public final class RecorderReceiver {

    public struct Report: Equatable {
        /// Notes made in this run.
        public var received = 0
        /// Recordings whose note was already here (another receiver, or an
        /// earlier run cut short after saving). Cleared from the mailbox.
        public var alreadyHere = 0
        /// Recordings left in the mailbox to try again, with why.
        public var failed: [String] = []
        public init() {}
    }

    public typealias Transcribe = (URL) async throws -> (raw: String, duration: Double)
    public typealias Clean = (String, [DictionaryEntry]) async -> String

    /// What a note says when a recording held no speech. The press still ends
    /// as a note, with its audio, rather than vanishing.
    public static let nothingHeard = "Nothing was heard in this recording."

    private let store: TranscriptStore
    private let mailbox: Mailbox
    private let audioFolder: URL
    private let keepAudio: () -> Bool
    private let transcribe: Transcribe
    private let clean: Clean
    private let now: () -> Date
    private let calendar: Calendar
    private var running = false
    private let log = Logger(subsystem: "com.shhhcribble.app", category: "recorder")

    public init(store: TranscriptStore,
                mailbox: Mailbox,
                audioFolder: URL,
                keepAudio: @escaping () -> Bool = { true },
                transcribe: @escaping Transcribe,
                clean: @escaping Clean = { text, dictionary in
                    await TranscriptPipeline.process(text, dictionary: dictionary, style: .defaultCleanup)
                },
                now: @escaping () -> Date = Date.init,
                calendar: Calendar = .current) {
        self.store = store
        self.mailbox = mailbox
        self.audioFolder = audioFolder
        self.keepAudio = keepAudio
        self.transcribe = transcribe
        self.clean = clean
        self.now = now
        self.calendar = calendar
    }

    /// The note id for a recording id. A UUID is used as it is; anything else
    /// is turned into one the same way on every device, so two receivers
    /// still agree.
    public nonisolated static func noteID(forRecording id: String) -> UUID {
        if let uuid = UUID(uuidString: id) { return uuid }
        var bytes = Array(SHA256.hash(data: Data(("shhhcribble-recording:" + id).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public func audioURL(for noteID: UUID) -> URL {
        audioFolder.appendingPathComponent("\(noteID.uuidString).wav")
    }

    /// Ask the mailbox what is waiting and bring it in. One run at a time.
    @discardableResult
    public func checkNow() async -> Report {
        var report = Report()
        guard !running else { return report }
        running = true
        defer { running = false }

        let items: [MailboxItem]
        do {
            items = try await mailbox.list()
        } catch {
            report.failed.append("The mailbox could not be read. \(error.localizedDescription)")
            return report
        }
        try? FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)

        for item in items {
            let noteID = Self.noteID(forRecording: item.id)
            // In the bin counts as here: a recording the user deleted must not
            // be transcribed and saved again.
            if store.notes.contains(where: { $0.id == noteID })
                || store.trashedNotes.contains(where: { $0.id == noteID }) {
                // Saved already. Clearing the mailbox is all that is left.
                try? await mailbox.delete(id: item.id)
                report.alreadyHere += 1
                continue
            }
            do {
                try await receive(item, as: noteID)
                report.received += 1
            } catch {
                // Left in the mailbox; the next run tries again.
                report.failed.append("\(item.id): \(error.localizedDescription)")
                log.error("Recording \(item.id, privacy: .public) not received: \(error.localizedDescription, privacy: .public)")
            }
        }
        return report
    }

    private func receive(_ item: MailboxItem, as noteID: UUID) async throws {
        let fm = FileManager.default
        let audio = audioURL(for: noteID)
        let partial = audio.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        try await mailbox.download(item, to: partial)

        // What arrived must be what was uploaded, before anything is built on it.
        let bytes = try Data(contentsOf: partial)
        if let size = item.size, size != bytes.count {
            try? fm.removeItem(at: partial)
            throw ReceiveError.damaged("the file is \(bytes.count) bytes, the mailbox said \(size)")
        }
        if let expected = item.sha256, expected != bytes.sha256Hex {
            try? fm.removeItem(at: partial)
            throw ReceiveError.damaged("its checksum does not match")
        }
        try? fm.removeItem(at: audio)
        try fm.moveItem(at: partial, to: audio)
        try WAVRepair.repairIfNeeded(at: audio)

        let result: (raw: String, duration: Double)
        do {
            result = try await transcribe(audio)
        } catch {
            try? fm.removeItem(at: audio)
            throw error
        }
        let raw = result.raw.trimmingCharacters(in: .whitespacesAndNewlines)

        var note = Note(id: noteID, createdAt: createdAt(for: item), modifiedAt: now(), text: Self.nothingHeard)
        note.origin = .recorder
        note.originDetail = item.device
        note.durationSec = result.duration > 0 ? result.duration : nil
        if !raw.isEmpty {
            note.rawText = raw
            let dictionary = store.dictionaryEntries
            let corrected = PersonalDictionary.apply(dictionary, to: raw)
            // The keyword is read from what was said; the words that remain
            // are then cleaned the way any transcript is.
            switch SpokenIntent.parse(corrected, now: now(), calendar: calendar) {
            case .note(let text):
                note.text = await cleaned(text, dictionary)
            case .task(let text, let due, let allDay):
                note.text = await cleaned(text, dictionary)
                note.isTask = true
                note.dueAt = due
                note.dueAllDay = allDay
            case .meeting(let title, let start, let end, let allDay):
                note.text = await cleaned(title, dictionary)
                note.eventState = .pending
                note.eventStart = start
                note.eventEnd = end
                note.eventAllDay = allDay
            }
        }

        // The note is saved before the mailbox is touched.
        guard !store.notes.contains(where: { $0.id == noteID }),
              !store.trashedNotes.contains(where: { $0.id == noteID }) else { return }
        store.addNote(note)
        guard store.notes.contains(where: { $0.id == noteID }) else {
            throw ReceiveError.notSaved
        }
        if !keepAudio() { try? fm.removeItem(at: audio) }
        try await mailbox.delete(id: item.id)
    }

    private func cleaned(_ text: String, _ dictionary: [DictionaryEntry]) async -> String {
        let result = await clean(text, dictionary).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? text : result
    }

    /// The recorder's own time when its clock had been set; otherwise when
    /// the mailbox received it; otherwise now.
    private func createdAt(for item: MailboxItem) -> Date {
        if item.clockWasSet, let recorded = item.recordedAt { return recorded }
        return item.uploadedAt ?? now()
    }

    /// Turn a routed recorder note back into the plain note it was spoken as:
    /// the full words, no task, no meeting. The undo for every keyword.
    public func makePlainNote(id: UUID) {
        guard var note = store.notes.first(where: { $0.id == id }), let raw = note.rawText else { return }
        note.text = raw
        note.isTask = false
        note.done = false
        note.completedAt = nil
        note.dueAt = nil
        note.dueAllDay = false
        note.reminderFiredAt = nil
        if note.eventState != nil { note.eventState = .dismissed }
        store.updateNote(note)
    }

    /// Delete recorder audio older than `days`. Notes are never touched.
    public func purgeExpiredAudio(olderThan days: Int = 30) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: audioFolder, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let cutoff = now().addingTimeInterval(-Double(days) * 86_400)
        for file in files {
            let isOurs = file.pathExtension == "wav" || file.pathExtension == "partial"
            guard isOurs, let made = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  made < cutoff else { continue }
            try? fm.removeItem(at: file)
        }
    }

    enum ReceiveError: LocalizedError {
        case damaged(String)
        case notSaved
        var errorDescription: String? {
            switch self {
            case .damaged(let why): return "The download was damaged (\(why))."
            case .notSaved: return "The note could not be saved."
            }
        }
    }
}

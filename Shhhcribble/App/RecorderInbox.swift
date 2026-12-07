import Foundation
import Combine
import ShhhcribbleCore

/// The Mac's side of the pocket recorder: where the mailbox is, when to look,
/// and what the last look found. The flow itself is `RecorderReceiver` in the
/// core, shared with the iPhone app.
@MainActor
final class RecorderInbox: ObservableObject {

    static let urlKey = "recorderMailboxURL"
    static let keepAudioKey = "recorderKeepAudio"
    static let interval: TimeInterval = 5 * 60

    @Published private(set) var lastChecked: Date?
    @Published private(set) var lastMessage: String?
    @Published private(set) var checking = false

    private let store: TranscriptStore
    private let fileTranscriber: FileTranscriber
    private let isIdle: () -> Bool
    private var timer: Timer?

    init(store: TranscriptStore, fileTranscriber: FileTranscriber, isIdle: @escaping () -> Bool) {
        self.store = store
        self.fileTranscriber = fileTranscriber
        self.isIdle = isIdle
    }

    var mailboxURL: URL? {
        guard let text = UserDefaults.standard.string(forKey: Self.urlKey)?.trimmingCharacters(in: .whitespaces),
              let url = URL(string: text), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    var keepAudio: Bool {
        UserDefaults.standard.object(forKey: Self.keepAudioKey) as? Bool ?? true
    }

    var isConfigured: Bool { mailboxURL != nil && Keychain.mailboxToken != nil }

    static var audioFolder: URL {
        TranscriptStore.defaultDatabaseURL().deletingLastPathComponent()
            .appendingPathComponent("RecorderAudio", isDirectory: true)
    }

    private func makeReceiver() -> RecorderReceiver? {
        guard let url = mailboxURL, let token = Keychain.mailboxToken else { return nil }
        let transcriber = fileTranscriber
        return RecorderReceiver(
            store: store,
            mailbox: MailboxClient(baseURL: url, token: token),
            audioFolder: Self.audioFolder,
            keepAudio: { UserDefaults.standard.object(forKey: RecorderInbox.keepAudioKey) as? Bool ?? true },
            transcribe: { url in try await transcriber.transcribeForRecorder(url) })
    }

    /// Look now, then every five minutes. A timer that slept with the Mac
    /// fires late on wake, which is when a look is wanted anyway.
    func start() {
        makeReceiver()?.purgeExpiredAudio()
        Task { await check() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    /// One look at the mailbox. **Only starts while the app is idle**, so a
    /// recorder note never begins transcribing over a dictation; one that is
    /// skipped is picked up on the next look.
    @discardableResult
    func check(force: Bool = false) async -> RecorderReceiver.Report? {
        guard !checking, let receiver = makeReceiver(), force || isIdle() else { return nil }
        checking = true
        defer { checking = false }
        let report = await receiver.checkNow()
        lastChecked = Date()
        if let problem = report.failed.first {
            lastMessage = problem
        } else if report.received > 0 || report.skipped > 0 {
            var parts: [String] = []
            if report.received > 0 {
                parts.append(report.received == 1 ? "1 new note from the recorder." : "\(report.received) new notes from the recorder.")
            }
            if report.skipped > 0 {
                parts.append(report.skipped == 1
                    ? "1 short recording had no speech and was left out."
                    : "\(report.skipped) short recordings had no speech and were left out.")
            }
            lastMessage = parts.joined(separator: " ")
        } else {
            lastMessage = "Nothing waiting."
        }
        return report
    }

    /// For the Test Connection button.
    func testConnection() async -> String {
        guard let url = mailboxURL else { return "Enter the mailbox address, starting with https://" }
        guard let token = Keychain.mailboxToken else { return "Enter the receiver token." }
        do {
            try await MailboxClient(baseURL: url, token: token).health()
            return "Connected."
        } catch {
            return error.localizedDescription
        }
    }
}

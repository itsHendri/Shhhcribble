import AppKit
import ShhhcribbleCore
import AVFoundation
import Combine
import UniformTypeIdentifiers
import os
// Sparkle is temporarily detached from the build so the app can ship as a plain
// ad-hoc DMG without a Developer ID cert (embedded Sparkle.framework fails
// Library Validation under Hardened Runtime + ad-hoc signing). All Sparkle code
// is guarded by `#if canImport(Sparkle)`, which auto-reactivates the moment the
// Sparkle SPM package is re-added to the target. See CLAUDE.md "Sparkle auto-update".
#if canImport(Sparkle)
import Sparkle
#endif

/// Published "a note is currently being dictated into", so the note's microphone
/// button can reflect it. Deliberately a tiny separate object: `AppDelegate` is
/// an `NSApplicationDelegate`, and making it an `ObservableObject` to publish a
/// single Bool would be a large change for a small need.
@MainActor
final class NoteDictationState: ObservableObject {
    @Published var isActive = false
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private static let log = Logger(subsystem: "com.shhhcribble.app", category: "recording")

    private var hotKeyMonitor: HotKeyMonitor!
    private var audioRecorder: AudioRecorder!
    private var transcriptionEngine: TranscriptionEngine!
    private var textInserter: TextInserter!
    private var soundwavePanel: SoundwavePanel!
    /// Our own in-app "transcribe this call?" banner (top-right), used instead of
    /// a macOS notification — see CallOfferPanel for why.
    private var callOfferPanel: CallOfferPanel!
    private var menuBarController: MenuBarController!
    private var settingsWindowController: SettingsWindowController?
    private var transcriptionsWindowController: TranscriptionsWindowController?
    private let musicPauser = MusicPauser()

    /// SQLite-backed store of all transcripts (dictation + file). Replaces the
    /// old cap-10 UserDefaults history; migrates it in on first launch.
    private var transcriptStore: TranscriptStore!
    /// Coordinates file/video transcription off the AudioRecorder path.
    private var fileTranscriber: FileTranscriber!
    private var libraryBackup: LibraryBackup!
    private var librarySync: LibrarySync!
    private var recorderInbox: RecorderInbox!
    /// The Mac has no push for sync yet, so it asks iCloud for changes itself:
    /// every few minutes, on wake, and when the window opens.
    private var syncFetchTimer: Timer?
    private var syncWakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    /// Floating stickies for pinned notes (Notes module, 2026-07-23).
    private var stickyPanelManager: StickyPanelManager!

    /// Task reminders (back 2026-11-20): one timer for the next due task, the
    /// July banner, and a macOS notification as the backstop for when the
    /// app is quit.
    private var reminderScheduler: ReminderScheduler?
    private var reminderPanel: ReminderPanel?
    private var reminderNotifications: ReminderNotifications?
    private var reminderBellOn = false

    #if canImport(Sparkle)
    /// Sparkle auto-updater. `startingUpdater: true` enables automatic
    /// background checks; the menu's "Check for Updates…" triggers a manual
    /// check via `checkForUpdates(_:)`. Feed + EdDSA public key come from
    /// Info.plist (`SUFeedURL` / `SUPublicEDKey`).
    private var updaterController: SPUStandardUpdaterController!
    #endif

    /// Internal recording state machine. `.transcribing` covers the window from
    /// hotkey release through transcription + optional cleanup; it IS surfaced as
    /// the persistent "Transcribing…" spinner pill (which flips to `.copied` only
    /// once the paste lands). It is set immediately on entry to `endRecording()`
    /// so a re-entrant hotkey/Escape during the work is ignored.
    private enum AppState { case idle, recording, transcribing }
    private var state: AppState = .idle

    /// True from the moment `beginRecording()` commits to starting until the
    /// recording is actually live (or the attempt aborts). `state` stays `.idle`
    /// across the first-launch mic-permission `await`, so without this flag a
    /// file opened during that await could start a job on the shared AsrManager.
    /// `isDictationActive` (the FileTranscriber gate) reads it, closing that race.
    private var dictationStarting = false

    /// Whether the Transcriptions window has already been presented for the
    /// current file-transcription batch, so per-file progress ticks don't
    /// re-activate (and steal focus to) the window on every update.
    private var didPresentFileWindow = false

    // Live transcription: runs Parakeet on the growing buffer every N seconds
    private var liveTranscriptionTask: Task<Void, Never>?
    private let liveTranscriptionInterval: TimeInterval = 3.0

    /// Global keyDown observer that catches Escape while recording so the user
    /// can cancel without pasting. Only active during .recording state.
    private var escapeMonitor: Any?

    // MARK: Call detection & capture (see the Call detection decision in CLAUDE.md)

    /// Watches for known call apps using the mic; fires a notification prompt.
    private let callDetector = CallDetector()
    /// Call-capture lifecycle. `.recording` = mic held; `.finishing` = mic
    /// released but the final transcribe+cleanup still owns the shared
    /// AsrManager. Dictation and file jobs must stay out until `.idle` —
    /// releasing them at mic-stop would let a new transcribe interleave with
    /// the capture's own on the shared engine.
    private enum CallCapturePhase { case idle, recording, finishing }
    private var callCapturePhase: CallCapturePhase = .idle
    /// True whenever call capture owns any shared resource (mic or engine).
    var isCallCapturing: Bool { callCapturePhase != .idle }
    private var callCaptureAppName: String?
    private var callCaptureStartedAt: Date?
    /// Polls whether the triggering call app still runs mic input — the
    /// device-level "running" signal is useless during capture because WE keep
    /// the device busy. Two consecutive idle polls end the capture.
    private var callEndPollTimer: Timer?
    private var callEndIdlePolls = 0
    /// Hard cap so a missed call-end can't record forever.
    ///
    /// **This is a memory bound, so it scales with how many streams are
    /// running.** Captured audio accumulates in memory for the whole call —
    /// 16 kHz mono Float32 is **3.84 MB/min per stream**, and the array doubles
    /// its capacity as it grows, so the transient peak is roughly twice the
    /// resident figure. One stream for an hour is ~230 MB resident; two streams
    /// would be ~460 MB (~920 MB transient), which is why both-sides capture
    /// gets half the wall-clock.
    ///
    /// Interim mitigation, not the fix. The real fix is chunked capture
    /// (ROADMAP C2) — draining to disk as it goes — which has to touch
    /// `AudioRecorder` and is therefore human-gated. Until then this keeps the
    /// worst case at the ~230 MB envelope that has already shipped, rather than
    /// doubling it the moment someone turns the new feature on.
    private var callCaptureMaxDuration: TimeInterval {
        callCapturedBothSides ? 30 * 60 : 60 * 60
    }

    /// Captures what comes *out* of the speakers, so a call transcript can carry
    /// the other side too. Entirely separate from `AudioRecorder` — the mic
    /// keeps its own path (see `SystemAudioCapture` for why that split is
    /// forced as well as desirable). Only ever started when the user has turned
    /// the feature on, and silently skipped when the permission is missing.
    private let systemAudioCapture = SystemAudioCapture()
    /// Was the system stream actually running for this capture? Decides whether
    /// the transcript is speaker-labelled or the plain single-voice text it has
    /// always been.
    private var callCapturedBothSides = false

    /// Window length for transcribing a call. Long captures are sliced before
    /// transcription rather than handed over whole: it bounds peak memory during
    /// transcription, gives each segment a time range for interleaving the two
    /// streams, and means one failed window costs a few seconds of transcript
    /// instead of the entire call.
    private let callChunkSeconds: Double = 30

    // MARK: Dictating into a note

    /// Where a note-targeted dictation should be delivered, set for the duration
    /// of one recording started from a note's microphone button.
    ///
    /// Non-nil also means "this dictation belongs to a note", which forces the
    /// faithful cleaner instead of per-app style activation — that would
    /// otherwise resolve against *our own* bundle id.
    private var noteDictationSink: ((String) -> Void)?

    /// Observable slice of the above, so a note's microphone button can show
    /// whether it is recording. `AppDelegate` is an `NSApplicationDelegate`, not
    /// an `ObservableObject`, and converting it just to publish one Bool would
    /// be a large change for a small need.
    let noteDictation = NoteDictationState()

    /// True while a note is the target.
    var isDictatingIntoNote: Bool { noteDictationSink != nil }

    /// Arm or disarm in one place, so the published flag can't drift from the
    /// sink it describes.
    private func setNoteDictationSink(_ sink: ((String) -> Void)?) {
        noteDictationSink = sink
        noteDictation.isActive = sink != nil
    }

    /// Start (or stop) a dictation whose text lands in a note rather than being
    /// pasted into the frontmost app.
    ///
    /// Toggling rather than push-to-talk: the caller is an on-screen button, so
    /// there is no key to hold, and the click that would end a hold has to go
    /// somewhere anyway.
    func toggleNoteDictation(insert: @escaping (String) -> Void) {
        // Only stop a recording this button started. An ordinary hotkey
        // dictation may be running — the button reads "Dictate into this note"
        // in that case, so ending someone else's recording (and pasting it into
        // whatever app is frontmost) is not what the click asked for.
        if state == .recording {
            if isDictatingIntoNote {
                Task { @MainActor in await self.endRecording() }
            } else {
                soundwavePanel.showInfo("Already recording")
            }
            return
        }
        guard state == .idle, !dictationStarting, !isCallCapturing, !fileTranscriber.isRunning else {
            soundwavePanel.showInfo("Busy with another transcription")
            return
        }
        setNoteDictationSink(insert)
        Task { @MainActor in
            await beginRecording()
            // A failed start (no mic, permission refused) must not leave the
            // sink armed, or the *next* ordinary dictation would silently be
            // delivered into this note instead of pasted.
            if state != .recording { self.setNoteDictationSink(nil) }
        }
    }

    /// Timestamp of the hotkey keyDown that started the current recording.
    /// On keyUp we measure the elapsed hold: a long hold (≥ holdThreshold) is
    /// read as push-to-talk and releases stop the recording; a quick tap is
    /// read as toggle and the recording stays on until the next tap.
    /// Carbon event time (seconds since boot) of the keyDown that started the
    /// current recording — the moment the key was *physically* pressed, not when
    /// our handler got to run. See HotKeyMonitor's doc: the handlers are
    /// serialized on the main actor behind a blocking recording start, so
    /// wall-clock inside the keyUp handler misread quick taps as long holds.
    private var recordingStartedByKeyDownAt: Double?
    private let holdThreshold: TimeInterval = 0.5

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("[Shhhcribble] App launched.")

        // As an LSUIElement app we ship no menu bar, so macOS has no Edit menu to
        // route Cut/Copy/Paste/Select-All/Undo through — which silently breaks
        // ⌘C/⌘V/⌘A/⌘Z in every text field and the transcript reader. Install a
        // minimal main menu with a standard Edit menu; the items target the first
        // responder (nil target) so they reach whatever text view is focused.
        installMainMenu()

        let axTrusted = requestAccessibilityPermission()
        print("[Shhhcribble] AXIsProcessTrusted = \(axTrusted)")

        transcriptionEngine = TranscriptionEngine()
        audioRecorder       = AudioRecorder()
        textInserter        = TextInserter()

        // Map the retired cleanup toggle onto the new active-style selection
        // (one-shot). Must run before anything reads ModelManager.activeStyleID.
        ModelManager.migrateCleanupToStyleIfNeeded()

        // Storage + file-transcription coordinator. The store migrates the
        // legacy UserDefaults history on first launch. The coordinator shares
        // the loaded AsrManager with dictation *serially* — it only runs while
        // no recording is active (and dictation is blocked while it runs).
        // The test suite is hosted by this app, so every test run launches it.
        // It must not open the real library then: until 2026-11-20 it did,
        // and each run migrated the user's own database to whatever schema
        // the branch under test had.
        let hostedByTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        transcriptStore = hostedByTests ? TranscriptStore(path: ":memory:") : TranscriptStore.makeDefault()

        // Daily verified copy of the library in a folder the user chose (none
        // until they choose one). Started here, straight after the store, so a
        // launch that follows a day or more without a backup takes one before
        // anything else can go wrong.
        libraryBackup = LibraryBackup(store: transcriptStore)
        libraryBackup.start()

        // iCloud sync: off unless the user turned it on in Settings, and
        // unavailable (it says so) in any build without the iCloud
        // entitlement, which is every Debug build.
        librarySync = LibrarySync(store: transcriptStore, containerID: SyncPrefs.containerID,
                                  includeDictations: SyncPrefs.includeDictations)
        if UserDefaults.standard.bool(forKey: SyncPrefs.enabledKey) {
            Task { await librarySync.enable() }
        }
        startSyncFetching()
        // Silent pushes are how iCloud tells the sync engine there is
        // something to fetch. Harmless in a build without the push
        // entitlement: registration just fails.
        NSApp.registerForRemoteNotifications()

        // The user must always have a valid, selectable active style. If the
        // stored id points at a deleted style (or the retired "off"), reset to
        // Default so the picker never shows a blank selection and dictation never
        // silently runs unstyled.
        let validStyleIDs = Set(transcriptStore.styles.map { $0.id.uuidString } + [ActiveStyle.defaultCleanupID])
        if !validStyleIDs.contains(ModelManager.activeStyleID) {
            ModelManager.activeStyleID = ActiveStyle.defaultCleanupID
        }

        fileTranscriber = FileTranscriber(
            engine: transcriptionEngine,
            store: transcriptStore,
            isDictationActive: { [weak self] in
                guard let self else { return false }
                return self.state != .idle || self.dictationStarting || self.isCallCapturing
            }
        )
        fileTranscriber.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.handleFileStatus(status) }
            .store(in: &cancellables)

        // The pocket recorder's mailbox. Does nothing until an address and a
        // token are set in Settings, Recorder. A look only starts while no
        // dictation, file job or call capture is running.
        recorderInbox = RecorderInbox(store: transcriptStore, fileTranscriber: fileTranscriber, isIdle: { [weak self] in
            guard let self else { return false }
            return self.state == .idle && !self.dictationStarting && !self.isCallCapturing && !self.fileTranscriber.isRunning
        })
        // Never from a test run: the store is in memory there, so a look would
        // save the live mailbox's recordings nowhere and then delete them.
        if !hostedByTests {
            MailboxLogin.settle()
            recorderInbox.start()
        }

        let soundwaveViewModel = SoundwaveViewModel()
        soundwavePanel = SoundwavePanel(viewModel: soundwaveViewModel)
        callOfferPanel = CallOfferPanel()

        menuBarController = MenuBarController(delegate: self)

        // Notes: restore any pinned stickies from the store.
        stickyPanelManager = StickyPanelManager(store: transcriptStore)
        // Dictation into a sticky, wired after construction: the manager is
        // built here, and handing it `self` would be a retain cycle.
        stickyPanelManager?.dictation = noteDictation
        stickyPanelManager?.onToggleDictation = { [weak self] insert in
            self?.toggleNoteDictation(insert: insert)
        }

        // Task reminders. Not while hosting the test suite: its store is a
        // throwaway, and a test run must never ask for notification access.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            startReminders()
        }

        // Call detection: when a known call app starts using the mic, offer to
        // transcribe via our own in-app banner (CallOfferPanel), NOT a macOS
        // notification — the OS notification path is undeliverable on some
        // machines and adds a permission prompt. No authorization needed.
        callDetector.onCallDetected = { [weak self] appName in
            self?.promptCallTranscription(appName: appName)
        }
        if ModelManager.callDetectionEnabled {
            callDetector.start()
        }
        // Hidden diagnostic: `defaults write com.shhhcribble.app debugCallOfferProbe -bool true`
        // shows the call-offer banner shortly after launch so the offer UI can be
        // verified without an actual call. Purely visual — both buttons are
        // no-ops and the menu-bar mirror is deliberately NOT enabled, so nothing
        // can start a real capture during the probe.
        if UserDefaults.standard.bool(forKey: "debugCallOfferProbe") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.callOfferPanel.present(
                    appName: "WhatsApp",
                    onAccept: { },
                    onDismiss: { })
            }
        }

        // Hidden diagnostic: `defaults write com.shhhcribble.app debugSystemAudioProbe -bool true`
        // captures system audio for 5 s at launch and logs how much it got and
        // how loud it was. The point is that the ScreenCaptureKit path cannot be
        // reached from a unit test and otherwise needs a real call to exercise —
        // this makes "is the permission granted, and is audio actually arriving?"
        // answerable in five seconds with music playing. Nothing is transcribed
        // or stored.
        if UserDefaults.standard.bool(forKey: "debugSystemAudioProbe") {
            Task { @MainActor in
                do {
                    try await self.systemAudioCapture.start()
                    print("[Shhhcribble] System-audio probe: capturing for 5 s — play something now")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    let samples = await self.systemAudioCapture.stop()
                    let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
                    print(String(format: "[Shhhcribble] System-audio probe: %d samples (%.2f s), peak %.4f",
                                 samples.count, Double(samples.count) / 16_000, peak))
                    if peak == 0 {
                        print("[Shhhcribble] System-audio probe: captured silence — was anything playing?")
                    }
                } catch {
                    print("[Shhhcribble] System-audio probe failed: \(error.localizedDescription)")
                }
                // Redirected stdout is block-buffered, and this app rarely exits
                // during a diagnostic — without this the result sits in the
                // buffer and the probe looks like it never ran.
                fflush(stdout)
            }
        }

        // Hidden diagnostic: `defaults write com.shhhcribble.app debugCallCaptureProbe -bool true`
        // (optionally `debugCallCaptureSeconds -float 25`) runs a full call
        // capture at launch **without needing a real call** — two-stream capture,
        // windowed transcription, echo removal, merge and store. Detection is the
        // one part it skips, and that already shipped verified. Play both halves
        // of a conversation while it runs: speak into the mic and play the "other
        // side" through the speakers.
        if UserDefaults.standard.bool(forKey: "debugCallCaptureProbe") {
            let seconds = UserDefaults.standard.object(forKey: "debugCallCaptureSeconds") as? Double ?? 20
            Task { @MainActor in
                // The model loads asynchronously; a capture started before it is
                // ready is rejected by `beginCallCapture`'s own guard.
                for _ in 0..<120 where !self.transcriptionEngine.isReady {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard self.transcriptionEngine.isReady else {
                    print("[Shhhcribble] Call-capture probe: model never became ready"); fflush(stdout); return
                }
                print("[Shhhcribble] Call-capture probe: capturing \(Int(seconds))s — talk, and play the other side out loud")
                fflush(stdout)
                self.beginCallCapture(appName: "Probe", isProbe: true)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                self.endCallCapture()
                // endCallCapture transcribes on its own Task; wait for the row.
                let before = self.transcriptStore.transcripts.first?.id
                for _ in 0..<240 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if let newest = self.transcriptStore.transcripts.first, newest.id != before {
                        print("[Shhhcribble] Call-capture probe result ──────────")
                        print(newest.text)
                        print("[Shhhcribble] ──────────────────────────────────")
                        fflush(stdout)
                        return
                    }
                }
                print("[Shhhcribble] Call-capture probe: no transcript was produced"); fflush(stdout)
            }
        }

        #if canImport(Sparkle)
        // Start Sparkle. Reads SUFeedURL + SUPublicEDKey from Info.plist; runs
        // automatic background update checks. `userDriverDelegate: self` opts
        // into "gentle reminders" — as an LSUIElement app we badge the menu-bar
        // icon instead of letting a scheduled-update alert pop unnoticed in the
        // background (see the SPUStandardUserDriverDelegate extension below).
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: self
        )
        #endif

        Task {
            await transcriptionEngine.loadModel(variant: ModelManager.selectedModel)
        }

        // Warm the on-device model so the first dictation doesn't pay cold start.
        // Warm whenever the active style is anything but Off (Default clean-up or a
        // transform both use TranscriptCleaner's session). No-op when the model is
        // unavailable.
        if ModelManager.activeStyleID != ActiveStyle.offID {
            TranscriptCleaner.prewarm()
        }

        let hotkey = ModelManager.selectedHotkey
        hotKeyMonitor = HotKeyMonitor(
            onKeyDown: { [weak self] eventTime in
                guard let self else { return }
                switch self.state {
                case .idle:
                    self.recordingStartedByKeyDownAt = eventTime
                    await self.beginRecording()
                case .recording:
                    // Second tap of a toggle-style use — stop and transcribe.
                    await self.endRecording()
                case .transcribing:
                    break  // ignore hotkey while we're transcribing
                }
            },
            onKeyUp: { [weak self] eventTime in
                guard let self else { return }
                // Only a release that ends an active recording matters. If the
                // hold lasted ≥ holdThreshold, treat it as push-to-talk and
                // stop now; a quick tap is left recording (toggle) until the
                // next keyDown. A keyUp seen in any other state — notably the
                // release of a toggle "stop" tap, which already moved us to
                // .transcribing — is ignored.
                //
                // `heldFor` is the difference of the two Carbon *event* times, so
                // it is the real key-hold duration. Measuring with a clock read
                // here instead would time how long the main actor was blocked by
                // the recording start (AppleScript pause + cold engine.start) and
                // misclassify a quick tap as push-to-talk — stopping the recording
                // instantly with "No speech detected".
                //
                // Note that correct measurement is NOT sufficient: `.automatic`
                // still classifies against a start that may have been stalled, so
                // a genuine hold can be released before the mic is even live. That
                // is why the explicit modes exist — see `ModelManager.ActivationMode`.
                guard self.state == .recording else { return }
                let heldFor = self.recordingStartedByKeyDownAt.map { eventTime - $0 }
                // In .toggle this is always false — keyUp never ends a recording,
                // the next keyDown does. That is what makes toggle immune to a
                // stalled start.
                if ModelManager.activationMode.keyUpShouldEndRecording(
                    heldFor: heldFor, holdThreshold: self.holdThreshold) {
                    await self.endRecording()
                }
            }
        )
        hotKeyMonitor.start(keyCode: hotkey.keyCode, modifiers: hotkey.modifiers)
    }

    /// Defensive resume if the user quits mid-recording — otherwise music
    /// we paused stays paused with no obvious way to discover why. Synchronous:
    /// the process is about to exit, so a fire-and-forget hop onto the pauser's
    /// script thread might not run in time.
    func applicationWillTerminate(_ notification: Notification) {
        musicPauser.resumeIfPausedSync()
    }

    // MARK: - Recording state machine

    private func beginRecording() async {
        guard state == .idle else { return }
        // A file transcription is using the shared AsrManager — starting a
        // dictation now would corrupt its decoder state. Reject with a hint;
        // the file job is short-lived and the user can try again after.
        guard !fileTranscriber.isRunning else {
            soundwavePanel.showInfo("Finishing file transcription — try again in a moment")
            return
        }
        // A call capture holds the one AudioRecorder (and the shared engine's
        // serial use). Dictation must wait until it's stopped.
        guard !isCallCapturing else {
            soundwavePanel.showInfo("Call transcript in progress — stop it from the menu-bar icon")
            return
        }
        guard transcriptionEngine.isReady else {
            print("[Shhhcribble] Model not ready: \(transcriptionEngine.statusText)")
            // Near-cursor feedback so a first-launch press during model load
            // isn't silently dropped with only an easy-to-miss menu-bar tint.
            soundwavePanel.showInfo("Getting ready — try again in a moment")
            menuBarController.flashNotReady()
            return
        }

        // Commit to starting: block file jobs from grabbing the shared engine
        // across the permission await below. actuallyBeginRecording() clears it
        // once the recording is live; this defer clears it on every abort path.
        dictationStarting = true
        defer { if state != .recording { dictationStarting = false } }

        // Resolve mic permission BEFORE showing the soundwave panel. On a
        // fresh install the system prompt is async and blocks audio capture
        // while visible — showing the "recording" panel during the prompt
        // would mislead the user into speaking into a dead mic. The fast
        // path (already authorized) is a synchronous status check so there's
        // no added latency after first launch.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            actuallyBeginRecording()

        case .notDetermined:
            // First-ever recording on this install. Surface the prompt and
            // only continue if the user grants access. The state == .idle
            // re-check after the prompt protects against the user pressing
            // the hotkey again mid-prompt.
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else {
                print("[Shhhcribble] Microphone permission denied at prompt.")
                soundwavePanel.showError("Microphone permission denied")
                return
            }
            guard state == .idle else { return }
            actuallyBeginRecording()

        case .denied, .restricted:
            print("[Shhhcribble] Microphone permission already denied.")
            soundwavePanel.showError("Microphone permission denied")

        @unknown default:
            soundwavePanel.showError("Microphone permission unknown")
        }
    }

    /// Actual start sequence once mic permission is confirmed. Split out from
    /// beginRecording() so the panel and recorder only kick off after the
    /// permission prompt resolves on fresh installs.
    private func actuallyBeginRecording() {
        print("[Shhhcribble] Recording started")
        state = .recording
        dictationStarting = false   // recording is live; `state` now covers the gate
        transcriptionEngine.isBusy = true
        musicPauser.pauseIfPlaying()
        menuBarController.setRecordingIndicator(active: true)
        // Escape-to-cancel is armed immediately so the user can bail even during
        // a cold-AirPods warm-up.
        startEscapeMonitor()
        audioRecorder.start(
            levelCallback: { [weak self] level in
                self?.soundwavePanel.updateLevel(level)
            },
            // The pill appearing IS the "go" signal, and it waits for the input
            // route to be physically live. On AirPods sitting in A2DP the mic has
            // 0 channels until IO drives the A2DP→HFP switch; speaking before then
            // is captured as unrecoverable silence. So on a cold route there is
            // simply no pill yet — its absence is the "not ready" state. (A
            // separate amber "Waking mic… wait to speak" placeholder used to fill
            // that gap; it was removed because on real routes it flashed too
            // briefly to read, so it added noise rather than information.)
            onReady: { [weak self] in
                guard let self, self.state == .recording else { return }
                self.soundwavePanel.showRecording()
                self.startLiveTranscription()
            },
            onError: { [weak self] message in
                self?.handleAudioError(message)
            }
        )
    }

    /// Cancels the current recording: stops audio, discards samples, hides the
    /// panel, and returns to idle without pasting anything.
    private func cancelRecording() {
        guard state == .recording else { return }
        print("[Shhhcribble] Recording cancelled (Escape)")
        stopLiveTranscription()
        stopEscapeMonitor()
        _ = audioRecorder.stop()
        musicPauser.resumeIfPaused()
        menuBarController.setRecordingIndicator(active: false)
        soundwavePanel.hide()
        recordingStartedByKeyDownAt = nil
        // Escape during a note dictation must disarm it, or the next ordinary
        // dictation would be delivered into that note instead of pasted.
        setNoteDictationSink(nil)
        state = .idle
        transcriptionEngine.isBusy = false
    }

    private func startEscapeMonitor() {
        stopEscapeMonitor()
        // Escape keyCode = 53. A global monitor fires for events delivered to
        // other apps, letting us observe Escape while the nonactivating panel
        // can't receive key events itself.
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in self?.cancelRecording() }
        }
    }

    private func stopEscapeMonitor() {
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
    }

    /// Called from AudioRecorder when setup fails (no mic, permission denied, etc.)
    /// Abort the current recording attempt cleanly and surface the error in the pill.
    private func handleAudioError(_ message: String) {
        print("[Shhhcribble] Audio error: \(message)")
        stopLiveTranscription()
        stopEscapeMonitor()
        _ = audioRecorder.stop()
        musicPauser.resumeIfPaused()
        menuBarController.setRecordingIndicator(active: false)
        soundwavePanel.showError(message)
        recordingStartedByKeyDownAt = nil
        state = .idle
        transcriptionEngine.isBusy = false
    }

    private func endRecording() async {
        guard state == .recording else { return }

        // Leave .recording IMMEDIATELY — before any await below — so a second
        // hotkey event or an Escape landing during the live-task cancellation
        // (which can take hundreds of ms to >1s) hits the .transcribing branch
        // and is ignored. endRecording() is otherwise re-entrant across
        // `await liveTask?.value` and could double-transcribe/paste or slip an
        // Escape-cancel through against the already-ending recording.
        state = .transcribing
        recordingStartedByKeyDownAt = nil
        stopEscapeMonitor()
        menuBarController.setRecordingIndicator(active: false)

        // Resolve the active style NOW, from the app that was frontmost while the
        // user spoke (per-app auto-selection); a mapped app overrides the default
        // selection. Captured before the awaits below so it reflects the dictation
        // context, not wherever focus drifts during transcription. (Edge case: if
        // the user starts in one app and finishes/pastes in another, the record-
        // time app decides the style — accepted for v1.) A nil bundle ID disables
        // the per-app pass in the resolver — which is how the master switch works.
        // Only auto-activate a per-app style when the user is actually typing into
        // an editable field in the frontmost app — not merely because that app is
        // frontmost (e.g. reading Mail without a compose window open should not
        // force the Email style). Gated on the master switch too.
        let frontmostBundleID = (ModelManager.styleAppActivationEnabled && frontmostFocusIsEditable())
            ? NSWorkspace.shared.frontmostApplication?.bundleIdentifier : nil
        // Dictating into a note always uses the faithful cleaner. Per-app
        // activation would otherwise resolve against *our own* bundle id, and a
        // note is a document you keep — it should not arrive shaped like a Slack
        // message because a style happened to be active.
        let activeStyle: ActiveStyle = noteDictationSink != nil
            ? .defaultCleanup
            : StyleResolver.resolve(
                frontmostBundleID: frontmostBundleID,
                activeStyleID: ModelManager.activeStyleID,
                styles: transcriptStore.styles
            )

        // Fire the scribble sound the instant the user releases / second-taps,
        // before transcription runs. Gives immediate audible confirmation
        // even when the recording transcribes to nothing (empty speech,
        // breath-only). This is the single source of audible feedback per
        // recording — see SoundwavePanel.playCompletionSound() docs.
        soundwavePanel.playCompletionSound()

        // Show a persistent "Transcribing…" state while the final transcribe +
        // optional on-device AI cleanup run. Because cleanup runs to completion
        // (no timeout), this honestly reflects work happening in the background
        // instead of an optimistic "Copied!" that lands before the paste is real.
        // It stays up — no auto-hide — until showCopied (after paste lands),
        // showNoResult, or showError replaces it below.
        soundwavePanel.showTranscribing()

        // Cancel the live-preview polling task AND wait for it to actually
        // finish before invoking the final batch transcribe below.
        // TranscriptionEngine is @MainActor, so Swift-level calls serialize —
        // but FluidAudio's underlying AsrManager makes no published guarantee
        // about re-entry safety. Waiting here ensures the next .transcribe()
        // call has the engine entirely to itself.
        let liveTask = liveTranscriptionTask
        liveTranscriptionTask = nil
        liveTask?.cancel()
        if liveTask != nil {
            Self.log.notice("Awaiting live-preview task cancellation before final transcribe…")
            _ = await liveTask?.value
            Self.log.notice("Live-preview task settled — proceeding to final transcribe.")
        }

        // Keep recording for a short tail so the last word isn't clipped.
        // Speech typically trails 200-400ms after the speaker "finishes".
        try? await Task.sleep(for: .milliseconds(350))

        let samples = audioRecorder.stop()
        // Resume music after the audio system settles. Delay is transport-
        // aware (longer on Bluetooth to clear the HFP→A2DP codec
        // transition, shorter on wired to just clear the chime). Cancel,
        // error, and quit paths resume immediately — no chime to coexist
        // with there. See MusicPauser for delay rationale.
        musicPauser.scheduleResumeAfterOutputSettles()
        print("[Shhhcribble] Captured \(samples.count) samples (~\(String(format: "%.1f", Double(samples.count)/16000))s)")

        var textToInsert: String? = nil
        var rawTranscript = ""
        var transcriptionFailed = false
        do {
            let text = try await transcriptionEngine.transcribe(audioSamples: samples)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            rawTranscript = trimmed
            // Shared pipeline: dictionary → styled AI cleanup/transform (per the
            // resolved active style) or the FillerWordFilter floor. See
            // TranscriptPipeline. Snapshot the dictionary on the main actor here —
            // the pipeline is nonisolated / runs off-main (style resolved above).
            let dictionary = transcriptStore.dictionaryEntries
            let result = await TranscriptPipeline.process(trimmed, dictionary: dictionary, style: activeStyle)
            textToInsert = result.isEmpty ? nil : result
        } catch {
            print("[Shhhcribble] ❌ Transcription error: \(error.localizedDescription)")
            transcriptionFailed = true
        }

        if let text = textToInsert {
            // Persist to the store (raw kept alongside the cleaned text). Record
            // the transform style's name so the Studio can tag it — nil for Default
            // clean-up / Off (only a real transform shows a tag). The menu rebuilds
            // automatically via the store subscription.
            var styleName: String? = nil
            var styleID: String? = nil
            if case .custom(let s) = activeStyle { styleName = s.name; styleID = s.id.uuidString }
            transcriptStore.addDictation(
                text: text,
                rawText: rawTranscript.isEmpty ? text : rawTranscript,
                styleName: styleName,
                styleID: styleID
            )

            if let sink = noteDictationSink {
                // Dictation aimed at a note goes straight into that editor. No
                // clipboard, no synthetic ⌘V, no AX guessing at the focused
                // element: we own the view, and the button that started this
                // took focus away from it, so the ordinary paste path would have
                // nowhere sensible to land. The transcript is still stored above
                // — Today is the record of what you said, wherever the words went.
                setNoteDictationSink(nil)
                print("[Shhhcribble] Dictated into a note: \"\(text.prefix(80))\"")
                sink(text)
                soundwavePanel.showCopied()
            } else {
                print("[Shhhcribble] Inserting: \"\(text.prefix(80))\"")

                // Panel stays visible (nonactivating — target app keeps focus).
                // Small delay lets any focus changes settle before the insert.
                try? await Task.sleep(for: .milliseconds(150))

                // Capture the target PID NOW (not at record-start) so the paste
                // goes to whatever field the user has most recently focused —
                // letting them start recording in Slack and finish by pasting
                // into Notes.
                let targetPid = NSWorkspace.shared.frontmostApplication?.processIdentifier

                let _ = textInserter.insert(text: text, targetPid: targetPid)

                // Now that the paste has actually landed, flip the persistent
                // "Transcribing…" pill to "Copied!" with its 1 s auto-hide.
                soundwavePanel.showCopied()
            }
        } else if transcriptionFailed {
            soundwavePanel.showError("Transcription failed")
        } else {
            soundwavePanel.showNoResult()
        }

        state = .idle
        transcriptionEngine.isBusy = false
        // Belt and braces: the success path consumes this, but a failed or empty
        // transcription must not leave it armed for the next dictation.
        setNoteDictationSink(nil)

        // Pick up any files that were opened/queued while we were recording.
        fileTranscriber.drainIfIdle()
    }

    // MARK: - File transcription

    /// Finder "Open With" / `open -a Shhhcribble file.m4a` entry point. Multiple
    /// selected files all arrive here and are queued sequentially — none dropped.
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        fileTranscriber.enqueue(urls)
        sender.reply(toOpenOrPrint: .success)
    }

    /// Show an NSOpenPanel filtered to audio/video and enqueue the selection.
    private func presentFilePicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = FileTranscriber.supportedContentTypes
        panel.prompt = "Transcribe"
        panel.message = "Choose audio or video files to transcribe"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            fileTranscriber.enqueue(panel.urls)
        }
    }

    /// Drives lightweight UI as file jobs progress: opens the Transcriptions
    /// window so results appear live, and surfaces failures in the pill.
    private func handleFileStatus(_ status: FileTranscriber.Status) {
        switch status {
        case .running:
            // Present + focus the window once per batch. `.running` fires on
            // every progress tick, so guard on didPresentFileWindow to avoid
            // yanking focus back to the window on each update.
            if !didPresentFileWindow {
                didPresentFileWindow = true
                showTranscriptionsWindow(activate: true)
            }
        case .finished:
            didPresentFileWindow = false
        case .failed(let name, let message):
            soundwavePanel.showError("\(name): \(message)")
        case .idle:
            didPresentFileWindow = false
        }
    }

    private func showTranscriptionsWindow(activate: Bool) {
        if transcriptionsWindowController == nil {
            transcriptionsWindowController = TranscriptionsWindowController(
                store: transcriptStore,
                fileTranscriber: fileTranscriber,
                engine: transcriptionEngine,
                backup: libraryBackup,
                sync: librarySync,
                recorder: recorderInbox,
                appDelegate: self,
                onTranscribeFile: { [weak self] in self?.presentFilePicker() },
                onQuit: { NSApp.terminate(nil) }
            )
            transcriptionsWindowController?.window?.delegate = self
        }
        transcriptionsWindowController?.showWindow(nil)
        // Opening the window is a good moment to bring in what changed elsewhere.
        fetchSyncChanges()
        // Opening the window is where the due tasks are seen: the bell goes off.
        if reminderBellOn {
            reminderBellOn = false
            menuBarController.setReminderDue(false)
        }
        if activate {
            transcriptionsWindowController?.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - Live transcription

    private func startLiveTranscription() {
        liveTranscriptionTask = Task { [weak self] in
            guard let self else { return }
            // Wait a beat before the first pass so there's audio to transcribe
            try? await Task.sleep(for: .seconds(liveTranscriptionInterval))

            while !Task.isCancelled, self.state == .recording {
                // Snapshot the dictionary on the main actor each pass so mid-session
                // edits are reflected (the store is @MainActor).
                let dictionary = self.transcriptStore.dictionaryEntries
                let snapshot = self.audioRecorder.currentSamples
                // Need at least 1s of audio before attempting live transcription
                if snapshot.count > 16_000 {
                    if let text = try? await self.transcriptionEngine.transcribe(audioSamples: snapshot) {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            // Same dictionary pass as the final transcript so the
                            // live preview shows the user's corrected terms.
                            self.soundwavePanel.updateLiveText(
                                PersonalDictionary.apply(dictionary, to: trimmed)
                            )
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(self.liveTranscriptionInterval))
            }
        }
    }

    private func stopLiveTranscription() {
        liveTranscriptionTask?.cancel()
        liveTranscriptionTask = nil
    }

    // MARK: - Hotkey update (called from SettingsView)

    func updateHotkey(_ option: ModelManager.HotkeyOption) {
        ModelManager.selectedHotkeyID = option.id
        hotKeyMonitor.updateHotkey(keyCode: option.keyCode, modifiers: option.modifiers)
        print("[Shhhcribble] Hotkey changed to \(option.label)")
    }

    // MARK: - Updates (called from SettingsView)

    /// True when the in-app updater is compiled in (Sparkle package attached).
    /// Drives whether Settings shows the "Check for Updates…" button.
    var updaterAvailable: Bool {
        #if canImport(Sparkle)
        return true
        #else
        return false
        #endif
    }

    /// Manual update check. Activates the app first so Sparkle's update window
    /// isn't lost behind other apps (we're an LSUIElement menu-bar app with no
    /// dock icon), and clears any pending gentle-reminder badge — the user is
    /// engaging with updates right now.
    func checkForUpdates() {
        #if canImport(Sparkle)
        menuBarController.setUpdateBadge(visible: false)
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
        #endif
    }

    // MARK: - Permissions

    @discardableResult
    private func requestAccessibilityPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Whether the frontmost app currently has a focused **editable** text
    /// element. Gates per-app style auto-activation so a style only kicks in when
    /// the user is actually in a text field (composing), not just because the app
    /// is frontmost. The system-wide AX focused element belongs to the active app,
    /// so this covers "app in foreground AND a field is selected" in one check.
    ///
    /// Requires AX trust (the app already uses it for paste/Escape). When AX is
    /// untrusted we can't inspect focus, so we permit activation — degrading to
    /// plain app-frontmost matching rather than silently never activating.
    private func frontmostFocusIsEditable() -> Bool {
        guard AXIsProcessTrusted() else { return true }

        let system = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else { return false }
        let element = focusedRef as! AXUIElement

        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let editableRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
        ]
        if let role = roleRef as? String, editableRoles.contains(role) { return true }

        // Web / custom fields (contenteditable) may report a different role but
        // expose a settable string value — treat that as editable too.
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        return false
    }

    /// Install a minimal main menu whose Edit submenu wires the standard
    /// clipboard/undo actions to the first responder. Without this, an
    /// LSUIElement app's text views get no ⌘X/⌘C/⌘V/⌘A/⌘Z because there is no
    /// menu carrying those key equivalents. Titles never show (no menu bar); the
    /// menu exists purely to route the shortcuts.
    // MARK: - Call detection & capture

    /// A known call app started using the mic. Offer to transcribe — via our own
    /// in-app banner (top-right) plus a menu-bar item, NOT a macOS notification
    /// (the OS path is undeliverable on some machines and needs a permission
    /// prompt; see CallOfferPanel). Never fires while we're busy: a prompt that
    /// couldn't be honoured would be noise.
    private func promptCallTranscription(appName: String, isRetry: Bool = false) {
        guard state == .idle, !isCallCapturing, !fileTranscriber.isRunning,
              !dictationStarting else {
            // Busy is usually seconds (a dictation finishing its transcribe);
            // a call is minutes. One delayed retry instead of eating the
            // prompt for the whole call. (The detector's per-episode flag is
            // already set, so nothing else will fire for this call.)
            if !isRetry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                    guard CallDetector.anyKnownCallAppRunningInput() else { return }
                    self?.promptCallTranscription(appName: appName, isRetry: true)
                }
            }
            return
        }
        Self.log.notice("Offering call transcription for \(appName, privacy: .public)")
        callOfferPanel.present(
            appName: appName,
            onAccept: { [weak self] in
                self?.menuBarController.setCallOffer(pending: nil)
                self?.beginCallCapture(appName: appName)
            },
            onDismiss: { [weak self] in
                self?.menuBarController.setCallOffer(pending: nil)
            }
        )
        // Mirror the offer in the menu bar so it's reachable if the banner is
        // missed or auto-dismisses (see MenuBarController).
        menuBarController.setCallOffer(pending: appName)
    }

    /// Start a mic-only call capture. Same AudioRecorder as dictation, but:
    /// result goes to the Studio (never auto-pasted — a long call transcript
    /// into whatever's focused would be wrong), no live preview (CPU on long
    /// captures), no music pause (fiddling with Spotify mid-call is a surprise,
    /// and resuming it after a 30-minute call would be a worse one), and no
    /// Escape monitor (Escape belongs to dictation).
    /// True when the current capture was started by the diagnostic probe rather
    /// than a real call. Suppresses the auto-stop poll, which would otherwise
    /// end it after ~6 s because no call app is holding the mic.
    private var callCaptureIsProbe = false

    private func beginCallCapture(appName: String, isProbe: Bool = false) {
        guard state == .idle, !isCallCapturing, !fileTranscriber.isRunning,
              !dictationStarting else {
            // The user explicitly accepted — silence here would read as a bug.
            notifyCall(title: "Can't start the call transcript",
                       body: "Shhhcribble is busy with another transcription. Try again in a moment.")
            return
        }
        guard transcriptionEngine.isReady else {
            notifyCall(title: "Can't start the call transcript",
                       body: "The transcription model isn't ready yet.")
            return
        }
        // First-run path: the user's very first act may be accepting a call
        // prompt, before any dictation ever asked for mic permission.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            Task { @MainActor in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard granted else { return }
                self.beginCallCapture(appName: appName)   // re-run all guards
            }
            return
        }
        // Notifications outlive calls: a click on a banner from hours ago must
        // not start recording room noise. Only capture while the call app is
        // actually still using the mic.
        guard isProbe || CallDetector.anyKnownCallAppRunningInput() else {
            notifyCall(title: "That call has ended",
                       body: "There's nothing to transcribe any more.")
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            notifyCall(title: "Can't transcribe call",
                       body: "Microphone permission is missing.")
            return
        }
        print("[Shhhcribble] Call capture started (\(appName))")
        callCapturePhase = .recording
        callCaptureIsProbe = isProbe
        callCaptureAppName = appName
        callCaptureStartedAt = Date()
        callEndIdlePolls = 0
        transcriptionEngine.isBusy = true
        menuBarController.setRecordingIndicator(active: true)
        audioRecorder.start(
            levelCallback: { _ in },   // no pill during call capture
            onReady: nil,
            onError: { [weak self] message in
                guard let self, self.callCapturePhase == .recording else { return }
                _ = self.audioRecorder.stop()
                self.resetCallCaptureState()
                self.notifyCall(title: "Call transcript failed", body: message, isError: true)
            }
        )
        // Start the system-audio stream alongside the mic, if the user asked for
        // both sides. Deliberately fire-and-forget: `start()` awaits the
        // permission check, and blocking the capture on it would delay the mic
        // for the far more common single-sided case. A refusal degrades to
        // mic-only rather than failing the capture.
        callCapturedBothSides = false
        if ModelManager.callBothSidesEnabled {
            Task { @MainActor in
                guard self.callCapturePhase == .recording else { return }
                do {
                    try await self.systemAudioCapture.start()
                    // The capture may have ended while we were awaiting.
                    guard self.callCapturePhase == .recording else {
                        _ = await self.systemAudioCapture.stop()
                        return
                    }
                    self.callCapturedBothSides = true
                } catch {
                    print("[Shhhcribble] Both-sides capture unavailable: \(error.localizedDescription)")
                    self.notifyCall(title: "Recording your side only",
                                    body: "Grant Screen & System Audio Recording to include the other person.")
                }
            }
        }

        // Auto-stop: poll whether any known call app still runs mic input.
        // (The device-level idle signal can't work here — we hold the mic.)
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollCallEnd() }
        }
        RunLoop.main.add(timer, forMode: .common)
        callEndPollTimer = timer
    }

    private func pollCallEnd() {
        guard callCapturePhase == .recording else { return }
        if let started = callCaptureStartedAt,
           Date().timeIntervalSince(started) > callCaptureMaxDuration {
            let minutes = Int(callCaptureMaxDuration / 60)
            print("[Shhhcribble] Call capture hit the \(minutes)-minute cap — stopping")
            // Say so rather than just stopping: silently truncating an hour-long
            // meeting and saving it as if it were complete is the kind of thing
            // that makes a transcript untrustworthy.
            notifyCall(title: "Call transcript stopped at \(minutes) minutes",
                       body: "That's the current recording limit. Everything up to here is saved.")
            endCallCapture()
            return
        }
        // A probe capture has no call app holding the mic, so the idle signal
        // would end it almost immediately. The duration cap above still applies.
        if callCaptureIsProbe || CallDetector.anyKnownCallAppRunningInput() {
            callEndIdlePolls = 0
        } else {
            callEndIdlePolls += 1
            // Two consecutive idle polls (~6 s): the call has really ended,
            // not just blipped during a reconnect.
            if callEndIdlePolls >= 2 { endCallCapture() }
        }
    }

    /// Stop the capture and run transcription → pipeline → Studio.
    func endCallCapture() {
        guard callCapturePhase == .recording else { return }
        let appName = callCaptureAppName ?? "Call"
        let samples = audioRecorder.stop()
        // Hold `.finishing` (and transcriptionEngine.isBusy) until the final
        // transcribe completes — the shared AsrManager isn't re-entrant, so a
        // dictation or file job starting now would corrupt its decoder state.
        callCapturePhase = .finishing
        callEndPollTimer?.invalidate()
        callEndPollTimer = nil
        menuBarController.setRecordingIndicator(active: false)
        print("[Shhhcribble] Call capture ended: \(samples.count) samples")
        guard samples.count > 16_000 else {   // under a second — nothing real
            resetCallCaptureState()
            notifyCall(title: "No call audio captured",
                       body: "The recording was too short to transcribe.")
            return
        }
        let duration = Double(samples.count) / 16_000
        Task { @MainActor in
            defer { self.resetCallCaptureState() }
            do {
                // Collect the other side first — the shared AsrManager is not
                // re-entrant, so both streams transcribe serially below.
                let systemSamples = self.callCapturedBothSides
                    ? await self.systemAudioCapture.stop() : []
                self.callCapturedBothSides = false

                let trimmed: String
                if systemSamples.isEmpty {
                    // Mic-only — unchanged from before both-sides capture
                    // existed, including for anyone who never turns it on.
                    let text = try await transcriptionEngine.transcribe(audioSamples: samples)
                    trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    let mine = await self.transcribeInWindows(samples, as: .me)
                    let theirs = await self.transcribeInWindows(systemSamples, as: .others)
                    let turns = CallTranscriptMerger.merge(mic: mine, system: theirs)
                    trimmed = CallTranscriptMerger.render(turns)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard !trimmed.isEmpty else {
                    notifyCall(title: "No speech detected",
                               body: "The call capture contained no usable speech.")
                    return
                }
                // Same pipeline as file transcription: dictionary + faithful
                // Default cleanup (a call should never become a Slack message).
                let dictionary = transcriptStore.dictionaryEntries
                let cleaned = await TranscriptPipeline.process(
                    trimmed, dictionary: dictionary, style: .defaultCleanup)
                let df = DateFormatter()
                df.dateStyle = .none; df.timeStyle = .short
                transcriptStore.add(Transcript(
                    id: UUID(),
                    createdAt: Date(),
                    source: .call,
                    title: "Call — \(appName), \(df.string(from: Date()))",
                    text: cleaned.isEmpty ? trimmed : cleaned,
                    rawText: trimmed,
                    fileName: nil,
                    sourcePath: nil,
                    durationSec: duration))
                notifyCall(title: "Call transcript saved",
                           body: "Open Shhhcribble to read it.")
            } catch {
                notifyCall(title: "Call transcript failed",
                           body: error.localizedDescription, isError: true)
            }
        }
    }

    /// Transcribe one call stream in fixed windows, tagging each with the time
    /// range it covers so the two streams can be interleaved and echo-matched.
    ///
    /// Windows come from sample arithmetic, not the ASR's token timings:
    /// Parakeet-TDT folds trailing silence into the preceding token's duration
    /// (the reason the `PauseSegmenter` experiment was reverted), so its timings
    /// can't be trusted as a clock. A window that fails or comes back empty is
    /// skipped rather than aborting the call.
    private func transcribeInWindows(_ samples: [Float], as speaker: CallSpeaker) async -> [CallSegment] {
        let rate = 16_000.0
        let windowSamples = Int(callChunkSeconds * rate)
        guard windowSamples > 0, !samples.isEmpty else { return [] }

        var segments: [CallSegment] = []
        var offset = 0
        while offset < samples.count {
            let end = min(offset + windowSamples, samples.count)
            let window = Array(samples[offset..<end])
            let start = Double(offset) / rate
            let stop = Double(end) / rate
            // Under a second of audio has nothing usable in it and Parakeet
            // tends to hallucinate on such a fragment.
            if window.count > Int(rate) {
                if let text = try? await transcriptionEngine.transcribe(audioSamples: window) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        segments.append(CallSegment(speaker: speaker, start: start,
                                                    end: stop, text: trimmed))
                    }
                }
            }
            offset = end
        }
        return segments
    }

    private func resetCallCaptureState() {
        callCapturePhase = .idle
        callCaptureIsProbe = false
        // Catch-all for the paths that never reach the transcribe — a capture
        // too short to use, a mic error, a stale-offer rejection. Leaving the
        // system stream running would keep recording the speakers after the call
        // is over, which is the worst possible bug in this feature.
        // `stop()` is a no-op when it isn't running, so a double-stop is safe.
        if callCapturedBothSides {
            callCapturedBothSides = false
            Task { @MainActor in _ = await self.systemAudioCapture.stop() }
        }
        // Files dropped on the app during the capture queued behind the
        // isDictationActive gate — kick the queue now that the engine is free.
        fileTranscriber?.drainIfIdle()
        callCaptureAppName = nil
        callCaptureStartedAt = nil
        callEndPollTimer?.invalidate()
        callEndPollTimer = nil
        callEndIdlePolls = 0
        transcriptionEngine.isBusy = false
        menuBarController.setRecordingIndicator(active: false)
    }

    /// Settings toggle changed — start/stop the detector live.
    func callDetectionSettingChanged() {
        if ModelManager.callDetectionEnabled {
            callDetector.start()
        } else {
            callDetector.stop()
        }
    }

    /// Surface a call-capture status in the existing pill (top-center, brief
    /// auto-hide) rather than a macOS notification — the OS path is unreliable on
    /// some machines and the capture path already avoids it. `body` carries the
    /// detail into the log; the pill shows the short `title` line.
    private func notifyCall(title: String, body: String, isError: Bool = false) {
        Self.log.notice("Call status: \(title, privacy: .public) — \(body, privacy: .public)")
        // Don't clobber an in-flight dictation's pill: if the user started a
        // dictation while a call offer was up and then accepted it, the "can't
        // start — busy" message must not yank the live recording/transcribing
        // pill off screen. The message is secondary to what they're doing; the
        // log line above still records it. (Call-capture outcomes fire with
        // `state == .idle`, so "saved"/"failed" pills are unaffected.)
        guard state == .idle else { return }
        if isError {
            soundwavePanel.showError(title)
        } else {
            soundwavePanel.showInfo(title)
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // A first (app) menu is required for the menu bar to be well-formed.
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // **No Format menu here — deliberately.** ⌘B/⌘I/⌘U for the note editor
        // are handled by `RichTextView.performKeyEquivalent`, and a menu item
        // carrying those key equivalents actively BREAKS them: `NSApplication`
        // offers a key equivalent to the main menu *before* the key window, and
        // a Format item claimed ⌘B while its action never reached the text view
        // — so the shortcut was swallowed and the view's handler never ran
        // (reproduced by `RichTextTests.testMainMenuDoesNotSwallowStylingKeys`).
        //
        // Nothing is lost by omitting it: an LSUIElement app shows no menu bar,
        // so this menu exists only to carry key equivalents. The Edit menu above
        // stays because its actions (`copy:`/`paste:`/…) are ones NSTextView
        // genuinely implements, and without it those shortcuts have no home.

        NSApp.mainMenu = mainMenu
    }
}

#if canImport(Sparkle)
// MARK: - Sparkle gentle reminders (SPUStandardUserDriverDelegate)
//
// As a menu-bar-only app (LSUIElement) we have no dock icon and usually no
// window, so Sparkle's scheduled "update available" alert would appear in the
// background where nobody sees it (Sparkle logs a one-time warning about
// exactly this). Instead: when a *scheduled* check finds an update and the app
// isn't in immediate focus, we suppress the alert and badge the menu-bar icon
// amber. The user notices, opens the window, hits "Check for Updates…" in
// Settings (or Sparkle re-presents on the next launch in focus). User-initiated
// checks are untouched — those always show Sparkle's UI directly.
extension AppDelegate: SPUStandardUserDriverDelegate {

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // In immediate focus (e.g. right at launch, app frontmost) Sparkle's
        // own alert is fine; otherwise we take over with the badge.
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        menuBarController.setUpdateBadge(visible: true)
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        menuBarController.setUpdateBadge(visible: false)
    }

    func standardUserDriverWillFinishUpdateSession() {
        menuBarController.setUpdateBadge(visible: false)
    }
}
#endif

// MARK: - MenuBarControllerDelegate

extension AppDelegate: MenuBarControllerDelegate {
    func menuBarControllerDidRequestSettings(_ controller: MenuBarController) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                transcriptionEngine: transcriptionEngine,
                appDelegate: self,
                transcriptStore: transcriptStore
            )
            settingsWindowController?.window?.delegate = self
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func menuBarControllerDidRequestCheckForUpdates(_ controller: MenuBarController) {
        checkForUpdates()
    }

    func menuBarControllerIsCallCapturing(_ controller: MenuBarController) -> Bool {
        // Only while the mic is held — during the brief `.finishing` phase the
        // stop item would be a dead control.
        callCapturePhase == .recording
    }

    func menuBarControllerDidRequestStopCallCapture(_ controller: MenuBarController) {
        endCallCapture()
    }

    func menuBarControllerPendingCallOffer(_ controller: MenuBarController) -> String? {
        callOfferPanel.pendingAppName
    }

    func menuBarControllerDidAcceptCallOffer(_ controller: MenuBarController) {
        guard let appName = callOfferPanel.pendingAppName else { return }
        callOfferPanel.dismissSilently()
        menuBarController.setCallOffer(pending: nil)
        beginCallCapture(appName: appName)
    }

    func menuBarControllerUpdaterAvailable(_ controller: MenuBarController) -> Bool {
        updaterAvailable
    }

    func menuBarControllerDidRequestQuit(_ controller: MenuBarController) {
        NSApp.terminate(nil)
    }

    func menuBarControllerDidRequestTranscribeFile(_ controller: MenuBarController) {
        presentFilePicker()
    }

    func menuBarControllerDidRequestNewNote(_ controller: MenuBarController) {
        stickyPanelManager.createStickyAtCursor()
    }

    func menuBarControllerDidRequestOpenTranscriptions(_ controller: MenuBarController) {
        showTranscriptionsWindow(activate: true)
    }

    func menuBarControllerStyleMenu(_ controller: MenuBarController) -> (activeID: String, styles: [Style]) {
        (ModelManager.activeStyleID, transcriptStore.stylesAlphabetical)
    }

    func menuBarController(_ controller: MenuBarController, didSelectStyleID id: String) {
        // Setter posts activeStyleDidChangeNotification, keeping the window's
        // Styles picker in sync. Prewarm the model unless the user chose Off.
        ModelManager.activeStyleID = id
        if id != ActiveStyle.offID { TranscriptCleaner.prewarm() }
    }

    func menuBarControllerDidRequestRepaste(_ controller: MenuBarController, text: String) {
        // Capture frontmost app now (before menu closes and focus changes)
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        Task {
            // Small delay so the menu has fully closed before we try to insert
            try? await Task.sleep(for: .milliseconds(200))
            let _ = textInserter.insert(text: text, targetPid: pid)
        }
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing == settingsWindowController?.window {
            settingsWindowController = nil
        } else if closing == transcriptionsWindowController?.window {
            transcriptionsWindowController = nil
        }
    }
}

// MARK: - Task reminders

extension AppDelegate {
    fileprivate func startReminders() {
        let launchedAt = Date()
        reminderPanel = ReminderPanel()
        let notifications = ReminderNotifications(store: transcriptStore)
        reminderNotifications = notifications
        Task { @MainActor [weak self] in
            // Ask first whether the system was allowed to announce what came
            // due while the app was quit; if it was, that is not shown again.
            let announced = await ReminderNotifications.authorized()
            guard let self else { return }
            self.reminderScheduler = ReminderScheduler(store: self.transcriptStore,
                                                       announcedBefore: announced ? launchedAt : nil) { [weak self] tasks in
                self?.presentReminder(for: tasks)
            }
        }
        transcriptStore.$notes
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.reminderNotifications?.reschedule()
                self.refreshReminderBadge()
            }
            .store(in: &cancellables)
        notifications.reschedule()
        refreshReminderBadge()
    }

    private func presentReminder(for tasks: [Note]) {
        reminderBellOn = true
        refreshReminderBadge()
        let ids = tasks.map(\.id)
        if tasks.count == 1, let task = tasks.first {
            reminderPanel?.present(
                text: Note.preview(task.text),
                onDone: { [weak self] in
                    guard let store = self?.transcriptStore,
                          let current = store.notes.first(where: { $0.id == task.id }), !current.done else { return }
                    store.toggleNoteDone(id: task.id)
                },
                onSnooze: { [weak self] in
                    self?.transcriptStore.snoozeNote(id: task.id, until: ReminderPlanner.snoozeDate())
                })
        } else {
            // Several at once: one banner that names them, never one that
            // silently replaces another.
            let names = tasks.prefix(3).map { Note.preview($0.text) }.joined(separator: ", ")
            let more = tasks.count > 3 ? ", and \(tasks.count - 3) more" : ""
            reminderPanel?.present(
                text: names + more,
                title: "\(tasks.count) tasks are due",
                doneTitle: "Show Tasks",
                snoozeTitle: "Snooze all",
                onDone: { [weak self] in self?.showTranscriptionsWindow(activate: true) },
                onSnooze: { [weak self] in
                    guard let store = self?.transcriptStore else { return }
                    let until = ReminderPlanner.snoozeDate()
                    for id in ids { store.snoozeNote(id: id, until: until) }
                })
        }
    }

    /// The bell comes on when a reminder fires and goes off when the window
    /// is opened (as in July) or when nothing that alerted is still open.
    /// Un-ticking an old task does not bring it back.
    fileprivate func refreshReminderBadge() {
        let stillOpen = transcriptStore.notes.contains { $0.isTask && !$0.done && $0.reminderFiredAt != nil }
        if !stillOpen { reminderBellOn = false }
        menuBarController.setReminderDue(reminderBellOn)
    }
}

// MARK: - Fetching sync changes

extension AppDelegate {
    /// How often a running Mac asks iCloud for changes. The first real
    /// two-device run (2026-11-21) showed nothing came down after launch:
    /// with no push on the Mac, the engine never fetched by itself.
    static let syncFetchInterval: TimeInterval = 3 * 60

    fileprivate func startSyncFetching() {
        let timer = Timer(timeInterval: Self.syncFetchInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.fetchSyncChanges() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        syncFetchTimer = timer
        syncWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.fetchSyncChanges() }
        }
    }

    /// Does nothing unless sync is on and idle.
    fileprivate func fetchSyncChanges() {
        switch librarySync.status {
        case .upToDate, .failed: Task { await librarySync.syncNow() }
        default: break
        }
    }
}

// MARK: - Push registration

extension AppDelegate {
    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Logger(subsystem: "com.shhhcribble.app", category: "sync").notice("Registered for iCloud change pushes.")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Logger(subsystem: "com.shhhcribble.app", category: "sync").notice("No iCloud change pushes in this build: \(error.localizedDescription, privacy: .public)")
    }
}


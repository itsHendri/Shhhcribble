import AppKit
import ShhhcribbleCore
import SwiftUI

/// Hosts the SwiftUI SettingsView in a regular titled window.
final class SettingsWindowController: NSWindowController {

    convenience init(transcriptionEngine: TranscriptionEngine, appDelegate: AppDelegate, transcriptStore: TranscriptStore) {
        let rootView  = SettingsView(transcriptionEngine: transcriptionEngine, appDelegate: appDelegate, transcriptStore: transcriptStore)
        let hostingVC = NSHostingController(rootView: rootView)

        let window = NSWindow(contentViewController: hostingVC)
        window.title      = "Shhhcribble Settings"
        window.styleMask  = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 440, height: 660))
        window.center()

        self.init(window: window)
    }
}

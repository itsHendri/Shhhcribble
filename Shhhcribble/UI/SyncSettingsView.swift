import SwiftUI
import ShhhcribbleCore

/// Settings › Sync. Off by default. Turning it on always goes through one
/// sheet that says, in plain words, what then leaves this Mac and what never
/// does, because until this switch the app's promise is that nothing does.
struct SyncSettingsView: View {
    @ObservedObject var sync: LibrarySync

    @AppStorage(SyncPrefs.enabledKey) private var enabled = false
    @AppStorage(SyncPrefs.includeDictationsKey) private var includeDictations = true
    @State private var showingDisclosure = false

    var body: some View {
        Form {
            Section {
                Toggle("Sync with iCloud", isOn: Binding(
                    get: { enabled },
                    set: { wantOn in
                        if wantOn { showingDisclosure = true } else { turnOff() }
                    }))
                    .disabled(!LibrarySync.buildCanUseCloudKit)

                if !LibrarySync.buildCanUseCloudKit {
                    InlineWarning(message: "Sync is not available in this build of Shhhcribble.")
                } else {
                    statusRow
                }

                Toggle("Include dictations", isOn: $includeDictations)
                    .disabled(!enabled)
                    .onChange(of: includeDictations) { _, value in sync.includeDictations = value }
            } header: {
                Text("Sync").font(.sectionTitle)
            } footer: {
                Text("Keeps your notes, tasks, documents, dictionary and styles the same on your Macs and your iPhone, "
                     + "through your own iCloud. With Include dictations off, the things you dictate stay on the device you said them on.")
            }

            Section {
                Text(Self.disclosure)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("What sync does with your words").font(.sectionTitle)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingDisclosure) { disclosureSheet }
    }

    /// The same words on the page and in the sheet, so what was agreed to can
    /// be read again afterwards.
    static let disclosure = """
    With sync on, the text of your dictations, notes, tasks, documents, dictionary and your own styles is stored in your iCloud account, in a private database only you can open.

    Apple stores it. Apple can read it unless you have turned on Advanced Data Protection for iCloud, in which case only your devices can.

    Shhhcribble has no server. Nobody at Shhhcribble can see any of it, with sync on or off.

    Audio never syncs. Settings never sync. Turning sync off stops it and leaves your library on this Mac exactly as it is.
    """

    @ViewBuilder
    private var statusRow: some View {
        switch sync.status {
        case .off:
            Label("Off. Nothing leaves this Mac.", systemImage: "icloud.slash")
        case .syncing:
            Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
        case .upToDate(let date):
            Label("Up to date as of \(date.formatted(date: .omitted, time: .shortened))", systemImage: "checkmark.icloud")
        case .needsConfirmation(let count):
            VStack(alignment: .leading, spacing: 8) {
                InlineWarning(message: "\(count) items are no longer on this Mac. Deleting them here would delete them from iCloud and from your other devices too. Nothing has been deleted yet.")
                HStack {
                    Button("Bring Them Back") { Task { await sync.restoreHeldRows() } }
                    Button("Delete Everywhere", role: .destructive) { sync.confirmHeldDeletes() }
                }
            }
        case .unavailable(let why):
            InlineWarning(message: why)
        case .failed(let why):
            InlineWarning(message: "Sync could not finish. \(why)")
        }
    }

    private var disclosureSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Turn on sync?")
                .font(.title3).fontWeight(.semibold)
            Text(Self.disclosure)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Not Now", role: .cancel) { showingDisclosure = false }
                Button("Turn On Sync") {
                    showingDisclosure = false
                    enabled = true
                    sync.includeDictations = includeDictations
                    Task { await sync.enable() }
                }
                .keyboardShortcut(.defaultAction)
                .accentFill()
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func turnOff() {
        enabled = false
        sync.disable()
    }
}

/// The two sync settings, named in one place so the app delegate and the page
/// cannot drift apart.
enum SyncPrefs {
    static let enabledKey = "syncEnabled"
    static let includeDictationsKey = "syncIncludesDictations"
    static let containerID = "iCloud.com.shhhcribble.library"

    static var includeDictations: Bool {
        UserDefaults.standard.object(forKey: includeDictationsKey) as? Bool ?? true
    }
}

import SwiftUI
import ShhhcribbleCore
import AppKit
import UniformTypeIdentifiers

/// Settings › Backup. One page for the three things that keep the library
/// from being lost again: a daily copy in a folder the user chose, an export,
/// and an import that only ever adds.
struct BackupSettingsView: View {
    @ObservedObject var backup: LibraryBackup

    @StateObject private var toast = ToastState()
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                statusRow

                LabeledContent("Folder") {
                    Text(backup.folder?.path(percentEncoded: false) ?? "None chosen")
                        .foregroundStyle(backup.folder == nil ? .secondary : .primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                HStack {
                    Button(backup.folder == nil ? "Choose Folder…" : "Change Folder…") { chooseFolder() }
                    if backup.folder != nil {
                        Button("Back Up Now") {
                            if backup.backUpNow() { toast.flash("Backed up") }
                        }
                    }
                }

                if backup.folderIsInTheCloud {
                    InlineWarning(message: "This folder syncs to a cloud service, so the text in your backups leaves this Mac.")
                }
            } header: {
                Text("Backup").font(.sectionTitle)
            } footer: {
                Text("Shhhcribble keeps a checked copy of your library here once a day and holds on to the last \(LibraryBackup.keepCount). "
                     + "A folder inside iCloud Drive or Dropbox means your text leaves this Mac.")
            }

            Section {
                HStack {
                    Button("Export Library…") { exportLibrary() }
                    Button("Import Library…") { importLibrary() }
                }
                if let problem {
                    InlineWarning(message: problem)
                }
            } header: {
                Text("Move or restore").font(.sectionTitle)
            } footer: {
                Text("The file holds your dictations, notes (with transcribed files and calls), dictionary and styles. Settings and audio are not in it. "
                     + "Import adds what is missing and never replaces what is already here.")
            }
        }
        .formStyle(.grouped)
        .toast(toast)
    }

    // MARK: - Status

    /// Icon and words for every state, never colour alone.
    @ViewBuilder
    private var statusRow: some View {
        switch backup.health {
        case .noFolder:
            InlineWarning(message: "Your library has no backup. Choose a folder and Shhhcribble keeps a copy there every day.")
        case .healthy(let last):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Backed up \(Self.relative(last))")
                    if let counts = backup.lastCounts {
                        Text(Self.describe(counts))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "checkmark.circle")
            }
        case .stale(let last):
            InlineWarning(message: last.map { "The last backup was \(Self.relative($0)). Shhhcribble will try again within the hour, or use Back Up Now." }
                          ?? "No backup has been written to this folder yet. Use Back Up Now.")
        case .failed(let message):
            InlineWarning(message: "The last backup did not work. \(message)")
        }
    }

    static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func describe(_ counts: LibraryCounts) -> String {
        "\(counts.transcripts) dictations and documents, \(counts.notes) notes, "
        + "\(counts.dictionaryEntries) dictionary entries, \(counts.styles) styles"
    }

    static func describe(_ report: MergeReport) -> String {
        guard report.total > 0 else { return "Nothing new to add" }
        var parts: [String] = []
        if report.transcripts > 0 { parts.append("\(report.transcripts) dictations and documents") }
        if report.notes > 0 { parts.append("\(report.notes) notes") }
        if report.dictionaryEntries > 0 { parts.append("\(report.dictionaryEntries) dictionary entries") }
        if report.styles > 0 { parts.append("\(report.styles) styles") }
        return "Added " + parts.joined(separator: ", ")
    }

    // MARK: - Actions

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where Shhhcribble keeps a daily copy of your library."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backup.setFolder(url)
        if backup.lastError == nil { toast.flash("Backed up") }
    }

    private func exportLibrary() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = BackupFiles.exportFileName(for: Date())
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try backup.export(to: url)
            problem = nil
            toast.flash("Library exported")
        } catch {
            problem = error.localizedDescription
        }
    }

    private func importLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if let sqlite = UTType(filenameExtension: BackupFiles.fileExtension) {
            panel.allowedContentTypes = [sqlite]
        }
        panel.prompt = "Import"
        panel.message = "Choose a Shhhcribble library file. Nothing already in your library is changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let report = try backup.importLibrary(from: url)
            problem = nil
            toast.flash(Self.describe(report))
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// The one quiet line the Dictations and Notes panes show until a backup
/// folder is chosen. It names the risk and offers the way out; "Not now" hides
/// it until the next launch rather than for good, because the risk does not go
/// away by being dismissed.
struct BackupNudge: View {
    /// False when a folder is set but backups have stopped working.
    var hasFolder: Bool = false
    var onChoose: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            Text(hasFolder ? "Your library has not been backed up lately." : "Your library has no backup.")
                .font(.system(size: DesignSystem.ChromeText.control))
            Spacer(minLength: 8)
            Button(hasFolder ? "Open Backup…" : "Choose Folder…", action: onChoose)
                .controlSize(.small)
            Button("Not Now", action: onDismiss)
                .controlSize(.small)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, DesignSystem.paneHorizontalInset)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

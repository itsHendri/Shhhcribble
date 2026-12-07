import SwiftUI
import ShhhcribbleCore
import AppKit

/// The reader for a **document**, an import or a call capture: the summary
/// and its to-dos on top, then the transcript, with copy and delete in the
/// header. The summary is made on-device, on demand. One scrolling page since
/// 2026-11-24 (Hendri's pick, the same as a note on both apps); it used to be
/// Transcript | Summary tabs.
///
/// Lives on the Notes shelf, which is the one list of things you keep
/// (2026-08-28). Summaries exist only here — a quick dictation is read in the
/// day stream and let go.
struct TranscriptDetail: View {
    let transcript: Transcript
    @ObservedObject var store: TranscriptStore
    /// The pane's toast, shared with the list so a pin from either side gets
    /// the same confirmation in the same place.
    @ObservedObject var toast: ToastState

    @EnvironmentObject private var undo: UndoState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SummaryBlock(
                        text: transcript.text,
                        summary: transcript.summary,
                        actionItems: transcript.actionItems,
                        generatedAt: transcript.summaryGeneratedAt,
                        addedMarker: { item in
                            guard let note = store.noteForActionItem(transcriptID: transcript.id, item: item.text) else { return nil }
                            return note.isTask ? "In Tasks" : "In Notes"
                        },
                        onAdd: { item in
                            _ = store.promoteActionItem(transcriptID: transcript.id, item: item.text)
                            toast.flash("Added to Tasks")
                        },
                        onResult: { result in
                            store.updateSummary(id: transcript.id, summary: result.summary, actionItems: result.actionItems)
                        },
                        onCopy: { copy(text: $0) },
                        explainsUnavailable: true
                    )
                    Text(transcript.text)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// Into the bin, with the Undo line (Hendri, 2026-11-20). A transcribed
    /// file's .txt sidecar is not touched either way.
    private func moveToBin() {
        let id = transcript.id
        store.trashTranscript(id: id)
        undo.show("Moved to Recently Deleted") { [store] in store.restoreTranscript(id: id) }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    // Neutral for every source. The accent was doing no work
                    // here — the meta line underneath already names the source,
                    // and colouring an identity glyph made it read as a status
                    // (human's call, 2026-07-27).
                    Image(systemName: transcript.source.icon)
                        .foregroundStyle(.secondary)
                    Text(transcript.menuTitle).font(.headline).lineLimit(1)
                    if let style = currentStyleName, !style.isEmpty {
                        // Shows the transform style a dictation was shaped with;
                        // Default clean-up / Off / file transcripts leave it nil.
                        TagCapsule(style)
                    }
                }
                Text(metaLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            // Copy · delete only. Save-as-.txt and reveal-in-Finder were
            // dropped in the redesign: a .txt sidecar is already written beside
            // the source at transcription time, and the source itself is often
            // ephemeral (a WhatsApp file, a since-deleted upload) — the
            // transcript is the durable artifact.
            HStack(spacing: 6) {
                Button(action: copy) { Image(systemName: "square.on.square") }
                    .help("Copy transcript")
                    .accessibilityLabel("Copy transcript")
                Button(role: .destructive) { moveToBin() } label: { Image(systemName: "trash") }
                    .help("Delete transcript")
                    .accessibilityLabel("Delete transcript")
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
    }

    /// The style label to show on this transcript: the style's *current* name
    /// (looked up live by id, so a rename propagates to old tags), falling back to
    /// the snapshot name if the style was since deleted.
    private var currentStyleName: String? {
        if let id = transcript.styleID, let s = store.styles.first(where: { $0.id.uuidString == id }) {
            return s.name
        }
        return transcript.styleName
    }

    private var metaLine: String {
        var parts: [String] = [transcript.source.label]
        parts.append(transcript.createdAt.formatted(date: .abbreviated, time: .shortened))
        if let d = transcript.durationSec, d > 0 { parts.append(Transcript.durationString(d)) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Actions

    private func copy() { copy(text: transcript.text) }

    private func copy(text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        toast.flash("Copied")
    }
}

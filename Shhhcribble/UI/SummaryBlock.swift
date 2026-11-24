import SwiftUI
import ShhhcribbleCore

/// A summary and its to-dos, shown at the top of whatever it summarises: a
/// note, a transcribed file or a call (Hendri's pick, 2026-11-24, row 2 A:
/// "summary on top", the same as the iPhone, and for calls and files too, so
/// the old Transcript | Summary tabs went).
///
/// The block runs the on-device summariser itself and hands the result back,
/// so the note reader and the document reader share one piece of UI and one
/// set of states: nothing yet, working, done, failed.
struct SummaryBlock: View {
    /// The words to summarise.
    let text: String
    let summary: String?
    let actionItems: [ActionItem]
    let generatedAt: Date?
    /// "In Tasks" (or similar) when this item was already added; nil offers Add.
    let addedMarker: (ActionItem) -> String?
    let onAdd: (ActionItem) -> Void
    let onResult: (TranscriptSummarizer.Result) -> Void
    let onCopy: (String) -> Void
    /// The latest words, read when Summarize is clicked. A note's editor runs
    /// ahead of the store by its save debounce, so the note reader flushes and
    /// hands back what is on screen; without this the last words typed would
    /// be left out.
    var freshText: (() -> String)? = nil
    /// When the on-device model can't run here, say why instead of showing
    /// nothing. On for a call or file, where a summary is the point; off for a
    /// note, where the line would sit on every long note.
    var explainsUnavailable = false

    @State private var isSummarizing = false
    /// Non-nil only while a long transcript is summarised in sections.
    @State private var progress: TranscriptSummarizer.Progress?
    @State private var error: String?
    @State private var didPrewarm = false

    private var hasSummary: Bool {
        !(summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the on-device summariser can run on this Mac.
    static var summarizerAvailable: Bool {
        if case .unavailable = TranscriptSummarizer.availability { return false }
        return true
    }

    private var available: Bool { Self.summarizerAvailable }

    /// Whether the block draws anything at all: a summary to show, a way to
    /// make one, or the reason it can't be made.
    var isVisible: Bool { hasSummary || available || explainsUnavailable }

    var body: some View {
        if isVisible {
            VStack(alignment: .leading, spacing: 8) {
                if let summary, hasSummary {
                    Label("Summary", systemImage: "text.badge.star")
                        .font(.system(size: DesignSystem.ChromeText.secondary, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(summary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !actionItems.isEmpty {
                        Label("To do", systemImage: "checklist")
                            .font(.system(size: DesignSystem.ChromeText.secondary, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        ForEach(Array(actionItems.enumerated()), id: \.offset) { _, item in
                            itemRow(item)
                        }
                    }
                }
                if let error { InlineWarning(message: error) }
                footer
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(DesignSystem.fillSubtle),
                        in: RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous))
        }
    }

    private func itemRow(_ item: ActionItem) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.text).textSelection(.enabled)
                    if let label = item.owner.label { TagCapsule(label) }
                }
                // The sentence it came from: what SummaryGuard checked, so the
                // item can be judged rather than taken on trust.
                if !item.quote.isEmpty {
                    Text("\u{201C}\(item.quote)\u{201D}")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let marker = addedMarker(item) {
                Text(marker)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 28)
            } else {
                Button { onAdd(item) } label: {
                    Label("Add task", systemImage: "plus.circle")
                        .font(.system(size: DesignSystem.ChromeText.control, weight: .medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .help("Add to Tasks")
                .accessibilityLabel("Add to Tasks: \(item.text)")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if isSummarizing {
            HStack(spacing: 8) {
                // Determinate only where the fraction is really known.
                switch progress {
                case .section(let index, let total):
                    ProgressView(value: Double(index), total: Double(total)).frame(maxWidth: 160)
                    Text("Summarizing section \(index) of \(total)…").monospacedDigit()
                case .combining:
                    ProgressView().controlSize(.small)
                    Text("Combining sections…")
                case nil:
                    ProgressView().controlSize(.small)
                    Text("Summarizing…")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 12) {
                if available {
                    Button(action: generate) {
                        Label(hasSummary ? "Summarize again" : "Summarize", systemImage: "sparkles")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    // Warm the model when the pointer reaches the button, not
                    // for every item opened: arrowing through the shelf would
                    // otherwise start a session per row.
                    .onHover { inside in
                        guard inside, !didPrewarm else { return }
                        didPrewarm = true
                        TranscriptSummarizer.prewarm()
                    }
                } else if !hasSummary, explainsUnavailable,
                          case .unavailable(let reason) = TranscriptSummarizer.availability {
                    InlineWarning(message: "Summaries can't be made on this Mac. \(reason)")
                }
                if let summary, hasSummary {
                    Button { onCopy(copyText(summary)) } label: {
                        Label("Copy summary", systemImage: "square.on.square")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                Spacer()
                if hasSummary, let at = generatedAt {
                    Text("Made \(at.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: DesignSystem.ChromeText.control, weight: .medium))
        }
    }

    private func copyText(_ summary: String) -> String {
        guard !actionItems.isEmpty else { return summary }
        return summary + "\n\nTo do:\n" + actionItems.map { item in
            if let label = item.owner.label { return "• \(item.text) (\(label))" }
            return "• \(item.text)"
        }.joined(separator: "\n")
    }

    private func generate() {
        let input = freshText?() ?? text
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSummarizing else { return }
        isSummarizing = true
        progress = nil
        error = nil
        Task {
            defer { isSummarizing = false; progress = nil }
            // The callback can arrive on any thread; @State is written on the
            // main actor.
            let result = await TranscriptSummarizer.summarize(input) { p in
                Task { @MainActor in progress = p }
            }
            if let result {
                onResult(result)
            } else {
                error = "Couldn’t make a summary. Try again."
            }
        }
    }
}

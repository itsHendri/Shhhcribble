import SwiftUI
import ShhhcribbleCore

/// The Recently Deleted page: one bin for everything deleted, notes,
/// dictations and documents alike (Hendri, 2026-11-20, on the Design canvas:
/// "if I delete notes or dictations or anything really, it can go into one
/// environment"). It has its own rail item, shown only while the bin holds
/// something.
///
/// A deleted item is read-only here. It can be restored, or deleted for good
/// (which asks first). Each row says in words what it was, so nothing is told
/// apart by an icon alone.
struct RecentlyDeletedView: View {
    @ObservedObject var store: TranscriptStore
    /// Owned by the shell, like the Notes selection, so it survives a trip
    /// through another rail item.
    @Binding var selection: UUID?

    @State private var confirmingEmpty = false
    @State private var confirmingDelete: BinItem?

    private var items: [BinItem] { store.binItems }
    private var selected: BinItem? { items.first { $0.id == selection } ?? items.first }

    var body: some View {
        HStack(spacing: 0) {
            list
                .frame(width: 300)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // Expiry runs at launch; a menu-bar app can stay up for weeks, so let
        // go of anything past its 30 days whenever the page is opened too.
        .onAppear { store.purgeTrash() }
        .alert("Empty Recently Deleted?", isPresented: $confirmingEmpty) {
            Button("Delete \(items.count == 1 ? "1 Item" : "\(items.count) Items")", role: .destructive) {
                store.emptyTrash()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Everything in Recently Deleted is deleted for good. This can't be undone.")
        }
        .alert("Delete for good?", isPresented: Binding(
            get: { confirmingDelete != nil },
            set: { if !$0 { confirmingDelete = nil } }
        ), presenting: confirmingDelete) { item in
            Button("Delete", role: .destructive) { deleteForGood(item) }
            Button("Cancel", role: .cancel) { }
        } message: { item in
            Text("“\(item.title)” is deleted for good. This can't be undone.")
        }
    }

    // MARK: - List

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Recently Deleted")
                    .font(.sectionTitle)
                Text("Everything you delete waits here for \(TranscriptStore.trashRetentionDays) days, then goes for good.")
                    .font(.system(size: DesignSystem.ChromeText.secondary))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.top, DesignSystem.paneTopInset)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        row(item)
                    }
                }
                .padding(.horizontal, 8)
            }

            Divider()
            Button(role: .destructive) { confirmingEmpty = true } label: {
                Text("Empty Recently Deleted")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .controlSize(.large)
            .disabled(items.isEmpty)
            .padding(12)
        }
    }

    private func row(_ item: BinItem) -> some View {
        let isSelected = item.id == selected?.id
        return Button { selection = item.id } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: DesignSystem.ChromeText.body))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Text("\(item.kindLabel) · \(daysLeftText(item))")
                    .font(.system(size: DesignSystem.ChromeText.secondary))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(DesignSystem.fillHover) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("\(item.title), \(item.kindLabel), \(daysLeftText(item))")
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let item = selected {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("\(item.kindLabel), deleted \(deletedAgo(item)). It goes for good \(goesInText(item)).")
                        .font(.system(size: DesignSystem.ChromeText.body))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { restore(item) } label: { Text("Restore").frame(minHeight: 44) }
                        .buttonStyle(.borderedProminent)
                        .accentFill()
                        .controlSize(.large)
                    Button(role: .destructive) { confirmingDelete = item } label: { Text("Delete Now").frame(minHeight: 44) }
                        .controlSize(.large)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous)
                        .fill(Color.primary.opacity(DesignSystem.fillSubtle))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous)
                        .stroke(Color.primary.opacity(DesignSystem.strokeSubtle), lineWidth: 1)
                )

                ScrollView {
                    Text(item.text.isEmpty ? "Nothing was written in this one." : item.text)
                        .font(.system(size: DesignSystem.ChromeText.body))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Read only while it is in Recently Deleted.")
                    .font(.system(size: DesignSystem.ChromeText.secondary))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.top, DesignSystem.paneTopInset)
            .padding(.bottom, 16)
        } else {
            ContentUnavailableView("Nothing in Recently Deleted",
                                   systemImage: "trash",
                                   description: Text("Deleted notes, dictations and documents wait here for \(TranscriptStore.trashRetentionDays) days."))
        }
    }

    // MARK: - Actions

    private func restore(_ item: BinItem) {
        switch item {
        case .note(let n): store.restoreNote(id: n.id)
        case .transcript(let t): store.restoreTranscript(id: t.id)
        }
        selection = nil
    }

    private func deleteForGood(_ item: BinItem) {
        switch item {
        case .note(let n): store.deleteNote(id: n.id)
        case .transcript(let t): store.delete(t.id)
        }
        selection = nil
    }

    // MARK: - Words

    private func daysLeftText(_ item: BinItem) -> String {
        let days = item.daysLeft()
        switch days {
        case 0: return "goes today"
        case 1: return "1 day left"
        default: return "\(days) days left"
        }
    }

    private func goesInText(_ item: BinItem) -> String {
        let days = item.daysLeft()
        switch days {
        case 0: return "today"
        case 1: return "tomorrow"
        default: return "in \(days) days"
        }
    }

    private func deletedAgo(_ item: BinItem) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: item.deletedAt, relativeTo: Date())
    }
}

import SwiftUI
import ShhhcribbleCore

/// The task column: always open on the right of the window (Hendri's pick C on
/// the Design canvas, 2026-11-20: "I can always see tasks but still navigate
/// between other items"; it does not fold away).
///
/// From the top: Add a task, To confirm (spoken meetings waiting for a yes),
/// Overdue, Today, Upcoming, then No date and Done folded at the foot. Due
/// words always say what they mean ("overdue", "today 15:00"), so nothing
/// rests on colour.
struct TaskColumnView: View {
    @ObservedObject var store: TranscriptStore

    @EnvironmentObject private var undo: UndoState
    @State private var newTask = ""
    @State private var showNoDate = false
    @State private var showDone = false
    @State private var editing: UUID?
    @State private var changingMeeting: UUID?
    @State private var calendarError: String?
    @State private var confirming: Set<UUID> = []
    @FocusState private var addFocused: Bool

    static let width: CGFloat = 250

    private var sections: TaskSections.Sections {
        TaskSections.sections(of: store.notes, now: Date(), calendar: .current)
    }

    var body: some View {
        // Redrawn every minute, so "today" and "overdue" move on at midnight
        // in a window left open.
        TimelineView(.everyMinute) { _ in content }
    }

    private var content: some View {
        let s = sections
        return VStack(alignment: .leading, spacing: 0) {
            header(s)
            addField
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            ScrollView {
                // Not lazy: each row anchors a popover, and a recycled row
                // would orphan it. The list is short.
                VStack(alignment: .leading, spacing: 2) {
                    if !store.pendingMeetings.isEmpty {
                        groupTitle("To confirm")
                        ForEach(store.pendingMeetings) { MeetingCard(note: $0, store: store,
                                                                    changing: $changingMeeting,
                                                                    isConfirming: confirming.contains($0.id),
                                                                    addToCalendar: confirm) }
                    }
                    group("Overdue", s.overdue)
                    group("Today", s.today)
                    group("Upcoming", s.upcoming)
                    folded("No date", s.noDate, isOpen: $showNoDate)
                    folded("Done", s.done, isOpen: $showDone)
                    if s.overdue.isEmpty && s.today.isEmpty && s.upcoming.isEmpty && s.noDate.isEmpty
                        && store.pendingMeetings.isEmpty {
                        Text("Nothing to do. Type a task above, or say \"Reminder\" to the recorder.")
                            .font(.system(size: DesignSystem.ChromeText.secondary))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(DesignSystem.fillSubtle))
        .alert("Not added to the calendar", isPresented: Binding(
            get: { calendarError != nil }, set: { if !$0 { calendarError = nil } }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(calendarError ?? "")
        }
    }

    // MARK: - Parts

    private func header(_ s: TaskSections.Sections) -> some View {
        HStack {
            Text("Tasks").font(.sectionTitle)
            Spacer()
            if s.dueCount > 0 {
                Text("\(s.dueCount) due")
                    .font(.system(size: DesignSystem.ChromeText.secondary))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, DesignSystem.paneTopInset)
        .padding(.bottom, 10)
    }

    private var addField: some View {
        TextField("Add a task", text: $newTask)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($addFocused)
            .onSubmit(add)
            .help("Type a task. A day or time in it, like \"Friday at three\", becomes its due time.")
            .accessibilityLabel("Add a task")
    }

    private func groupTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: DesignSystem.ChromeText.micro, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.top, 12)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func group(_ title: String, _ tasks: [Note]) -> some View {
        if !tasks.isEmpty {
            groupTitle(title)
            ForEach(tasks) { row($0) }
        }
    }

    @ViewBuilder
    private func folded(_ title: String, _ tasks: [Note], isOpen: Binding<Bool>) -> some View {
        if !tasks.isEmpty {
            Button {
                withAnimation(DesignSystem.motion(.easeOut(duration: DesignSystem.motionQuick))) { isOpen.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOpen.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: DesignSystem.ChromeText.micro, weight: .semibold))
                        .accessibilityHidden(true)
                    Text("\(title) (\(tasks.count))")
                        .font(.system(size: DesignSystem.ChromeText.secondary, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(tasks.count) tasks, \(isOpen.wrappedValue ? "shown" : "hidden")")
            if isOpen.wrappedValue {
                ForEach(tasks) { row($0) }
            }
        }
    }

    private func row(_ task: Note) -> some View {
        HStack(alignment: .top, spacing: 2) {
            Button { store.toggleNoteDone(id: task.id) } label: {
                Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(task.done ? .secondary : .primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.done ? "Mark \(Note.preview(task.text)) not done" : "Mark \(Note.preview(task.text)) done")

            Button { editing = task.id } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Note.preview(task.text).isEmpty ? "Untitled task" : Note.preview(task.text))
                        .font(.system(size: DesignSystem.ChromeText.body))
                        .strikethrough(task.done)
                        .foregroundStyle(task.done ? .secondary : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let meta = Self.dueWords(task) {
                        if meta.hasPrefix("overdue"), !task.done {
                            // The shared overdue fill (the look pick, 2026-11-24).
                            // The word "overdue" is what says it; the fill only
                            // helps it stand out.
                            Text(meta)
                                .font(.system(size: DesignSystem.ChromeText.secondary, weight: .semibold))
                                .foregroundStyle(Color(look: Look.overdueText))
                                .padding(.horizontal, 4)
                                .background(Color(look: Look.overdueFill),
                                            in: RoundedRectangle(cornerRadius: DesignSystem.radiusBadge))
                        } else {
                            Text(meta)
                                .font(.system(size: DesignSystem.ChromeText.secondary))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: Binding(get: { editing == task.id }, set: { if !$0 { editing = nil } }),
                     arrowEdge: .leading) {
                TaskEditor(task: task, store: store, onBin: { bin(task) }, onClose: { editing = nil })
            }
            .contextMenu { menu(task) }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func menu(_ task: Note) -> some View {
        if !task.done && task.dueAt != nil {
            Button("Snooze 10 Minutes") { store.snoozeNote(id: task.id, until: ReminderPlanner.snoozeDate()) }
        }
        Button("Edit…") { editing = task.id }
        Button("Make It a Note") { store.setNoteIsTask(id: task.id, isTask: false) }
        Divider()
        Button("Delete") { bin(task) }
    }

    // MARK: - Actions

    private func add() {
        guard let parsed = TaskInput.parse(newTask) else { return }
        _ = store.addTask(text: parsed.text, dueAt: parsed.due, dueAllDay: parsed.allDay)
        newTask = ""
        addFocused = true
    }

    /// A deleted task has no bin (Hendri, 2026-12-07): it waits out the Undo
    /// line, then goes for good. Binning it first is what lets Undo bring it
    /// back; a second delete replacing the Undo line does not stop this one.
    private func bin(_ task: Note) {
        editing = nil
        store.trashNote(id: task.id)
        undo.show("Task deleted") { [store] in store.restoreNote(id: task.id) }
        Task { @MainActor [store] in
            try? await Task.sleep(for: UndoState.duration + .seconds(1))
            store.deleteTaskIfStillBinned(id: task.id)
        }
    }

    private func confirm(_ meeting: Note) {
        // One write per meeting: the button is off while this runs, and the
        // meeting must still be waiting when it starts.
        guard !confirming.contains(meeting.id),
              let current = store.pendingMeetings.first(where: { $0.id == meeting.id }) else { return }
        confirming.insert(meeting.id)
        Task {
            defer { confirming.remove(meeting.id) }
            // Settled first, so a second click or a restore from the bin can
            // never add it twice. Put back to waiting if the calendar refused.
            store.setNoteEventState(id: current.id, .confirmed)
            if let error = await CalendarWriter.add(current) {
                store.setNoteEventState(id: current.id, .pending)
                calendarError = error
            }
        }
    }

    // MARK: - Words

    /// "overdue · Tue 15:00", "today 15:00", "today", "Fri 27 Nov".
    static func dueWords(_ task: Note, now: Date = Date(), calendar: Calendar = .current) -> String? {
        if task.done, let at = task.completedAt {
            return "done " + at.formatted(.dateTime.day().month(.abbreviated))
        }
        guard let due = task.dueAt else { return nil }
        let time = task.dueAllDay ? nil : due.formatted(date: .omitted, time: .shortened)
        let day: String
        if calendar.isDate(due, inSameDayAs: now) { day = "today" }
        else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(due, inSameDayAs: tomorrow) { day = "tomorrow" }
        else { day = due.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) }
        let when = [day, time].compactMap { $0 }.joined(separator: " ")
        let overdue = due < calendar.startOfDay(for: now)
        return overdue ? "overdue · \(when)" : when
    }
}

// MARK: - Editing a task

private struct TaskEditor: View {
    let task: Note
    @ObservedObject var store: TranscriptStore
    let onBin: () -> Void
    let onClose: () -> Void

    @State private var text = ""
    @State private var hasDue = false
    @State private var due = Date()
    @State private var allDay = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Task", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .onSubmit { save(); onClose() }
            Toggle("Due", isOn: $hasDue)
            if hasDue {
                Toggle("All day", isOn: $allDay)
                DatePicker("When", selection: $due,
                           displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            }
            HStack {
                Button("Delete", role: .destructive, action: onBin)
                Spacer()
                Button("Done") { save(); onClose() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .accentFill()
            }
            .controlSize(.large)
        }
        .controlSize(.large)
        .padding(16)
        .frame(width: 300)
        .onAppear {
            text = task.text.trimmingCharacters(in: .whitespacesAndNewlines)
            hasDue = task.dueAt != nil
            due = task.dueAt ?? ReminderPlanner.allDayAlertDate(onSameDayAs: Date(), calendar: .current)
            allDay = task.dueAllDay
        }
        .onDisappear(perform: save)
    }

    private func save() {
        guard var current = store.notes.first(where: { $0.id == task.id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Compared trimmed on both sides, so opening and closing the editor
        // never counts as an edit or drops the task's styling.
        if !trimmed.isEmpty, trimmed != current.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            current.text = trimmed
            current.richText = nil
            store.updateNote(current)
        }
        let newDue: Date? = hasDue
            ? (allDay ? ReminderPlanner.allDayAlertDate(onSameDayAs: due, calendar: .current) : due)
            : nil
        if newDue != task.dueAt || (hasDue && allDay != task.dueAllDay) {
            store.setNoteDue(id: task.id, dueAt: newDue, allDay: allDay)
        }
    }
}

// MARK: - A spoken meeting waiting for a yes

/// Hendri's pick 1: a card with the event spelled out, what was said, and
/// Add to calendar / Change / Not a meeting. Nothing reaches the calendar and
/// nobody is invited before Add to calendar.
private struct MeetingCard: View {
    let note: Note
    @ObservedObject var store: TranscriptStore
    @Binding var changing: UUID?
    let isConfirming: Bool
    let addToCalendar: (Note) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(kicker)
                .font(.system(size: DesignSystem.ChromeText.micro, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(Note.preview(note.text))
                .font(.system(size: DesignSystem.ChromeText.body, weight: .semibold))
                .lineLimit(2)
            Text(whenWords)
                .font(.system(size: DesignSystem.ChromeText.secondary))
                .foregroundStyle(.secondary)
            if let raw = note.rawText, !raw.isEmpty {
                Text("“\(raw)”")
                    .font(.system(size: DesignSystem.ChromeText.secondary))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(DesignSystem.strokeStrong)).frame(width: 2)
                    }
            }
            VStack(alignment: .leading, spacing: 4) {
                Button { addToCalendar(note) } label: {
                    Text(isConfirming ? "Adding…" : "Add to Calendar").frame(maxWidth: .infinity, minHeight: 44)
                }
                    .buttonStyle(.borderedProminent)
                    .accentFill()
                    .disabled(note.eventStart == nil || isConfirming)
                HStack(spacing: 4) {
                    Button { changing = note.id } label: { Text("Change").frame(maxWidth: .infinity, minHeight: 44) }
                        .popover(isPresented: Binding(get: { changing == note.id }, set: { if !$0 { changing = nil } })) {
                            MeetingEditor(note: note, store: store)
                        }
                    Button { store.setNoteEventState(id: note.id, .dismissed) } label: {
                        Text("Not a Meeting").frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            .controlSize(.large)
            .padding(.top, 2)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous)
                .fill(Color.primary.opacity(DesignSystem.fillHover))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.radiusControl, style: .continuous)
                .strokeBorder(Color.primary.opacity(DesignSystem.strokeStrong), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Meeting to confirm: \(Note.preview(note.text)), \(whenWords)")
    }

    private var kicker: String {
        let from = note.origin == .recorder ? "from the recorder, " : (note.origin == .phone ? "from the phone, " : "")
        return "MEETING TO CONFIRM · " + (from + note.createdAt.formatted(date: .omitted, time: .shortened)).uppercased()
    }

    private var whenWords: String {
        guard let start = note.eventStart else { return "No day or time was heard. Use Change to set one." }
        if note.eventAllDay {
            return start.formatted(.dateTime.weekday(.wide).day().month(.wide)) + ", all day"
        }
        let day = start.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let from = start.formatted(date: .omitted, time: .shortened)
        let to = (note.eventEnd ?? start.addingTimeInterval(SpokenIntent.defaultMeetingLength)).formatted(date: .omitted, time: .shortened)
        return "\(day), \(from) to \(to)"
    }
}

private struct MeetingEditor: View {
    let note: Note
    @ObservedObject var store: TranscriptStore
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var start = Date()
    @State private var end = Date()
    @State private var allDay = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Meeting", text: $title).textFieldStyle(.roundedBorder)
            Toggle("All day", isOn: $allDay)
            DatePicker("Starts", selection: $start, displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
                .onChange(of: start) { _, newStart in
                    if end <= newStart { end = newStart.addingTimeInterval(SpokenIntent.defaultMeetingLength) }
                }
            if !allDay {
                DatePicker("Ends", selection: $end, in: start..., displayedComponents: [.date, .hourAndMinute])
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let calendar = Calendar.current
                    let s = allDay ? calendar.startOfDay(for: start) : start
                    // An all-day event ends on its own day: an end at the next
                    // midnight shows as two days in Calendar.
                    let e = allDay ? s : end
                    store.setNoteEvent(id: note.id, title: title.isEmpty ? note.text : title, start: s, end: e, allDay: allDay)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accentFill()
            }
            .controlSize(.large)
        }
        .controlSize(.large)
        .padding(16)
        .frame(width: 320)
        .onAppear {
            title = note.text
            start = note.eventStart ?? Date()
            end = note.eventEnd ?? start.addingTimeInterval(SpokenIntent.defaultMeetingLength)
            allDay = note.eventAllDay
        }
    }
}

import SwiftUI
import SwiftData

/// Detail view showing all tasks due on a specific date.
///
/// Includes an overdue carry-forward section at the top for past-due
/// incomplete tasks, followed by tasks due on the selected day.
struct CalendarDayDetailView: View {

    let date: Date
    let projection: CalendarTaskProjection

    var selectedCalendars: Set<String> = []
    var revision = 0
    var reader = DeviceAgendaReader()
    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @State private var result: CalendarAgendaResult?

    init(date: Date, projection: CalendarTaskProjection, selectedCalendars: Set<String> = [],
         revision: Int = 0, reader: DeviceAgendaReader = DeviceAgendaReader()) {
        self.date = date
        self.projection = projection
        self.selectedCalendars = selectedCalendars
        self.revision = revision
        self.reader = reader
    }

    var body: some View {
        let sections = projection.sections(on: date)
        let overdueTasks = sections.overdue
        let dueTasks = sections.due
        let tasks = (overdueTasks + dueTasks).map(\.task)
        let request = CalendarAgendaRequest(date: date, calendar: calendar, selection: selectedCalendars, revision: revision,
                              tasks: selectedCalendars.isEmpty ? [] : tasks.map {
                                  .init(id: $0.id, created: $0.createdDate, modified: $0.lastModifiedDate)
                              })
        let appointments = result?.appointments(for: request) ?? []
        return List {
            if !appointments.isEmpty {
                Section("Appointments") {
                    ForEach(appointments) { appointment in
                        VStack(alignment: .leading) {
                            Text(verbatim: appointment.title)
                            if appointment.allDay {
                                Text("All-day").font(.caption)
                                    .accessibilityValue(Text(date, format: .dateTime.weekday(.wide).month(.wide).day()))
                            } else {
                                Text(appointment.start..<max(appointment.start, appointment.end), format: .interval.day().month().hour().minute())
                                    .font(.caption)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            // Overdue carry-forward
            if !overdueTasks.isEmpty {
                Section {
                    ForEach(overdueTasks) { row in
                        let link = NavigationLink(value: row.task) {
                            OverdueTaskRow(data: row.data)
                        }
                        if row.data.isCalDAVSeriesReadOnly { link } else { link.draggable(row.id) }
                    }
                } header: {
                    Label("Overdue", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            // Tasks due on selected date
            Section {
                if dueTasks.isEmpty && overdueTasks.isEmpty && appointments.isEmpty {
                    ContentUnavailableView {
                        Label("No Tasks", systemImage: "calendar")
                    } description: {
                        Text("No tasks are due on this date.")
                    }
                } else {
                    ForEach(dueTasks) { row in
                        let link = NavigationLink(value: row.task) {
                            DayTaskRow(data: row.data)
                        }
                        if row.data.isCalDAVSeriesReadOnly { link } else { link.draggable(row.id) }
                    }
                }
            } header: {
                if !dueTasks.isEmpty {
                    Text(date, format: .dateTime.weekday(.wide).month(.wide).day())
                }
            }
        }
        .task(id: request) {
            guard !request.selection.isEmpty else { return }
            let (storeID, rows) = await reader.appointments(date: date, calendar: calendar, selected: request.selection)
            guard !Task.isCancelled else { return }
            let live = TaskListHelpers.liveModels(tasks, in: context)
            result = CalendarAgendaResult(request: request, rows: CalendarAgendaMirrors.visible(rows, storeID: storeID, tasks: live, context: context))
        }
    }
}

// MARK: - Overdue Task Row

struct OverdueTaskRow: View {
    let data: TaskGlanceData

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: data.title)
                    .font(.subheadline)

                if let dueLabel = dueDateLabel() {
                    Text("Due \(dueLabel)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(data.title), overdue")
        .accessibilityValue(data.spokenAllDayDueDate() ?? "")
    }

    func dueDateLabel(timeZone: TimeZone = .current) -> String? {
        guard let due = data.dueDate else { return nil }
        if data.isDueDateOnly {
            return DueDateFormatter.format(due, isDateOnly: data.isDueDateOnly, timeZone: timeZone)
        }
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        return due.formatted(Date.RelativeFormatStyle(presentation: .named, calendar: calendar))
    }
}

// MARK: - Day Task Row

struct DayTaskRow: View {
    let data: TaskGlanceData

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: data.status.systemImageName)
                .font(.body)
                .foregroundStyle(data.status == .completed ? .green : .accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: data.title)
                    .font(.subheadline)
                    .strikethrough(data.status == .completed)
                    .foregroundStyle(data.status == .completed ? .secondary : .primary)

                if data.priority != .none {
                    Text(data.priority.displayName)
                        .font(.caption2)
                        .foregroundStyle(priorityColor)
                }
            }

            Spacer()

            if let dueLabel = dueDateLabel() {
                Text(dueLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        // `"\(title), \(done ? "completed" : "pending")"` extracts as `%@, %@`: both halves are
        // placeholders, so neither word ever reaches a translator.
        .accessibilityLabel(data.status == .completed
            ? String(localized: "calendar.day.task.a11y.completed",
                     defaultValue: "\(data.title), completed",
                     comment: "VoiceOver label for a task row in the calendar's day list when the task is done. The placeholder is the user-entered task title.")
            : String(localized: "calendar.day.task.a11y.pending",
                     defaultValue: "\(data.title), pending",
                     comment: "VoiceOver label for a task row in the calendar's day list when the task is not done yet. The placeholder is the user-entered task title."))
        .accessibilityValue(data.spokenAllDayDueDate() ?? "")
    }

    func dueDateLabel(timeZone: TimeZone = .current) -> String? {
        data.dueDate.map {
            DueDateFormatter.format($0, isDateOnly: data.isDueDateOnly, timeZone: timeZone,
                                    timedStyle: .dateTime.hour().minute())
        }
    }

    private var priorityColor: Color {
        data.priority.color
    }
}

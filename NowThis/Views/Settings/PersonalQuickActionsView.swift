import SwiftUI

struct PersonalQuickActionMenu: View {
    let run: (TaskBatchEdit) -> Void
    let manage: () -> Void

    var body: some View {
        Menu("Quick Actions", systemImage: "bolt") {
            PersonalQuickActionButtons(run: run, manage: manage)
        }
    }
}

/// Shared by the context menu and the VoiceOver actions of combined task elements.
struct PersonalQuickActionButtons: View {
    let run: (TaskBatchEdit) -> Void
    let manage: () -> Void

    var body: some View {
        ForEach(PersonalQuickActionStore.shared.actions) { action in
            Button {
                let day = action.day?.resolve(from: .now, calendar: .current)
                run(TaskBatchEdit(dueDay: day, tagName: action.tag.isEmpty ? nil : action.tag))
            } label: {
                Text(verbatim: action.name)
            }
        }
        Button("Manage Quick Actions", action: manage)
    }
}

struct PersonalQuickActionsView: View {
    private let store = PersonalQuickActionStore.shared
    @State private var original: PersonalQuickAction?
    @State private var draft: PersonalQuickAction?
    @State private var saveFailed = false

    var body: some View {
        List {
            if !store.isReadable {
                Text("Saved actions could not be read.")
            } else {
                ForEach(store.actions) { action in
                    Button {
                        original = action
                        draft = action
                    } label: { Text(verbatim: action.name) }
                    .accessibilityActions {
                        if let index = store.actions.firstIndex(where: { $0.id == action.id }) {
                            if index > 0 { Button("Move Up") { move(index, by: -1) } }
                            if index + 1 < store.actions.count { Button("Move Down") { move(index, by: 1) } }
                        }
                    }
                }
                .onDelete { offsets in
                    var updated = store.actions
                    updated.remove(atOffsets: offsets)
                    replace(updated)
                }
                .onMove { source, destination in
                    var updated = store.actions
                    updated.move(fromOffsets: source, toOffset: destination)
                    replace(updated)
                }
                Button("New Quick Action", systemImage: "plus") {
                    original = nil
                    draft = PersonalQuickAction(name: "", day: nil, tag: "")
                }
            }
        }
        .navigationTitle("Quick Actions")
        .toolbar {
            if !store.actions.isEmpty { EditButton() }
        }
        .sheet(item: $draft) { action in
            QuickActionEditor(draft: action) { edited in
                try store.save(edited, replacing: original)
            }
        }
        .alert("Couldn’t save Quick Actions", isPresented: $saveFailed) { Button("OK") {} }
    }

    private func move(_ index: Int, by offset: Int) {
        var updated = store.actions
        updated.swapAt(index, index + offset)
        replace(updated)
    }

    private func replace(_ updated: [PersonalQuickAction]) {
        do { try store.replace(with: updated) } catch { saveFailed = true }
    }
}

private struct QuickActionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: PersonalQuickAction
    @State private var saveFailed = false
    let save: (PersonalQuickAction) throws -> Void

    private var weekdayRule: QuickActionDay {
        if case .nextWeekday(let day) = draft.day { return .nextWeekday(day) }
        return .nextWeekday(Calendar.current.component(.weekday, from: .now))
    }

    private var weekdays: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Action Name", text: $draft.name)
                Picker("Due Date", selection: $draft.day) {
                    Text("Keep Current Date").tag(nil as QuickActionDay?)
                    Text("Tomorrow").tag(Optional(QuickActionDay.tomorrow))
                    Text("In Seven Days").tag(Optional(QuickActionDay.inSevenDays))
                    Text("Next Weekday").tag(Optional(weekdayRule))
                }
                if case .nextWeekday(let selected) = draft.day {
                    Picker("Weekday", selection: Binding(get: { selected }, set: { draft.day = .nextWeekday($0) })) {
                        ForEach(weekdays, id: \.self) { weekday in
                            Text(verbatim: Calendar.current.standaloneWeekdaySymbols[weekday - 1]).tag(weekday)
                        }
                    }
                }
                TextField("Tag to Add", text: $draft.tag)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .blocksTaskLinks()
            .navigationTitle("Quick Action")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try save(draft)
                            dismiss()
                        } catch { saveFailed = true }
                    }
                    .disabled(!draft.isValid)
                }
            }
            .alert("Couldn’t save Quick Actions", isPresented: $saveFailed) { Button("OK") {} }
        }
    }
}

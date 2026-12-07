import SwiftUI

struct TaskRowDensitySection: View {
    @AppStorage(CompactTaskRows.enabledKey) private var compactEnabled = false

    var body: some View {
        Section {
            Picker("Task row density", selection: $compactEnabled) {
                Text("Standard").tag(false)
                Text("Compact").tag(true)
            }
            .accessibilityIdentifier("settings.taskRowDensity")
            if compactEnabled {
                NavigationLink("Customize Compact Rows") { CompactTaskRowsView() }
            }
        }
    }
}

struct CompactTaskRowsView: View {
    @AppStorage(CompactTaskRows.settingsKey) private var storedSettings = Data()
    @State private var editMode = EditMode.inactive

    private var settings: CompactTaskRows.Settings { .init(data: storedSettings) }

    var body: some View {
        let badges = settings.enabledFields.filter { $0 != .note }
        List {
            Section("Preview") {
                CompactTaskRowPreview(settings: settings)
            }
            Section("Visible Details") {
                ForEach(CompactTaskRows.Field.allCases) { field in
                    Toggle(isOn: Binding(get: { settings.enabled.contains(field) }, set: { enabled in
                        update { settings in
                            if enabled { settings.enabled.insert(field) }
                            else { settings.enabled.remove(field) }
                        }
                    })) {
                        Text(field.label)
                    }
                    .accessibilityIdentifier("compactRows.visibility.\(field.rawValue)")
                }
            }
            if badges.count > 1 {
                Section("Badge Order") {
                    ForEach(badges) { field in
                        HStack {
                            Text(field.label)
                                .accessibilityIdentifier("compactRows.badge.\(field.rawValue)")
                            if editMode.isEditing {
                                Spacer()
                                Menu {
                                    moveButtons(for: field, among: badges)
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Move \(Text(field.label))")
                            }
                        }
                    }
                    .onMove { source, destination in
                        var reordered = badges
                        reordered.move(fromOffsets: source, toOffset: destination)
                        update { $0.reorderBadges(reordered) }
                    }
                }
            }
            Section {
                Picker("Space between tasks", selection: binding(\.taskSpacing)) {
                    ForEach(CompactTaskRows.TaskSpacing.allCases) { spacing in
                        Text(spacing.label).tag(spacing)
                    }
                }
                .accessibilityIdentifier("compactRows.taskSpacing")
                .accessibilityValue(Text(settings.taskSpacing.label))
                Picker("Text line spacing", selection: binding(\.lineSpacing)) {
                    ForEach(CompactTaskRows.LineSpacing.allCases) { spacing in
                        Text(spacing.label).tag(spacing)
                    }
                }
                .accessibilityIdentifier("compactRows.lineSpacing")
                .accessibilityValue(Text(settings.lineSpacing.label))
            }
            Button("Restore Compact Defaults") { storedSettings = Data() }
                .disabled(settings == CompactTaskRows.Settings())
        }
        .onChange(of: badges.count) { _, count in
            if count < 2 { editMode = .inactive }
        }
        .navigationTitle("Customize Compact Rows")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if badges.count > 1 { EditButton() }
        }
        .environment(\.editMode, $editMode)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<CompactTaskRows.Settings, Value>) -> Binding<Value> {
        Binding(get: { settings[keyPath: keyPath] }, set: { value in
            update { $0[keyPath: keyPath] = value }
        })
    }

    @ViewBuilder
    private func moveButtons(for field: CompactTaskRows.Field, among badges: [CompactTaskRows.Field]) -> some View {
        if field != badges.first {
            Button("Move Up") { move(field, by: -1) }
        }
        if field != badges.last {
            Button("Move Down") { move(field, by: 1) }
        }
    }

    private func move(_ field: CompactTaskRows.Field, by offset: Int) {
        var badges = settings.enabledFields.filter { $0 != .note }
        guard let index = badges.firstIndex(of: field), badges.indices.contains(index + offset) else { return }
        badges.swapAt(index, index + offset)
        update { $0.reorderBadges(badges) }
    }

    private func update(_ mutate: (inout CompactTaskRows.Settings) -> Void) {
        var updated = settings
        mutate(&updated)
        storedSettings = updated.data
    }
}

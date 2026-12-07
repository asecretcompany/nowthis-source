import Foundation

enum CompactTaskRows {
    static let enabledKey = "compactTaskRowsEnabled"
    static let settingsKey = "compactTaskRowsSettings"

    enum Field: String, CaseIterable, Identifiable {
        case dueDate, note, tag, priority, recurrence, subtaskProgress

        var id: Self { self }

        var label: LocalizedStringResource {
            switch self {
            case .dueDate: "Due Date"
            case .note: "Note Preview"
            case .tag: "First Tag"
            case .priority: "Priority Indicator"
            case .recurrence: "Recurrence Indicator"
            case .subtaskProgress: "Subtask Progress"
            }
        }
    }

    enum TaskSpacing: String, CaseIterable, Identifiable {
        case tight, regular, roomy

        var id: Self { self }

        var height: CGFloat {
            switch self {
            case .tight: 44
            case .regular: 50
            case .roomy: 58
            }
        }

        var label: LocalizedStringResource {
            switch self {
            case .tight: "Tight"
            case .regular: "Regular"
            case .roomy: "Roomy"
            }
        }
    }

    enum LineSpacing: String, CaseIterable, Identifiable {
        case system, relaxed, wide

        var id: Self { self }

        var points: CGFloat {
            switch self {
            case .system: 0
            case .relaxed: 2
            case .wide: 4
            }
        }

        var label: LocalizedStringResource {
            switch self {
            case .system: "System"
            case .relaxed: "Relaxed"
            case .wide: "Wide"
            }
        }
    }

    struct Settings: Equatable {
        var fieldOrder = Field.allCases
        var enabled: Set<Field> = [.dueDate]
        var taskSpacing = TaskSpacing.tight
        var lineSpacing = LineSpacing.system

        init(data: Data = Data()) {
            guard let archive = try? JSONDecoder().decode(Archive.self, from: data) else { return }
            if let order = archive.fieldOrder {
                var remainingFields = Set(Field.allCases)
                fieldOrder = order.compactMap(Field.init(rawValue:)).filter { remainingFields.remove($0) != nil }
                    + Field.allCases.filter(remainingFields.contains)
            }
            if let savedEnabled = archive.enabled {
                enabled = Set(savedEnabled.compactMap(Field.init(rawValue:)))
            }
            if let value = archive.taskSpacing.flatMap(TaskSpacing.init(rawValue:)) { taskSpacing = value }
            if let value = archive.lineSpacing.flatMap(LineSpacing.init(rawValue:)) { lineSpacing = value }
        }

        var data: Data {
            let archive = Archive(fieldOrder: fieldOrder.map(\.rawValue),
                                  enabled: Field.allCases.filter(enabled.contains).map(\.rawValue),
                                  taskSpacing: taskSpacing.rawValue, lineSpacing: lineSpacing.rawValue)
            return (try? JSONEncoder().encode(archive)) ?? Data()
        }

        var enabledFields: [Field] { fieldOrder.filter(enabled.contains) }

        /// Keep hidden fields at their saved positions so toggling one restores it there.
        mutating func reorderBadges(_ badges: [Field]) {
            var nextBadge = badges.makeIterator()
            fieldOrder = fieldOrder.map { field in
                guard field != .note, enabled.contains(field) else { return field }
                return nextBadge.next() ?? field
            }
        }

        private struct Archive: Codable {
            var fieldOrder: [String]?
            var enabled: [String]?
            var taskSpacing: String?
            var lineSpacing: String?
        }
    }
}

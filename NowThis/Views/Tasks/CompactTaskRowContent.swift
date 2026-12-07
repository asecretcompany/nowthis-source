import SwiftUI

struct CompactTaskRowContent: View {
    let data: TaskRowData
    let settings: CompactTaskRows.Settings
    var isCompletingAnimation = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var lineSpacingScale = 1.0

    private var badges: [CompactTaskRows.Field] {
        settings.enabledFields.filter { field in
            switch field {
            case .dueDate: data.dueDate != nil
            case .tag: data.firstTagName != nil
            case .priority: data.priority != .none
            case .recurrence: data.hasRecurrence
            case .subtaskProgress: data.subtasksTotal > 0
            case .note: false
            }
        }
    }

    var body: some View {
        let fields = badges
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    title.lineLimit(1)
                    badgeRow(fields)
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .leading, spacing: 3) {
                    title
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !fields.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            badgeRow(fields)
                                .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 3) {
                                badgeItems(fields)
                            }
                        }
                    }
                }
            }

            if settings.enabled.contains(.note),
               let notes = data.descriptionText, !notes.isEmpty {
                Text(verbatim: notes)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .lineSpacing(settings.lineSpacing.points * lineSpacingScale)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: some View {
        TaskRowTitle(data: data, isCompletingAnimation: isCompletingAnimation)
    }

    private func badgeRow(_ fields: [CompactTaskRows.Field]) -> some View {
        HStack(spacing: 5) {
            badgeItems(fields)
        }
    }

    private func badgeItems(_ fields: [CompactTaskRows.Field]) -> some View {
        ForEach(fields) { field in
            TaskRowMetadataBadge(data: data, field: field, compact: true)
                .lineLimit(1)
        }
    }
}

/// Settings supplies the same preferences and row content as the Tasks list.
struct CompactTaskRowPreview: View {
    let settings: CompactTaskRows.Settings

    var body: some View {
        VStack(spacing: 0) {
            row(TaskRowData(previewTitle: String(localized: "Water the plants")))
            Divider()
            row(TaskRowData(previewTitle: String(localized: "Plan the neighborhood cleanup"),
                            notes: String(localized: "Bring gloves and spare bags."),
                            dueDate: Calendar.current.date(byAdding: .day, value: 1, to: .now),
                            tag: String(localized: "Community")))
        }
    }

    private func row(_ data: TaskRowData) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            CompactTaskRowContent(data: data, settings: settings)
        }
        .padding(.vertical, settings.taskSpacing.padding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(data.compactAccessibilityLabel(settings: settings, includeCompleted: false))
    }
}

extension CompactTaskRows.TaskSpacing {
    var padding: CGFloat { (height - 44) / 2 }
}

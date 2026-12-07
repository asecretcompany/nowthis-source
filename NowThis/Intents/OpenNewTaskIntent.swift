import AppIntents

/// Opens the app's editable composer for system controls.
struct OpenNewTaskIntent: OpenIntent {
    static let title = LocalizedStringResource("control.newTask.title",
        defaultValue: "New Task", comment: "Name of the New Task system control and its action.")

    @Parameter(title: LocalizedStringResource("control.newTask.target",
        defaultValue: "Destination", comment: "Shortcuts parameter naming the screen opened by the New Task control."),
        default: .composer)
    var target: Destination

    enum Destination: String, AppEnum {
        case composer

        static let typeDisplayRepresentation = TypeDisplayRepresentation(
            name: LocalizedStringResource("control.newTask.target",
                defaultValue: "Destination", comment: "Shortcuts parameter naming the screen opened by the New Task control."))

        static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
            .composer: DisplayRepresentation(title: LocalizedStringResource("control.newTask.title",
                defaultValue: "New Task", comment: "Name of the New Task system control and its action."))
        ]
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // WidgetKit uses the matching intent in the host app for OpenIntent.
        #if !NOWTHIS_WIDGET_EXTENSION
        TaskCaptureInbox.shared.request()
        #endif
        return .result()
    }
}

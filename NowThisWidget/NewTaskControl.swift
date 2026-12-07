import SwiftUI
import WidgetKit

struct NewTaskControl: ControlWidget {
    static let kind = "com.asecretcompany.nowthis.widget.new-task"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenNewTaskIntent()) {
                Label {
                    Text(OpenNewTaskIntent.title)
                } icon: {
                    Image(systemName: "plus.circle")
                }
            }
        }
        .displayName(OpenNewTaskIntent.title)
        .description(LocalizedStringResource("control.newTask.description",
            defaultValue: "Opens Quick Add so you can write and save a task.",
            comment: "Description shown in the gallery for the New Task system control."))
    }
}

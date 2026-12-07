import Foundation
import Testing
@testable import NowThis

struct CompactTaskRowsTests {
    @Test func defaultsAndSpacing() {
        let settings = CompactTaskRows.Settings()
        #expect(settings.enabledFields == [.dueDate])
        #expect(CompactTaskRows.TaskSpacing.allCases.map(\.height) == [44, 50, 58])
        #expect(CompactTaskRows.LineSpacing.allCases.map(\.points) == [0, 2, 4])
    }

    @Test func orderVisibilityAndSpacingSurvivePersistence() {
        var settings = CompactTaskRows.Settings()
        settings.fieldOrder.swapAt(0, 2)
        settings.enabled = [.tag, .dueDate, .note]
        settings.taskSpacing = .roomy
        settings.lineSpacing = .wide
        let restored = CompactTaskRows.Settings(data: settings.data)
        #expect(restored == settings)
        #expect(restored.enabledFields == [.tag, .note, .dueDate])
    }

    @Test func unknownValuesAndDuplicateFieldsPreserveKnownPreferences() {
        let data = Data(#"{"fieldOrder":["tag","future","tag","dueDate"],"enabled":["tag","future"],"taskSpacing":"roomy","lineSpacing":"future"}"#.utf8)
        let settings = CompactTaskRows.Settings(data: data)
        #expect(settings.fieldOrder == [.tag, .dueDate, .note, .priority, .recurrence, .subtaskProgress])
        #expect(settings.enabledFields == [.tag])
        #expect(settings.taskSpacing == .roomy)
        #expect(settings.lineSpacing == .system)
        #expect(CompactTaskRows.Settings(data: Data([0xff])) == CompactTaskRows.Settings())
    }

    @Test func reorderingBadgesRetainsThePositionsOfHiddenFieldsAndNotes() {
        var settings = CompactTaskRows.Settings()
        settings.enabled = [.dueDate, .note, .priority]
        settings.reorderBadges([.priority, .dueDate])
        #expect(settings.fieldOrder == [.priority, .note, .tag, .dueDate, .recurrence, .subtaskProgress])
        settings.enabled.insert(.tag)
        #expect(settings.enabledFields == [.priority, .note, .tag, .dueDate])
    }
}

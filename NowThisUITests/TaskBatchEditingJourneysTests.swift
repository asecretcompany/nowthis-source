import XCTest

final class TaskBatchEditingJourneysTests: XCTestCase {
    @MainActor
    func testSelectionCanCancelAndReturnToTaskDetails() {
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-performance-read-only-task-fixture",
                               "-startupScreen", "smart:All Tasks", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Read-only due-date target")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.buttons["Select Tasks"].tap()
        row.tap()
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        XCTAssertTrue(row.isSelected)
        let writable = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        let original = writable.label
        writable.tap()
        XCTAssertTrue(app.staticTexts["2 selected"].exists)
        app.buttons["Edit"].tap()
        app.buttons["Set Due Date"].tap()
        app.buttons["Tomorrow"].tap()
        let refusal = app.alerts.staticTexts["This list is read-only. Ask the list owner for permission to edit it."]
        XCTAssertTrue(refusal.waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        XCTAssertEqual(writable.label, original)
        XCTAssertFalse(app.buttons["Undo"].exists)
        app.buttons["Cancel"].tap()
        row.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
    }
}

extension TaskBatchEditingJourneysTests {
    @MainActor
    func testCompactRowsFitMoreShortTasksAndKeepTheirHeightDuringSelection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let arguments = ["-performance-task-count", "30", "-performance-list-count", "1",
                         "-performance-compact-row-fixture", "-startupScreen", "smart:All Tasks",
                         "-showCompletedTasks", "NO",
                         "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                         "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task ")).firstMatch
        func measure(compact: Bool) -> (count: Int, height: CGFloat) {
            app.launchArguments = arguments + ["-compactTaskRowsEnabled", compact ? "YES" : "NO"]
            if !compact { app.launchArguments.append("-performance-fixture-reset") }
            app.launch()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 2) { allow.tap() }
            XCTAssertTrue(row.waitForExistence(timeout: 14), app.debugDescription)
            let list = app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH %@", "Fixture task ")).firstMatch
            var bounds = list.frame
            let composer = app.textFields["Quick add task"]
            if composer.exists {
                // The scrolling surface continues behind the inline add bar's 10-point padding.
                bounds.size.height = min(bounds.maxY, composer.frame.minY - 10) - bounds.minY
            }
            bounds = bounds.insetBy(dx: -1, dy: -1)
            let rows = list.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task "))
            let visible = rows.allElementsBoundByIndex.filter { $0.frame.height > 0 && bounds.contains($0.frame) }
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = compact ? "Compact task rows" : "Standard task rows"
            attachment.lifetime = .keepAlways
            add(attachment)
            // XCTest can expose both the SwiftUI button and a wrapper for the same row.
            return (Set(visible.map(\.label)).count, row.frame.height)
        }
        let standard = measure(compact: false)
        app.terminate()
        let compact = measure(compact: true)
        let measurements = XCTAttachment(string: "Standard: \(standard); Compact: \(compact)")
        measurements.name = "Task row density measurements"
        measurements.lifetime = .keepAlways
        add(measurements)
        XCTAssertGreaterThan(standard.count, 0)
        XCTAssertGreaterThanOrEqual(compact.count, standard.count + 2, "Standard: \(standard); Compact: \(compact)")
        XCTAssertGreaterThanOrEqual(compact.height.rounded(), 44)
        app.buttons["Select Tasks"].tap()
        XCTAssertEqual(row.frame.height, compact.height, accuracy: 1)
        row.tap()
        XCTAssertTrue(row.isSelected)
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        app.buttons["Cancel"].tap()
        let taskTitle = row.label
        row.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        let original = app.buttons.matching(NSPredicate(format: "label == %@ AND value != nil", taskTitle)).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        let list = app.collectionViews.containing(.button, identifier: taskTitle).firstMatch
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: list.frame.minX + 20, dy: original.frame.minY + 4)).tap()
        XCTAssertFalse(app.navigationBars["Task Details"].exists)
        // With completed tasks hidden, the checkbox removes this row from the list.
        XCTAssertTrue(original.waitForNonExistence(timeout: 6))
        XCTAssertTrue(row.exists, "The list should still show the other incomplete tasks.")
    }

    @MainActor
    func testStandardRowCheckboxAndDetailHaveSeparateTapTargets() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "2", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-startupScreen", "smart:All Tasks",
                               "-compactTaskRowsEnabled", "NO", "-showCompletedTasks", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let list = app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: list.frame.minX + 30, dy: row.frame.minY + 4)).tap()
        XCTAssertFalse(app.navigationBars["Task Details"].exists)
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testCompactHierarchyKeepsDisclosureAndNotesAvailable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-performance-tag-hierarchy-fixture",
                               "-performance-compact-row-fixture", "-compactTaskRowsEnabled", "YES",
                               "-startupScreen", "smart:All Tasks", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        let child = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha grandchild")).firstMatch
        XCTAssertTrue(child.waitForExistence(timeout: 12))
        let collapse = app.buttons["Collapse subtasks"].firstMatch
        XCTAssertTrue(collapse.isHittable)
        XCTAssertGreaterThanOrEqual(collapse.frame.width.rounded(), 44)
        XCTAssertGreaterThanOrEqual(collapse.frame.height.rounded(), 44)
        collapse.tap()
        XCTAssertTrue(child.waitForNonExistence(timeout: 5))
        app.buttons["Expand subtasks"].firstMatch.tap()
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        XCTAssertFalse(child.label.contains("Bring the release checklist"))
        child.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
        let notes = app.textViews["Notes"]
        for _ in 0..<3 where !notes.isHittable { app.swipeUp() }
        XCTAssertEqual(notes.value as? String, "Bring the release checklist")
    }

    @MainActor
    func testReschedulingLastOverdueTaskKeepsUndoAvailable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-performance-filter-repair-fixture",
                               "-startupScreen", "smart:Overdue", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-compactTaskRowsEnabled", "YES"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Filter unrelated past")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        app.buttons["Select Tasks"].tap()
        row.tap()
        app.buttons["Edit"].tap()
        app.buttons["Set Due Date"].tap()
        app.buttons["Tomorrow"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
        app.buttons["Undo"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 6))
    }

    @MainActor
    func testTodayRescheduleAndUndo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-startupScreen", "smart:Today",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        app.buttons["Select Tasks"].tap()
        row.tap()
        app.buttons["Edit"].tap()
        app.buttons["Set Due Date"].tap()
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Bulk-task-due-date-options"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Next week"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
        app.buttons["Undo"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 6))
    }
}

extension TaskBatchEditingJourneysTests {
    @MainActor
    func testNamedListAppendsTagAndUndoRemovesIt() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-startupScreen", "smart:Today",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let list = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture list 000, ")).firstMatch
        if !list.isHittable {
            let back = app.buttons["BackButton"]
            if back.exists {
                back.tap()
            } else if !app.navigationBars["NowThis"].exists {
                let sidebar = app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] 'sidebar' OR identifier CONTAINS[cd] 'sidebar'")).firstMatch
                XCTAssertTrue(sidebar.waitForExistence(timeout: 5), app.debugDescription)
                sidebar.tap()
            }
        }
        let sidebar = app.collectionViews.containing(.button, identifier: "Today").firstMatch
        for _ in 0..<3 where !list.isHittable {
            if sidebar.exists { sidebar.swipeUp() } else { app.collectionViews.firstMatch.swipeUp() }
        }
        XCTAssertTrue(list.isHittable)
        list.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["Select Tasks"].tap()
        row.tap()
        app.buttons["Edit"].tap()
        app.buttons["Add Tag"].tap()
        let tag = app.textFields["Tag name"]
        tag.tap()
        tag.typeText("waiting")
        settleKeyboard(in: app)
        app.buttons["Apply"].tap()
        XCTAssertTrue(row.staticTexts["waiting"].waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        XCTAssertTrue(row.staticTexts["waiting"].waitForNonExistence(timeout: 5))
    }
}

extension TaskBatchEditingJourneysTests {
    @MainActor
    func testSelectionQuickActionChangesDeadlinesAndTagsInOneUndo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "4", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-startupScreen", "smart:All Tasks",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        // Launch arguments supply a volatile NSData preference without touching the user's library.
        let archive = #"{"version":1,"actions":[{"id":"613A5387-B1E2-49DC-B8CE-EFFD6FE83BE5","name":"Follow up Friday","day":{"nextWeekday":{"_0":6}},"tag":"waiting"}]}"#
        let hex = archive.utf8.map { String(format: "%02x", $0) }.joined()
        app.launchArguments += ["-personalQuickActions.v1", "<" + hex + ">"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let other = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00003")).firstMatch
        XCTAssertTrue(other.exists)
        let originalLabel = row.label
        let otherLabel = other.label
        app.buttons["Select Tasks"].tap()
        row.tap()
        other.tap()
        app.buttons["Edit"].tap()
        app.buttons["Quick Actions"].tap()
        app.buttons["Follow up Friday"].tap()
        XCTAssertTrue(row.staticTexts["waiting"].waitForExistence(timeout: 5))
        let calendar = Calendar.current
        let days = (6 - calendar.component(.weekday, from: .now) + 6) % 7 + 1
        let friday = calendar.date(byAdding: .day, value: days, to: .now)!
        let due = friday.formatted(.dateTime.month(.abbreviated).day().locale(Locale(identifier: "en_US")))
        XCTAssertTrue(row.label.contains("Due " + due), row.label)
        XCTAssertTrue(other.label.contains("Due " + due), other.label)
        XCTAssertTrue(other.staticTexts["waiting"].exists)
        app.buttons["Undo"].tap()
        XCTAssertTrue(row.staticTexts["waiting"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(row.label, originalLabel)
        XCTAssertEqual(other.label, otherLabel)
        XCTAssertFalse(other.staticTexts["waiting"].exists)
    }
}


private extension TaskBatchEditingJourneysTests {
    @MainActor
    func settleKeyboard(in app: XCUIApplication) {
        let hide = app.buttons["Hide keyboard"]
        if hide.exists && hide.isHittable {
            hide.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        }
    }
}

extension TaskBatchEditingJourneysTests {
    @MainActor
    func testFailedSaveKeepsTheSelectionAndStoredDeadline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "1", "-performance-list-count", "1",
                               "-performance-fixture-reset", "-performance-batch-save-failure",
                               "-startupScreen", "smart:Today", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let original = row.label
        app.buttons["Select Tasks"].tap()
        row.tap()
        app.buttons["Edit"].tap()
        app.buttons["Set Due Date"].tap()
        app.buttons["Tomorrow"].tap()
        XCTAssertTrue(app.alerts["Error"].waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(row.isSelected)
        XCTAssertEqual(row.label, original)
        XCTAssertFalse(app.buttons["Undo"].exists)
        app.buttons["Cancel"].tap()
        app.terminate()
        app.launchArguments.removeAll { $0 == "-performance-fixture-reset" }
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.label, original)
    }
}

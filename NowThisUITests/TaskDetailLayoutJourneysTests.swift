import XCTest

final class TaskDetailLayoutJourneysTests: XCTestCase {
#if compiler(>=6.4)
    @MainActor
    func testMoveMenuHasSpokenLabelAndMovesSectionWithoutDragging() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires the iOS 27 VoiceOver testing service.") }
        continueAfterFailure = false
        let app = launchFixture()
        defer { app.terminate() }
        openLayout(in: app)
        let reset = app.buttons["Reset to Default"]
        if reset.isEnabled { reset.tap() }
        let notes = app.staticTexts["Notes"]
        let tags = app.staticTexts["Tags"]
        XCTAssertLessThan(tags.frame.minY, notes.frame.minY)
        let navigation = app.navigationBars["Task Detail Layout"]
        navigation.buttons["Edit"].tap()
        let move = app.buttons["Move Notes"]
        XCTAssertTrue(move.exists)
        let voiceOver = XCUIDevice.shared.voiceOverService
        try voiceOver.enable()
        defer { if voiceOver.isEnabled { try? voiceOver.disable() } }

        var announcements: [String] = []
        for _ in 0..<24 {
            let announcement = try voiceOver.moveForward().utterance
            announcements.append(announcement)
            if announcement.localizedCaseInsensitiveContains("Move Notes") { break }
        }
        XCTAssertTrue(announcements.last?.localizedCaseInsensitiveContains("Move Notes") == true,
                      "VoiceOver should announce the Notes move menu. Heard: \(announcements)")
        let speech = XCTAttachment(string: announcements.joined(separator: "\n"))
        speech.name = "VoiceOver reading order"
        speech.lifetime = .keepAlways
        add(speech)

        try voiceOver.disable()
        move.tap()
        app.buttons["Move Up"].tap()
        XCTAssertLessThan(notes.frame.minY, tags.frame.minY)
        move.tap()
        app.buttons["Move Down"].tap()
        XCTAssertLessThan(tags.frame.minY, notes.frame.minY)
        navigation.buttons["Done"].tap()
    }
#endif

    @MainActor
    func testReorderedSectionsSurviveRelaunchAndApplyToTaskDetails() {
        continueAfterFailure = false
        let app = launchFixture()
        defer { app.terminate() }

        openLayout(in: app)
        let reset = app.buttons["Reset to Default"]
        if reset.isEnabled { reset.tap() }
        let title = app.staticTexts["Title"]
        let notes = app.staticTexts["Notes"]
        XCTAssertLessThan(title.frame.minY, notes.frame.minY)

        let navigation = app.navigationBars["Task Detail Layout"]
        navigation.buttons["Edit"].tap()
        let handle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reorder Notes")).firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)))
        navigation.buttons["Done"].tap()
        XCTAssertLessThan(notes.frame.minY, title.frame.minY)

        app.terminate()
        app.launchArguments.removeAll { $0 == "-performance-fixture-reset" }
        app.launch()
        let task = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 10))
        task.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
        let expand = app.buttons["Expand Notes"]
        XCTAssertTrue(expand.isHittable, "The reordered Notes section should be visible without scrolling.")
        let taskTitle = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value == %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(taskTitle.exists)
        XCTAssertLessThan(expand.frame.minY, taskTitle.frame.minY)

        app.navigationBars["Task Details"].buttons["Done"].tap()
        openLayout(in: app)
        reset.tap()
        XCTAssertLessThan(title.frame.minY, notes.frame.minY)
    }

    @MainActor
    private func launchFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "20", "-performance-list-count", "1",
            "-performance-fixture-reset", "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US", "-startupScreen", "smart:Today"
        ]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        return app
    }

    @MainActor
    private func openLayout(in app: XCUIApplication) {
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let tasks = app.buttons["settings.tasks"]
        if tasks.exists { tasks.tap() }
        let link = app.buttons["Task Detail Layout"]
        for _ in 0..<8 where !link.exists || !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable, "Settings should provide an entry point for task detail layout.")
        link.tap()
        XCTAssertTrue(app.navigationBars["Task Detail Layout"].waitForExistence(timeout: 5))
    }
}

extension TaskDetailLayoutJourneysTests {
    @MainActor
    func testCompactBadgeOrderAndSpacingSurviveRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = compactLaunchArguments
        app.launch()
        defer { app.terminate() }
        dismissCompactNotificationPrompt()
        openCompactAppearance(in: app)
        let density = app.descendants(matching: .any)["settings.taskRowDensity"].firstMatch
        density.tap()
        app.buttons["Compact"].tap()
        app.buttons["Customize Compact Rows"].tap()

        let reset = app.buttons["Restore Compact Defaults"]
        reveal(reset, in: app)
        if reset.isEnabled { reset.tap() }
        let tagSwitch = app.switches["compactRows.visibility.tag"]
        reveal(tagSwitch, in: app)
        tagSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: tagSwitch)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 3), .completed)

        let dueDate = app.staticTexts["compactRows.badge.dueDate"]
        let tag = app.staticTexts["compactRows.badge.tag"]
        reveal(tag, in: app)
        XCTAssertLessThan(dueDate.frame.minY, tag.frame.minY)

        let navigation = app.navigationBars["Customize Compact Rows"]
        navigation.buttons["Edit"].tap()
        let move = app.buttons["Move First Tag"]
        reveal(move, in: app)
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            let voiceOver = XCUIDevice.shared.voiceOverService
            try voiceOver.enable()
            var announcements: [String] = []
            defer { if voiceOver.isEnabled { try? voiceOver.disable() } }
            for _ in 0..<40 {
                let announcement = try voiceOver.moveForward().utterance
                announcements.append(announcement)
                if announcement.localizedCaseInsensitiveContains("Move First Tag") { break }
            }
            let speech = XCTAttachment(string: announcements.joined(separator: "\n"))
            speech.name = "Compact Rows VoiceOver"
            speech.lifetime = .keepAlways
            add(speech)
            XCTAssertTrue(announcements.last?.localizedCaseInsensitiveContains("Move First Tag") == true,
                          "VoiceOver should speak the move menu. Heard: \(announcements)")
            try voiceOver.disable()
        }
        #endif
        reveal(move, in: app)
        move.tap()
        app.buttons["Move Up"].tap()
        XCTAssertLessThan(tag.frame.minY, dueDate.frame.minY)

        let handle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reorder Due Date")).firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: tag.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)))
        XCTAssertLessThan(dueDate.frame.minY, tag.frame.minY)
        move.tap()
        app.buttons["Move Up"].tap()
        navigation.buttons["Done"].tap()

        let spacing = app.descendants(matching: .any)["compactRows.taskSpacing"].firstMatch
        reveal(spacing, in: app)
        spacing.tap()
        app.buttons["Roomy"].tap()
        XCTAssertEqual(spacing.value as? String, "Roomy")
        app.terminate()
        app.launch()
        openCompactAppearance(in: app)
        app.buttons["Customize Compact Rows"].tap()
        reveal(tag, in: app)
        XCTAssertLessThan(tag.frame.minY, dueDate.frame.minY)
        reveal(spacing, in: app)
        XCTAssertEqual(spacing.value as? String, "Roomy")
        reveal(reset, in: app)
        reset.tap()
        XCTAssertEqual(spacing.value as? String, "Tight")
        XCTAssertFalse(tag.exists)
    }

    @MainActor
    func testCompactSettingsRemainReachableWithLargeRightToLeftText() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = compactLaunchArguments + [
            "-compactTaskRowsEnabled", "YES",
            "-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
        ]
        app.launch()
        defer { app.terminate() }
        dismissCompactNotificationPrompt()
        openCompactAppearance(in: app)
        app.buttons["Customize Compact Rows"].tap()
        XCTAssertTrue(app.navigationBars["Customize Compact Rows"].waitForExistence(timeout: 5))
        let preview = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Plan the neighborhood cleanup")).firstMatch
        reveal(preview, in: app)
        let tag = app.switches["compactRows.visibility.tag"]
        reveal(tag, in: app)
        let lineSpacing = app.descendants(matching: .any)["compactRows.lineSpacing"].firstMatch
        reveal(lineSpacing, in: app)
        lineSpacing.tap()
        XCTAssertTrue(app.buttons["Wide"].waitForExistence(timeout: 5))
    }

    private var compactLaunchArguments: [String] {
        ["-performance-task-count", "10", "-performance-list-count", "1",
         "-startupScreen", "tab:settings", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    @MainActor
    private func dismissCompactNotificationPrompt() {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
    }

    @MainActor
    private func openCompactAppearance(in app: XCUIApplication) {
        let appearance = app.buttons["Appearance & Layout"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 10), app.debugDescription)
        appearance.tap()
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !element.isHittable {
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }
}

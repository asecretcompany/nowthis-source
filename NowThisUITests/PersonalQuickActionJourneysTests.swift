import XCTest

final class PersonalQuickActionJourneysTests: XCTestCase {
    @MainActor
    func testCreateRenameRelaunchAndDeleteQuickAction() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "10", "-performance-list-count", "1",
                               "-startupScreen", "tab:settings", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        let name = "Follow up " + UUID().uuidString.prefix(8)
        let renamed = name + " Friday"

        func openManager() {
            app.launch()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 1) { allow.tap() }
            let tasks = app.buttons["settings.tasks"]
            XCTAssertTrue(tasks.waitForExistence(timeout: 15), app.debugDescription)
            tasks.tap()
            app.buttons["Manage Quick Actions"].tap()
        }
        openManager()
        app.buttons["New Quick Action"].tap()
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            let service = XCUIDevice.shared.voiceOverService
            let alreadyEnabled = service.isEnabled
            if !alreadyEnabled { try service.enable() }
            defer { if !alreadyEnabled { try? service.disable() } }
            var announcements: [String] = []
            for _ in 0..<20 {
                let spoken = try service.moveForward().utterance
                announcements.append(spoken)
                if spoken.localizedCaseInsensitiveContains("Tag to Add") { break }
            }
            let speech = XCTAttachment(string: announcements.joined(separator: "\n"))
            speech.name = "Quick Action editor VoiceOver"
            speech.lifetime = .keepAlways
            add(speech)
            XCTAssertTrue(announcements.contains { $0.localizedCaseInsensitiveContains("Tag to Add") })
        }
        #endif
        let title = app.textFields["Action Name"]
        title.tap()
        title.typeText(name)
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        app.textFields["Tag to Add"].tap()
        app.textFields["Tag to Add"].typeText("waiting")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Personal Quick Action editor"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Save"].tap()
        app.buttons[name].tap()
        title.tap()
        title.typeText(" Friday")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons[renamed].exists)
        app.terminate()
        openManager()
        let saved = app.buttons[renamed]
        XCTAssertTrue(saved.exists)
        saved.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testQuickActionEditorAtAccessibilityTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1",
            "-startupScreen", "tab:settings", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        app.buttons["settings.tasks"].tap()
        app.buttons["Manage Quick Actions"].tap()
        app.buttons["New Quick Action"].tap()
        XCTAssertTrue(app.textFields["Action Name"].isHittable)
        XCTAssertTrue(app.textFields["Tag to Add"].isHittable)
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        XCTAssertFalse(app.buttons["Save"].isEnabled)
    }

    @MainActor
    func testBoardCardsAndListRowsOfferQuickActions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        for mode in ["Status", "Lists"] {
            app.launchArguments = [
                "-performance-task-count", "1", "-performance-list-count", "1", "-performance-fixture-reset",
                "-startupScreen", "tab:board", "-kanbanBoardMode", mode,
                "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
            ]
            app.launch()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 3) { allow.tap() }
            let modeButton = app.segmentedControls["Board mode"].buttons[mode]
            XCTAssertTrue(modeButton.waitForExistence(timeout: 8))
            XCTAssertTrue(modeButton.isSelected)
            let task = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
            XCTAssertTrue(task.waitForExistence(timeout: 10), app.debugDescription)
            task.press(forDuration: 1)
            XCTAssertTrue(app.buttons["Quick Actions"].waitForExistence(timeout: 5), app.debugDescription)
            app.terminate()
        }
    }
}

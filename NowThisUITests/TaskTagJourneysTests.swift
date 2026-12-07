import XCTest

final class TaskTagJourneysTests: XCTestCase {
    @MainActor
    func testSelectingAndClearingExistingTagKeepsTaskEditorOpen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let reset = "-performance-fixture-reset"
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1",
            "-performance-sectioned-search-fixture", reset,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-startupScreen", "smart:All Tasks",
            "-taskDetailSectionOrder", "[]"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        let task = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 10))
        task.tap()

        let editor = app.navigationBars["Task Details"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let title = app.textFields.matching(NSPredicate(format: "value == %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(title.exists)
        title.tap()
        title.typeText("edited")
        let editedTitle = app.textFields.matching(NSPredicate(format: "value CONTAINS %@", "edited")).firstMatch
        let draftTitle = try XCTUnwrap(editedTitle.value as? String)

        let addTag = app.buttons["Add Tag"]
        for _ in 0..<8 where !addTag.isHittable { app.swipeUp() }
        XCTAssertTrue(addTag.isHittable)
        addTag.tap()

        let picker = app.navigationBars["Tags"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Add Tag should open the picker while a title edit is pending.")
        let tag = app.buttons["Quasar"]
        XCTAssertTrue(tag.isHittable)
        tag.tap()
        XCTAssertTrue(picker.buttons["Done"].isHittable, "Adding the first tag should keep the picker open.")
        XCTAssertTrue(tag.isSelected, "The selected tag should expose its selection to accessibility.")
        tag.tap()
        XCTAssertTrue(picker.buttons["Done"].isHittable, "Removing the last tag should keep the picker open.")
        XCTAssertFalse(tag.isSelected)
        tag.tap()
        picker.buttons["Done"].tap()

        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(editor.buttons["Done"].waitForExistence(timeout: 5), "Closing Tags should return to Task Details.")
        let removeTag = app.buttons["Remove tag Quasar"]
        for _ in 0..<4 where !removeTag.isHittable { app.swipeDown() }
        XCTAssertTrue(removeTag.isHittable)
        editor.buttons["Done"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))

        app.terminate()
        app.launchArguments.removeAll { $0 == reset }
        app.launch()

        let savedTask = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", draftTitle)).firstMatch
        XCTAssertTrue(savedTask.waitForExistence(timeout: 5), "Saving the task should retain the draft title.")
        XCTAssertTrue(savedTask.staticTexts["Quasar"].exists, "The saved task should show its tag after relaunch.")
        savedTask.staticTexts[draftTitle].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        for _ in 0..<8 where !removeTag.isHittable { app.swipeUp() }
        XCTAssertTrue(removeTag.isHittable, "The selected tag should survive relaunching and reopening the task.")
    }
    @MainActor
    func testTagFilterKeepsMatchingHierarchyAndRespectsCollapse() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1",
            "-performance-tag-hierarchy-fixture", "-performance-fixture-reset",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "smart:All Tasks", "-sidebarHiddenSections", "[]"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        func task(_ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
        let back = app.buttons.matching(NSPredicate(format: "identifier == %@", "BackButton")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        let alpha = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha")).firstMatch
        if !alpha.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(alpha.waitForExistence(timeout: 5), app.debugDescription)
        alpha.tap()
        XCTAssertTrue(task("Hierarchy root").waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(task("Hierarchy branch").waitForExistence(timeout: 5))
        XCTAssertTrue(task("Alpha grandchild").exists)
        XCTAssertFalse(task("Beta sibling").exists)
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            let voiceOver = XCUIDevice.shared.voiceOverService
            let wasEnabled = voiceOver.isEnabled
            if !wasEnabled { try voiceOver.enable() }
            defer { if !wasEnabled { try? voiceOver.disable() } }
            var announcements: [String] = []
            if let current = try? voiceOver.currentSpeech() { announcements.append(current.utterance) }
            for _ in 0..<50 {
                if announcements.contains(where: { $0.localizedCaseInsensitiveContains("Collapse subtasks") }) { break }
                announcements.append(try voiceOver.moveForward().utterance)
            }
            let transcript = XCTAttachment(string: announcements.joined(separator: "\n"))
            transcript.name = "Tag filter VoiceOver reading order"
            transcript.lifetime = .keepAlways
            add(transcript)
            XCTAssertTrue(announcements.contains { $0.localizedCaseInsensitiveContains("Collapse subtasks") },
                          "VoiceOver should announce the hierarchy disclosure. Heard: \(announcements)")
            if !wasEnabled { try voiceOver.disable() }
        }
        #endif
        let collapse = app.buttons["Collapse subtasks"].firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        collapse.tap()
        XCTAssertFalse(task("Alpha grandchild").exists)
        app.buttons["Expand subtasks"].firstMatch.tap()
        XCTAssertTrue(task("Alpha grandchild").waitForExistence(timeout: 5))

        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        let beta = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Beta")).firstMatch
        if !beta.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(beta.waitForExistence(timeout: 5), app.debugDescription)
        beta.tap()
        XCTAssertTrue(task("Beta sibling").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(task("Hierarchy root").exists)
        XCTAssertFalse(task("Hierarchy branch").exists)
        XCTAssertFalse(task("Alpha grandchild").exists)
    }

}

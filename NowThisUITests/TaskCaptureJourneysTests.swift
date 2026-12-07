import XCTest

final class TaskCaptureJourneysTests: XCTestCase {
    private let captureURL = URL(string: "nowthis://new-task")!

    @MainActor
    func testCaptureControlsFitAtAccessibilityTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", "-performance-fixture-reset",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-startupScreen", "smart:All Tasks",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let expand = app.buttons["Expand to full task creation"]
        XCTAssertTrue(expand.waitForExistence(timeout: 8))
        XCTAssertGreaterThanOrEqual(expand.frame.width, 44)
        XCTAssertGreaterThanOrEqual(expand.frame.height, 44)
        expand.tap()
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        dismissKeyboardIfNeeded(in: app)
        let priority = app.buttons["Priority"]
        let due = app.buttons["Due date"]
        let repeatButton = app.buttons["Repeat"]
        for control in [priority, due, repeatButton] {
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX)
        }
        XCTAssertLessThanOrEqual(priority.frame.maxY, due.frame.minY)
        XCTAssertLessThanOrEqual(due.frame.maxY, repeatButton.frame.minY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Quick Add at accessibility text size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testExpandCarriesInlineDraftAndClearsItOnlyAfterAdding() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", "-performance-fixture-reset",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-startupScreen", "smart:All Tasks",
            "-defaultDueDateRule", "today"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }

        let inline = app.textFields["Quick add task"]
        XCTAssertTrue(inline.waitForExistence(timeout: 8), app.debugDescription)
        inline.tap()
        let draft = "Pack suitcase !high"
        inline.typeText(draft)
        XCTAssertEqual(inline.value as? String, draft)
        let expand = app.buttons["Expand to full task creation"]
        // iPad can finish typing before its software keyboard has moved the inline
        // bar. A tap at the old bar position lands inside the keyboard.
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 2) {
            let barClearsKeyboard = NSPredicate { _, _ in
                !keyboard.exists || expand.frame.maxY <= keyboard.frame.minY + 1
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: barClearsKeyboard, object: nil)],
                                          timeout: 5), .completed)
        }
        expand.tap()

        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, draft)
        XCTAssertTrue(app.staticTexts["High"].exists, "Recognize tokens already in the inline draft")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Expanded task draft"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertEqual(inline.value as? String, draft)

        inline.tap()
        app.buttons["Due date for new task"].tap()
        let noDate = app.descendants(matching: .any).matching(identifier: "None").firstMatch
        XCTAssertTrue(noDate.waitForExistence(timeout: 3), app.debugDescription)
        noDate.tap()
        expand.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["Due date"].value as? String, "Not set")
        app.buttons["Add"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pack suitcase"))
            .firstMatch.waitForExistence(timeout: 5))
        XCTAssertNotEqual(inline.value as? String, draft)
    }

    @MainActor
    func testColdAndWarmCapturePreserveDraftAndCommitOnlyOnAdd() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let reset = "-performance-fixture-reset"
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", reset,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "tab:settings", "-defaultReminderEnabled", "NO"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        app.terminate()
        app.launchArguments.removeAll { $0 == reset }

        app.open(captureURL)
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        title.typeText("Cancelled capture")
        XCTAssertEqual(title.value as? String, "Cancelled capture")
        XCUIDevice.shared.system.open(captureURL)
        XCTAssertEqual(title.value as? String, "Cancelled capture")
        dismissKeyboardIfNeeded(in: app)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))

        XCUIDevice.shared.system.open(captureURL)
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertNotEqual(title.value as? String, "Cancelled capture")
        title.tap()
        title.typeText("Saved capture")
        dismissKeyboardIfNeeded(in: app)
        app.buttons["Add"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))

        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Saved capture"))
        let cancelled = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cancelled capture"))
        XCTAssertTrue(saved.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(cancelled.count, 0)

        saved.firstMatch.tap()
        let editor = app.navigationBars["Task Details"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCUIDevice.shared.system.open(captureURL)
        XCTAssertTrue(editor.exists)
        XCTAssertFalse(title.exists)
        editor.buttons["Done"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        app.buttons["Cancel"].tap()
    }

    @MainActor
    func testColdCaptureKeepsDraftWhenNoListIsWritable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let reset = "-performance-fixture-reset"
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", reset,
            "-performance-no-writable-lists", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "smart:All Tasks", "-defaultReminderEnabled", "NO"
        ]
        defer { app.terminate() }
        app.open(captureURL)
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        title.typeText("Refused capture")
        dismissKeyboardIfNeeded(in: app)
        app.buttons["Add"].tap()
        let refusal = app.alerts.staticTexts["This list is read-only. Choose another list or ask the list owner for permission to edit it."]
        XCTAssertTrue(refusal.waitForExistence(timeout: 5), app.debugDescription)
        app.alerts.buttons["OK"].tap()
        XCTAssertEqual(title.value as? String, "Refused capture")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))

        app.terminate()
        app.launchArguments.removeAll { $0 == reset }
        app.open(captureURL)
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        let fixture = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture task 00000")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Refused capture")).firstMatch.exists)
    }

    @MainActor
    func testColdCaptureSavesAndSurvivesRelaunchWhenSyncServerIsUnreachable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let reset = "-performance-fixture-reset"
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", reset,
            "-performance-unreachable-capture-server", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "smart:All Tasks", "-defaultReminderEnabled", "NO"
        ]
        defer { app.terminate() }
        app.open(captureURL)
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        title.typeText("Offline capture")
        dismissKeyboardIfNeeded(in: app)
        app.buttons["Add"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        let failedSync = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Can't reach the server.")).firstMatch
        XCTAssertTrue(failedSync.waitForExistence(timeout: 15), app.debugDescription)

        app.terminate()
        app.launchArguments.removeAll { $0 == reset }
        app.open(captureURL)
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Offline capture"))
        XCTAssertTrue(saved.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(saved.count, 1)
    }

    @MainActor
    private func dismissKeyboardIfNeeded(in app: XCUIApplication) {
        let hide = app.keyboards.buttons["Hide keyboard"]
        if hide.isHittable {
            hide.tap()
            XCTAssertTrue(hide.waitForNonExistence(timeout: 5))
        }
    }

#if compiler(>=6.4)
    @MainActor
    func testCaptureComposerAnnouncesItsControls() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires the iOS 27 VoiceOver testing service.") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1",
            "-performance-fixture-reset", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "tab:settings", "-defaultReminderEnabled", "NO"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        XCUIDevice.shared.system.open(captureURL)
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        title.typeText("Plan the week")
        XCTAssertTrue(app.buttons["Add"].isEnabled)

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "New Task composer"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let voiceOver = XCUIDevice.shared.voiceOverService
        try voiceOver.enable()
        defer { if voiceOver.isEnabled { try? voiceOver.disable() } }
        let labels = ["Cancel", "Add", "Task title"]
        var announcements: [String] = []
        if let focused = try? voiceOver.currentSpeech() {
            announcements.append(focused.utterance)
        }
        // Enabling VoiceOver while editing can start focus in the keyboard.
        // Find the leading toolbar control, then read forward into the composer.
        for _ in 0..<12 where !announcements.contains(where: { $0.hasPrefix("Cancel") }) {
            announcements.append(try voiceOver.moveBackward().utterance)
        }
        for _ in 0..<12 {
            if labels.allSatisfy({ label in
                announcements.contains { $0.localizedCaseInsensitiveContains(label) }
            }) { break }
            announcements.append(try voiceOver.moveForward().utterance)
        }
        let transcript = XCTAttachment(string: announcements.joined(separator: "\n"))
        transcript.name = "New Task VoiceOver reading order"
        transcript.lifetime = .keepAlways
        add(transcript)
        for label in labels {
            XCTAssertTrue(announcements.contains { $0.localizedCaseInsensitiveContains(label) },
                "VoiceOver should announce \(label). Heard: \(announcements)")
        }
    }
#endif
}

import XCTest

final class TaskPermissionsJourneysTests: XCTestCase {
    @MainActor
    func testReadOnlySeriesOffersDedicatedTitleAndNotesEditor() throws {
        continueAfterFailure = false
        #if compiler(>=6.4)
        var restoreVoiceOver = false
        if #available(iOS 27.0, *), XCUIDevice.shared.voiceOverService.isEnabled {
            try XCUIDevice.shared.voiceOverService.disable()
            restoreVoiceOver = true
        }
        defer {
            if #available(iOS 27.0, *), restoreVoiceOver {
                XCTAssertNoThrow(try XCUIDevice.shared.voiceOverService.enable())
            }
        }
        #endif
        let app = launchSeriesFixture()
        defer { app.terminate() }

        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Repeating fixture task")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row.label.contains("Read-only series"), row.debugDescription)
        row.tap()

        let detail = app.navigationBars["Task Details"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Repeating fixture task"].exists)
        XCTAssertFalse(app.textFields["Task name"].exists)
        XCTAssertFalse(app.buttons["Add to Calendar"].exists)
        let due = app.switches["Due Date"]
        for _ in 0..<5 where !due.isHittable { app.swipeUp() }
        XCTAssertTrue(due.exists, app.debugDescription)
        XCTAssertFalse(due.isEnabled)

        let edit = app.buttons["Edit Series"]
        for _ in 0..<5 where !edit.isHittable { app.swipeDown() }
        XCTAssertTrue(edit.isHittable, app.debugDescription)
        edit.tap()
        let sheet = app.navigationBars["Edit Series"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.buttons["Cancel"].isEnabled)
        XCTAssertFalse(sheet.buttons["Save"].isEnabled)

        let title = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR value == %@", "Task name", "Repeating fixture task")).firstMatch
        XCTAssertTrue(title.isEnabled, app.debugDescription)
        let notes = app.textViews["Notes"]
        XCTAssertTrue(notes.isEnabled, app.debugDescription)
        XCTAssertEqual(notes.value as? String, "Saved notes for the repeating series")
        notes.tap()
        notes.typeText(" Draft")
        XCTAssertTrue(sheet.buttons["Save"].isEnabled)
        sheet.buttons["Cancel"].tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5))

        edit.tap()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertEqual(notes.value as? String, "Saved notes for the repeating series")
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            try verifyVoiceOverAnnouncements(["Edit Series", "Notes", "Cancel", "Save"], title: "Series editor")
        }
        #endif
    }

    #if compiler(>=6.4)
    @MainActor
    func testVoiceOverAnnouncesReadOnlySeriesRow() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires the iOS 27 VoiceOver testing service.") }
        let app = launchSeriesFixture()
        defer { app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Repeating fixture task")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        try verifyVoiceOverAnnouncements(["Repeating fixture task", "Read-only series"], title: "Series row")
    }
    #endif

    @MainActor
    private func launchSeriesFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", "-performance-fixture-reset",
            "-performance-caldav-series-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "smart:All Tasks", "-defaultDueDateRule", "none", "-defaultReminderEnabled", "NO"
        ]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        return app
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    @MainActor
    private func verifyVoiceOverAnnouncements(_ labels: [String], title: String) throws {
        let voiceOver = XCUIDevice.shared.voiceOverService
        let wasEnabled = voiceOver.isEnabled
        if !wasEnabled { try voiceOver.enable() }
        defer { if !wasEnabled, voiceOver.isEnabled { XCTAssertNoThrow(try voiceOver.disable()) } }

        var announcements: [String] = []
        defer {
            let transcript = XCTAttachment(string: announcements.joined(separator: "\n"))
            transcript.name = title
            transcript.lifetime = .keepAlways
            add(transcript)
        }
        if let focused = try? voiceOver.currentSpeech() {
            announcements.append(focused.utterance)
        }
        for _ in 0..<28 {
            if labels.allSatisfy({ label in announcements.contains { $0.localizedCaseInsensitiveContains(label) } }) {
                return
            }
            announcements.append(try voiceOver.moveForward().utterance)
        }
        for label in labels {
            XCTAssertTrue(announcements.contains { $0.localizedCaseInsensitiveContains(label) },
                          "VoiceOver should announce \(label). Heard: \(announcements)")
        }
    }
    #endif

    @MainActor
    func testReadOnlyTaskDueDateDoesNotChangeOrPersist() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let reset = "-performance-fixture-reset"
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", reset,
            "-performance-read-only-task-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-startupScreen", "smart:All Tasks", "-defaultDueDateRule", "none", "-defaultReminderEnabled", "NO"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        openReadOnlyTask(in: app)
        let due = app.switches["Due Date"]
        for _ in 0..<5 where !due.isHittable { app.swipeUp() }
        XCTAssertTrue(due.exists, app.debugDescription)
        XCTAssertEqual(due.value as? String, "0", "The saved task starts undated.")
        XCTAssertTrue(due.isEnabled && due.isHittable, "This control should explain a refused edit.")
        // The accessible element can include the label; tap the switch's trailing control.
        due.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: due.frame.width - min(24, due.frame.width / 2), dy: due.frame.height / 2)).tap()
        let refusal = app.alerts.staticTexts["This list is read-only. Ask the list owner for permission to edit it."]
        if refusal.waitForExistence(timeout: 3) { app.alerts.buttons["OK"].tap() }
        else { XCTFail("The read-only control did not explain the refusal.") }
        XCTAssertEqual(due.value as? String, "0", "The live editor must refuse a read-only date change.")

        app.terminate()
        app.launchArguments.removeAll { $0 == reset }
        app.launch()
        openReadOnlyTask(in: app)
        for _ in 0..<5 where !due.isHittable { app.swipeUp() }
        XCTAssertTrue(due.exists, app.debugDescription)
        XCTAssertEqual(due.value as? String, "0", "The attempted edit must not survive relaunch without Done.")

        let repeatRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Repeat")).firstMatch
        for _ in 0..<5 where !repeatRow.isHittable { app.swipeUp() }
        XCTAssertTrue(repeatRow.isHittable)
        repeatRow.tap()
        let picker = app.navigationBars["Repeat"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        app.buttons["Weekly"].tap()
        picker.buttons["Done"].tap()
        XCTAssertTrue(refusal.waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(picker.exists, "The refused Repeat draft should stay open.")
        picker.buttons["Cancel"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        app.navigationBars["Task Details"].buttons["Done"].tap()
    }

    @MainActor
    private func openReadOnlyTask(in app: XCUIApplication) {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Read-only due-date target")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        row.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5), app.debugDescription)
    }
}

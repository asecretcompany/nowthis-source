import CoreFoundation
import XCTest

final class SettingsJourneysTests: XCTestCase {
    @MainActor
    func testAllDayDefaultCarriesThroughQuickAdd() throws {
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
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "1", "-performance-list-count", "1", "-performance-fixture-reset",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-startupScreen", "tab:settings",
            "-defaultDueDateRule", "today", "-defaultReminderEnabled", "NO"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        let taskSettings = app.buttons["settings.tasks"]
        XCTAssertTrue(taskSettings.waitForExistence(timeout: 8))
        taskSettings.tap()
        let type = app.buttons["settings.tasks.defaultDueDateType"]
        for _ in 0..<4 where !type.isHittable { app.swipeUp() }
        XCTAssertTrue(type.isHittable)
        let dueTime = app.descendants(matching: .any).matching(identifier: "settings.tasks.defaultDueTime").firstMatch
        type.tap()
        app.buttons["Timed"].tap()
        XCTAssertTrue(dueTime.waitForExistence(timeout: 5))
        type.tap()
        app.buttons["All Day"].tap()
        XCTAssertTrue(dueTime.waitForNonExistence(timeout: 5))

        app.open(URL(string: "nowthis://new-task")!)
        let title = app.descendants(matching: .any).matching(identifier: "Task title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        let allDay = app.switches["All Day"]
        XCTAssertTrue(allDay.waitForExistence(timeout: 5))
        XCTAssertEqual(allDay.value as? String, "1")
        title.tap()
        title.typeText("All-day default fixture")
        app.buttons["Add"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        let added = taskRows(named: "All-day default fixture", in: app).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(added.label.localizedCaseInsensitiveContains("All day"), added.label)

        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let voiceOver = XCUIDevice.shared.voiceOverService
            try voiceOver.enable()
            defer { XCTAssertNoThrow(try voiceOver.disable()) }
            var speech = try? voiceOver.currentSpeech().utterance
            for _ in 0..<24 where speech?.contains("All-day default fixture") != true {
                speech = try voiceOver.moveForward().utterance
            }
            let announcement = try XCTUnwrap(speech)
            XCTAssertTrue(announcement.contains("All-day default fixture"), announcement)
            XCTAssertTrue(announcement.localizedCaseInsensitiveContains("All day"), announcement)
            let transcript = XCTAttachment(string: announcement)
            transcript.name = "All-day task VoiceOver announcement"
            transcript.lifetime = .keepAlways
            add(transcript)
        }
        #endif
    }

    @MainActor
    func testSyncLogExplainsHowToRecordWhenDisabled() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-performance-task-count", "20", "-performance-list-count", "1",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Settings"].tap()
        app.buttons["Accounts & Sync"].tap()
        XCTAssertTrue(app.navigationBars["Accounts & Sync"].waitForExistence(timeout: 5))
        let record = app.switches["settings.sync.recordLog"]
        for _ in 0..<4 where !record.isHittable { app.swipeUp() }
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        if record.value as? String == "1" { record.tap() }
        XCTAssertEqual(record.value as? String, "0")
        let log = app.buttons["settings.sync.viewLog"]
        XCTAssertTrue(log.isHittable)
        log.tap()
        XCTAssertTrue(app.navigationBars["Sync Log"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Turn on Record Sync Log in Accounts & Sync, then tap Sync Now to record a log."].exists)
        attachScreenshot(of: app, named: "Sync Log recording disabled")
    }

    @MainActor
    func testSyncFailureOpensAccountsAndSyncFromAnotherSettingsPage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "20", "-performance-list-count", "1",
            "-performance-missing-credentials", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        app.buttons["settings.tasks"].tap()
        app.buttons["Task Detail Layout"].tap()
        XCTAssertTrue(app.navigationBars["Task Detail Layout"].waitForExistence(timeout: 5))

        let failure = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Can't sign in to Fixture Nextcloud")).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 10))
        failure.tap()
        XCTAssertTrue(app.navigationBars["Accounts & Sync"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Add Account"].exists)
        XCTAssertTrue(app.staticTexts["Fixture Nextcloud"].exists)
    }

    @MainActor
    func testSettingsGroupsRelatedControlsAndKeepsTheIconPreviewCompact() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "20", "-performance-list-count", "1",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        attachScreenshot(of: app, named: "Settings topics")

        let tasks = app.buttons["settings.tasks"]
        XCTAssertTrue(tasks.waitForExistence(timeout: 5), "Settings should have a dedicated Tasks page.")
        tasks.tap()
        XCTAssertTrue(app.buttons["Task Detail Layout"].exists)
        XCTAssertTrue(app.staticTexts["New Task Defaults"].exists)
        app.navigationBars["Tasks"].buttons.firstMatch.tap()

        app.buttons["Appearance & Layout"].tap()
        XCTAssertTrue(app.buttons["App Icon"].exists)
        XCTAssertTrue(app.staticTexts["Tab Bar"].exists)
        app.buttons["App Icon"].tap()
        XCTAssertTrue(app.buttons["app-icon-default"].exists)
        app.navigationBars["App Icon"].buttons.firstMatch.tap()
        app.navigationBars["Appearance & Layout"].buttons.firstMatch.tap()

        app.buttons["Accounts & Sync"].tap()
        XCTAssertTrue(app.buttons["Add Account"].exists)
        XCTAssertTrue(app.staticTexts["Sync History"].exists)
        app.navigationBars["Accounts & Sync"].buttons.firstMatch.tap()

        app.buttons["Notifications"].tap()
        XCTAssertTrue(app.switches["Banners"].exists)
        app.navigationBars["Notifications"].buttons.firstMatch.tap()

        app.buttons["Integrations"].tap()
        XCTAssertTrue(app.switches["Sync to Apple Calendar"].exists)
        app.navigationBars["Integrations"].buttons.firstMatch.tap()

        app.buttons["Support Development"].tap()
        let more = app.buttons["More Icons"]
        for _ in 0..<4 where !more.exists || !more.isHittable { app.swipeUp() }
        XCTAssertTrue(more.isHittable)
        XCTAssertTrue(app.staticTexts["Supporter 2026"].exists)
        XCTAssertTrue(app.staticTexts["Midnight"].exists)
        let thirdPreview = app.staticTexts["Confetti"]
        XCTAssertFalse(thirdPreview.exists, "Only two artwork previews should be rendered initially.")
        attachScreenshot(of: app, named: "Two-icon Supporter preview")
        more.tap()
        XCTAssertTrue(thirdPreview.waitForExistence(timeout: 5))
        app.buttons["Fewer Icons"].tap()
        XCTAssertTrue(thirdPreview.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testDeletingSyncedCalDAVAccountDuringSyncReturnsToUsableSettings() {
        deleteCalDAVAccountDuringSync(containsUnsyncedTask: false)
    }

    @MainActor
    func testDeletingCalDAVAccountDuringSyncRecoversUnsyncedTaskOnce() {
        deleteCalDAVAccountDuringSync(containsUnsyncedTask: true)
    }

    @MainActor
    private func deleteCalDAVAccountDuringSync(containsUnsyncedTask: Bool) {
        continueAfterFailure = false
        let run = UUID().uuidString
        let requestStarted = expectation(description: "The fixture received the CalDAV discovery request")
        let signal = "com.asecretcompany.nowthis.account-deletion-test.\(run)"
        let notifications = CFNotificationCenterGetDarwinNotifyCenter()
        let startedName = CFNotificationName((signal + ".started") as CFString)
        let observer = Unmanaged.passUnretained(requestStarted).toOpaque()
        CFNotificationCenterAddObserver(notifications, observer, { _, observer, _, _, _ in
            guard let observer else { return }
            Unmanaged<XCTestExpectation>.fromOpaque(observer).takeUnretainedValue().fulfill()
        }, startedName.rawValue, nil, .deliverImmediately)
        defer { CFNotificationCenterRemoveObserver(notifications, observer, startedName, nil) }

        let app = XCUIApplication()
        app.launchArguments = [
            "-performance-task-count", "12", "-performance-list-count", "1",
            "-performance-fixture-reset", "-performance-account-deletion-run", run,
            "-startupScreen", "smart:Today", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        if containsUnsyncedTask { app.launchArguments.append("-performance-account-deletion-unsynced") }
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }

        let tasks = app.tabBars.buttons["Tasks"]
        XCTAssertTrue(tasks.waitForExistence(timeout: 10))
        if !tasks.isSelected { tasks.tap() }
        let synced = taskRows(named: "Fixture task 00000", in: app)
        XCTAssertTrue(synced.firstMatch.waitForExistence(timeout: 5), "The synced fixture task must be shown in Today")
        let unsynced = taskRows(named: "Unsynced account deletion task", in: app)
        if containsUnsyncedTask {
            XCTAssertTrue(unsynced.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(unsynced.count, 1)
        }

        app.tabBars.buttons["Settings"].tap()
        app.buttons["Accounts & Sync"].tap()
        let accounts = app.navigationBars["Accounts & Sync"]
        XCTAssertTrue(accounts.waitForExistence(timeout: 5))
        let account = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture CalDAV deletion account,")).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 5), "The synthetic CalDAV account must be available for deletion")
        let recoveryVault = app.staticTexts["Recovered"]
        let controlVault = app.staticTexts["Fixture control Vault"]
        XCTAssertFalse(recoveryVault.exists)
        XCTAssertEqual(controlVault.exists, !containsUnsyncedTask)
        wait(for: [requestStarted], timeout: 5)
        let syncing = app.buttons["Syncing in progress"]
        XCTAssertTrue(syncing.waitForExistence(timeout: 5))

        account.tap()
        let editor = app.navigationBars["Edit Account"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let delete = app.buttons["Delete account"]
        let editorForm = app.collectionViews.firstMatch
        for _ in 0..<4 where !delete.isHittable { editorForm.swipeUp() }
        XCTAssertTrue(delete.isHittable)
        delete.tap()
        let confirm = app.buttons["Delete Account & All Data"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()

        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        XCTAssertTrue(accounts.waitForExistence(timeout: 5))
        XCTAssertTrue(account.waitForNonExistence(timeout: 5))
        XCTAssertTrue(syncing.exists, "The deletion should finish while CalDAV discovery is still in flight")
        let releaseName = CFNotificationName((signal + ".release") as CFString)
        CFNotificationCenterPostNotification(notifications, releaseName, nil, nil, false)
        XCTAssertTrue(app.buttons["Sync now"].waitForExistence(timeout: 5))
        XCTAssertFalse(account.exists, "The held discovery response must not bring the removed account back")
        XCTAssertEqual(recoveryVault.exists, containsUnsyncedTask)
        XCTAssertEqual(controlVault.exists, !containsUnsyncedTask)

        let addAccount = app.buttons["Add Account"]
        XCTAssertTrue(addAccount.isHittable)
        addAccount.tap()
        XCTAssertTrue(app.buttons["accountChoice.caldav"].waitForExistence(timeout: 5))

        tasks.tap()
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: 5))
        XCTAssertTrue(synced.firstMatch.waitForNonExistence(timeout: 5))
        if containsUnsyncedTask {
            XCTAssertTrue(unsynced.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(unsynced.count, 1)
            let back = app.buttons["BackButton"]
            if back.exists { back.tap() } else { app.buttons["tasks.showSidebar"].tap() }
            let recoveryList = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Recovered Tasks,")).firstMatch
            let sidebar = app.collectionViews.firstMatch
            for _ in 0..<3 where !recoveryList.isHittable { sidebar.swipeUp() }
            XCTAssertTrue(recoveryList.isHittable)
            recoveryList.tap()
            XCTAssertTrue(app.navigationBars["Recovered Tasks"].waitForExistence(timeout: 5))
            XCTAssertEqual(unsynced.count, 1)
        }
    }

    @MainActor
    private func taskRows(named title: String, in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title))
    }

    @MainActor
    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

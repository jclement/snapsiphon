import XCTest

/// The Settings tab of a set-up app. Storage is saved with Save anyway against
/// a closed localhost port, so nothing is ever uploaded.
final class SettingsTests: SnapSiphonUITestCase {

    static let switches = [
        "Photos", "Videos", "Favorites only", "Live Photo motion clips", "Hidden album",
        "Upload large files in one piece", "Wi-Fi only", "Pause on low battery", "Keep screen on",
        "Pew pew mode", "Purge deleted backups automatically", "Auto back up on open",
    ]
    static let sliders = [
        "Parallel uploads", "Speed limit", "Purge grace period", "Journal every", "Checkpoint every",
        "Remind me",
    ]
    static let buttons = [
        "Back up from", "Clean up now", "Write checkpoint now", "Reload index from repository",
        "Verify all backups", "Restore script", "Reset local index",
    ]

    private func configuredApp() -> XCUIApplication {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.configureUntestedStorage(app)
        return app
    }

    func testEveryControlCanBeReached() {
        let app = configuredApp()
        SettingsScreen.unlock(app)

        XCTAssertTrue(Setup.setupLink(app, "Encryption key").isHittable)
        XCTAssertTrue(Setup.setupLink(app, "Storage bucket").isHittable)
        for name in Self.switches {
            app.scroll(to: app.switches[name].firstMatch)
        }
        app.scroll(to: app.sliders.firstMatch, up: false, maxSwipes: 60)   // back to the top
        for name in Self.sliders {
            app.scroll(to: app.sliders[name])
        }
        app.scroll(to: app.buttons["Back up from"], up: false, maxSwipes: 60)
        for name in Self.buttons {
            let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            app.scroll(to: button)
        }
    }

    func testUploadLargeFilesInOnePieceIsSavedAcrossRelaunch() {
        let app = configuredApp()
        SettingsScreen.unlock(app)
        let toggle = app.switches["Upload large files in one piece"]
        app.scroll(to: toggle)
        XCTAssertFalse(toggle.isOn, "It should be off by default")
        toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        XCTAssertTrue(toggle.isOn)

        app.terminate()
        XCUIApplication.snapSiphon().launch()
        SettingsScreen.unlock(app)
        app.scroll(to: toggle)
        XCTAssertTrue(toggle.isOn, "The setting wasn't saved")

        // And off again.
        toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        app.terminate()
        XCUIApplication.snapSiphon().launch()
        SettingsScreen.unlock(app)
        app.scroll(to: toggle)
        XCTAssertFalse(toggle.isOn, "Turning it off wasn't saved")
    }

    func testSettingsLockAgainAfterTheAppGoesToTheBackground() {
        let app = configuredApp()
        SettingsScreen.unlock(app)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 5))
        app.activate()

        // Locked again, and asking for Face ID.
        app.staticTexts["Settings locked"].waitToAppear()
        XCTAssertFalse(app.switches["Photos"].exists)
        Thread.sleep(forTimeInterval: 2)
        Biometrics.noMatch()
        Setup.dismissAuthenticationPrompt()
        XCTAssertTrue(app.staticTexts["Settings locked"].exists)
        XCTAssertFalse(app.switches["Photos"].exists, "A failed Face ID unlocked Settings")

        app.buttons["Unlock"].tap()
        Thread.sleep(forTimeInterval: 2)
        Biometrics.match()
        app.switches["Photos"].waitToAppear()
    }

    func testExportingAScriptWithSecretsAsksForFaceID() {
        let app = configuredApp()
        SettingsScreen.unlock(app)
        let viewer = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH 'restore.py'")).firstMatch

        // Failed Face ID: no script.
        SettingsScreen.chooseRestoreScript(app, "With secrets baked in")
        Thread.sleep(forTimeInterval: 2)
        Biometrics.noMatch()
        Setup.dismissAuthenticationPrompt()
        XCTAssertTrue(viewer.staysAway(4), "A script with secrets was exported without Face ID")

        // Matching Face ID: the script.
        SettingsScreen.chooseRestoreScript(app, "With secrets baked in")
        Thread.sleep(forTimeInterval: 2)
        Biometrics.match()
        viewer.waitToAppear()
    }

    func testExportingAScriptWithoutSecretsDoesNotAskAgain() {
        let app = configuredApp()
        SettingsScreen.unlock(app)
        SettingsScreen.chooseRestoreScript(app, "Without secrets")
        app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH 'restore.py'")).firstMatch
            .waitToAppear()
    }

    /// 1.0 is free: nothing to buy, and no background backup setting.
    func testNothingToBuyAndNoBackgroundBackupSetting() {
        let app = configuredApp()
        SettingsScreen.unlock(app)
        var seen = Set<String>()
        // Read every label on the whole Settings screen, top to bottom.
        for _ in 0..<40 {
            let before = seen.count
            for element in app.descendants(matching: .any).allElementsBoundByIndex where element.exists {
                seen.insert(element.label)
            }
            if seen.count == before && app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'SnapSiphon v'")).firstMatch.isHittable {
                break
            }
            app.swipeUp()
        }
        attachText("settings labels", seen.sorted().joined(separator: "\n"))
        XCTAssertTrue(seen.contains("Upload large files in one piece"), "Didn't read the whole screen")
        let forbidden = ["purchase", "buy", "subscri", "unlock background", "background backup",
                         "back up in the background", "restore purchases", "price", "pro version"]
        for label in seen {
            for word in forbidden {
                XCTAssertFalse(label.localizedCaseInsensitiveContains(word),
                               "Settings mentions \"\(word)\": \(label)")
            }
        }
        for name in app.switches.allElementsBoundByIndex.map(\.label) {
            XCTAssertFalse(name.localizedCaseInsensitiveContains("background"), "A background setting: \(name)")
        }
    }
}

enum SettingsScreen {
    /// Opens Settings, which asks for Face ID once the app is set up, and answers it.
    static func unlock(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.tab("Settings").waitToAppear(file: file, line: line).tap()
        app.staticTexts["Settings locked"].waitToAppear(file: file, line: line)
        Thread.sleep(forTimeInterval: 2)   // the system prompt comes up by itself
        Biometrics.match()
        app.switches["Photos"].waitToAppear(file: file, line: line)
    }

    static func chooseRestoreScript(_ app: XCUIApplication, _ choice: String) {
        let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Restore script'")).firstMatch
        app.scroll(to: button).tap()
        app.alerts["Restore script"].waitToAppear().buttons[choice].tap()
    }
}

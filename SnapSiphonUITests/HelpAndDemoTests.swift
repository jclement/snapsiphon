import XCTest

/// The Help tab's links. The app is started with SNAPSIPHON_UITEST_RECORD_LINKS,
/// so a tapped link shows its address instead of opening it, and no page loads.
final class LinkTests: SnapSiphonUITestCase {

    private func tappedAddress(_ title: String) -> String {
        let app = XCUIApplication.snapSiphon(reset: true, recordLinks: true)
        app.launch()
        app.tab("Help").waitToAppear().tap()
        let link = app.buttons[title].exists ? app.buttons[title] : app.links[title]
        link.waitToAppear().tap()
        return app.staticTexts["uitest.openedURL"].waitToAppear().label
    }

    func testPrivacyPolicyLink() {
        XCTAssertEqual(tappedAddress("Privacy Policy"), "https://www.straybits.ca/snapsiphon/privacy")
    }

    func testSupportLink() {
        XCTAssertEqual(tappedAddress("Support"), "https://www.straybits.ca/snapsiphon/support")
    }

    /// Help stays readable while Settings is locked, so anyone holding the phone
    /// can find out how to restore.
    func testHelpIsNotLocked() {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.configureUntestedStorage(app)
        app.tab("Help").tap()
        XCTAssertTrue(app.buttons["Privacy Policy"].waitForExistence(timeout: 5)
                      || app.links["Privacy Policy"].exists)
        XCTAssertFalse(app.staticTexts["Settings locked"].exists)
    }
}

/// Pause and resume, and the activity log, with the demo mode's made-up backup.
/// Demo mode never uploads, so Pause is real but Resume can't start anything.
final class DemoBackupTests: SnapSiphonUITestCase {

    func testPauseStopsTheUploadAndIsLogged() {
        let app = XCUIApplication.snapSiphon(demo: "uploading", screen: "backup")
        app.launch()
        let status = app.otherElements["Status"].exists ? app.otherElements["Status"] : app.staticTexts["Status"]
        XCTAssertEqual(status.waitToAppear().value as? String, "Uploading")
        XCTAssertTrue(app.staticTexts["IMG_0142.HEIC"].exists || app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'IMG_0142.HEIC'")).firstMatch.exists,
                      "The upload lanes aren't showing")

        app.buttons["Pause"].waitToAppear().tap()
        app.buttons["Resume"].waitToAppear()
        XCTAssertEqual(status.value as? String, "Backup paused")
        XCTAssertFalse(app.buttons["Pause"].exists)

        app.tab("Activity").tap()
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Paused.'"))
            .firstMatch.waitToAppear()
    }

    func testResumeButtonCanBeTapped() {
        let app = XCUIApplication.snapSiphon(demo: "uploading", screen: "backup")
        app.launch()
        app.buttons["Pause"].waitToAppear().tap()
        let resume = app.buttons["Resume"].waitToAppear()
        XCTAssertTrue(resume.isEnabled && resume.isHittable)
        // Demo mode ignores Resume (BackupEngine.resume returns early), so this
        // only shows the button works as a control, not that a backup restarts.
        resume.tap()
        XCTAssertTrue(app.buttons["Resume"].exists)
    }

    func testActivityLogShowsTheRunsEvents() {
        let app = XCUIApplication.snapSiphon(demo: "complete", screen: "activity")
        app.launch()
        for message in ["Backup started.", "Uploaded IMG_0140.MOV", "Waiting for Wi-Fi.",
                        "Back on Wi-Fi. Backup resumed.", "Journal 3/12 committed."] {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", message))
                .firstMatch.waitToAppear(5)
        }
    }
}

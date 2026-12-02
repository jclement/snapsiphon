import XCTest

/// Full, limited and denied photo access, answered in the system's own alert.
/// scripts/ui-tests.sh adds three generated sample images to the simulator's
/// library, next to the samples every new simulator has. Storage points at a
/// closed localhost port, so a scan runs but nothing is uploaded.
final class PhotoAccessTests: SnapSiphonUITestCase {

    /// A set-up app that hasn't asked for photo access yet, back on the dashboard.
    private func configuredAppWithoutPhotoAccess() -> XCUIApplication {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        Setup.configureUntestedStorage(app)
        app.terminate()
        app.launchEnvironment["SNAPSIPHON_UITEST_RESET"] = nil
        app.launch()
        app.buttons["Back Up Now"].waitToAppear()
        return app
    }

    /// Taps Back Up Now and answers the photo access alert with `choice`.
    private func askForAccess(_ app: XCUIApplication, choosing choice: String) {
        app.buttons["Back Up Now"].tap()
        let alerts = [springboard.alerts.firstMatch, app.alerts.firstMatch]
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            for alert in alerts where alert.exists {
                attachText("photo access alert", alert.debugDescription)
                let button = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", choice)).firstMatch
                XCTAssertTrue(button.exists, "No \(choice) button in the photo access alert")
                button.tap()
                return
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("The photo access alert didn't appear")
    }

    private func logEntry(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.tab("Activity").tap()
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func queuedCount(_ app: XCUIApplication) -> Int? {
        let entry = logEntry(app, containing: "Scan complete").waitToAppear(30)
        attachText("scan result", entry.label)
        // "… Scan complete — 3 new items queued."
        let digits = entry.label.components(separatedBy: "Scan complete").last?
            .split(whereSeparator: { !$0.isNumber && $0 != "," }).first
        return digits.flatMap { Int($0.replacingOccurrences(of: ",", with: "")) }
    }

    func testFullAccessScansTheWholeLibrary() throws {
        let app = configuredAppWithoutPhotoAccess()
        askForAccess(app, choosing: "Allow Full Access")
        let queued = try XCTUnwrap(queuedCount(app))
        XCTAssertGreaterThanOrEqual(queued, 3, "The three seeded images weren't all found")

        // The dashboard counts what's waiting.
        app.terminate()
        app.launch()
        let banner = app.buttons.matching(NSPredicate(format: "label CONTAINS 'to back up'")).firstMatch
        banner.waitToAppear(15)
        attachScreenshot("full access dashboard", app: app)
        XCTAssertTrue(banner.label.contains("\(queued) photo"), "Dashboard says: \(banner.label)")
    }

    func testDeniedAccessSaysAccessIsNeeded() {
        let app = configuredAppWithoutPhotoAccess()
        askForAccess(app, choosing: "Don’t Allow")
        logEntry(app, containing: "Photo access is required to scan").waitToAppear(15)
        XCTAssertFalse(logEntry(app, containing: "Scan complete").exists, "It scanned without access")
        app.tab("Backup").tap()
        attachScreenshot("denied access dashboard", app: app)
        // Nothing was counted.
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'to back up'")).firstMatch.exists)
    }

    func testLimitedAccessScansOnlyTheChosenPhotos() throws {
        let app = configuredAppWithoutPhotoAccess()
        askForAccess(app, choosing: "Limit Access")
        // The system photo picker: choose one photo, then Done.
        // Its grid cells are images labelled "Photo, <date>".
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo,'")).firstMatch
        if !photo.waitForExistence(timeout: 15) {
            attachText("picker", app.debugDescription)
            attachText("springboard", springboard.debugDescription)
            XCTFail("The limited access photo picker didn't appear")
            return
        }
        // XCUITest reports the remote picker's cells as not hittable, so tap where it is.
        Thread.sleep(forTimeInterval: 1)
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let done = app.buttons["Done"]
        done.waitToAppear().tap()
        // iOS may confirm the choice in a second alert.
        let allow = springboard.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow'")).firstMatch
        if allow.waitForExistence(timeout: 3) { allow.tap() }

        let queued = try XCTUnwrap(queuedCount(app))
        XCTAssertEqual(queued, 1, "Limited access should queue only the chosen photo")
    }
}

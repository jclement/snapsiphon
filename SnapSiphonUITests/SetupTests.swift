import XCTest

/// First launch, the encryption key, and storage setup with wrong details.
/// Storage tests use only 127.0.0.1: a closed port, and the pretend bucket from
/// scripts/ui-test-storage.py.
final class SetupTests: SnapSiphonUITestCase {

    // MARK: First launch and the key

    func testFirstLaunchCreatesThisPhonesKey() {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        app.staticTexts["Let's get set up"].waitToAppear()

        Setup.openKeys(app)
        // The key made on first launch is listed as this phone's.
        _ = Setup.thisPhonesRecipient(app)
        XCTAssertTrue(app.staticTexts["1 key"].exists)
        XCTAssertTrue(app.buttons["Reveal this phone's secret key"].exists)
        // It isn't offered again, so nothing can replace it by accident.
        XCTAssertFalse(app.buttons["Generate & add this phone's key"].exists)

        // The same key is still there after a relaunch.
        let recipient = Setup.thisPhonesRecipient(app)
        app.terminate()
        XCUIApplication.snapSiphon().launch()
        Setup.openKeys(app)
        XCTAssertEqual(Setup.thisPhonesRecipient(app), recipient)
    }

    func testSavingTheKeyAsksForFaceIDThenShowsTheSecret() {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.openKeys(app)

        // A failed Face ID shows nothing.
        app.buttons["Reveal this phone's secret key"].waitToAppear().tap()
        Thread.sleep(forTimeInterval: 2)   // let the system prompt come up
        Biometrics.noMatch()
        XCTAssertTrue(app.staticTexts["Save your secret key now"].staysAway(4),
                      "The secret was shown without a successful Face ID")

        // Dismiss the retry prompt if the system shows one, then try again.
        Setup.dismissAuthenticationPrompt()
        app.buttons["Reveal this phone's secret key"].tap()
        Biometrics.match(until: app.staticTexts["Save your secret key now"])
        app.staticTexts["Save your secret key now"].waitToAppear()
        // Hidden until asked for, then the real age secret.
        XCTAssertTrue(app.staticTexts["Secret key, hidden"].exists)
        app.buttons["Reveal"].tap()
        let secret = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'AGE-SECRET-KEY-1'")).firstMatch
        secret.waitToAppear()
        XCTAssertTrue(app.buttons["Copy"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Save your secret key now"].staysAway(1))
    }

    // MARK: Storage

    func testUnreachableHostShowsAnErrorAndIsNotSaved() throws {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.openStorage(app)
        Setup.fill(app, endpoint: "127.0.0.1:\(TestEnvironment.closedPort)", accessKey: "UITESTKEY")
        let message = Setup.saveAndExpectFailure(app)
        attachText("unreachable host message", message)
        XCTAssertFalse(message.isEmpty, "The failure didn't say what went wrong")
        app.alerts.buttons["Keep editing"].tap()

        Setup.assertNotSaved(app)
    }

    func testRefusedKeysShowAnErrorAndAreNotSaved() throws {
        let port = try XCTUnwrap(TestEnvironment.httpsPort, "Run this through scripts/ui-tests.sh")
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.openStorage(app)
        Setup.fill(app, endpoint: "127.0.0.1:\(port)", accessKey: "UITESTWRONGKEY")
        let message = Setup.saveAndExpectFailure(app)
        attachText("refused key message", message)
        XCTAssertTrue(message.contains("403") || message.localizedCaseInsensitiveContains("InvalidAccessKeyId")
                      || message.localizedCaseInsensitiveContains("denied"),
                      "The failure doesn't say the key was refused: \(message)")
        app.alerts.buttons["Keep editing"].tap()

        Setup.assertNotSaved(app)
    }

    func testServerWithoutHTTPSIsRefused() throws {
        // This server would accept the key, but only over plain HTTP.
        let port = try XCTUnwrap(TestEnvironment.httpPort, "Run this through scripts/ui-tests.sh")
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.openStorage(app)
        Setup.fill(app, endpoint: "http://127.0.0.1:\(port)", accessKey: TestEnvironment.goodAccessKey)
        let message = Setup.saveAndExpectFailure(app)
        attachText("plain HTTP message", message)
        XCTAssertFalse(message.isEmpty)
        // The scheme is dropped from the field: the app only speaks HTTPS.
        XCTAssertEqual(app.textFields["Endpoint host"].value as? String, "127.0.0.1:\(port)")
        app.alerts.buttons["Keep editing"].tap()

        Setup.assertNotSaved(app)
    }

    func testSaveAnywayKeepsDetailsThatFailedTheTest() {
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.configureUntestedStorage(app)
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Saved without a successful connection test'"))
            .firstMatch.waitToAppear()

        // Saved: after a relaunch the app is set up, and the fields are filled in.
        app.terminate()
        XCUIApplication.snapSiphon().launch()
        app.buttons["Back Up Now"].waitToAppear()
        XCTAssertFalse(app.staticTexts["Let's get set up"].exists)
    }

    func testSaveAndTestSavesStorageThatWorks() throws {
        let port = try XCTUnwrap(TestEnvironment.httpsPort, "Run this through scripts/ui-tests.sh")
        let app = XCUIApplication.snapSiphon(reset: true)
        app.launch()
        Setup.openStorage(app)
        Setup.fill(app, endpoint: "https://127.0.0.1:\(port)/", accessKey: TestEnvironment.goodAccessKey)
        app.scroll(to: app.buttons["Save & Test"]).tap()
        app.staticTexts["Saved — bucket reachable and credentials valid."].waitToAppear(20)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        // A pasted address is saved as the bare host.
        XCTAssertEqual(app.textFields["Endpoint host"].value as? String, "127.0.0.1:\(port)")

        app.terminate()
        XCUIApplication.snapSiphon().launch()
        app.buttons["Back Up Now"].waitToAppear()
    }
}

/// Steps the setup tests share.
enum Setup {
    static func setupLink(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    static func openKeys(_ app: XCUIApplication) {
        setupLink(app, "Encryption key").waitToAppear().tap()
        app.navigationBars["Encryption"].waitToAppear()
    }

    static func openStorage(_ app: XCUIApplication) {
        setupLink(app, "Storage bucket").waitToAppear().tap()
        app.navigationBars["Storage"].waitToAppear()
    }

    static func thisPhonesRecipient(_ app: XCUIApplication) -> String {
        // The row is spoken as "This phone's key, ending in …".
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH \"This phone's key, ending in\""))
            .firstMatch.waitToAppear().label
    }

    static func fill(_ app: XCUIApplication, endpoint: String, accessKey: String) {
        app.replaceText(in: app.textFields["Endpoint host"], with: endpoint)
        app.replaceText(in: app.textFields["Region"], with: "us-east-1")
        app.replaceText(in: app.textFields["Bucket"], with: "ui-test-bucket")
        app.replaceText(in: app.textFields["Access key ID"], with: accessKey)
        app.replaceText(in: app.secureTextFields["Secret access key"], with: "ui-test-secret")
        // Path-style is on by default, which a bare IP address needs.
        XCTAssertTrue(app.switches["Path-style addressing"].isOn)
    }

    /// Taps Save & Test, expects the save-anyway question, and returns its message.
    static func saveAndExpectFailure(_ app: XCUIApplication) -> String {
        app.scroll(to: app.buttons["Save & Test"]).tap()
        let alert = app.alerts["Connection failed — save anyway?"].waitToAppear(30)
        XCTAssertTrue(alert.buttons["Save anyway"].exists)
        XCTAssertTrue(alert.buttons["Keep editing"].exists)
        return alert.staticTexts.allElementsBoundByIndex.map(\.label)
            .filter { $0 != "Connection failed — save anyway?" }.joined(separator: "\n")
    }

    /// Nothing was saved: after a relaunch the app still needs setting up and
    /// the storage form is empty.
    static func assertNotSaved(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.terminate()
        XCUIApplication.snapSiphon().launch()
        app.staticTexts["Let's get set up"].waitToAppear(file: file, line: line)
        openStorage(app)
        let endpoint = app.textFields["Endpoint host"]
        let value = endpoint.value as? String
        XCTAssertTrue(value == nil || value == "" || value == endpoint.placeholderValue,
                      "The endpoint was saved: \(value ?? "")", file: file, line: line)
    }

    /// Storage pointed at a closed localhost port, saved with Save anyway, so
    /// the app counts as set up without any server.
    static func configureUntestedStorage(_ app: XCUIApplication) {
        openStorage(app)
        fill(app, endpoint: "127.0.0.1:\(TestEnvironment.closedPort)", accessKey: "UITESTKEY")
        _ = saveAndExpectFailure(app)
        app.alerts.buttons["Save anyway"].tap()
    }

    /// Cancels a Face ID / Touch ID retry prompt, if one is showing.
    static func dismissAuthenticationPrompt() {
        let cancel = springboard.buttons["Cancel"].firstMatch
        guard cancel.waitForExistence(timeout: 2) else { return }
        cancel.tap()
        // A new request made while this prompt is still closing is dropped.
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: cancel)], timeout: 5)
        Thread.sleep(forTimeInterval: 1)
    }
}

import XCTest

/// Every main screen, in demo mode, at every Dynamic Type size, on whichever
/// simulator this runs on (scripts/ui-tests.sh runs it on the smallest and
/// largest supported iPhones). At each size it checks that key text is on
/// screen and not cut off at the sides, then runs Xcode's accessibility audit.
///
/// Every audit issue is reported (in the log and as an attachment). An issue
/// only passes if `AuditFindings.reason(for:)` gives a written reason.
final class LayoutAndAccessibilityTests: SnapSiphonUITestCase {

    struct Screen {
        let name: String
        let demo: String
        let screen: String
        /// Where to open long screens, 0 top to 1 bottom, so every part is checked.
        var scrolls: [String] = ["0"]
        /// Text that must be fully on screen at the top of the screen.
        var keyText: [String] = []
        /// Buttons that must be on screen and tappable without scrolling.
        var keyButtons: [String] = []
    }

    static let backupKeyText = ["SnapSiphon"]

    func testDashboardReady() { check(Screen(name: "dashboard-ready", demo: "ready", screen: "backup",
                                             keyText: Self.backupKeyText, keyButtons: ["Back Up Now"])) }
    func testDashboardUploading() { check(Screen(name: "dashboard-uploading", demo: "uploading", screen: "backup",
                                                 keyText: Self.backupKeyText, keyButtons: ["Pause"])) }
    func testDashboardBigLibrary() { check(Screen(name: "dashboard-hidden", demo: "hidden", screen: "backup",
                                                  keyText: Self.backupKeyText, keyButtons: ["Back Up Now"])) }
    func testFirstRunSetup() { check(Screen(name: "setup", demo: "setup", screen: "setup",
                                            keyText: ["Let's get set up"])) }
    func testActivity() { check(Screen(name: "activity", demo: "complete", screen: "activity")) }
    func testSettings() { check(Screen(name: "settings", demo: "complete", screen: "settings",
                                       scrolls: ["0", "0.3", "0.6", "1"])) }
    func testHelp() { check(Screen(name: "help", demo: "complete", screen: "help", scrolls: ["0", "0.5", "1"])) }
    func testEncryptionKeys() { check(Screen(name: "keys", demo: "complete", screen: "keys", scrolls: ["0", "1"])) }
    func testStorage() { check(Screen(name: "storage", demo: "complete", screen: "storage",
                                      scrolls: ["0", "0.5", "1"])) }

    // MARK: -

    private func check(_ screen: Screen) {
        continueAfterFailure = true   // report every size, not just the first failure
        var report: [String] = []
        for size in TextSize.allCases {
            for scroll in screen.scrolls {
                let label = "\(TestEnvironment.device) \(screen.name) \(size.shortName) scroll \(scroll)"
                XCTContext.runActivity(named: label) { _ in
                    let app = XCUIApplication.snapSiphon(demo: screen.demo, screen: screen.screen,
                                                         scroll: scroll == "0" ? nil : scroll, textSize: size)
                    app.launch()
                    XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
                    Thread.sleep(forTimeInterval: 1)   // first layout and animations
                    if scroll == "0" { checkKeyContent(screen, app: app, label: label) }
                    checkNothingCutOffAtTheSides(app: app, label: label)
                    report += audit(app: app, label: label)
                    attachScreenshot(label, app: app)
                    app.terminate()
                }
            }
        }
        attachText("\(screen.name) audit issues", report.isEmpty ? "none" : report.joined(separator: "\n"))
        for line in report { print("AUDIT \(line)") }
    }

    private func checkKeyContent(_ screen: Screen, app: XCUIApplication, label: String) {
        let window = app.windows.firstMatch.frame
        let tabTop = app.tabBars.firstMatch.frame.minY
        for text in screen.keyText {
            let element = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
            guard element.waitForExistence(timeout: 5) else {
                XCTFail("\(label): \"\(text)\" is missing")
                continue
            }
            XCTAssertTrue(window.contains(element.frame), "\(label): \"\(text)\" is cut off: \(element.frame)")
        }
        for name in screen.keyButtons {
            let button = app.buttons[name]
            guard button.waitForExistence(timeout: 5) else {
                XCTFail("\(label): the \(name) button is missing")
                continue
            }
            XCTAssertTrue(button.isHittable, "\(label): \(name) can't be tapped")
            XCTAssertLessThanOrEqual(button.frame.maxY, tabTop + 1,
                                     "\(label): \(name) is under the tab bar or off screen")
        }
    }

    /// Text and buttons that are on screen must fit across it. (Text cut off
    /// at its end inside its own frame is the audit's textClipped check.)
    private func checkNothingCutOffAtTheSides(app: XCUIApplication, label: String) {
        let window = app.windows.firstMatch.frame
        let query = app.descendants(matching: .any).matching(NSPredicate(
            format: "elementType IN %@", [XCUIElement.ElementType.staticText.rawValue,
                                          XCUIElement.ElementType.button.rawValue,
                                          XCUIElement.ElementType.switch.rawValue,
                                          XCUIElement.ElementType.slider.rawValue,
                                          XCUIElement.ElementType.textField.rawValue]))
        for element in query.allElementsBoundByIndex {
            let frame = element.frame
            guard !frame.isEmpty, frame.maxY > window.minY, frame.minY < window.maxY else { continue }
            if frame.minX < window.minX - 1 || frame.maxX > window.maxX + 1 {
                XCTFail("\(label): \"\(element.label)\" runs off the side of the screen: \(frame)")
            }
        }
    }

    private func audit(app: XCUIApplication, label: String) -> [String] {
        var lines: [String] = []
        do {
            try app.performAccessibilityAudit(for: .all) { issue in
                let element = issue.element.map { "\($0.elementType) \"\($0.label)\"" } ?? "no element"
                let line = "\(label) | \(issue.auditType) | \(element) | \(issue.compactDescription)"
                if let reason = AuditFindings.reason(for: issue) {
                    lines.append("\(line) | not failed: \(reason)")
                    return true
                }
                lines.append(line)
                return false   // fails the test
            }
        } catch {
            XCTFail("\(label): the audit couldn't run: \(error)")
        }
        return lines
    }
}

/// Audit issues that don't fail the suite, each with the reason. Empty means
/// every issue the audit finds fails the test.
enum AuditFindings {
    static func reason(for issue: XCUIAccessibilityAuditIssue) -> String? {
        nil
    }
}

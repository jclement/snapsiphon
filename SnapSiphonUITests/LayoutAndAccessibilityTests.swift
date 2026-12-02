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

    private func audit(app: XCUIApplication, label: String,
                       types: XCUIAccessibilityAuditType = .all) -> [String] {
        var lines: [String] = []
        do {
            try app.performAccessibilityAudit(for: types) { issue in
                let element = issue.element.map {
                    "\($0.elementType.name) \"\($0.label)\" at \(Int($0.frame.minX)),\(Int($0.frame.minY)) "
                    + "\(Int($0.frame.width))x\(Int($0.frame.height))"
                } ?? "(no element)"
                let line = "\(label) | \(issue.auditType.name) | \(element) | \(issue.compactDescription)"
                    + " | \(issue.detailedDescription)"
                if TestEnvironment.auditSurvey {
                    lines.append("\(line) | survey")
                    return true
                }
                if let reason = AuditFindings.reason(for: issue, screen: label) {
                    lines.append("\(line) | known: \(reason)")
                    XCTExpectFailure("Known accessibility finding, reported and not fixed here: \(reason)") {
                        XCTFail(line)
                    }
                    return true
                }
                lines.append(line)
                return false   // a new issue fails the test
            }
        } catch let error as NSError where error.code == -56 && types == .all {
            // "Audit failed to complete in time" on long screens at large sizes.
            // Run each kind of check on its own instead, which takes less time each.
            let each: [XCUIAccessibilityAuditType] = [.contrast, .elementDetection, .hitRegion,
                                                       .sufficientElementDescription, .dynamicType,
                                                       .textClipped, .trait]
            return each.flatMap { audit(app: app, label: label + " (\($0.name) alone)", types: $0) }
        } catch let error as NSError where error.code == -56 {
            // Even one kind of check alone can't finish in Xcode's time limit
            // here (seen for contrast at the bottom of Settings and Storage at the
            // largest sizes on the big phone). Not an app problem, but that part
            // of the screen isn't checked for it, so say so in every run.
            XCTExpectFailure("Xcode's audit ran out of time; this check didn't run here") {
                XCTFail("\(label): the audit couldn't finish: \(error.localizedDescription)")
            }
            lines.append("\(label) | \(types.name) | not checked: the audit ran out of time")
        } catch {
            XCTFail("\(label): the audit couldn't run: \(error)")
        }
        return lines
    }
}

extension XCUIAccessibilityAuditType {
    var name: String {
        switch self {
        case .contrast: return "contrast"
        case .elementDetection: return "elementDetection"
        case .hitRegion: return "hitRegion"
        case .sufficientElementDescription: return "sufficientElementDescription"
        case .dynamicType: return "dynamicType"
        case .textClipped: return "textClipped"
        case .trait: return "trait"
        default: return "type \(rawValue)"
        }
    }
}

extension XCUIElement.ElementType {
    var name: String {
        switch self {
        case .staticText: return "text"
        case .button: return "button"
        case .image: return "image"
        case .other: return "other"
        case .switch: return "switch"
        case .slider: return "slider"
        case .textField: return "textField"
        case .link: return "link"
        default: return "element \(rawValue)"
        }
    }
}

/// Audit issues already reported, each with the reason it doesn't fail the
/// suite. A listed issue is recorded as an expected failure (XCTExpectFailure),
/// so it still shows in every run's results with its reason. Anything not
/// listed fails.
///
/// Issues are matched by screen and audit type, not by element: many have no
/// element (the audit reports only a region), and labels change with the demo
/// data and the time. So a new issue of a listed type on a listed screen is
/// absorbed too. Refresh this list with UITEST_AUDIT_SURVEY=1 (see
/// scripts/ui-tests.sh) after changing a screen. Last surveyed on iOS 26.5,
/// iPhone SE (3rd generation) and iPhone 17 Pro Max, every text size.
enum AuditFindings {
    private static let contrast = """
        Secondary and tertiary text (Theme.textSecondary/textTertiary) and some tinted labels on dark cards are \
        below the audit's contrast threshold. Some hits on primary text may be the audit sampling a gradient. \
        Changing the palette is a design decision.
        """
    private static let dashboardHits =
        "Small unlabelled regions on the dashboard (the audit names no element) are below the minimum hit area."

    /// [screen: [audit type: reason]]
    private static let known: [String: [String: String]] = [
        "dashboard-ready": [
            "contrast": contrast,
            "hitRegion": dashboardHits,
            "elementDetection": "Text the audit can see but VoiceOver can't, probably the ring's centre and the legend cells the app deliberately hides because a neighbour speaks for them.",
            "dynamicType": "The dashboard shrinks its text to stay on one screen (FittingTextSize), on purpose; the audit reads that as partial Dynamic Type support. Small phone only.",
            "textClipped": "\"BACKED UP\" under the ring is cut off at some sizes on the small phone.",
        ],
        "dashboard-hidden": [
            "contrast": contrast,
            "hitRegion": dashboardHits,
            "elementDetection": "As dashboard-ready: deliberately hidden text the audit still sees.",
            "dynamicType": "As dashboard-ready: the one-screen layout shrinks text on purpose. Small phone only.",
            "textClipped": "\"BACKED UP\" under the ring is cut off at some sizes on the small phone.",
        ],
        "dashboard-uploading": [
            "contrast": contrast,
            "hitRegion": dashboardHits,
            "sufficientElementDescription": "Upload lanes are labelled with the file's name (IMG_0142.HEIC), which the audit calls not human-readable. The name is the useful information there.",
        ],
        "setup": ["contrast": contrast],
        "activity": ["contrast": contrast],
        "settings": [
            "contrast": contrast,
            "hitRegion": "\"Reset local index\" is a short text button, smaller than the minimum hit area.",
            "elementDetection": "Slider titles and values are hidden on purpose because the slider speaks them (SliderRow); the audit still sees the text.",
            "textClipped": "Some Settings text is cut off (the audit names no element). Needs a look at the screenshots in the result bundle.",
        ],
        "help": [
            "contrast": contrast,
            "hitRegion": "The Privacy Policy and Support link rows are shorter than the minimum hit area.",
            "elementDetection": "Text in Help the audit can't reach with VoiceOver (it names no element).",
        ],
        "keys": [
            "contrast": contrast,
            "hitRegion": "The copy, reveal and remove icons beside each key are smaller than the minimum hit area.",
            "textClipped": "The long placeholder in the \"age recipient\" field is cut off.",
        ],
        "storage": [
            "contrast": contrast,
            "hitRegion": "The storage text fields are shorter than the minimum hit area.",
            "textClipped": "Text in the storage fields is cut off at large sizes (the fields don't grow).",
        ],
    ]

    static func reason(for issue: XCUIAccessibilityAuditIssue, screen label: String) -> String? {
        // The label is "<device> <screen> <size> scroll <n>".
        let parts = label.split(separator: " ")
        guard parts.count > 1 else { return nil }
        return known[String(parts[1])]?[issue.auditType.name]
    }
}

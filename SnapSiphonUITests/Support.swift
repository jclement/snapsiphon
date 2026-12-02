import Darwin
import XCTest

/// Values `scripts/ui-tests.sh` passes in (as TEST_RUNNER_… variables).
enum TestEnvironment {
    private static func value(_ name: String) -> String? {
        ProcessInfo.processInfo.environment["SNAPSIPHON_UITEST_\(name)"]
    }

    /// The pretend bucket over HTTPS, with a certificate the simulator trusts.
    static var httpsPort: String? { value("HTTPS_PORT") }
    /// The same pretend bucket without TLS.
    static var httpPort: String? { value("HTTP_PORT") }
    /// A localhost port nothing listens on.
    static var closedPort: String { value("CLOSED_PORT") ?? "1" }
    /// Record every audit issue without failing, to refresh `AuditFindings`.
    static var auditSurvey: Bool { value("AUDIT_SURVEY") == "1" }
    /// ss-ui-small or ss-ui-large.
    static var device: String { value("DEVICE") ?? "unknown" }

    /// The access key the pretend bucket accepts. Any other is refused.
    static let goodAccessKey = "UITESTGOODKEY"
}

/// Face ID / Touch ID on the simulator. `scripts/ui-tests.sh` enrols it; these
/// post the notifications the simulator menu's Matching Face / Non-matching
/// Face (or Touch ID) items post. The test runner runs inside the simulator,
/// so its notifications reach the simulator's biometric service.
enum Biometrics {
    /// `notify_post` from libSystem. Swift doesn't import notify.h, so it's
    /// looked up at run time.
    private static func notify_post(_ name: String) {
        typealias Post = @convention(c) (UnsafePointer<CChar>) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "notify_post") else {
            XCTFail("notify_post isn't available")
            return
        }
        _ = name.withCString { unsafeBitCast(symbol, to: Post.self)($0) }
    }

    static func match() {
        notify_post("com.apple.BiometricKit_Sim.pearl.match")
        notify_post("com.apple.BiometricKit_Sim.fingerTouch.match")
    }

    /// Posts a match every second until `result` appears, because the prompt
    /// can take a moment to come up and a match posted before it is lost.
    @discardableResult
    static func match(until result: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            match()
            if result.waitForExistence(timeout: 1) { return true }
        }
        return result.exists
    }

    static func noMatch() {
        notify_post("com.apple.BiometricKit_Sim.pearl.nomatch")
        notify_post("com.apple.BiometricKit_Sim.fingerTouch.nomatch")
    }
}

/// Every Dynamic Type size, smallest first, as UIKit names them.
enum TextSize: String, CaseIterable {
    case extraSmall = "UICTContentSizeCategoryXS"
    case small = "UICTContentSizeCategoryS"
    case medium = "UICTContentSizeCategoryM"
    case large = "UICTContentSizeCategoryL"   // the default
    case extraLarge = "UICTContentSizeCategoryXL"
    case extraExtraLarge = "UICTContentSizeCategoryXXL"
    case extraExtraExtraLarge = "UICTContentSizeCategoryXXXL"
    case accessibilityMedium = "UICTContentSizeCategoryAccessibilityM"
    case accessibilityLarge = "UICTContentSizeCategoryAccessibilityL"
    case accessibilityExtraLarge = "UICTContentSizeCategoryAccessibilityXL"
    case accessibilityExtraExtraLarge = "UICTContentSizeCategoryAccessibilityXXL"
    case accessibilityExtraExtraExtraLarge = "UICTContentSizeCategoryAccessibilityXXXL"

    var isAccessibilitySize: Bool { rawValue.contains("Accessibility") }
    var shortName: String { rawValue.replacingOccurrences(of: "UICTContentSizeCategory", with: "") }
}

extension XCUIApplication {
    /// The app, set to start the way a test needs.
    ///
    /// - reset: erase saved keys, credentials, settings and index first, as
    ///   on a first launch (`SNAPSIPHON_UITEST_RESET`, DEBUG simulator only).
    /// - demo / screen / scroll: the screenshot demo mode (see `DemoMode`).
    static func snapSiphon(reset: Bool = false, demo: String? = nil, screen: String? = nil,
                           scroll: String? = nil, textSize: TextSize? = nil,
                           recordLinks: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if reset { app.launchEnvironment["SNAPSIPHON_UITEST_RESET"] = "1" }
        if let demo { app.launchEnvironment["SNAPSIPHON_DEMO"] = demo }
        if let screen { app.launchEnvironment["SNAPSIPHON_DEMO_SCREEN"] = screen }
        if let scroll { app.launchEnvironment["SNAPSIPHON_DEMO_SCROLL"] = scroll }
        if recordLinks { app.launchEnvironment["SNAPSIPHON_UITEST_RECORD_LINKS"] = "1" }
        if let textSize {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize.rawValue]
        }
        return app
    }

    func tab(_ name: String) -> XCUIElement { tabBars.buttons[name] }

    /// Scrolls the main scroll view until `element` can be tapped.
    @discardableResult
    func scroll(to element: XCUIElement, up: Bool = true, maxSwipes: Int = 25,
                file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        var swipes = 0
        while !(element.exists && element.isHittable && fullyOnScreen(element)) && swipes < maxSwipes {
            // Drag in the part of the screen that's showing content: below
            // the navigation bar, above the keyboard and tab bar.
            let (top, bottom) = visibleBand()
            let origin = coordinate(withNormalizedOffset: .zero)
            let x = windows.firstMatch.frame.midX
            let high = origin.withOffset(CGVector(dx: x, dy: top + (bottom - top) * 0.25))
            let low = origin.withOffset(CGVector(dx: x, dy: top + (bottom - top) * 0.75))
            (up ? low : high).press(forDuration: 0.05, thenDragTo: up ? high : low)
            swipes += 1
        }
        if !(element.exists && element.isHittable) {
            print("HIERARCHY\n\(debugDescription)")
            XCTFail("Couldn't scroll to \(element)", file: file, line: line)
        }
        return element
    }

    /// The top and bottom of the area content scrolls through.
    private func visibleBand() -> (CGFloat, CGFloat) {
        let screen = windows.firstMatch.frame
        let navigationBar = navigationBars.firstMatch
        let top = navigationBar.exists && navigationBar.isHittable ? navigationBar.frame.maxY : screen.minY + 60
        var bottom = screen.maxY
        if tabBars.firstMatch.exists { bottom = min(bottom, tabBars.firstMatch.frame.minY) }
        if keyboards.firstMatch.exists { bottom = min(bottom, keyboards.firstMatch.frame.minY) }
        return (top, bottom)
    }

    private func fullyOnScreen(_ element: XCUIElement) -> Bool {
        let (top, bottom) = visibleBand()
        let frame = element.frame
        // The keyboard's suggestion bar may overlap the bottom edge a little.
        return frame.minY >= top && frame.midY <= bottom - 10
    }

    /// Clears a text field and types `text` into it.
    func replaceText(in field: XCUIElement, with text: String) {
        scroll(to: field)
        field.tap()
        if let current = field.value as? String, !current.isEmpty,
           current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text + "\n")   // Return ends editing and puts the keyboard away
    }
}

extension XCUIElement {
    /// Waits for the element and fails the test if it doesn't appear.
    @discardableResult
    func waitToAppear(_ timeout: TimeInterval = 10, file: StaticString = #filePath,
                      line: UInt = #line) -> XCUIElement {
        if !waitForExistence(timeout: timeout) {
            print("HIERARCHY\n\(XCUIApplication().debugDescription)")
            XCTFail("\(self) didn't appear", file: file, line: line)
        }
        return self
    }

    /// True if the element doesn't appear within `timeout`.
    func staysAway(_ timeout: TimeInterval) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: self)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .timedOut
    }

    var isOn: Bool { (value as? String) == "1" }
}

/// Springboard, which shows system alerts such as the photo access request.
let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

class SnapSiphonUITestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Attaches a screenshot, kept in the result bundle.
    func attachScreenshot(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func attachText(_ name: String, _ text: String) {
        print("ATTACHMENT \(name): \(text)")
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

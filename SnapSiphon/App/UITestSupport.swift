import Security
import SwiftUI

/// A test seam for the XCUITest suite (`mise run test:ui`), only in DEBUG
/// simulator builds, so a real phone can never run it. The simulator keeps
/// Keychain items after the app is deleted, and a UI test can't delete the app
/// anyway, so each test starts from a clean first launch by setting
/// `SNAPSIPHON_UITEST_RESET=1` in the launch environment.
enum UITestSupport {
    #if DEBUG && targetEnvironment(simulator)
    /// Erases everything this app saved before anything reads it: Keychain
    /// items (keys and storage credentials), settings, and the local index.
    static func resetIfAsked() {
        guard ProcessInfo.processInfo.environment["SNAPSIPHON_UITEST_RESET"] == "1" else { return }
        for itemClass in [kSecClassGenericPassword, kSecClassKey] {
            SecItemDelete([kSecClass as String: itemClass] as CFDictionary)
        }
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        let fileManager = FileManager.default
        if let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? fileManager.removeItem(at: support.appendingPathComponent("SnapSiphon", isDirectory: true))
        }
    }
    #else
    static func resetIfAsked() {}
    #endif
}

#if DEBUG && targetEnvironment(simulator)
/// With `SNAPSIPHON_UITEST_RECORD_LINKS=1`, a tapped link isn't opened. Its
/// address is shown in a label the UI tests read instead, so they can check
/// where the Privacy Policy and Support links go without loading the pages.
struct UITestLinkRecorder: ViewModifier {
    @State private var opened: String?

    func body(content: Content) -> some View {
        if ProcessInfo.processInfo.environment["SNAPSIPHON_UITEST_RECORD_LINKS"] == "1" {
            content
                .environment(\.openURL, OpenURLAction { url in
                    opened = url.absoluteString
                    return .handled
                })
                .overlay(alignment: .top) {
                    if let opened {
                        Text(opened).font(.caption2).accessibilityIdentifier("uitest.openedURL")
                    }
                }
        } else {
            content
        }
    }
}
#endif

import CryptoKit
import SwiftUI

extension DemoMode {
    /// Whether this is a demo. Always false except in DEBUG simulator builds,
    /// so a real phone can never run one. While it's true, storage requests
    /// fail (`S3Client.defaultSession`), the index is temporary, and keys,
    /// credentials and settings aren't saved.
    static var isActive: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return mode != nil
        #else
        return false
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Only true while the made-up keys and credentials are being added.
    fileprivate(set) static var isSeeding = false
    #else
    private static let isSeeding = false
    #endif

    /// Checked before every keychain write or delete.
    static var allowsKeychainWrites: Bool { !isActive || isSeeding }

    struct Blocked: LocalizedError {
        var errorDescription: String? { "Demo mode can't change keys or credentials." }
    }

    /// Fails every request without sending it.
    final class OfflineProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }
}

#if !(DEBUG && targetEnvironment(simulator))
enum DemoMode {}
#else
/// Screenshot support, only in DEBUG simulator builds. `SNAPSIPHON_DEMO` picks
/// the engine's made-up state (see `BackupEngine.seedDemoState`), and
/// `SNAPSIPHON_DEMO_SCREEN` picks the screen to open on. `scripts/screenshots.sh`
/// sets both.
enum DemoMode {
    enum Screen: String {
        case backup, activity, settings, help, setup, keys, storage, restore
    }

    static var mode: String? { getenv("SNAPSIPHON_DEMO").map { String(cString: $0) } }

    static var screen: Screen? {
        let environment = ProcessInfo.processInfo.environment
        guard isActive else { return nil }
        return environment["SNAPSIPHON_DEMO_SCREEN"].flatMap(Screen.init(rawValue:))
    }

    /// How far down to open the screen, from 0 (top) to 1 (bottom), so layout
    /// checks can reach the lower parts of long screens.
    static var scrollAnchor: UnitPoint? {
        guard screen != nil,
              let value = ProcessInfo.processInfo.environment["SNAPSIPHON_DEMO_SCROLL"],
              let y = Double(value) else { return nil }
        return UnitPoint(x: 0.5, y: y)
    }

    /// `example.com` is reserved for documentation, so this can never be a real host.
    static let storage = S3Config(endpoint: "s3.example.com", region: "us-east-1",
                                  bucket: "my-photo-archive", prefix: "SnapSiphon", pathStyle: true)
    static let credentials = S3Credentials(accessKeyID: "DEMO-ACCESS-KEY",
                                           secretAccessKey: "not-a-real-secret")

    /// Stores the made-up keys and credentials the setup screens display.
    /// Anything already saved is kept.
    @MainActor static func seedSimulator(_ keys: AgeKeyManager) {
        isSeeding = true
        defer { isSeeding = false }
        if !S3CredentialStore.hasCredentials { try? S3CredentialStore.save(credentials) }
        guard keys.recipients.isEmpty else { return }
        // Derived from fixed labels, so screenshots don't change between runs.
        if let phone = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed("phone")) {
            _ = try? keys.importIdentity(Age.Identity(privateKey: phone).bech32)
        }
        if let laptop = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed("laptop")) {
            try? keys.addRecipient(Age.Identity(privateKey: laptop).recipient.bech32)
        }
        if let hardware = try? P256.KeyAgreement.PrivateKey(rawRepresentation: seed("yubikey")) {
            try? keys.addRecipient(Bech32.encode(
                hrp: "age1yubikey", data: Array(hardware.publicKey.compressedRepresentation)))
        }
    }

    private static func seed(_ label: String) -> Data {
        Data(SHA256.hash(data: Data("SnapSiphon demo \(label)".utf8)))
    }
}

/// Opens a Settings sub-screen as the app does, with its back button and tab bar.
struct DemoSettingsTab: View {
    let screen: DemoMode.Screen
    @State private var path: [String] = ["detail"]

    var body: some View {
        switch screen {
        case .keys, .storage:
            NavigationStack(path: $path) {
                Color.clear
                    .navigationTitle("Settings")
                    .navigationDestination(for: String.self) { _ in
                        if screen == .keys { KeysView() } else { StorageSetupView() }
                    }
            }
        default:
            SettingsView()
        }
    }
}
#endif

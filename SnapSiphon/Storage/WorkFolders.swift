import Foundation
import Photos

/// Where temporary files go. They're separated by whether they ever hold
/// anything unencrypted, because that decides if they can be used while the
/// phone is locked.
struct WorkFolders {
    /// For files that only ever hold ciphertext: downloads, encrypted photos
    /// and videos, journals and checkpoints. Like the index and outbox, they
    /// can be used while the phone is locked, once it's been unlocked since
    /// it started.
    static let encryptedProtection = FileProtectionType.completeUntilFirstUserAuthentication
    /// For exported originals, decrypted checks, and snapshot and replay
    /// databases. iOS makes these unreadable soon after the phone locks, so
    /// no new photo can be prepared until it's unlocked. This is a privacy
    /// choice, and the privacy policy describes it, so change them together.
    static let plaintextProtection = FileProtectionType.complete

    let encrypted: URL
    let plaintext: URL

    /// Empties `root`, including anything a crash or an older version left
    /// there, then creates both folders. New files in each one get its
    /// protection by default. If this fails, whatever needs the folders
    /// reports it later: being locked or full mustn't stop the app opening.
    init(emptying root: URL) {
        let manager = FileManager.default
        encrypted = root.appendingPathComponent("encrypted", isDirectory: true)
        plaintext = root.appendingPathComponent("plaintext", isDirectory: true)
        let leftovers = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for file in leftovers { try? manager.removeItem(at: file) }
        for (folder, protection) in [(encrypted, Self.encryptedProtection),
                                     (plaintext, Self.plaintextProtection)] {
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Self.protect(folder, protection)
        }
    }

    static func protect(_ url: URL, _ protection: FileProtectionType) throws {
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }
}

/// Tells "the phone is locked" apart from real failures, so locking it never
/// marks files failed, counts as a lost connection, or looks like corruption.
enum DeviceLock {
    struct Locked: Error, LocalizedError {
        var errorDescription: String? {
            "This needs the iPhone to be unlocked. It will be tried again later."
        }
    }

    /// Whether a lock explains this error. Inside the app's own folders, only
    /// file protection refuses access, so a permission error is enough by
    /// itself, even if the phone has been unlocked since. Other file, photo
    /// and database errors only count while protected files are unavailable.
    static func explains(_ error: Error, protectedDataAvailable: Bool) -> Bool {
        if error is Locked || isPermissionError(error as NSError) { return true }
        guard !protectedDataAvailable else { return false }
        return error is PhotoLibrary.ExportError || error is SQLiteDatabase.DBError
            || [NSCocoaErrorDomain, NSPOSIXErrorDomain, PHPhotosErrorDomain]
                .contains((error as NSError).domain)
    }

    private static func isPermissionError(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, _):
            // A firewall or VPN can block a connection with EPERM too.
            return false
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError),
             (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
             (NSPOSIXErrorDomain, Int(EPERM)), (NSPOSIXErrorDomain, Int(EACCES)):
            return true
        default:
            return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isPermissionError) ?? false
        }
    }
}

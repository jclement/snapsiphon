import Foundation

/// Keeps the exact bytes of the one metadata write that may be outstanding,
/// so a retry can only ever repeat them. It sits beside the index, away from
/// the work folder that's emptied at launch. The bytes are already encrypted.
/// Like the index, they stay readable while the phone is locked (after its
/// first unlock), so a write that's under way when it locks can still be
/// saved and re-sent.
struct Outbox {
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    let directory: URL

    private func url(for hash: String) -> URL {
        directory.appendingPathComponent("\(hash).age")
    }

    /// Returns only once the copy would survive power loss. Must finish before
    /// the write's intent is saved: a crash in between leaves a file nothing
    /// refers to, and nothing has been sent.
    func save(_ file: URL, hash: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: Self.protection])
        let partial = directory.appendingPathComponent("\(UUID().uuidString).partial")
        defer { try? manager.removeItem(at: partial) }   // gone already once moved
        try manager.copyItem(at: file, to: partial)
        try manager.setAttributes([.protectionKey: Self.protection], ofItemAtPath: partial.path)
        try Self.flush(partial)
        try? manager.removeItem(at: url(for: hash))
        try manager.moveItem(at: partial, to: url(for: hash))
        try Self.flush(url(for: hash))
        try Self.flush(directory)
    }

    /// The saved bytes, or nil if they are missing or damaged. Throws when
    /// they can't be read right now, which says nothing about their content.
    func file(for hash: String) throws -> URL? {
        let file = url(for: hash)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Repo.sha256Hex(fileAt: file) == hash ? file : nil
    }

    /// Remove everything except one write's bytes.
    func removeAll(except hash: String? = nil) {
        let kept = hash.map { url(for: $0).lastPathComponent }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != kept {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// fsync alone can leave data in the drive's own cache.
    private static func flush(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) != 0, fsync(descriptor) != 0 { throw posixError() }
    }

    private static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

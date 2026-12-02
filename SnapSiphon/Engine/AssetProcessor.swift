import Foundation
import CryptoKit

/// Takes a single asset from library → encrypted → bucket. Stateless aside from
/// its collaborators, so many can run concurrently. Each step streams through a
/// temp file so a 4K video never has to sit in memory in the clear.
struct AssetProcessor {
    let photos: PhotoLibrary
    let client: S3Client
    let work: WorkFolders
    let blobs: BlobStore
    /// Whether Hidden-album assets may be exported (mirrors the setting).
    let allowHidden: Bool

    /// Where a file currently is in its lane's pipeline (drives the lane UI).
    enum Phase: Equatable, Sendable {
        case exporting      // pulling the original (possibly from iCloud)
        case encrypting
        case uploading
    }

    struct Result {
        var uuid: String              // blob name actually used
        var encryptedBytes: Int64
        var originalBytes: Int64
        var filename: String
        var plaintextHash: String
        var ciphertextHash: String
        var alreadyPresent: Bool
        var replacedUUID: String?     // see BlobStore.Stored
        var isHidden: Bool            // see PhotoLibrary.Exported
        /// The stored file was read back or written by this upload, so it's
        /// known to be good (not just found by a HEAD request).
        var contentChecked: Bool
    }

    /// Hashes produced in the single encrypt pass: sha256 of the source (for
    /// restore-time verification), sha256 of the ciphertext (for repository
    /// verification), and MD5 of the ciphertext (Content-MD5 upload integrity).
    struct EncryptDigests {
        var plaintextSHA256: String
        var ciphertextSHA256: String
        var ciphertextMD5Base64: String
    }

    func process(_ record: AssetRecord,
                 forceUpload: Bool,
                 bytesPerSecond: Double,
                 onMeta: ((String, Int64) -> Void)? = nil,
                 onPhase: ((Phase) -> Void)? = nil,
                 onRetry: ((Int, Swift.Error) -> Void)? = nil,
                 progress: @escaping (Double) -> Void) async throws -> Result {
        do {
            return try await exportAndStore(record, forceUpload: forceUpload,
                                            bytesPerSecond: bytesPerSecond, onMeta: onMeta,
                                            onPhase: onPhase, onRetry: onRetry, progress: progress)
        } catch {
            throw DiskSpace.clarify(error)
        }
    }

    private func exportAndStore(_ record: AssetRecord,
                                forceUpload: Bool,
                                bytesPerSecond: Double,
                                onMeta: ((String, Int64) -> Void)?,
                                onPhase: ((Phase) -> Void)?,
                                onRetry: ((Int, Swift.Error) -> Void)?,
                                progress: @escaping (Double) -> Void) async throws -> Result {
        let token = UUID().uuidString
        let originalURL = work.plaintext.appendingPathComponent("\(token).orig")
        defer { try? FileManager.default.removeItem(at: originalURL) }

        // 1. Export the untouched original (learns the real filename/size,
        //    deferred from scan time). A "#live"-suffixed record means this
        //    row is a Live Photo's paired motion clip.
        onPhase?(.exporting)
        let exported: PhotoLibrary.Exported
        if AssetRecord.isLiveMotion(record.localIdentifier) {
            exported = try await photos.exportLiveMotion(
                localIdentifier: AssetRecord.baseIdentifier(record.localIdentifier), to: originalURL,
                allowHidden: allowHidden)
        } else {
            exported = try await photos.exportOriginal(
                localIdentifier: record.localIdentifier, to: originalURL,
                allowHidden: allowHidden)
        }
        // PhotoKit writes the export for us; immediately tighten its on-disk
        // protection before hashing or doing any other work with it.
        try WorkFolders.protect(originalURL, WorkFolders.plaintextProtection)
        onMeta?(exported.filename, exported.byteSize)
        // Conservative age overhead estimate: one 16-byte authentication tag
        // per STREAM chunk, a payload nonce, and the bounded recipient/header
        // area. Fail before spending time encrypting an unsupported upload.
        let chunks = max(Int64(1),
                         (exported.byteSize + Int64(Age.chunkSize) - 1) / Int64(Age.chunkSize))
        let estimatedCiphertext = exported.byteSize + chunks * 16 + 65_552
        if estimatedCiphertext > client.limits.maximumObject {
            throw S3Error.objectTooLarge(estimatedCiphertext, limit: client.limits.maximumObject)
        }

        // 2. Hash, dedup, encrypt and upload.
        let stored = try await blobs.store(
            plaintextURL: originalURL, record: record, forceUpload: forceUpload,
            bytesPerSecond: bytesPerSecond, onPhase: onPhase, onRetry: onRetry,
            progress: progress)
        return Result(uuid: stored.uuid, encryptedBytes: stored.encryptedBytes,
                      originalBytes: exported.byteSize,
                      filename: exported.filename,
                      plaintextHash: stored.plaintextHash,
                      ciphertextHash: stored.ciphertextHash ?? stored.recordedCiphertextHash ?? "",
                      alreadyPresent: stored.alreadyPresent,
                      replacedUUID: stored.replacedUUID,
                      isHidden: exported.isHidden,
                      contentChecked: stored.ciphertextHash != nil)
    }

    /// Stream `source` through the age encryptor into `destination`.
    @discardableResult
    static func encryptFile(at source: URL, to destination: URL,
                            recipients: [Age.Recipient]) throws -> EncryptDigests {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        // Unlike createFile, this says why it failed (a full disk, say).
        try Data().write(to: destination)
        try WorkFolders.protect(destination, WorkFolders.encryptedProtection)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var plainSHA = SHA256()
        var cipherSHA = SHA256()
        var md5 = Insecure.MD5()
        let encryptor = try Age.Encryptor(recipients: recipients)
        while true {
            // autoreleasepool is essential: FileHandle.read returns autoreleased
            // buffers that otherwise pile up for the whole file — on a multi-GB
            // video that ballooned resident memory until iOS jetsam-killed us.
            let done = try autoreleasepool { () -> Bool in
                let chunk = try input.read(upToCount: Age.chunkSize) ?? Data()
                if chunk.isEmpty { return true }
                plainSHA.update(data: chunk)
                let out = try encryptor.update(chunk)
                if !out.isEmpty {
                    try output.write(contentsOf: out)
                    cipherSHA.update(data: out)
                    md5.update(data: out)
                }
                return false
            }
            if done { break }
        }
        let tail = try encryptor.finalize()
        if !tail.isEmpty {
            try output.write(contentsOf: tail)
            cipherSHA.update(data: tail)
            md5.update(data: tail)
        }
        return EncryptDigests(
            plaintextSHA256: plainSHA.finalize().map { String(format: "%02x", $0) }.joined(),
            ciphertextSHA256: cipherSHA.finalize().map { String(format: "%02x", $0) }.joined(),
            ciphertextMD5Base64: Data(md5.finalize()).base64EncodedString())
    }
}

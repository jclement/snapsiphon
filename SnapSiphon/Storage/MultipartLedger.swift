import Foundation

/// A multipart upload that storage may still be holding parts for.
struct MultipartRecord: Hashable {
    /// Uploads remembered of each kind: those that may have sent Complete, and
    /// those that never did. Servers may expire old ones themselves.
    static let maximumKept = 200
    /// After this many refused aborts, the credential clearly can't abort.
    static let maximumRefusals = 5

    /// `S3Config.destinationID`. An abort is only ever sent there.
    let destination: String
    let key: String
    let uploadID: String
}

/// Remembers multipart uploads until they're known to be finished or aborted,
/// so a pause, lost connection or killed app can't strand their parts.
///
/// Each one also has a mark saying whether Complete may have been sent. Only
/// an upload that never sent it is certain not to create an object. The mark
/// isn't part of `MultipartRecord`, because a copy could be out of date and
/// `ActiveUploads` compares whole records.
protocol MultipartLedger: AnyObject {
    /// Save a new upload that hasn't sent Complete. If the server has reused
    /// an ID that's still on record, its mark is kept.
    func recordUpload(_ upload: MultipartRecord) throws
    /// Must be saved before the first Complete is sent. Never undone.
    func markMayComplete(_ upload: MultipartRecord) throws
    /// Reads the saved mark. False if it's missing or can't be read.
    func neverSentComplete(_ upload: MultipartRecord) -> Bool
    func recordedUploads(destination: String, key: String?) -> [MultipartRecord]
    func forgetUpload(_ upload: MultipartRecord)
    func noteAbortRefused(_ upload: MultipartRecord)
}

extension BackupIndex: MultipartLedger {}

/// Uploads this process is working on, which cleanup must leave alone.
enum ActiveUploads {
    private static let lock = NSLock()
    private static var uploads = Set<MultipartRecord>()

    static func begin(_ upload: MultipartRecord) { lock.withLock { _ = uploads.insert(upload) } }
    static func end(_ upload: MultipartRecord) { lock.withLock { _ = uploads.remove(upload) } }
    static func contains(_ upload: MultipartRecord) -> Bool { lock.withLock { uploads.contains(upload) } }
}

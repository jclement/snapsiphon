import Foundation

/// A multipart upload that storage may still be holding parts for.
struct MultipartRecord: Hashable {
    /// Uploads remembered at once. Servers expire old ones themselves.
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
protocol MultipartLedger: AnyObject {
    func recordUpload(_ upload: MultipartRecord) throws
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

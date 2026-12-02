import CryptoKit
import Foundation

/// Size rules for uploads. Injectable so tests can exercise multipart with
/// tiny files.
struct UploadLimits {
    /// Larger files use multipart. This and the part size stay under 100 MB,
    /// the most Cloudflare's Free and Pro plans accept in one request, so
    /// servers behind its proxy or a tunnel work. A dropped connection also
    /// costs one part rather than the whole file.
    var multipartThreshold: Int64 = 64 << 20
    var partSize: Int64 = 64 << 20
    /// S3 rules: at most 10,000 parts, and 5 TB per object.
    var maximumParts: Int64 = 10_000
    var maximumObject: Int64 = 5 << 40
    /// The most S3 accepts in one PUT.
    var maximumSinglePut: Int64 = 5_000_000_000

    /// Whether a file this size, once encrypted, is sent with multipart.
    /// `uploadObject` and the check after a skipped abort must agree on this.
    func usesMultipart(forFileSize size: Int64) -> Bool { size > multipartThreshold }

    /// Whether every file that fits in one PUT is sent that way, as with the
    /// setting Upload large files in one piece.
    var sendsLargeFilesInOnePiece: Bool { multipartThreshold >= maximumSinglePut }

    /// Part size for a file: the usual one, grown in whole MiB when the file
    /// wouldn't otherwise fit. Every part but the last is this size, which
    /// Cloudflare R2 requires.
    func partSize(forFileSize size: Int64) -> Int64 {
        let smallest = (size + maximumParts - 1) / maximumParts
        guard smallest > partSize else { return partSize }
        let mebibyte: Int64 = 1 << 20
        return (smallest + mebibyte - 1) / mebibyte * mebibyte
    }
}

/// Completing a multipart upload failed in a way that doesn't say whether the
/// object was stored. The caller must look at the key before treating this as
/// a failure. The upload stays on record until it's known to be finished or
/// aborted.
struct UnconfirmedUpload: Error, LocalizedError {
    let upload: MultipartRecord
    let cause: Error

    var errorDescription: String? { cause.localizedDescription }
}

/// An earlier multipart upload of this file couldn't be confirmed as
/// cancelled, so the file wasn't sent. `cause` is the abort's own error.
/// `isTransient`, `mayMeanOccupied` and the engine's checks look through to
/// it, so retries, the circuit breaker and pausing treat this exactly as they
/// would the cause. Only the text the user sees is different.
struct UnsettledEarlierUpload: Error, LocalizedError {
    let cause: Error
    /// Whether turning on Upload large files in one piece could let the file
    /// through. True only when it would otherwise use multipart, with the
    /// setting off.
    var onePieceMayHelp = false

    var errorDescription: String? {
        let hint = onePieceMayHelp
            ? " Turning on Upload large files in one piece (Settings → Speed & concurrency) may help if the file is at most 5 GB."
            : ""
        return "An earlier upload of this file couldn't be confirmed as cancelled.\(hint) Details: \(cause.localizedDescription)"
    }

    /// `error`'s cause if it's one of these, otherwise `error` itself.
    static func cause(of error: Error) -> Error { (error as? Self)?.cause ?? error }
}

/// Storage answered 403 to starting a multipart upload, then the single PUT
/// failed too. `cause` is the PUT's error, and is the one to report. The 403
/// could still mean the key is taken, even if `cause` couldn't (a proxy's size
/// limit, for example), so the caller must look at the key.
struct RefusedUpload: Error, LocalizedError {
    let cause: Error

    var errorDescription: String? { cause.localizedDescription }
}

/// Whole-file progress that never goes backwards, though a retried part (or a
/// retried whole-file PUT) starts again from zero. Steps are coalesced to keep
/// the main actor free, but capped in bytes so a huge file still moves
/// smoothly.
final class UploadProgress: @unchecked Sendable {
    private static let largestStep = 0.01
    private static let largestStepBytes = 8.0 * 1_048_576

    private let total: Int64
    private let step: Double
    private let report: (Double) -> Void
    private let lock = NSLock()
    private var highest = 0.0

    init(total: Int64, report: @escaping (Double) -> Void) {
        self.total = max(total, 1)
        self.step = min(Self.largestStep, Self.largestStepBytes / Double(self.total))
        self.report = report
    }

    func sent(_ bytes: Int64) {
        let fraction = min(1, Double(bytes) / Double(total))
        // Reported under the lock so that callbacks can't arrive out of order.
        lock.withLock {
            guard fraction > highest, fraction - highest >= step || fraction == 1 else { return }
            highest = fraction
            report(fraction)
        }
    }
}

extension S3Client {
    /// How long storage may take to assemble the parts. Some servers (nanos3)
    /// copy the whole object before they answer.
    private static let completeTimeout: TimeInterval = 600
    /// Aborting only tidies up, so it isn't worth waiting on for long, unless
    /// a file can't be sent until it's done (see `settleEarlierUploads`).
    private static let abortTimeout: TimeInterval = 15

    /// Upload a file of any supported size, retrying transient failures:
    /// multipart above the threshold, otherwise (or where the provider has no
    /// multipart, or won't start one) a single PUT. Throws `UnconfirmedUpload`
    /// when a multipart upload may have been stored despite the error, and
    /// `RefusedUpload` when both ways were tried and the key may be taken.
    func uploadObject(fileURL: URL, key: String, contentType: String, contentMD5: String,
                      bytesPerSecond: Double = 0,
                      onRetry: ((Int, Error) -> Void)? = nil,
                      progress: @escaping (Double) -> Void = { _ in }) async throws {
        let size = try Self.fileSize(of: fileURL)
        guard size <= limits.maximumObject else {
            throw S3Error.objectTooLarge(size, limit: limits.maximumObject)
        }
        let tracker = UploadProgress(total: size, report: progress)
        var startRefusal: Error?

        if limits.usesMultipart(forFileSize: size) {
            do {
                return try await uploadInParts(fileURL: fileURL, size: size, key: key,
                                               contentType: contentType,
                                               bytesPerSecond: bytesPerSecond,
                                               onRetry: onRetry, progress: tracker)
            } catch is MultipartUnsupported {
                guard size <= limits.maximumSinglePut else {
                    throw S3Error.multipartUnsupported(size, limit: limits.maximumSinglePut)
                }
            } catch let error as StartRefused {
                guard size <= limits.maximumSinglePut else { throw error.refusal }
                try Task.checkCancellation()
                startRefusal = error.refusal
            }
        }
        do {
            try await Self.withRetries(onRetry: onRetry) {
                try await putObject(fileURL: fileURL, key: key, contentType: contentType,
                                    contentMD5: contentMD5, bytesPerSecond: bytesPerSecond,
                                    progress: { tracker.sent(Int64($0 * Double(size))) })
            }
        } catch {
            guard let startRefusal, Self.mayMeanOccupied(startRefusal) else { throw error }
            throw RefusedUpload(cause: error)
        }
    }

    // MARK: Cleaning up

    // Aborting is safe once this process has no request in flight for the
    // upload and hasn't recorded anything as stored because of it. An abort
    // names an upload, not an object. If storage finishes an earlier Complete
    // first, the object exists and the next run finds it. If the abort is
    // first, there's no object, and nothing has said there is. The reply can't
    // show which happened (NoSuchUpload can mean either), so always look at
    // the key afterwards.

    /// Discard an upload's parts without waiting. It runs in its own task, so
    /// it still happens if the caller was cancelled. If it fails, the upload
    /// stays on record for the next run.
    func abandonUpload(_ upload: MultipartRecord) {
        Task.detached { [self] in await abort(upload, timeout: Self.abortTimeout) }
    }

    /// Make sure no earlier upload to `key` can still complete. Otherwise the
    /// file could be sent again while storage is still finishing it. Throws
    /// `UnsettledEarlierUpload` if that can't be confirmed. If aborting isn't
    /// allowed, there's nothing more to wait for.
    ///
    /// An upload that never sent Complete can't create an object, so failing
    /// to abort it doesn't throw. Its error is returned instead, and then the
    /// file may only be sent with a single PUT (see `requireSinglePut`).
    /// Another multipart upload could leave more parts behind on every try.
    ///
    /// Its abort gets the short timeout only when large files are sent in one
    /// piece, as only then can the file still go up if the abort fails. With
    /// the setting off, a failed abort fails the file, so it gets as long as
    /// any other: a slow server that would have finished costs a whole run.
    ///
    /// Pass the returned error back in for each name tried for the same file.
    /// It's kept, and other uploads that never sent Complete aren't waited on.
    func settleEarlierUploads(to key: String, unsettled previous: Error? = nil) async throws -> Error? {
        let earlier = ledger?.recordedUploads(destination: config.destinationID, key: key) ?? []
        var unsettled = previous
        var skipped: [MultipartRecord] = []
        for upload in earlier where !ActiveUploads.contains(upload) {
            let looksHarmless = ledger?.neverSentComplete(upload) ?? false
            if looksHarmless && unsettled != nil {
                skipped.append(upload)
                continue
            }
            let isShort = looksHarmless && limits.sendsLargeFilesInOnePiece
            let timeout = isShort ? Self.abortTimeout : Self.completeTimeout
            guard case .unknown(let error) = await abort(upload, timeout: timeout) else { continue }
            // A cancelled abort also has an unknown result. It stays as it is,
            // so it's seen as a pause.
            if (error as? URLError)?.code == .cancelled { throw error }
            guard looksHarmless else { throw UnsettledEarlierUpload(cause: error) }
            try Task.checkCancellation()
            unsettled = error
            skipped.append(upload)
        }
        guard let unsettled else { return nil }
        try Task.checkCancellation()
        // Checked only now, because any of them could have sent Complete during
        // the waits above. An upload is active from before it's recorded until
        // after Complete, and is marked in between. Once it's not active, its
        // mark is final, so this order matters.
        for upload in skipped {
            guard !ActiveUploads.contains(upload), ledger?.neverSentComplete(upload) == true else {
                throw UnsettledEarlierUpload(cause: unsettled)
            }
        }
        return unsettled
    }

    /// Throws `UnsettledEarlierUpload` around `unsettled`, the error from
    /// `settleEarlierUploads`, if this file would use multipart. Don't treat
    /// it as a failed upload. Nothing was sent, and an abort's 409 or 412
    /// doesn't mean the key is taken.
    func requireSinglePut(of fileURL: URL, after unsettled: Error?) throws {
        guard let unsettled,
              limits.usesMultipart(forFileSize: try Self.fileSize(of: fileURL)) else { return }
        try Task.checkCancellation()
        throw UnsettledEarlierUpload(cause: unsettled, onePieceMayHelp: !limits.sendsLargeFilesInOnePiece)
    }

    /// Discard whatever earlier runs left at this destination. Stops at the
    /// first failed connection and leaves the rest for next time.
    func cleanUpEarlierUploads() async {
        let earlier = ledger?.recordedUploads(destination: config.destinationID, key: nil) ?? []
        for upload in earlier where !ActiveUploads.contains(upload) {
            if case .unknown = await abort(upload, timeout: Self.abortTimeout) { return }
        }
    }

    private enum AbortOutcome {
        /// Aborted now, or already gone. Either way, it can't complete later.
        case gone
        case refused
        case unknown(Error)
    }

    @discardableResult
    private func abort(_ upload: MultipartRecord, timeout: TimeInterval) async -> AbortOutcome {
        do {
            guard upload.destination == config.destinationID else { throw S3Error.badConfig }
            var request = try signedRequest("DELETE", key: upload.key,
                                            query: [("uploadId", upload.uploadID)])
            request.timeoutInterval = timeout
            let (data, response) = try await session.data(for: request)
            do {
                try Self.validate(response: response, data: data)
            } catch S3Error.http(404, _) {
                // NoSuchUpload: already aborted, completed or expired.
            }
            ledger?.forgetUpload(upload)
            return .gone
        } catch S3Error.http(let code, _) where [400, 401, 403, 405, 501].contains(code) {
            ledger?.noteAbortRefused(upload)
            return .refused
        } catch {
            return .unknown(error)
        }
    }

    // MARK: Multipart steps

    private struct MultipartUnsupported: Error {}

    /// Storage refused to start the upload, but might accept a single PUT.
    /// Only thrown when there's no upload ID and every reply was clear.
    private struct StartRefused: Error {
        let refusal: Error
    }

    private struct CompletedPart {
        let number: Int
        /// Exactly as the server sent it, quotes included.
        let etag: String
    }

    private func uploadInParts(fileURL: URL, size: Int64, key: String, contentType: String,
                               bytesPerSecond: Double,
                               onRetry: ((Int, Error) -> Void)?,
                               progress: UploadProgress) async throws {
        var hadUnclearResult = false
        let uploadID: String
        do {
            uploadID = try await Self.withRetries(onRetry: { attempt, error in
                hadUnclearResult = true
                onRetry?(attempt, error)
            }) {
                try await initiateUpload(key: key, contentType: contentType)
            }
        } catch let error as StartRefused where hadUnclearResult {
            throw error.refusal
        }
        let upload = MultipartRecord(destination: config.destinationID, key: key, uploadID: uploadID)
        // Marked active before it's recorded, so cleanup can't see it first.
        ActiveUploads.begin(upload)
        defer { ActiveUploads.end(upload) }
        let parts: [CompletedPart]
        do {
            try ledger?.recordUpload(upload)
            parts = try await uploadParts(fileURL: fileURL, size: size, key: key, uploadID: uploadID,
                                          bytesPerSecond: bytesPerSecond,
                                          onRetry: onRetry, progress: progress)
            try Task.checkCancellation()
            // Later runs rely on this being saved, durably, before Complete is
            // sent (see `markMayComplete`).
            try ledger?.markMayComplete(upload)
        } catch {
            // Completion hasn't been asked for, so nothing can have been stored.
            abandonUpload(upload)
            throw error
        }
        do {
            try await Self.withRetries(onRetry: onRetry) {
                try await completeUpload(key: key, uploadID: uploadID, parts: parts)
            }
        } catch {
            throw UnconfirmedUpload(upload: upload, cause: error)
        }
        ledger?.forgetUpload(upload)
    }

    private func uploadParts(fileURL: URL, size: Int64, key: String, uploadID: String,
                             bytesPerSecond: Double,
                             onRetry: ((Int, Error) -> Void)?,
                             progress: UploadProgress) async throws -> [CompletedPart] {
        let partSize = limits.partSize(forFileSize: size)
        // One limiter for the whole file, so a new part can't start a burst.
        let limiter = SyncTokenBucket(bytesPerSecond: bytesPerSecond)
        var parts: [CompletedPart] = []
        for offset in stride(from: Int64(0), to: size, by: Int64.Stride(partSize)) {
            try Task.checkCancellation()
            let slice = FileSlice(url: fileURL, offset: offset, length: min(partSize, size - offset))
            let number = parts.count + 1
            let md5 = try slice.md5Base64()
            let etag = try await Self.withRetries(onRetry: onRetry) {
                try await uploadPart(slice, number: number, md5: md5, key: key, uploadID: uploadID,
                                     limiter: limiter, progress: { progress.sent(offset + $0) })
            }
            parts.append(CompletedPart(number: number, etag: etag))
            progress.sent(offset + slice.length)
        }
        return parts
    }

    private func initiateUpload(key: String, contentType: String) async throws -> String {
        let request = try signedRequest("POST", key: key, query: [("uploads", "")],
                                        headers: ["content-type": contentType])
        let (data, response) = try await session.data(for: request)
        do {
            try Self.validate(response: response, data: data)
        } catch S3Error.http(let code, let body) where Self.rejectsMultipart(code: code, body: body) {
            throw MultipartUnsupported()
        } catch let error as S3Error where Self.mayAllowSinglePut(error) {
            throw StartRefused(refusal: error)
        }
        guard let reply = XMLReply(data), let id = reply["UploadId"], !id.isEmpty else {
            throw S3Error.malformedResponse("starting a multipart upload returned no UploadId")
        }
        return id
    }

    private func uploadPart(_ slice: FileSlice, number: Int, md5: String, key: String,
                            uploadID: String, limiter: SyncTokenBucket,
                            progress: @escaping (Int64) -> Void) async throws -> String {
        var request = try signedRequest(
            "PUT", key: key, query: [("partNumber", String(number)), ("uploadId", uploadID)],
            headers: ["content-length": String(slice.length), "content-md5": md5])
        // Streamed from the file, so memory stays flat whatever the part size.
        let delegate = UploadProgressDelegate(
            expectedBytes: slice.length,
            progress: { progress(Int64($0 * Double(slice.length))) },
            makeBodyStream: { try ThrottledBodyStream(slice: slice, limiter: limiter) })
        request.httpBodyStream = try delegate.mintBodyStream()
        defer { delegate.cancelBodyStreams() }
        let (data, response) = try await session.data(for: request, delegate: delegate)
        try Self.validate(response: response, data: data)
        guard let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
              !etag.isEmpty else {
            throw S3Error.malformedResponse("part \(number) was stored without an ETag")
        }
        return etag
    }

    /// Only a CompleteMultipartUploadResult document counts as success. AWS
    /// can send its 200 before it has finished, then report a failure in the
    /// body.
    private func completeUpload(key: String, uploadID: String, parts: [CompletedPart]) async throws {
        let list = parts.map {
            "<Part><PartNumber>\($0.number)</PartNumber><ETag>\(Self.xmlEscaped($0.etag))</ETag></Part>"
        }.joined()
        let body = Data("<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(list)</CompleteMultipartUpload>".utf8)
        var request = try signedRequest("POST", key: key, query: [("uploadId", uploadID)],
                                        headers: ["content-type": "application/xml"])
        request.httpBody = body
        request.timeoutInterval = Self.completeTimeout
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)

        let reply = XMLReply(data)
        switch reply?.root {
        case "CompleteMultipartUploadResult":
            return
        case "Error":
            throw S3Error.http(Self.status(forErrorCode: reply?["Code"] ?? ""),
                               String(decoding: data, as: UTF8.self)
                                   .trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            throw S3Error.malformedResponse("completing a multipart upload returned no result")
        }
    }

    // MARK: Helpers

    private func signedRequest(_ method: String, key: String, query: [(String, String)],
                               headers: [String: String] = [:]) throws -> URLRequest {
        guard var components = URLComponents(url: try objectURL(key: key),
                                             resolvingAgainstBaseURL: false) else {
            throw S3Error.badConfig
        }
        // Encoded exactly as SigV4 does. Upload IDs can contain "+" and "/".
        components.percentEncodedQuery = query
            .map { "\(SigV4.uriEncode($0.0, encodeSlash: true))=\(SigV4.uriEncode($0.1, encodeSlash: true))" }
            .joined(separator: "&")
        guard let url = components.url else { throw S3Error.badConfig }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in signer.sign(method: method, url: url, headers: headers, now: Date()).headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// A provider saying it has no multipart, as opposed to refusing this one.
    private static func rejectsMultipart(code: Int, body: String) -> Bool {
        code == 501 || code == 405 || (code == 400 && body.contains("NotImplemented"))
    }

    /// Whether a single PUT might work after storage refused to start a
    /// multipart upload. Some gateways and policies allow PUT but not POST.
    /// They answer 403, or 404 if they don't route POST. Their replies vary
    /// and may not be XML, so this only rules out errors that would stop a PUT
    /// too. SignatureDoesNotMatch isn't one, as a proxy that rewrites
    /// "?uploads=" causes it without affecting a PUT.
    private static func mayAllowSinglePut(_ error: S3Error) -> Bool {
        guard case .http(let code, let body) = error, code == 403 || code == 404 else { return false }
        guard let reply = XMLReply(Data(body.utf8)), reply.root == "Error" else { return true }
        return !errorsThatAlsoStopAPut.contains(reply["Code"] ?? "")
    }

    private static let errorsThatAlsoStopAPut: Set<String> = [
        "ObjectImmutable", "QuotaExceeded", "NoSuchBucket",
        "InvalidAccessKeyId", "ExpiredToken", "InvalidToken", "RequestTimeTooSkewed",
        "AccountProblem", "AllAccessDisabled",
    ]

    /// The status an error inside a 200 response should have had. S3 says to
    /// treat an unrecognised one as a server error, which is retried.
    private static func status(forErrorCode code: String) -> Int {
        switch code {
        case "AccessDenied", "ObjectImmutable", "QuotaExceeded": return 403
        case "NoSuchUpload", "NoSuchBucket": return 404
        case "PreconditionFailed": return 412
        case "ConditionalRequestConflict", "OperationAborted": return 409
        case "EntityTooSmall", "InvalidPart", "InvalidPartOrder", "MalformedXML": return 400
        case "SlowDown", "ServiceUnavailable": return 503
        default: return 500
        }
    }

    private static func xmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// Part of a file, read in small blocks so it's never all in memory.
struct FileSlice {
    private static let readSize = 1 << 20

    let url: URL
    let offset: Int64
    let length: Int64

    func md5Base64() throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var md5 = Insecure.MD5()
        var remaining = length
        while remaining > 0 {
            // FileHandle's buffers are autoreleased and would otherwise pile
            // up for the whole part.
            remaining -= try autoreleasepool {
                let block = try handle.read(upToCount: Int(min(remaining, Int64(Self.readSize)))) ?? Data()
                // The file is shorter than when its size was read.
                guard !block.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                md5.update(data: block)
                return Int64(block.count)
            }
        }
        return Data(md5.finalize()).base64EncodedString()
    }
}

/// The root element of a small XML reply, and the text of its direct children.
/// Names are the same with or without a namespace prefix, but a prefixed child
/// only counts if it's in the root's namespace. Otherwise an extension's
/// <x:UploadId> could replace the real one.
private final class XMLReply: NSObject, XMLParserDelegate {
    private(set) var root = ""
    private var rootNamespace = ""
    private var depth = 0
    private var values: [String: String] = [:]
    private var text = ""

    /// nil unless the document is complete and well formed.
    init?(_ data: Data) {
        super.init()
        // S3 may pad a slow reply with whitespace to keep the connection
        // open, which isn't allowed before an XML declaration.
        let parser = XMLParser(data: Data(data.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }))
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        guard parser.parse() else { return nil }
    }

    subscript(_ name: String) -> String? { values[name] }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        if depth == 0 {
            root = elementName
            rootNamespace = namespaceURI ?? ""
        }
        depth += 1
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let isPrefixed = qName?.contains(":") ?? false
        // An undeclared prefix has no namespace, so it must not match a root
        // that has none either.
        let isRootsOwn = !rootNamespace.isEmpty && namespaceURI == rootNamespace
        if depth == 2, !isPrefixed || isRootsOwn {
            values[elementName] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        depth -= 1
        text = ""
    }
}

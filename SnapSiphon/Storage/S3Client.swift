import Foundation
import CryptoKit

/// Connection settings for an S3-compatible bucket. Secrets live in the
/// Keychain (see `S3CredentialStore`); this struct carries the non-secret parts
/// plus, transiently, the loaded credentials while a client is alive.
struct S3Config: Codable, Equatable {
    /// Legacy provider presets — retained only so previously-stored configs
    /// still decode. The UI is now provider-agnostic; the one real behavioural
    /// difference (path-style addressing) is an explicit setting.
    enum Provider: String, Codable, CaseIterable, Identifiable {
        case backblazeB2
        case cloudflareR2
        case custom

        var id: String { rawValue }
        var usesPathStyle: Bool { self == .cloudflareR2 || self == .custom }
    }

    var provider: Provider = .custom
    /// Host only, e.g. `s3.us-west-004.backblazeb2.com` or
    /// `<accountid>.r2.cloudflarestorage.com`.
    var endpoint: String = ""
    var region: String = ""
    var bucket: String = ""
    var prefix: String = "SnapSiphon"
    /// Path-style addressing (https://endpoint/bucket/key) vs virtual-hosted
    /// (https://bucket.endpoint/key). Optional so configs saved before this
    /// field existed still decode; falls back to the legacy provider's rule.
    var pathStyle: Bool? = nil

    var usesPathStyle: Bool { pathStyle ?? provider.usesPathStyle }

    var isComplete: Bool {
        !endpoint.isEmpty && !bucket.isEmpty && !region.isEmpty
    }

    /// Identifies this bucket and folder in local records, without storing
    /// the address itself.
    var destinationID: String {
        let folder = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return SigV4.hexSHA256(Data([endpoint.lowercased(), bucket, folder].joined(separator: "\n").utf8))
    }

    /// Reduce a pasted endpoint to the bare host `endpoint` expects. Dashboards
    /// hand out `https://<id>.r2.cloudflarestorage.com/` and users paste it
    /// verbatim; left as-is it produces `https://https://…//bucket/key` and a
    /// baffling connection failure. The scheme is dropped rather than kept
    /// because the client only ever speaks HTTPS.
    static func normalizedEndpoint(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["https://", "http://"] where host.lowercased().hasPrefix(scheme) {
            host.removeFirst(scheme.count)
        }
        while host.hasSuffix("/") { host.removeLast() }
        return host
    }
}

/// Loaded credentials paired with config, ready to sign requests.
struct S3Credentials {
    var accessKeyID: String
    var secretAccessKey: String
    /// Optional AWS STS/session token. Long-lived B2/R2/AWS keys leave this nil.
    var sessionToken: String? = nil
}

enum S3Error: Error, LocalizedError {
    case badConfig
    case http(Int, String)
    case network(String)
    case malformedResponse(String)
    case objectTooLarge(Int64, limit: Int64)
    /// Too big for one PUT, and the provider has no multipart uploads.
    case multipartUnsupported(Int64, limit: Int64)
    /// A create-once key already holds different content, with this sha256.
    case occupied(String, contentHash: String)

    var errorDescription: String? {
        switch self {
        case .badConfig: return "The storage configuration is incomplete."
        case .http(let code, let body):
            return "Storage returned HTTP \(code).\(body.isEmpty ? "" : " \(body.prefix(300))")"
        case .network(let m): return "Network error: \(m)"
        case .malformedResponse(let m): return "Storage returned an invalid S3 response: \(m)"
        case .objectTooLarge(let bytes, let limit):
            return "This file needs a \(Self.size(bytes)) upload, above the \(Self.size(limit)) limit for S3 storage."
        case .multipartUnsupported(let bytes, let limit):
            return "This file needs a \(Self.size(bytes)) upload. This storage provider doesn't support multipart uploads, so it can't accept files over \(Self.size(limit)). Use a provider that supports multipart uploads."
        case .occupied(let key, _): return "Storage already holds different content at \(key)."
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// A thin async S3 client: signs with SigV4 and uploads via `URLSession`.
/// Kept deliberately small — just the verbs SnapSiphon needs (PUT, HEAD, GET,
/// list, and multipart in MultipartUpload.swift) so there is no opaque SDK between the user's photos and their bucket.
final class S3Client {
    let config: S3Config
    let limits: UploadLimits
    /// Where multipart uploads are recorded until they're settled.
    let ledger: MultipartLedger?
    let signer: SigV4
    let session: URLSession

    /// Can't reach the network in demo mode, whichever screen asks.
    static var defaultSession: URLSession {
        guard DemoMode.isActive else { return .shared }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DemoMode.OfflineProtocol.self]
        return URLSession(configuration: configuration)
    }

    init(config: S3Config, credentials: S3Credentials, session: URLSession = S3Client.defaultSession,
         limits: UploadLimits = UploadLimits(), ledger: MultipartLedger? = nil) {
        self.config = config
        self.ledger = ledger
        self.limits = limits
        self.signer = SigV4(accessKeyID: credentials.accessKeyID,
                            secretAccessKey: credentials.secretAccessKey,
                            region: config.region,
                            sessionToken: credentials.sessionToken)
        self.session = session
    }

    /// Full object key including the configured prefix.
    func fullKey(for name: String) -> String {
        let p = config.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return p.isEmpty ? name : "\(p)/\(name)"
    }

    func objectURL(key: String) throws -> URL {
        let encodedKey = key.split(separator: "/", omittingEmptySubsequences: false)
            .map { SigV4.uriEncode(String($0), encodeSlash: true) }
            .joined(separator: "/")
        let urlString: String
        if config.usesPathStyle {
            urlString = "https://\(config.endpoint)/\(config.bucket)/\(encodedKey)"
        } else {
            urlString = "https://\(config.bucket).\(config.endpoint)/\(encodedKey)"
        }
        guard let url = URL(string: urlString) else { throw S3Error.badConfig }
        return url
    }

    private func bucketURLComponents() throws -> URLComponents {
        let raw = config.usesPathStyle
            ? "https://\(config.endpoint)/\(config.bucket)"
            : "https://\(config.bucket).\(config.endpoint)"
        guard let components = URLComponents(string: raw) else { throw S3Error.badConfig }
        return components
    }

    // MARK: PUT (upload from a file on disk)

    /// Upload the file at `fileURL` to `key`. Progress is reported 0…1.
    /// When `bytesPerSecond > 0` the body is fed through a throttled bound stream
    /// so real on-the-wire throughput is capped; otherwise the fast file path is
    /// used and `URLSession` sends as fast as the link allows.
    func putObject(fileURL: URL, key: String, contentType: String,
                   contentMD5: String? = nil,
                   bytesPerSecond: Double = 0,
                   ifNoneMatch: Bool = false,
                   now: Date = Date(),
                   progress: ((Double) -> Void)? = nil) async throws {
        let url = try objectURL(key: key)
        let size = try Self.fileSize(of: fileURL)
        guard size <= limits.maximumSinglePut else {
            throw S3Error.objectTooLarge(size, limit: limits.maximumSinglePut)
        }

        var headers = ["content-type": contentType, "content-length": String(size)]
        // Object-Lock buckets (and integrity-checking in general) require Content-MD5.
        if let contentMD5 { headers["content-md5"] = contentMD5 }
        // Conditional create (AWS/R2 honor it; others ignore it harmlessly):
        // fails 412 if the key already exists, making create-once atomic.
        if ifNoneMatch { headers["if-none-match"] = "*" }
        let signed = signer.sign(method: "PUT", url: url, headers: headers, now: now)

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let limiter = SyncTokenBucket(bytesPerSecond: bytesPerSecond)
        let delegate = UploadProgressDelegate(expectedBytes: size, progress: progress) {
            try ThrottledBodyStream(slice: FileSlice(url: fileURL, offset: 0, length: size),
                                    limiter: limiter)
        }

        if bytesPerSecond > 0 {
            // Throttled path: stream the body ourselves at a limited rate. The
            // delegate owns the producer(s) so it can mint a replacement when
            // CFNetwork has to re-send the body (see `needNewBodyStream`).
            request.httpBodyStream = try delegate.mintBodyStream()
            defer { delegate.cancelBodyStreams() }   // reap producer threads win or lose
            let (data, response) = try await session.data(for: request, delegate: delegate)
            try Self.validate(response: response, data: data)
        } else {
            let (data, response) = try await session.upload(for: request, fromFile: fileURL, delegate: delegate)
            try Self.validate(response: response, data: data)
        }
    }

    /// Create a write-once object, treating it as written if the bucket
    /// already holds exactly these bytes: a PUT can land and lose its
    /// response, after which append-only storage refuses the retry. Different
    /// bytes behind a refusal throw `.occupied`; every other failure rethrows.
    func createObject(fileURL: URL, key: String, contentType: String, contentMD5: String,
                      ifNoneMatch: Bool, tempDir: URL) async throws {
        do {
            try await Self.withRetries {
                try await putObject(fileURL: fileURL, key: key, contentType: contentType,
                                    contentMD5: contentMD5, ifNoneMatch: ifNoneMatch)
            }
        } catch {
            let refused = Self.mayMeanOccupied(error)
            guard refused || Self.isTransient(error) else { throw error }
            let existingURL = tempDir.appendingPathComponent("existing-\(UUID().uuidString).age")
            defer { try? FileManager.default.removeItem(at: existingURL) }
            // Absent or unreadable: the original failure is the real one.
            guard (try? await getObject(key: key, to: existingURL)) != nil else { throw error }
            let existingHash = try Repo.sha256Hex(fileAt: existingURL)
            if try existingHash == Repo.sha256Hex(fileAt: fileURL) { return }
            throw refused ? S3Error.occupied(key, contentHash: existingHash) : error
        }
    }

    // MARK: DELETE (version-aware, for freeing bytes on versioned/locked buckets)

    struct ObjectVersion { let versionId: String; let isDeleteMarker: Bool }

    /// List all versions and delete-markers for a specific object key. On a
    /// versioned bucket (which Object Lock requires) freeing bytes means deleting
    /// each version, not just adding a hide-marker.
    func listVersions(forKey key: String, now: Date = Date()) async throws -> [ObjectVersion] {
        var all: [ObjectVersion] = []
        var keyMarker: String?
        var versionMarker: String?
        repeat {
            var components = try bucketURLComponents()
            var query = [("versions", ""), ("prefix", key)]
            if let keyMarker { query.append(("key-marker", keyMarker)) }
            if let versionMarker { query.append(("version-id-marker", versionMarker)) }
            components.percentEncodedQuery = query
                .map { "\(SigV4.uriEncode($0.0, encodeSlash: true))=\(SigV4.uriEncode($0.1, encodeSlash: true))" }
                .joined(separator: "&")
            guard let url = components.url else { throw S3Error.badConfig }
            let signed = signer.sign(method: "GET", url: url, now: now)
            var request = URLRequest(url: url)
            for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
            let (data, response) = try await session.data(for: request)
            try Self.validate(response: response, data: data)
            let page = try ListVersionsParser(matchKey: key).parse(data)
            all.append(contentsOf: page.versions)
            guard page.isTruncated else {
                keyMarker = nil
                versionMarker = nil
                break
            }
            guard let nextKey = page.nextKeyMarker, !nextKey.isEmpty else {
                throw S3Error.malformedResponse("truncated version listing omitted NextKeyMarker")
            }
            keyMarker = nextKey
            versionMarker = page.nextVersionIDMarker
        } while keyMarker != nil
        return all
    }

    /// Delete one specific version. On an Object-Lock bucket this **fails** until
    /// the version's retention expires — that's the safety window; callers keep
    /// the tombstone and retry later. A 404 counts as already gone.
    func deleteObjectVersion(key: String, versionId: String, now: Date = Date()) async throws {
        guard var comps = URLComponents(url: try objectURL(key: key), resolvingAgainstBaseURL: false) else {
            throw S3Error.badConfig
        }
        comps.percentEncodedQuery = "versionId=\(SigV4.uriEncode(versionId, encodeSlash: true))"
        guard let url = comps.url else { throw S3Error.badConfig }
        let signed = signer.sign(method: "DELETE", url: url, now: now)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw S3Error.network("No response") }
        if http.statusCode == 404 { return }
        guard (200..<300).contains(http.statusCode) else {
            throw S3Error.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Delete the current object on an unversioned S3-compatible server.
    func deleteObject(key: String, now: Date = Date()) async throws {
        let url = try objectURL(key: key)
        let signed = signer.sign(method: "DELETE", url: url, now: now)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw S3Error.network("No response") }
        if http.statusCode == 404 { return }
        guard (200..<300).contains(http.statusCode) else {
            throw S3Error.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
    }

    // MARK: HEAD (existence check)

    struct ObjectHead {
        /// nil when the provider omitted Content-Length (some do on HEAD) —
        /// the object exists, its size just wasn't verified.
        let size: Int64?
    }

    /// HEAD an object. Returns its head, or nil if it doesn't exist.
    func headObject(key: String, now: Date = Date()) async throws -> ObjectHead? {
        let url = try objectURL(key: key)
        let signed = signer.sign(method: "HEAD", url: url, now: now)
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw S3Error.network("No response") }
        if http.statusCode == 404 { return nil }
        if (200..<300).contains(http.statusCode) {
            // expectedContentLength is -1 (unknown) without a Content-Length
            // header; that must not leak out as a size.
            let len = (http.value(forHTTPHeaderField: "Content-Length")).flatMap(Int64.init)
                ?? http.expectedContentLength
            return ObjectHead(size: len >= 0 ? len : nil)
        }
        throw S3Error.http(http.statusCode, "")
    }

    // MARK: GET (verification downloads)

    /// Download an object to a local file (streamed by URLSession). Everything
    /// the app stores is encrypted, so the file can be used while locked.
    func getObject(key: String, to destination: URL, now: Date = Date()) async throws {
        let url = try objectURL(key: key)
        let signed = signer.sign(method: "GET", url: url, now: now)
        var request = URLRequest(url: url)
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let (tmp, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tmp) }   // gone already once moved
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
            throw S3Error.http((response as? HTTPURLResponse)?.statusCode ?? -1, body)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmp, to: destination)
        try WorkFolders.protect(destination, WorkFolders.encryptedProtection)
    }

    // MARK: List (verify / reconcile remote → local index)

    struct RemoteObject {
        let key: String
        let size: Int64
        let etag: String   // MD5 hex for single-part uploads (quotes stripped)
    }

    /// One page of a listing, up to 1000 objects.
    struct ListingPage {
        /// With their keys exactly as sent, as restore scripts use them.
        var objects: [RemoteObject] = []
        /// nil on the last page.
        var next: String?
        /// The prefix the server says it listed, if it says.
        var prefix: String?
    }

    /// Reads a listing page by page. Every loop over pages must use this: it
    /// stops one that would never end, so it can't hang.
    struct Listing {
        fileprivate let client: S3Client
        fileprivate let prefix: String
        private var token: String?
        private var usedTokens = Set<String>()
        private var isFinished = false

        fileprivate init(client: S3Client, prefix: String) {
            self.client = client
            self.prefix = prefix
        }

        /// The next page, or nil after the last one.
        mutating func next() async throws -> ListingPage? {
            if isFinished { return nil }
            let page = try await client.listPage(prefix: prefix, continuationToken: token)
            if let next = page.next, !usedTokens.insert(next).inserted {
                throw S3Error.malformedResponse("the bucket listing repeated a page token, so it can't be read to the end")
            }
            token = page.next
            isFinished = page.next == nil
            return page
        }
    }

    /// Every object under the configured prefix, or part of it. This is
    /// verification's workhorse: ~10 requests cover a 10k-object archive, no
    /// per-object HEADs needed.
    func listing(subPrefix: String) -> Listing {
        Listing(client: self, prefix: fullKey(for: subPrefix))
    }

    /// Whether a listing includes exactly this key. This is a second opinion
    /// on a HEAD's 404, which some proxies and servers return by mistake. Only
    /// a complete listing without the key means it's missing. Anything unclear
    /// throws.
    ///
    /// Longer keys can share the prefix, and not every server sorts them, so
    /// the key could be on any page.
    func isListed(key: String) async throws -> Bool {
        var pages = Listing(client: self, prefix: key)
        while let page = try await pages.next() {
            // The whole key is the prefix, so an encoded form of it has already
            // been refused, as its bytes differ. It can't count as missing.
            if page.objects.contains(where: { $0.key.utf8.elementsEqual(key.utf8) }) { return true }
        }
        return false
    }

    /// A listing of another folder could make this one look empty. Servers can
    /// leave the prefix out, encode it, or change the slashes at either end,
    /// so only a clear mismatch counts. `requireKeys` is stricter. Their bucket
    /// name isn't checked, as aliases and access points can have a different
    /// one.
    private static func requireListing(_ page: ListingPage, of prefix: String) throws {
        func trimmed(_ text: String) -> String {
            text.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        }
        guard let echoed = page.prefix, !echoed.isEmpty else { return }
        guard spellings(of: echoed).contains(where: { trimmed($0) == trimmed(prefix) }) else {
            throw S3Error.malformedResponse("the bucket listing was for a different prefix")
        }
    }

    /// Every key must start with the exact prefix we asked for. Callers look
    /// for names they know, so any other key would be skipped, and the listing
    /// could look empty.
    ///
    /// Encoded keys aren't decoded, because restore scripts don't decode them
    /// either. The app must never back up where its script can't find the
    /// backup. If encoding changes the prefix, this refuses the listing.
    ///
    /// Compares bytes, as S3 does. Swift strings treat different Unicode forms
    /// of a name as equal, but they're different keys. They also treat a "/"
    /// followed by a combining mark as a different character.
    private static func requireKeys(_ page: ListingPage, under prefix: String) throws {
        guard page.objects.allSatisfy({ $0.key.utf8.starts(with: prefix.utf8) }) else {
            throw S3Error.malformedResponse("its listing has file names SnapSiphon can't safely use, so it stopped. If there's no backup in this folder yet, a simpler folder name may help: only letters, numbers and hyphens, with no spaces or accents. If there's already a backup here, don't change the folder.")
        }
    }

    /// Some servers encode a space as "+".
    private static func urlDecoded(_ text: String) -> String? {
        text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    /// `text` as it is, and each way it could have been encoded.
    private static func spellings(of text: String) -> [String] {
        [text, text.removingPercentEncoding, urlDecoded(text)].compactMap { $0 }
    }

    /// One page under the configured prefix. To read them all, use `listing`.
    func listObjects(subPrefix: String? = nil, continuationToken: String? = nil) async throws -> ListingPage {
        try await listPage(prefix: fullKey(for: subPrefix ?? ""), continuationToken: continuationToken)
    }

    private func listPage(prefix: String, continuationToken: String?,
                          now: Date = Date()) async throws -> ListingPage {
        var components = try bucketURLComponents()
        // Match the slash-terminated prefix used for uploads (fullKey) — a B2
        // key restricted to "SnapSiphon/" answers a bare "SnapSiphon" with
        // 403 — and percent-encode the query OURSELVES with the same encoder
        // SigV4 canonicalizes with — otherwise a '+' in a continuation token
        // is signed as %2B but sent literally, breaking pagination with a
        // signature mismatch. `subPrefix` narrows the listing to one repo area
        // ("objects/", "checkpoints/000003/") so verify and journal checks
        // never page through the whole archive. No prefix at all (empty user
        // prefix, whole bucket) omits the parameter rather than sending
        // "prefix=".
        var items = [("list-type", "2")]
        if !prefix.isEmpty {
            items.append(("prefix", prefix))
        }
        if let token = continuationToken {
            items.append(("continuation-token", token))
        }
        components.percentEncodedQuery = items
            .map { "\(SigV4.uriEncode($0.0, encodeSlash: true))=\(SigV4.uriEncode($0.1, encodeSlash: true))" }
            .joined(separator: "&")
        guard let url = components.url else { throw S3Error.badConfig }

        let signed = signer.sign(method: "GET", url: url, now: now)
        var request = URLRequest(url: url)
        for (k, v) in signed.headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)

        let page = try ListBucketParser().parse(data)
        try Self.requireListing(page, of: prefix)
        try Self.requireKeys(page, under: prefix)
        return page
    }

    /// Best-effort connectivity check: list a single page.
    func testConnection() async throws {
        _ = try await listObjects()
    }

    static func fileSize(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw S3Error.network("No HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            throw S3Error.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Whether a refused PUT could mean "that key already exists". Providers
    /// disagree: 412 for a failed precondition, 409 for a conflict, 403 for an
    /// append-only bucket or key. 403 also covers bad credentials and quotas,
    /// so callers must look at the key itself before believing it.
    static func mayMeanOccupied(_ error: Error) -> Bool {
        guard case S3Error.http(let code, _) = UnsettledEarlierUpload.cause(of: error) else { return false }
        return code == 403 || code == 409 || code == 412
    }

    // MARK: Transient-error retries

    /// B2 (and S3 generally) documents 5xx/429 as transient — "InternalError"
    /// incidents are expected to resolve on retry with backoff. Auth/config
    /// errors (4xx) and cancellation are NOT retryable, and neither is 501:
    /// that is a provider saying "never" (B2 to a conditional PUT, some to
    /// `?versions`), and callers handle it — retrying it three times just
    /// adds seconds of backoff to every such call.
    static func isTransient(_ error: Error) -> Bool {
        let error = UnsettledEarlierUpload.cause(of: error)
        if case S3Error.http(let code, _) = error {
            return code == 408 || code == 429 || ((500...599).contains(code) && code != 501)
        }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                 .notConnectedToInternet, .dnsLookupFailed, .secureConnectionFailed,
                 // The throttled body couldn't be re-sent (see
                 // `UploadProgressDelegate`); a retry builds a fresh producer
                 // from the encrypted file still on disk.
                 .requestBodyStreamExhausted:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// Run an operation up to `attempts` times, with exponential backoff and
    /// jitter between transient failures (~1s, ~3s). Cancellation propagates
    /// immediately — the backoff sleep throws on cancel, so pause stays snappy.
    static func withRetries<T>(attempts: Int = 3,
                               onRetry: ((Int, Error) -> Void)? = nil,
                               _ operation: () async throws -> T) async throws -> T {
        for attempt in 1...attempts {
            do {
                return try await operation()
            } catch {
                guard attempt < attempts, isTransient(error) else { throw error }
                onRetry?(attempt, error)
                let backoff = pow(3.0, Double(attempt - 1)) * Double.random(in: 0.8...1.4)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
        fatalError("unreachable")
    }
}

/// Reports byte-level upload progress from `URLSession`, coalesced to ≥1%
/// steps. Uncoalesced, this fires hundreds of times/sec per stream and each
/// call hops to the main actor to mutate published state — enough sustained
/// main-thread churn to starve the UI (and trip the watchdog) on long runs.
///
/// For throttled uploads it also owns the `ThrottledBodyStream` producers. A
/// bound stream can only be read once, so when CFNetwork has to re-send the
/// body (server dropped a keep-alive connection, a 307, an auth challenge) it
/// asks for a fresh one via `needNewBodyStream`; without that the task fails
/// with `requestBodyStreamExhausted` instead of quietly retrying.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    /// A streamed body doesn't reliably report its own length.
    private let expectedBytes: Int64
    private let progress: ((Double) -> Void)?
    private let makeBodyStream: () throws -> ThrottledBodyStream
    /// Every producer minted for this upload — cancelled together, since a
    /// superseded one still holds a thread and a file handle. Guarded by
    /// `lock`: `needNewBodyStream` arrives on the session's delegate queue
    /// while `cancelBodyStreams` runs from the awaiting task.
    private var producers: [ThrottledBodyStream] = []
    private let lock = NSLock()
    private var lastReported: Double = -1

    init(expectedBytes: Int64, progress: ((Double) -> Void)?,
         makeBodyStream: @escaping () throws -> ThrottledBodyStream) {
        self.expectedBytes = expectedBytes
        self.progress = progress
        self.makeBodyStream = makeBodyStream
    }

    /// Build and start a producer for the whole body from its first byte — a re-send
    /// always restarts the body — and hand back its readable half.
    func mintBodyStream() throws -> InputStream {
        let producer = try makeBodyStream()
        lock.withLock { producers.append(producer) }
        producer.start()
        return producer.bodyStream
    }

    func cancelBodyStreams() {
        lock.withLock { producers }.forEach { $0.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        // A nil stream fails the task; the previous producer keeps running
        // until `cancelBodyStreams` reaps it with the rest.
        completionHandler(try? mintBodyStream())
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard expectedBytes > 0 else { return }
        let p = min(1, Double(totalBytesSent) / Double(expectedBytes))
        if p - lastReported >= 0.01 || p >= 1 {
            lastReported = p
            progress?(p)
        }
    }
}

/// Streaming XML parser for the subset of ListBucketResult we care about.
/// Strict about what would make a listing look empty or complete when it isn't:
/// the app could then start a repository over an existing one, reload an old
/// generation, or treat every photo as missing. Optional fields may be left out.
private final class ListBucketParser: NSObject, XMLParserDelegate {
    private static let root = "ListBucketResult"

    private var page = S3Client.ListingPage()
    private var truncation = ""
    private var path: [String] = []
    private var rootName: String?
    private var isMissingKey = false
    private var current = ""
    private var currentKey = ""
    private var currentSize: Int64 = 0
    private var currentETag = ""

    func parse(_ data: Data) throws -> S3Client.ListingPage {
        let parser = XMLParser(data: data)
        // So names are the same with or without a namespace prefix. Otherwise
        // <s3:Contents> would be skipped, and the listing would look empty.
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        guard parser.parse() else {
            throw Self.notAListing("couldn't be read as XML")
        }
        guard rootName == Self.root else {
            throw Self.notAListing("was <\(rootName ?? "")>")
        }
        guard !isMissingKey else {
            throw S3Error.malformedResponse("the bucket listing has an object with no key")
        }
        guard ["", "true", "false", "1", "0"].contains(truncation) else {
            throw S3Error.malformedResponse("the bucket listing doesn't say clearly whether there's more")
        }
        if page.next?.isEmpty == true { page.next = nil }
        if truncation == "true" || truncation == "1", page.next == nil {
            throw S3Error.malformedResponse("the bucket listing was cut short, with no way to get the rest")
        }
        return page
    }

    private static func notAListing(_ detail: String) -> S3Error {
        .malformedResponse("expected a bucket listing, but the reply \(detail). A login page or proxy may have answered instead of storage. Check the endpoint, bucket and network.")
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        current = ""
        if path.isEmpty { rootName = elementName }
        path.append(elementName)
        if path == [Self.root, "Contents"] { currentKey = ""; currentSize = 0; currentETag = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { current += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        // The full path, because Prefix and others also appear further down.
        switch path {
        // Not trimmed, as restore scripts don't trim keys either.
        case [Self.root, "Contents", "Key"]: currentKey = current
        case [Self.root, "Contents", "Size"]: currentSize = Int64(trimmed) ?? 0
        case [Self.root, "Contents", "ETag"]:
            currentETag = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
        case [Self.root, "Contents"]:
            if currentKey.isEmpty { isMissingKey = true }
            page.objects.append(.init(key: currentKey, size: currentSize, etag: currentETag))
        case [Self.root, "NextContinuationToken"]: page.next = trimmed
        case [Self.root, "IsTruncated"]: truncation = trimmed.lowercased()
        case [Self.root, "Prefix"]: page.prefix = trimmed
        default: break
        }
        path.removeLast()
    }
}

/// Parses ListVersionsResult for the versions + delete-markers of one exact key.
private final class ListVersionsParser: NSObject, XMLParserDelegate {
    private let matchKey: String
    private var results: [S3Client.ObjectVersion] = []
    private var current = ""
    private var key = ""
    private var versionId = ""
    private var isMarker = false
    private var inEntry = false
    private var isTruncated = false
    private var nextKeyMarker: String?
    private var nextVersionIDMarker: String?

    init(matchKey: String) { self.matchKey = matchKey }

    func parse(_ data: Data) throws -> (versions: [S3Client.ObjectVersion],
                                        isTruncated: Bool,
                                        nextKeyMarker: String?,
                                        nextVersionIDMarker: String?) {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else {
            throw S3Error.malformedResponse(parser.parserError?.localizedDescription ?? "malformed ListObjectVersions XML")
        }
        return (results, isTruncated, nextKeyMarker, nextVersionIDMarker)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        current = ""
        if elementName == "Version" || elementName == "DeleteMarker" {
            inEntry = true; key = ""; versionId = ""
            isMarker = elementName == "DeleteMarker"
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { current += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "Key" where inEntry: key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        case "VersionId" where inEntry: versionId = current.trimmingCharacters(in: .whitespacesAndNewlines)
        case "IsTruncated":
            isTruncated = current.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        case "NextKeyMarker":
            nextKeyMarker = current.trimmingCharacters(in: .whitespacesAndNewlines)
        case "NextVersionIdMarker":
            nextVersionIDMarker = current.trimmingCharacters(in: .whitespacesAndNewlines)
        case "Version", "DeleteMarker":
            if key == matchKey && !versionId.isEmpty {
                results.append(.init(versionId: versionId, isDeleteMarker: isMarker))
            }
            inEntry = false
        default: break
        }
    }
}

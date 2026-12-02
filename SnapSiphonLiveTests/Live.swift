import CryptoKit
import XCTest
@testable import SnapSiphon

/// What tools/live/run.sh started: nanos3 behind tools/live/faultproxy, both
/// on 127.0.0.1 with HTTPS from a throwaway CA that only this simulator trusts.
/// TLS is validated normally; nothing here relaxes it.
struct LiveEnv: Decodable {
    struct Credential: Decodable {
        let id: String
        let secret: String
        let bucket: String
    }

    let dir: String
    /// The proxy. The app always goes through it.
    let proxy: String
    /// nanos3 itself, for looking at what's really stored.
    let direct: String
    let region: String
    /// "live.rw", "live.append" (can't delete or overwrite, or abort), and
    /// "appendbucket.rw" (the bucket refuses overwrites and deletes).
    let keys: [String: Credential]
    /// Also run the multi-GB case.
    let large: Bool

    static func load() throws -> LiveEnv {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSIPHON_LIVE_DIR"] else {
            throw XCTSkip("No live server: run `mise run test:live`")
        }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("env.json")
        return try JSONDecoder().decode(LiveEnv.self, from: Data(contentsOf: url))
    }
}

/// One rule for the fault proxy. See tools/live/faultproxy/main.go.
struct ProxyRule: Encodable {
    var op: String? = nil
    var method: String? = nil
    var part: Int? = nil
    var key: String? = nil
    var minBytes: Int64? = nil
    var skip: Int? = nil
    var times: Int? = nil
    var action: String
    var status: Int? = nil
    var code: String? = nil
    var forward: Bool? = nil
    var afterBytes: Int64? = nil
    var seconds: Double? = nil
    var bytesPerSec: Int64? = nil

    static func status(_ op: String, _ status: Int, code: String? = nil, times: Int? = nil,
                       key: String? = nil, part: Int? = nil, forward: Bool? = nil) -> ProxyRule {
        ProxyRule(op: op, part: part, key: key, times: times, action: "status", status: status,
                  code: code, forward: forward)
    }
}

/// One request the proxy saw.
struct ProxyEntry: Decodable, CustomStringConvertible {
    let seq: Int
    let op: String
    let method: String
    let path: String
    let query: String
    let part: Int?
    let bytes: Int64
    let action: String?
    let upstream: Int?
    let status: Int?
    let ms: Int

    var description: String {
        "\(op)\(part.map { " #\($0)" } ?? "") \(action ?? "") up=\(upstream ?? 0) got=\(status ?? 0)"
    }
}

/// Talks to the proxy's control endpoints over the same trusted HTTPS.
struct Proxy {
    let host: String

    private func send(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://\(host)/_proxy/\(path)")!)
        request.httpMethod = method
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw S3Error.http((response as? HTTPURLResponse)?.statusCode ?? -1,
                               String(decoding: data, as: UTF8.self))
        }
        return data
    }

    func set(_ rules: [ProxyRule]) async throws {
        _ = try await send("PUT", "rules", body: try JSONEncoder().encode(rules))
    }

    func clear() async throws {
        _ = try await send("DELETE", "rules")
        _ = try await send("DELETE", "log")
    }

    func log() async throws -> [ProxyEntry] {
        try JSONDecoder().decode([ProxyEntry].self, from: try await send("GET", "log"))
    }

    /// Requests whose path contains `key`.
    func log(for key: String) async throws -> [ProxyEntry] {
        try await log().filter { $0.path.hasSuffix("/" + key) }
    }
}

/// Unfinished multipart uploads, read from nanos3 directly.
struct PendingUpload: Equatable, Hashable { let key: String; let uploadID: String }

private final class UploadsParser: NSObject, XMLParserDelegate {
    var uploads: [PendingUpload] = []
    var truncated = false
    private var text = "", key = "", id = ""
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) { text = "" }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName: String?) {
        switch name {
        case "Key": key = text
        case "UploadId": id = text
        case "Upload": uploads.append(PendingUpload(key: key, uploadID: id))
        case "IsTruncated": truncated = text == "true"
        default: break
        }
    }
}

/// Base for live tests: a fresh folder in the bucket per test, a clean proxy,
/// and ways to look at what the server really holds.
@MainActor
class LiveTestCase: XCTestCase {
    var env: LiveEnv!
    var proxy: Proxy!
    var dir: URL!
    /// This test's folder in the bucket.
    var prefix = ""
    let identity = Age.Identity()
    let salt = String(repeating: "5a", count: 32)

    override func setUp() async throws {
        env = try LiveEnv.load()
        proxy = Proxy(host: env.proxy)
        try await proxy.clear()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let test = name.split(separator: " ").last.map(String.init) ?? "test"
        prefix = "t/\(test.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(8))"
    }

    override func tearDown() async throws {
        if let proxy { try? await proxy.clear() }
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: Clients

    func config(_ credential: String = "live.rw", prefix: String? = nil,
                direct: Bool = false) -> S3Config {
        var c = S3Config()
        c.endpoint = direct ? env.direct : env.proxy
        c.region = env.region
        c.bucket = env.keys[credential]!.bucket
        c.prefix = prefix ?? self.prefix
        c.pathStyle = true
        return c
    }

    func credentials(_ credential: String = "live.rw") -> S3Credentials {
        let key = env.keys[credential]!
        return S3Credentials(accessKeyID: key.id, secretAccessKey: key.secret)
    }

    /// Through the proxy, as the app would connect. A fresh session each time,
    /// so a connection the proxy cut isn't reused.
    func client(_ credential: String = "live.rw", prefix: String? = nil,
                limits: UploadLimits = UploadLimits(), ledger: MultipartLedger? = nil,
                inOnePiece: Bool = false) -> S3Client {
        var settings = BackupSettings()
        settings.singlePutUploads = inOnePiece
        return S3Client(config: config(credential, prefix: prefix),
                        credentials: credentials(credential),
                        session: URLSession(configuration: .ephemeral),
                        limits: settings.uploadLimits(from: limits), ledger: ledger)
    }

    /// Straight to nanos3 with the bucket's read-write key, for checking.
    func inspector(bucket: String = "live") -> S3Client {
        S3Client(config: config("\(bucket).rw", prefix: "", direct: true),
                 credentials: credentials("\(bucket).rw"),
                 session: URLSession(configuration: .ephemeral))
    }

    // MARK: What the server holds

    /// Every object under `prefix`, with its size.
    func objects(under prefix: String? = nil, bucket: String = "live") async throws -> [String: Int64] {
        let c = inspector(bucket: bucket)
        var found: [String: Int64] = [:]
        var pages = c.listing(subPrefix: (prefix ?? self.prefix) + "/")
        while let page = try await pages.next() {
            for o in page.objects { found[o.key] = o.size }
        }
        return found
    }

    /// Blob objects (objects/...) under this test's folder.
    func blobs(under prefix: String? = nil, bucket: String = "live") async throws -> [String: Int64] {
        try await objects(under: prefix, bucket: bucket).filter { $0.key.contains("/objects/") }
    }

    /// Unfinished multipart uploads under `prefix`, from ListMultipartUploads.
    func pendingUploads(under prefix: String? = nil, bucket: String = "live") async throws -> [PendingUpload] {
        let c = inspector(bucket: bucket)
        let p = (prefix ?? self.prefix) + "/"
        let url = URL(string: "https://\(env.direct)/\(bucket)?prefix=\(SigV4.uriEncode(p, encodeSlash: true))&uploads=")!
        var request = URLRequest(url: url)
        for (k, v) in c.signer.sign(method: "GET", url: url, now: Date()).headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await c.session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
        let parser = UploadsParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        XCTAssertTrue(xml.parse())
        XCTAssertFalse(parser.truncated)
        return parser.uploads.filter { $0.key.hasPrefix(p) }
    }

    func assertNoPendingUploads(_ message: String = "", under prefix: String? = nil, bucket: String = "live",
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let left = try await pendingUploads(under: prefix, bucket: bucket)
        XCTAssertEqual(left, [], "Unfinished multipart uploads left behind. \(message)", file: file, line: line)
    }

    /// Downloads the object straight from nanos3, decrypts it and compares it
    /// with the original file, by SHA-256.
    func assertDecrypts(key: String, to original: URL, bucket: String = "live",
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        let blob = dir.appendingPathComponent("check-\(UUID().uuidString).age")
        let plain = dir.appendingPathComponent("check-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: blob)
            try? FileManager.default.removeItem(at: plain)
        }
        try await inspector(bucket: bucket).getObject(key: key, to: blob)
        try Age.decryptFile(at: blob, to: plain, identity: identity)
        XCTAssertEqual(try Self.sha256(plain), try Self.sha256(original),
                       "\(key) doesn't decrypt to the original", file: file, line: line)
    }

    func blobKey(_ uuid: String, prefix: String? = nil) -> String {
        "\(prefix ?? self.prefix)/\(Repo.objectKey(uuid: uuid, sharded: true))"
    }

    // MARK: Files

    /// A file of random bytes. `bytes` defaults to whole mebibytes.
    func randomFile(mebibytes: Int = 0, bytes: Int64? = nil, name: String? = nil) throws -> URL {
        let url = dir.appendingPathComponent(name ?? "src-\(UUID().uuidString).mov")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var left = bytes ?? Int64(mebibytes) << 20
        while left > 0 {
            try autoreleasepool {
                let count = Int(min(left, 4 << 20))
                var data = Data(count: count)
                data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
                try handle.write(contentsOf: data)
                left -= Int64(count)
            }
        }
        try handle.close()
        return url
    }

    /// Hashed here, independently of the app's own hashing code.
    nonisolated static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A fresh local index, as on a newly set-up phone.
    func newIndex(_ name: String = UUID().uuidString) throws -> BackupIndex {
        let folder = dir.appendingPathComponent("index-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try BackupIndex(directory: folder)
    }

    // MARK: Storing blobs, as the engine does

    func blobStore(_ client: S3Client, identity: Age.Identity? = nil) -> BlobStore {
        BlobStore(client: client, recipients: [self.identity.recipient], identity: identity ?? self.identity,
                  work: WorkFolders(emptying: dir.appendingPathComponent("work-\(UUID().uuidString)")),
                  saltHex: salt, shardedLayout: true)
    }

    func blobName(_ file: URL) throws -> String {
        Repo.blobName(saltHex: salt, plaintextHash: try Self.sha256(file))
    }

    /// `flagged` is a file Verify queued for repair.
    func store(_ file: URL, with client: S3Client, flagged: Bool = false, rate: Double = 0,
               progress: @escaping (Double) -> Void = { _ in }) async throws -> BlobStore.Stored {
        let hash = try Self.sha256(file)
        let record = AssetRecord(
            localIdentifier: file.lastPathComponent, uuid: flagged ? try blobName(file) : "",
            state: .pending, mediaType: .video, filename: file.lastPathComponent, byteSize: 1,
            createdAt: nil, uploadedAt: nil, lastError: nil, plaintextHash: flagged ? hash : nil)
        return try await blobStore(client).store(plaintextURL: file, record: record, forceUpload: flagged,
                                                 bytesPerSecond: rate, progress: progress)
    }

    func failure(file: StaticString = #filePath, line: UInt = #line,
                 _ body: () async throws -> Void) async -> Error? {
        do {
            try await body()
            XCTFail("Expected an error", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    /// Waits for something the app does in the background, such as an abort.
    func waitUntil(_ what: String, seconds: Double = 60, file: StaticString = #filePath, line: UInt = #line,
                   _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTFail("Timed out waiting: \(what)", file: file, line: line)
    }

    /// Requests for one object, by S3 operation.
    func ops(for key: String) async throws -> [String] {
        try await proxy.log(for: key).map(\.op)
    }
}

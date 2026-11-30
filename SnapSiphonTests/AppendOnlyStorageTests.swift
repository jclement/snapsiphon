import XCTest
@testable import SnapSiphon

/// An in-memory bucket that, like nanos3 with its append-only flag, refuses
/// any PUT to an existing key.
private final class FakeBucket: URLProtocol {
    struct State {
        var objects: [String: Data] = [:]
        var refusal = 403
        var allowOverwrite = false
        /// Number of PUTs that commit, then lose their response.
        var loseResponses = 0
        /// Refuse every PUT without storing it (bad permissions, quota).
        var denyAll = false
        var failReads = false
        var accepted: [String] = []
        var refused: [String] = []
        /// Delay before a HEAD answers, to hold a race window open.
        var headDelay: TimeInterval = 0
    }
    private static let lock = NSLock()
    private static var state = State()

    static func reset() { lock.withLock { state = State() } }
    static func with<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let key = request.url!.path
        switch request.httpMethod {
        case "PUT":
            let body = Self.readBody(request)
            enum Outcome { case ok, lost, refused(Int) }
            let outcome: Outcome = Self.with { s in
                if s.denyAll || (s.objects[key] != nil && !s.allowOverwrite) {
                    s.refused.append(key)
                    return .refused(s.refusal)
                }
                s.objects[key] = body
                s.accepted.append(key)
                if s.loseResponses > 0 {
                    s.loseResponses -= 1
                    return .lost
                }
                return .ok
            }
            switch outcome {
            case .ok: respond(200)
            case .lost: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            case .refused(let code): respond(code, Data("<Error><Code>ObjectImmutable</Code></Error>".utf8))
            }
        case "HEAD":
            let (object, delay) = Self.with { ($0.objects[key], $0.headDelay) }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            respond(object == nil ? 404 : 200, length: object?.count)
        default:
            let (object, fail) = Self.with { ($0.objects[key], $0.failReads) }
            if fail { respond(403) } else { respond(object == nil ? 404 : 200, object ?? Data()) }
        }
    }

    private func respond(_ code: Int, _ data: Data = Data(), length: Int? = nil) {
        let headers = ["Content-Length": String(length ?? data.count)]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { return data }
            data.append(buffer, count: n)
        }
    }
}

final class AppendOnlyStorageTests: XCTestCase {
    private let identity = Age.Identity()
    private let salt = String(repeating: "ab", count: 32)
    private let content = Data("the original photo".utf8)
    private var dir: URL!
    private var photo: URL!
    private var client: S3Client!

    override func setUpWithError() throws {
        FakeBucket.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("append-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        photo = dir.appendingPathComponent("photo.jpg")
        try content.write(to: photo)

        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [FakeBucket.self]
        var config = S3Config()
        config.endpoint = "s3.example.com"
        config.region = "us-east-1"
        config.bucket = "photos"
        config.prefix = "p"
        config.pathStyle = true
        client = S3Client(config: config,
                          credentials: S3Credentials(accessKeyID: "id", secretAccessKey: "secret"),
                          session: URLSession(configuration: session))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    private var plainHash: String { Repo.sha256Hex(content) }
    private var primary: String { Repo.blobName(saltHex: salt, plaintextHash: plainHash) }

    private func alternate(_ n: Int) -> String {
        Repo.alternateBlobName(saltHex: salt, plaintextHash: plainHash, attempt: n)
    }

    private func path(_ name: String) -> String {
        "/photos/" + client.fullKey(for: Repo.objectKey(uuid: name, sharded: true))
    }

    private func blobStore(withIdentity: Bool = true) -> BlobStore {
        BlobStore(client: client, recipients: [identity.recipient],
                  identity: withIdentity ? identity : nil,
                  tempDir: dir, saltHex: salt, shardedLayout: true)
    }

    private func record(uuid: String = "", plaintextHash: String? = nil) -> AssetRecord {
        AssetRecord(localIdentifier: "a", uuid: uuid, state: .pending, mediaType: .photo,
                    filename: "R0010923.JPG", byteSize: 1, createdAt: nil, uploadedAt: nil,
                    lastError: nil, plaintextHash: plaintextHash)
    }

    private func decrypted(_ name: String) throws -> Data {
        let blob = dir.appendingPathComponent("blob.age")
        let out = dir.appendingPathComponent("blob.out")
        defer {
            try? FileManager.default.removeItem(at: blob)
            try? FileManager.default.removeItem(at: out)
        }
        try XCTUnwrap(FakeBucket.with { $0.objects[path(name)] }).write(to: blob)
        try Age.decryptFile(at: blob, to: out, identity: identity)
        return try Data(contentsOf: out)
    }

    // MARK: Blobs

    /// The reported failure: Verify flagged a healthy blob, and the forced
    /// re-upload was refused on every run.
    func testFlaggedHealthyBlobIsAdoptedWithoutWriting() async throws {
        let existing = try Age.encrypt(content, to: [identity.recipient])
        FakeBucket.with { $0.objects[path(primary)] = existing }

        let stored = try await blobStore().store(
            plaintextURL: photo, record: record(uuid: primary, plaintextHash: plainHash),
            forceUpload: true)

        XCTAssertEqual(stored.uuid, primary)
        XCTAssertTrue(stored.alreadyPresent)
        XCTAssertNil(stored.replacedUUID)
        XCTAssertEqual(stored.ciphertextHash, Repo.sha256Hex(existing))
        XCTAssertEqual(stored.encryptedBytes, Int64(existing.count))
        XCTAssertTrue(FakeBucket.with { $0.accepted + $0.refused }.isEmpty)
    }

    func testCorruptBlobIsStoredUnderAnotherNameAndRepairIsIdempotent() async throws {
        let junk = Data("not an age file".utf8)
        FakeBucket.with { $0.objects[path(primary)] = junk }
        let flagged = record(uuid: primary, plaintextHash: plainHash)

        let first = try await blobStore().store(plaintextURL: photo, record: flagged, forceUpload: true)
        XCTAssertEqual(first.uuid, alternate(1))
        XCTAssertEqual(first.replacedUUID, primary)
        XCTAssertEqual(try decrypted(first.uuid), content)
        XCTAssertEqual(FakeBucket.with { $0.objects[path(primary)] }, junk)

        // The index write was lost, so the same repair runs again.
        let again = try await blobStore().store(plaintextURL: photo, record: flagged, forceUpload: true)
        XCTAssertEqual(again.uuid, first.uuid)
        XCTAssertTrue(again.alreadyPresent)
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(alternate(1))])
    }

    func testCorruptBlobIsReplacedInPlaceWhereStorageAllowsIt() async throws {
        FakeBucket.with {
            $0.objects[path(primary)] = Data("junk".utf8)
            $0.allowOverwrite = true
        }
        let stored = try await blobStore().store(
            plaintextURL: photo, record: record(uuid: primary, plaintextHash: plainHash),
            forceUpload: true)
        XCTAssertEqual(stored.uuid, primary)
        XCTAssertNil(stored.replacedUUID)
        XCTAssertEqual(try decrypted(primary), content)
    }

    /// Every refusal code, and no private key on the phone: the bytes we just
    /// sent are still recognisably ours.
    func testLostResponseThenRefusedRetryIsSuccess() async throws {
        for code in [403, 409, 412] {
            FakeBucket.reset()
            FakeBucket.with { $0.refusal = code; $0.loseResponses = 1 }
            let stored = try await blobStore(withIdentity: false).store(
                plaintextURL: photo, record: record(), forceUpload: false)
            XCTAssertEqual(stored.uuid, primary, "HTTP \(code)")
            XCTAssertEqual(FakeBucket.with { $0.accepted.count }, 1, "HTTP \(code)")
            XCTAssertEqual(FakeBucket.with { $0.refused.count }, 1, "HTTP \(code)")
            XCTAssertEqual(try decrypted(primary), content)
        }
    }

    func testIdenticalFilesInParallelUploadOnce() async throws {
        FakeBucket.with { $0.headDelay = 0.1 }
        let store = blobStore()
        let source = photo!
        let row = record()
        let names = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await store.store(plaintextURL: source, record: row, forceUpload: false).uuid
                }
            }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        XCTAssertEqual(names, [primary])
        XCTAssertEqual(FakeBucket.with { $0.accepted.count }, 1)
        XCTAssertEqual(FakeBucket.with { $0.refused.count }, 0)
    }

    /// A 403 with nothing at the key is a permission or quota problem and
    /// must surface, not send the upload hunting for other names.
    func testGenuineDenialIsReportedUnchanged() async throws {
        FakeBucket.with { $0.denyAll = true }
        do {
            _ = try await blobStore().store(plaintextURL: photo, record: record(), forceUpload: false)
            XCTFail("A denied upload must fail")
        } catch S3Error.http(let code, _) {
            XCTAssertEqual(code, 403)
        }
        XCTAssertEqual(FakeBucket.with { $0.refused }, [path(primary)])
    }

    /// Failing to read a blob says nothing about whether it's corrupt.
    func testUnreadableBlobIsNotTreatedAsCorrupt() async throws {
        let existing = try Age.encrypt(content, to: [identity.recipient])
        FakeBucket.with { $0.objects[path(primary)] = existing; $0.failReads = true }
        do {
            _ = try await blobStore().store(
                plaintextURL: photo, record: record(uuid: primary, plaintextHash: plainHash),
                forceUpload: true)
            XCTFail("An unreadable blob must stay queued")
        } catch S3Error.http(let code, _) {
            XCTAssertEqual(code, 403)
        }
        XCTAssertTrue(FakeBucket.with { $0.accepted + $0.refused }.isEmpty)
    }

    func testChangedContentDoesNotReuseTheOldName() async throws {
        let stored = try await blobStore().store(
            plaintextURL: photo, record: record(uuid: "old-name", plaintextHash: "different"),
            forceUpload: false)
        XCTAssertEqual(stored.uuid, primary)
        XCTAssertNil(stored.replacedUUID)
    }

    // MARK: Journals and checkpoints

    private func createMetadata(ifNoneMatch: Bool = true) async throws {
        try await client.createObject(fileURL: photo, key: "p/checkpoints/000002/checkpoint.age",
                                      contentType: "application/age", contentMD5: "",
                                      ifNoneMatch: ifNoneMatch, tempDir: dir)
    }

    func testMetadataLostResponseIsAdoptedForEveryRefusalCode() async throws {
        for code in [403, 409, 412] {
            for conditional in [true, false] {
                FakeBucket.reset()
                FakeBucket.with { $0.refusal = code; $0.loseResponses = 1 }
                try await createMetadata(ifNoneMatch: conditional)
                XCTAssertEqual(FakeBucket.with { $0.accepted.count }, 1)
                XCTAssertEqual(FakeBucket.with { $0.refused.count }, 1)
            }
        }
    }

    func testDifferentMetadataIsAConflictButDenialIsNot() async throws {
        FakeBucket.with {
            $0.objects["/photos/p/checkpoints/000002/checkpoint.age"] = Data("another writer".utf8)
        }
        do {
            try await createMetadata()
            XCTFail("Another writer's checkpoint must be a conflict")
        } catch S3Error.occupied {}

        FakeBucket.reset()
        FakeBucket.with { $0.denyAll = true }
        do {
            try await createMetadata()
            XCTFail("A denied write must fail")
        } catch S3Error.http(let code, _) {
            XCTAssertEqual(code, 403)
        }
    }

    // MARK: Index

    func testRepointMovesOnlySettledRowsWithTheSameContent() throws {
        let index = try BackupIndex(directory: dir)
        func add(_ id: String, _ state: AssetState, hash: String = "plain") {
            index.upsert(AssetRecord(localIdentifier: id, uuid: "bad", state: state,
                                     mediaType: .photo, filename: id, byteSize: 1, createdAt: nil,
                                     uploadedAt: Date(), lastError: nil, plaintextHash: hash,
                                     ciphertextHash: "old", journaled: true))
        }
        add("twin", .uploaded)
        add("queued", .pending)
        add("other", .uploaded, hash: "unrelated")
        index.repointTwins(from: "bad", to: "good", plaintextHash: "plain",
                           ciphertextHash: "new", byteSize: 9, excluding: "self")

        let twin = try XCTUnwrap(index.record(for: "twin"))
        XCTAssertEqual(twin.uuid, "good")
        XCTAssertEqual(twin.ciphertextHash, "new")
        XCTAssertEqual(twin.byteSize, 9)
        XCTAssertFalse(twin.journaled)
        XCTAssertEqual(index.record(for: "queued")?.uuid, "bad")
        XCTAssertEqual(index.record(for: "other")?.uuid, "bad")
        XCTAssertEqual(index.blobName(forPlaintextHash: "plain"), "good")
        XCTAssertNil(index.databaseError)
    }
}

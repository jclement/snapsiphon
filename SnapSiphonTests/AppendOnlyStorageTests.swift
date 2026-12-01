import XCTest
@testable import SnapSiphon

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

        client = FakeBucket.client()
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
                  work: WorkFolders(emptying: dir.appendingPathComponent("work")), saltHex: salt, shardedLayout: true)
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

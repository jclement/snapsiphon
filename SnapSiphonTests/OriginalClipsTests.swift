import XCTest
@testable import SnapSiphon

/// The one-off check that backs up the original clip of Live Photos stored
/// with their edited clip by 1.0.3 and earlier. Photos is stood in for: the
/// check only sees what `PhotoLibrary.originalClipState` would report.
final class OriginalClipsTests: XCTestCase {
    private var dir: URL!
    private var index: BackupIndex!
    /// What Photos reports for each Live Photo, by its own identifier.
    private var library: [String: OriginalClips.State] = [:]
    private var inspected: [String] = []

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("original-clips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        index = try BackupIndex(directory: dir)
    }

    override func tearDownWithError() throws {
        XCTAssertNil(index?.databaseError)
        index = nil
        try FileManager.default.removeItem(at: dir)
    }

    private func hash(_ text: String) -> String { Repo.sha256Hex(Data(text.utf8)) }

    /// A clip row as 1.0.3 left it: uploaded, holding `content`.
    @discardableResult
    private func storedClip(_ photo: String, holding content: String) -> AssetRecord {
        let record = AssetRecord(
            localIdentifier: AssetRecord.liveMotionIdentifier(for: photo), uuid: "blob-\(content)",
            state: .uploaded, mediaType: .other, filename: "\(photo).MOV", byteSize: 10,
            createdAt: nil, uploadedAt: Date(), lastError: nil, plaintextHash: hash(content),
            ciphertextHash: "c-\(content)", journaled: true)
        index.upsert(record)
        return record
    }

    private func check() async -> Int {
        await OriginalClips.check(index) { id in
            self.inspected.append(id)
            return self.library[id] ?? .unavailable
        }
    }

    /// What the upload of a queued clip records: the original, under its
    /// own name (as `BackupEngine.processOne` does).
    private func upload(_ photo: String, original: String) throws {
        var row = try XCTUnwrap(index.record(for: AssetRecord.liveMotionIdentifier(for: photo)))
        row.state = .uploaded
        row.uuid = "blob-\(original)"
        row.plaintextHash = hash(original)
        row.ciphertextHash = "c-\(original)"
        row.lastError = nil
        row.journaled = false
        try index.recordUpload(row, exportedAsHidden: false, contentChecked: true)
    }

    private func state(_ photo: String) -> AssetState? {
        index.record(for: AssetRecord.liveMotionIdentifier(for: photo))?.state
    }

    func testOnlyEditedClipsThatDifferAreQueued() async throws {
        storedClip("edited", holding: "edited clip")
        storedClip("unedited", holding: "original clip of unedited")
        storedClip("editedLater", holding: "original clip of editedLater")   // backed up, then edited
        library = [
            "edited": .edited(originalHash: hash("original clip of edited")),
            "unedited": .unedited,
            "editedLater": .edited(originalHash: hash("original clip of editedLater")),
        ]
        let queued = await check()
        XCTAssertEqual(queued, 1)
        XCTAssertEqual(state("edited"), .pending)
        XCTAssertEqual(index.record(for: "edited#live")?.lastError, OriginalClips.queueReason)
        XCTAssertEqual(state("unedited"), .uploaded, "an unedited Live Photo is never touched")
        XCTAssertEqual(state("editedLater"), .uploaded, "it already holds the original")
        XCTAssertTrue(index.hasStoredCopy("edited#live"),
                      "checkpoints keep listing the edited clip until the original is stored")
    }

    /// Each clip is looked at once. After the original is uploaded, nothing
    /// is queued or looked at again, run after run.
    func testNeverRepeats() async throws {
        storedClip("edited", holding: "edited clip")
        storedClip("unedited", holding: "original clip of unedited")
        library = ["edited": .edited(originalHash: hash("original")), "unedited": .unedited]
        let firstQueued = await check()
        XCTAssertEqual(firstQueued, 1)
        try upload("edited", original: "original")
        inspected = []
        for _ in 0..<3 {
            let queued = await check()
            XCTAssertEqual(queued, 0)
        }
        XCTAssertEqual(inspected, [], "nothing is looked at again")
        XCTAssertEqual(state("edited"), .uploaded)
        XCTAssertEqual(index.record(for: "edited#live")?.uuid, "blob-original")
    }

    /// Clips uploaded from now on are the original already, so they are
    /// never looked at.
    func testNewUploadsAreNeverChecked() async throws {
        index.upsert(AssetRecord(localIdentifier: "new#live", uuid: "", state: .pending, mediaType: .other,
                                 filename: "", byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil))
        try upload("new", original: "original of new")
        library = ["new": .edited(originalHash: hash("something else"))]
        let queued = await check()
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(inspected, [])
    }

    /// Not found now (or hidden while the Hidden album isn't backed up):
    /// left alone, and looked at again next time.
    func testUnavailableIsLeftAloneAndRetried() async throws {
        storedClip("away", holding: "edited clip")
        let first = await check()
        XCTAssertEqual(first, 0)
        XCTAssertEqual(state("away"), .uploaded)
        library = ["away": .edited(originalHash: hash("original"))]
        let second = await check()
        XCTAssertEqual(second, 1)
        XCTAssertEqual(inspected, ["away", "away"])
    }

    /// Photos and videos aren't clips, and tombstones aren't uploaded.
    func testOnlyStoredClipsAreConsidered() async throws {
        index.upsert(AssetRecord(localIdentifier: "photo", uuid: "p", state: .uploaded, mediaType: .photo,
                                 filename: "p.HEIC", byteSize: 1, createdAt: nil, uploadedAt: Date(),
                                 lastError: nil, plaintextHash: hash("p")))
        storedClip("gone", holding: "edited clip")
        index.markDeleted("gone#live", at: Date())
        library = ["photo": .edited(originalHash: hash("x")), "gone": .edited(originalHash: hash("x"))]
        let queued = await check()
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(inspected, [])
    }

    /// The queued clip goes up under a new name, from its new content. The
    /// edited clip's file stays exactly as it was.
    func testTheEditedClipStaysInStorage() async throws {
        FakeBucket.reset()
        let identity = Age.Identity()
        let salt = String(repeating: "ab", count: 32)
        let client = FakeBucket.client()
        func path(_ name: String) -> String {
            "/photos/" + client.fullKey(for: Repo.objectKey(uuid: name, sharded: true))
        }
        let editedName = Repo.blobName(saltHex: salt, plaintextHash: hash("edited clip"))
        let editedBlob = try Age.encrypt(Data("edited clip".utf8), to: [identity.recipient])
        FakeBucket.with { $0.objects[path(editedName)] = editedBlob }
        var row = storedClip("edited", holding: "edited clip")
        row.uuid = editedName
        index.upsert(row)
        library = ["edited": .edited(originalHash: hash("original clip"))]
        _ = await check()

        let original = dir.appendingPathComponent("original.mov")
        try Data("original clip".utf8).write(to: original)
        let index = self.index!
        let store = BlobStore(client: client, recipients: [identity.recipient], identity: identity,
                              work: WorkFolders(emptying: dir.appendingPathComponent("work")),
                              saltHex: salt, shardedLayout: true,
                              knownName: { index.blobName(forPlaintextHash: $0) },
                              current: { index.blobState($0) })
        let stored = try await store.store(plaintextURL: original,
                                           record: try XCTUnwrap(index.record(for: "edited#live")),
                                           forceUpload: false)
        XCTAssertEqual(stored.uuid, Repo.blobName(saltHex: salt, plaintextHash: hash("original clip")))
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(stored.uuid)])
        XCTAssertEqual(FakeBucket.with { $0.objects[path(editedName)] }, editedBlob, "the edited clip is kept")
    }

    func testCheckpointsLeaveOutTheChecks() async throws {
        storedClip("unedited", holding: "original")
        library = ["unedited": .unedited]
        _ = await check()
        let snapshot = dir.appendingPathComponent("snapshot.sqlite")
        try index.snapshot(to: snapshot)
        let contents = try SQLiteDatabase(path: snapshot.path)
        XCTAssertEqual(contents.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='clip_checks';"), 0)
    }
}

import XCTest
@testable import SnapSiphon

/// Verify's repair flag: it outlasts anything that rewrites the row, a HEAD
/// request alone never ends it, and once one photo's repair has a good file,
/// others with the same content use it instead of storing more copies.
final class RepairFlagTests: XCTestCase {
    private let identity = Age.Identity()
    private let salt = String(repeating: "ab", count: 32)
    private let content = Data("the original photo".utf8)
    private let damaged = Data(repeating: 7, count: 500)
    private var dir: URL!
    private var photo: URL!
    private var client: S3Client!
    private var index: BackupIndex!

    override func setUpWithError() throws {
        FakeBucket.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("repair-flag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        photo = dir.appendingPathComponent("photo.jpg")
        try content.write(to: photo)
        client = FakeBucket.client()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("index"),
                                                withIntermediateDirectories: true)
        index = try BackupIndex(directory: dir.appendingPathComponent("index"))
    }

    override func tearDownWithError() throws {
        XCTAssertNil(index?.databaseError)
        index = nil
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

    /// Wired to the index as the engine wires it.
    private func blobStore(withIdentity: Bool) -> BlobStore {
        let index = self.index!
        return BlobStore(client: client, recipients: [identity.recipient],
                         identity: withIdentity ? identity : nil,
                         work: WorkFolders(emptying: dir.appendingPathComponent("work")),
                         saltHex: salt, shardedLayout: true,
                         knownName: { index.blobName(forPlaintextHash: $0) },
                         current: { index.blobState($0) },
                         onChecked: { index.settleRepairs(sharing: $1, excluding: $0) },
                         rememberSent: { try index.rememberSentBlob(key: $0, plaintextHash: $1, ciphertextHash: $2) },
                         sentHashes: { index.sentBlobHashes(key: $0, plaintextHash: $1) })
    }

    /// A stored photo with a damaged file, which Verify has queued.
    private func flagged(_ id: String) {
        index.upsert(AssetRecord(localIdentifier: id, uuid: primary, state: .uploaded, mediaType: .photo,
                                 filename: "\(id).jpg", byteSize: 4_000, createdAt: nil, uploadedAt: Date(),
                                 lastError: nil, plaintextHash: plainHash, ciphertextHash: "old",
                                 journaled: true))
        index.requeueForRepair(id, reason: "Verify: size mismatch")
    }

    /// What `BackupEngine.processOne` records once the file is stored.
    private func record(_ start: AssetRecord, _ stored: BlobStore.Stored) throws {
        var up = start
        up.state = .uploaded
        up.lastError = nil
        up.uuid = stored.uuid
        up.byteSize = stored.encryptedBytes
        up.plaintextHash = stored.plaintextHash
        up.ciphertextHash = stored.ciphertextHash ?? stored.recordedCiphertextHash
        up.journaled = false
        try index.recordUpload(up, exportedAsHidden: false, contentChecked: stored.ciphertextHash != nil)
        if let old = stored.replacedUUID {
            index.repointTwins(from: old, to: stored.uuid, plaintextHash: stored.plaintextHash,
                               ciphertextHash: stored.ciphertextHash ?? "", byteSize: stored.encryptedBytes,
                               excluding: start.localIdentifier)
        }
        if !stored.alreadyPresent, let hash = stored.ciphertextHash {
            index.updateTwinHashes(uuid: stored.uuid, plaintextHash: stored.plaintextHash,
                                   ciphertextHash: hash, byteSize: stored.encryptedBytes,
                                   excluding: start.localIdentifier)
        }
    }

    private func decrypted(_ name: String) throws -> Data {
        let blob = dir.appendingPathComponent("\(UUID().uuidString).age")
        let out = dir.appendingPathComponent("\(UUID().uuidString).out")
        try XCTUnwrap(FakeBucket.with { $0.objects[path(name)] }).write(to: blob)
        try Age.decryptFile(at: blob, to: out, identity: identity)
        return try Data(contentsOf: out)
    }

    // MARK: Finding 3

    /// Parking by a scan, a skip during upload, requeueing, a failed try, a
    /// lock, a relaunch, and deletion and return: the flag outlasts them all.
    func testFlagOutlastsEverythingThatRewritesTheRow() throws {
        flagged("a")
        index.markSkipped("a", reason: BackupEngine.skipReasonExcluded)   // parked by a scan
        XCTAssertTrue(index.needsRepair("a"), "parked")
        index.requeue("a", reason: "Eligible again")
        XCTAssertTrue(index.needsRepair("a"), "requeued")
        index.markSkipped("a", reason: BackupEngine.skipReasonHidden)
        index.markSkipped("a", reason: BackupEngine.skipReasonGone)
        index.requeue("a", reason: "Eligible again")
        index.markFailed("a", error: "The network connection was lost.")
        index.postpone("a", lastError: nil)
        XCTAssertTrue(index.needsRepair("a"), "skipped, failed, postponed")

        index = try BackupIndex(directory: dir.appendingPathComponent("index"))
        XCTAssertTrue(index.needsRepair("a"), "relaunched")

        index.markDeleted("a", at: Date())
        index.resurrect("a")
        XCTAssertEqual(index.record(for: "a")?.state, .pending, "back from deletion, still to repair")
        XCTAssertTrue(index.needsRepair("a"))

        // A HEAD request alone proves nothing.
        var found = try XCTUnwrap(index.record(for: "a"))
        found.state = .uploaded
        try index.recordUpload(found, exportedAsHidden: false, contentChecked: false)
        XCTAssertTrue(index.needsRepair("a"))
        try index.recordUpload(found, exportedAsHidden: false, contentChecked: true)
        XCTAssertFalse(index.needsRepair("a"))
    }

    /// The reported sequence: Verify flags a damaged file, a scan parks the
    /// photo, a later scan requeues it. The upload must check the file, not
    /// accept it because HEAD finds something there. Even an upload started
    /// without the flag checks it.
    func testRequeuedRepairIsNeverAcceptedOnHEAD() async throws {
        FakeBucket.with { $0.objects[self.path(self.primary)] = self.damaged }
        flagged("a")
        index.markSkipped("a", reason: BackupEngine.skipReasonExcluded)
        index.requeue("a", reason: "Eligible again")
        let start = try XCTUnwrap(index.record(for: "a"))

        let stored = try await blobStore(withIdentity: true)
            .store(plaintextURL: photo, record: start, forceUpload: false)
        XCTAssertEqual(stored.uuid, alternate(1), "append-only: a good copy goes under a new name")
        XCTAssertNotNil(stored.ciphertextHash)
        XCTAssertEqual(try decrypted(stored.uuid), content)
        try record(start, stored)
        XCTAssertFalse(index.needsRepair("a"))
        XCTAssertEqual(index.record(for: "a")?.byteSize, Int64(try XCTUnwrap(FakeBucket.with {
            $0.objects[self.path(self.alternate(1))] }).count))
    }

    /// Rows that 1.0.3 queued for repair only had the marker in their last
    /// error. Upgrading keeps them flagged even once that's overwritten.
    func testUpgradeKeepsOldRepairMarkers() throws {
        flagged("old")
        index = nil
        let file = dir.appendingPathComponent("index/index.sqlite").path
        let raw = try SQLiteDatabase(path: file)
        raw.exec("DROP TABLE repairs;")
        raw.exec("UPDATE assets SET lastError='Verify: retry — timed out' WHERE localIdentifier='old';")
        XCTAssertNil(raw.lastError)

        index = try BackupIndex(directory: dir.appendingPathComponent("index"))
        index.markSkipped("old", reason: BackupEngine.skipReasonExcluded)
        XCTAssertTrue(index.needsRepair("old"))
    }

    func testCheckpointsLeaveOutRepairFlags() throws {
        flagged("a")
        let snapshot = dir.appendingPathComponent("snapshot.sqlite")
        try index.snapshot(to: snapshot)
        let contents = try SQLiteDatabase(path: snapshot.path)
        XCTAssertEqual(contents.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='repairs';"), 0)
        XCTAssertTrue(index.needsRepair("a"), "the live flag survives its own snapshot")
    }

    /// A reset forgets the flag with the row, so a photo found again later
    /// isn't held to a repair of a file it no longer has.
    func testResetClearsFlags() throws {
        flagged("b")
        try index.reset()
        index.upsert(AssetRecord(localIdentifier: "b", uuid: "", state: .pending, mediaType: .photo,
                                 filename: "", byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil))
        XCTAssertFalse(index.needsRepair("b"))
    }

    // MARK: Finding 6

    /// Nine copies of one photo, all queued for repair, on storage that won't
    /// overwrite, from a phone with only public keys: it can't check the file
    /// under the old name, so the first repair stores a copy under a new one.
    /// The others use it, in turn or all at once.
    func testDuplicatesShareOneRepairOnAPublicKeyOnlyPhone() async throws {
        for parallel in [false, true] {
            FakeBucket.reset()
            FakeBucket.with { $0.objects[self.path(self.primary)] = self.damaged }
            try index.reset()
            let ids = (0..<9).map { "copy\($0)" }
            ids.forEach(flagged)
            let store = blobStore(withIdentity: false)
            // Every lane reads its row and flag when it starts, as the engine does.
            let starts = try ids.map { (try XCTUnwrap(index.record(for: $0)), index.needsRepair($0)) }

            if parallel {
                let results = try await withThrowingTaskGroup(of: (AssetRecord, BlobStore.Stored).self) { group in
                    for (start, force) in starts {
                        group.addTask {
                            (start, try await store.store(plaintextURL: self.photo, record: start, forceUpload: force))
                        }
                    }
                    return try await group.reduce(into: []) { $0.append($1) }
                }
                for (start, stored) in results { try record(start, stored) }
            } else {
                for (start, force) in starts {
                    let stored = try await store.store(plaintextURL: photo, record: start, forceUpload: force)
                    try record(start, stored)
                }
            }

            let mode = parallel ? "all at once" : "in turn"
            XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(alternate(1))], "one new copy, \(mode)")
            XCTAssertEqual(Set(ids.compactMap { index.record(for: $0)?.uuid }), [alternate(1)], mode)
            XCTAssertEqual(Set(ids.compactMap { index.record(for: $0)?.state }), [.uploaded], mode)
            XCTAssertTrue(ids.allSatisfy { !index.needsRepair($0) }, mode)
            let size = Int64(try XCTUnwrap(FakeBucket.with { $0.objects[self.path(self.alternate(1))] }).count)
            XCTAssertEqual(Set(ids.compactMap { index.record(for: $0)?.byteSize }), [size], mode)
        }
    }

    // MARK: Review 13

    /// Review 13 finding 1. One copy's repair gives the other a good file,
    /// then the app is killed before the engine's follow-up writes. The
    /// other photo is then deleted and comes back. It must point at the
    /// good file throughout, never at the damaged one.
    func testSharedRepairSurvivesAKillBeforeTheFollowUp() async throws {
        FakeBucket.with { $0.objects[self.path(self.primary)] = self.damaged }
        flagged("a")
        flagged("b")
        let start = try XCTUnwrap(index.record(for: "a"))
        let stored = try await blobStore(withIdentity: false)
            .store(plaintextURL: photo, record: start, forceUpload: true)
        XCTAssertEqual(stored.uuid, alternate(1))
        var up = start
        up.state = .uploaded
        up.uuid = stored.uuid
        up.byteSize = stored.encryptedBytes
        up.ciphertextHash = stored.ciphertextHash
        up.lastError = nil
        up.journaled = false
        try index.recordUpload(up, exportedAsHidden: false, contentChecked: true)
        // Killed here: repointTwins and updateTwinHashes never run.
        index = try BackupIndex(directory: dir.appendingPathComponent("index"))

        index.markDeleted("b", at: Date())
        XCTAssertEqual(index.record(for: "b")?.uuid, alternate(1), "the tombstone")
        XCTAssertEqual(index.record(for: "b")?.ciphertextHash, stored.ciphertextHash)
        index.resurrect("b")
        let back = try XCTUnwrap(index.record(for: "b"))
        XCTAssertEqual(back.uuid, alternate(1), "back from deletion")
        XCTAssertTrue(index.unjournaledRecords().contains { $0.localIdentifier == "b" && $0.uuid == alternate(1) },
                      "the move reaches the next journal")
    }

    /// Review 13 finding 2. A phone with only public keys, on storage that
    /// won't overwrite, repairs one photo, and is killed after each upload
    /// before recording it. Every restart must recognise its own earlier
    /// copy instead of using up another name.
    func testRepeatedlyInterruptedRepairKeepsItsFirstCopy() async throws {
        FakeBucket.with { $0.objects[self.path(self.primary)] = self.damaged }
        flagged("a")
        for attempt in 1...10 {
            index = try BackupIndex(directory: dir.appendingPathComponent("index"))   // a restart
            let start = try XCTUnwrap(index.record(for: "a"))
            let stored = try await blobStore(withIdentity: false)
                .store(plaintextURL: photo, record: start, forceUpload: true)
            XCTAssertEqual(stored.uuid, alternate(1), "attempt \(attempt)")
            // Killed before recordUpload.
        }
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(alternate(1))], "one copy only")
    }

    /// A repair that stores a good file must move every photo already
    /// pointing at the old one in the same step as it records itself: a kill
    /// right after recording must not leave them on the bad file, as nothing
    /// would move them later. Under a new name (storage won't overwrite), and
    /// in place (it will, and the file's ciphertext changes).
    func testRecordingARepairUnderANewNameMovesItsTwins() async throws {
        try await assertRecordingMovesTwins(overwrites: false)
    }

    func testRecordingARepairInPlaceUpdatesItsTwins() async throws {
        try await assertRecordingMovesTwins(overwrites: true)
    }

    private func assertRecordingMovesTwins(overwrites: Bool) async throws {
        FakeBucket.reset()
        FakeBucket.with { $0.objects[self.path(self.primary)] = self.damaged; $0.allowOverwrite = overwrites }
        flagged("a")
        flagged("t")
        index.markDeleted("t", at: Date())   // a deleted copy: settled, so nothing flags it
        let start = try XCTUnwrap(index.record(for: "a"))
        let stored = try await blobStore(withIdentity: true)
            .store(plaintextURL: photo, record: start, forceUpload: true)
        XCTAssertEqual(stored.uuid, overwrites ? primary : alternate(1))
        var up = start
        up.state = .uploaded
        up.uuid = stored.uuid
        up.byteSize = stored.encryptedBytes
        up.ciphertextHash = stored.ciphertextHash
        up.lastError = nil
        up.journaled = false
        // What the engine records, in one call.
        try index.recordUpload(up, exportedAsHidden: false, contentChecked: true,
                               movedFrom: stored.replacedUUID, rewroteBlob: !stored.alreadyPresent)
        index = try BackupIndex(directory: dir.appendingPathComponent("index"))   // killed here

        let twin = try XCTUnwrap(index.record(for: "t"))
        let store = overwrites ? "overwriting" : "append-only"
        XCTAssertEqual(twin.uuid, stored.uuid, store)
        XCTAssertEqual(twin.ciphertextHash, stored.ciphertextHash, store)
        XCTAssertEqual(twin.byteSize, stored.encryptedBytes, store)
        XCTAssertTrue(index.unjournaledRecords().contains { $0.localIdentifier == "t" && $0.uuid == stored.uuid },
                      "\(store): the move reaches the next journal")
    }
}

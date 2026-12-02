import XCTest
@testable import SnapSiphon

/// Whole repositories on nanos3: blobs, journals and checkpoints written by
/// the app's own code, then left in place with the exported restore script,
/// for tools/live/check-live-restores.py to restore over real HTTPS after the
/// suite (test-plan restore steps 4–9).
final class LiveRepositoryTests: LiveTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suite = "live-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func phone(_ name: String, credential: String = "live.rw",
                       limits: UploadLimits = UploadLimits()) throws -> LivePhone {
        let folder = dir.appendingPathComponent("phone-\(name)", isDirectory: true)
        return try LivePhone(folder, makeClient: { self.client(credential, limits: limits, ledger: $0) },
                             identity: identity, salt: salt, instanceID: "phone-\(name)", defaults: defaults)
    }

    // MARK: Restore fixtures

    private struct Item: Encodable { let name: String; let original: String }
    private struct Manifest: Encodable {
        let name: String
        /// Restored by a plain run.
        let normal: [Item]
        /// Also restored with --all.
        let deleted: [Item]
        /// Expected to fail (tampered objects), by name.
        let tampered: [String]
        /// Which checks to run: "full" runs every restore step.
        let checks: [String]
    }

    /// Where originals live until the restores run: outside this test's
    /// folder, which is removed when it ends.
    private func fixtureFolder(_ name: String) throws -> URL {
        let folder = URL(fileURLWithPath: env.dir).appendingPathComponent("restores/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("originals"),
                                                withIntermediateDirectories: true)
        return folder
    }

    private func original(_ fixture: URL, _ name: String, mebibytes: Int = 0, bytes: Int64? = nil) throws -> URL {
        let file = try randomFile(mebibytes: mebibytes, bytes: bytes)
        let target = fixture.appendingPathComponent("originals/\(name)")
        try FileManager.default.moveItem(at: file, to: target)
        return target
    }

    private func save(_ fixture: URL, phone: LivePhone, credential: String = "live.rw",
                      normal: [(String, URL)], deleted: [(String, URL)] = [],
                      tampered: [String] = [], checks: [String]) throws {
        let script = phone.restoreScript(credentials: credentials(credential))
        try script.write(to: fixture.appendingPathComponent("restore.py"), atomically: true, encoding: .utf8)
        func items(_ list: [(String, URL)]) -> [Item] {
            list.map { Item(name: $0.0, original: "originals/\($0.1.lastPathComponent)") }
        }
        let manifest = Manifest(name: fixture.lastPathComponent, normal: items(normal), deleted: items(deleted),
                                tampered: tampered, checks: checks)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        try encoder.encode(manifest).write(to: fixture.appendingPathComponent("manifest.json"))
    }

    // MARK: Tests

    /// The test plan's set, minus PhotoKit: regular files, a large file with
    /// several parts (one of whose Complete replies is lost), duplicates,
    /// two files with the same name, and a deleted one.
    func testFullRepositoryForRestore() async throws {
        let fixture = try fixtureFolder("main")
        let p = try phone("main")
        try await p.start()

        let a = try original(fixture, "a.jpg", bytes: 300_000)
        let b = try original(fixture, "b.heic", bytes: 700_001)
        let big = try original(fixture, "big.mov", mebibytes: 70)
        let several = try original(fixture, "several.mov", mebibytes: 140)
        let dup = try original(fixture, "dup.jpg", bytes: 400_000)
        let same1 = try original(fixture, "same-1.jpg", bytes: 250_000)
        let same2 = try original(fixture, "same-2.jpg", bytes: 260_000)
        let gone = try original(fixture, "gone.jpg", bytes: 123_456)

        try await p.backUp(a, id: "A/L0/001", filename: "IMG_0100.JPG")
        try await p.backUp(b, id: "B/L0/001", filename: "IMG_0101.HEIC")
        try await proxy.set([ProxyRule(op: "complete", times: 1, action: "lose_reply")])
        try await p.backUp(big, id: "BIG/L0/001", filename: "IMG_0102.MOV", media: .video)
        try await proxy.set([])
        try await p.backUp(several, id: "SEV/L0/001", filename: "IMG_0103.MOV", media: .video)
        let dup1 = try await p.backUp(dup, id: "DUP1/L0/001", filename: "IMG_0104.JPG")
        let dup2 = try await p.backUp(dup, id: "DUP2/L0/001", filename: "IMG_0105.JPG")
        try await p.backUp(same1, id: "SAME1/L0/001", filename: "IMG_0001.JPG")
        try await p.backUp(same2, id: "SAME2/L0/001", filename: "IMG_0001.JPG")
        try await p.backUp(gone, id: "GONE/L0/001", filename: "IMG_0106.JPG")
        try await p.flush()

        // Duplicates are two items sharing one object, uploaded once.
        XCTAssertEqual(dup1.uuid, dup2.uuid)
        XCTAssertTrue(dup2.alreadyPresent)
        let dupWrites = try await ops(for: blobKey(dup1.uuid)).filter { $0 == "put" }
        XCTAssertEqual(dupWrites.count, 1, "the duplicate's file was sent once")
        let stored = try await blobs()
        XCTAssertEqual(stored.count, 8, "nine files, one shared: \(stored.keys.sorted())")

        // Deleted in Photos: kept, marked deleted in the next journal.
        p.index.markDeleted("GONE/L0/001", at: Date())
        try await p.flush()
        let meta = try await objects().keys.filter { $0.contains("/checkpoints/") }.sorted()
        XCTAssertEqual(meta.count, 3, "a checkpoint and two journals: \(meta)")
        try await assertNoPendingUploads()

        try save(fixture, phone: p,
                 normal: [("IMG_0100.JPG", a), ("IMG_0101.HEIC", b), ("IMG_0102.MOV", big),
                          ("IMG_0103.MOV", several), ("IMG_0104.JPG", dup), ("IMG_0105.JPG", dup),
                          ("IMG_0001.JPG", same1), ("IMG_0001.JPG", same2)],
                 deleted: [("IMG_0106.JPG", gone)], checks: ["full"])
    }

    /// One stored object is changed after the backup. The restore must
    /// reject that file and restore the rest.
    func testTamperedObjectForRestore() async throws {
        let fixture = try fixtureFolder("tampered")
        let p = try phone("tampered")
        try await p.start()
        let files = try (1...3).map { try original(fixture, "t\($0).jpg", bytes: 200_000 + Int64($0)) }
        var victim = ""
        for (i, f) in files.enumerated() {
            let s = try await p.backUp(f, id: "T\(i)/L0/001", filename: "IMG_T\(i).JPG")
            if i == 1 { victim = blobKey(s.uuid) }
        }
        try await p.flush()

        // Flip one byte in the middle of the stored ciphertext, straight on
        // the server with the read-write key.
        let blob = dir.appendingPathComponent("victim.age")
        let inspect = inspector()
        try await inspect.getObject(key: victim, to: blob)
        var data = try Data(contentsOf: blob)
        data[data.count / 2] ^= 0x40
        try data.write(to: blob)
        try await inspect.putObject(fileURL: blob, key: victim, contentType: "application/age")

        try save(fixture, phone: p, normal: [("IMG_T0.JPG", files[0]), ("IMG_T2.JPG", files[2])],
                 tampered: ["IMG_T1.JPG"], checks: ["tamper"])
    }

    /// The bucket refuses every overwrite and delete, whoever asks. Backups
    /// and restores still work, and a stored file that's damaged goes under
    /// another name instead of being replaced.
    func testAppendOnlyBucket() async throws {
        let fixture = try fixtureFolder("appendbucket")
        let p = try phone("appendbucket", credential: "appendbucket.rw")
        try await p.start()
        let a = try original(fixture, "a.jpg", bytes: 222_222)
        let big = try original(fixture, "big.mov", mebibytes: 66)
        let first = try await p.backUp(a, id: "A/L0/001", filename: "IMG_A.JPG")
        try await p.backUp(big, id: "BIG/L0/001", filename: "IMG_BIG.MOV", media: .video)
        try await p.flush()

        // The server refuses deletes and overwrites, even with this key.
        let inspect = inspector(bucket: "appendbucket")
        let key = blobKey(first.uuid)
        let deleteError = await failure { try await inspect.deleteObject(key: key) }
        XCTAssertNotNil(deleteError)
        let junk = dir.appendingPathComponent("junk")
        try Data("junk".utf8).write(to: junk)
        let overwriteError = await failure {
            try await inspect.putObject(fileURL: junk, key: key, contentType: "application/age")
        }
        XCTAssertNotNil(overwriteError)
        try await assertDecrypts(key: key, to: a, bucket: "appendbucket")

        // Junk already at a new file's address (as if a damaged object): the
        // file goes under another name, and nothing is overwritten.
        let c = try original(fixture, "c.jpg", bytes: 111_111)
        let cName = try blobName(c)
        try await inspect.putObject(fileURL: junk, key: blobKey(cName), contentType: "application/age")
        let stored = try await p.backUp(c, id: "C/L0/001", filename: "IMG_C.JPG", flagged: true)
        XCTAssertNotEqual(stored.uuid, cName, "an alternate name")
        XCTAssertEqual(stored.replacedUUID, cName)
        try await assertDecrypts(key: blobKey(stored.uuid), to: c, bucket: "appendbucket")
        try await p.flush()
        try await assertNoPendingUploads(bucket: "appendbucket")

        try save(fixture, phone: p, credential: "appendbucket.rw",
                 normal: [("IMG_A.JPG", a), ("IMG_BIG.MOV", big), ("IMG_C.JPG", c)], checks: ["basic"])
    }

    /// A second phone with the saved key takes over: it uploads nothing it
    /// finds already stored, and the first phone can't write any more.
    func testTakeOverFromASecondPhone() async throws {
        let fixture = try fixtureFolder("takeover")
        let first = try phone("first")
        try await first.start()
        let a = try original(fixture, "a.jpg", bytes: 333_333)
        let b = try original(fixture, "b.mov", mebibytes: 66)
        try await first.backUp(a, id: "A/L0/001", filename: "IMG_A.JPG")
        try await first.backUp(b, id: "B/L0/001", filename: "IMG_B.MOV", media: .video)
        try await first.flush()

        let second = try phone("second")
        try await second.takeOver()
        XCTAssertEqual(Set(second.index.allUploaded().map(\.localIdentifier)), ["A/L0/001", "B/L0/001"])
        try await proxy.clear()
        // Its own copies of the same photos are found, not sent again.
        let again = try await second.backUp(b, id: "B/L0/001", filename: "IMG_B.MOV", media: .video)
        XCTAssertTrue(again.alreadyPresent)
        let c = try original(fixture, "c.jpg", bytes: 444_444)
        try await second.backUp(c, id: "C/L0/001", filename: "IMG_C.JPG")
        try await second.flush()
        let sent = try await proxy.log().filter { ["put", "create", "part"].contains($0.op) && $0.path.contains("/objects/") }
        XCTAssertEqual(sent.count, 1, "only the new photo's file: \(sent)")

        // The first phone is now behind and must not write.
        let d = try original(fixture, "d.jpg", bytes: 555_555)
        try await first.backUp(d, id: "D/L0/001", filename: "IMG_D.JPG")
        let error = await failure { try await first.flush() }
        XCTAssertNotNil(error, "the old phone can't commit after a take-over")

        try save(fixture, phone: second, normal: [("IMG_A.JPG", a), ("IMG_B.MOV", b), ("IMG_C.JPG", c)],
                 checks: ["basic"])
    }

    /// The repair half of Verify: one stored file is missing and another is
    /// the wrong size. Verify (engine code, not run here: see
    /// LiveEngineTests) re-queues them with its marker, and the next backup
    /// sends them again: the missing one under its name, the wrong-size one
    /// replaced in place where storage allows it.
    func testRepairOfMissingAndWrongSizeObjects() async throws {
        let fixture = try fixtureFolder("repaired")
        let p = try phone("repair")
        try await p.start()
        let a = try original(fixture, "a.jpg", bytes: 210_000)
        let b = try original(fixture, "b.mov", mebibytes: 66)
        let first = try await p.backUp(a, id: "A/L0/001", filename: "IMG_A.JPG")
        let second = try await p.backUp(b, id: "B/L0/001", filename: "IMG_B.MOV", media: .video)
        try await p.flush()

        let inspect = inspector()
        try await inspect.deleteObject(key: blobKey(first.uuid))
        let junk = dir.appendingPathComponent("junk")
        try Data(repeating: 9, count: 4096).write(to: junk)
        try await inspect.putObject(fileURL: junk, key: blobKey(second.uuid), contentType: "application/age")

        let repairedA = try await p.backUp(a, id: "A/L0/001", filename: "IMG_A.JPG", flagged: true)
        let repairedB = try await p.backUp(b, id: "B/L0/001", filename: "IMG_B.MOV", media: .video, flagged: true)
        XCTAssertEqual(repairedA.uuid, first.uuid)
        XCTAssertEqual(repairedB.uuid, second.uuid, "replaced in place")
        XCTAssertFalse(repairedA.alreadyPresent)
        XCTAssertFalse(repairedB.alreadyPresent)
        try await p.flush()
        let sizes = try await blobs()
        XCTAssertEqual(sizes[blobKey(second.uuid)], repairedB.encryptedBytes, "the right size again")
        try await assertDecrypts(key: blobKey(first.uuid), to: a)
        try await assertDecrypts(key: blobKey(second.uuid), to: b)
        try await assertNoPendingUploads()
        try save(fixture, phone: p, normal: [("IMG_A.JPG", a), ("IMG_B.MOV", b)], checks: ["basic"])
    }

    /// Opt-in: a multi-GB file restored by the script too.
    func testMultiGigabyteRestore() async throws {
        guard env.large else { throw XCTSkip("Set LIVE_LARGE=1 for the multi-GB case") }
        let fixture = try fixtureFolder("large")
        let p = try phone("large")
        try await p.start()
        let huge = try original(fixture, "huge.mov", mebibytes: 3 * 1024 + 7)
        try await p.backUp(huge, id: "H/L0/001", filename: "IMG_HUGE.MOV", media: .video)
        try await p.flush()
        try await assertNoPendingUploads()
        try save(fixture, phone: p, normal: [("IMG_HUGE.MOV", huge)], checks: ["basic"])
    }
}

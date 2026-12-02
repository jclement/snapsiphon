import Combine
import Photos
import XCTest
@testable import SnapSiphon

/// The whole app engine against nanos3: photos and videos added to the
/// simulator's real Photos library (made by tools/live/make-media.sh), then
/// Back Up Now, Verify, Pause and Resume, cleanup and the restore-script
/// export, exactly as the app's buttons call them.
///
/// One BackupEngine is shared by these tests, which run in order. It uses
/// the test host's own keychain, settings and index, on the throwaway ss-live
/// simulator. Each test starts a new folder in the bucket, and sets the date
/// filter so only the photos it adds are in scope.
///
/// What can't be done here: deleting a photo from Photos asks the user with
/// a system alert that a unit test can't answer. Cleanup tests mark a row
/// deleted (backdated past the waiting period) through a second connection to
/// the engine's own index instead.
final class LiveEngineTests: LiveTestCase {
    private static var shared: BackupEngine?
    private var engine: BackupEngine { Self.shared! }
    private var phases: [BackupEngine.Phase] = []
    private var watch: AnyCancellable?
    private var media: URL { URL(fileURLWithPath: env.dir).appendingPathComponent("media") }

    override func setUp() async throws {
        try await super.setUp()
        guard FileManager.default.fileExists(atPath: media.appendingPathComponent("big.mov").path) else {
            throw XCTSkip("No test media: run through tools/live/run.sh")
        }
        // Never request it: the system prompt can't be answered from a unit
        // test, and the engine would wait on it for ever.
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized else {
            throw XCTSkip("The app doesn't have full Photos access on this simulator (status \(status.rawValue)); "
                          + "`simctl privacy grant photos` didn't take effect")
        }
        if Self.shared == nil { Self.shared = BackupEngine() }
        watch = engine.$phase.sink { [weak self] in self?.phases.append($0) }
        var settings = engine.settings
        settings.wifiOnly = false              // the simulator has no Wi-Fi interface
        settings.pauseOnLowBattery = false     // nor a battery
        settings.keepScreenOnWhileUploading = false
        settings.parallelUploads = 2
        settings.singlePutUploads = false
        settings.propagateDeletes = false
        engine.settings = settings
    }

    override func tearDown() async throws {
        watch = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    /// Points the engine at a new folder with a fresh index, and limits it to
    /// photos added from now on.
    private func newDestination(_ credential: String = "live.rw", folder: String) throws {
        prefix = "e/\(folder)-\(UUID().uuidString.prefix(8))"
        engine.s3Config = config(credential)
        try engine.saveCredentials(accessKeyID: credentials(credential).accessKeyID,
                                   secret: credentials(credential).secretAccessKey, sessionToken: nil)
        engine.noteDestinationChanged()
        if case .failure(let error) = engine.resetIndex() { throw error }
        engine.settings.backupCutoff = Date()
    }

    /// Adds a file to Photos as a new item, named as given. Returns its id.
    @discardableResult
    private func addToLibrary(_ source: String, as name: String, video: Bool = false) async throws -> String {
        // From the app's own folder, which Photos can always read.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try FileManager.default.copyItem(at: media.appendingPathComponent(source), to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        var id = ""
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            request.addResource(with: video ? .video : .photo, fileURL: copy, options: options)
            request.creationDate = Date().addingTimeInterval(1)
            id = request.placeholderForCreatedAsset?.localIdentifier ?? ""
        }
        return id
    }

    /// Back Up Now, then waits for the run and its end-of-run commit.
    private func backUpNow(file: StaticString = #filePath, line: UInt = #line) async throws {
        phases = []
        engine.backUpNow()
        try await waitForRunEnd(file: file, line: line)
    }

    private func waitForRunEnd(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("the backup finishes", seconds: 900, file: file, line: line) {
            self.phases.contains { $0 == .running || $0 == .scanning } && !self.engine.phase.isActive
        }
        if case .failed(let reason) = engine.phase { XCTFail("Backup failed: \(reason)", file: file, line: line) }
        XCTAssertEqual(engine.phase, .finished, "\(engine.log.suffix(5).map(\.message))", file: file, line: line)
        let committed = await engine.flushJournal()
        XCTAssertTrue(committed, "end-of-run commit", file: file, line: line)
    }

    private func verify() async -> String {
        await engine.verifyBackups()
        return engine.verifyStatus ?? ""
    }

    /// A second connection to the engine's own index, for state a unit test
    /// can't reach through Photos.
    private func engineIndex() throws -> BackupIndex {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        return try BackupIndex(directory: support.appendingPathComponent("SnapSiphon", isDirectory: true))
    }

    private func identityFromKeychain() throws -> Age.Identity {
        try Age.Identity(bech32: XCTUnwrap(engine.keyManager.exportSecret()))
    }

    private func assertDecryptsWithEngineKey(_ key: String, to original: URL, bucket: String = "live",
                                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let blob = dir.appendingPathComponent("\(UUID().uuidString).age")
        let plain = dir.appendingPathComponent(UUID().uuidString)
        try await inspector(bucket: bucket).getObject(key: key, to: blob)
        try Age.decryptFile(at: blob, to: plain, identity: try identityFromKeychain())
        XCTAssertEqual(try Self.sha256(plain), try Self.sha256(original), key, file: file, line: line)
    }

    private func record(named name: String) throws -> AssetRecord {
        try XCTUnwrap(engineIndex().allUploaded().first { $0.filename == name }, name)
    }

    // MARK: Tests

    /// The test set backs up with no failures, the duplicates share one
    /// stored file, the large video uses multipart, Verify passes and a
    /// second backup sends nothing. The exported script is kept for the
    /// restores after the suite.
    func test1BackUpVerifyAndBackUpAgain() async throws {
        try newDestination(folder: "main")
        try await addToLibrary("a.jpg", as: "IMG_1000.JPG")
        try await addToLibrary("b.heic", as: "IMG_1001.HEIC")
        try await addToLibrary("dup.jpg", as: "IMG_1002.JPG")
        try await addToLibrary("dup.jpg", as: "IMG_1003.JPG")
        try await addToLibrary("same-1.jpg", as: "IMG_SAME.JPG")
        try await addToLibrary("same-2.jpg", as: "IMG_SAME.JPG")
        try await addToLibrary("clip.mov", as: "IMG_1004.MOV", video: true)
        try await addToLibrary("big.mov", as: "IMG_1005.MOV", video: true)

        try await backUpNow()
        XCTAssertEqual(engine.counts.uploaded, 8, "\(engine.log.suffix(8).map(\.message))")
        XCTAssertEqual(engine.counts.failed, 0)
        let stored = try await blobs()
        XCTAssertEqual(stored.count, 7, "the duplicates share one file")
        let big = try record(named: "IMG_1005.MOV")
        let bigOps = try await ops(for: blobKey(big.uuid))
        XCTAssertTrue(bigOps.contains("create") && bigOps.contains("complete"), "multipart: \(bigOps)")
        let dupWrites = try await ops(for: blobKey(try record(named: "IMG_1002.JPG").uuid)).filter { $0 == "put" }
        XCTAssertEqual(dupWrites.count, 1, "the duplicate was uploaded once")
        try await assertDecryptsWithEngineKey(blobKey(big.uuid), to: media.appendingPathComponent("big.mov"))
        try await assertNoPendingUploads()
        let status = await verify()
        XCTAssertTrue(status.hasPrefix("✓"), status)

        try await proxy.clear()
        try await backUpNow()
        let sent = try await proxy.log().filter { $0.path.contains("/objects/") && ["put", "create", "part"].contains($0.op) }
        XCTAssertEqual(sent.count, 0, "a second backup uploads nothing: \(sent)")

        // The script the app exports, for check-live-restores.py.
        let exported = await engine.buildRestoreScript(includeSecrets: true)
        let script = try XCTUnwrap(exported)
        let fixture = URL(fileURLWithPath: env.dir).appendingPathComponent("restores/engine")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        try script.write(to: fixture.appendingPathComponent("restore.py"), atomically: true, encoding: .utf8)
        func item(_ name: String, _ source: String) -> [String: String] {
            ["name": name, "original": "../../media/\(source)"]
        }
        let manifest: [String: Any] = [
            "name": "engine", "deleted": [], "tampered": [], "checks": ["basic"],
            "normal": [item("IMG_1000.JPG", "a.jpg"), item("IMG_1001.HEIC", "b.heic"),
                       item("IMG_1002.JPG", "dup.jpg"), item("IMG_1003.JPG", "dup.jpg"),
                       item("IMG_SAME.JPG", "same-1.jpg"), item("IMG_SAME.JPG", "same-2.jpg"),
                       item("IMG_1004.MOV", "clip.mov"), item("IMG_1005.MOV", "big.mov")],
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted)
            .write(to: fixture.appendingPathComponent("manifest.json"))
    }

    /// One stored file goes missing and another is the wrong size. Verify
    /// finds both, and the next backup repairs them.
    func test2VerifyFindsDamageAndTheNextBackupRepairsIt() async throws {
        try newDestination(folder: "verify")
        try await addToLibrary("a.jpg", as: "IMG_2000.JPG")
        try await addToLibrary("clip.mov", as: "IMG_2001.MOV", video: true)
        try await addToLibrary("b.heic", as: "IMG_2002.HEIC")
        try await backUpNow()
        let got1 = await verify().hasPrefix("✓")
        XCTAssertTrue(got1)

        let missing = blobKey(try record(named: "IMG_2000.JPG").uuid)
        let wrong = blobKey(try record(named: "IMG_2001.MOV").uuid)
        let inspect = inspector()
        try await inspect.deleteObject(key: missing)
        let junk = dir.appendingPathComponent("junk")
        try Data(repeating: 7, count: 1000).write(to: junk)
        try await inspect.putObject(fileURL: junk, key: wrong, contentType: "application/age")

        let status = await verify()
        XCTAssertTrue(status.contains("1 missing") && status.contains("1 wrong size"), status)
        try await backUpNow()
        let got2 = await verify().hasPrefix("✓")
        XCTAssertTrue(got2)
        let now = try await blobs()
        XCTAssertNotNil(now[blobKey(try record(named: "IMG_2000.JPG").uuid)])
        try await assertDecryptsWithEngineKey(blobKey(try record(named: "IMG_2000.JPG").uuid),
                                              to: media.appendingPathComponent("a.jpg"))
        try await assertDecryptsWithEngineKey(blobKey(try record(named: "IMG_2001.MOV").uuid),
                                              to: media.appendingPathComponent("clip.mov"))
        try await assertNoPendingUploads()
    }

    /// Cleanup on storage that can delete: a deleted item past the waiting
    /// period is freed, and a shared file is kept while a duplicate needs it.
    func test3CleanupWhereStorageCanDelete() async throws {
        try newDestination(folder: "purge")
        try await addToLibrary("a.jpg", as: "IMG_3000.JPG")
        try await addToLibrary("dup.jpg", as: "IMG_3001.JPG")
        try await addToLibrary("dup.jpg", as: "IMG_3002.JPG")
        try await backUpNow()
        let a = try record(named: "IMG_3000.JPG"), dup = try record(named: "IMG_3001.JPG")

        engine.settings.propagateDeletes = true
        let longAgo = Date().addingTimeInterval(-60 * 86_400)
        let index = try engineIndex()
        index.markDeleted(a.localIdentifier, at: longAgo)
        index.markDeleted(dup.localIdentifier, at: longAgo)
        _ = await engine.flushJournal()
        await engine.garbageCollectNow()
        XCTAssertTrue(engine.gcStatus?.hasPrefix("✓ freed 2") == true, engine.gcStatus ?? "")
        let left = try await blobs()
        XCTAssertNil(left[blobKey(a.uuid)], "freed")
        XCTAssertNotNil(left[blobKey(dup.uuid)], "kept: the other duplicate still needs it")
        let got3 = await verify().hasPrefix("✓")
        XCTAssertTrue(got3)
        engine.settings.propagateDeletes = false
    }

    /// Cleanup with a key that can't delete: nothing is lost, the backup
    /// still verifies, and the item stays waiting.
    func test4CleanupWhereStorageCannotDelete() async throws {
        try newDestination("live.append", folder: "nodelete")
        try await addToLibrary("a.jpg", as: "IMG_4000.JPG")
        try await addToLibrary("b.heic", as: "IMG_4001.HEIC")
        try await backUpNow()
        let a = try record(named: "IMG_4000.JPG")

        engine.settings.propagateDeletes = true
        try engineIndex().markDeleted(a.localIdentifier, at: Date().addingTimeInterval(-60 * 86_400))
        _ = await engine.flushJournal()
        await engine.garbageCollectNow()
        XCTAssertTrue(engine.gcStatus?.contains("1 blocked") == true, engine.gcStatus ?? "")
        let left = try await blobs()
        XCTAssertNotNil(left[blobKey(a.uuid)], "still stored")
        try await assertDecryptsWithEngineKey(blobKey(a.uuid), to: media.appendingPathComponent("a.jpg"))
        let got4 = await verify().hasPrefix("✓")
        XCTAssertTrue(got4)
        engine.settings.propagateDeletes = false
    }

    /// The test plan's switching steps at real sizes: pause during a
    /// multipart upload, turn the one-piece setting on and resume; then pause
    /// during a single PUT, turn it off and resume. Each time one good copy
    /// is stored, nothing unfinished is left, and changing the setting writes
    /// nothing to storage by itself.
    func test5SwitchingUploadMethodWhilePaused() async throws {
        try newDestination(folder: "switch")
        engine.settings.parallelUploads = 1
        for (source, name, startInOnePiece) in [("switch-1.mov", "IMG_5000.MOV", false),
                                                 ("switch-2.mov", "IMG_5001.MOV", true)] {
            engine.settings.backupCutoff = Date()
            engine.settings.singlePutUploads = startInOnePiece
            try await addToLibrary(source, as: name, video: true)
            try await proxy.set([ProxyRule(op: startInOnePiece ? "put" : "part", minBytes: 1 << 20,
                                           action: "slow", bytesPerSec: 8_000_000)])
            phases = []
            engine.backUpNow()
            try await waitUntil("partway through \(name)", seconds: 300) {
                (self.engine.uploadLanes.compactMap { $0 }.first { $0.filename == name }?.progress ?? 0) > 0.2
            }
            engine.pause()
            try await waitUntil("paused", seconds: 60) { self.engine.phase == .paused }
            try await Task.sleep(nanoseconds: 2_000_000_000)   // let the cancelled run unwind

            let before = try await proxy.log().count
            engine.settings.singlePutUploads = !startInOnePiece
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let afterToggle = try await proxy.log().dropFirst(before)
            XCTAssertTrue(afterToggle.isEmpty, "the setting alone writes nothing: \(Array(afterToggle))")

            try await proxy.set([])
            phases = []
            engine.resume()
            try await waitForRunEnd()
            let r = try record(named: name)
            let ops = try await self.ops(for: blobKey(r.uuid))
            if startInOnePiece {
                XCTAssertTrue(ops.contains("complete"), "\(name) finished with multipart: \(ops)")
            } else {
                XCTAssertTrue(ops.last == "put" || ops.contains("head"), "\(name) finished with a PUT: \(ops)")
                XCTAssertFalse(ops.drop(while: { $0 != "abort" }).contains("create"), "\(name): \(ops)")
            }
            try await assertDecryptsWithEngineKey(blobKey(r.uuid), to: media.appendingPathComponent(source))
            try await assertNoPendingUploads(name)
            let got5 = try await blobs().count
            XCTAssertEqual(got5, startInOnePiece ? 2 : 1, "one copy each")
        }
        let got6 = await verify().hasPrefix("✓")
        XCTAssertTrue(got6)
        engine.settings.parallelUploads = 2
        engine.settings.singlePutUploads = false
    }
}

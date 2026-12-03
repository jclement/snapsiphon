import XCTest
@testable import SnapSiphon

/// The check that backs up the original clip of Live Photos stored with
/// their edited clip by 1.0.3 and earlier. Photos is stood in for: the check
/// only sees what `PhotoLibrary.liveClips` and `hashOriginalClip` report.
final class OriginalClipsTests: XCTestCase {
    private var dir: URL!
    private var index: BackupIndex!

    /// A Live Photo as Photos has it now.
    struct Photo {
        var name: String                 // the original clip's file name
        var renders: [String] = []       // edited clips' file names
        var original: String?            // the original clip's content; nil = can't be read
    }
    private var library: [String: Photo] = [:]
    /// In scope under the current settings; nil = every photo in `library`.
    private var eligible: Set<String>?
    private var looked: [String] = []
    private var hashed: [String] = []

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

    /// A clip row as 1.0.3 left it: uploaded, holding `content`, under the
    /// file name it was exported with.
    @discardableResult
    private func storedClip(_ photo: String, holding content: String, name: String? = nil) -> AssetRecord {
        let record = AssetRecord(
            localIdentifier: AssetRecord.liveMotionIdentifier(for: photo), uuid: "blob-\(content)",
            state: .uploaded, mediaType: .other, filename: name ?? "\(photo).MOV", byteSize: 10,
            createdAt: nil, uploadedAt: Date(), lastError: nil, plaintextHash: hash(content),
            ciphertextHash: "c-\(content)", journaled: true)
        index.upsert(record)
        return record
    }

    @discardableResult
    private func check(maxLooks: Int = 500, maxHashes: Int = 20,
                       go: @escaping () async -> Bool = { true }) async -> OriginalClips.Outcome {
        await OriginalClips.check(
            index, eligible: eligible ?? Set(library.keys), maxLooks: maxLooks, maxHashes: maxHashes,
            shouldContinue: go,
            clips: { id in
                self.looked.append(id)
                guard let photo = self.library[id] else { return nil }
                return OriginalClips.Clips(originalName: photo.name, renderNames: photo.renders)
            },
            hashOriginal: { id in
                self.hashed.append(id)
                return self.library[id]?.original.map(self.hash)
            })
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

    // MARK: Deciding

    func testNamesDecideWithoutReading() async {
        storedClip("plain", holding: "original of plain", name: "IMG_1.MOV")
        storedClip("edited", holding: "rendered", name: "FullSizeRender.mov")
        library = [
            "plain": Photo(name: "IMG_1.MOV", original: "original of plain"),
            "edited": Photo(name: "IMG_2.MOV", renders: ["FullSizeRender.mov"], original: "original of edited"),
        ]
        let outcome = await check()
        XCTAssertEqual(outcome, OriginalClips.Outcome(queued: 1, checked: 1, left: 0))
        XCTAssertEqual(state("plain"), .uploaded)
        XCTAssertEqual(state("edited"), .pending)
        XCTAssertEqual(index.record(for: "edited#live")?.lastError, OriginalClips.queueReason)
        XCTAssertEqual(hashed, [], "names were enough")
        XCTAssertTrue(index.hasStoredCopy("edited#live"),
                      "checkpoints keep listing the edited clip until the original is stored")
    }

    /// Review 13 finding 3: 1.0.3 stored the edited clip, then the edit was
    /// reverted. Photos now shows no edit, but the stored clip is still the
    /// rendered one, so it must be queued.
    func testRevertedEditIsStillQueued() async {
        storedClip("reverted", holding: "rendered", name: "FullSizeRender.mov")
        library = ["reverted": Photo(name: "IMG_3.MOV", renders: [], original: "original")]
        let outcome = await check()
        XCTAssertEqual(outcome.queued, 1)
        XCTAssertEqual(state("reverted"), .pending)
    }

    /// When names can't decide, the original is read and compared.
    func testUnclearNamesAreSettledByHash() async {
        storedClip("same", holding: "original of same", name: "odd-name.mov")
        storedClip("differs", holding: "something else", name: "odd-name.mov")
        storedClip("shared", holding: "original of shared", name: "IMG_4.MOV")   // a render has the same name
        library = [
            "same": Photo(name: "IMG_5.MOV", original: "original of same"),
            "differs": Photo(name: "IMG_6.MOV", original: "original of differs"),
            "shared": Photo(name: "IMG_4.MOV", renders: ["IMG_4.MOV"], original: "original of shared"),
        ]
        let outcome = await check()
        XCTAssertEqual(outcome, OriginalClips.Outcome(queued: 1, checked: 2, left: 0))
        XCTAssertEqual(state("same"), .uploaded)
        XCTAssertEqual(state("differs"), .pending)
        XCTAssertEqual(state("shared"), .uploaded)
        XCTAssertEqual(Set(hashed), ["same", "differs", "shared"])
    }

    /// No readable original (none in Photos, or reading it failed): left
    /// unchecked, and looked at again next run.
    func testNoReadableOriginalIsLeftForLater() async {
        storedClip("away", holding: "x", name: "odd.mov")
        storedClip("unreadable", holding: "y", name: "odd.mov")
        library = ["unreadable": Photo(name: "IMG_7.MOV", original: nil)]
        eligible = ["away", "unreadable"]
        let first = await check()
        XCTAssertEqual(first, OriginalClips.Outcome(queued: 0, checked: 0, left: 2))
        XCTAssertEqual(state("away"), .uploaded)
        XCTAssertEqual(state("unreadable"), .uploaded)
        library["away"] = Photo(name: "IMG_8.MOV", original: "z")
        library["unreadable"]?.original = "y"
        let second = await check()
        XCTAssertEqual(second, OriginalClips.Outcome(queued: 1, checked: 1, left: 0))
    }

    // MARK: Scope

    /// Review 13 finding 4: only clips whose photo is in scope now (the scan
    /// applies favorites, the cutoff date, Hidden and media types).
    func testOnlyClipsInScopeAreLookedAt() async {
        storedClip("inScope", holding: "rendered", name: "FullSizeRender.mov")
        storedClip("excluded", holding: "rendered too", name: "FullSizeRender.mov")
        library = [
            "inScope": Photo(name: "IMG_9.MOV", original: "a"),
            "excluded": Photo(name: "IMG_10.MOV", original: "b"),
        ]
        eligible = ["inScope"]
        let outcome = await check()
        XCTAssertEqual(outcome.queued, 1)
        XCTAssertEqual(looked, ["inScope"])
        XCTAssertEqual(state("excluded"), .uploaded, "never queued while out of scope")
    }

    /// Photos and videos aren't clips, and tombstones aren't uploaded.
    func testOnlyStoredClipsAreConsidered() async {
        index.upsert(AssetRecord(localIdentifier: "photo", uuid: "p", state: .uploaded, mediaType: .photo,
                                 filename: "p.HEIC", byteSize: 1, createdAt: nil, uploadedAt: Date(),
                                 lastError: nil, plaintextHash: hash("p")))
        storedClip("gone", holding: "rendered", name: "FullSizeRender.mov")
        index.markDeleted("gone#live", at: Date())
        library = ["photo": Photo(name: "x"), "gone": Photo(name: "y", original: "z")]
        let outcome = await check()
        XCTAssertEqual(outcome, OriginalClips.Outcome())
        XCTAssertEqual(looked, [])
    }

    // MARK: Never repeating

    func testNeverRepeats() async throws {
        storedClip("edited", holding: "rendered", name: "FullSizeRender.mov")
        storedClip("plain", holding: "original of plain", name: "IMG_11.MOV")
        library = [
            "edited": Photo(name: "IMG_12.MOV", renders: ["FullSizeRender.mov"], original: "original"),
            "plain": Photo(name: "IMG_11.MOV", original: "original of plain"),
        ]
        let first = await check()
        XCTAssertEqual(first.queued, 1)
        try upload("edited", original: "original")
        looked = []
        for _ in 0..<3 {
            let again = await check()
            XCTAssertEqual(again, OriginalClips.Outcome())
        }
        XCTAssertEqual(looked, [], "nothing is looked at again")
        XCTAssertEqual(index.record(for: "edited#live")?.uuid, "blob-original")
    }

    /// Clips uploaded from now on are the original already.
    func testNewUploadsAreNeverChecked() async throws {
        index.upsert(AssetRecord(localIdentifier: "new#live", uuid: "", state: .pending, mediaType: .other,
                                 filename: "", byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil))
        try upload("new", original: "original of new")
        library = ["new": Photo(name: "IMG_13.MOV", renders: ["FullSizeRender.mov"], original: "else")]
        let outcome = await check()
        XCTAssertEqual(outcome, OriginalClips.Outcome())
        XCTAssertEqual(looked, [])
    }

    // MARK: Review 13 finding 5: bounded, stoppable

    func testEachRunDoesABoundedAmount() async {
        for i in 0..<12 {
            storedClip("p\(i)", holding: "original \(i)", name: "odd.mov")
            library["p\(i)"] = Photo(name: "IMG_\(i).MOV", original: "original \(i)")
        }
        let first = await check(maxLooks: 10, maxHashes: 4)
        XCTAssertEqual(first, OriginalClips.Outcome(queued: 0, checked: 4, left: 8))
        XCTAssertEqual(hashed.count, 4)
        var runs = 1
        while index.uncheckedClips().count > 0 && runs < 10 {
            await check(maxLooks: 10, maxHashes: 4)
            runs += 1
        }
        XCTAssertEqual(runs, 3, "finished over later runs")
        XCTAssertEqual(hashed.count, 12, "each original read once")
    }

    /// Pause, or conditions that never come back: it stops before looking.
    func testStopsWhenTheRunCantContinue() async {
        storedClip("a", holding: "rendered", name: "FullSizeRender.mov")
        library = ["a": Photo(name: "IMG_14.MOV", original: "o")]
        let outcome = await check(go: { false })
        XCTAssertEqual(outcome, OriginalClips.Outcome(queued: 0, checked: 0, left: 1))
        XCTAssertEqual(looked, [])
        XCTAssertEqual(state("a"), .uploaded)
    }

    /// Pause while an original is downloading: the read is cancelled, the
    /// check returns, and the clip waits for the next run.
    func testPauseDuringARead() async throws {
        storedClip("slow", holding: "x", name: "odd.mov")
        storedClip("next", holding: "y", name: "odd.mov")
        library = ["slow": Photo(name: "IMG_15.MOV"), "next": Photo(name: "IMG_16.MOV", original: "y")]
        let index = self.index!
        let started = expectation(description: "the read started")
        let run = Task {
            await OriginalClips.check(
                index, eligible: ["slow", "next"],
                shouldContinue: { !Task.isCancelled },
                clips: { OriginalClips.Clips(originalName: $0 == "slow" ? "IMG_15.MOV" : "IMG_16.MOV") },
                hashOriginal: { _ in
                    started.fulfill()
                    // Like a PhotoKit read that only ends when cancelled.
                    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
                    return nil
                })
        }
        await fulfillment(of: [started], timeout: 10)
        run.cancel()
        let outcome = await run.value
        XCTAssertEqual(outcome, OriginalClips.Outcome(queued: 0, checked: 0, left: 2))
        XCTAssertEqual(index.uncheckedClips().count, 2)
    }

    func testProgressIsReported() async {
        storedClip("a", holding: "x", name: "IMG_1.MOV")
        storedClip("b", holding: "y", name: "IMG_2.MOV")
        library = ["a": Photo(name: "IMG_1.MOV"), "b": Photo(name: "IMG_2.MOV")]
        var seen: [String] = []
        _ = await OriginalClips.check(
            index, eligible: ["a", "b"], shouldContinue: { true },
            clips: { id in self.library[id].map { OriginalClips.Clips(originalName: $0.name) } },
            hashOriginal: { _ in nil },
            progress: { seen.append("\($0)/\($1)") })
        XCTAssertEqual(seen, ["0/2", "1/2", "2/2"])
    }

    // MARK: Storage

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
        var row = storedClip("edited", holding: "edited clip", name: "FullSizeRender.mov")
        row.uuid = editedName
        index.upsert(row)
        library = ["edited": Photo(name: "edited.MOV", renders: ["FullSizeRender.mov"], original: "original clip")]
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
        library = ["unedited": Photo(name: "unedited.MOV", original: "original")]
        _ = await check()
        let snapshot = dir.appendingPathComponent("snapshot.sqlite")
        try index.snapshot(to: snapshot)
        let contents = try SQLiteDatabase(path: snapshot.path)
        XCTAssertEqual(contents.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='clip_checks';"), 0)
    }
}

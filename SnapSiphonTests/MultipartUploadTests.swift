import XCTest
@testable import SnapSiphon

final class MultipartUploadTests: XCTestCase {
    private let identity = Age.Identity()
    private let salt = String(repeating: "ab", count: 32)
    private let content = Data((0..<2_000).map { UInt8($0 % 251) })
    private let limits = UploadLimits(multipartThreshold: 1_000, partSize: 500)
    private var dir: URL!
    private var video: URL!

    override func setUpWithError() throws {
        FakeBucket.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multipart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("video.mov")
        try content.write(to: video)
    }

    override func tearDownWithError() throws {
        XCTAssertEqual(FakeBucket.with { $0.signatureProblems }, [])
        try FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func add(_ value: Double) { lock.withLock { stored.append(value) } }
    }

    private var plainHash: String { Repo.sha256Hex(content) }
    private var primary: String { Repo.blobName(saltHex: salt, plaintextHash: plainHash) }

    private func path(_ name: String) -> String {
        "/photos/p/\(Repo.objectKey(uuid: name, sharded: true))"
    }

    private func store(limits: UploadLimits? = nil, withIdentity: Bool = false,
                       flagged: Bool = false,
                       progress: @escaping (Double) -> Void = { _ in }) async throws -> BlobStore.Stored {
        let blobs = BlobStore(client: FakeBucket.client(limits: limits ?? self.limits),
                              recipients: [identity.recipient],
                              identity: withIdentity ? identity : nil,
                              work: WorkFolders(emptying: dir.appendingPathComponent("work")), saltHex: salt, shardedLayout: true)
        let record = AssetRecord(
            localIdentifier: "a", uuid: flagged ? primary : "", state: .pending,
            mediaType: .video, filename: "video.mov", byteSize: 1, createdAt: nil,
            uploadedAt: nil, lastError: nil, plaintextHash: flagged ? plainHash : nil)
        return try await blobs.store(plaintextURL: video, record: record,
                                     forceUpload: flagged, progress: progress)
    }

    /// Upload the test file as it is, with no encryption.
    private func uploadRaw(limits: UploadLimits? = nil, bytesPerSecond: Double = 0,
                           progress: @escaping (Double) -> Void = { _ in }) async throws {
        try await FakeBucket.client(limits: limits ?? self.limits).uploadObject(
            fileURL: video, key: "p/raw", contentType: "application/age", contentMD5: "",
            bytesPerSecond: bytesPerSecond, progress: progress)
    }

    private func assertStored(_ stored: BlobStore.Stored, file: StaticString = #filePath,
                              line: UInt = #line) throws {
        let object = try XCTUnwrap(FakeBucket.with { $0.objects[path(stored.uuid)] }, file: file, line: line)
        XCTAssertEqual(Repo.sha256Hex(object), stored.ciphertextHash, file: file, line: line)
        XCTAssertEqual(Int64(object.count), stored.encryptedBytes, file: file, line: line)
        let (blob, plain) = (dir.appendingPathComponent("b.age"), dir.appendingPathComponent("b.out"))
        defer {
            try? FileManager.default.removeItem(at: blob)
            try? FileManager.default.removeItem(at: plain)
        }
        try object.write(to: blob)
        try Age.decryptFile(at: blob, to: plain, identity: identity)
        XCTAssertEqual(try Data(contentsOf: plain), content, file: file, line: line)
    }

    private func assertFails(status: Int, file: StaticString = #filePath, line: UInt = #line,
                             _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected HTTP \(status)", file: file, line: line)
        } catch S3Error.http(let code, _) {
            XCTAssertEqual(code, status, file: file, line: line)
        } catch {
            XCTFail("Expected HTTP \(status), got \(error)", file: file, line: line)
        }
    }

    /// Aborts run in their own task, so give one a moment to arrive.
    private func waitForAbort(file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if FakeBucket.with({ $0.aborts }) > 0 { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("No abort was sent", file: file, line: line)
    }

    private func assertNoAbort(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FakeBucket.with { $0.aborts }, 0, file: file, line: line)
    }

    private func assertOnlyTheSourceFileRemains(file: StaticString = #filePath, line: UInt = #line) throws {
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter {
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path,
                                           isDirectory: &isFolder)
            return !isFolder.boolValue
        }
        XCTAssertEqual(files, ["video.mov"], file: file, line: line)
    }

    // MARK: Sizes

    /// Cloudflare's Free and Pro plans refuse request bodies over 100 MB,
    /// which breaks any server behind its proxy or a tunnel.
    func testOrdinaryUploadsFitCloudflaresRequestLimit() {
        let limits = UploadLimits()
        let cloudflare: Int64 = 100_000_000
        XCTAssertLessThan(limits.multipartThreshold, cloudflare, "largest single PUT")
        for size: Int64 in [limits.multipartThreshold + 1, 5_000_000_000, 600 << 30] {
            XCTAssertLessThan(limits.partSize(forFileSize: size), cloudflare, "\(size) bytes")
        }
    }

    func testPartSizes() {
        let limits = UploadLimits()
        let mebibyte: Int64 = 1 << 20
        func parts(_ size: Int64) -> Int64 {
            let part = limits.partSize(forFileSize: size)
            return (size + part - 1) / part
        }
        XCTAssertEqual(limits.partSize(forFileSize: limits.multipartThreshold + 1), 64 * mebibyte)
        XCTAssertEqual(limits.partSize(forFileSize: 5_000_000_000), 64 * mebibyte)
        XCTAssertEqual(parts(5_000_000_000), 75)
        XCTAssertEqual(parts(5_000_000_001), 75)

        // The last size that fits at 64 MiB, then the first that doesn't.
        let full = 64 * mebibyte * 10_000
        XCTAssertEqual(limits.partSize(forFileSize: full), 64 * mebibyte)
        XCTAssertEqual(parts(full), 10_000)
        XCTAssertEqual(limits.partSize(forFileSize: full + 1), 65 * mebibyte)

        let largest = limits.partSize(forFileSize: limits.maximumObject)
        XCTAssertEqual(largest, 525 * mebibyte)
        XCTAssertLessThanOrEqual(parts(limits.maximumObject), 10_000)
        XCTAssertLessThanOrEqual(largest, limits.maximumSinglePut)
    }

    func testThresholdAndMaximumAreExact() async throws {
        try await uploadRaw(limits: UploadLimits(multipartThreshold: 2_000, partSize: 500))
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 0)
        FakeBucket.reset()
        try await uploadRaw(limits: UploadLimits(multipartThreshold: 1_999, partSize: 600))
        XCTAssertEqual(FakeBucket.with { $0.partSizes }, [1: 600, 2: 600, 3: 600, 4: 200])
        XCTAssertEqual(FakeBucket.with { $0.objects["/photos/p/raw"] }, content)
        FakeBucket.reset()
        try await uploadRaw(limits: UploadLimits(multipartThreshold: 1_000, partSize: 500,
                                                 maximumObject: 2_000))
        FakeBucket.reset()
        do {
            try await uploadRaw(limits: UploadLimits(multipartThreshold: 1_000, partSize: 500,
                                                     maximumObject: 1_999))
            XCTFail("Over the maximum")
        } catch S3Error.objectTooLarge(let size, let limit) {
            XCTAssertEqual(size, 2_000)
            XCTAssertEqual(limit, 1_999)
        }
        XCTAssertEqual(FakeBucket.with { $0.initiated + $0.accepted.count }, 0)
    }

    // MARK: Uploading

    func testPartsArriveWholeAndInOrder() async throws {
        let progress = Recorder()
        let stored = try await store(progress: progress.add)
        try assertStored(stored)
        XCTAssertFalse(stored.alreadyPresent)
        let count = FakeBucket.with { $0.partSizes.count }
        XCTAssertGreaterThan(count, 3)
        XCTAssertEqual(FakeBucket.with { $0.partAttempts }, Array(1...count))
        XCTAssertEqual(FakeBucket.with { $0.completes }, 1)
        XCTAssertEqual(progress.values.count, count)
        XCTAssertEqual(progress.values, progress.values.sorted())
        XCTAssertEqual(progress.values.last, 1)
        try await assertNoAbort()
        try assertOnlyTheSourceFileRemains()
    }

    func testAFailedPartIsRetriedOnItsOwn() async throws {
        FakeBucket.with { $0.failingParts = [2: 1] }
        let progress = Recorder()
        try await uploadRaw(progress: progress.add)
        XCTAssertEqual(FakeBucket.with { $0.partAttempts }, [1, 2, 2, 3, 4])
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 1)
        XCTAssertEqual(FakeBucket.with { $0.badDigests }, 0)
        XCTAssertEqual(progress.values, [0.25, 0.5, 0.75, 1])
        XCTAssertEqual(FakeBucket.with { $0.objects["/photos/p/raw"] }, content)
    }

    func testAPartThatKeepsFailingAbortsTheUpload() async throws {
        FakeBucket.with { $0.failingParts = [2: 99] }
        await assertFails(status: 500) { _ = try await store() }
        XCTAssertEqual(FakeBucket.with { $0.partAttempts }, [1, 2, 2, 2])
        try await waitForAbort()
        XCTAssertEqual(FakeBucket.with { $0.completes }, 0)
        try assertOnlyTheSourceFileRemains()
    }

    func testProgressNeverGoesBackwards() {
        let progress = Recorder()
        let tracker = UploadProgress(total: 1_000, report: progress.add)
        // 500 is where a retried part starts again; 601 is under the step.
        for bytes: Int64 in [100, 600, 500, 550, 601, 700, 1_000, 1_000, 400] { tracker.sent(bytes) }
        XCTAssertEqual(progress.values, [0.1, 0.6, 0.7, 1])
    }

    func testProgressStaysSmoothForHugeFiles() {
        let progress = Recorder()
        let total: Int64 = 64 << 30
        let tracker = UploadProgress(total: total, report: progress.add)
        for mebibytes: Int64 in 1...64 { tracker.sent(mebibytes << 20) }
        XCTAssertEqual(progress.values.count, 8, "One report per 8 MiB")
    }

    /// One limiter spans every part. Were each part to get its own, every
    /// part here would go out as an unthrottled first block.
    func testSpeedLimitCoversTheWholeFile() async throws {
        let big = Data(repeating: 7, count: 200_000)
        try big.write(to: video)
        let limits = UploadLimits(multipartThreshold: 1_000, partSize: 20_000)
        let start = Date()
        try await uploadRaw(limits: limits, bytesPerSecond: 200_000)
        // Ten 20 KB parts at 200 KB/s: the first is free and nine wait 0.1s each.
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.85)
        XCTAssertEqual(FakeBucket.with { $0.objects["/photos/p/raw"] }, big)
    }

    // MARK: Completing

    /// No private key: the stored bytes are still recognisably ours.
    func testLostCompleteResponseIsSuccess() async throws {
        FakeBucket.with { $0.completeFaults = [.storeAndLoseResponse] }
        let stored = try await store()
        XCTAssertEqual(stored.uuid, primary)
        XCTAssertFalse(stored.alreadyPresent, "We wrote it, so rows sharing the blob need the new hash")
        XCTAssertEqual(FakeBucket.with { $0.completes }, 2, "The retry gets NoSuchUpload")
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(primary)])
        try assertStored(stored)
        try assertOnlyTheSourceFileRemains()
    }

    func testErrorInsideA200IsNotSuccess() async throws {
        let error = "<?xml version=\"1.0\"?>\n<Error><Code>InternalError</Code></Error>"
        FakeBucket.with { $0.completeFaults = [.respondOK(error)] }
        let stored = try await store()
        XCTAssertEqual(FakeBucket.with { $0.completes }, 2)
        try assertStored(stored)

        FakeBucket.reset()
        FakeBucket.with { $0.completeFaults = Array(repeating: .respondOK(error), count: 3) }
        await assertFails(status: 500) { _ = try await store() }
        XCTAssertTrue(FakeBucket.with { $0.accepted }.isEmpty)
        try await waitForAbort()
    }

    func testErrorInsideA200AfterTheObjectWasStored() async throws {
        FakeBucket.with { $0.completeFaults = [.storeAndReportError] }
        let stored = try await store()
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(primary)])
        try assertStored(stored)
    }

    func testUnreadable200IsNotSuccess() async throws {
        for body in ["", "<CompleteMultipartUploadResult><Key>", "<html></html>"] {
            FakeBucket.reset()
            FakeBucket.with { $0.completeFaults = [.respondOK(body)] }
            do {
                _ = try await store()
                XCTFail("Nothing was stored: \(body)")
            } catch S3Error.malformedResponse {}
        }
    }

    /// A NoSuchUpload with nothing at the key is a real failure.
    func testMissingUploadWithNothingStoredIsReported() async throws {
        FakeBucket.with { $0.completeFaults = [.fail(404)] }
        await assertFails(status: 404) { _ = try await store() }
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 1)
        XCTAssertTrue(FakeBucket.with { $0.accepted }.isEmpty)
    }

    /// A failed completion says nothing about whether the address is taken,
    /// so a bad blob there mustn't push the upload to another name.
    func testFailedReplacementOfABadBlobStaysAtItsAddress() async throws {
        for status in [404, 400] {
            FakeBucket.reset()
            FakeBucket.with {
                $0.allowOverwrite = true
                $0.objects[path(primary)] = Data("junk".utf8)
                $0.completeFaults = [.fail(status)]
            }
            await assertFails(status: status) { _ = try await store(withIdentity: true, flagged: true) }
            XCTAssertEqual(FakeBucket.with { $0.initiated }, 1)
            XCTAssertEqual(FakeBucket.with { $0.objects.count }, 1)
        }
    }

    func testPlain404IsNeverTreatedAsOccupied() {
        XCTAssertFalse(S3Client.mayMeanOccupied(S3Error.http(404, "<Code>NoSuchUpload</Code>")))
    }

    func testNothingIsAbortedBeforeTheKeyIsChecked() async throws {
        FakeBucket.with { $0.completeFaults = [.storeAndLoseResponse] }
        do {
            try await uploadRaw()
            XCTFail("The client alone can't confirm this upload")
        } catch let error as UnconfirmedUpload {
            guard case S3Error.http(404, _) = error.cause else { return XCTFail("\(error.cause)") }
        }
        try await assertNoAbort()
        XCTAssertEqual(FakeBucket.with { $0.objects["/photos/p/raw"] }, content)
    }

    // MARK: Occupied addresses

    /// Another object takes the key after our HEAD said it was free: either
    /// before the upload starts, or while its parts are being sent.
    func testOccupiedAddressIsProvenRatherThanFailed() async throws {
        let existing = try Age.encrypt(content, to: [identity.recipient])
        for whileSendingParts in [false, true] {
            FakeBucket.reset()
            let key = path(primary)
            FakeBucket.with {
                if whileSendingParts { $0.occupyOnFirstPart = existing }
                else { $0.occupyOnInitiate = existing }
            }
            let stored = try await store(withIdentity: true)
            XCTAssertEqual(stored.uuid, primary)
            XCTAssertTrue(stored.alreadyPresent)
            XCTAssertEqual(stored.ciphertextHash, Repo.sha256Hex(existing))
            XCTAssertEqual(FakeBucket.with { $0.refused }, [key])
            XCTAssertEqual(FakeBucket.with { $0.initiated }, whileSendingParts ? 1 : 0)
            XCTAssertEqual(FakeBucket.with { $0.objects }, [key: existing], "No second copy")
            if whileSendingParts { try await waitForAbort() }
        }
    }

    func testUnusableOccupantSendsTheUploadToAnotherName() async throws {
        let junk = Data("junk".utf8)
        FakeBucket.with { $0.objects[path(primary)] = junk }
        let stored = try await store(withIdentity: true, flagged: true)
        XCTAssertEqual(stored.uuid, Repo.alternateBlobName(saltHex: salt, plaintextHash: plainHash, attempt: 1))
        XCTAssertEqual(stored.replacedUUID, primary)
        XCTAssertEqual(FakeBucket.with { $0.objects[path(primary)] }, junk)
        try assertStored(stored)
    }

    func testDeniedInitiateIsReportedUnchanged() async throws {
        FakeBucket.with { $0.denyAll = true }
        await assertFails(status: 403) { _ = try await store() }
        XCTAssertEqual(FakeBucket.with { $0.refused }, [path(primary)])
    }

    // MARK: Aborting

    func testRefusedAbortDoesNotHideTheRealError() async throws {
        FakeBucket.with { $0.refuseAbort = true; $0.failingParts = [1: 99] }
        await assertFails(status: 500) { _ = try await store() }
        try await waitForAbort()
        XCTAssertEqual(FakeBucket.with { $0.uploads.count }, 1)
    }

    func testCancellingStillAborts() async throws {
        FakeBucket.with { $0.partDelay = 0.2 }
        let upload = Task { try await self.store() }
        try await waitUntil("first part") { FakeBucket.with { !$0.partAttempts.isEmpty } }
        upload.cancel()
        do {
            _ = try await upload.value
            XCTFail("The upload was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled, "\(error)")
        }
        try await waitForAbort()
        XCTAssertEqual(FakeBucket.with { $0.completes }, 0)
        XCTAssertTrue(FakeBucket.with { $0.objects }.isEmpty)
        try assertOnlyTheSourceFileRemains()
    }

    // MARK: Cleaning up interrupted uploads

    private func makeIndex() throws -> BackupIndex {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try BackupIndex(directory: url)
    }

    private func blobStore(_ client: S3Client) -> BlobStore {
        BlobStore(client: client, recipients: [identity.recipient], identity: nil,
                  work: WorkFolders(emptying: dir.appendingPathComponent("work")), saltHex: salt, shardedLayout: true)
    }

    private func store(_ client: S3Client) async throws -> BlobStore.Stored {
        try await blobStore(client).store(
            plaintextURL: video,
            record: AssetRecord(localIdentifier: "a", uuid: "", state: .pending, mediaType: .video,
                                filename: "video.mov", byteSize: 1, createdAt: nil,
                                uploadedAt: nil, lastError: nil),
            forceUpload: false)
    }

    private func recorded(_ index: BackupIndex) -> [MultipartRecord] {
        index.recordedUploads(destination: FakeBucket.client().config.destinationID)
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting: \(what)", file: file, line: line)
    }

    func testUploadIsRecordedBeforeItsFirstPartAndForgottenAfterwards() async throws {
        let index = try makeIndex()
        let client = FakeBucket.client(limits: limits, ledger: index)
        FakeBucket.with { $0.partDelay = 0.2 }
        let upload = Task { try await self.store(client) }
        try await waitUntil("first part") { FakeBucket.with { $0.initiated } == 1 }
        try await waitUntil("record") { self.recorded(index).count == 1 }
        XCTAssertEqual(FakeBucket.with { $0.partSizes.count }, 0, "Recorded before any part was stored")
        // Another run's cleanup must leave it alone.
        await client.cleanUpEarlierUploads()
        XCTAssertEqual(FakeBucket.with { $0.aborts }, 0)
        _ = try await upload.value
        XCTAssertEqual(recorded(index), [])
    }

    func testNoPartIsSentIfTheUploadCannotBeRecorded() async throws {
        final class FullLedger: MultipartLedger {
            func recordUpload(_ upload: MultipartRecord) throws { throw CocoaError(.fileWriteOutOfSpace) }
            func recordedUploads(destination: String, key: String?) -> [MultipartRecord] { [] }
            func forgetUpload(_ upload: MultipartRecord) {}
            func noteAbortRefused(_ upload: MultipartRecord) {}
        }
        let client = FakeBucket.client(limits: limits, ledger: FullLedger())
        do {
            _ = try await store(client)
            XCTFail("Couldn't be recorded")
        } catch {
            XCTAssertTrue(DiskSpace.clarify(error) is DiskSpace.Full, "\(error)")
        }
        XCTAssertEqual(FakeBucket.with { $0.partAttempts }, [])
        try await waitForAbort()
    }

    /// Paused while Complete is running. Whether storage stores the object
    /// first or the abort wins, the next run ends with exactly one copy.
    func testCancellingDuringCompleteSettlesEitherWay() async throws {
        for storedFirst in [true, false] {
            FakeBucket.reset()
            let index = try makeIndex()
            let client = FakeBucket.client(limits: limits, ledger: index)
            FakeBucket.with { $0.completeFaults = [.hold(storedBeforeAbort: storedFirst)] }
            let upload = Task { try await self.store(client) }
            try await waitUntil("Complete") { FakeBucket.with { $0.heldCompletes.count } == 1 }
            let paused = Date()
            upload.cancel()
            do {
                _ = try await upload.value
                XCTFail("The upload was cancelled")
            } catch {
                XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled, "\(error)")
            }
            XCTAssertLessThan(Date().timeIntervalSince(paused), 1, "Pausing must stay quick")
            try await waitUntil("abort") { self.recorded(index).isEmpty }
            XCTAssertTrue(FakeBucket.with { $0.uploads.isEmpty }, "No parts left behind")
            XCTAssertEqual(FakeBucket.with { $0.objects.count }, storedFirst ? 1 : 0)

            let stored = try await store(client)
            XCTAssertEqual(stored.uuid, primary)
            XCTAssertEqual(stored.alreadyPresent, storedFirst)
            XCTAssertEqual(FakeBucket.with { $0.accepted }, [path(primary)], "One copy, under one name")
        }
    }

    /// Resumed before the old Complete has finished. It has to be settled
    /// before looking at the key, or the file would be sent again. A phone
    /// without the private key couldn't prove the first copy good, so it
    /// would keep a second under another name.
    func testResumingSettlesTheOldUploadBeforeLooking() async throws {
        let index = try makeIndex()
        let client = FakeBucket.client(limits: limits, ledger: index)
        let left = MultipartRecord(destination: client.config.destinationID,
                                   key: "p/\(Repo.objectKey(uuid: primary, sharded: true))", uploadID: "old")
        try index.recordUpload(left)
        let blob = try Age.encrypt(content, to: [identity.recipient])
        FakeBucket.with {
            $0.uploads["old"] = FakeBucket.Upload(key: path(primary), parts: [1: blob])
            $0.heldCompletes["old"] = true
        }
        let stored = try await store(client)
        XCTAssertEqual(stored.uuid, primary)
        XCTAssertTrue(stored.alreadyPresent)
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 0)
        XCTAssertEqual(FakeBucket.with { $0.objects }, [path(primary): blob])
        XCTAssertEqual(recorded(index), [])
    }

    /// Killed after initiate, or offline when it mattered: the next run
    /// cleans up, and a failed connection keeps the record for later.
    func testLeftoverUploadsAreCleanedUpByALaterRun() async throws {
        let index = try makeIndex()
        let client = FakeBucket.client(limits: limits, ledger: index)
        FakeBucket.with { $0.completeFaults = [.fail(400)]; $0.failingHeads = 99 }
        await assertFails(status: 400) { _ = try await store(client) }
        XCTAssertEqual(recorded(index).count, 1, "HEAD failed, so nothing is known yet")
        try await assertNoAbort()

        FakeBucket.with { $0.offline = true; $0.failingHeads = 0 }
        await client.cleanUpEarlierUploads()
        XCTAssertEqual(recorded(index).count, 1)

        FakeBucket.with { $0.offline = false }
        await client.cleanUpEarlierUploads()
        XCTAssertEqual(recorded(index), [])
        XCTAssertTrue(FakeBucket.with { $0.uploads.isEmpty })
    }

    func testUploadIDsSurviveARelaunch() throws {
        let url = dir.appendingPathComponent("relaunch", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let upload = MultipartRecord(destination: "d", key: "k", uploadID: "up+/=1")
        try BackupIndex(directory: url).recordUpload(upload)
        let relaunched = try BackupIndex(directory: url)
        XCTAssertEqual(relaunched.recordedUploads(destination: "d"), [upload])
        try relaunched.reset()
        XCTAssertEqual(relaunched.recordedUploads(destination: "d"), [upload],
                       "A reset doesn't remove the parts, so it keeps the record")
    }

    func testAbortsNeverGoToAnotherDestination() async throws {
        let index = try makeIndex()
        let here = FakeBucket.client(prefix: "p", ledger: index)
        let elsewhere = FakeBucket.client(prefix: "elsewhere", ledger: index)
        let upload = MultipartRecord(destination: here.config.destinationID, key: "p/x", uploadID: "1")
        try index.recordUpload(upload)
        await elsewhere.cleanUpEarlierUploads()
        try await elsewhere.settleEarlierUploads(to: "p/x")
        elsewhere.abandonUpload(upload)   // even if it's asked directly
        try await assertNoAbort()
        XCTAssertEqual(recorded(index), [upload])
        await here.cleanUpEarlierUploads()
        XCTAssertEqual(FakeBucket.with { $0.aborts }, 1)
        XCTAssertEqual(recorded(index), [], "404 means there's nothing left to abort")
    }

    /// Append-only keys may never be allowed to abort.
    func testRefusedAbortsAreBoundedAndNeverBlockUploads() async throws {
        let index = try makeIndex()
        let client = FakeBucket.client(limits: limits, ledger: index)
        FakeBucket.with { $0.refuseAbort = true }
        let key = "p/\(Repo.objectKey(uuid: primary, sharded: true))"
        try index.recordUpload(MultipartRecord(destination: client.config.destinationID,
                                               key: key, uploadID: "old"))
        let stored = try await store(client)
        try assertStored(stored)
        for _ in 0..<10 { await client.cleanUpEarlierUploads() }
        XCTAssertEqual(FakeBucket.with { $0.aborts }, MultipartRecord.maximumRefusals)
        XCTAssertEqual(recorded(index), [])

        for number in 0..<(MultipartRecord.maximumKept + 5) {
            try index.recordUpload(MultipartRecord(destination: client.config.destinationID,
                                                   key: "p/\(number)", uploadID: "id"))
        }
        let kept = recorded(index)
        XCTAssertEqual(kept.count, MultipartRecord.maximumKept)
        XCTAssertEqual(kept.last?.key, "p/\(MultipartRecord.maximumKept + 4)", "The newest are kept")
    }

    // MARK: Providers without multipart

    func testFallsBackToASinglePut() async throws {
        for (status, body) in [(501, ""), (405, ""), (400, "<Code>NotImplemented</Code>")] {
            FakeBucket.reset()
            FakeBucket.with { $0.initiateFailure = (status, body) }
            let stored = try await store()
            XCTAssertEqual(FakeBucket.with { $0.partAttempts }, [])
            try assertStored(stored)
        }
    }

    func testTooBigForASinglePutIsAClearError() async throws {
        FakeBucket.with { $0.initiateFailure = (501, "") }
        do {
            _ = try await store(limits: UploadLimits(multipartThreshold: 1_000, partSize: 500,
                                                     maximumSinglePut: 1_500))
            XCTFail("Can't be uploaded")
        } catch let error as S3Error {
            guard case .multipartUnsupported = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("multipart"))
        }
        XCTAssertTrue(FakeBucket.with { $0.accepted }.isEmpty)
    }

    func testOtherInitiateErrorsDoNotFallBack() async throws {
        FakeBucket.with { $0.initiateFailure = (400, "<Code>InvalidRequest</Code>") }
        await assertFails(status: 400) { _ = try await store() }
        XCTAssertTrue(FakeBucket.with { $0.accepted }.isEmpty)
    }

    // MARK: Running out of space

    func testFullDiskIsRecognised() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        for error in [
            posix,
            CocoaError(.fileWriteOutOfSpace) as NSError,
            NSError(domain: NSURLErrorDomain, code: URLError.Code.cannotWriteToFile.rawValue,
                    userInfo: [NSUnderlyingErrorKey: posix]),
        ] {
            XCTAssertTrue(DiskSpace.clarify(error) is DiskSpace.Full, "\(error)")
        }
        XCTAssertFalse(DiskSpace.clarify(URLError(.cannotWriteToFile)) is DiskSpace.Full)
        XCTAssertFalse(DiskSpace.clarify(Age.Error.authenticationFailed) is DiskSpace.Full)
    }

    /// Too little room to download a blob for checking says nothing about
    /// whether that blob is good.
    func testFullDiskWhileCheckingABlobIsNotCorruption() async throws {
        let existing = try Age.encrypt(content, to: [identity.recipient])
        FakeBucket.with {
            $0.objects[path(primary)] = existing
            $0.readError = URLError(.cannotWriteToFile, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)),
            ])
        }
        do {
            _ = try await store(withIdentity: true, flagged: true)
            XCTFail("The blob couldn't be checked")
        } catch {
            XCTAssertTrue(DiskSpace.clarify(error) is DiskSpace.Full, "\(error)")
        }
        XCTAssertEqual(FakeBucket.with { $0.objects }, [path(primary): existing])
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 0)
        try assertOnlyTheSourceFileRemains()
    }
}

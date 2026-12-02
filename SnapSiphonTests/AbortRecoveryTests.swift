import XCTest
@testable import SnapSiphon

/// Storage where aborting a multipart upload never gives a clear answer, but
/// everything else works. An upload that never sent Complete mustn't stop its
/// file being sent with a single PUT, or let another multipart upload start.
/// One that may have sent Complete must still stop everything.
final class AbortRecoveryTests: XCTestCase {
    private let identity = Age.Identity()
    private let salt = String(repeating: "cd", count: 32)
    private let content = Data((0..<2_000).map { UInt8($0 % 241) })
    private let junk = Data("junk".utf8)
    private var dir: URL!

    override func setUpWithError() throws {
        FakeBucket.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("abort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        XCTAssertEqual(FakeBucket.with { $0.signatureProblems }, [])
        try FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// Passes everything to a real index, with hooks around the mark.
    private final class HookedLedger: MultipartLedger, @unchecked Sendable {
        let index: BackupIndex
        var beforeMark: () throws -> Void = {}
        var afterMark: () throws -> Void = {}
        /// Gets the real answer, and returns the one to give.
        var read: (_ upload: MultipartRecord, _ answer: Bool) -> Bool = { $1 }

        init(_ index: BackupIndex) { self.index = index }
        func recordUpload(_ upload: MultipartRecord) throws { try index.recordUpload(upload) }
        func recordedUploads(destination: String, key: String?) -> [MultipartRecord] {
            index.recordedUploads(destination: destination, key: key)
        }
        func forgetUpload(_ upload: MultipartRecord) { index.forgetUpload(upload) }
        func noteAbortRefused(_ upload: MultipartRecord) { index.noteAbortRefused(upload) }
        func markMayComplete(_ upload: MultipartRecord) throws {
            try beforeMark()
            try index.markMayComplete(upload)
            try afterMark()
        }
        func neverSentComplete(_ upload: MultipartRecord) -> Bool {
            read(upload, index.neverSentComplete(upload))
        }
    }

    private let faults: [FakeBucket.AbortFault] = [
        .fail(500), .drop(.timedOut), .drop(.networkConnectionLost),
    ]

    private func folder(_ name: String = UUID().uuidString) throws -> URL {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func name(_ data: Data? = nil) -> String {
        Repo.blobName(saltHex: salt, plaintextHash: Repo.sha256Hex(data ?? content))
    }

    private var alternate: String {
        Repo.alternateBlobName(saltHex: salt, plaintextHash: Repo.sha256Hex(content), attempt: 1)
    }

    private func key(_ name: String) -> String { "p/\(Repo.objectKey(uuid: name, sharded: true))" }
    private func path(_ name: String) -> String { "/photos/\(key(name))" }

    private func limits(inOnePiece: Bool, maximumSinglePut: Int64 = 5_000) -> UploadLimits {
        var settings = BackupSettings()
        settings.singlePutUploads = inOnePiece
        return settings.uploadLimits(from: UploadLimits(multipartThreshold: 1_000, partSize: 500,
                                                        maximumSinglePut: maximumSinglePut))
    }

    private func store(_ ledger: MultipartLedger, _ limits: UploadLimits, data: Data? = nil,
                       flagged: Bool = false) async throws -> BlobStore.Stored {
        let data = data ?? content
        let file = dir.appendingPathComponent("\(UUID().uuidString).mov")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let blobs = BlobStore(client: FakeBucket.client(limits: limits, ledger: ledger),
                              recipients: [identity.recipient], identity: identity,
                              work: WorkFolders(emptying: dir.appendingPathComponent("work")),
                              saltHex: salt, shardedLayout: true)
        let record = AssetRecord(
            localIdentifier: "a", uuid: flagged ? name(data) : "", state: .pending, mediaType: .video,
            filename: "video.mov", byteSize: 1, createdAt: nil, uploadedAt: nil, lastError: nil,
            plaintextHash: flagged ? Repo.sha256Hex(data) : nil)
        return try await blobs.store(plaintextURL: file, record: record, forceUpload: flagged)
    }

    private func failure(file: StaticString = #filePath, line: UInt = #line,
                         _ body: () async throws -> Void) async -> Error? {
        do {
            try await body()
            XCTFail("Expected an error", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    /// The file failed because an earlier upload couldn't be confirmed as
    /// cancelled, and the abort's error is kept inside.
    private func assert(_ error: Error?, is fault: FakeBucket.AbortFault,
                        file: StaticString = #filePath, line: UInt = #line) {
        let cause = (error as? UnsettledEarlierUpload)?.cause
        XCTAssertNotNil(cause, "Expected UnsettledEarlierUpload, got \(String(describing: error))",
                        file: file, line: line)
        switch fault {
        case .fail(let status):
            guard case S3Error.http(status, _)? = cause else {
                return XCTFail("Expected HTTP \(status), got \(String(describing: cause))", file: file, line: line)
            }
        case .drop(let code):
            XCTAssertEqual((cause as? URLError)?.code, code, file: file, line: line)
        case .hang, .slow: XCTFail("No error to compare", file: file, line: line)
        }
        if case .fail(409) = fault { return }
        if case .fail(412) = fault { return }
        XCTAssertTrue(error.map(S3Client.isTransient) ?? false, "The circuit breaker counts it",
                      file: file, line: line)
    }

    private func assertStored(_ stored: BlobStore.Stored, file: StaticString = #filePath,
                              line: UInt = #line) throws {
        let object = try XCTUnwrap(FakeBucket.with { $0.objects[path(stored.uuid)] }, file: file, line: line)
        let (blob, plain) = (dir.appendingPathComponent("b.age"), dir.appendingPathComponent("b.out"))
        defer {
            try? FileManager.default.removeItem(at: blob)
            try? FileManager.default.removeItem(at: plain)
        }
        try object.write(to: blob)
        try Age.decryptFile(at: blob, to: plain, identity: identity)
        XCTAssertEqual(try Data(contentsOf: plain), content, file: file, line: line)
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting: \(what)", file: file, line: line)
    }

    private struct Sent: Equatable { var starts = 0, parts = 0, puts = 0, heads = 0, downloads = 0 }
    private var sent: Sent {
        FakeBucket.with {
            Sent(starts: $0.initiateRequests, parts: $0.partAttempts.count, puts: $0.plainPuts,
                 heads: $0.heads, downloads: $0.downloads.count)
        }
    }

    private func upload(_ id: String, _ name: String? = nil) -> MultipartRecord {
        MultipartRecord(destination: FakeBucket.client().config.destinationID,
                        key: key(name ?? self.name()), uploadID: id)
    }

    /// Records an upload to the test file's key, or another name.
    @discardableResult
    private func add(_ id: String, mayComplete: Bool = false, name: String? = nil,
                     to index: BackupIndex) throws -> MultipartRecord {
        let upload = upload(id, name)
        try index.recordUpload(upload)
        if mayComplete { try index.markMayComplete(upload) }
        return upload
    }

    /// Reads every mark on a separate connection.
    private func marks(in folder: URL) throws -> [String: Int] {
        let db = try SQLiteDatabase(path: folder.appendingPathComponent("index.sqlite").path)
        return Dictionary(uniqueKeysWithValues: try db.query(
            "SELECT uploadID, mayComplete FROM multipart_uploads;", []) { ($0.text(0), $0.int(1)) })
    }

    // MARK: Uploads that never sent Complete

    func testAFailedPartOnlyAllowsASinglePut() async throws {
        for fault in faults {
            for reopens in [false, true] {
                FakeBucket.reset()
                let folder = try folder()
                var index = try BackupIndex(directory: folder)
                FakeBucket.with {
                    $0.abortFault = { _ in fault }
                    $0.failingParts = [2: 1]
                    $0.failingPartStatus = 400
                }
                _ = await failure { _ = try await store(index, limits(inOnePiece: false)) }
                try await waitUntil("abort") { FakeBucket.with { $0.aborts } == 1 }
                XCTAssertEqual(try marks(in: folder), ["up+/=1": 0])

                let before = sent
                for run in 1...4 {
                    if reopens { index = try BackupIndex(directory: folder) }
                    let error = await failure { _ = try await store(index, limits(inOnePiece: false)) }
                    assert(error, is: fault)
                    var expected = before
                    expected.heads += run
                    XCTAssertEqual(sent, expected, "Only HEADs")
                }

                if reopens { index = try BackupIndex(directory: folder) }
                let stored = try await store(index, limits(inOnePiece: true))
                XCTAssertFalse(stored.alreadyPresent)
                XCTAssertEqual(sent.puts, 1)
                XCTAssertEqual(sent.starts, 1)
                try assertStored(stored)
                XCTAssertEqual(try marks(in: folder), ["up+/=1": 0], "Kept for later cleanup")
            }
        }
    }

    func testOverTheSinglePutLimitIsStillBlocked() async throws {
        let index = try BackupIndex(directory: folder())
        try add("old", to: index)
        FakeBucket.with { $0.abortFault = { _ in .fail(500) } }
        let error = await failure {
            _ = try await store(index, limits(inOnePiece: true, maximumSinglePut: 1_500))
        }
        assert(error, is: .fail(500))
        XCTAssertEqual(sent, Sent(heads: 1))
    }

    /// The encrypted size decides, with the same limit as an ordinary upload.
    /// A 409 or 412 must not be mistaken for a taken key.
    func testTheEncryptedSizeDecides() async throws {
        let encrypted = Int64(try Age.encrypt(content, to: [identity.recipient]).count)
        let plain = Int64(content.count)
        XCTAssertGreaterThan(encrypted, plain + 1)
        for (threshold, isSent) in [(encrypted, true), (encrypted - 1, false), (plain, false), (plain - 1, false)] {
            for fault in faults + [.fail(409), .fail(412)] {
                FakeBucket.reset()
                let index = try BackupIndex(directory: folder())
                try add("old", to: index)
                FakeBucket.with { $0.abortFault = { _ in fault } }
                let limits = UploadLimits(multipartThreshold: threshold, partSize: 500)
                if isSent {
                    try assertStored(try await store(index, limits))
                    XCTAssertEqual(sent, Sent(puts: 1, heads: 1))
                } else {
                    let error = await failure { _ = try await store(index, limits) }
                    assert(error, is: fault)
                    XCTAssertEqual(sent, Sent(heads: 1), "blobStored would send another HEAD")
                }
            }
        }
    }

    /// The early check on the plaintext size relies on this.
    func testEncryptedFilesAreAlwaysLarger() throws {
        let chunk = Age.chunkSize
        let source = dir.appendingPathComponent("source"), target = dir.appendingPathComponent("target")
        for size in [0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk] {
            try Data(count: size).write(to: source)
            try AssetProcessor.encryptFile(at: source, to: target, recipients: [identity.recipient])
            XCTAssertGreaterThan(try Data(contentsOf: target).count, size)
        }
    }

    func testAnObjectAlreadyThereIsReused() async throws {
        for inOnePiece in [false, true] {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            try add("old", to: index)
            let blob = try Age.encrypt(content, to: [identity.recipient])
            FakeBucket.with { $0.abortFault = { _ in .fail(500) }; $0.objects[path(name())] = blob }
            let stored = try await store(index, limits(inOnePiece: inOnePiece))
            XCTAssertTrue(stored.alreadyPresent)
            XCTAssertEqual(sent, Sent(heads: 1))
        }
    }

    func testChangingTheSettingBackAndForthStartsNothing() async throws {
        let index = try BackupIndex(directory: folder())
        try add("old", to: index)
        FakeBucket.with { $0.abortFault = { _ in .fail(500) }; $0.putFailure = (413, "") }
        for run in 0..<6 {
            _ = await failure { _ = try await store(index, limits(inOnePiece: run % 2 == 0)) }
        }
        XCTAssertEqual(sent, Sent(puts: 3, heads: 6))
    }

    // MARK: Other names and repairs

    /// Both names have an upload that can't be aborted. The first failure
    /// counts for both names, so only one abort is waited on.
    func testAnOccupiedNameNeverLeadsToMultipart() async throws {
        let index = try BackupIndex(directory: folder())
        try add("first", to: index)
        try add("second", name: alternate, to: index)
        FakeBucket.with { $0.abortFault = { _ in .fail(500) }; $0.objects[path(name())] = junk }
        let stored = try await store(index, limits(inOnePiece: true), flagged: true)
        XCTAssertEqual(stored.uuid, alternate)
        try assertStored(stored)
        XCTAssertEqual(sent.starts, 0)
        XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.id) }, ["first"])

        // With the setting off, it stops before trying another name.
        FakeBucket.with { $0.objects[path(alternate)] = nil }
        let before = sent
        _ = await failure { _ = try await store(index, limits(inOnePiece: false), flagged: true) }
        XCTAssertEqual(sent, Sent(puts: before.puts, heads: before.heads + 1, downloads: before.downloads))
    }

    func testAnUploadThatMayCompleteBlocksAnAlternateName() async throws {
        let index = try BackupIndex(directory: folder())
        try add("first", to: index)
        try add("second", mayComplete: true, name: alternate, to: index)
        FakeBucket.with { $0.abortFault = { _ in .fail(500) }; $0.objects[path(name())] = junk }
        _ = await failure { _ = try await store(index, limits(inOnePiece: true), flagged: true) }
        XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.timeout) }, [15, 600])
        XCTAssertEqual(FakeBucket.with { $0.accepted }, [])
        XCTAssertEqual(sent.starts, 0)
    }

    /// A repair that can't be sent mustn't download the stored file every run.
    func testABlockedRepairDownloadsNothing() async throws {
        for occupant in [nil, junk, try Age.encrypt(content, to: [identity.recipient])] {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            try add("old", to: index)
            FakeBucket.with { $0.abortFault = { _ in .fail(500) }; $0.objects[path(name())] = occupant }
            for _ in 0..<4 {
                let error = await failure {
                    _ = try await store(index, limits(inOnePiece: false), flagged: true)
                }
                assert(error, is: .fail(500))
            }
            XCTAssertEqual(sent, Sent(heads: 4))
        }

        // Only the alternate name has an upload. Looking at the primary is
        // the same as before, but the alternate isn't downloaded.
        FakeBucket.reset()
        let index = try BackupIndex(directory: folder())
        try add("old", name: alternate, to: index)
        FakeBucket.with {
            $0.abortFault = { _ in .fail(500) }
            $0.objects = [path(name()): junk, path(alternate): junk]
        }
        for _ in 0..<3 {
            _ = await failure { _ = try await store(index, limits(inOnePiece: false), flagged: true) }
        }
        XCTAssertFalse(FakeBucket.with { $0.downloads }.contains(path(alternate)))
        XCTAssertEqual(FakeBucket.with { $0.initiated }, 0)
    }

    func testARepairCanStillUseASinglePut() async throws {
        let index = try BackupIndex(directory: folder())
        try add("old", to: index)
        FakeBucket.with {
            $0.abortFault = { _ in .fail(500) }
            $0.allowOverwrite = true
            $0.objects[path(name())] = junk
        }
        let stored = try await store(index, limits(inOnePiece: true), flagged: true)
        XCTAssertEqual(stored.uuid, name())
        XCTAssertEqual(sent.starts, 0)
        try assertStored(stored)
    }

    // MARK: Uploads that may have sent Complete

    /// Whether the result was unclear or Complete was refused.
    func testOnceCompleteIsSentARetryIsBlockedBeforeHead() async throws {
        for complete: FakeBucket.CompleteFault in [.respondOK(""), .fail(403), .fail(404)] {
            for fault in faults {
                FakeBucket.reset()
                let folder = try folder()
                var index = try BackupIndex(directory: folder)
                FakeBucket.with { $0.abortFault = { _ in fault }; $0.completeFaults = [complete] }
                _ = await failure { _ = try await store(index, limits(inOnePiece: false)) }
                try await waitUntil("abort") { FakeBucket.with { $0.aborts } == 1 }
                XCTAssertEqual(try marks(in: folder), ["up+/=1": 1])

                let before = sent
                for reopens in [false, true] {
                    if reopens { index = try BackupIndex(directory: folder) }
                    for inOnePiece in [false, true] {
                        let error = await failure { _ = try await store(index, limits(inOnePiece: inOnePiece)) }
                        assert(error, is: fault)
                    }
                }
                XCTAssertEqual(sent, before, "Not even a HEAD")
                XCTAssertEqual(FakeBucket.with { $0.abortRequests.dropFirst().map(\.timeout) }, [600, 600, 600, 600])
            }
        }
    }

    /// What a killed app leaves behind just before and just after the mark is
    /// saved. Complete hasn't been sent either time.
    func testAppKilledAroundTheMark() async throws {
        let live = try folder()
        let (before, after) = (dir.appendingPathComponent("before"), dir.appendingPathComponent("after"))
        let ledger = HookedLedger(try BackupIndex(directory: live))
        ledger.beforeMark = {
            XCTAssertEqual(FakeBucket.with { $0.completes }, 0)
            try RepositoryTestCase.copyState(from: live, to: before)
        }
        ledger.afterMark = {
            XCTAssertEqual(FakeBucket.with { $0.completes }, 0)
            try RepositoryTestCase.copyState(from: live, to: after)
        }
        _ = try await store(ledger, limits(inOnePiece: false))

        for (state, isBlocked) in [(before, false), (after, true)] {
            FakeBucket.reset()
            FakeBucket.with { $0.abortFault = { _ in .fail(500) } }
            let index = try BackupIndex(directory: state)
            XCTAssertEqual(try marks(in: state), ["up+/=1": isBlocked ? 1 : 0])
            if isBlocked {
                _ = await failure { _ = try await store(index, limits(inOnePiece: true)) }
                XCTAssertEqual(sent, Sent())
            } else {
                try assertStored(try await store(index, limits(inOnePiece: true)))
            }
        }
    }

    /// Also when the row had been removed to make room, with that many more
    /// uploads that may have sent Complete. None of them may be removed.
    func testTheMarkIsSavedWhenCompleteArrives() async throws {
        for wasRemoved in [false, true] {
            FakeBucket.reset()
            let folder = try folder()
            let ledger = HookedLedger(try BackupIndex(directory: folder))
            let others = wasRemoved ? MultipartRecord.maximumKept : 0
            for number in 0..<others { try add("other \(number)", mayComplete: true, to: ledger.index) }
            if wasRemoved { ledger.beforeMark = { ledger.index.forgetUpload(self.upload("up+/=1")) } }
            let seen = expectation(description: "Complete arrived")
            FakeBucket.with {
                $0.beforeComplete = { id in
                    let marks = (try? self.marks(in: folder)) ?? [:]
                    XCTAssertEqual(marks[id], 1)
                    XCTAssertEqual(marks.count, others + 1, "Saving the mark removes nothing")
                    seen.fulfill()
                }
                // These uploads aren't in the bucket, so each abort gets a 404.
                // Keep them on record anyway.
                $0.abortFault = { _ in .fail(403) }
            }
            _ = try await store(ledger, limits(inOnePiece: false))
            await fulfillment(of: [seen], timeout: 5)
        }
    }

    func testNoCompleteIfTheMarkCannotBeSaved() async throws {
        let ledger = HookedLedger(try BackupIndex(directory: folder()))
        ledger.beforeMark = { throw CocoaError(.fileWriteOutOfSpace) }
        let error = await failure { _ = try await store(ledger, limits(inOnePiece: false)) }
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        try await waitUntil("abort") { FakeBucket.with { $0.aborts } == 1 }
        XCTAssertEqual(FakeBucket.with { $0.completes }, 0)
        XCTAssertTrue(FakeBucket.with { $0.objects }.isEmpty)
    }

    /// It stops there, rather than also waiting on the last one.
    func testOneThatMayCompleteBlocksInAnyOrder() async throws {
        for position in 0..<4 {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            for number in 0..<4 { try add("\(number)", mayComplete: number == position, to: index) }
            try add("last", mayComplete: true, to: index)
            FakeBucket.with { $0.abortFault = { $0 == "\(position)" ? .fail(503) : .fail(500) } }
            let error = await failure { _ = try await store(index, limits(inOnePiece: true)) }
            assert(error, is: .fail(503))
            XCTAssertEqual(sent, Sent())
            XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.id) },
                           position == 0 ? ["0"] : ["0", "\(position)"])
        }
    }

    // MARK: Waiting

    /// Only the first harmless abort is waited on, with the short timeout.
    /// Every upload that may have sent Complete is, with the long one.
    func testWaitsAreLimited() async throws {
        let index = try BackupIndex(directory: folder())
        let mayComplete: Set<String> = ["1", "4"]
        for number in 0..<6 {
            try add("\(number)", mayComplete: mayComplete.contains("\(number)"), to: index)
        }
        FakeBucket.with { $0.abortFault = { mayComplete.contains($0) ? nil : .drop(.timedOut) } }
        try assertStored(try await store(index, limits(inOnePiece: true)))
        let requests = FakeBucket.with { $0.abortRequests }
        XCTAssertEqual(requests.map(\.id), ["0", "1", "4"])
        XCTAssertEqual(requests.map(\.timeout), [15, 600, 600])
        XCTAssertEqual(index.recordedUploads(destination: upload("").destination).map(\.uploadID),
                       ["0", "2", "3", "5"], "Skipped ones are kept")
    }

    /// A slow server that would finish the abort. With the setting off the
    /// file can't go up until it does, so it gets the long timeout, as in
    /// 1.0.2. With it on, the short one, then a single PUT.
    func testASlowAbortIsWaitedOnWithTheSettingOff() async throws {
        for inOnePiece in [false, true] {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            let old = try add("old", to: index)
            FakeBucket.with {
                $0.uploads["old"] = FakeBucket.Upload(key: path(name()))
                $0.abortFault = { _ in .slow(60) }
            }
            try assertStored(try await store(index, limits(inOnePiece: inOnePiece)))
            XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.timeout) }, [inOnePiece ? 15 : 600])
            XCTAssertEqual(sent.starts, inOnePiece ? 0 : 1)
            XCTAssertEqual(sent.puts, inOnePiece ? 1 : 0)
            XCTAssertEqual(index.recordedUploads(destination: old.destination), inOnePiece ? [old] : [])
        }
    }

    /// With the setting off, too, only the first harmless abort is waited on.
    func testWaitsAreLimitedWithTheSettingOff() async throws {
        let index = try BackupIndex(directory: folder())
        for id in ["0", "1", "2"] { try add(id, to: index) }
        FakeBucket.with { $0.abortFault = { _ in .drop(.timedOut) } }
        let error = await failure { _ = try await store(index, limits(inOnePiece: false)) }
        assert(error, is: .drop(.timedOut))
        XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.id) }, ["0"])
        XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.timeout) }, [600])
        XCTAssertEqual(sent, Sent(heads: 1))
    }

    // MARK: What the user sees

    /// The setting is only suggested when it's off and the file needs it.
    func testTheErrorSaysAnEarlierUploadCouldNotBeCancelled() async throws {
        let cases: [(what: String, mayComplete: Bool, limits: UploadLimits, suggests: Bool)] = [
            ("setting off", false, limits(inOnePiece: false), true),
            ("too big for one piece", false, limits(inOnePiece: true, maximumSinglePut: 1_500), false),
            ("may have sent Complete", true, limits(inOnePiece: true), false),
            ("may have sent Complete, setting off", true, limits(inOnePiece: false), false),
        ]
        for (what, mayComplete, limits, suggests) in cases {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            try add("old", mayComplete: mayComplete, to: index)
            FakeBucket.with { $0.abortFault = { _ in .fail(500) } }
            let error = await failure { _ = try await store(index, limits) }
            assert(error, is: .fail(500))
            let text = error?.localizedDescription ?? ""
            let cause = S3Error.http(500, "<Error><Code>Failed</Code></Error>").localizedDescription
            XCTAssertTrue(text.hasPrefix("An earlier upload of this file couldn't be confirmed as cancelled."), what)
            XCTAssertTrue(text.hasSuffix(" Details: \(cause)"), "\(what): \(text)")
            XCTAssertEqual(text.contains("Upload large files in one piece"), suggests, what)
            XCTAssertEqual(text.contains("at most 5 GB"), suggests, what)
        }
    }

    /// Retries, the circuit breaker, pausing and the locked-phone check see
    /// the cause, and treat it exactly as before.
    func testEverythingThatInspectsTheErrorSeesTheCause() {
        let causes: [Error] = [400, 401, 403, 404, 408, 409, 412, 429, 500, 501, 503].map { S3Error.http($0, "") }
            + [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse].map { URLError($0) }
            + [CancellationError(), CocoaError(.fileReadNoPermission), S3Error.network("x")]
        for cause in causes {
            for wrapped in [UnsettledEarlierUpload(cause: cause),
                            UnsettledEarlierUpload(cause: cause, onePieceMayHelp: true)] {
                XCTAssertEqual(S3Client.isTransient(wrapped), S3Client.isTransient(cause), "\(cause)")
                XCTAssertEqual(S3Client.mayMeanOccupied(wrapped), S3Client.mayMeanOccupied(cause), "\(cause)")
                XCTAssertEqual(BackupEngine.isCancellation(wrapped), BackupEngine.isCancellation(cause), "\(cause)")
                for available in [false, true] {
                    XCTAssertEqual(
                        DeviceLock.explains(UnsettledEarlierUpload.cause(of: wrapped), protectedDataAvailable: available),
                        DeviceLock.explains(cause, protectedDataAvailable: available), "\(cause)")
                }
                XCTAssertTrue(wrapped.localizedDescription.contains(cause.localizedDescription))
            }
        }
        // The classifiers really do differ across these, so the checks above mean something.
        XCTAssertTrue(BackupEngine.isCancellation(URLError(.cancelled)))
        XCTAssertTrue(BackupEngine.isCancellation(CancellationError()))
        XCTAssertFalse(BackupEngine.isCancellation(URLError(.timedOut)))
        XCTAssertTrue(DeviceLock.explains(CocoaError(.fileReadNoPermission), protectedDataAvailable: true))
    }

    func testCancellingDuringAbortSendsNothingMore() async throws {
        for mayComplete in [false, true] {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            for id in ["1", "2"] { try add(id, mayComplete: mayComplete, to: index) }
            FakeBucket.with { $0.abortFault = { _ in .hang } }
            let task = Task { try await self.store(index, self.limits(inOnePiece: true)) }
            try await waitUntil("abort") { FakeBucket.with { $0.aborts } == 1 }
            task.cancel()
            let error = await failure { _ = try await task.value }
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled,
                          "\(String(describing: error))")
            XCTAssertEqual(sent, Sent())
            XCTAssertEqual(FakeBucket.with { $0.aborts }, 1)
        }

        // URLSession can report a cancelled request before the task knows.
        FakeBucket.reset()
        let index = try BackupIndex(directory: folder())
        try add("1", to: index)
        FakeBucket.with { $0.abortFault = { _ in .drop(.cancelled) } }
        let error = await failure { _ = try await store(index, limits(inOnePiece: true)) }
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
        XCTAssertEqual(sent, Sent())
    }

    // MARK: Changes while waiting

    /// Each happens while an abort is being waited on.
    func testChangesDuringAnAbortBlock() async throws {
        let changes: [(String, (BackupIndex, MultipartRecord) throws -> Void)] = [
            ("Complete may have been sent", { try $0.markMayComplete($1) }),
            ("the row is gone", { $0.forgetUpload($1) }),
            ("the upload is active", { ActiveUploads.begin($1) }),
        ]
        for (what, change) in changes {
            // The abort of the upload itself, one after it, and one after an
            // upload that was skipped without its own abort.
            for (changed, during) in [("a", "a"), ("a", "z"), ("b", "z")] {
                FakeBucket.reset()
                let index = try BackupIndex(directory: folder())
                for id in ["a", "b"] { try add(id, to: index) }
                try add("z", mayComplete: true, to: index)
                let target = upload(changed)
                defer { ActiveUploads.end(target) }
                FakeBucket.with {
                    $0.abortFault = { $0 == "z" ? nil : .fail(500) }
                    $0.beforeAbort = { id in
                        guard id == during else { return }
                        do { try change(index, target) } catch { XCTFail("\(error)") }
                    }
                }
                let error = await failure { _ = try await store(index, limits(inOnePiece: true)) }
                assert(error, is: .fail(500))
                XCTAssertEqual(sent, Sent(), "\(what): \(changed) during \(during)")
            }
        }
    }

    /// Another task marks the upload, sends Complete and finishes just after
    /// its mark is read. Reading before checking whether it's active would
    /// miss that.
    func testActiveIsCheckedBeforeTheMarkIsRead() async throws {
        let ledger = HookedLedger(try BackupIndex(directory: folder()))
        let target = try add("a", to: ledger.index)
        defer { ActiveUploads.end(target) }
        ledger.read = { upload, answer in
            if ActiveUploads.contains(upload) {
                try? ledger.index.markMayComplete(upload)
                ActiveUploads.end(upload)
            }
            return answer
        }
        FakeBucket.with {
            $0.abortFault = { _ in .fail(500) }
            $0.beforeAbort = { _ in ActiveUploads.begin(target) }
        }
        _ = await failure { _ = try await store(ledger, limits(inOnePiece: true)) }
        XCTAssertEqual(sent, Sent())
    }

    func testAFailedReadBlocks() async throws {
        // Both reads, then only the one after the abort.
        for readsThatWork in [0, 1] {
            FakeBucket.reset()
            let ledger = HookedLedger(try BackupIndex(directory: folder()))
            try add("a", to: ledger.index)
            var reads = 0
            ledger.read = { _, answer in
                reads += 1
                return reads <= readsThatWork ? answer : false
            }
            FakeBucket.with { $0.abortFault = { _ in .fail(500) } }
            _ = await failure { _ = try await store(ledger, limits(inOnePiece: true)) }
            XCTAssertEqual(sent, Sent())
            XCTAssertEqual(FakeBucket.with { $0.abortRequests.map(\.timeout) }, [readsThatWork == 0 ? 600 : 15])
        }

        // A real failed read.
        let folder = try folder()
        let index = try BackupIndex(directory: folder)
        let upload = try add("a", to: index)
        XCTAssertTrue(index.neverSentComplete(upload))
        let other = try SQLiteDatabase(path: folder.appendingPathComponent("index.sqlite").path)
        try other.execThrowing("ALTER TABLE multipart_uploads RENAME TO elsewhere;")
        XCTAssertFalse(index.neverSentComplete(upload))
        XCTAssertNotNil(index.databaseError)
    }

    // MARK: Clear answers

    func testClearAnswersWorkAsBefore() async throws {
        for (fault, isKept) in [(nil, false), (FakeBucket.AbortFault.fail(404), false), (.fail(403), true)] {
            for mayComplete in [false, true] {
                FakeBucket.reset()
                let index = try BackupIndex(directory: folder())
                let old = try add("old", mayComplete: mayComplete, to: index)
                FakeBucket.with {
                    $0.uploads["old"] = FakeBucket.Upload(key: path(name()))
                    $0.abortFault = { _ in fault }
                }
                try assertStored(try await store(index, limits(inOnePiece: false)))
                XCTAssertEqual(FakeBucket.with { $0.initiated }, 1, "Multipart is still allowed")
                XCTAssertEqual(index.recordedUploads(destination: old.destination), isKept ? [old] : [])
            }
        }
    }

    // MARK: Saved rows

    private let oldTable = """
        CREATE TABLE multipart_uploads (
            uploadID TEXT NOT NULL, destination TEXT NOT NULL, key TEXT NOT NULL,
            startedAt REAL NOT NULL, refusals INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (destination, key, uploadID)
        );
        """
    private let oldInsert =
        "INSERT OR REPLACE INTO multipart_uploads(uploadID, destination, key, startedAt) VALUES(?,?,?,?);"
    private let oldTrim = """
        DELETE FROM multipart_uploads WHERE rowid NOT IN
            (SELECT rowid FROM multipart_uploads ORDER BY startedAt DESC, rowid DESC LIMIT ?);
        """

    private func values(_ upload: MultipartRecord, at time: Date = Date()) -> [SQLiteDatabase.SQLiteValue] {
        [.text(upload.uploadID), .text(upload.destination), .text(upload.key), .date(time)]
    }

    func testRowsFromOlderVersionsStillBlock() async throws {
        let folder = try folder()
        let old = try SQLiteDatabase(path: folder.appendingPathComponent("index.sqlite").path)
        try old.execThrowing(oldTable)
        try old.execThrowing(oldInsert, values(upload("from 1.0.2")))
        for _ in 0..<3 {
            let index = try BackupIndex(directory: folder)
            XCTAssertFalse(index.neverSentComplete(upload("from 1.0.2")))
            XCTAssertNil(index.databaseError)
        }
        FakeBucket.with { $0.abortFault = { _ in .fail(500) } }
        let index = try BackupIndex(directory: folder)
        _ = await failure { _ = try await store(index, limits(inOnePiece: true)) }
        XCTAssertEqual(sent, Sent())

        // After a downgrade, for a new row and for an ID that's used again.
        try add("new", to: index)
        XCTAssertTrue(index.neverSentComplete(upload("new")))
        for id in ["after a downgrade", "new"] { try old.execThrowing(oldInsert, values(upload(id))) }
        XCTAssertEqual(try marks(in: folder), ["from 1.0.2": 1, "new": 1, "after a downgrade": 1])
        let reopened = try BackupIndex(directory: folder)
        for id in ["from 1.0.2", "new", "after a downgrade"] {
            XCTAssertFalse(reopened.neverSentComplete(upload(id)), id)
        }
    }

    func testAFailedMigrationStopsTheIndexOpening() throws {
        let folder = try folder()
        let old = try SQLiteDatabase(path: folder.appendingPathComponent("index.sqlite").path)
        // A view can't be given a column.
        try old.execThrowing("""
            CREATE VIEW multipart_uploads AS SELECT 'id' AS uploadID, 'd' AS destination,
                'k' AS key, 1.0 AS startedAt, 0 AS refusals;
            """)
        XCTAssertThrowsError(try BackupIndex(directory: folder))
    }

    func testAReusedIDKeepsItsMark() throws {
        let folder = try folder()
        let index = try BackupIndex(directory: folder)
        let reused = try add("id", mayComplete: true, to: index)
        for _ in 0..<2 {
            try index.recordUpload(reused)
            XCTAssertFalse(index.neverSentComplete(reused))
        }
        // It's still kept when there are too many.
        for number in 0..<MultipartRecord.maximumKept { try add("\(number)", mayComplete: true, to: index) }
        try index.recordUpload(reused, at: .distantPast)
        XCTAssertEqual(try marks(in: folder)["id"], 1)
        XCTAssertFalse(try BackupIndex(directory: folder).neverSentComplete(reused))
    }

    func testEachKindHasItsOwnLimit() throws {
        let limit = MultipartRecord.maximumKept
        for firstMayComplete in [false, true] {
            let folder = try folder()
            let index = try BackupIndex(directory: folder)
            for number in 0..<5 { try add("first \(number)", mayComplete: firstMayComplete, to: index) }
            for number in 0..<(limit + 5) {
                try add("\(number)", mayComplete: !firstMayComplete, to: index)
            }
            func count(_ mark: Int) throws -> Int { try marks(in: folder).values.filter { $0 == mark }.count }
            XCTAssertEqual(try count(firstMayComplete ? 1 : 0), 5, "The other kind can't push these out")
            // Saving the mark removes nothing, so there can be one more.
            XCTAssertEqual(try count(firstMayComplete ? 0 : 1), firstMayComplete ? limit : limit + 1)

            let late = upload("clock went back")
            try index.recordUpload(late, at: .distantPast)
            XCTAssertTrue(index.neverSentComplete(late), "A new row is always kept")
            XCTAssertLessThanOrEqual(try count(0), limit)
            XCTAssertLessThanOrEqual(try count(1), limit)
        }
    }

    /// Compared with what 1.0.2's own SQL keeps, on the same random changes.
    func testKeepsEveryRowThat102Would() throws {
        struct Random: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ (state >> 33)
            }
        }
        // How often, out of 10, a row gets the mark.
        for (seed, markRate) in [(UInt64(1), 1), (2, 5), (3, 9)] {
            var random = Random(state: seed)
            let index = try BackupIndex(directory: folder())
            let old = try SQLiteDatabase(path: try folder().appendingPathComponent("old.sqlite").path)
            try old.execThrowing(oldTable)
            var time = Date(timeIntervalSince1970: 1_000)
            var all: [MultipartRecord] = []
            for number in 0..<420 {
                time += Double(Int.random(in: 0...1, using: &random))   // some at the same time
                let new = MultipartRecord(destination: "d\(number % 3)", key: "k\(number)", uploadID: "id")
                all.append(new)
                try index.recordUpload(new, at: time)
                try old.execThrowing(oldInsert, values(new, at: time))
                try old.execThrowing(oldTrim, [.int(Int64(MultipartRecord.maximumKept))])

                // Mark or forget something at random, if it's still there.
                let kept = (0..<3).flatMap { index.recordedUploads(destination: "d\($0)") }
                if Int.random(in: 0..<10, using: &random) < markRate,
                   let marked = kept.randomElement(using: &random) {
                    try index.markMayComplete(marked)
                }
                if Int.random(in: 0..<10, using: &random) == 0, let gone = kept.randomElement(using: &random) {
                    index.forgetUpload(gone)
                    try old.execThrowing(
                        "DELETE FROM multipart_uploads WHERE destination=? AND key=? AND uploadID=?;",
                        [.text(gone.destination), .text(gone.key), .text(gone.uploadID)])
                }

                let now = Set((0..<3).flatMap { index.recordedUploads(destination: "d\($0)") })
                let before = Set(try old.query("SELECT destination, key, uploadID FROM multipart_uploads;", []) {
                    MultipartRecord(destination: $0.text(0), key: $0.text(1), uploadID: $0.text(2))
                })
                XCTAssertTrue(before.isSubset(of: now), "seed \(seed), row \(number)")
                if !before.isSubset(of: now) { return }
            }
        }
    }

    /// Old rows for another destination, which nothing settles, mustn't make
    /// files push out each other's rows and start again on every run.
    func testFilesDoNotStartAgainOnEveryRun() async throws {
        for (stale, files) in [(199, 2), (150, 100)] {
            FakeBucket.reset()
            let index = try BackupIndex(directory: folder())
            for number in 0..<stale {
                let upload = MultipartRecord(destination: "earlier", key: "\(number)", uploadID: "id")
                try index.recordUpload(upload)
                try index.markMayComplete(upload)
            }
            FakeBucket.with {
                $0.abortFault = { _ in .fail(500) }
                $0.failingParts = [1: 10_000]
                $0.failingPartStatus = 400
            }
            var starts: [Int] = []
            for _ in 0..<3 {
                let before = sent.starts
                for number in 0..<files {
                    let aborts = FakeBucket.with { $0.aborts }
                    _ = await failure {
                        _ = try await store(index, limits(inOnePiece: false),
                                            data: content + Data("\(number)".utf8))
                    }
                    try await waitUntil("abort") { FakeBucket.with { $0.aborts } > aborts }
                }
                starts.append(sent.starts - before)
            }
            XCTAssertEqual(starts, [files, 0, 0], "\(stale) old rows, \(files) files")
        }
    }

    // MARK: Checkpoints

    func testTheMarkNeverReachesACheckpoint() throws {
        let index = try BackupIndex(directory: folder())
        try add("secret-id", mayComplete: true, to: index)
        let snapshot = dir.appendingPathComponent("snapshot.sqlite")
        try index.snapshot(to: snapshot)
        let bytes = try Data(contentsOf: snapshot)
        for text in ["multipart_uploads", "mayComplete", "secret-id"] {
            XCTAssertNil(bytes.range(of: Data(text.utf8)), text)
        }
    }
}

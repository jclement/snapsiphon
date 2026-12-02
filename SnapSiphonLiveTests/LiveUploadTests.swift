import XCTest
@testable import SnapSiphon

/// Real uploads of each size over real HTTPS, through the pass-through proxy,
/// checked against what nanos3 actually stored. Default limits: multipart
/// above 64 MiB once encrypted, in 64 MiB parts.
final class LiveUploadTests: LiveTestCase {

    /// Uploads `file`, then checks the request kinds the proxy saw, that the
    /// object decrypts to the original, and that nothing is left unfinished.
    @discardableResult
    private func upload(_ file: URL, inOnePiece: Bool = false, expectParts: Int?,
                        file sourceFile: StaticString = #filePath, line: UInt = #line) async throws -> BlobStore.Stored {
        let index = try newIndex()
        let c = client(ledger: index, inOnePiece: inOnePiece)
        let lock = NSLock()
        var seen: [Double] = []
        let stored = try await store(file, with: c) { p in lock.withLock { seen.append(p) } }
        XCTAssertFalse(stored.alreadyPresent, file: sourceFile, line: line)
        let key = blobKey(stored.uuid)
        let ops = try await ops(for: key)
        if let expectParts {
            XCTAssertEqual(ops.filter { $0 == "create" }.count, 1, "\(ops)", file: sourceFile, line: line)
            XCTAssertEqual(ops.filter { $0 == "part" }.count, expectParts, "\(ops)", file: sourceFile, line: line)
            XCTAssertEqual(ops.filter { $0 == "complete" }.count, 1, "\(ops)", file: sourceFile, line: line)
            XCTAssertFalse(ops.contains("put"), "\(ops)", file: sourceFile, line: line)
        } else {
            XCTAssertEqual(ops.filter { $0 == "put" }.count, 1, "\(ops)", file: sourceFile, line: line)
            XCTAssertFalse(ops.contains("create") || ops.contains("part"), "\(ops)", file: sourceFile, line: line)
        }
        let progress = lock.withLock { seen }
        XCTAssertEqual(progress, progress.sorted(), "progress never goes backwards", file: sourceFile, line: line)
        XCTAssertEqual(progress.last, 1, file: sourceFile, line: line)
        let stored_ = try await blobs()
        XCTAssertEqual(stored_[key], stored.encryptedBytes, "stored size", file: sourceFile, line: line)
        try await assertDecrypts(key: key, to: file, file: sourceFile, line: line)
        try await assertNoPendingUploads(file: sourceFile, line: line)
        XCTAssertEqual(index.recordedUploads(destination: c.config.destinationID), [],
                       "nothing left on record", file: sourceFile, line: line)
        return stored
    }

    func testSmallFileIsOnePut() async throws {
        try await upload(try randomFile(bytes: 300_000), expectParts: nil)
    }

    /// Just under the threshold once age adds its overhead.
    func testJustUnderTheThresholdIsOnePut() async throws {
        let stored = try await upload(try randomFile(bytes: (64 << 20) - (256 << 10)), expectParts: nil)
        XCTAssertLessThanOrEqual(stored.encryptedBytes, 64 << 20)
    }

    /// 64 MiB of plaintext is just over the threshold once encrypted.
    func testExactly64MiBOfPlaintextIsJustOver() async throws {
        let stored = try await upload(try randomFile(mebibytes: 64), expectParts: 2)
        XCTAssertGreaterThan(stored.encryptedBytes, 64 << 20)
    }

    func testJustOverTheThresholdUsesTwoParts() async throws {
        try await upload(try randomFile(mebibytes: 65), expectParts: 2)
    }

    func testSeveralHundredMiBUsesSeveralParts() async throws {
        try await upload(try randomFile(mebibytes: 300), expectParts: 5)
    }

    /// Opt-in: LIVE_LARGE=1 (mise run test:live:large).
    func testMultiGigabyteFile() async throws {
        guard env.large else { throw XCTSkip("Set LIVE_LARGE=1 for the multi-GB case") }
        // 3079 MiB, plus age's 16 bytes per 64 KiB, is 49 parts of 64 MiB.
        try await upload(try randomFile(mebibytes: 3 * 1024 + 7), expectParts: 49)
    }

    // MARK: Upload large files in one piece

    func testOnePieceSettingSendsALargeFileWithOnePut() async throws {
        try await upload(try randomFile(mebibytes: 70), inOnePiece: true, expectParts: nil)
        // And off again: a new large file uses multipart.
        try await upload(try randomFile(mebibytes: 70), inOnePiece: false, expectParts: 2)
    }

    /// The same file again finds its copy and sends nothing more.
    func testSecondBackupSendsNothing() async throws {
        let file = try randomFile(mebibytes: 70)
        let first = try await upload(file, expectParts: 2)
        try await proxy.clear()
        let again = try await store(file, with: client(ledger: try newIndex()))
        XCTAssertTrue(again.alreadyPresent)
        XCTAssertEqual(again.uuid, first.uuid)
        let ops = try await ops(for: blobKey(first.uuid))
        XCTAssertEqual(ops, ["head"], "only a HEAD")
    }

    /// The speed limit holds over real HTTPS, multipart included.
    func testSpeedLimit() async throws {
        let file = try randomFile(mebibytes: 12)
        let small = UploadLimits(multipartThreshold: 8 << 20, partSize: 5 << 20)
        let c = client(limits: small, ledger: try newIndex())
        let start = Date()
        let stored = try await store(file, with: c, rate: 4_000_000)
        let seconds = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(seconds, 2.8, "12 MiB at 4 MB/s")
        XCTAssertLessThan(seconds, 12)
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }
}

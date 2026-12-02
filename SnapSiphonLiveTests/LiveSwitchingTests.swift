import XCTest
@testable import SnapSiphon

/// The test plan's switching steps at real sizes (64 MiB threshold and
/// parts), one layer below the engine: a file is paused partway, the
/// "Upload large files in one piece" setting changes, and the file is sent
/// again with a new client, as the engine's Resume does (a backup keeps its
/// client until it's paused). The proxy slows the link so a pause lands
/// mid-request.
final class LiveSwitchingTests: LiveTestCase {

    /// Starts storing `file`, and cancels once it's partway. Returns once the
    /// proxy has logged the cut `op` request (it logs a request when it ends).
    private func pauseHalfway(_ file: URL, client: S3Client, cutting op: String) async throws {
        let partway = expectation(description: "partway")
        let flag = Flag()
        let task = Task {
            try await self.store(file, with: client) { p in
                if p > 0.3, flag.set() { partway.fulfill() }
            }
        }
        await fulfillment(of: [partway], timeout: 120)
        task.cancel()
        _ = await failure { _ = try await task.value }
        let key = blobKey(try blobName(file))
        try await waitUntil("the cut \(op) is logged") { try await self.ops(for: key).contains(op) }
    }

    /// Paused during a multipart upload, setting turned on, resumed: the old
    /// upload is aborted and the file goes in one PUT.
    func testPauseDuringMultipartThenOnePiece() async throws {
        let file = try randomFile(mebibytes: 70), key = blobKey(try blobName(file))
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "part", action: "slow", bytesPerSec: 20_000_000)])
        try await pauseHalfway(file, client: client(ledger: index, inOnePiece: false), cutting: "part")
        try await waitUntil("the paused upload is aborted") { try await self.pendingUploads().isEmpty }
        let got1 = try await blobs()
        XCTAssertEqual(got1, [:], "nothing damaged stored")

        try await proxy.set([])
        let before = try await ops(for: key).count
        let stored = try await store(file, with: client(ledger: index, inOnePiece: true))
        let sent = Array(try await ops(for: key).dropFirst(before))
        XCTAssertEqual(sent.filter { $0 == "put" }.count, 1, "\(sent)")
        XCTAssertFalse(sent.contains("create") || sent.contains("part"), "\(sent)")
        XCTAssertFalse(stored.alreadyPresent)
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
        XCTAssertEqual(index.recordedUploads(destination: config().destinationID), [])
    }

    /// Paused during a single PUT, setting turned off, resumed: multipart.
    func testPauseDuringOnePieceThenMultipart() async throws {
        let file = try randomFile(mebibytes: 70), key = blobKey(try blobName(file))
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "put", minBytes: 1 << 20, action: "slow", bytesPerSec: 20_000_000)])
        try await pauseHalfway(file, client: client(ledger: index, inOnePiece: true), cutting: "put")
        let got2 = try await blobs()
        XCTAssertEqual(got2, [:], "nothing damaged stored")

        try await proxy.set([])
        let before = try await ops(for: key).count
        let stored = try await store(file, with: client(ledger: index, inOnePiece: false))
        let sent = Array(try await ops(for: key).dropFirst(before))
        XCTAssertTrue(sent.contains("create") && sent.contains("complete"), "\(sent)")
        XCTAssertFalse(sent.contains("put"), "\(sent)")
        XCTAssertFalse(stored.alreadyPresent)
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
    }

    /// Paused while the server is finishing the multipart upload: the
    /// finished copy is used whichever way the setting is, and nothing is
    /// sent again.
    func testAFinishedUploadIsUsedAfterSwitching() async throws {
        let file = try randomFile(mebibytes: 70), key = blobKey(try blobName(file))
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "complete", times: 1, action: "hang", forward: true, seconds: 30)])
        let task = Task { try await self.store(file, with: self.client(ledger: index, inOnePiece: false)) }
        try await waitUntil("the server finished the upload") { try await self.blobs()[key] != nil }
        task.cancel()
        _ = try? await task.value
        try await proxy.set([])
        let before = try await ops(for: key).count
        let stored = try await store(file, with: client(ledger: index, inOnePiece: true))
        let sent = Array(try await ops(for: key).dropFirst(before))
        XCTAssertTrue(stored.alreadyPresent, "the finished copy is used")
        XCTAssertFalse(sent.contains { ["put", "create", "part"].contains($0) }, "\(sent)")
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
    }

    /// The test plan's proxy check at real sizes: part 2 refused and aborts
    /// answered 500, setting off. The file fails, then fails twice more
    /// sending nothing new; with the setting on it's one PUT; once aborts
    /// work, a later run removes the leftover upload.
    func testRefusedPartAndAbortAtRealSize() async throws {
        let file = try randomFile(mebibytes: 70), key = blobKey(try blobName(file))
        let index = try newIndex()
        try await proxy.set([.status("part", 400, code: "BadRequest", part: 2),
                             .status("abort", 500, code: "InternalError")])
        _ = await failure { _ = try await store(file, with: client(ledger: index)) }
        try await waitUntil("abort sent") { try await self.ops(for: key).contains("abort") }
        try await proxy.set([.status("abort", 500, code: "InternalError")])
        for _ in 1...2 {
            let before = try await ops(for: key).count
            _ = await failure { _ = try await store(file, with: client(ledger: index)) }
            let sent = Array(try await ops(for: key).dropFirst(before))
            XCTAssertFalse(sent.contains { ["create", "part", "put"].contains($0) }, "\(sent)")
        }
        let before = try await ops(for: key).count
        _ = try await store(file, with: client(ledger: index, inOnePiece: true))
        let sent = Array(try await ops(for: key).dropFirst(before))
        XCTAssertEqual(sent.filter { $0 == "put" }.count, 1, "\(sent)")
        try await assertDecrypts(key: key, to: file)
        let left = try await pendingUploads().count
        XCTAssertEqual(left, 1, "kept until aborts work")
        try await proxy.set([])
        await client(ledger: index).cleanUpEarlierUploads()
        try await assertNoPendingUploads()
    }
}

import XCTest
@testable import SnapSiphon

/// Multipart recovery (B9.1 and the rules before it) against nanos3, with
/// faults made on the wire by tools/live/faultproxy. Each test checks the
/// server afterwards: what's stored, that it decrypts to the original, and
/// which unfinished uploads are left (from ListMultipartUploads).
///
/// Most use small limits (multipart above 8 MiB, 5 MiB parts) so a file has
/// three parts and runs take seconds. The code paths are the same as at
/// 64 MiB; LiveUploadTests and LiveSwitchingTests cover the real sizes.
final class LiveFaultTests: LiveTestCase {
    let small = UploadLimits(multipartThreshold: 8 << 20, partSize: 5 << 20)

    private func smallFile() throws -> URL { try randomFile(mebibytes: 12) }

    private func key(_ file: URL) throws -> String { blobKey(try blobName(file)) }

    private func waitForAbort(_ key: String, count: Int = 1, seconds: Double = 90) async throws {
        try await waitUntil("abort sent", seconds: seconds) {
            try await self.ops(for: key).filter { $0 == "abort" }.count >= count
        }
    }

    // MARK: Ordinary faults, retried

    func testPartCutHalfwayIsRetried() async throws {
        let file = try smallFile()
        try await proxy.set([ProxyRule(op: "part", part: 2, times: 1, action: "drop", afterBytes: 1 << 20)])
        let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
        let parts = try await proxy.log(for: blobKey(stored.uuid)).filter { $0.op == "part" }.compactMap(\.part)
        XCTAssertEqual(parts.filter { $0 == 2 }.count, 2, "part 2 sent again: \(parts)")
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }

    func testBurstsOf5xxAreRetried() async throws {
        let file = try smallFile()
        try await proxy.set([
            .status("create", 500, code: "InternalError", times: 1),
            .status("part", 503, code: "SlowDown", times: 2),
            .status("complete", 502, code: "BadGateway", times: 1),
            .status("head", 503, code: "SlowDown", times: 1),
        ])
        let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }

    func testConnectionResetsAreRetried() async throws {
        let file = try smallFile()
        try await proxy.set([
            ProxyRule(op: "head", times: 1, action: "reset"),
            ProxyRule(op: "part", part: 3, times: 1, action: "reset"),
        ])
        let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }

    func testSlowLinkStillFinishes() async throws {
        let file = try smallFile()
        try await proxy.set([ProxyRule(op: "part", action: "slow", bytesPerSec: 3_000_000)])
        let start = Date()
        let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 3.5, "12 MiB at 3 MB/s")
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }

    /// A single PUT whose connection is cut is sent again.
    func testPutCutHalfwayIsRetried() async throws {
        let file = try randomFile(mebibytes: 3)
        try await proxy.set([ProxyRule(op: "put", times: 1, action: "drop", afterBytes: 1 << 20)])
        let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
        let got1 = try await ops(for: blobKey(stored.uuid)).filter { $0 == "put" }.count
        XCTAssertEqual(got1, 2)
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
    }

    // MARK: Lost replies

    /// The server completes, the reply is lost. The retry gets NoSuchUpload,
    /// and the stored object is found and used.
    func testLostCompleteReplyIsSuccess() async throws {
        for credential in ["live.rw", "live.append"] {
            try await proxy.clear()
            let file = try smallFile()
            let index = try newIndex()
            let c = client(credential, limits: small, ledger: index)
            try await proxy.set([ProxyRule(op: "complete", times: 1, action: "lose_reply")])
            let stored = try await store(file, with: c)
            XCTAssertNil(stored.replacedUUID, credential)
            let completes = try await proxy.log(for: blobKey(stored.uuid)).filter { $0.op == "complete" }
            XCTAssertEqual(completes.map(\.upstream), [200, 404], "\(credential): \(completes)")
            try await assertDecrypts(key: blobKey(stored.uuid), to: file)
            try await assertNoPendingUploads(credential)
            let left = index.recordedUploads(destination: c.config.destinationID)
            if credential == "live.rw" {
                XCTAssertEqual(left, [], credential)
            } else {
                // The app aborts the finished upload to be sure, and nanos3
                // refuses an append key's abort, so the row stays on record
                // (bounded, see MultipartRecord.maximumKept). Nothing is left
                // on the server.
                XCTAssertLessThanOrEqual(left.count, 1, credential)
                let aborts = try await proxy.log(for: blobKey(stored.uuid)).filter { $0.op == "abort" }
                XCTAssertEqual(aborts.map(\.upstream), left.isEmpty ? aborts.map(\.upstream) : [403], credential)
            }
        }
        let got2 = try await blobs().count
        XCTAssertEqual(got2, 2, "one object per file, under its own name")
    }

    /// A PUT whose reply is lost is sent again. Storage that can't overwrite
    /// refuses the second one, and the first is found and used.
    func testLostPutReplyThenRefusedRetryIsSuccess() async throws {
        for credential in ["live.rw", "live.append", "appendbucket.rw"] {
            try await proxy.clear()
            let file = try randomFile(mebibytes: 2)
            try await proxy.set([ProxyRule(op: "put", times: 1, action: "lose_reply")])
            let c = client(credential, limits: small, ledger: try newIndex())
            let stored = try await store(file, with: c)
            XCTAssertNil(stored.replacedUUID, credential)
            let puts = try await proxy.log(for: blobKey(stored.uuid)).filter { $0.op == "put" }
            XCTAssertEqual(puts.first?.upstream, 200, "\(credential): \(puts)")
            XCTAssertGreaterThanOrEqual(puts.count, 2, "\(credential): \(puts)")
            let bucket = env.keys[credential]!.bucket
            try await assertDecrypts(key: blobKey(stored.uuid), to: file, bucket: bucket)
        }
    }

    // MARK: Storage that won't start a multipart upload

    /// No multipart (501, 405, NotImplemented), or a refusal a PUT might get
    /// past (403, 404): the file goes in one PUT, with nothing left behind.
    func testRefusedStartFallsBackToASinglePut() async throws {
        let refusals: [(Int, String)] = [(501, "NotImplemented"), (400, "NotImplemented"),
                                         (403, "AccessDenied"), (404, "NotFound")]
        for (status, code) in refusals {
            try await proxy.clear()
            let file = try smallFile()
            try await proxy.set([.status("create", status, code: code)])
            let stored = try await store(file, with: client(limits: small, ledger: try newIndex()))
            let ops = try await ops(for: blobKey(stored.uuid))
            XCTAssertEqual(ops.filter { $0 == "create" }.count, 1, "\(status): \(ops)")
            XCTAssertTrue(ops.contains("put"), "\(status): \(ops)")
            XCTAssertFalse(ops.contains("part"), "\(status): \(ops)")
            try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        }
        try await assertNoPendingUploads()
    }

    /// A proxy that refuses large requests with 413: with the setting on the
    /// file fails and nothing is stored; with it off, multipart gets it there.
    func testA413ForALargeSinglePut() async throws {
        let file = try randomFile(mebibytes: 70)
        var rules = [ProxyRule.status("put", 413, code: "EntityTooLarge")]
        rules[0].minBytes = 64 << 20
        try await proxy.set(rules)
        let index = try newIndex()
        let error = await failure { _ = try await store(file, with: client(ledger: index, inOnePiece: true)) }
        guard case S3Error.http(413, _)? = error else { return XCTFail("\(String(describing: error))") }
        let got3 = try await blobs()
        XCTAssertEqual(got3, [:], "nothing stored")
        let stored = try await store(file, with: client(ledger: index, inOnePiece: false))
        let got4 = try await ops(for: blobKey(stored.uuid)).contains("complete")
        XCTAssertTrue(got4)
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        try await assertNoPendingUploads()
    }

    // MARK: B9.1: an unknown Abort with the mark at 0

    /// The test plan's proxy check, with each kind of unclear answer to an
    /// abort: storage refuses part 2, so the upload fails and its abort gets
    /// no clear answer. With the setting off, later backups send nothing but
    /// a HEAD (no new upload, part or PUT). With it on, the file goes in one
    /// PUT. Once aborts work, cleanup removes the leftover upload.
    func testUnknownAbortWithTheMarkAtZero() async throws {
        let faults: [(String, ProxyRule)] = [
            ("500", .status("abort", 500, code: "InternalError")),
            ("reset", ProxyRule(op: "abort", action: "reset")),
            ("timeout", ProxyRule(op: "abort", action: "hang")),
        ]
        for (label, abortFault) in faults {
            try await proxy.clear()
            prefix = "t/abort0-\(label)-\(UUID().uuidString.prefix(8))"
            let file = try smallFile(), key = try key(file)
            let index = try newIndex(label)
            try await proxy.set([.status("part", 400, code: "BadRequest", part: 2), abortFault])

            _ = await failure { _ = try await store(file, with: client(limits: small, ledger: index)) }
            try await waitForAbort(key)
            let destination = config().destinationID
            let recorded = index.recordedUploads(destination: destination)
            XCTAssertEqual(recorded.count, 1, label)
            XCTAssertEqual(recorded.map { index.neverSentComplete($0) }, [true], "\(label): mark at 0")
            let got5 = try await pendingUploads().map(\.uploadID)
            XCTAssertEqual(got5, recorded.map(\.uploadID),
                           "\(label): the server still has the upload")

            // Part 2 works again, aborting still doesn't. With the setting
            // off, the file can't be sent until the abort is settled, so the
            // app waits as long as for any request (78c3445). A hang is held
            // here for 20 s, then cut, which is still no clear answer; an
            // endless one would cost a whole run's timeout.
            let offFault = label == "timeout"
                ? ProxyRule(op: "abort", action: "hang", seconds: 20) : abortFault
            try await proxy.set([offFault])
            for run in 1...2 {
                let before = try await ops(for: key).count
                let started = Date()
                _ = await failure { _ = try await store(file, with: client(limits: small, ledger: index)) }
                if label == "timeout" {
                    XCTAssertGreaterThan(Date().timeIntervalSince(started), 19,
                                         "run \(run): waited past the short abort timeout")
                }
                let sent = Array(try await ops(for: key).dropFirst(before))
                XCTAssertFalse(sent.contains { ["create", "part", "complete", "put"].contains($0) },
                               "\(label) run \(run): \(sent)")
                XCTAssertTrue(sent.contains("head"), "\(label) run \(run): \(sent)")
            }
            let got6 = try await pendingUploads().count
            XCTAssertEqual(got6, 1, label)

            // The setting on: the abort gets the short timeout (the hang is
            // endless again), then one PUT.
            try await proxy.set([abortFault])
            let before = try await ops(for: key).count
            let stored = try await store(file, with: client(limits: small, ledger: index, inOnePiece: true))
            let sent = Array(try await ops(for: key).dropFirst(before))
            XCTAssertEqual(sent.filter { $0 == "put" }.count, 1, "\(label): \(sent)")
            XCTAssertFalse(sent.contains("create") || sent.contains("part"), "\(label): \(sent)")
            try await assertDecrypts(key: key, to: file)
            let got7 = try await pendingUploads().count
            XCTAssertEqual(got7, 1, "\(label): kept for later cleanup")

            // Aborting works again: a later run's cleanup removes it.
            try await proxy.set([])
            await client(limits: small, ledger: index).cleanUpEarlierUploads()
            try await assertNoPendingUploads(label)
            XCTAssertEqual(index.recordedUploads(destination: destination), [], label)
        }
    }

    /// The setting decides nothing about a file that's already stored.
    func testAnObjectAlreadyThereIsReusedWhileAbortFails() async throws {
        let file = try smallFile(), key = try key(file)
        let index = try newIndex()
        let stored = try await store(file, with: client(limits: small, ledger: index))
        try await proxy.set([.status("part", 400, code: "BadRequest", part: 2),
                             .status("abort", 500, code: "InternalError")])
        let other = try smallFile()
        _ = await failure { _ = try await store(other, with: client(limits: small, ledger: index)) }
        try await waitForAbort(try self.key(other))
        try await proxy.set([.status("abort", 500, code: "InternalError")])
        for inOnePiece in [false, true] {
            try await proxy.clear()
            try await proxy.set([.status("abort", 500, code: "InternalError")])
            let again = try await store(file, with: client(limits: small, ledger: index, inOnePiece: inOnePiece))
            XCTAssertTrue(again.alreadyPresent)
            XCTAssertEqual(again.uuid, stored.uuid)
            let got8 = try await ops(for: key)
            XCTAssertEqual(got8, ["head"])
        }
    }

    // MARK: B9.1: the mark at 1

    /// Complete was sent, but its connection was cut before the server saw
    /// it, and aborts get no clear answer. Every later run is blocked before
    /// even a HEAD, whatever the setting, until an abort gets a clear answer.
    func testTheMarkAtOneBlocksEverythingUntilAnAbortWorks() async throws {
        let file = try smallFile(), key = try key(file)
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "complete", action: "reset"),
                             .status("abort", 500, code: "InternalError")])
        let error = await failure { _ = try await store(file, with: client(limits: small, ledger: index)) }
        XCTAssertNotNil(error)
        let recorded = index.recordedUploads(destination: config().destinationID)
        XCTAssertEqual(recorded.map { index.neverSentComplete($0) }, [false], "mark at 1")
        let got9 = try await pendingUploads().count
        XCTAssertEqual(got9, 1, "Complete never reached the server")
        let got10 = try await blobs()
        XCTAssertEqual(got10, [:])

        try await proxy.set([.status("abort", 500, code: "InternalError")])
        for inOnePiece in [false, true] {
            let before = try await ops(for: key).count
            _ = await failure {
                _ = try await store(file, with: client(limits: small, ledger: index, inOnePiece: inOnePiece))
            }
            let sent = Array(try await ops(for: key).dropFirst(before))
            XCTAssertEqual(Set(sent), ["abort"], "not even a HEAD, setting \(inOnePiece): \(sent)")
        }
        let got11 = try await blobs()
        XCTAssertEqual(got11, [:])

        // An abort gets through: the upload is gone, and the file is sent.
        try await proxy.set([])
        let stored = try await store(file, with: client(limits: small, ledger: index, inOnePiece: true))
        XCTAssertFalse(stored.alreadyPresent)
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
        XCTAssertEqual(index.recordedUploads(destination: config().destinationID), [])
    }

    /// Complete reached the server, which finished it, but the phone was
    /// cancelled while waiting. The next run settles the old upload (gone),
    /// finds the object and sends nothing again.
    func testCancelledWhileTheServerCompletes() async throws {
        let file = try smallFile(), key = try key(file)
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "complete", times: 1, action: "hang", forward: true, seconds: 30)])
        let task = Task { try await self.store(file, with: self.client(limits: self.small, ledger: index)) }
        try await waitUntil("the server completed") { try await self.blobs()[key] != nil }
        task.cancel()
        _ = try? await task.value
        try await proxy.set([])
        let again = try await store(file, with: client(limits: small, ledger: index))
        XCTAssertTrue(again.alreadyPresent, "the completed copy is used")
        XCTAssertNil(again.replacedUUID)
        let sent = try await ops(for: key)
        XCTAssertFalse(sent.dropFirst(sent.lastIndex(of: "complete").map { $0 + 1 } ?? 0)
            .contains { ["create", "part", "put"].contains($0) }, "\(sent)")
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
        let got12 = try await blobs().count
        XCTAssertEqual(got12, 1)
        XCTAssertEqual(index.recordedUploads(destination: config().destinationID), [])
    }

    // MARK: B9.1: refused aborts

    /// nanos3 refuses an append-only key's abort as a delete. A refusal is a
    /// clear answer: the upload can't complete, so later backups go ahead
    /// with multipart, and the refused upload is the one thing left behind.
    func testAbortRefusedByStorageThatTreatsItAsADelete() async throws {
        let file = try smallFile(), key = try key(file)
        let index = try newIndex()
        try await proxy.set([.status("part", 400, code: "BadRequest", part: 2)])
        _ = await failure { _ = try await store(file, with: client("live.append", limits: small, ledger: index)) }
        try await waitForAbort(key)
        let aborts = try await proxy.log(for: key).filter { $0.op == "abort" }
        XCTAssertEqual(aborts.map(\.upstream), [403], "nanos3 refuses it")
        let left = try await pendingUploads()
        XCTAssertEqual(left.count, 1)

        try await proxy.set([])
        let stored = try await store(file, with: client("live.append", limits: small, ledger: index))
        let got13 = try await ops(for: key).contains("complete")
        XCTAssertTrue(got13)
        try await assertDecrypts(key: blobKey(stored.uuid), to: file)
        let got14 = try await pendingUploads()
        XCTAssertEqual(got14, left, "exactly the refused upload is left")
    }

    /// Refusals the app knows (403, 501) let multipart go on. 409 and 412 are
    /// not refusals the app trusts, so they count as unclear: the setting off
    /// sends nothing more, the setting on sends one PUT.
    func testRefusedAbortStatuses() async throws {
        for (status, code, clear) in [(403, "AccessDenied", true), (501, "NotImplemented", true),
                                      (409, "OperationAborted", false), (412, "PreconditionFailed", false)] {
            try await proxy.clear()
            prefix = "t/refused-\(status)-\(UUID().uuidString.prefix(8))"
            let file = try smallFile(), key = try key(file)
            let index = try newIndex("\(status)")
            try await proxy.set([.status("part", 400, code: "BadRequest", part: 2),
                                 .status("abort", status, code: code)])
            _ = await failure { _ = try await store(file, with: client(limits: small, ledger: index)) }
            try await waitForAbort(key)
            try await proxy.set([.status("abort", status, code: code)])
            let before = try await ops(for: key).count
            if clear {
                let stored = try await store(file, with: client(limits: small, ledger: index))
                let sent = Array(try await ops(for: key).dropFirst(before))
                XCTAssertTrue(sent.contains("create") && sent.contains("complete"), "\(status): \(sent)")
                try await assertDecrypts(key: blobKey(stored.uuid), to: file)
            } else {
                _ = await failure { _ = try await store(file, with: client(limits: small, ledger: index)) }
                let sent = Array(try await ops(for: key).dropFirst(before))
                XCTAssertFalse(sent.contains { ["create", "part", "put"].contains($0) }, "\(status): \(sent)")
                let stored = try await store(file, with: client(limits: small, ledger: index, inOnePiece: true))
                try await assertDecrypts(key: blobKey(stored.uuid), to: file)
            }
            let got15 = try await pendingUploads().count
            XCTAssertEqual(got15, 1, "\(status): the refused upload")
            if !clear {
                // Unclear answers are tried again; once aborts work, it goes.
                try await proxy.set([])
                await client(limits: small, ledger: index).cleanUpEarlierUploads()
                try await assertNoPendingUploads("\(status)")
            }
        }
    }

    // MARK: Cancelling mid-part

    /// Paused partway through a part, then resumed: the half-sent upload is
    /// aborted, nothing damaged is stored, and the file is sent whole.
    func testCancelMidPartThenResume() async throws {
        let file = try smallFile(), key = try key(file)
        let index = try newIndex()
        try await proxy.set([ProxyRule(op: "part", action: "slow", bytesPerSec: 2_000_000)])
        let started = expectation(description: "partway")
        let flag = Flag()
        let task = Task {
            try await self.store(file, with: self.client(limits: self.small, ledger: index)) { p in
                if p > 0.2, flag.set() { started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 60)
        task.cancel()
        let error = await failure { _ = try await task.value }
        XCTAssertNotNil(error)
        try await waitForAbort(key)
        let got16 = try await blobs()
        XCTAssertEqual(got16, [:], "nothing stored")
        try await assertNoPendingUploads("aborted after the pause")

        try await proxy.set([])
        let stored = try await store(file, with: client(limits: small, ledger: index))
        XCTAssertFalse(stored.alreadyPresent)
        try await assertDecrypts(key: key, to: file)
        try await assertNoPendingUploads()
        XCTAssertEqual(index.recordedUploads(destination: config().destinationID), [])
    }
}

/// Set once, from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    /// True the first time only.
    func set() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

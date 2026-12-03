import XCTest
@testable import SnapSiphon

/// How a backup run ends, and what may start while a clean-up runs.
@MainActor
final class RunEndAndGateTests: XCTestCase {

    // MARK: Finding 1: done only once recorded

    /// Runs `BackupEngine.endRun`, recording shown phases and the commit in
    /// the order they happen. `left` is what's uncommitted after the commit.
    private func end(abort: String? = nil, wasRunning: Bool = true, committed: Bool,
                     left: Int) async -> (events: [String], phases: [BackupEngine.Phase], completed: Bool) {
        var events: [String] = []
        var phases: [BackupEngine.Phase] = []
        var uncommitted = 7
        let completed = await BackupEngine.endRun(
            abortReason: abort, wasRunning: wasRunning, uploaded: 7,
            commit: {
                events.append("commit")
                uncommitted = left
                return committed
            },
            uncommitted: { uncommitted },
            show: { phase in
                events.append("show \(phase)")
                phases.append(phase)
            },
            log: { _, _ in })
        return (events, phases, completed)
    }

    func testFinishedOnlyAfterTheCommit() async {
        let result = await end(committed: true, left: 0)
        XCTAssertEqual(result.events, ["show committing", "commit", "show finished"])
        XCTAssertTrue(result.completed)
    }

    func testFailedCommitSaysWhatIsNotRecorded() async {
        let result = await end(committed: false, left: 3)
        XCTAssertEqual(result.events.prefix(2), ["show committing", "commit"])
        XCTAssertFalse(result.completed, "the reminder and last-run time must not be reset")
        guard case .failed(let message) = result.phases.last else {
            return XCTFail("Expected a failed state, got \(result.phases)")
        }
        XCTAssertTrue(message.contains("3 changes aren't recorded"), message)
        XCTAssertTrue(message.contains("next backup records them"), message)
        XCTAssertTrue(message.hasSuffix("You don't need to do anything else."), message)
    }

    /// Nothing left to record is a finished backup, even if the commit
    /// reported a problem (a checkpoint that has to wait, say).
    func testNothingLeftIsFinished() async {
        let result = await end(committed: false, left: 0)
        XCTAssertEqual(result.phases, [.committing, .finished])
        XCTAssertTrue(result.completed)
    }

    func testAbortedRunStillCommitsAndSaysSo() async {
        let result = await end(abort: "Storage endpoint became unreachable.", committed: false, left: 2)
        XCTAssertEqual(result.events.prefix(2), ["show committing", "commit"])
        guard case .failed(let message) = result.phases.last else {
            return XCTFail("Expected a failed state, got \(result.phases)")
        }
        XCTAssertTrue(message.hasPrefix("Storage endpoint became unreachable."), message)
        XCTAssertTrue(message.contains("2 changes aren't recorded"), message)
        XCTAssertFalse(result.completed)
    }

    func testPausedRunCommitsAndStaysPaused() async {
        let result = await end(wasRunning: false, committed: true, left: 0)
        XCTAssertEqual(result.events, ["commit"])
        XCTAssertFalse(result.completed)
    }

    func testVerifyNeverSaysAllGoodWhileChangesAreUnrecorded() {
        let good = BackupEngine.verifySummary(ok: 10, missing: 0, mismatched: 0, unrecorded: 0)
        XCTAssertTrue(good.status.hasPrefix("✓"))
        XCTAssertEqual(good.kind, .success)
        let unrecorded = BackupEngine.verifySummary(ok: 10, missing: 0, mismatched: 0, unrecorded: 4)
        XCTAssertTrue(unrecorded.status.hasPrefix("⚠"), unrecorded.status)
        XCTAssertTrue(unrecorded.status.contains("4 changes aren't recorded"), unrecorded.status)
        XCTAssertFalse(unrecorded.log.contains("check out"), unrecorded.log)
        XCTAssertEqual(unrecorded.kind, .warning)
        XCTAssertTrue(BackupEngine.verifySummary(ok: 9, missing: 1, mismatched: 0, unrecorded: 4)
            .status.contains("1 missing"))
    }

    func testUnrecordedCountIsOnTheDashboard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("counts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = try BackupIndex(directory: dir)
        for (id, journaled) in [("a", true), ("b", false)] {
            index.upsert(AssetRecord(localIdentifier: id, uuid: id, state: .uploaded, mediaType: .photo,
                                     filename: id, byteSize: 1, createdAt: nil, uploadedAt: Date(),
                                     lastError: nil, journaled: journaled))
        }
        XCTAssertEqual(index.counts().unrecorded, 1)
        XCTAssertEqual(index.counts().unrecorded, index.unjournaledCount())
    }

    // MARK: Finding 5: nothing else during a clean-up

    /// While Clean up now deletes from storage, nothing else that uses the
    /// same storage or index may start. The engine is the test host's own
    /// kind, with no storage configured; the clean-up's storage work is
    /// replaced by one that waits until the test lets it finish.
    func testNothingElseStartsDuringACleanup() async throws {
        let engine = BackupEngine()
        var release: CheckedContinuation<Void, Never>?
        var cleanups = 0
        engine.cleanupWorkForTesting = {
            cleanups += 1
            // Only the first waits, so a second one let through fails the
            // test instead of hanging it.
            if cleanups == 1 { await withCheckedContinuation { release = $0 } }
            return (0, 0, 0)
        }
        let cleanup = Task { await engine.garbageCollectNow() }
        for _ in 0..<1_000 where release == nil { await Task.yield() }
        XCTAssertNotNil(release, "the clean-up never started")
        XCTAssertTrue(engine.cleaningUp)
        XCTAssertTrue(engine.isRunActive, "storage settings must stay locked")

        let phase = engine.phase
        engine.backUpNow()
        engine.resume()
        XCTAssertEqual(engine.phase, phase, "neither Back Up Now nor Resume may start")
        await engine.verifyBackups()
        XCTAssertNil(engine.verifyStatus, "Verify must not start")
        let reloaded = await engine.restoreIndexFromRepo()
        XCTAssertFalse(reloaded)
        XCTAssertEqual(engine.attachStatus, "✗ \(BackupEngine.busyMessage)", "Reload must not start")
        if case .success = engine.resetIndex() { XCTFail("Reset index must not run") }
        await engine.garbageCollectNow()
        XCTAssertEqual(engine.gcStatus, "✗ \(BackupEngine.busyMessage)", "a second clean-up must wait")

        release?.resume()
        await cleanup.value
        XCTAssertFalse(engine.cleaningUp)
        XCTAssertFalse(engine.isRunActive, "nothing was started behind the clean-up")
        XCTAssertEqual(cleanups, 1, "only one clean-up ran")
    }
}

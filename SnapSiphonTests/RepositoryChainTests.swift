import XCTest
@testable import SnapSiphon

/// The rules that keep committed changes visible to recovery, tested with real
/// encrypted files. Each recovery is checked through Reload's replay and, with
/// scripts/check-restore.py, through the real exported restore script.
@MainActor
final class RepositoryChainTests: RepositoryTestCase {
    // MARK: Late requests

    /// The reported data loss. A checkpoint's request stays in flight, more
    /// photos are backed up, and only then does the checkpoint land.
    func testLateCheckpointCannotHideLaterChanges() async throws {
        try await onEachKindOfStore { store in
            try await startRepository()
            await phone.leaveInFlight(losingNetwork: true) {
                _ = try await self.phone.writer.writeCheckpoint()
            }
            let sent = FakeBucket.with { $0.heldPuts[0].body }

            try phone.upload("b")
            await assertThrows(.writeOutstanding) { _ = try await self.phone.writer.writeJournal() }
            await assertThrows(.writeOutstanding) { _ = try await self.phone.writer.writeCheckpoint() }
            XCTAssertNil(object(slot(1, 2)))

            try await phone.flush()
            XCTAssertEqual(object(slot(2, 0)), sent, "The same bytes must be sent again")
            XCTAssertNotNil(object(slot(2, 1)))
            let before = metadata
            FakeBucket.deliverHeldPuts()
            XCTAssertEqual(metadata, before, store)
            let head = try await phone.settle()
            XCTAssertEqual(head, .current, store)
            let replay = try await assertRecovers(["a", "b"], "late checkpoint, \(store)")
            XCTAssertEqual(replay.recovered, 0)
        }
    }

    /// The next generation's slot is free, so only the outstanding write
    /// stands in the way. Its saved bytes must also be left alone.
    func testNoCallerCanStartASecondWrite() async throws {
        try await startRepository()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        let pending = try XCTUnwrap(phone.index.pendingWrite())
        var second = pending
        second.slot = slot(3, 0)
        second.ciphertextHash = "other"
        await assertThrows(.writeOutstanding) { try self.phone.index.beginWrite(second) }
        let file = root.appendingPathComponent("second")
        try Data("second".utf8).write(to: file)
        await assertThrows(.writeOutstanding) {
            try await self.phone.chain.write(fileURL: file, to: self.slot(3, 0),
                                             base: self.phone.index.chainPosition, contentMD5: "")
        }
        XCTAssertEqual(try phone.index.pendingWrite(), pending)
        XCTAssertNotNil(try phone.index.outbox.file(for: pending.ciphertextHash))
    }

    /// On a store that allows overwrites, a late journal with different
    /// contents would break every later journal's chain.
    func testLateJournalCannotReplaceACommittedOne() async throws {
        try await onEachKindOfStore { store in
            try await startRepository()
            try phone.upload("b")
            await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal() }
            try phone.upload("c")
            try await phone.flush()
            try phone.upload("d")
            try await phone.flush()
            let before = metadata
            FakeBucket.deliverHeldPuts()
            XCTAssertEqual(metadata, before, store)
            try await assertRecovers(["a", "b", "c", "d"], "late journal, \(store)")
        }
    }

    func testLateFirstCheckpointIsSettledOnANewRepository() async throws {
        try await onEachKindOfStore { store in
            try phone.upload("a")
            await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
            let head = try await phone.settle()
            XCTAssertEqual(head, .settled(slot(1, 0)))
            let before = metadata
            FakeBucket.deliverHeldPuts()
            XCTAssertEqual(metadata, before)
            try await phone.flush()
            try await assertRecovers(["a"], "late first checkpoint, \(store)")
        }
    }

    /// An absent file never settles a write, however many times we look.
    func testRefusedWriteIsSentAgainOnceTheCauseIsFixed() async throws {
        try await startRepository()
        FakeBucket.with { $0.denyAll = true }
        try phone.upload("b")
        do { try await phone.flush(); XCTFail("Denied") } catch S3Error.http(403, _) {}
        let pending = try XCTUnwrap(phone.index.pendingWrite())
        for _ in 0..<3 {
            do { _ = try await phone.settle(); XCTFail("Denied") } catch S3Error.http(403, _) {}
            XCTAssertEqual(try phone.index.pendingWrite(), pending)
        }
        FakeBucket.with { $0.denyAll = false }
        let head = try await phone.settle()
        XCTAssertEqual(head, .settled(slot(1, 2)))
        XCTAssertEqual(Repo.sha256Hex(try XCTUnwrap(object(slot(1, 2)))), pending.ciphertextHash)
    }

    // MARK: Crashes and saved bytes

    /// Killed as each kind of write is sent, and again just after it lands.
    /// No private key on the phone.
    func testDeathAroundEveryWriteIsSettledWithoutAKey() async throws {
        for landed in [false, true] {
            for target in [slot(1, 0), slot(1, 1), slot(2, 0)] {
                FakeBucket.reset()
                let name = "\(landed)-\(target.gen)-\(target.seq)"
                phone = try newPhone(name)
                try phone.upload("a")
                let (source, image) = (phone.directory, root.appendingPathComponent("image-\(name)"))
                let wanted = path(target)
                let copy: (String) -> Void = { key in
                    if key == wanted { try? Self.copyState(from: source, to: image) }
                }
                FakeBucket.with { if landed { $0.afterPut = copy } else { $0.beforePut = copy } }
                try await phone.checkpoint()
                if target != slot(1, 0) { try await phone.flush() }
                if target == slot(2, 0) { try await phone.checkpoint() }
                FakeBucket.with { $0.beforePut = nil; $0.afterPut = nil }
                let sent = try XCTUnwrap(object(target))
                if !landed { plant(nil, at: target) }

                let relaunched = try TestPhone(image, key: key, defaults: defaults)
                XCTAssertEqual(try relaunched.index.pendingWrite()?.slot, target, name)
                let head = try await relaunched.settle()
                XCTAssertEqual(head, .settled(target), name)
                XCTAssertEqual(object(target), sent, "\(name): the same bytes")
                XCTAssertEqual(relaunched.index.chainPosition, phone.index.chainPosition, name)
                XCTAssertNil(try relaunched.index.pendingWrite())
                try await assertRecovers(["a"], "killed \(landed ? "after" : "before") \(target.gen)-\(target.seq)")
            }
        }
    }

    /// Losing the saved bytes can't block backups or hide anything, whenever
    /// the old request lands.
    func testLostSavedBytesStartAGenerationPastTheOldRequest() async throws {
        let damage: [(String, (URL) throws -> Void)] = [
            ("missing", { try FileManager.default.removeItem(at: $0) }),
            ("damaged", { try Data("junk".utf8).write(to: $0) }),
        ]
        enum Landing: CaseIterable { case beforeNewCheckpoint, afterIt }
        for (what, harm) in damage {
            for isCheckpoint in [true, false] {
                for landing in Landing.allCases {
                    let scenario = "\(what) \(isCheckpoint ? "checkpoint" : "journal") lands \(landing)"
                    FakeBucket.reset()
                    phone = try newPhone(scenario)
                    try await startRepository()
                    try phone.upload("b")
                    await phone.leaveInFlight {
                        if isCheckpoint { _ = try await self.phone.writer.writeCheckpoint() }
                        else { _ = try await self.phone.writer.writeJournal() }
                    }
                    let saved = try XCTUnwrap(phone.index.outbox.file(
                        for: try XCTUnwrap(phone.index.pendingWrite()).ciphertextHash))
                    try harm(saved)

                    let head = try await phone.settle()
                    XCTAssertEqual(head, .current, scenario)
                    XCTAssertEqual(phone.events, [.savedWriteLost(isCheckpoint ? slot(2, 0) : slot(1, 2))], scenario)
                    XCTAssertEqual(try phone.index.abandonedWrites().count, 1, "Not simply dropped")
                    await assertThrows(.slotNotAllowed) { _ = try await self.phone.writer.writeJournal() }

                    if landing == .beforeNewCheckpoint { FakeBucket.deliverHeldPuts() }
                    try phone.upload("c")
                    try await phone.flush()
                    XCTAssertEqual(phone.index.chainPosition.generation, 3, scenario)
                    FakeBucket.deliverHeldPuts()
                    let after = try await phone.settle()
                    XCTAssertEqual(after, .current, scenario)
                    let replay = try await assertRecovers(["a", "b", "c"], scenario)
                    XCTAssertEqual(replay.recovered, 0, "\(scenario): leftovers aren't missed history")
                }
            }
        }
    }

    /// Only our exact bytes are ignored in a slot we gave up on.
    func testForeignFileInAnAbandonedSlotIsStillAConflict() async throws {
        try await startRepository()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        phone.index.outbox.removeAll()
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
        XCTAssertEqual(try phone.index.abandonedWrites().count, 1)
        plant(Data("another phone".utf8), at: slot(2, 0))
        assertConflict(try await phone.settle())
        plant(FakeBucket.with { $0.heldPuts[0].body }, at: slot(2, 0))
        let ours = try await phone.settle()
        XCTAssertEqual(ours, .current)
    }

    func testLostBytesOfAFirstCheckpointStartAtGenerationTwo() async throws {
        try phone.upload("a")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        phone.index.outbox.removeAll()
        let head = try await phone.settle()
        XCTAssertEqual(head, .empty)
        FakeBucket.deliverHeldPuts()
        let made = try await phone.checkpoint()
        XCTAssertEqual(made, slot(2, 0))
        try await assertRecovers(["a"], "first checkpoint lost")
    }

    /// Nothing may be sent unless its bytes and record were saved first.
    func testNothingIsSentIfItCannotBeSaved() async throws {
        try await startRepository()
        let outbox = phone.index.outbox.directory
        try? FileManager.default.removeItem(at: outbox)
        try Data().write(to: outbox)   // a file where the folder should be
        let before = FakeBucket.with { $0.accepted.count + $0.refused.count }
        try phone.upload("b")
        do { try await phone.flush(); XCTFail("Couldn't save the bytes") } catch {}
        XCTAssertEqual(FakeBucket.with { $0.accepted.count + $0.refused.count }, before)
        XCTAssertNil(try phone.index.pendingWrite())

        try FileManager.default.removeItem(at: outbox)
        try await phone.flush()
        try await assertRecovers(["a", "b"], "after a failed save")
    }

    /// Saved, but killed before its record was: nothing was sent, so the file
    /// is just cleaned up.
    func testSavedBytesWithoutARecordAreCleanedUp() async throws {
        try await startRepository()
        let stray = root.appendingPathComponent("stray")
        try Data("stray".utf8).write(to: stray)
        let hash = Repo.sha256Hex(Data("stray".utf8))
        try phone.index.outbox.save(stray, hash: hash)
        let saved = try XCTUnwrap(phone.index.outbox.file(for: hash))
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testUnreadableRecordOfAWriteBlocksInsteadOfBeingIgnored() async throws {
        try await startRepository()
        phone.index.setMeta("repo.pendingWrite", "not json")
        try phone.upload("b")
        await assertThrows(.unreadableRecord) { _ = try await self.phone.settle() }
        await assertThrows(.writeOutstanding) { _ = try await self.phone.writer.writeJournal() }
        try await phone.reload()   // the way out
        try phone.upload("b")
        try await phone.flush()
        try await assertRecovers(["a", "b"], "after an unreadable record")
    }

    // MARK: Leaving and coming back

    /// A reset or destination change forgets the write, but the request can
    /// still land in the old folder, even after this phone returns to it.
    func testComingBackGoesPastARequestLeftBehind() async throws {
        let departures: [(String, (TestPhone) throws -> Void)] = [
            ("destination change", { $0.index.detachFromRepository() }),
            ("reset", { try $0.index.reset() }),
            ("reload", { _ in }),
        ]
        for (name, leave) in departures {
            for isCheckpoint in [true, false] {
                try await onEachKindOfStore { store in
                    try await startRepository()
                    try phone.upload("b")
                    await phone.leaveInFlight {
                        if isCheckpoint { _ = try await self.phone.writer.writeCheckpoint() }
                        else { _ = try await self.phone.writer.writeJournal() }
                    }
                    try leave(phone)
                    try await phone.reload()
                    XCTAssertNil(try phone.index.pendingWrite())
                    try phone.upload("b")   // found again by the next scan
                    try await phone.flush()
                    try phone.upload("c")
                    try await phone.flush()
                    let before = metadata.filter { $0.key.contains("001002") }
                    FakeBucket.deliverHeldPuts()
                    XCTAssertEqual(metadata.filter { $0.key.contains("001002") }, before)
                    let head = try await phone.settle()
                    XCTAssertEqual(head, .current)
                    let scenario = "\(name), \(isCheckpoint ? "checkpoint" : "journal"), \(store)"
                    let replay = try await assertRecovers(["a", "b", "c"], scenario)
                    XCTAssertEqual(replay.position.generation, 1_002, scenario)
                    XCTAssertEqual(replay.recovered, 0, scenario)
                }
            }
        }
    }

    /// Leaving twice, each time with a checkpoint still in flight.
    func testEveryNewAttemptGoesPastAllEarlierOnes() async throws {
        try await startRepository()
        var highest = 1
        for _ in 0..<3 {
            try await phone.reload()
            let next = try phone.chain.plan().checkpoint.gen
            XCTAssertGreaterThan(next, highest)
            highest = next
            FakeBucket.with { $0.heldPuts = [] }
            await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        }
        try await phone.reload()
        XCTAssertGreaterThan(try phone.chain.plan().checkpoint.gen, highest)
    }

    /// After a reinstall, this phone has no record of the old request.
    func testTakeOverGoesPastThePreviousInstallsRequest() async throws {
        try await onEachKindOfStore { store in
            try await startRepository()
            try phone.upload("b")
            await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
            let old = phone!
            phone = try newPhone("reinstalled-\(UUID().uuidString)")
            let first = try await phone.settle()
            XCTAssertEqual(first, .unattached([slot(1, 0), slot(1, 1)]))
            try await phone.reload()
            try phone.upload("c")
            try await phone.flush()
            FakeBucket.deliverHeldPuts()
            let head = try await phone.settle()
            XCTAssertEqual(head, .current)
            try await assertRecovers(["a", "c"], "take-over, \(store)")
            let oldHead = try await old.settle()
            assertConflict(oldHead, "The old install must stay blocked")
        }
    }

    func testResetOfANewRepositoryNeverReusesGenerationOne() async throws {
        try phone.upload("a")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        try phone.index.reset()
        try phone.upload("b")
        let made = try await phone.checkpoint()
        XCTAssertEqual(made, slot(2, 0))
        FakeBucket.deliverHeldPuts()
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
        try await assertRecovers(["b"], "reset of a new repository")
    }

    /// Another folder's attempts and writes have no effect on this one.
    func testDestinationsAreSeparate() async throws {
        try await startRepository()
        try phone.upload("b")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        phone.index.detachFromRepository()
        phone.prefix = "elsewhere"
        XCTAssertEqual(try phone.chain.plan().checkpoint, slot(1, 0))
        let head = try await phone.settle()
        XCTAssertEqual(head, .empty)
        try await phone.checkpoint()
        XCTAssertNotNil(FakeBucket.with { $0.objects["/photos/elsewhere/\(slot(1, 0).key)"] })
        XCTAssertNil(FakeBucket.with { $0.objects["/photos/elsewhere/\(slot(2, 0).key)"] })
    }

    /// The destination changes, or the index is reset, during a PUT.
    func testDetachDuringAWriteStopsItsCommit() async throws {
        try phone.upload("a")
        let index = phone.index
        FakeBucket.with { $0.afterPut = { _ in index.detachFromRepository() } }
        await assertThrows(.positionChanged) { _ = try await self.phone.writer.writeCheckpoint() }
        XCTAssertEqual(index.chainPosition, .unattached)
    }

    /// 0.2.6 doesn't know about saved writes. If it moves on past one, coming
    /// back to this version repairs the bucket, with no private key needed.
    func testReturningFromAnOlderVersionWritesPastTheOldRequest() async throws {
        try await startRepository()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        try phone.upload("b")
        let journal = try legacyJournal(slot(1, 2), after: phone.index.chainPosition.lastHash, adding: "b")
        plant(journal, at: slot(1, 2))
        phone.index.setMeta("repo.nextSeq", "3")
        phone.index.setMeta("repo.lastHash", Repo.sha256Hex(journal))
        FakeBucket.deliverHeldPuts()

        try phone.upload("c")
        try await phone.flush()
        XCTAssertEqual(phone.index.chainPosition.generation, 3)
        try await assertRecovers(["a", "b", "c"], "back from an older version")
    }

    // MARK: Buckets an older version left in the bad shape

    /// What 0.2.6 could leave behind: generation 2's checkpoint was built
    /// after 1/1, but landed after 1/2 and 1/3 had been committed.
    private func makeBadBucket(withLaterJournal: Bool) async throws {
        try await startRepository()
        let snapshot = root.appendingPathComponent("\(UUID().uuidString).sqlite")
        let encrypted = root.appendingPathComponent("\(UUID().uuidString).age")
        try phone.index.snapshot(to: snapshot)
        try AssetProcessor.encryptFile(at: snapshot, to: encrypted, recipients: [key.recipient])
        try phone.upload("b")
        try await phone.flush()
        try phone.upload("c")
        try await phone.flush()
        let checkpoint = try Data(contentsOf: encrypted)
        plant(checkpoint, at: slot(2, 0))
        if withLaterJournal {
            try phone.upload("d")
            plant(try legacyJournal(slot(2, 1), after: Repo.sha256Hex(checkpoint), adding: "d"),
                  at: slot(2, 1))
        }
    }

    func testReloadRecoversHiddenJournalsAndRepairsTheBucket() async throws {
        for withLaterJournal in [false, true] {
            FakeBucket.reset()
            phone = try newPhone("bad-\(withLaterJournal)")
            try await makeBadBucket(withLaterJournal: withLaterJournal)
            let photos: Set<String> = withLaterJournal ? ["a", "b", "c", "d"] : ["a", "b", "c"]
            assertConflict(try await phone.settle())

            let replay = try await phone.reload()
            XCTAssertEqual(replay.recovered, 2)
            XCTAssertEqual(Set(phone.index.allUploaded().map(\.localIdentifier)), photos)

            // Exported scripts only see them once there's a new checkpoint.
            try await phone.flush()
            XCTAssertEqual(phone.index.chainPosition.generation, 1_003)
            let repaired = try await assertRecovers(photos, "repaired, later journal \(withLaterJournal)")
            XCTAssertEqual(repaired.recovered, 0)
        }
    }

    func testReloadChangesNothingWhenHiddenHistoryCannotBeRead() async throws {
        let damage: [(String, () throws -> Void)] = [
            ("gap", { self.plant(nil, at: self.slot(1, 2)) }),
            ("gap the chain can't show", {
                // As if 1/3 had directly followed 1/1.
                let before = Repo.sha256Hex(try XCTUnwrap(self.object(self.slot(1, 1))))
                self.plant(nil, at: self.slot(1, 2))
                self.plant(try self.legacyJournal(self.slot(1, 3), after: before, adding: "c"),
                           at: self.slot(1, 3))
            }),
            ("unreadable", { self.plant(Data("junk".utf8), at: self.slot(1, 3)) }),
            ("doesn't chain", {
                self.plant(try self.legacyJournal(self.slot(1, 2), after: "other", adding: "x"),
                           at: self.slot(1, 2))
            }),
        ]
        for (name, harm) in damage {
            FakeBucket.reset()
            phone = try newPhone("unreadable-\(name)")
            try await makeBadBucket(withLaterJournal: false)
            try harm()
            let (rows, position) = (phone.index.allUploaded().map(\.localIdentifier), phone.index.chainPosition)
            do {
                try await phone.reload()
                XCTFail("\(name): must not succeed on partial history")
            } catch RepositoryReplay.Failure.incompleteHistory {}
            XCTAssertEqual(phone.index.allUploaded().map(\.localIdentifier), rows, name)
            XCTAssertEqual(phone.index.chainPosition, position, name)
        }
    }

    func testHealthyRepositoriesAreNeverRefused() async throws {
        try await startRepository()
        try await phone.checkpoint()
        try phone.upload("b")
        try await phone.flush()
        let ordinary = try await assertRecovers(["a", "b"], "ordinary rollover")
        XCTAssertEqual(ordinary.recovered, 0)

        for seq in 0...1 { plant(nil, at: slot(1, seq)) }
        let pruned = try await assertRecovers(["a", "b"], "previous generation removed")
        XCTAssertEqual(pruned.recovered, 0)

        phone = try newPhone("taken-over")
        try await phone.reload()
        try phone.upload("c")
        try await phone.flush()
        try await phone.checkpoint()
        try phone.upload("d")
        try await phone.flush()
        let takenOver = try await assertRecovers(["a", "b", "c", "d"], "taken over, then rolled over")
        XCTAssertEqual(takenOver.recovered, 0)
    }

    /// Falling back to an older generation would leave out newer changes.
    func testReloadNeverFallsBackToAnOlderGeneration() async throws {
        try await startRepository()
        try await phone.checkpoint()
        let position = phone.index.chainPosition
        let checkpoint = object(slot(2, 0))

        FakeBucket.with { $0.failReads = true }
        do { try await phone.reload(); XCTFail("Couldn't download it") } catch S3Error.http(403, _) {}
        FakeBucket.with { $0.failReads = false }

        for broken in [Data("junk".utf8), try Age.encrypt(Data("not a database".utf8), to: [key.recipient]), nil] {
            plant(broken, at: slot(2, 0))
            if broken == nil { plant(checkpoint, at: slot(2, 1)) }   // a generation without its checkpoint
            do {
                try await phone.reload()
                XCTFail("The newest generation can't be read")
            } catch RepositoryReplay.Failure.newestGenerationUnreadable(2, _) {}
        }
        XCTAssertEqual(phone.index.chainPosition, position)
        XCTAssertEqual(phone.index.allUploaded().map(\.localIdentifier), ["a"])
    }

    // MARK: Other writers

    func testForeignFilesAreConflicts() async throws {
        try await startRepository()
        for target in [slot(1, 2), slot(2, 0), slot(3, 0)] {
            plant(Data("another phone".utf8), at: target)
            assertConflict(try await phone.settle(), "\(target)")
            plant(nil, at: target)
        }
        let committed = object(slot(1, 1))
        for replacement in [Data("another phone".utf8), nil] {
            plant(replacement, at: slot(1, 1))
            assertConflict(try await phone.settle())
        }
        plant(committed, at: slot(1, 1))
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
    }

    func testForeignFilesAroundAnOutstandingWriteAreConflicts() async throws {
        try await startRepository()
        try phone.upload("b")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        let ours = FakeBucket.with { $0.heldPuts[0].body }
        let position = phone.index.chainPosition
        let committed = object(slot(1, 1))
        let foreign = Data("another phone".utf8)

        for files in [[slot(2, 0): foreign], [slot(1, 2): foreign],
                      [slot(2, 0): ours, slot(2, 1): foreign],
                      [slot(2, 0): ours, slot(1, 2): foreign],
                      [slot(2, 0): ours, slot(1, 1): foreign]] {
            for (target, data) in files { plant(data, at: target) }
            assertConflict(try await phone.settle(), "\(files.keys)")
            XCTAssertEqual(phone.index.chainPosition, position)
            for target in files.keys { plant(target == slot(1, 1) ? committed : nil, at: target) }
        }
        plant(ours, at: slot(2, 0))
        let head = try await phone.settle()
        XCTAssertEqual(head, .settled(slot(2, 0)))
    }

    func testForeignFileDuringTheWriteIsAConflict() async throws {
        for overwrites in [false, true] {
            FakeBucket.reset()
            phone = try newPhone("foreign-\(overwrites)")
            try await startRepository()
            try phone.upload("b")
            let (target, foreign) = (path(slot(1, 2)), Data("another phone".utf8))
            FakeBucket.with {
                $0.allowOverwrite = overwrites
                let replace: (String) -> Void = { key in
                    if key == target { FakeBucket.with { $0.objects[key] = foreign } }
                }
                // Before the PUT lands, or between it and the read-back.
                if overwrites { $0.afterPut = replace } else { $0.beforePut = replace }
            }
            do {
                _ = try await phone.writer.writeJournal()
                XCTFail("The slot was taken")
            } catch let conflict as RepositoryChain.Conflict {
                XCTAssertEqual(conflict, overwrites ? .overwrittenAfterWrite : .slotTaken)
            }
            XCTAssertEqual(phone.index.chainPosition.nextSeq, 2)
        }
    }

    /// Only for journals from versions that didn't save intents, and only with
    /// the key. Not after a reload, when this index may lack its changes.
    func testOwnJournalWithoutARecordNeedsTheKey() async throws {
        try await startRepository()
        let journal = try legacyJournal(slot(1, 2), after: phone.index.chainPosition.lastHash, adding: "b")
        try phone.upload("b")
        plant(journal, at: slot(1, 2))
        assertConflict(try await phone.settle(), "no key")
        phone.identity = key
        phone.instanceID = "another-phone"
        assertConflict(try await phone.settle(), "not ours")
        phone.instanceID = "this-phone"

        let reloaded = try newPhone("reloaded")
        reloaded.identity = key
        plant(nil, at: slot(1, 2))
        try await reloaded.reload()
        plant(journal, at: slot(1, 2))
        assertConflict(try await reloaded.settle(), "reloaded before it landed")

        let head = try await phone.settle()
        XCTAssertEqual(head, .settled(slot(1, 2)))
    }

    /// One store honours If-None-Match and allows ordinary overwrites. The
    /// other ignores it. Both must be told apart from append-only.
    func testIfNoneMatchIsSentAndSigned() async throws {
        FakeBucket.with { $0.allowOverwrite = true }
        try await startRepository()
        XCTAssertGreaterThan(FakeBucket.with { $0.conditionalPuts }, 0)
        let file = root.appendingPathComponent("other")
        try Data("other".utf8).write(to: file)
        let key = phone.client.fullKey(for: slot(1, 1).key)
        do {
            try await phone.client.putObject(fileURL: file, key: key, contentType: "a/b", ifNoneMatch: true)
            XCTFail("Already exists")
        } catch S3Error.http(412, _) {}
        FakeBucket.with { $0.honoursIfNoneMatch = false }
        try await phone.client.putObject(fileURL: file, key: key, contentType: "a/b", ifNoneMatch: true)
        XCTAssertEqual(object(slot(1, 1)), Data("other".utf8))
    }

    // MARK: Rows, purges and recipients

    func testSettledJournalLeavesChangedRowsQueued() async throws {
        try await startRepository()
        try phone.upload("b")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal() }
        phone.index.markDeleted("b", at: Date())
        try await phone.flush()
        XCTAssertEqual(phone.index.unjournaledCount(), 0)
        try await assertRecovers(["a"], tombstones: ["b"], "deleted while its journal was outstanding")
    }

    func testRowsChangedDuringTheWriteStayQueued() async throws {
        try await startRepository()
        try phone.upload("same")
        var moved = try phone.upload("moved")
        moved.ciphertextHash = "new"
        let (index, changed) = (phone.index, moved)
        FakeBucket.with { $0.afterPut = { _ in index.upsert(changed) } }
        _ = try await phone.writer.writeJournal()
        XCTAssertEqual(index.unjournaledRecords().map(\.localIdentifier), ["moved"])
    }

    /// A checkpoint right after the purge commits must not bring rows back.
    func testPurgedRowsGoInTheSameStepAsTheirJournal() async throws {
        try await startRepository()
        let gone = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        try await phone.flush()
        try await phone.flush(purging: [gone])
        XCTAssertNil(phone.index.record(for: "b"))
        try await phone.checkpoint()
        let replay = try await assertRecovers(["a"], "purged, then rolled over")
        XCTAssertNil(replay.index.record(for: "b"))
    }

    /// A purge that can't be confirmed keeps its row. If the photo comes back,
    /// it's uploaded again, because its blob is gone.
    func testUnconfirmedPurgeThenReappearing() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        phone.index.markPurgeStarted(["b"])
        let blob = "/photos/p/\(Repo.objectKey(uuid: record.uuid, sharded: true))"
        FakeBucket.with { $0.objects[blob] = nil }
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal(purging: [record]) }
        XCTAssertEqual(phone.index.record(for: "b")?.state, .deleted)

        phone.index.resurrect("b")
        XCTAssertEqual(phone.index.record(for: "b")?.state, .pending, "Its blob is gone")
        try await phone.flush()
        XCTAssertNotNil(phone.index.record(for: "b"), "Settling the purge must not remove it now")
        try await assertRecovers(["a"], "purged, not yet uploaded again")
        try phone.upload("b")
        try await phone.flush()
        try await assertRecovers(["a", "b"], "purged, then uploaded again")

        phone.index.markDeleted("a", at: Date())
        phone.index.resurrect("a")
        XCTAssertEqual(phone.index.record(for: "a")?.state, .uploaded, "Never purged")
    }

    /// Back in the library while its purge is being written.
    func testRowThatComesBackDuringItsPurgeIsKept() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        phone.index.markPurgeStarted(["b"])
        let index = phone.index
        FakeBucket.with { $0.afterPut = { _ in index.resurrect("b") } }
        try await phone.flush(purging: [record])
        XCTAssertEqual(index.record(for: "b")?.state, .pending)
    }

    /// An outstanding checkpoint for the old keys has to go first. The new key
    /// still gets its own, even after failures and a relaunch.
    func testNewRecipientAlwaysGetsACheckpoint() async throws {
        try await startRepository()
        let added = Age.Identity()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        phone.recipients.append(added.recipient)
        phone.index.requireCheckpoint(
            forRecipients: RepositoryWriter.fingerprint(phone.recipients.map(\.bech32)))
        XCTAssertEqual(try phone.index.pendingWrite()?.slot, slot(2, 0))

        let image = root.appendingPathComponent("relaunched")
        try Self.copyState(from: phone.directory, to: image)
        let relaunched = try TestPhone(image, key: key, defaults: defaults)
        // Changed again since: the checkpoint has to match the current list.
        let latest = Age.Identity()
        relaunched.recipients = [key.recipient, latest.recipient]
        try await relaunched.flush()
        XCTAssertEqual(relaunched.index.chainPosition.generation, 3)
        XCTAssertFalse(try relaunched.index.needsCheckpoint(for: relaunched.destination))
        let replay = try await TestPhone.replay(key: latest)
        XCTAssertEqual(replay.index.allUploaded().map(\.localIdentifier), ["a"])
        try await relaunched.flush()
        XCTAssertEqual(relaunched.index.chainPosition.generation, 3, "Only one checkpoint is needed")
    }

    // MARK: What leaves the phone

    func testCheckpointsNeverCarryOrImportLocalRecords() async throws {
        try await startRepository()
        let index = phone.index
        let upload = MultipartRecord(destination: "elsewhere", key: "secret-key", uploadID: "secret-id")
        try index.recordUpload(upload)
        index.requireCheckpoint(forRecipients: "someone")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        let snapshot = root.appendingPathComponent("snapshot.sqlite")
        try index.snapshot(to: snapshot)
        XCTAssertNotNil(try index.pendingWrite(), "The live record must survive its own snapshot")
        for suffix in ["-wal", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path + suffix))
        }
        let bytes = try Data(contentsOf: snapshot)
        for text in ["secret-key", "secret-id", "repo.pendingWrite", "repo.recipientsDue"] {
            XCTAssertNil(bytes.range(of: Data(text.utf8)), text)
        }

        let contents = try SQLiteDatabase(path: snapshot.path)
        let tables = try contents.query("SELECT name FROM sqlite_master WHERE type='table';", []) { $0.text(0) }
        XCTAssertEqual(Set(tables), ["assets", "meta"])
        let keys = try contents.query("SELECT key FROM meta;", []) { $0.text(0) }
        XCTAssertEqual(Set(keys), ["repo.salt", "repo.layout", "repo.generation",
                                   "repo.nextSeq", "repo.lastHash"])

        contents.exec("INSERT INTO meta(key,value) VALUES('repo.pendingWrite','{}');")
        let other = try newPhone("importer").index
        try other.importSnapshot(from: snapshot)
        XCTAssertEqual(other.metaValue("repo.salt"), TestPhone.salt)
        XCTAssertNil(other.metaValue("repo.pendingWrite"))
        XCTAssertNil(other.metaValue("repo.generation"))
        XCTAssertEqual(index.recordedUploads(destination: "elsewhere"), [upload])
    }

    func testSavedBytesStayReadableInTheBackground() throws {
        XCTAssertEqual(Outbox.protection, .completeUntilFirstUserAuthentication)
    }
}

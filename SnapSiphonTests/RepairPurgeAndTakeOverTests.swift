import XCTest
@testable import SnapSiphon

/// What must stay visible to recovery while photos are repaired, purges are
/// interrupted, installs replace each other, or the phone is locked.
@MainActor
final class RepairPurgeAndTakeOverTests: RepositoryTestCase {
    // MARK: Photos being repaired

    /// Every state a repair can leave a row in.
    private let repairs: [(String, (BackupIndex, AssetRecord) -> Void)] = [
        ("pending", { _, _ in }),
        ("uploading", { index, record in
            var row = record
            row.state = .uploading
            row.uploadedAt = nil
            index.upsert(row)
        }),
        ("failed", { index, _ in index.markFailed("b", error: "Verify: retry — no network") }),
        ("original gone", { index, _ in index.markSkipped("b", reason: "Asset no longer in library") }),
        ("out of scope", { index, _ in index.markSkipped("b", reason: "Outside the current backup settings") }),
    ]

    /// The reported loss. Verify queues a stored photo for repair, and a
    /// checkpoint is written before the repair is done.
    func testRepairNeverHidesAStoredPhoto() async throws {
        for (name, repair) in repairs {
            for blobMissing in [false, true] {
                FakeBucket.reset()
                let scenario = "repair \(name), file \(blobMissing ? "missing" : "valid but another size")"
                phone = try newPhone(scenario)
                try await startRepository()
                let record = try phone.upload("b")
                try await phone.flush()
                // Another valid encryption of the same photo, for more
                // recipients, so it's larger.
                let larger = try Age.encrypt(TestPhone.content("b"),
                                             to: [key.recipient, Age.Identity().recipient])
                XCTAssertNotEqual(Int64(larger.count), record.byteSize)
                FakeBucket.with { $0.objects[phone.blobPath("b")] = blobMissing ? nil : larger }

                phone.index.requeue("b", reason: "Verify: \(blobMissing ? "missing" : "size mismatch")")
                repair(phone.index, record)
                XCTAssertNotEqual(phone.index.record(for: "b")?.state, .uploaded)
                try await phone.checkpoint()
                let replay = try await assertRecovers(["a", "b"], missing: blobMissing ? ["b"] : [], scenario)

                // Once reloaded, it looks stored, but the recorded size still
                // doesn't match storage, so the next Verify finds it again.
                let reloaded = try XCTUnwrap(replay.index.record(for: "b"))
                XCTAssertEqual(reloaded.uuid, record.uuid)
                XCTAssertEqual(reloaded.byteSize, record.byteSize)
                XCTAssertEqual(reloaded.ciphertextHash, record.ciphertextHash)
                XCTAssertNil(reloaded.lastError)
                XCTAssertNotEqual(FakeBucket.with { $0.objects[phone.blobPath("b")] }.map { Int64($0.count) },
                                  reloaded.byteSize)
            }
        }
    }

    func testStoredCopySurvivesARelaunchAndGoesOnceRepaired() async throws {
        try await startRepository()
        var record = try phone.upload("b")
        try await phone.flush()
        phone.index.requeue("b", reason: "Verify: size mismatch")
        record.state = .uploading
        phone.index.upsert(record)

        let image = root.appendingPathComponent("relaunched")
        try Self.copyState(from: phone.directory, to: image)
        let relaunched = try TestPhone(image, key: key, defaults: defaults)
        XCTAssertEqual(relaunched.index.record(for: "b")?.state, .pending)
        XCTAssertTrue(relaunched.index.hasStoredCopy("b"))
        // Putting it back in the queue when the phone locks keeps both.
        relaunched.index.postpone("b", lastError: "Verify: size mismatch")
        XCTAssertTrue(relaunched.index.hasStoredCopy("b"))
        XCTAssertEqual(relaunched.index.record(for: "b")?.lastError, "Verify: size mismatch")

        record.state = .uploaded
        record.filename = "renamed.jpg"
        relaunched.index.upsert(record)
        relaunched.index.hardDeleteRecord("a")
        try await relaunched.checkpoint()
        let replay = try await TestPhone.replay(key: key)
        XCTAssertEqual(replay.index.record(for: "b")?.filename, "renamed.jpg", "The repaired row is used")
        XCTAssertNil(replay.index.record(for: "a"))
    }

    /// Deleted from the phone mid-repair: a tombstone for what's stored.
    func testPhotoDeletedDuringRepairBecomesATombstone() async throws {
        for (name, repair) in repairs {
            FakeBucket.reset()
            phone = try newPhone("deleted during \(name)")
            try await startRepository()
            let record = try phone.upload("b")
            try await phone.flush()
            phone.index.requeue("b", reason: "Verify: size mismatch")
            repair(phone.index, record)

            XCTAssertFalse(phone.index.locallySeenUploadedPairs().contains { $0.id == "b" },
                           "\(name): never seen on this phone, so its absence means nothing")
            XCTAssertTrue(phone.index.hasStoredCopy("b"), "\(name): so it must not be dropped either")
            phone.index.markLocalSeen(["b"])
            try phone.index.recordScan(seen: [], hidden: ["b"], visible: [])
            XCTAssertFalse(phone.index.locallySeenUploadedPairs().contains { $0.id == "b" }, "\(name): hidden")
            try phone.index.recordScan(seen: [], hidden: [], visible: ["b"])
            XCTAssertTrue(phone.index.locallySeenUploadedPairs().contains { $0.id == "b" }, name)

            // A repair that had begun to change the row.
            if var row = phone.index.record(for: "b"), row.state == .uploading {
                row.uuid = "half-finished"
                row.filename = ""
                phone.index.upsert(row)
            }
            phone.index.markDeleted("b", at: Date())
            XCTAssertEqual(phone.index.record(for: "b")?.state, .deleted)
            XCTAssertEqual(phone.index.record(for: "b")?.uuid, record.uuid, name)
            try await phone.flush()
            try await phone.checkpoint()
            try await assertRecovers(["a"], tombstones: ["b"], "deleted during repair, \(name)")
        }
    }

    /// A new, empty destination has none of the old one's files, however
    /// their rows look.
    func testNewDestinationInheritsNothing() async throws {
        try await startRepository()
        for id in ["repairing", "failed", "deleted"] { try phone.upload(id) }
        try await phone.flush()
        phone.index.requeue("repairing", reason: "Verify: missing from bucket")
        phone.index.requeue("failed", reason: "Verify: size mismatch")
        phone.index.markFailed("failed", error: "Verify: retry")
        phone.index.markDeleted("deleted", at: Date())

        phone.index.detachFromRepository()
        phone.prefix = "elsewhere"
        XCTAssertEqual(phone.index.storedPhotoCount(), 3, "So the user is asked, even for rows being repaired")
        XCTAssertEqual(try phone.index.startFreshDestination(), 1)
        XCTAssertEqual(phone.index.storedPhotoCount(), 0)
        XCTAssertNil(phone.index.record(for: "deleted"))
        try await phone.checkpoint()
        try await assertRecovers([], "new destination")

        // Nor may a later upgrade or import take `journaled` as a claim.
        for id in ["a", "repairing", "failed"] {
            XCTAssertEqual(phone.index.record(for: id)?.journaled, false, id)
        }
        try phone.upload("a")
        try await phone.flush()
        try await assertRecovers(["a"], "new destination, first upload")
    }

    func testResetAndReloadClearStoredCopies() async throws {
        try await startRepository()
        for clear in ["reset", "reload"] {
            phone.index.requeue("a", reason: "Verify: size mismatch")
            XCTAssertTrue(phone.index.hasStoredCopy("a"))
            if clear == "reset" { try phone.index.reset() } else { try await phone.reload() }
            XCTAssertEqual(phone.index.storedPhotoCount(), clear == "reset" ? 0 : 1, clear)
            if clear == "reset" { try await phone.reload() }
        }
    }

    /// Rows already being repaired when the app updates.
    func testUpgradeKeepsCommittedRowsThatAreBeingRepaired() async throws {
        try await startRepository()
        for id in ["b", "c"] { try phone.upload(id) }
        try await phone.flush()
        phone.index.requeue("b", reason: "Verify: size mismatch")
        phone.index.markFailed("b", error: "Verify: retry")
        var never = try XCTUnwrap(phone.index.record(for: "c"))
        never.localIdentifier = "never stored"
        never.state = .pending
        never.journaled = false
        phone.index.upsert(never)

        let image = root.appendingPathComponent("old-version")
        try Self.copyState(from: phone.directory, to: image)
        do {
            let old = try SQLiteDatabase(path: image.appendingPathComponent("index.sqlite").path)
            old.exec("DROP TABLE stored_copies;")
            XCTAssertNil(old.lastError)
        }
        let upgraded = try TestPhone(image, key: key, defaults: defaults)
        XCTAssertEqual(try upgraded.index.unconfirmedRecords().map(\.localIdentifier), ["b"])
        XCTAssertFalse(upgraded.index.mayBeStored("never stored"))
        try await upgraded.checkpoint()
        XCTAssertTrue(upgraded.index.hasStoredCopy("b"))
        try await assertRecovers(["a", "b", "c"], "upgraded during a repair")

        // Added once, not again on every launch.
        XCTAssertNoThrow(try BackupIndex(directory: image))
    }

    /// A checkpoint from an older version already hides the photo.
    func testReloadShowsPhotosAnOldCheckpointHid() async throws {
        try await startRepository()
        let snapshot = root.appendingPathComponent("old.sqlite")
        let encrypted = root.appendingPathComponent("old.age")
        try phone.index.snapshot(to: snapshot)
        do {
            let old = try SQLiteDatabase(path: snapshot.path)
            old.exec("UPDATE assets SET state='failed', lastError='Verify: retry';")
            old.exec("PRAGMA wal_checkpoint(TRUNCATE);")
            XCTAssertNil(old.lastError)
        }
        try AssetProcessor.encryptFile(at: snapshot, to: encrypted, recipients: [key.recipient])
        plant(try Data(contentsOf: encrypted), at: slot(2, 0))
        try await phone.reload()
        XCTAssertEqual(phone.index.record(for: "a")?.state, .failed)
        try await phone.checkpoint()
        XCTAssertEqual(phone.index.record(for: "a")?.lastError, "Verify: retry", "Still needs repair")
        try await assertRecovers(["a"], "photo hidden by an old checkpoint")
    }

    // MARK: Rows 0.2.6 left behind

    /// Update the app, or reload or take over on another phone. In each case,
    /// with the file missing, present, or impossible to look for.
    func testOldDestinationsFlagNeverCountsAsStoredHere() async throws {
        for rowState in ["pending", "failed", "skipped", "uploading"] {
            for file in File.allCases {
                for reload in [false, true] {
                    let name = "\(rowState), \(file), \(reload ? "taken over" : "updated")"
                    let folder = try await makeLegacyDestinationChange(name, rowState: rowState, file: file)
                    phone = reload ? try newPhone("new \(name)")
                        : try TestPhone(folder, key: key, defaults: defaults)
                    phone.prefix = "b-folder"
                    if reload {
                        let replay = try await phone.reload()
                        XCTAssertFalse(replay.index.allUploaded().contains { $0.localIdentifier == "p" }, name)
                    }
                    let row = try XCTUnwrap(phone.index.record(for: "p"))
                    XCTAssertNotEqual(row.state, .uploaded, name)
                    XCTAssertEqual(phone.index.storedPhotoCount(), 0, name)
                    XCTAssertEqual(try phone.index.unconfirmedRecords().map(\.localIdentifier), ["p"], name)
                    XCTAssertTrue(phone.index.mayBeStored("p"), "\(name): not dropped before it's checked")
                    phone.index.markLocalSeen(["p"])
                    XCTAssertEqual(phone.index.locallySeenUploadedPairs().count, 0,
                                   "\(name): not tombstoned before it's checked")

                    // Nothing is decided while storage can't be read.
                    let before = metadata
                    FakeBucket.with { $0.refuseHeads = true }
                    do {
                        try await phone.checkpoint()
                        XCTFail("\(name): couldn't look, so it must wait")
                    } catch S3Error.http(403, _) {}
                    XCTAssertEqual(metadata, before, name)
                    XCTAssertEqual(try phone.index.unconfirmedRecords().count, 1, name)
                    XCTAssertNil(try phone.index.pendingWrite(), name)

                    FakeBucket.with { $0.refuseHeads = false }
                    try await phone.checkpoint()
                    let after = try XCTUnwrap(phone.index.record(for: "p"))
                    XCTAssertEqual(after.state, row.state, "\(name): stays queued as it was")
                    XCTAssertEqual(after.lastError, "Verify: size mismatch", "\(name): and still needs repair")
                    XCTAssertEqual(try phone.index.unconfirmedRecords().count, 0, name)
                    XCTAssertEqual(phone.index.hasStoredCopy("p"), file == .present, name)
                    XCTAssertEqual(phone.index.mayBeStored("p"), file == .present, name)
                    XCTAssertEqual(phone.index.locallySeenUploadedPairs().map(\.id),
                                   file == .present ? ["p"] : [], name)
                    try await assertRecovers(file == .present ? ["p"] : [], "0.2.6, \(name)")
                }
            }
        }
    }

    /// Back at A, its own history says what's stored there.
    func testReturningToTheOldDestinationUsesItsOwnHistory() async throws {
        let folder = try await makeLegacyDestinationChange("return", rowState: "failed", file: .missing)
        phone = try TestPhone(folder, key: key, defaults: defaults)
        phone.index.detachFromRepository()
        try await phone.reload()
        XCTAssertEqual(phone.index.record(for: "p")?.state, .uploaded)
        XCTAssertEqual(try phone.index.unconfirmedRecords().count, 0)
        try await phone.checkpoint()
        try await assertRecovers(["a", "p"], "back at the old destination")
    }

    func testStartingSomewhereNewClearsUnconfirmedRows() async throws {
        let folder = try await makeLegacyDestinationChange("new place", rowState: "failed", file: .present)
        phone = try TestPhone(folder, key: key, defaults: defaults)
        phone.index.detachFromRepository()
        try phone.index.startFreshDestination()
        XCTAssertEqual(try phone.index.unconfirmedRecords().count, 0)
        phone.prefix = "c-folder"
        try await phone.checkpoint()
        try await assertRecovers([], "0.2.6 row, then another new place")
    }

    /// The answer arrives after the destination changed, or the row did.
    func testLateAnswersAboutUnconfirmedRowsAreIgnored() async throws {
        let folder = try await makeLegacyDestinationChange("late answer", rowState: "failed", file: .present)
        phone = try TestPhone(folder, key: key, defaults: defaults)
        phone.prefix = "b-folder"
        let row = try XCTUnwrap(phone.index.unconfirmedRecords().first)
        let base = phone.index.chainPosition
        var changed = row
        changed.uuid = "another name"
        phone.index.upsert(changed)
        for isStored in [true, false] { try phone.index.confirm(row, isStored: isStored, at: base) }
        XCTAssertEqual(try phone.index.unconfirmedRecords().map(\.uuid), ["another name"])
        XCTAssertFalse(phone.index.hasStoredCopy("p"))

        phone.index.detachFromRepository()
        for isStored in [true, false] {
            for position in [base, phone.index.chainPosition] {
                await assertThrows(.positionChanged) {
                    try self.phone.index.confirm(changed, isStored: isStored, at: position)
                }
            }
        }
        XCTAssertFalse(phone.index.hasStoredCopy("p"))
    }

    // MARK: Stored copies in journals

    /// A shared file moves while the other photo using it is still queued.
    /// The next journal has to say so, with no checkpoint.
    func testMovedOrReplacedSharedFilesReachTheNextJournal() async throws {
        for moves in [true, false] {
            FakeBucket.reset()
            let scenario = "shared file \(moves ? "moved" : "replaced"), no checkpoint"
            phone = try newPhone(scenario)
            try await startRepository()
            let record = try phone.upload("a-twin")
            let plain = try XCTUnwrap(record.plaintextHash)
            try await phone.flush()
            for id in ["a", "a-twin"] { phone.index.requeue(id, reason: "Verify: size mismatch") }
            try phone.index.recordScan(seen: [], hidden: ["a-twin"], visible: [])
            XCTAssertEqual(phone.index.unjournaledCount(), 0, "Queuing a repair changes nothing stored")

            // What the engine does once "a" has been repaired.
            let moved = moves ? Repo.alternateBlobName(saltHex: TestPhone.salt, plaintextHash: plain, attempt: 1)
                : record.uuid
            let good = try Age.encrypt(TestPhone.content("a"), to: [key.recipient])
            FakeBucket.with {
                $0.objects[phone.blobPath("a")] = Data("junk".utf8)
                $0.objects["/photos/p/\(Repo.objectKey(uuid: moved, sharded: true))"] = good
            }
            let (hash, size) = (Repo.sha256Hex(good), Int64(good.count))
            var repaired = try XCTUnwrap(phone.index.record(for: "a"))
            (repaired.state, repaired.uuid, repaired.journaled) = (.uploaded, moved, false)
            (repaired.ciphertextHash, repaired.byteSize, repaired.lastError) = (hash, size, nil)
            phone.index.upsert(repaired)
            if moves {
                phone.index.repointTwins(from: record.uuid, to: moved, plaintextHash: plain,
                                         ciphertextHash: hash, byteSize: size, excluding: "a")
            }
            phone.index.updateTwinHashes(uuid: moved, plaintextHash: plain, ciphertextHash: hash,
                                         byteSize: size, excluding: "a")

            XCTAssertEqual(phone.index.unjournaledCount(), 2, scenario)
            XCTAssertEqual(Set(phone.index.unjournaledRecords().map(\.state)), [.uploaded],
                           "What's stored, not the state of the repair")
            let generation = phone.index.chainPosition.generation
            try await phone.flush()
            XCTAssertEqual(phone.index.chainPosition.generation, generation, "No checkpoint")
            XCTAssertEqual(phone.index.unjournaledCount(), 0, scenario)
            XCTAssertEqual(phone.index.record(for: "a-twin")?.state, .pending, "Still queued")

            let replay = try await assertRecovers(["a", "a-twin"], scenario)
            let twin = try XCTUnwrap(replay.index.record(for: "a-twin"))
            XCTAssertEqual(twin.uuid, moved)
            XCTAssertEqual(twin.ciphertextHash, hash)
            XCTAssertTrue(twin.hidden, "With its current Hidden flag")
        }
    }

    /// A copy that changes while its journal is being written isn't covered
    /// by that journal. One that only starts a repair is.
    func testStoredCopiesAreOnlyMarkedIfUnchanged() async throws {
        try await startRepository()
        var records: [String: AssetRecord] = [:]
        for id in ["changes", "repairs"] { records[id] = try phone.upload(id) }
        let (index, record) = (phone.index, try XCTUnwrap(records["changes"]))
        index.requeue("changes", reason: "Verify: size mismatch")
        XCTAssertEqual(index.unjournaledCount(), 2)
        FakeBucket.with {
            $0.afterPut = { _ in
                index.requeue("repairs", reason: "Verify: size mismatch")
                // Only its hash changes, so nothing else can give it away.
                index.updateTwinHashes(uuid: record.uuid, plaintextHash: record.plaintextHash ?? "",
                                       ciphertextHash: "newer", byteSize: record.byteSize, excluding: "")
            }
        }
        try await phone.flush()
        FakeBucket.with { $0.afterPut = nil }
        XCTAssertEqual(index.unjournaledRecords().map(\.localIdentifier), ["changes"])
        XCTAssertEqual(index.unjournaledRecords().first?.ciphertextHash, "newer")
    }

    /// A deleted photo that's back and waiting to upload is still a tombstone
    /// to everyone else, so that's what gets journaled.
    func testDeletedStoredCopyStaysDeletedInAJournal() async throws {
        try await startRepository()
        try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        phone.index.markPurgeStarted(["b"])
        phone.index.resurrect("b")
        XCTAssertEqual(phone.index.unjournaledRecords().map(\.state), [.deleted])
        try await phone.flush()
        XCTAssertEqual(phone.index.unjournaledCount(), 0)
        XCTAssertEqual(phone.index.record(for: "b")?.state, .pending)
        try await assertRecovers(["a"], tombstones: ["b"], "deleted, back, not uploaded yet")
    }

    /// Copies sharing a blob follow it when it's replaced or moved, and stop
    /// it being purged.
    func testStoredCopiesFollowSharedBlobs() async throws {
        try await startRepository()
        let record = try phone.upload("a-twin")
        let plain = try XCTUnwrap(record.plaintextHash)
        try await phone.flush()
        phone.index.requeue("a-twin", reason: "Verify: size mismatch")
        XCTAssertTrue(phone.index.blobReferencedOutside(record.uuid, excluding: ["a"]))

        phone.index.updateTwinHashes(uuid: record.uuid, plaintextHash: plain, ciphertextHash: "new",
                                     byteSize: 99, excluding: "a")
        let blob = FakeBucket.with { $0.objects[phone.blobPath("a")] }
        let moved = Repo.alternateBlobName(saltHex: TestPhone.salt, plaintextHash: plain, attempt: 1)
        FakeBucket.with {
            $0.objects["/photos/p/\(Repo.objectKey(uuid: moved, sharded: true))"] = blob
            $0.objects[phone.blobPath("a")] = Data("junk".utf8)
        }
        let before = phone.index
        before.repointTwins(from: record.uuid, to: moved, plaintextHash: plain,
                            ciphertextHash: "moved", byteSize: 77, excluding: "nothing")
        XCTAssertTrue(before.referencedUUIDs().contains(moved))
        XCTAssertTrue(before.blobReferencedOutside(moved, excluding: ["a"]))
        try await phone.checkpoint()
        let replay = try await assertRecovers(["a", "a-twin"], "shared file moved during a repair")
        let twin = try XCTUnwrap(replay.index.record(for: "a-twin"))
        XCTAssertEqual(twin.uuid, moved)
        XCTAssertEqual(twin.ciphertextHash, "moved")
        XCTAssertEqual(twin.byteSize, 77)
    }

    func testStoredCopyHashesFollowAReplacedSharedBlob() async throws {
        try await startRepository()
        let record = try phone.upload("a-twin")
        try await phone.flush()
        phone.index.requeue("a-twin", reason: "Verify: size mismatch")
        phone.index.updateTwinHashes(uuid: record.uuid, plaintextHash: try XCTUnwrap(record.plaintextHash),
                                     ciphertextHash: "new", byteSize: 99, excluding: "a")
        try await phone.checkpoint()
        let twin = try await TestPhone.replay(key: key).index.record(for: "a-twin")
        XCTAssertEqual(twin?.ciphertextHash, "new")
        XCTAssertEqual(twin?.byteSize, 99)
    }

    /// Nothing local reaches a checkpoint, including the triggers.
    func testCheckpointsContainNoStoredCopiesOrTriggers() async throws {
        try await startRepository()
        phone.index.requeue("a", reason: "secret repair reason")
        let snapshot = root.appendingPathComponent("snapshot.sqlite")
        try phone.index.snapshot(to: snapshot)
        XCTAssertTrue(phone.index.hasStoredCopy("a"), "The live copy must survive its own snapshot")
        XCTAssertEqual(phone.index.record(for: "a")?.state, .pending)
        let bytes = try Data(contentsOf: snapshot)
        for text in ["stored_cop", "TRIGGER", "secret repair reason"] {
            XCTAssertNil(bytes.range(of: Data(text.utf8)), text)
        }
        let contents = try SQLiteDatabase(path: snapshot.path)
        XCTAssertEqual(contents.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger';"), 0)
        XCTAssertEqual(contents.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded';"), 1)
    }

    // MARK: Interrupted purges

    /// A purge lands, but the phone doesn't find out. However it's settled,
    /// its rows must be gone before the very next checkpoint.
    func testInterruptedPurgeStaysPurged() async throws {
        for shared in [false, true] {
            for landed in [false, true] {
                for relaunch in [false, true] {
                    FakeBucket.reset()
                    let scenario = "interrupted purge, \(shared ? "shared" : "own") file, "
                        + "\(landed ? "landed" : "sent again")\(relaunch ? ", relaunched" : "")"
                    phone = try newPhone(scenario)
                    let id = shared ? "a-twin" : "b"
                    try await startRepository()
                    let record = try phone.upload(id)
                    try await phone.flush()
                    phone.index.markDeleted(id, at: Date(timeIntervalSince1970: 1_700_000_000.123))
                    try await phone.flush()
                    phone.index.markPurgeStarted([id])
                    if !shared { FakeBucket.with { $0.objects[phone.blobPath(id)] = nil } }
                    await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal(purging: [record]) }
                    XCTAssertEqual(phone.index.record(for: id)?.state, .deleted)
                    if landed { FakeBucket.deliverHeldPuts() }
                    if relaunch {
                        let image = root.appendingPathComponent("image \(scenario)")
                        try Self.copyState(from: phone.directory, to: image)
                        phone = try TestPhone(image, key: key, defaults: defaults)
                    }

                    try await phone.checkpoint()   // settles the purge first
                    FakeBucket.deliverHeldPuts()
                    XCTAssertNil(phone.index.record(for: id), scenario)
                    try await assertRecovers(["a"], scenario)
                }
            }
        }
    }

    /// The photo came back, was uploaded under the same name and was deleted
    /// again. That's a new deletion, and its file can still be restored.
    func testPurgeLeavesALaterDeletionAlone() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date(timeIntervalSince1970: 1_700_000_000))
        try await phone.flush()
        phone.index.markPurgeStarted(["b"])
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal(purging: [record]) }
        phone.index.resurrect("b")
        XCTAssertEqual(try phone.upload("b").uuid, record.uuid)
        phone.index.markDeleted("b", at: Date(timeIntervalSince1970: 1_700_000_500))
        try await phone.flush()
        XCTAssertEqual(phone.index.record(for: "b")?.state, .deleted)
        try await phone.checkpoint()
        try await assertRecovers(["a"], tombstones: ["b"], "deleted again during its purge")
    }

    /// Back, but not uploaded yet. Its row stays and its old tombstone goes.
    func testPurgeRemovesTheTombstoneOfAPhotoWaitingToUpload() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date(timeIntervalSince1970: 1_700_000_000))
        try await phone.flush()
        phone.index.markPurgeStarted(["b"])
        FakeBucket.with { $0.objects[phone.blobPath("b")] = nil }
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal(purging: [record]) }
        phone.index.resurrect("b")
        XCTAssertTrue(phone.index.hasStoredCopy("b"), "Still a tombstone until the purge is settled")
        try await phone.checkpoint()
        XCTAssertEqual(phone.index.record(for: "b")?.state, .pending)
        XCTAssertFalse(phone.index.hasStoredCopy("b"))
        try await assertRecovers(["a"], "came back during its purge")
    }

    /// Asked to purge a photo that's already back: nothing is written for it.
    func testPurgeSkipsAPhotoThatHasComeBack() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        phone.index.resurrect("b")
        try await phone.flush(purging: [record])
        XCTAssertEqual(phone.index.record(for: "b")?.state, .uploaded)
        try await assertRecovers(["a", "b"], "back before its purge")
    }

    /// Records saved before purges were included can still be settled. The
    /// tombstone stays, and the next cleanup purges it again.
    func testSavedWritesWithoutPurgesStillSettle() async throws {
        try await startRepository()
        let record = try phone.upload("b")
        try await phone.flush()
        phone.index.markDeleted("b", at: Date())
        try await phone.flush()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal(purging: [record]) }
        let json = try XCTUnwrap(phone.index.metaValue("repo.pendingWrite"))
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertNotNil(saved.removeValue(forKey: "purged"))
        phone.index.setMeta("repo.pendingWrite",
                            String(decoding: try JSONSerialization.data(withJSONObject: saved), as: UTF8.self))
        let head = try await phone.settle()
        XCTAssertTrue(head.isSettled)
        XCTAssertEqual(phone.index.record(for: "b")?.state, .deleted)
        try await phone.flush(purging: [record])
        try await phone.checkpoint()
        try await assertRecovers(["a"], "purged again after an older record")
    }

    /// One of our journals with no saved record, recognised using the key,
    /// lists its own purges. Later deletions are left alone.
    func testOwnJournalWithoutARecordStillPurges() async throws {
        for deletedLater in [false, true] {
            FakeBucket.reset()
            phone = try newPhone("own journal \(deletedLater)")
            phone.identity = key
            try await startRepository()
            let record = try phone.upload("b")
            try await phone.flush()
            let written = Date(timeIntervalSince1970: 1_767_225_600)
            phone.index.markDeleted("b", at: written.addingTimeInterval(deletedLater ? 60 : -60))
            try await phone.flush()
            let next = try XCTUnwrap(phone.chain.plan().journal)
            let journal = Repo.Journal(
                generation: next.gen, seq: next.seq, prevHash: phone.index.chainPosition.lastHash,
                device: "d", instance: "this-phone", createdAt: "2026-01-01T00:00:00Z",
                entries: [Repo.Entry(op: .purge, uuid: record.uuid, localIdentifier: "b",
                                     at: "2026-01-01T00:00:00Z")])
            plant(try Repo.encodeJournal(journal, recipients: [key.recipient]), at: next)
            try await phone.checkpoint()
            XCTAssertEqual(phone.index.record(for: "b") == nil, !deletedLater)
            try await assertRecovers(["a"], tombstones: deletedLater ? ["b"] : [],
                                     "own journal, deleted later \(deletedLater)")
        }
    }

    // MARK: Reinstalling and taking over

    private func minutes(_ minutes: Double) -> Date {
        TakeOverMargin.clockStart.addingTimeInterval(minutes * 60)
    }

    /// The review's exact sequence. An install reloads, abandons one
    /// checkpoint and leaves another in flight. A new install with no record
    /// of either takes over. Then both old requests land.
    private func takeOverAfterTwoAbandonedCheckpoints(
        oldClock: Date, newClock: Date
    ) async throws -> (old: [Repo.Slot], new: Int) {
        try await startRepository()
        phone.now = oldClock
        try await phone.reload()
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        let first = try XCTUnwrap(phone.index.pendingWrite()).slot
        phone.index.outbox.removeAll()   // its saved bytes are lost
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
        await phone.leaveInFlight { _ = try await self.phone.writer.writeCheckpoint() }
        let second = try XCTUnwrap(phone.index.pendingWrite()).slot

        phone = try newPhone("new install \(UUID().uuidString)")
        phone.now = newClock
        try await phone.reload()
        try await phone.flush()
        try phone.upload("c")
        try await phone.flush()
        let generation = try XCTUnwrap(phone.index.chainPosition.generation)
        FakeBucket.deliverHeldPuts()
        return ([first, second], generation)
    }

    func testTakeOverAfterSeveralAbandonedCheckpoints() async throws {
        try await onEachKindOfStore { store in
            let result = try await takeOverAfterTwoAbandonedCheckpoints(
                oldClock: minutes(500_000), newClock: minutes(500_005))
            XCTAssertEqual(result.old, [slot(500_001, 0), slot(500_002, 0)])
            XCTAssertEqual(result.new, 500_006)
            let head = try await phone.settle()
            XCTAssertEqual(head, .current)
            try await assertRecovers(["a", "c"], "take-over after abandoned checkpoints, \(store)")
        }
    }

    /// One phone takes over, but its checkpoint is still in flight when the
    /// first phone, which has its own record of attempts, reloads.
    func testFirstPhoneReloadsAfterAnotherTookOver() async throws {
        try await onEachKindOfStore { store in
            try await startRepository()
            let other = try newPhone("other \(UUID().uuidString)")
            other.now = minutes(500_000)
            try await other.reload()
            await other.leaveInFlight { _ = try await other.writer.writeCheckpoint() }

            phone.now = minutes(500_002)
            try await phone.reload()
            try await phone.flush()
            try phone.upload("c")
            try await phone.flush()
            FakeBucket.deliverHeldPuts()
            let head = try await phone.settle()
            XCTAssertEqual(head, .current)
            try await assertRecovers(["a", "c"], "reload after another take-over, \(store)")
        }
    }

    /// **Not protected.** If the new install's clock is wrong, only the fixed
    /// margin is left, and that can be below the old request. If these start
    /// to pass as protected, update TakeOverMargin's comment and Help.
    func testKnownLimitAWrongClockCanStillHideChanges() async throws {
        try await onEachKindOfStore { store in
            let result = try await takeOverAfterTwoAbandonedCheckpoints(
                oldClock: minutes(500_000), newClock: Date(timeIntervalSince1970: 0))
            XCTAssertEqual(result.new, 1_002, "Never worse than the fixed margin")
            XCTAssertLessThan(result.new, result.old[1].gen)
            assertConflict(try await phone.settle(), "The writer does notice, \(store)")
            // "c" is hidden from both recovery paths.
            try await assertRecovers(["a"], "known limit, clock set back, \(store)")
        }
    }

    /// **Not protected.** Two take-overs in the same minute, with more than
    /// one checkpoint abandoned between them.
    func testKnownLimitTakeOversInTheSameMinute() async throws {
        try await onEachKindOfStore { store in
            let result = try await takeOverAfterTwoAbandonedCheckpoints(
                oldClock: minutes(500_000), newClock: minutes(500_000.9))
            XCTAssertEqual(result.new, result.old[0].gen, "Both installs use this generation")
            XCTAssertLessThan(result.new, result.old[1].gen)
            assertConflict(try await phone.settle(), "The writer does notice, \(store)")
            try await assertRecovers(["a"], "known limit, same minute, \(store)")
        }
    }

    func testRepeatedReloadsWriteNothingAndDoNotKeepJumping() async throws {
        try await startRepository()
        let before = metadata
        for _ in 0..<5 {
            try await phone.reload()
            XCTAssertEqual(try phone.chain.plan().checkpoint, slot(1_002, 0))
        }
        for minute in [2_000.0, 2_001, 2_001, 1_500, 0] {
            phone.now = minutes(minute)
            try await phone.reload()
        }
        XCTAssertEqual(try phone.chain.plan().checkpoint, slot(2_002, 0),
                       "It follows the clock forwards, and never goes back")
        XCTAssertEqual(metadata, before)
    }

    func testTakeOverMarginHandlesAnyClock() {
        func highest(_ newest: Int, _ now: Date) -> Int {
            TakeOverMargin.highestPossibleAttempt(newest: newest, now: now)
        }
        XCTAssertEqual(TakeOverMargin.clockStart, ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z"))
        XCTAssertEqual(highest(5, minutes(480_000.99)), 480_000)
        XCTAssertEqual(highest(480_000, minutes(480_000)), 481_000, "Above the clock, the fixed margin is used")
        for broken in [Date.distantPast, .distantFuture, minutes(-1), minutes(50_000_001),
                       Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -.infinity),
                       Date(timeIntervalSince1970: .nan),
                       Date(timeIntervalSince1970: .greatestFiniteMagnitude)] {
            XCTAssertEqual(highest(5, broken), 1_005, "\(broken.timeIntervalSince1970)")
        }
        XCTAssertEqual(highest(.max - 10, minutes(1)), .max - 10)
    }

    /// The order must be numeric. As text, "1000000" comes before "999999".
    func testGenerationsPastSixDigits() async throws {
        XCTAssertEqual(Repo.checkpointKey(gen: 2), "checkpoints/000002/checkpoint.age")
        for gen in [999_999, 1_000_000, 50_000_000, 5_000_000_000] {
            for seq in [0, 1, 1_000_000] {
                let key = slot(gen, seq).key
                XCTAssertTrue(key.hasPrefix("checkpoints/\(gen)/"), key)
                let parsed = Repo.parseMetadataKey(key)
                XCTAssertEqual(parsed?.gen, gen)
                XCTAssertEqual(parsed?.seq, seq)
            }
        }

        try await startRepository()
        phone.now = minutes(999_998)
        try await phone.reload()
        try await phone.checkpoint()
        XCTAssertEqual(phone.index.chainPosition.generation, 999_999)
        try phone.upload("b")
        try await phone.flush()
        try await assertRecovers(["a", "b"], "generation 999999")
        // An ordinary one-step rollover into seven digits.
        try await phone.checkpoint()
        try phone.upload("c")
        try await phone.flush()
        XCTAssertNotNil(object(slot(1_000_000, 1)))
        let head = try await phone.settle()
        XCTAssertEqual(head, .current)
        let replay = try await assertRecovers(["a", "b", "c"], "generation 1000000")
        XCTAssertEqual(replay.recovered, 0)
    }

    // MARK: Locked phone

    /// Journals and settling only need ciphertext. A checkpoint starts as
    /// plaintext, so it waits, and nothing is sent or left half-done.
    func testLockedPhoneCanSettleAndJournalButNotCheckpoint() async throws {
        try await startRepository()
        try phone.upload("b")
        await phone.leaveInFlight { _ = try await self.phone.writer.writeJournal() }
        try phone.upload("c")
        phone.isLocked = true
        try phone.setPlaintextFolderUsable(false)
        defer { try? phone.setPlaintextFolderUsable(true) }
        try await phone.flush()
        XCTAssertEqual(phone.index.unjournaledCount(), 0)

        let sent = FakeBucket.with { $0.accepted.count }
        do {
            try await phone.checkpoint()
            XCTFail("Needs plaintext")
        } catch is DeviceLock.Locked {}

        // It locks just after the check.
        phone.isLocked = false
        do {
            try await phone.checkpoint()
            XCTFail("Can't write the snapshot")
        } catch {
            XCTAssertTrue(DeviceLock.explains(error, protectedDataAvailable: false), "\(error)")
        }
        XCTAssertNil(phone.index.databaseError, "The live index is fine")
        XCTAssertNil(try phone.index.pendingWrite())
        XCTAssertEqual(FakeBucket.with { $0.accepted.count }, sent)

        try phone.setPlaintextFolderUsable(true)
        try await phone.checkpoint()
        try await assertRecovers(["a", "b", "c"], "after unlocking")
    }

    /// The replayed database becomes unreadable after it's been attached.
    func testLockDuringAdoptionChangesNothingAndCanBeRetried() async throws {
        try await startRepository()
        let replay = try await TestPhone.replay(key: key)
        try phone.upload("local")
        let (rows, position) = (phone.index.allIdentifiers(), phone.index.chainPosition)
        let plan = try phone.chain.plan()
        let folder = phone.work.plaintext
        do {
            try phone.index.adopt(replay, destination: phone.destination, tempDir: folder, now: phone.now) {
                Self.makeUnreadable(in: folder, suffix: ".adopt.sqlite")
            }
            XCTFail("Its source can't be read")
        } catch {
            XCTAssertTrue(DeviceLock.explains(error, protectedDataAvailable: false), "\(error)")
        }
        XCTAssertNil(phone.index.databaseError, "The live index is fine")
        XCTAssertEqual(phone.index.allIdentifiers(), rows)
        XCTAssertEqual(phone.index.chainPosition, position)
        XCTAssertEqual(try phone.chain.plan(), plan)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])

        try phone.index.adopt(replay, destination: phone.destination, tempDir: folder, now: phone.now)
        XCTAssertNil(phone.index.databaseError)
        XCTAssertEqual(phone.index.allIdentifiers(), ["a"])
        try await phone.checkpoint()
        try await assertRecovers(["a"], "adopted after a lock")
    }

    /// Problems with the live index itself must still stop everything.
    func testLiveIndexErrorsDuringAdoptionStillStick() async throws {
        try await startRepository()
        let replay = try await TestPhone.replay(key: key)
        let failing = try newPhone("failing")
        try failing.upload("local")
        let other = try SQLiteDatabase(path: failing.directory.appendingPathComponent("index.sqlite").path)
        other.exec("""
            CREATE TRIGGER fails BEFORE INSERT ON assets BEGIN SELECT RAISE(ABORT, 'live index failure'); END;
            """)
        XCTAssertNil(other.lastError)
        XCTAssertThrowsError(try failing.index.adopt(replay, destination: failing.destination,
                                                     tempDir: failing.work.plaintext))
        XCTAssertNotNil(failing.index.databaseError)
        XCTAssertEqual(failing.index.allIdentifiers(), ["local"], "Rolled back")
        XCTAssertEqual(failing.index.chainPosition, .unattached)
    }

    nonisolated private static func makeUnreadable(in folder: URL, suffix: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasSuffix(suffix) {
            // In place: replacing it would leave the open file readable.
            guard let file = try? FileHandle(forWritingTo: folder.appendingPathComponent(name)) else { continue }
            try? file.truncate(atOffset: 0)
            try? file.write(contentsOf: Data(repeating: 0x5A, count: 64 * 1024))
            try? file.close()
        }
    }

    /// It locks just after the checkpoint was decrypted. That must never be
    /// blamed on the checkpoint or the key, unlike a database that's bad.
    func testLockDuringReplayIsNotAnUnreadableCheckpoint() async throws {
        try await startRepository()
        for locks in [true, false] {
            var checks = 0
            do {
                _ = try await TestPhone.replay(key: key) { work in
                    checks += 1
                    if checks == 1 { Self.makeUnreadable(in: work.plaintext, suffix: "checkpoint.sqlite") }
                    return checks == 1 || !locks
                }
                XCTFail("Its database can't be read")
            } catch is DeviceLock.Locked {
                XCTAssertTrue(locks)
            } catch RepositoryReplay.Failure.newestGenerationUnreadable(1, _) {
                XCTAssertFalse(locks)
            }
            XCTAssertEqual(checks, 2)
        }
        do {
            _ = try await TestPhone.replay(key: key) { _ in false }
            XCTFail("Locked before it's opened")
        } catch is DeviceLock.Locked {}
        try await assertRecovers(["a"], "replayed after a lock")
    }

    /// Not being able to decrypt our journal because the phone is locked
    /// doesn't make it another writer's.
    func testLockedPhoneNeverMistakesOurJournalForAConflict() async throws {
        phone.identity = key
        try await startRepository()
        plant(try legacyJournal(slot(1, 2), after: phone.index.chainPosition.lastHash, adding: "a"),
              at: slot(1, 2))
        try phone.setPlaintextFolderUsable(false)
        defer { try? phone.setPlaintextFolderUsable(true) }
        do {
            let head = try await phone.settle()
            XCTFail("Couldn't decrypt it, so nothing is known: \(head)")
        } catch {
            XCTAssertTrue(DeviceLock.explains(error, protectedDataAvailable: false), "\(error)")
        }
        try phone.setPlaintextFolderUsable(true)
        let head = try await phone.settle()
        XCTAssertEqual(head, .settled(slot(1, 2)))
    }

    /// Nor does it make a good file look corrupt, or move it elsewhere.
    func testLockedPhoneNeverMistakesAGoodFileForACorruptOne() async throws {
        let record = try phone.upload("b")
        let before = FakeBucket.with { $0.objects }
        let original = root.appendingPathComponent("original")
        try TestPhone.content("b").write(to: original)
        let blobs = BlobStore(client: phone.client, recipients: phone.recipients, identity: key,
                              work: phone.work, saltHex: TestPhone.salt, shardedLayout: true)
        try phone.setPlaintextFolderUsable(false)
        defer { try? phone.setPlaintextFolderUsable(true) }
        do {
            _ = try await blobs.store(plaintextURL: original, record: record, forceUpload: true)
            XCTFail("Couldn't check it")
        } catch {
            XCTAssertTrue(DeviceLock.explains(error, protectedDataAvailable: false), "\(error)")
        }
        XCTAssertEqual(FakeBucket.with { $0.objects }, before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: phone.work.encrypted.path), [])
    }

    /// Only ciphertext may go where a locked phone can read it.
    func testEncryptedFolderOnlyEverHoldsCiphertext() async throws {
        let folder = phone.work.encrypted
        let lock = NSLock()
        var seen = 0
        var plaintext: [String] = []
        FakeBucket.with {
            $0.beforePut = { _ in
                for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                    let data = (try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()
                    lock.withLock {
                        seen += 1
                        if !data.starts(with: Data("age-encryption.org/v1".utf8)) { plaintext.append(name) }
                    }
                }
            }
        }
        try await startRepository()
        try await phone.checkpoint()
        let original = root.appendingPathComponent("original")
        try Data("new photo".utf8).write(to: original)
        _ = try await BlobStore(client: phone.client, recipients: phone.recipients, identity: key,
                                work: phone.work, saltHex: TestPhone.salt, shardedLayout: true)
            .store(plaintextURL: original,
                   record: AssetRecord(localIdentifier: "n", uuid: "", state: .pending, mediaType: .photo,
                                       filename: "", byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil),
                   forceUpload: false)
        XCTAssertGreaterThanOrEqual(lock.withLock { seen }, 4, "Journal, checkpoints and a photo")
        XCTAssertEqual(lock.withLock { plaintext }, [])
        for used in [phone.work.encrypted, phone.work.plaintext] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: used.path), [])
        }
    }

    func testWorkFoldersAreEmptiedAndKeepTheirProtection() throws {
        XCTAssertEqual(WorkFolders.plaintextProtection, .complete,
                       "A privacy decision. The privacy policy describes this")
        XCTAssertEqual(WorkFolders.encryptedProtection, Outbox.protection)
        let folder = root.appendingPathComponent("folders", isDirectory: true)
        let first = WorkFolders(emptying: folder)
        // The last is where older versions kept their files.
        for leftover in [first.encrypted.appendingPathComponent("a"),
                         first.plaintext.appendingPathComponent("b"), folder.appendingPathComponent("c")] {
            try Data("left".utf8).write(to: leftover)
        }
        let second = WorkFolders(emptying: folder)
        let remaining = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        XCTAssertEqual(Set(remaining), ["encrypted", "plaintext"])
        XCTAssertNotEqual(second.encrypted, second.plaintext)
        // Launching must survive the folders being impossible to create.
        let blocked = root.appendingPathComponent("a file")
        try Data().write(to: blocked)
        _ = WorkFolders(emptying: blocked)
    }

    func testOnlyFileAccessProblemsCountAsALock() {
        func explained(_ error: Error, available: Bool) -> Bool {
            DeviceLock.explains(error, protectedDataAvailable: available)
        }
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        for error in [denied, CocoaError(.fileReadNoPermission) as NSError,
                      CocoaError(.fileWriteNoPermission) as NSError,
                      NSError(domain: NSCocoaErrorDomain, code: 256,
                              userInfo: [NSUnderlyingErrorKey: denied])] {
            XCTAssertTrue(explained(error, available: true), "Unlocked again by now: \(error)")
        }
        for error in [CocoaError(.fileWriteUnknown), SQLiteDatabase.DBError.step("disk I/O error"),
                      PhotoLibrary.ExportError.notFound] as [Error] {
            XCTAssertTrue(explained(error, available: false), "\(error)")
            XCTAssertFalse(explained(error, available: true), "\(error)")
        }
        // Never the network, even where a firewall's refusal is an EPERM.
        for error in [URLError(.networkConnectionLost), S3Error.http(403, ""), CancellationError(),
                      URLError(.cannotConnectToHost, userInfo: [NSUnderlyingErrorKey: denied]),
                      Age.Error.authenticationFailed] as [Error] {
            XCTAssertFalse(explained(error, available: false), "\(error)")
            XCTAssertFalse(explained(error, available: true), "\(error)")
        }
    }
}

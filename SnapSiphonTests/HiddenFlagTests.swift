import XCTest
@testable import SnapSiphon

/// Deletion checks trust a row that has been seen on this phone and isn't
/// hidden. If either is outdated, a photo in the locked Hidden album could
/// look deleted.
@MainActor
final class HiddenFlagTests: RepositoryTestCase {
    private var canBeTombstoned: Set<String> {
        Set(phone.index.locallySeenUploadedPairs().map(\.id))
    }

    /// Make one of the scan's updates fail, as if it stopped there. A trigger on a
    /// plain connection makes a real SQLite error.
    private func failUpdates(of column: String, to value: Int, for id: String) throws {
        let other = try SQLiteDatabase(path: phone.directory.appendingPathComponent("index.sqlite").path)
        other.exec("""
            CREATE TRIGGER stops BEFORE UPDATE OF \(column) ON assets
            WHEN NEW.localIdentifier='\(id)' AND NEW.\(column)=\(value) AND OLD.\(column) != \(value)
            BEGIN SELECT RAISE(ABORT, 'stopped here'); END;
            """)
        XCTAssertNil(other.lastError)
    }

    /// The reported sequence. Reload brought back an old Hidden flag, and the
    /// scan stops partway through saving what it saw.
    func testScanThatStopsPartwaySavesNothing() async throws {
        // Over 500 rows, so each change takes more than one statement.
        let ids = (0..<1_200).map { String(format: "%04d", $0) }
        let (hidden, visible) = (Array(ids[0..<600]), Array(ids[600...]))
        for (column, value, id) in [("hidden", 1, "0000"), ("hidden", 1, "0599"), ("hidden", 0, "1199"),
                                    ("localSeen", 1, "0000"), ("localSeen", 1, "1199")] {
            let name = "stopped at \(column)=\(value) for \(id)"
            phone = try newPhone(name)
            for id in ids {
                phone.index.upsert(AssetRecord(
                    localIdentifier: id, uuid: id, state: .uploaded, mediaType: .photo, filename: id,
                    byteSize: 1, createdAt: nil, uploadedAt: Date(), lastError: nil, journaled: true,
                    // Every flag is the wrong way round, as after that Reload.
                    hidden: visible.contains(id)))
            }
            try failUpdates(of: column, to: value, for: id)
            XCTAssertThrowsError(try phone.index.recordScan(seen: ids, hidden: hidden, visible: visible), name)
            XCTAssertNotNil(phone.index.databaseError, "\(name): the error must stick")
            XCTAssertEqual(canBeTombstoned, [], name)

            // As the next launch finds it.
            phone = try TestPhone(phone.directory, key: key, defaults: defaults)
            XCTAssertEqual(canBeTombstoned, [], name)
            XCTAssertEqual(phone.index.record(for: hidden[0])?.hidden, false, "\(name): nothing was saved")
            XCTAssertEqual(phone.index.record(for: visible[0])?.hidden, true, name)

            // It works once the problem is gone.
            let other = try SQLiteDatabase(path: phone.directory.appendingPathComponent("index.sqlite").path)
            other.exec("DROP TRIGGER stops;")
            try phone.index.recordScan(seen: ids, hidden: hidden, visible: visible)
            XCTAssertEqual(canBeTombstoned, Set(visible), name)
        }
    }

    /// Hidden is saved first, so what one transaction guarantees also holds in order.
    func testScanSavesHiddenBeforeSeen() throws {
        let record = AssetRecord(localIdentifier: "a", uuid: "a", state: .uploaded, mediaType: .photo,
                                 filename: "a", byteSize: 1, createdAt: nil, uploadedAt: Date(),
                                 lastError: nil)
        phone.index.upsert(record)
        let other = try SQLiteDatabase(path: phone.directory.appendingPathComponent("index.sqlite").path)
        // Fails unless Hidden was set first, within the same transaction.
        other.exec("""
            CREATE TRIGGER checks_order BEFORE UPDATE OF localSeen ON assets WHEN OLD.hidden=0
            BEGIN SELECT RAISE(ABORT, 'seen was saved first'); END;
            """)
        XCTAssertNil(other.lastError)
        XCTAssertNoThrow(try phone.index.recordScan(seen: ["a"], hidden: ["a"], visible: []))
        XCTAssertEqual(phone.index.record(for: "a")?.hidden, true)
    }

    /// Every combination of the flag the upload read, the row's flag when it
    /// finishes, and the exported photo's. This covers an upload that overlaps
    /// a scan or Reload, a queued row that Reload brought back with an old
    /// flag, and a new row whose flag was never saved.
    func testUploadNeverLosesAHiddenFlag() throws {
        for id in ["photo", AssetRecord.liveMotionIdentifier(for: "photo")] {
            for read in [false, true] {
                for current in [false, true] {
                    for exported in [false, true] {
                        let name = "\(id), read \(read), row \(current), exported \(exported)"
                        phone = try newPhone(name)
                        var stale = AssetRecord(
                            localIdentifier: id, uuid: "", state: .pending, mediaType: .photo, filename: "",
                            byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil, hidden: read)
                        phone.index.upsert(stale)
                        try phone.index.recordScan(seen: [], hidden: current ? [id] : [],
                                                   visible: current ? [] : [id])

                        // Starting only keeps the row's flag.
                        stale.state = .uploading
                        phone.index.saveKeepingHidden(stale)
                        XCTAssertEqual(phone.index.record(for: id)?.state, .uploading, name)
                        XCTAssertEqual(phone.index.record(for: id)?.hidden, current, name)
                        XCTAssertEqual(canBeTombstoned, [], name)

                        stale.state = .uploaded
                        stale.uuid = "blob"
                        stale.filename = "new.jpg"
                        try phone.index.recordUpload(stale, exportedAsHidden: exported)
                        let saved = try XCTUnwrap(phone.index.record(for: id))
                        XCTAssertEqual(saved.hidden, current || exported, name)
                        XCTAssertEqual(saved.state, .uploaded, name)
                        XCTAssertEqual(saved.filename, "new.jpg", "Everything else is saved")
                        XCTAssertEqual(canBeTombstoned, current || exported ? [] : [id], name)
                        XCTAssertEqual(phone.index.unjournaledRecords().map(\.hidden), [current || exported],
                                       "\(name): the journal gets the same flag")

                        // Only a scan clears it, and then a real deletion is noticed.
                        try phone.index.recordScan(seen: [id], hidden: [], visible: [id])
                        XCTAssertEqual(canBeTombstoned, [id], name)
                    }
                }
            }
        }
    }

    /// Reload can also remove the row before the upload finishes.
    func testUploadWithNoRowUsesEitherFlag() throws {
        for read in [false, true] {
            for exported in [false, true] {
                let id = "\(read) \(exported)"
                try phone.index.recordUpload(AssetRecord(
                    localIdentifier: id, uuid: id, state: .uploaded, mediaType: .photo, filename: id,
                    byteSize: 1, createdAt: nil, uploadedAt: Date(), lastError: nil, hidden: read),
                    exportedAsHidden: exported)
                XCTAssertEqual(phone.index.record(for: id)?.hidden, read || exported, id)
                XCTAssertEqual(canBeTombstoned.contains(id), !(read || exported), id)
            }
        }
        var new = try XCTUnwrap(phone.index.record(for: "false false"))
        new.localIdentifier = "started"
        new.hidden = true
        phone.index.saveKeepingHidden(new)
        XCTAssertEqual(phone.index.record(for: "started")?.hidden, true, "There's no flag to keep")
    }

    /// Pause, Reload, then Resume without a scan. A real checkpoint brings a
    /// queued photo back with the flag it had before it was hidden.
    func testQueuedPhotoReloadedWithAnOldFlag() async throws {
        let queued = AssetRecord(
            localIdentifier: "p", uuid: "", state: .pending, mediaType: .photo, filename: "",
            byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil)
        phone.index.upsert(queued)
        try await startRepository()
        try phone.index.recordScan(seen: ["p"], hidden: ["p"], visible: [])
        let readBeforeReload = try XCTUnwrap(phone.index.record(for: "p"))
        XCTAssertTrue(readBeforeReload.hidden)
        try await phone.reload()
        let reloaded = try XCTUnwrap(phone.index.record(for: "p"))
        XCTAssertEqual(reloaded.state, .pending, "Still queued, so Resume uploads it")
        XCTAssertFalse(reloaded.hidden, "Reload brought back the old flag")

        // One upload read the row after Reload, and the other before it.
        for var row in [reloaded, readBeforeReload] {
            row.state = .uploaded
            row.uuid = "blob"
            try phone.index.recordUpload(row, exportedAsHidden: true)
            XCTAssertEqual(phone.index.record(for: "p")?.hidden, true)
            XCTAssertFalse(canBeTombstoned.contains("p"))
            try await phone.reload()
        }
    }

    /// Nothing about a finished upload is saved unless all of it is.
    func testUploadThatCannotBeSavedSavesNothing() throws {
        let queued = AssetRecord(
            localIdentifier: "p", uuid: "", state: .uploading, mediaType: .photo, filename: "",
            byteSize: 0, createdAt: nil, uploadedAt: nil, lastError: nil)
        for (column, value) in [("hidden", 1), ("localSeen", 1)] {
            phone = try newPhone("upload stopped at \(column)")
            phone.index.upsert(queued)
            try failUpdates(of: column, to: value, for: "p")
            var done = queued
            done.state = .uploaded
            done.uuid = "blob"
            XCTAssertThrowsError(try phone.index.recordUpload(done, exportedAsHidden: true))
            XCTAssertNotNil(phone.index.databaseError, "The error must stick")
            phone = try TestPhone(phone.directory, key: key, defaults: defaults)
            let row = try XCTUnwrap(phone.index.record(for: "p"))
            XCTAssertNotEqual(row.state, .uploaded, column)
            XCTAssertEqual(row.uuid, "", column)
            XCTAssertFalse(row.hidden, column)
            XCTAssertEqual(canBeTombstoned, [], column)
        }
    }

    /// The repository is still the source of truth when it's replayed.
    func testReplayCanChangeHiddenBothWays() async throws {
        try await startRepository()
        for hidden in [true, false, true] {
            try phone.index.recordScan(seen: [], hidden: hidden ? ["a"] : [], visible: hidden ? [] : ["a"])
            var row = try XCTUnwrap(phone.index.record(for: "a"))
            row.journaled = false
            phone.index.saveKeepingHidden(row)
            try await phone.flush()
            let journals = try await TestPhone.replay(key: key)
            XCTAssertEqual(journals.index.record(for: "a")?.hidden, hidden, "From journals")

            // Back the other way here, so Reload has something to change.
            try phone.index.recordScan(seen: [], hidden: hidden ? [] : ["a"], visible: hidden ? ["a"] : [])
            try await phone.reload()
            XCTAssertEqual(phone.index.record(for: "a")?.hidden, hidden, "From Reload")
            try await phone.checkpoint()
            let checkpoint = try await TestPhone.replay(key: key)
            XCTAssertEqual(checkpoint.index.record(for: "a")?.hidden, hidden, "From a checkpoint")
        }
    }
}

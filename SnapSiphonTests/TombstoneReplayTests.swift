import XCTest
@testable import SnapSiphon

/// Tombstones read back from storage: by Reload and take-over, and (through
/// the saved buckets) by the exported restore script with --all.
@MainActor
final class TombstoneReplayTests: RepositoryTestCase {

    /// A photo deleted before its upload was committed has only a deletion in
    /// the journal. That entry alone has to bring it back as a tombstone.
    func testDeletionBeforeTheFirstCommitIsATombstone() async throws {
        try await startRepository()
        try phone.upload("b")
        phone.index.markDeleted("b", at: Date(timeIntervalSince1970: 1_700_000_000))
        try await phone.flush()
        let replay = try await assertRecovers(
            ["a"], tombstones: ["b"],
            olderScriptsMiss: "they ignore a deletion for a photo with no earlier entry",
            "deleted before its first commit")
        let tombstone = try XCTUnwrap(replay.index.record(for: "b"))
        XCTAssertEqual(tombstone.filename, "b.jpg")
        XCTAssertEqual(tombstone.uuid, try XCTUnwrap(phone.index.record(for: "b")).uuid)
        XCTAssertEqual(replay.index.purgeableRecords(before: Date()).map(\.localIdentifier), ["b"],
                       "it keeps the time it was deleted")
    }

    /// A deleted photo shares a file that's repaired under a new name, as on
    /// storage that won't overwrite. Its deletion is journaled again with the
    /// new name, and only the new file is good.
    func testDeletionFollowsASharedFileToItsNewName() async throws {
        try await startRepository()
        let first = try phone.upload("c")
        try phone.upload("c-twin")
        try await phone.flush()
        phone.index.markDeleted("c-twin", at: Date(timeIntervalSince1970: 1_700_000_000))
        try await phone.flush()

        // The repair of "c", as the engine records it.
        let hash = try XCTUnwrap(first.plaintextHash)
        let moved = Repo.alternateBlobName(saltHex: TestPhone.salt, plaintextHash: hash, attempt: 1)
        let blob = try Age.encrypt(TestPhone.content("c"), to: phone.recipients)
        let movedPath = "/photos/" + phone.client.fullKey(for: Repo.objectKey(uuid: moved, sharded: true))
        FakeBucket.with {
            $0.objects[movedPath] = blob
            $0.objects[self.phone.blobPath("c")] = Data("damaged".utf8)
        }
        var repaired = first
        repaired.uuid = moved
        repaired.byteSize = Int64(blob.count)
        repaired.ciphertextHash = Repo.sha256Hex(blob)
        repaired.journaled = false
        phone.index.upsert(repaired)
        phone.index.repointTwins(from: first.uuid, to: moved, plaintextHash: hash,
                                 ciphertextHash: Repo.sha256Hex(blob), byteSize: Int64(blob.count),
                                 excluding: "c")
        try await phone.flush()

        let replay = try await assertRecovers(
            ["a", "c"], tombstones: ["c-twin"],
            olderScriptsMiss: "they keep a deleted photo's old file name",
            "deleted twin follows its repaired file")
        let tombstone = try XCTUnwrap(replay.index.record(for: "c-twin"))
        XCTAssertEqual(tombstone.uuid, moved)
        XCTAssertEqual(tombstone.byteSize, Int64(blob.count))
        XCTAssertEqual(tombstone.ciphertextHash, Repo.sha256Hex(blob))
    }

    /// Tombstones in a checkpoint keep the time they were deleted through
    /// Reload, so the grace period can end and Clean up can free them.
    func testReloadKeepsWhenEachPhotoWasDeleted() async throws {
        try await startRepository()
        try phone.upload("b")
        try await phone.flush()
        let deleted = Date(timeIntervalSince1970: 1_700_000_000)
        phone.index.markDeleted("b", at: deleted)
        try await phone.flush()
        try await phone.checkpoint()   // the tombstone is now only in the checkpoint

        let other = try newPhone("after reload")
        _ = try await other.reload()
        XCTAssertEqual(other.index.purgeableRecords(before: deleted).map(\.localIdentifier), ["b"])
        XCTAssertEqual(other.index.purgeableRecords(before: deleted.addingTimeInterval(-1)).count, 0)
        XCTAssertNil(other.index.databaseError)
        try await assertRecovers(["a"], tombstones: ["b"], "tombstone in a checkpoint")
    }
}

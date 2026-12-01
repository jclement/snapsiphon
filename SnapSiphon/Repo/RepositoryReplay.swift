import Foundation

/// Rebuilds a repository's state in a scratch index: the newest checkpoint,
/// then its journals, checking the chain throughout. Used by Reload, take-over
/// and Verify match. If anything it needs is missing or unreadable, it throws,
/// and the live index isn't touched.
///
/// It looks for hidden journals only one generation back. If an older version
/// already built on an affected backup, earlier losses aren't found.
struct RepositoryReplay {
    let client: S3Client
    let identity: Age.Identity
    let work: WorkFolders
    /// False while the phone is locked, when decrypted databases can't be read.
    var canUsePlaintext: @MainActor () -> Bool = { true }
    var onJournal: (_ number: Int, _ total: Int) -> Void = { _, _ in }

    struct Result {
        let index: BackupIndex
        let position: ChainPosition
        let journals: Int
        /// Journals from the previous generation that the checkpoint lacked.
        let recovered: Int
    }

    enum Failure: Error, LocalizedError {
        case noCheckpoint
        case newestGenerationUnreadable(Int, reason: String)
        case incompleteHistory(String)

        var errorDescription: String? {
            switch self {
            case .noCheckpoint:
                return "No complete checkpoint was found in this folder."
            case .newestGenerationUnreadable(let generation, let reason):
                return "The newest generation (\(generation)) can't be read: \(reason) Older generations don't include its changes, so nothing was changed. Check that this phone has the right private key."
            case .incompleteHistory(let detail):
                return "Some committed history can't be read, so nothing was changed. \(detail) Don't write to this folder or delete anything in it."
            }
        }
    }

    /// `directory` must be empty and inside `work.plaintext`, as it holds
    /// decrypted databases. The caller removes it once it's done with the
    /// result.
    func run(in directory: URL) async throws -> Result {
        let slots = try await RepositoryChain.listSlots(client: client).sorted()
        guard let newest = slots.last?.gen, slots.contains(where: { $0.seq == 0 }) else {
            throw Failure.noCheckpoint
        }
        guard slots.contains(Repo.Slot(gen: newest, seq: 0)) else {
            throw Failure.newestGenerationUnreadable(newest, reason: "its checkpoint is missing.")
        }
        // Outside the block below: a failed download says nothing about
        // whether the checkpoint can be read.
        let encrypted = work.encrypted.appendingPathComponent("replay-\(UUID().uuidString).age")
        defer { try? FileManager.default.removeItem(at: encrypted) }
        try await client.getObject(
            key: client.fullKey(for: Repo.checkpointKey(gen: newest)), to: encrypted)
        let checkpointHash = try Repo.sha256Hex(fileAt: encrypted)

        let database = directory.appendingPathComponent("checkpoint.sqlite")
        let scratch = try BackupIndex(directory: directory)
        let builtOn: ChainPosition
        do {
            try Age.decryptFile(at: encrypted, to: database, identity: identity)
            guard await canUsePlaintext() else { throw DeviceLock.Locked() }
            builtOn = try BackupIndex.positionEmbedded(inSnapshot: database)
            try scratch.importSnapshot(from: database)
            if let error = scratch.databaseError { throw error }
        } catch let error where error is Age.Error || error is SQLiteDatabase.DBError {
            // It was decrypted and verified, so if the database can't be read
            // while the phone's locked, that's why. The checkpoint and key
            // aren't the problem.
            if DeviceLock.explains(error, protectedDataAvailable: await canUsePlaintext()) {
                throw DeviceLock.Locked()
            }
            throw Failure.newestGenerationUnreadable(newest, reason: error.localizedDescription)
        }

        let missed = missedJournals(slots, generation: newest, builtOn: builtOn)
        let current = slots.filter { $0.gen == newest && $0.seq > 0 }
        let total = missed.count + current.count
        _ = try await replay(missed, from: builtOn.nextSeq, after: builtOn.lastHash,
                             into: scratch, done: 0, total: total)
        let lastHash = try await replay(current, from: 1, after: checkpointHash,
                                        into: scratch, done: missed.count, total: total)
        return Result(index: scratch,
                      position: Repo.Slot(gen: newest, seq: current.count).positionAfter(hash: lastHash),
                      journals: current.count, recovered: missed.count)
    }

    /// Journals committed to the previous generation after this checkpoint was
    /// built. App versions that allowed two writes to be outstanding could let
    /// an old checkpoint land late and hide them.
    ///
    /// A checkpoint's meta table records the position it was built on, so this
    /// is exact. It only applies to ordinary rollovers, which always go up by
    /// one generation. A checkpoint that skips a generation did so to leave
    /// abandoned requests behind (see `ChainPlan`), and it already includes
    /// their changes. First checkpoints record no position. Nothing is missed
    /// if the previous generation has been deleted.
    ///
    /// Replaying before this generation's own journals is safe. These changes
    /// are older, so anything recorded since still wins, and the result is
    /// never less complete than leaving them out.
    private func missedJournals(_ slots: [Repo.Slot], generation: Int,
                                builtOn: ChainPosition) -> [Repo.Slot] {
        guard let previous = builtOn.generation, previous == generation - 1 else { return [] }
        return slots.filter { $0.gen == previous && $0.seq >= builtOn.nextSeq }
    }

    /// Apply consecutive journals, which must start at `first` and chain from
    /// `previousHash`. Returns the hash of the last file.
    private func replay(_ slots: [Repo.Slot], from first: Int, after previousHash: String,
                        into scratch: BackupIndex, done: Int, total: Int) async throws -> String {
        var lastHash = previousHash
        for (offset, slot) in slots.enumerated() {
            guard slot.seq == first + offset else {
                throw Failure.incompleteHistory("Generation \(slot.gen) is missing journal \(first + offset).")
            }
            onJournal(done + offset + 1, total)
            let file = work.encrypted.appendingPathComponent("replay-\(UUID().uuidString).age")
            defer { try? FileManager.default.removeItem(at: file) }
            try await client.getObject(key: client.fullKey(for: slot.key), to: file)
            let data = try Data(contentsOf: file)
            let name = "Journal \(slot.gen)/\(slot.seq)"
            let journal: Repo.Journal
            do {
                journal = try Repo.decodeJournal(data, identity: identity, work: work)
            } catch let error where error is Age.Error || error is DecodingError {
                throw Failure.incompleteHistory("\(name) can't be read: \(error.localizedDescription)")
            }
            guard journal.format == 1, journal.generation == slot.gen, journal.seq == slot.seq else {
                throw Failure.incompleteHistory("\(name) identifies itself as \(journal.generation)/\(journal.seq), format \(journal.format).")
            }
            guard journal.prevHash == lastHash else {
                throw Failure.incompleteHistory("\(name) doesn't follow the file before it.")
            }
            scratch.apply(journal: journal)
            if let error = scratch.databaseError { throw error }
            lastHash = Repo.sha256Hex(data)
        }
        return lastHash
    }
}

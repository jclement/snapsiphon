import CryptoKit
import Foundation

/// Builds journals and checkpoints from the index and writes them through the
/// chain. The engine decides when to write, and this decides what goes in.
/// Settle the head first (`RepositoryChain.settleHead`). It runs on the main
/// actor so that nothing can detach or reset the index while content is built.
@MainActor
struct RepositoryWriter {
    let chain: RepositoryChain
    let recipients: [Age.Recipient]
    var deviceName = "iPhone"
    /// False while the phone is locked. Journals don't need it, but
    /// checkpoints do: they start as an unencrypted snapshot.
    var canUsePlaintext: () -> Bool = { true }

    struct Journal {
        let slot: Repo.Slot
        let entries: [Repo.Entry]
    }

    private static let iso = ISO8601DateFormatter()

    private var index: BackupIndex { chain.index }
    private var destination: String { chain.client.config.destinationID }

    /// Identifies a set of recipients, whatever their order.
    nonisolated static func fingerprint(_ recipients: [String]) -> String {
        Repo.sha256Hex(Data(recipients.sorted().joined(separator: "\n").utf8))
    }

    /// Commit every change not yet journaled, plus the requested purges,
    /// whose rows are removed from the index in the same transaction. Returns nil when
    /// there's nothing to write.
    func writeJournal(purging requested: [AssetRecord] = []) async throws -> Journal? {
        let base = index.chainPosition
        // Anything that has come back since isn't purged after all.
        let purged = try index.purgedRows(requested.map { (id: $0.localIdentifier, uuid: $0.uuid) })
        // Rows being purged are left out, so each has just one entry.
        let purgedIDs = Set(purged.map(\.localIdentifier))
        let changed = index.unjournaledRecords().filter { !purgedIDs.contains($0.localIdentifier) }
        if let error = index.databaseError { throw error }
        if changed.isEmpty && purged.isEmpty { return nil }
        guard let slot = try chain.plan().journal else { throw BackupIndex.ChainError.slotNotAllowed }

        let at = Self.iso.string(from: Date())
        let entries = changed.map { Self.entry(for: $0, at: at) } + purged.map {
            Repo.Entry(op: .purge, uuid: $0.uuid, localIdentifier: $0.localIdentifier, at: at)
        }
        let journal = Repo.Journal(generation: slot.gen, seq: slot.seq, prevHash: base.lastHash,
                                   device: deviceName, instance: chain.instanceID,
                                   createdAt: at, entries: entries)
        let data = try Repo.encodeJournal(journal, recipients: recipients)
        let file = chain.work.encrypted.appendingPathComponent("journal-\(UUID().uuidString).age")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        try await chain.write(fileURL: file, to: slot, base: base,
                              contentMD5: Data(Insecure.MD5.hash(data: data)).base64EncodedString(),
                              journaled: changed, purged: purged)
        return Journal(slot: slot, entries: entries)
    }

    private static func entry(for record: AssetRecord, at: String) -> Repo.Entry {
        Repo.Entry(op: record.state == .deleted ? .delete : .add,
                   uuid: record.uuid,
                   localIdentifier: record.localIdentifier,
                   filename: record.filename.isEmpty ? nil : record.filename,
                   mediaType: record.mediaType.rawValue,
                   size: record.byteSize > 0 ? record.byteSize : nil,
                   plaintextHash: record.plaintextHash,
                   ciphertextHash: record.ciphertextHash,
                   createdAt: record.createdAt.map { iso.string(from: $0) },
                   hidden: record.hidden ? true : nil,
                   at: at)
    }

    /// Start the next generation with an encrypted snapshot of the index.
    func writeCheckpoint() async throws -> Repo.Slot {
        guard canUsePlaintext() else { throw DeviceLock.Locked() }
        try await confirmOlderRows()
        // Read before the snapshot: the checkpoint may only follow this point.
        let base = index.chainPosition
        let slot = try chain.plan().checkpoint
        // Never snapshot while a write is outstanding. This one couldn't be
        // sent yet, and would be out of date by the time it could.
        try index.checkCanWrite(slot, base: base, destination: destination)
        let encryptedTo = Self.fingerprint(recipients.map(\.bech32))
        index.updateRequiredRecipients(encryptedTo)

        let name = UUID().uuidString
        let snapshot = chain.work.plaintext.appendingPathComponent("\(name).ckpt.sqlite")
        let encrypted = chain.work.encrypted.appendingPathComponent("\(name).ckpt.age")
        defer {
            try? FileManager.default.removeItem(at: snapshot)
            try? FileManager.default.removeItem(at: encrypted)
        }
        try index.snapshot(to: snapshot)
        let digests = try AssetProcessor.encryptFile(at: snapshot, to: encrypted,
                                                     recipients: recipients)
        try await chain.write(fileURL: encrypted, to: slot, base: base,
                              contentMD5: digests.ciphertextMD5Base64, recipients: encryptedTo)
        return slot
    }

    /// Look for the files of rows that an older version left being repaired
    /// (see `BackupIndex.unconfirmedRecords`). A checkpoint must neither claim
    /// one that isn't here nor leave out one that is. Clearing a row's flag
    /// can't be undone, and some proxies and servers wrongly return 404 for a
    /// HEAD, so that alone never means missing: a complete listing without the
    /// exact key has to agree. If the two disagree, the file is there. If
    /// storage can't be read, this throws, and the checkpoint waits. Each
    /// answer is saved as it arrives, so a retry carries on from there. Recipient-only phones can do
    /// this too.
    ///
    /// Finding the name is enough to list the photo, not to call it healthy:
    /// it stays queued for repair. Names normally come from the contents, so
    /// an old leftover file is the right one. The exception is 0.2.6 reusing a
    /// photo's name after its contents changed. There, the recorded hash may
    /// not match, and the restore script then reports an error.
    private func confirmOlderRows() async throws {
        let rows = try index.unconfirmedRecords()
        guard !rows.isEmpty else { return }
        let base = index.chainPosition
        let sharded = index.metaValue("repo.layout") == Repo.shardedLayout
        for (name, sharing) in Dictionary(grouping: rows, by: \.uuid) {
            let key = chain.client.fullKey(for: Repo.objectKey(uuid: name, sharded: sharded))
            var isStored = try await S3Client.withRetries {
                try await chain.client.headObject(key: key) != nil
            }
            if !isStored {
                isStored = try await S3Client.withRetries {
                    try await chain.client.isListed(key: key)
                }
            }
            for row in sharing { try index.confirm(row, isStored: isStored, at: base) }
        }
    }

    /// Write the checkpoint that has to come before any more journals, if
    /// there is one (see `BackupIndex.needsCheckpoint`).
    func writeCheckpointIfNeeded() async throws -> Repo.Slot? {
        guard try index.needsCheckpoint(for: destination) else { return nil }
        return try await writeCheckpoint()
    }
}

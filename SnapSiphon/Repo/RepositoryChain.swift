import Foundation

/// This device's cached place in the bucket's metadata chain.
struct ChainPosition: Codable, Equatable {
    /// nil when this install isn't attached to a repository.
    var generation: Int?
    var nextSeq = 1
    /// sha256 of the newest metadata file's ciphertext.
    var lastHash = ""

    static let unattached = ChainPosition()

    /// The newest file this device knows is in the chain.
    var head: Repo.Slot? { generation.map { Repo.Slot(gen: $0, seq: nextSeq - 1) } }
}

/// Which slots may be written next. This is what keeps committed changes
/// visible to recovery. Restore scripts exported by 0.2 or later start from
/// the newest generation, as Reload does, and a request we gave up on can
/// still land much later. So this install never sends two different contents
/// to one slot, or commits anything below a slot it may still fill. For
/// requests from other installs, it only has `TakeOverMargin`.
///
/// Normally a write is settled by re-sending its exact bytes. If that can't
/// happen (a reset, reload, change of destination or damaged saved bytes), the
/// attempt is abandoned, and the next write must be a checkpoint in a later
/// generation than anything attempted. Wherever the old request lands, it's
/// then in a generation recovery never reads.
struct ChainPlan: Equatable {
    let checkpoint: Repo.Slot
    /// nil when an attempt was abandoned, so a new generation must come first.
    let journal: Repo.Slot?

    init(position: ChainPosition, highestAttempt: Repo.Slot?) {
        guard let head = position.head else {
            checkpoint = Repo.Slot(gen: (highestAttempt?.gen ?? 0) + 1, seq: 0)
            journal = nil
            return
        }
        if let highestAttempt, highestAttempt > head {
            // Always skips a generation. Ordinary rollovers never do, which is
            // how recovery tells leftover requests from committed journals
            // (see RepositoryReplay).
            checkpoint = Repo.Slot(gen: max(highestAttempt.gen, head.gen + 1) + 1, seq: 0)
            journal = nil
        } else {
            checkpoint = Repo.Slot(gen: head.gen + 1, seq: 0)
            journal = Repo.Slot(gen: head.gen, seq: head.seq + 1)
        }
    }

    func allows(_ slot: Repo.Slot) -> Bool { slot == checkpoint || slot == journal }
}

/// How far ahead a previous install may have tried to write. After a reload
/// or take-over, the first write goes past this, so an old request that lands
/// late is below it and can't hide newer changes.
///
/// A fixed margin isn't enough. An install that reloads takes the same jump,
/// so its requests end up just as far ahead as the next install's. The clock
/// usually puts each reload or take-over above earlier ones, without them
/// having to share anything.
///
/// **This is a very large margin, not a guarantee.** It doesn't cover:
/// - wrong clocks
/// - two reloads or take-overs closer together, in minutes, than the number
///   of checkpoints abandoned between them
/// - repositories where `newest + generations` is above the clock value,
///   where only the fixed margin is left
enum TakeOverMargin {
    static let generations = 1_000
    /// Whole minutes are counted from 2026-01-01 00:00 UTC. Never change this.
    static let clockStart = Date(timeIntervalSince1970: 1_767_225_600)
    /// About 95 years. A clock outside this range is wrong, so it's ignored.
    private static let maximumMinutes = 50_000_000.0

    static func highestPossibleAttempt(newest: Int, now: Date) -> Int {
        let fixed = newest.addingReportingOverflow(generations)
        let fallback = fixed.overflow ? newest : fixed.partialValue
        let minutes = (now.timeIntervalSince(clockStart) / 60).rounded(.down)
        // Compared as a Double first, as converting an extreme one would trap.
        guard (0...maximumMinutes).contains(minutes) else { return fallback }
        return max(fallback, Int(minutes))
    }
}

/// A row removed once the journal purging it is committed. `deletedAt`
/// identifies the deletion, because a photo that comes back and is deleted
/// again can have the same blob name.
struct PurgedRow: Codable, Equatable {
    var localIdentifier: String
    var uuid: String
    var deletedAt: Double
}

/// The one metadata write that may be outstanding, saved with its exact bytes
/// (see `Outbox`) before any are sent. Until it's settled, nothing else may be
/// written to the chain.
struct WriteIntent: Codable, Equatable {
    var slot: Repo.Slot
    var ciphertextHash: String
    var contentMD5: String
    /// Which bucket and folder the write is for (`S3Config.destinationID`).
    var destination: String
    /// The chain position the content was built on.
    var base: ChainPosition
    /// Who a checkpoint was encrypted to, to tell whether a changed recipient
    /// list still needs a new one.
    var recipients: String?
    /// The rows this journal purges. Saved so they're removed however the
    /// write is settled. nil in records from before this was added, where
    /// tombstones stay until the next cleanup.
    var purged: [PurgedRow]?
}

/// Reads and extends the metadata chain on behalf of its single writer. Holds
/// every rule about whether the bucket's head is ours, away from the UI-bound
/// engine so those rules can be tested against a fake bucket.
struct RepositoryChain {
    let client: S3Client
    let index: BackupIndex
    let work: WorkFolders
    /// Lets a journal from an app version that didn't save intents still be
    /// recognised. nil on a recipient-only phone.
    let identity: Age.Identity?
    let instanceID: String
    var defaults: UserDefaults = .standard
    var onEvent: (Event) -> Void = { _ in }

    enum Event: Equatable {
        case conditionalWritesUnsupported
        /// An unsettled write's saved bytes are missing or damaged, so it
        /// can't be re-sent. A new generation will be started past it.
        case savedWriteLost(Repo.Slot)
    }

    enum Head: Equatable {
        /// Not attached, and the folder holds no repository.
        case empty
        /// Not attached, but the folder already holds a repository.
        case unattached([Repo.Slot])
        case current
        /// An interrupted write of ours is now confirmed, and the position
        /// includes it. It had either landed already or was re-sent.
        case settled(Repo.Slot)
        case conflict(Conflict)
    }

    /// Evidence of another writer or lost history. Always blocks backups.
    enum Conflict: Error, LocalizedError, Equatable {
        case movedOn(newest: Int, generation: Int)
        case historyBehind(generation: Int, found: Int, expected: Int)
        case headReplaced(generation: Int, seq: Int)
        case otherWriter(generation: Int, found: Int, expected: Int)
        case slotTaken
        case overwrittenAfterWrite

        var errorDescription: String? {
            switch self {
            case .movedOn(let newest, let generation):
                return "The repository has moved on to generation \(newest) while this device is still at \(generation). Another install may have taken it over, or an old upload may have arrived late. Backup is blocked. If no other device uses this folder, use Settings → Reload index from repository (this needs the private key). It also looks for changes that a late upload hid, but only one generation back, so it may not find everything if an older version already built on an affected backup. If it can't read something it needs, it stops without changing anything. After reloading, run a backup before relying on a restore script. Otherwise, give this device its own folder."
            case .historyBehind(let generation, let found, let expected):
                return "Repository history is behind this device: generation \(generation) ends at \(found), but journal \(expected) was expected. History may have been deleted or rolled back. Backup is blocked; do not write to this folder until it is inspected or restored."
            case .headReplaced(let generation, let seq):
                return "Repository head \(generation)/\(seq) was replaced or written by another device. Same-folder multi-device backup is not supported. Backup is blocked; use a separate folder or explicitly take over after retiring the other writer."
            case .otherWriter(let generation, let found, let expected):
                return "Another device appears to be writing to this repository (found journal \(found) in generation \(generation), expected to write \(expected)). Two writers in one folder WILL corrupt both backups — each device needs its own folder. Change the folder in Storage settings, or use 'Take over repository' if the other device is retired."
            case .slotTaken:
                return "A different writer already created repository metadata at this position. Same-folder multi-device backup is not supported; backup is blocked."
            case .overwrittenAfterWrite:
                return "The repository metadata just written was replaced by another writer. Same-folder multi-device backup is not supported; backup is blocked."
            }
        }
    }

    private var destination: String { client.config.destinationID }

    /// What may be written next.
    func plan() throws -> ChainPlan { try index.chainPlan(for: destination) }

    /// Every metadata file in the bucket, by position.
    static func listSlots(client: S3Client) async throws -> [Repo.Slot] {
        var slots: [Repo.Slot] = []
        let prefix = client.fullKey(for: "")
        var pages = client.listing(subPrefix: "checkpoints/")
        while let page = try await pages.next() {
            for object in page.objects {
                // The listing only has keys under this prefix.
                let relative = String(object.key.dropFirst(prefix.count))
                if let parsed = Repo.parseMetadataKey(relative) {
                    slots.append(Repo.Slot(gen: parsed.gen, seq: parsed.seq))
                }
            }
        }
        return slots
    }

    // MARK: Checking the head

    /// Compare the bucket's head with our position, and settle any outstanding
    /// write: adopt it if it's there, otherwise re-send the same bytes. Being
    /// absent never settles a write, because its request may still be on the
    /// way. Throws when storage can't be read or the write can't be settled
    /// yet, and nothing else may be written until it is.
    func settleHead() async throws -> Head {
        let position = index.chainPosition
        let pending = try currentWrite(at: position)
        index.outbox.removeAll(except: pending?.ciphertextHash)

        let remote = try await Self.listSlots(client: client)
        let newer = try await withoutAbandonedWrites(
            remote.filter { slot in position.head.map { slot > $0 } ?? true })
        var landed: Landed?
        if newer.count == 1 {
            landed = try await ownWrite(at: newer[0], position: position, pending: pending)
        }

        if let head = position.head {
            guard newer.isEmpty || landed != nil else {
                return .conflict(foreignAdvance(newer, head: head))
            }
            // Recognising a file never excuses the one it builds on from this check.
            if let conflict = try await checkKnownHead(head, remote: remote, lastHash: position.lastHash) {
                return .conflict(conflict)
            }
        } else if !newer.isEmpty && landed == nil {
            return .unattached(newer)
        }

        if let landed {
            // Rows stay queued: they may have changed since this was written.
            // Journaling a change twice is harmless.
            try index.advanceChain(from: position,
                                   to: landed.slot.positionAfter(hash: landed.ciphertextHash),
                                   consuming: landed.intent, purged: landed.purged)
            index.outbox.removeAll()
            return .settled(landed.slot)
        }
        if let pending, let slot = try await resend(pending) { return .settled(slot) }
        return position.head == nil ? .empty : .current
    }

    /// The outstanding write, unless something has since moved past it (an
    /// older app version ignores it, for example). That makes it abandoned.
    private func currentWrite(at position: ChainPosition) throws -> WriteIntent? {
        guard let pending = try index.pendingWrite() else { return nil }
        if pending.base == position && pending.destination == destination { return pending }
        try index.abandonWrite(pending)
        return nil
    }

    /// Returns nil if the saved bytes are gone, which abandons the write. Its
    /// slot and hash are still remembered, in case it lands later.
    private func resend(_ pending: WriteIntent) async throws -> Repo.Slot? {
        guard let file = try index.outbox.file(for: pending.ciphertextHash) else {
            try index.abandonWrite(pending)
            onEvent(.savedWriteLost(pending.slot))
            return nil
        }
        try await send(pending, file: file)
        return pending.slot
    }

    /// Abandoned writes of ours can land above our head until the checkpoint
    /// that goes past them is written. Only exact matches are ignored.
    private func withoutAbandonedWrites(_ slots: [Repo.Slot]) async throws -> [Repo.Slot] {
        let abandoned = try index.abandonedWrites().filter { $0.destination == destination }
        var others: [Repo.Slot] = []
        for slot in slots {
            let hashes = abandoned.filter { $0.slot == slot }.map(\.ciphertextHash)
            if !hashes.isEmpty, hashes.contains(try await remoteHash(slot)) { continue }
            others.append(slot)
        }
        return others
    }

    private func foreignAdvance(_ newer: [Repo.Slot], head: Repo.Slot) -> Conflict {
        let newest = newer.max() ?? head
        return newest.gen > head.gen
            ? .movedOn(newest: newest.gen, generation: head.gen)
            : .otherWriter(generation: head.gen, found: newest.seq, expected: head.seq + 1)
    }

    /// Single-writer guard: the file we last committed must still be there,
    /// byte for byte. Done on every provider, because one that silently
    /// ignores If-None-Match looks exactly like one that honours it. One
    /// small GET per flush is the price of not guessing.
    private func checkKnownHead(_ head: Repo.Slot, remote: [Repo.Slot],
                                lastHash: String) async throws -> Conflict? {
        let found = remote.filter { $0.gen == head.gen && $0 <= head }.map(\.seq).max() ?? -1
        guard found == head.seq else {
            return .historyBehind(generation: head.gen, found: found, expected: head.seq)
        }
        guard !lastHash.isEmpty, try await remoteHash(head) == lastHash else {
            return .headReplaced(generation: head.gen, seq: head.seq)
        }
        return nil
    }

    // MARK: Recognising our own write

    private struct Landed {
        let slot: Repo.Slot
        let ciphertextHash: String
        let intent: WriteIntent?
        let purged: [PurgedRow]
    }

    /// Proof that the file at `slot` is ours. With a write outstanding, only
    /// its exact bytes count. Otherwise it must be the next journal, carry our
    /// instance ID and be one this phone can decrypt. If an attempt was
    /// abandoned, the second test is off: after a reload, this index may lack
    /// that journal's rows, so it has to be reloaded rather than skipped.
    private func ownWrite(at slot: Repo.Slot, position: ChainPosition,
                          pending: WriteIntent?) async throws -> Landed? {
        if let pending {
            guard slot == pending.slot,
                  try await remoteHash(slot) == pending.ciphertextHash else { return nil }
            return Landed(slot: slot, ciphertextHash: pending.ciphertextHash, intent: pending,
                          purged: pending.purged ?? [])
        }
        guard try slot == plan().journal, let identity else { return nil }
        let file = try await download(client.fullKey(for: slot.key))
        defer { try? FileManager.default.removeItem(at: file) }
        let journal: Repo.Journal
        do {
            journal = try Repo.decodeJournal(Data(contentsOf: file), identity: identity, work: work)
        } catch let error where error is Age.Error || error is DecodingError {
            return nil
        }
        // Any other error, such as a locked phone, proves nothing about whose
        // journal it is, so it's thrown above and never becomes a conflict.
        guard journal.instance == instanceID else { return nil }
        // There's no saved list here, so use the journal's own. Anything
        // deleted after it was written is a different deletion.
        let written = ISO8601DateFormatter().date(from: journal.createdAt) ?? .distantPast
        let purged = try index.purgedRows(
            journal.entries.filter { $0.op == .purge }.compactMap { entry in
                entry.localIdentifier.map { (id: $0, uuid: entry.uuid) }
            }, deletedBy: written)
        return Landed(slot: slot, ciphertextHash: try Repo.sha256Hex(fileAt: file), intent: nil,
                      purged: purged)
    }

    // MARK: Writing

    /// Write one metadata file and move the position past it. If this fails
    /// after the first byte is sent, the write stays outstanding and
    /// `settleHead` finishes it.
    ///
    /// - Parameters:
    ///   - base: the position read before the content was built.
    ///   - recipients: who a checkpoint is encrypted to.
    ///   - journaled: the rows this file contains, marked committed with it.
    ///   - purged: the rows whose purge it contains, removed when it's
    ///     settled. That way no later checkpoint can still include them.
    func write(fileURL: URL, to slot: Repo.Slot, base: ChainPosition, contentMD5: String,
               recipients: String? = nil, journaled: [AssetRecord] = [],
               purged: [PurgedRow] = []) async throws {
        // Before anything in the outbox is touched, as it may hold another write.
        try index.checkCanWrite(slot, base: base, destination: destination)
        let hash = try Repo.sha256Hex(fileAt: fileURL)
        let intent = WriteIntent(slot: slot, ciphertextHash: hash, contentMD5: contentMD5,
                                 destination: destination, base: base, recipients: recipients,
                                 purged: purged)
        // The bytes first, then the intent, and only then the network.
        try index.outbox.save(fileURL, hash: hash)
        try index.beginWrite(intent)
        guard let saved = try index.outbox.file(for: hash) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await send(intent, file: saved, journaled: journaled)
    }

    private func send(_ intent: WriteIntent, file: URL,
                      journaled: [AssetRecord] = []) async throws {
        try await put(intent, file: file)
        try index.advanceChain(from: intent.base,
                               to: intent.slot.positionAfter(hash: intent.ciphertextHash),
                               consuming: intent, journaled: journaled,
                               purged: intent.purged ?? [])
        index.outbox.removeAll()
    }

    /// PUT the file, with If-None-Match where the provider supports it, which
    /// makes the LIST→PUT ownership race atomic. The object is always read
    /// back too: a provider can silently ignore the header, so the conditional
    /// write is only ever an extra, never what the guarantee rests on.
    private func put(_ intent: WriteIntent, file: URL) async throws {
        let key = client.fullKey(for: intent.slot.key)
        let unsupportedKey = "SnapSiphon.noConditionalPut.\(client.config.endpoint)"
        let conditional = !defaults.bool(forKey: unsupportedKey)
        do {
            try await create(file, key: key, contentMD5: intent.contentMD5, conditional: conditional)
        } catch S3Error.http(let code, let body)
                    where conditional && Self.rejectsConditionalPut(code: code, body: body) {
            // Remembered per endpoint, so this costs one failed request, ever.
            defaults.set(true, forKey: unsupportedKey)
            onEvent(.conditionalWritesUnsupported)
            try await create(file, key: key, contentMD5: intent.contentMD5, conditional: false)
        }
        guard try await remoteHash(intent.slot) == intent.ciphertextHash else {
            throw Conflict.overwrittenAfterWrite
        }
    }

    private func create(_ file: URL, key: String, contentMD5: String, conditional: Bool) async throws {
        do {
            try await client.createObject(fileURL: file, key: key,
                                          contentType: "application/age", contentMD5: contentMD5,
                                          ifNoneMatch: conditional, tempDir: work.encrypted)
        } catch S3Error.occupied {
            throw Conflict.slotTaken
        }
    }

    /// Whether a failure means "this provider doesn't do If-None-Match". Any
    /// 501 qualifies (B2); a 400 only when the body blames the header or the
    /// capability, so an unrelated bad request still surfaces.
    private static func rejectsConditionalPut(code: Int, body: String) -> Bool {
        if code == 501 { return true }
        guard code == 400 else { return false }
        let body = body.lowercased()
        return body.contains("if-none-match") || body.contains("notimplemented")
            || body.contains("invalidargument")
    }

    private func remoteHash(_ slot: Repo.Slot) async throws -> String {
        let file = try await download(client.fullKey(for: slot.key))
        defer { try? FileManager.default.removeItem(at: file) }
        return try Repo.sha256Hex(fileAt: file)
    }

    /// The caller removes the returned file.
    private func download(_ key: String) async throws -> URL {
        let file = work.encrypted.appendingPathComponent("chain-\(UUID().uuidString).age")
        try await client.getObject(key: key, to: file)
        return file
    }
}

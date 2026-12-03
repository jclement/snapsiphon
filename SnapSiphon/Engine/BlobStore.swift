import Foundation

/// Serialises work on identical content. Two lanes holding the same bytes
/// would otherwise both see "absent" on HEAD and both PUT one address, and
/// append-only storage refuses the second.
actor BlobGate {
    private var busy = Set<String>()
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ key: String) async {
        if busy.insert(key).inserted { return }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
    }

    func release(_ key: String) {
        guard var queue = waiters[key], !queue.isEmpty else {
            busy.remove(key)
            return
        }
        let next = queue.removeFirst()
        waiters[key] = queue.isEmpty ? nil : queue
        next.resume()   // ownership passes straight to the next waiter
    }
}

/// Puts one exported file into the bucket without ever depending on being
/// able to overwrite. A refused write is settled by looking at what the
/// bucket holds, because providers disagree about the status code and a
/// refusal often means our own earlier attempt landed.
struct BlobStore {
    let client: S3Client
    let recipients: [Age.Recipient]
    /// Lets an existing blob be proven good by decrypting it. nil on a phone
    /// that only holds public recipients.
    let identity: Age.Identity?
    let work: WorkFolders
    let saltHex: String
    let shardedLayout: Bool
    /// Name the index already uses for this plaintext hash, if any. Keeps new
    /// duplicates away from a primary address that had to be abandoned.
    var knownName: (String) -> String? = { _ in nil }
    /// What the index says about a photo now (see `Current`), or nil to go by
    /// the record and flag passed in.
    var current: (String) -> Current? = { _ in nil }
    /// Called with a file this upload read back or wrote, before another
    /// upload of the same content can start (see `BackupIndex.settleRepairs`).
    var onChecked: (_ localIdentifier: String, _ stored: Stored) -> Void = { _, _ in }
    /// Saves, durably, the ciphertext hash of a file about to be sent under
    /// an alternate name, and reads those back (see
    /// `BackupIndex.rememberSentBlob`). If saving fails, nothing is sent.
    var rememberSent: (_ key: String, _ plaintextHash: String, _ ciphertextHash: String) throws -> Void = { _, _, _ in }
    var sentHashes: (_ key: String, _ plaintextHash: String) -> Set<String> = { _, _ in [] }
    let gate = BlobGate()

    /// Read once the upload holds the gate for its content. Another upload of
    /// the same content may have just checked or stored a good copy while
    /// this one waited, and moved this photo to it. Going by what this upload
    /// was started with would then store yet another copy.
    struct Current {
        var uuid: String
        var plaintextHash: String?
        var ciphertextHash: String?
        /// The stored file must be checked before it's trusted.
        var needsRepair: Bool
    }

    /// Bounds how many unusable addresses are stepped over for one file.
    static let maximumAlternates = 8

    struct Stored {
        var uuid: String
        var encryptedBytes: Int64
        var plaintextHash: String
        /// nil when an existing blob was accepted without reading it.
        var ciphertextHash: String?
        /// For one accepted without reading it, the hash the index already
        /// had for the file under this name, if any.
        var recordedCiphertextHash: String? = nil
        var alreadyPresent: Bool
        /// The address given up on when the blob had to go under another
        /// name; rows sharing that content must follow it.
        var replacedUUID: String?
    }

    enum Failure: Error, LocalizedError {
        case noUsableAddress

        var errorDescription: String? {
            "Every storage address for this file holds an object that can't be verified or replaced. Nothing was overwritten."
        }
    }

    /// - Parameter forceUpload: Verify flagged this blob, so its mere presence
    ///   proves nothing: check its content, and replace it only if it's bad.
    func store(plaintextURL: URL, record: AssetRecord, forceUpload: Bool,
               bytesPerSecond: Double = 0,
               onPhase: ((AssetProcessor.Phase) -> Void)? = nil,
               onRetry: ((Int, Swift.Error) -> Void)? = nil,
               progress: @escaping (Double) -> Void = { _ in }) async throws -> Stored {
        let plainHash = try Repo.sha256Hex(fileAt: plaintextURL)
        await gate.acquire(plainHash)
        do {
            try Task.checkCancellation()
            let stored = try await storeExclusively(
                plaintextURL: plaintextURL, plainHash: plainHash, record: record,
                forceUpload: forceUpload, bytesPerSecond: bytesPerSecond,
                onPhase: onPhase, onRetry: onRetry, progress: progress)
            if stored.ciphertextHash != nil { onChecked(record.localIdentifier, stored) }
            await gate.release(plainHash)
            return stored
        } catch {
            await gate.release(plainHash)
            throw error
        }
    }

    private func storeExclusively(plaintextURL: URL, plainHash: String, record: AssetRecord,
                                  forceUpload: Bool, bytesPerSecond: Double,
                                  onPhase: ((AssetProcessor.Phase) -> Void)?,
                                  onRetry: ((Int, Swift.Error) -> Void)?,
                                  progress: @escaping (Double) -> Void) async throws -> Stored {
        var record = record
        var forceUpload = forceUpload
        if let now = current(record.localIdentifier) {
            record.uuid = now.uuid
            record.plaintextHash = now.plaintextHash
            record.ciphertextHash = now.ciphertextHash
            forceUpload = now.needsRepair
        }
        let primary = primaryName(for: record, plainHash: plainHash)
        let encryptedURL = work.encrypted.appendingPathComponent("\(UUID().uuidString).age")
        defer { try? FileManager.default.removeItem(at: encryptedURL) }
        var digests: AssetProcessor.EncryptDigests?
        // Once set, no name may use multipart. It's kept for every name, as an
        // alternate has no record of its own to stop it.
        var unsettled: Error?

        for attempt in 0...Self.maximumAlternates {
            let isPrimary = attempt == 0
            let name = isPrimary ? primary
                : Repo.alternateBlobName(saltHex: saltHex, plaintextHash: plainHash, attempt: attempt)
            if !isPrimary && name == primary { continue }
            let key = client.fullKey(for: Repo.objectKey(uuid: name, sharded: shardedLayout))

            // Our own ciphertext at the key means this upload did write it,
            // and rows sharing the blob need its new hash.
            func adopted(_ blob: ProvenBlob, uploadedHash: String? = nil) -> Stored {
                Stored(uuid: name, encryptedBytes: blob.size, plaintextHash: plainHash,
                       ciphertextHash: blob.ciphertextHash,
                       alreadyPresent: blob.ciphertextHash != uploadedHash,
                       replacedUUID: isPrimary ? nil : primary)
            }

            // Before looking, so an upload that was paused or interrupted can't
            // land after we've decided the file isn't there.
            unsettled = try await client.settleEarlierUploads(to: key, unsettled: unsettled)
            let remote = try await S3Client.withRetries(onRetry: onRetry) {
                try await client.headObject(key: key)
            }
            if let remote, isPrimary && !forceUpload {
                // A provider that omits Content-Length leaves the size
                // unknown, recorded as 0.
                return Stored(uuid: name, encryptedBytes: remote.size ?? 0,
                              plaintextHash: plainHash, ciphertextHash: nil,
                              recordedCiphertextHash: name == record.uuid ? record.ciphertextHash : nil,
                              alreadyPresent: true, replacedUUID: nil)
            }
            // The encrypted file is always larger. If this one is already too
            // big, don't download or encrypt anything on every try.
            try client.requireSinglePut(of: plaintextURL, after: unsettled)
            if remote != nil {
                // Our own earlier copy, sent before an interruption, can be
                // known by its hash.
                if let blob = try await provenBlob(key: key, plainHash: plainHash,
                                                   knownHashes: sentHashes(key, plainHash),
                                                   onRetry: onRetry) {
                    return adopted(blob)
                }
                // Only the flagged blob itself may be overwritten in place.
                if !isPrimary { continue }
            }

            let sealed: AssetProcessor.EncryptDigests
            if let digests {
                sealed = digests
            } else {
                onPhase?(.encrypting)
                sealed = try AssetProcessor.encryptFile(at: plaintextURL, to: encryptedURL,
                                                        recipients: recipients)
                digests = sealed
            }
            // The check that counts, on the size that's sent. It's outside the
            // `do` below, so it can't look like a refused upload.
            try client.requireSinglePut(of: encryptedURL, after: unsettled)
            if !isPrimary {
                try rememberSent(key, plainHash, sealed.ciphertextSHA256)
            }

            onPhase?(.uploading)
            do {
                // The encrypted file stays on disk, so a retry costs no
                // re-export or re-encrypt.
                try await client.uploadObject(fileURL: encryptedURL, key: key,
                                              contentType: "application/age",
                                              contentMD5: sealed.ciphertextMD5Base64,
                                              bytesPerSecond: bytesPerSecond,
                                              onRetry: onRetry, progress: progress)
            } catch {
                guard let blob = try await blobStored(despite: error, key: key, plainHash: plainHash,
                                                      uploadedHash: sealed.ciphertextSHA256,
                                                      onRetry: onRetry) else { continue }
                return adopted(blob, uploadedHash: sealed.ciphertextSHA256)
            }
            let size = try FileManager.default
                .attributesOfItem(atPath: encryptedURL.path)[.size] as? Int64
            return Stored(uuid: name, encryptedBytes: size ?? 0, plaintextHash: plainHash,
                          ciphertextHash: sealed.ciphertextSHA256, alreadyPresent: false,
                          replacedUUID: isPrimary ? nil : primary)
        }
        throw Failure.noUsableAddress
    }

    /// A row keeps its name only while its content is unchanged. Reusing the
    /// name for different bytes would need an overwrite, and would break every
    /// other row that shares the old blob.
    private func primaryName(for record: AssetRecord, plainHash: String) -> String {
        if !record.uuid.isEmpty,
           record.plaintextHash == nil || record.plaintextHash == plainHash {
            return record.uuid
        }
        return knownName(plainHash) ?? Repo.blobName(saltHex: saltHex, plaintextHash: plainHash)
    }

    /// Settle a failed upload by looking at the key, when the failure could
    /// mean our bytes are stored or another object holds the address. Returns
    /// the proven blob, or nil when the address is taken by something
    /// unusable. Otherwise throws the original failure: with nothing at the
    /// key, that's a real permission, quota or network problem.
    private func blobStored(despite failure: Error, key: String, plainHash: String,
                            uploadedHash: String,
                            onRetry: ((Int, Swift.Error) -> Void)?) async throws -> ProvenBlob? {
        let unconfirmed = failure as? UnconfirmedUpload
        let refusedUpload = failure as? RefusedUpload
        let cause = unconfirmed?.cause ?? refusedUpload?.cause ?? failure
        let refused = refusedUpload != nil || S3Client.mayMeanOccupied(cause)
        guard refused || unconfirmed != nil else { throw cause }
        if Task.isCancelled {
            // Return straight away so pausing is quick. Nothing is recorded as
            // stored, so the next run starts by looking at the key.
            if let unconfirmed { client.abandonUpload(unconfirmed.upload) }
            throw cause
        }

        let head: S3Client.ObjectHead?
        do {
            head = try await S3Client.withRetries(onRetry: onRetry) {
                try await client.headObject(key: key)
            }
        } catch {
            throw cause   // couldn't look; the upload stays on record for the next run
        }
        if let unconfirmed { client.abandonUpload(unconfirmed.upload) }
        guard head != nil else { throw cause }
        if let blob = try await provenBlob(key: key, plainHash: plainHash,
                                           knownHashes: [uploadedHash], onRetry: onRetry) {
            return blob
        }
        // Only a refusal says the address is taken. After any other failure,
        // replacing the object here may still work next time.
        guard refused else { throw cause }
        return nil
    }

    private struct ProvenBlob {
        let ciphertextHash: String
        let size: Int64
    }

    /// Download the object and prove it holds this file: either it is exactly
    /// the ciphertext just sent, or it decrypts to the same plaintext. Returns
    /// nil when neither can be shown. Network and disk errors throw, so they
    /// can never be mistaken for a corrupt blob.
    private func provenBlob(key: String, plainHash: String, knownHashes: Set<String>,
                            onRetry: ((Int, Swift.Error) -> Void)?) async throws -> ProvenBlob? {
        if knownHashes.isEmpty && identity == nil { return nil }
        let token = UUID().uuidString
        let blobURL = work.encrypted.appendingPathComponent("\(token).check.age")
        let plainURL = work.plaintext.appendingPathComponent("\(token).check.orig")
        defer {
            try? FileManager.default.removeItem(at: blobURL)
            try? FileManager.default.removeItem(at: plainURL)
        }
        try await S3Client.withRetries(onRetry: onRetry) {
            try await client.getObject(key: key, to: blobURL)
        }
        let size = try FileManager.default
            .attributesOfItem(atPath: blobURL.path)[.size] as? Int64
        let blob = ProvenBlob(ciphertextHash: try Repo.sha256Hex(fileAt: blobURL), size: size ?? 0)
        if knownHashes.contains(blob.ciphertextHash) { return blob }

        guard let identity else { return nil }
        do {
            try Age.decryptFile(at: blobURL, to: plainURL, identity: identity)
        } catch is Age.Error {
            return nil
        }
        return try Repo.sha256Hex(fileAt: plainURL) == plainHash ? blob : nil
    }
}

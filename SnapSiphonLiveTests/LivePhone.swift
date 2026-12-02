import XCTest
@testable import SnapSiphon

/// One install of the app writing to nanos3 through the proxy: a real index,
/// real encrypted blobs through BlobStore, and journals and checkpoints
/// through RepositoryChain and RepositoryWriter, as the engine uses them.
/// Photos come from files instead of PhotoKit (see LiveEngineTests for the
/// whole engine).
@MainActor
final class LivePhone {
    let index: BackupIndex
    let client: S3Client
    let identity: Age.Identity
    let work: WorkFolders
    let salt: String
    var instanceID: String
    let defaults: UserDefaults
    private let directory: URL

    /// `makeClient` gets this phone's index, which records its multipart uploads.
    init(_ directory: URL, makeClient: (BackupIndex) -> S3Client, identity: Age.Identity, salt: String,
         instanceID: String, defaults: UserDefaults) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        self.identity = identity
        self.salt = salt
        self.instanceID = instanceID
        self.defaults = defaults
        work = WorkFolders(emptying: directory.appendingPathComponent("work", isDirectory: true))
        index = try BackupIndex(directory: directory)
        client = makeClient(index)
        if index.metaValue("repo.salt") == nil {
            index.setMeta("repo.salt", salt)
            index.setMeta("repo.layout", Repo.shardedLayout)
        }
    }

    var chain: RepositoryChain {
        RepositoryChain(client: client, index: index, work: work, identity: identity,
                        instanceID: instanceID, defaults: defaults)
    }

    var writer: RepositoryWriter { RepositoryWriter(chain: chain, recipients: [identity.recipient]) }

    var blobs: BlobStore {
        BlobStore(client: client, recipients: [identity.recipient], identity: identity, work: work,
                  saltHex: salt, shardedLayout: true,
                  knownName: { [index] in index.blobName(forPlaintextHash: $0) })
    }

    /// Starts the repository in an empty folder.
    func start() async throws {
        let head = try await chain.settleHead()
        XCTAssertEqual(head, .empty)
        _ = try await writer.writeCheckpoint()
    }

    /// Backs up one "photo", as the engine's processOne does: queued, sent
    /// through BlobStore, then recorded. `flagged` is a file Verify queued.
    @discardableResult
    func backUp(_ file: URL, id: String, filename: String, media: AssetRecord.MediaType = .photo,
                flagged: Bool = false) async throws -> BlobStore.Stored {
        var record = index.record(for: id) ?? AssetRecord(
            localIdentifier: id, uuid: "", state: .pending, mediaType: media, filename: filename,
            byteSize: 0, createdAt: Date(), uploadedAt: nil, lastError: nil, plaintextHash: nil)
        if index.record(for: id) == nil { index.upsert(record) }
        let stored = try await blobs.store(plaintextURL: file, record: record, forceUpload: flagged)
        // As AssetProcessor reports it.
        let cipherHash = stored.ciphertextHash ?? record.ciphertextHash ?? ""
        record.state = .uploaded
        record.uuid = stored.uuid
        record.filename = filename
        record.byteSize = stored.encryptedBytes
        record.uploadedAt = Date()
        record.lastError = nil
        record.plaintextHash = stored.plaintextHash
        record.ciphertextHash = cipherHash.isEmpty ? nil : cipherHash
        record.journaled = false
        try index.recordUpload(record, exportedAsHidden: false)
        if let old = stored.replacedUUID {
            index.repointTwins(from: old, to: stored.uuid, plaintextHash: stored.plaintextHash,
                               ciphertextHash: cipherHash, byteSize: stored.encryptedBytes,
                               excluding: id)
        }
        if !stored.alreadyPresent {
            index.updateTwinHashes(uuid: stored.uuid, plaintextHash: stored.plaintextHash,
                                   ciphertextHash: cipherHash, byteSize: stored.encryptedBytes,
                                   excluding: id)
        }
        return stored
    }

    /// Commits what changed, as the engine does at the end of a run.
    func flush() async throws {
        let head = try await chain.settleHead()
        guard head == .current || isSettled(head) else { throw Blocked(head: head) }
        _ = try await writer.writeCheckpointIfNeeded()
        _ = try await writer.writeJournal()
    }

    private func isSettled(_ head: RepositoryChain.Head) -> Bool {
        if case .settled = head { return true }
        return false
    }

    struct Blocked: Error { let head: RepositoryChain.Head }

    /// What Reload and take-over do on a phone with the saved key.
    func takeOver() async throws {
        let replayWork = WorkFolders(emptying: directory.appendingPathComponent("replay", isDirectory: true))
        let replay = try await RepositoryReplay(client: client, identity: identity, work: replayWork)
            .run(in: replayWork.plaintext)
        try index.adopt(replay, destination: client.config.destinationID, tempDir: work.plaintext)
    }

    /// The restore script, built the way the app exports one with secrets.
    func restoreScript(credentials: S3Credentials) -> String {
        RestoreScript.build(config: client.config, credentials: credentials, ageSecret: identity.bech32)
    }
}

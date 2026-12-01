import XCTest
@testable import SnapSiphon

/// One install of the app, writing real encrypted blobs, journals and
/// checkpoints to the fake bucket through the code the app ships.
@MainActor
final class TestPhone {
    let directory: URL
    let work: WorkFolders
    let index: BackupIndex
    let key: Age.Identity
    var recipients: [Age.Recipient]
    /// nil for a phone that only has public keys.
    var identity: Age.Identity?
    var prefix = "p"
    var instanceID = "this-phone"
    private(set) var events: [RepositoryChain.Event] = []
    private let defaults: UserDefaults

    static let salt = String(repeating: "ab", count: 32)

    init(_ directory: URL, key: Age.Identity, defaults: UserDefaults) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        work = WorkFolders(emptying: directory.appendingPathComponent("work", isDirectory: true))
        self.key = key
        self.defaults = defaults
        recipients = [key.recipient]
        index = try BackupIndex(directory: directory)
        // As in the app, these are set before the first checkpoint, which
        // readers learn them from.
        if index.metaValue("repo.salt") == nil { setUpRepository() }
    }

    private func setUpRepository() {
        index.setMeta("repo.salt", Self.salt)
        index.setMeta("repo.layout", Repo.shardedLayout)
    }

    var client: S3Client { FakeBucket.client(prefix: prefix) }
    var destination: String { client.config.destinationID }

    var chain: RepositoryChain {
        RepositoryChain(client: client, index: index, work: work, identity: identity,
                        instanceID: instanceID, defaults: defaults,
                        onEvent: { event in MainActor.assumeIsolatedOrHop { self.events.append(event) } })
    }
    var isLocked = false
    var writer: RepositoryWriter {
        RepositoryWriter(chain: chain, recipients: recipients, canUsePlaintext: { !self.isLocked })
    }

    /// Make the plaintext folder unusable, as a locked phone does. macOS then
    /// gives real permission errors.
    func setPlaintextFolderUsable(_ usable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: usable ? 0o700 : 0],
                                              ofItemAtPath: work.plaintext.path)
    }

    func settle() async throws -> RepositoryChain.Head { try await chain.settleHead() }

    /// "x-twin" is a separate photo with the same contents as "x", so they
    /// share a blob.
    static func content(_ id: String) -> Data {
        Data("contents of \(id.replacingOccurrences(of: "-twin", with: ""))".utf8)
    }

    func blobPath(_ id: String) -> String {
        let name = Repo.blobName(saltHex: Self.salt, plaintextHash: Repo.sha256Hex(Self.content(id)))
        return "/photos/\(client.fullKey(for: Repo.objectKey(uuid: name, sharded: true)))"
    }

    /// Store a photo's blob and mark its row uploaded, ready for a journal.
    @discardableResult
    func upload(_ id: String) throws -> AssetRecord {
        if index.metaValue("repo.salt") == nil { setUpRepository() }   // after a reset
        let content = Self.content(id)
        let hash = Repo.sha256Hex(content)
        let blob = try Age.encrypt(content, to: recipients)
        let name = Repo.blobName(saltHex: Self.salt, plaintextHash: hash)
        let path = blobPath(id)
        FakeBucket.with { $0.objects[path] = blob }
        let record = AssetRecord(
            localIdentifier: id, uuid: name, state: .uploaded, mediaType: .photo,
            filename: "\(id).jpg", byteSize: Int64(blob.count), createdAt: nil, uploadedAt: Date(),
            lastError: nil, plaintextHash: hash, ciphertextHash: Repo.sha256Hex(blob))
        index.upsert(record)
        return record
    }

    /// What the engine does to commit changes.
    func flush(purging purged: [AssetRecord] = []) async throws {
        let head = try await settle()
        guard head == .current || head.isSettled else { throw Blocked(head: head) }
        _ = try await writer.writeCheckpointIfNeeded()
        _ = try await writer.writeJournal(purging: purged)
    }

    /// Start a repository, or a new generation in one.
    @discardableResult
    func checkpoint() async throws -> Repo.Slot {
        let head = try await settle()
        guard head == .empty || head == .current || head.isSettled else { throw Blocked(head: head) }
        return try await writer.writeCheckpoint()
    }

    struct Blocked: Error { let head: RepositoryChain.Head }

    /// Before 2026, so the clock adds nothing and only the fixed margin
    /// applies, unless a test sets it.
    var now = Date(timeIntervalSince1970: 0)

    /// What Reload and take-over do.
    @discardableResult
    func reload() async throws -> RepositoryReplay.Result {
        let replay = try await Self.replay(prefix: prefix, key: key)
        try index.adopt(replay, destination: destination, tempDir: work.plaintext, now: now)
        return replay
    }

    static func replay(
        prefix: String = "p", key: Age.Identity,
        canUsePlaintext: @escaping @MainActor (WorkFolders) -> Bool = { _ in true }
    ) async throws -> RepositoryReplay.Result {
        let work = WorkFolders(emptying: FileManager.default.temporaryDirectory
            .appendingPathComponent("replay-\(UUID().uuidString)", isDirectory: true))
        return try await RepositoryReplay(client: FakeBucket.client(prefix: prefix), identity: key,
                                          work: work, canUsePlaintext: { canUsePlaintext(work) })
            .run(in: work.plaintext)
    }

    /// Start a write whose PUT stays in flight after the phone gives up on
    /// it. By default the request is cancelled, as when iOS ends a background
    /// run. With `losingNetwork`, the connection drops and every retry fails,
    /// which takes a few seconds.
    func leaveInFlight(losingNetwork: Bool = false, _ write: () async throws -> Void) async {
        let held = FakeBucket.with { $0.heldPuts.count }
        FakeBucket.with {
            $0.holdPuts = 1
            $0.heldPutError = losingNetwork ? .networkConnectionLost : .cancelled
            $0.offlineAfterLoss = losingNetwork
        }
        do {
            try await write()
            XCTFail("The write can't be confirmed, so it must not succeed")
        } catch {
            XCTAssertTrue(error is URLError, "\(error)")
        }
        XCTAssertEqual(FakeBucket.with { $0.heldPuts.count }, held + 1)
        FakeBucket.with { $0.offline = false; $0.offlineAfterLoss = false }
    }
}

extension BackupIndex {
    func markLocalSeen(_ ids: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try recordScan(seen: ids, hidden: [], visible: []), file: file, line: line)
    }
}

extension RepositoryChain.Head {
    var isSettled: Bool { if case .settled = self { return true } else { return false } }
}

extension MainActor {
    /// Chain callbacks arrive on whichever thread the chain is using.
    static func assumeIsolatedOrHop(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(body) }
        else { DispatchQueue.main.sync { MainActor.assumeIsolated(body) } }
    }
}

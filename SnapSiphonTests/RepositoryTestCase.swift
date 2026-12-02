import XCTest
@testable import SnapSiphon

/// Shared by tests that build repositories with real encrypted files. Each
/// recovery is checked through Reload's replay and, with
/// scripts/check-restore.py, through the real exported restore script.
@MainActor
class RepositoryTestCase: XCTestCase {
    let key = Age.Identity()
    var root: URL!
    var defaults: UserDefaults!
    var suite = ""
    var phone: TestPhone!

    override func setUp() async throws {
        FakeBucket.reset()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chain-\(UUID().uuidString)", isDirectory: true)
        suite = "chain-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        phone = try newPhone("phone")
    }

    override func tearDown() async throws {
        XCTAssertEqual(FakeBucket.with { $0.signatureProblems }, [])
        XCTAssertNil(phone.index.databaseError)
        defaults.removePersistentDomain(forName: suite)
        phone = nil
        try FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    func newPhone(_ name: String) throws -> TestPhone {
        try TestPhone(root.appendingPathComponent(name), key: key, defaults: defaults)
    }

    func slot(_ gen: Int, _ seq: Int) -> Repo.Slot { Repo.Slot(gen: gen, seq: seq) }
    func path(_ slot: Repo.Slot) -> String { "/photos/p/\(slot.key)" }
    func object(_ slot: Repo.Slot) -> Data? { FakeBucket.with { $0.objects[path(slot)] } }
    func plant(_ data: Data?, at slot: Repo.Slot) {
        FakeBucket.with { $0.objects[path(slot)] = data }
    }

    var metadata: [String: Data] {
        FakeBucket.with { $0.objects.filter { $0.key.contains("/checkpoints/") } }
    }

    /// Generation 1 with photo "a" in its first journal.
    func startRepository() async throws {
        try await phone.checkpoint()
        try phone.upload("a")
        try await phone.flush()
    }

    /// Both recovery paths must find exactly these photos and tombstones.
    /// `missing` ones are listed, but their files are gone, so the script has
    /// to report them instead of leaving them out.
    @discardableResult
    func assertRecovers(_ photos: Set<String>, tombstones: Set<String> = [],
                        missing: Set<String> = [], olderScriptsMiss: String? = nil,
                        _ scenario: String,
                        file: StaticString = #filePath,
                        line: UInt = #line) async throws -> RepositoryReplay.Result {
        let replay = try await TestPhone.replay(prefix: phone.prefix, key: key)
        XCTAssertEqual(Set(replay.index.allUploaded().map(\.localIdentifier)), photos, scenario,
                       file: file, line: line)
        XCTAssertEqual(Set(replay.index.deletedRecords().map(\.localIdentifier)), tombstones,
                       "\(scenario): tombstones", file: file, line: line)
        try saveFixture(photos, tombstones, missing, olderScriptsMiss, scenario)
        return replay
    }

    /// Metadata listings the app was sent, and whether it accepted them.
    /// They're saved with the next bucket, so check-restore.py can check that
    /// the script's own listing code finds every key in the accepted ones.
    struct SavedListing: Encodable { let reply: String; let isAccepted: Bool }
    var listings: [SavedListing] = []

    private struct Expected: Encodable {
        let restored: [String: String]
        let failed: Int
        let restoredWithAll: [String: String]
        let failedWithAll: Int
        /// Why scripts exported by older versions get this bucket wrong, when
        /// they're known to. check-old-restore.sh reports it instead of failing.
        let olderScriptsMiss: String?
    }

    /// Save this bucket and the script exported for it, for check-restore.py.
    private func saveFixture(_ photos: Set<String>, _ tombstones: Set<String>,
                             _ missing: Set<String>, _ olderScriptsMiss: String?,
                             _ scenario: String) throws {
        guard let target = ProcessInfo.processInfo.environment["SNAPSIPHON_FIXTURES"] else { return }
        let name = scenario.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let directory = URL(fileURLWithPath: target).appendingPathComponent(String(name))
        // Two scenarios with one name would hide each other.
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), scenario)
        for (path, data) in FakeBucket.with({ $0.objects }) where path.hasPrefix("/photos/") {
            let bucket = directory.appendingPathComponent("bucket")
            try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)
            try Self.write(data, toKey: path.dropFirst("/photos/".count), in: bucket)
        }
        let script = RestoreScript.build(
            config: phone.client.config,
            credentials: S3Credentials(accessKeyID: "id", secretAccessKey: "secret"),
            ageSecret: key.bech32)
        try script.write(to: directory.appendingPathComponent("restore.py"), atomically: true, encoding: .utf8)
        func files(_ ids: Set<String>) -> [String: String] {
            Dictionary(uniqueKeysWithValues: ids.subtracting(missing).map {
                ("\($0).jpg", String(decoding: TestPhone.content($0), as: UTF8.self))
            })
        }
        let all = photos.union(tombstones)
        let expected = Expected(restored: files(photos), failed: photos.intersection(missing).count,
                                restoredWithAll: files(all), failedWithAll: all.intersection(missing).count,
                                olderScriptsMiss: olderScriptsMiss)
        try JSONEncoder().encode(expected).write(to: directory.appendingPathComponent("expected.json"))
        if !listings.isEmpty {
            try JSONEncoder().encode(listings).write(to: directory.appendingPathComponent("listings.json"))
        }
    }

    /// Foundation would change accented letters to another Unicode form. That
    /// would be a different key, so this passes the name on as it is.
    private static func write(_ data: Data, toKey key: Substring, in bucket: URL) throws {
        var path = bucket.path
        let parts = key.split(separator: "/")
        for folder in parts.dropLast() {
            path += "/\(folder)"
            guard mkdir(path, 0o755) == 0 || errno == EEXIST else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        path += "/\(parts.last!)"
        guard let file = fopen(path, "wb") else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, file) }
        guard fclose(file) == 0, written == data.count else { throw POSIXError(.EIO) }
    }

    func assertConflict(_ head: RepositoryChain.Head, _ message: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        guard case .conflict = head else {
            return XCTFail("Expected a conflict, got \(head). \(message)", file: file, line: line)
        }
    }

    func assertThrows(_ expected: BackupIndex.ChainError, file: StaticString = #filePath,
                              line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as BackupIndex.ChainError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Expected \(expected), got \(error)", file: file, line: line)
        }
    }

    /// Run on an append-only store, then on one that lets anything be
    /// overwritten and ignores If-None-Match, with a new phone each time.
    func onEachKindOfStore(_ body: (String) async throws -> Void) async throws {
        for overwrites in [false, true] {
            FakeBucket.reset()
            FakeBucket.with { $0.allowOverwrite = overwrites; $0.honoursIfNoneMatch = !overwrites }
            phone = try newPhone("phone-\(overwrites)-\(UUID().uuidString)")
            try await body(overwrites ? "overwriting store" : "append-only store")
        }
    }

    /// Copy what a killed app leaves behind: the index, including anything
    /// still only in its write-ahead log, and the saved bytes.
    nonisolated static func copyState(from source: URL, to target: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        for name in ["index.sqlite", "index.sqlite-wal", "outbox"] {
            let from = source.appendingPathComponent(name)
            guard manager.fileExists(atPath: from.path) else { continue }
            try manager.copyItem(at: from, to: target.appendingPathComponent(name))
        }
    }

    func legacyJournal(_ slot: Repo.Slot, after hash: String, adding id: String) throws -> Data {
        let content = TestPhone.content(id)
        let plain = Repo.sha256Hex(content)
        let entry = Repo.Entry(op: .add, uuid: Repo.blobName(saltHex: TestPhone.salt, plaintextHash: plain),
                               localIdentifier: id, filename: "\(id).jpg", mediaType: "photo",
                               plaintextHash: plain, at: "2026-01-01T00:00:00Z")
        return try Repo.encodeJournal(
            Repo.Journal(generation: slot.gen, seq: slot.seq, prevHash: hash, device: "old",
                         instance: "this-phone", createdAt: "2026-01-01T00:00:00Z", entries: [entry]),
            recipients: [key.recipient])
    }

    enum File: CaseIterable { case missing, present }

    /// What 0.2.6 leaves behind, made with its own SQL on a plain connection,
    /// so this version's triggers never see it. "p" is stored at A, then
    /// queued by Verify. The destination changes to B, where a repository is
    /// started with a plain copy of the index, as 0.2.6 did. Returns the index
    /// folder. B's repository is in the bucket under "b-folder".
    func makeLegacyDestinationChange(_ name: String, rowState: String,
                                             file: File) async throws -> URL {
        FakeBucket.reset()
        phone = try newPhone("at A, \(name)")
        try await startRepository()
        let record = try phone.upload("p")
        let blob = FakeBucket.with { $0.objects[phone.blobPath("p")] }
        try await phone.flush()

        let folder = root.appendingPathComponent("0.2.6 \(name)")
        try Self.copyState(from: phone.directory, to: folder)
        let snapshot = root.appendingPathComponent("\(UUID().uuidString).sqlite")
        let encrypted = root.appendingPathComponent("\(UUID().uuidString).age")
        let old = try SQLiteDatabase(path: folder.appendingPathComponent("index.sqlite").path)
        for table in ["stored_copies", "chain_attempts", "multipart_uploads"] {
            old.exec("DROP TABLE \(table);")
        }
        // requeue, then whatever the queue did next
        old.exec("UPDATE assets SET state='pending', lastError='Verify: size mismatch' WHERE localIdentifier='p';")
        old.exec("UPDATE assets SET state=? WHERE localIdentifier='p';", [.text(rowState)])
        // noteDestinationChanged
        old.exec("DELETE FROM meta WHERE key='repo.generation';")
        old.exec("UPDATE meta SET value='1' WHERE key='repo.nextSeq';")
        old.exec("UPDATE meta SET value='' WHERE key='repo.lastHash';")
        // requeueAllUploaded
        old.exec("UPDATE assets SET state='pending', journaled=0, lastError='Destination changed' WHERE state='uploaded';")
        // writeCheckpoint(generation: 1)
        old.exec("VACUUM INTO '\(snapshot.path)';")
        try AssetProcessor.encryptFile(at: snapshot, to: encrypted, recipients: [key.recipient])
        let checkpoint = try Data(contentsOf: encrypted)
        old.exec("INSERT INTO meta(key,value) VALUES('repo.generation','1');")
        old.exec("UPDATE meta SET value=? WHERE key='repo.lastHash';", [.text(Repo.sha256Hex(checkpoint))])
        XCTAssertNil(old.lastError)
        XCTAssertEqual(old.scalarInt("SELECT journaled FROM assets WHERE localIdentifier='p';"), 1,
                       "0.2.6 keeps the old destination's flag")

        let stored = Repo.objectKey(uuid: record.uuid, sharded: true)
        FakeBucket.with {
            $0.objects["/photos/b-folder/\(slot(1, 0).key)"] = checkpoint
            if file == .present { $0.objects["/photos/b-folder/\(stored)"] = blob }
        }
        return folder
    }
}

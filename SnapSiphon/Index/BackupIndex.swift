import Foundation

/// The local cache of repository state: a SQLite table of `AssetRecord`s plus
/// a small meta table tracking the journal chain position. NOT the source of
/// truth — the bucket's checkpoint + journals are; this database can be
/// rebuilt from them at any time (`importSnapshot` + `apply(journal:)`).
/// All access is serialized on a private queue.
final class BackupIndex {
    private let db: SQLiteDatabase
    private let dbURL: URL
    private let queue = DispatchQueue(label: "ca.straybits.snapsiphon.index")

    init(directory: URL) throws {
        self.dbURL = directory.appendingPathComponent("index.sqlite")
        self.db = try SQLiteDatabase(path: dbURL.path)
        // Clean up files from earlier formats.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("bloom.filter"))

        // Format v2 (checkpoint/journal repo). Pre-repo caches are dropped —
        // the schema changed shape and the cache is rebuildable.
        let legacy = db.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('assets') WHERE name='remoteKey';")
        if legacy > 0 { db.exec("DROP TABLE assets;") }

        db.exec("""
            CREATE TABLE IF NOT EXISTS assets (
                localIdentifier TEXT PRIMARY KEY,
                uuid TEXT NOT NULL,
                state TEXT NOT NULL,
                mediaType TEXT NOT NULL,
                filename TEXT NOT NULL,
                byteSize INTEGER NOT NULL,
                createdAt REAL,
                uploadedAt REAL,
                lastError TEXT,
                plaintextHash TEXT,
                ciphertextHash TEXT,
                journaled INTEGER NOT NULL DEFAULT 0,
                deletedAt REAL,
                localSeen INTEGER NOT NULL DEFAULT 0
            );
        """)
        // v2.1 migration: localSeen tracks "this phone's library has shown me
        // this asset" — the precondition for tombstoning it on absence.
        let hasLocalSeen = db.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('assets') WHERE name='localSeen';")
        if hasLocalSeen == 0 {
            db.exec("ALTER TABLE assets ADD COLUMN localSeen INTEGER NOT NULL DEFAULT 0;")
        }
        // v2.2 migration: hidden mirrors the asset's Hidden-album membership
        // (refreshed at every scan) so the dashboard can segment stored bytes.
        let hasHidden = db.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('assets') WHERE name='hidden';")
        if hasHidden == 0 {
            db.exec("ALTER TABLE assets ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;")
        }
        db.exec("CREATE INDEX IF NOT EXISTS idx_state ON assets(state);")
        db.exec("CREATE INDEX IF NOT EXISTS idx_journaled ON assets(journaled);")
        db.exec("CREATE INDEX IF NOT EXISTS idx_plaintextHash ON assets(plaintextHash);")
        db.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);")
        // Crash recovery: mid-flight rows go back to pending (blobs from a PUT
        // that finished without being recorded are ignorable orphans).
        db.exec("UPDATE assets SET state='pending' WHERE state='uploading';")
        if let error = db.lastError { throw error }
    }

    /// Any SQLite failure poisons the cache until it is reopened/rebuilt.
    /// Repository writers use this to fail closed instead of journaling a
    /// partial view of local state.
    var databaseError: Error? {
        queue.sync { db.lastError }
    }

    // MARK: Meta (journal chain position)

    func metaValue(_ key: String) -> String? {
        queue.sync {
            (try? db.query("SELECT value FROM meta WHERE key=?;", [.text(key)]) { $0.text(0) })?.first
        }
    }

    func setMeta(_ key: String, _ value: String?) {
        queue.sync {
            if let value {
                db.exec("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                        [.text(key), .text(value)])
            } else {
                db.exec("DELETE FROM meta WHERE key=?;", [.text(key)])
            }
        }
    }

    // MARK: Upserts

    func upsert(_ record: AssetRecord) {
        queue.sync {
            db.exec("""
                INSERT INTO assets
                    (localIdentifier, uuid, state, mediaType, filename, byteSize, createdAt, uploadedAt, lastError, plaintextHash, ciphertextHash, journaled, hidden)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(localIdentifier) DO UPDATE SET
                    uuid=excluded.uuid, state=excluded.state, mediaType=excluded.mediaType,
                    filename=excluded.filename, byteSize=excluded.byteSize, createdAt=excluded.createdAt,
                    uploadedAt=excluded.uploadedAt, lastError=excluded.lastError,
                    plaintextHash=excluded.plaintextHash, ciphertextHash=excluded.ciphertextHash,
                    journaled=excluded.journaled, hidden=excluded.hidden;
                """,
                [
                    .text(record.localIdentifier),
                    .text(record.uuid),
                    .text(record.state.rawValue),
                    .text(record.mediaType.rawValue),
                    .text(record.filename),
                    .int(record.byteSize),
                    .date(record.createdAt),
                    .date(record.uploadedAt),
                    .optText(record.lastError),
                    .optText(record.plaintextHash),
                    .optText(record.ciphertextHash),
                    .int(record.journaled ? 1 : 0),
                    .int(record.hidden ? 1 : 0),
                ])
        }
    }

    func markFailed(_ localIdentifier: String, error: String) {
        queue.sync {
            db.exec("UPDATE assets SET state='failed', lastError=? WHERE localIdentifier=?;",
                    [.text(error), .text(localIdentifier)])
        }
    }

    func record(for localIdentifier: String) -> AssetRecord? {
        queue.sync {
            (try? db.query("SELECT * FROM assets WHERE localIdentifier = ?;", [.text(localIdentifier)], Self.mapRow))?.first
        }
    }

    // MARK: Journal bookkeeping

    /// Rows whose latest change hasn't been committed to a bucket journal yet.
    func unjournaledRecords() -> [AssetRecord] {
        queue.sync {
            (try? db.query(
                "SELECT * FROM assets WHERE journaled=0 AND state IN ('uploaded','deleted') ORDER BY uploadedAt;",
                [], Self.mapRow)) ?? []
        }
    }

    func markJournaled(_ localIdentifiers: [String]) {
        queue.sync {
            for id in localIdentifiers {
                db.exec("UPDATE assets SET journaled=1 WHERE localIdentifier=?;", [.text(id)])
            }
        }
    }

    /// State-guarded variant for the journal flush: only stamps rows still in
    /// the state that was journaled. A row that changed mid-flight (e.g. a
    /// tombstone recorded while its `add` was being written) keeps journaled=0
    /// so the NEW state gets its own entry next flush.
    func markJournaled(records: [AssetRecord]) {
        queue.sync {
            for r in records {
                db.exec("UPDATE assets SET journaled=1 WHERE localIdentifier=? AND state=?;",
                        [.text(r.localIdentifier), .text(r.state.rawValue)])
            }
        }
    }

    func unjournaledCount() -> Int {
        queue.sync {
            Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE journaled=0 AND state IN ('uploaded','deleted');"))
        }
    }

    /// Every blob UUID any row still references (uploaded, deleted-but-
    /// unpurged, or in flight) — the complement of "orphan" for Verify.
    func referencedUUIDs() -> Set<String> {
        queue.sync {
            Set((try? db.query("SELECT uuid FROM assets WHERE uuid != '';", []) { $0.text(0) }) ?? [])
        }
    }

    /// True when any row OUTSIDE `excluding` still points at this blob — live
    /// twins AND tombstones still inside their grace window (both restorable,
    /// both need the blob). With content addressing, identical files share one
    /// blob; a purge may only delete it when no reference outside the current
    /// purge batch remains.
    func blobReferencedOutside(_ uuid: String, excluding ids: Set<String>) -> Bool {
        queue.sync {
            let refs = (try? db.query("SELECT localIdentifier FROM assets WHERE uuid=?;",
                                      [.text(uuid)]) { $0.text(0) }) ?? []
            return refs.contains { !ids.contains($0) }
        }
    }

    /// A shared blob was re-uploaded (verify repair): keep every referencing
    /// row's stored hashes/size in sync with the new ciphertext, and re-journal
    /// them so the repository metadata follows.
    func updateTwinHashes(uuid: String, plaintextHash: String, ciphertextHash: String,
                          byteSize: Int64, excluding localIdentifier: String) {
        queue.sync {
            db.exec("""
                UPDATE assets SET plaintextHash=?, ciphertextHash=?, byteSize=?, journaled=0
                WHERE uuid=? AND localIdentifier != ? AND state IN ('uploaded','deleted');
                """,
                [.text(plaintextHash), .text(ciphertextHash), .int(byteSize),
                 .text(uuid), .text(localIdentifier)])
        }
    }

    /// Content had to move to another blob name because its old address holds
    /// an unusable object that can't be replaced. Every settled row with the
    /// same content follows it, and is re-journaled. Rows still queued find
    /// the new blob themselves when they're processed.
    func repointTwins(from oldUUID: String, to newUUID: String, plaintextHash: String,
                      ciphertextHash: String, byteSize: Int64,
                      excluding localIdentifier: String) {
        queue.sync {
            db.exec("""
                UPDATE assets SET uuid=?, plaintextHash=?, ciphertextHash=?, byteSize=?, journaled=0
                WHERE uuid=? AND localIdentifier != ? AND state IN ('uploaded','deleted')
                  AND (plaintextHash IS NULL OR plaintextHash=?);
                """,
                [.text(newUUID), .text(plaintextHash), .text(ciphertextHash), .int(byteSize),
                 .text(oldUUID), .text(localIdentifier), .text(plaintextHash)])
        }
    }

    /// The blob name most recently recorded for this exact content.
    func blobName(forPlaintextHash hash: String) -> String? {
        queue.sync {
            (try? db.query("""
                SELECT uuid FROM assets WHERE plaintextHash=? AND uuid != '' AND state='uploaded'
                ORDER BY uploadedAt DESC LIMIT 1;
                """, [.text(hash)]) { $0.text(0) })?.first
        }
    }

    func deletedRecords() -> [AssetRecord] {
        queue.sync {
            (try? db.query("SELECT * FROM assets WHERE state='deleted';", [], Self.mapRow)) ?? []
        }
    }

    // MARK: Locally-seen tracking (multi-device safety)

    /// Mark rows as having been observed in THIS phone's photo library (or
    /// uploaded from it). Absence-from-library may only tombstone rows that
    /// were seen here — rows imported from another install's repository must
    /// never read as "deleted" just because this phone never had them.
    func markLocalSeen(_ localIdentifiers: [String]) {
        queue.sync {
            for chunk in stride(from: 0, to: localIdentifiers.count, by: 500).map({
                Array(localIdentifiers[$0..<min($0 + 500, localIdentifiers.count)])
            }) {
                let marks = chunk.map { _ in "?" }.joined(separator: ",")
                db.exec("UPDATE assets SET localSeen=1 WHERE localSeen=0 AND localIdentifier IN (\(marks));",
                        chunk.map { .text($0) })
            }
        }
    }

    /// Uploaded rows this phone has actually seen locally — the only rows
    /// deletion reconciliation may tombstone. Hidden rows are exempt: a hidden
    /// item vanishing from fetches usually means the Hidden album's Face ID
    /// lock came back on, not deletion — never tombstone on that signal.
    func locallySeenUploadedPairs() -> [(id: String, uuid: String)] {
        queue.sync {
            (try? db.query("SELECT localIdentifier, uuid FROM assets WHERE state='uploaded' AND localSeen=1 AND hidden=0;", []) {
                (id: $0.text(0), uuid: $0.text(1))
            }) ?? []
        }
    }

    // MARK: State transitions

    func markDeleted(_ localIdentifier: String, at date: Date) {
        queue.sync {
            db.exec("UPDATE assets SET state='deleted', deletedAt=?, journaled=0 WHERE localIdentifier=? AND state != 'deleted';",
                    [.date(date), .text(localIdentifier)])
        }
    }

    func resurrect(_ localIdentifier: String) {
        queue.sync {
            db.exec("UPDATE assets SET state='uploaded', deletedAt=NULL, journaled=0 WHERE localIdentifier=? AND state='deleted';",
                    [.text(localIdentifier)])
        }
    }

    func tombstonedIdentifiers() -> Set<String> {
        queue.sync {
            Set((try? db.query("SELECT localIdentifier FROM assets WHERE state='deleted';", []) { $0.text(0) }) ?? [])
        }
    }

    /// Tombstones past the grace cutoff, eligible for physical purge.
    func purgeableRecords(before cutoff: Date) -> [AssetRecord] {
        queue.sync {
            (try? db.query(
                "SELECT * FROM assets WHERE state='deleted' AND deletedAt IS NOT NULL AND deletedAt <= ?;",
                [.date(cutoff)], Self.mapRow)) ?? []
        }
    }

    /// Drop a record entirely (purged blob, or pending item whose asset vanished).
    func hardDeleteRecord(_ localIdentifier: String) {
        queue.sync {
            db.exec("DELETE FROM assets WHERE localIdentifier=?;", [.text(localIdentifier)])
        }
    }

    /// Destination changed to a fresh location: every "uploaded" claim refers
    /// to blobs that live elsewhere. Requeue them all (journaled=0) so the new
    /// repository is built from actual uploads, not inherited claims.
    @discardableResult
    func requeueAllUploaded() -> Int {
        queue.sync {
            db.exec("UPDATE assets SET state='pending', journaled=0, lastError='Destination changed' WHERE state='uploaded';")
            return Int(db.scalarInt("SELECT changes();"))
        }
    }

    /// Permanently exclude a record from the queue (asset has nothing to
    /// export — e.g. an edited Live Photo with no motion clip). Unlike
    /// 'failed', skipped rows are never retried; a later scan can still
    /// re-queue them if the asset changes.
    func markSkipped(_ localIdentifier: String, reason: String) {
        queue.sync {
            db.exec("UPDATE assets SET state='skipped', lastError=? WHERE localIdentifier=?;",
                    [.text(reason), .text(localIdentifier)])
        }
    }

    /// Skipped rows whose skip reason is one the caller can re-check (e.g.
    /// hidden-excluded, asset-gone) — candidates for automatic requeue when a
    /// scan proves them eligible again.
    func skippedIdentifiers(reasons: [String]) -> Set<String> {
        queue.sync {
            let marks = reasons.map { _ in "?" }.joined(separator: ",")
            return Set((try? db.query(
                "SELECT localIdentifier FROM assets WHERE state='skipped' AND lastError IN (\(marks));",
                reasons.map { .text($0) }) { $0.text(0) }) ?? [])
        }
    }

    func requeue(_ localIdentifier: String, reason: String) {
        queue.sync {
            db.exec("UPDATE assets SET state='pending', lastError=? WHERE localIdentifier=?;",
                    [.text(reason), .text(localIdentifier)])
        }
    }

    // MARK: Aggregates & queries (cache reads)

    struct Counts {
        var total = 0
        var uploaded = 0
        var pending = 0
        var failed = 0
        var uploadedBytes: Int64 = 0
        var totalBytes: Int64 = 0
    }

    /// Identifiers of every row in any of the given states (e.g. the upload
    /// queue: pending + failed). A membership set for scans, so parking or
    /// requeueing needs no per-asset lookups.
    func identifiers(inStates states: [AssetState]) -> Set<String> {
        queue.sync {
            let marks = states.map { _ in "?" }.joined(separator: ",")
            return Set((try? db.query(
                "SELECT localIdentifier FROM assets WHERE state IN (\(marks));",
                states.map { .text($0.rawValue) }) { $0.text(0) }) ?? [])
        }
    }

    func counts() -> Counts {
        queue.sync {
            var c = Counts()
            c.total = Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state != 'deleted';"))
            c.uploaded = Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded';"))
            c.pending = Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state IN ('pending','uploading');"))
            c.failed = Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='failed';"))
            c.uploadedBytes = db.scalarInt("SELECT COALESCE(SUM(byteSize),0) FROM assets WHERE state='uploaded';")
            c.totalBytes = db.scalarInt("SELECT COALESCE(SUM(byteSize),0) FROM assets WHERE state != 'deleted';")
            return c
        }
    }

    func uploadedByType() -> (photos: Int, videos: Int, photoBytes: Int64, videoBytes: Int64) {
        queue.sync {
            let p = db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded' AND mediaType='photo';")
            let v = db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded' AND mediaType='video';")
            let pb = db.scalarInt("SELECT COALESCE(SUM(byteSize),0) FROM assets WHERE state='uploaded' AND mediaType='photo';")
            let vb = db.scalarInt("SELECT COALESCE(SUM(byteSize),0) FROM assets WHERE state='uploaded' AND mediaType='video';")
            return (Int(p), Int(v), pb, vb)
        }
    }

    /// Stored-byte segments for the dashboard donut: visible/hidden splits per
    /// media type, plus Live Photo motion clips (mediaType 'other').
    struct StoredSegments {
        var photoBytes: Int64 = 0
        var hiddenPhotoBytes: Int64 = 0
        var videoBytes: Int64 = 0
        var hiddenVideoBytes: Int64 = 0
        var clipBytes: Int64 = 0
        var photoCount = 0
        var hiddenPhotoCount = 0
        var videoCount = 0
        var hiddenVideoCount = 0
        var clipCount = 0
        // Not-yet-uploaded (pending/uploading/failed) per kind — what a
        // running backup still has ahead of it.
        var remainingPhotos = 0
        var remainingHiddenPhotos = 0
        var remainingVideos = 0
        var remainingHiddenVideos = 0
        var remainingClips = 0
        // Permanently unexportable per kind (skipped with the caller's
        // `unexportableReason`) — in the library, never going to upload, so the
        // dashboard's library-minus-index arithmetic counts them as settled.
        var unexportablePhotos = 0
        var unexportableHiddenPhotos = 0
        var unexportableVideos = 0
        var unexportableHiddenVideos = 0
    }

    func storedSegments(unexportableReason: String) -> StoredSegments {
        queue.sync {
            var s = StoredSegments()
            func unexportable(_ cond: String) -> Int {
                Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='skipped' AND lastError=? AND \(cond);",
                                 [.text(unexportableReason)]))
            }
            func bucket(_ cond: String) -> (Int64, Int) {
                (db.scalarInt("SELECT COALESCE(SUM(byteSize),0) FROM assets WHERE state='uploaded' AND \(cond);"),
                 Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded' AND \(cond);")))
            }
            func remaining(_ cond: String) -> Int {
                Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state IN ('pending','uploading','failed') AND \(cond);"))
            }
            (s.photoBytes, s.photoCount) = bucket("mediaType='photo' AND hidden=0")
            (s.hiddenPhotoBytes, s.hiddenPhotoCount) = bucket("mediaType='photo' AND hidden=1")
            (s.videoBytes, s.videoCount) = bucket("mediaType='video' AND hidden=0")
            (s.hiddenVideoBytes, s.hiddenVideoCount) = bucket("mediaType='video' AND hidden=1")
            (s.clipBytes, s.clipCount) = bucket("mediaType='other'")
            s.remainingPhotos = remaining("mediaType='photo' AND hidden=0")
            s.remainingHiddenPhotos = remaining("mediaType='photo' AND hidden=1")
            s.remainingVideos = remaining("mediaType='video' AND hidden=0")
            s.remainingHiddenVideos = remaining("mediaType='video' AND hidden=1")
            s.remainingClips = remaining("mediaType='other'")
            s.unexportablePhotos = unexportable("mediaType='photo' AND hidden=0")
            s.unexportableHiddenPhotos = unexportable("mediaType='photo' AND hidden=1")
            s.unexportableVideos = unexportable("mediaType='video' AND hidden=0")
            s.unexportableHiddenVideos = unexportable("mediaType='video' AND hidden=1")
            return s
        }
    }

    /// Refresh Hidden-album membership flags for the given rows (batched).
    func setHiddenFlags(hidden: [String], visible: [String]) {
        queue.sync {
            for (value, ids) in [(1, hidden), (0, visible)] {
                for chunk in stride(from: 0, to: ids.count, by: 500).map({
                    Array(ids[$0..<min($0 + 500, ids.count)])
                }) {
                    let marks = chunk.map { _ in "?" }.joined(separator: ",")
                    db.exec("UPDATE assets SET hidden=\(value) WHERE hidden != \(value) AND localIdentifier IN (\(marks));",
                            chunk.map { .text($0) })
                }
            }
        }
    }

    func pendingRecords(limit: Int) -> [AssetRecord] {
        queue.sync {
            (try? db.query(
                "SELECT * FROM assets WHERE state IN ('pending','failed') ORDER BY createdAt DESC LIMIT ?;",
                [.int(Int64(limit))], Self.mapRow)) ?? []
        }
    }

    func allUploaded() -> [AssetRecord] {
        queue.sync {
            (try? db.query("SELECT * FROM assets WHERE state='uploaded' ORDER BY uploadedAt;", [], Self.mapRow)) ?? []
        }
    }

    func uploadedKeyPairs() -> [(id: String, uuid: String)] {
        queue.sync {
            (try? db.query("SELECT localIdentifier, uuid FROM assets WHERE state='uploaded';", []) {
                (id: $0.text(0), uuid: $0.text(1))
            }) ?? []
        }
    }

    func recentUploads(limit: Int) -> [AssetRecord] {
        queue.sync {
            (try? db.query(
                "SELECT * FROM assets WHERE state='uploaded' ORDER BY uploadedAt DESC LIMIT ?;",
                [.int(Int64(limit))], Self.mapRow)) ?? []
        }
    }

    func allIdentifiers() -> Set<String> {
        queue.sync {
            Set((try? db.query("SELECT localIdentifier FROM assets;", []) { $0.text(0) }) ?? [])
        }
    }

    func reset() throws {
        try queue.sync {
            try db.execThrowing("BEGIN IMMEDIATE;")
            do {
                try db.execThrowing("DELETE FROM assets;")
                try db.execThrowing("DELETE FROM meta;")
                try db.execThrowing("COMMIT;")
                db.clearErrorAfterSuccessfulReset()
            } catch {
                // Preserve the original failure even if rollback also fails.
                try? db.execThrowing("ROLLBACK;")
                throw error
            }
        }
    }

    // MARK: Snapshot (checkpoint) export / import

    /// Write a consistent snapshot of this database to `url` (VACUUM INTO).
    /// The encrypted result IS the checkpoint — local cache and checkpoint
    /// share one schema by construction.
    func snapshot(to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try queue.sync {
            try db.execThrowing("VACUUM INTO '\(url.path.replacingOccurrences(of: "'", with: "''"))';")
        }
    }

    /// Meta keys that describe the WRITER's position in the journal chain, not
    /// the repository itself. A checkpoint inevitably embeds the snapshotting
    /// device's (stale) position — importing it would let a half-finished
    /// reload silently fork the chain, so these never cross the import.
    private static let writerLocalMetaKeys: Set<String> =
        ["repo.generation", "repo.nextSeq", "repo.lastHash"]

    /// Replace this database's contents with a decrypted checkpoint snapshot.
    /// Repository-level meta (the blob salt) imports; writer-position meta
    /// does not — the caller re-derives its own position from the replay.
    func importSnapshot(from url: URL) throws {
        let snap = try SQLiteDatabase(path: url.path)
        let rows = try snap.query("SELECT * FROM assets;", [], Self.mapRow)
        let metaRows: [(String, String)] = try snap.query("SELECT key, value FROM meta;", []) {
            ($0.text(0), $0.text(1))
        }
        queue.sync {
            db.exec("DELETE FROM assets;")
            db.exec("DELETE FROM meta;")
        }
        for r in rows { upsert(r) }
        for (k, v) in metaRows where !Self.writerLocalMetaKeys.contains(k) { setMeta(k, v) }
    }

    /// Apply one journal's entries on top of current state (repo replay).
    func apply(journal: Repo.Journal) {
        let iso = ISO8601DateFormatter()
        for e in journal.entries {
            switch e.op {
            case .add, .update, .restore:
                let rec = AssetRecord(
                    localIdentifier: e.localIdentifier ?? "remote-\(e.uuid)",
                    uuid: e.uuid,
                    state: .uploaded,
                    mediaType: AssetRecord.MediaType(rawValue: e.mediaType ?? "") ?? .other,
                    filename: e.filename ?? "",
                    byteSize: e.size ?? 0,
                    createdAt: e.createdAt.flatMap { iso.date(from: $0) },
                    uploadedAt: iso.date(from: e.at),
                    lastError: nil,
                    plaintextHash: e.plaintextHash,
                    ciphertextHash: e.ciphertextHash,
                    journaled: true,
                    hidden: e.hidden ?? false)
                upsert(rec)
            case .delete:
                if let id = e.localIdentifier {
                    markDeleted(id, at: iso.date(from: e.at) ?? Date())
                    markJournaled([id])
                }
            case .purge:
                if let id = e.localIdentifier { hardDeleteRecord(id) }
            }
        }
    }

    // MARK: Row mapping

    private static func mapRow(_ r: SQLiteDatabase.Row) -> AssetRecord {
        AssetRecord(
            localIdentifier: r.text(0),
            uuid: r.text(1),
            state: AssetState(rawValue: r.text(2)) ?? .pending,
            mediaType: AssetRecord.MediaType(rawValue: r.text(3)) ?? .other,
            filename: r.text(4),
            byteSize: r.int64(5),
            createdAt: r.dateOrNil(6),
            uploadedAt: r.dateOrNil(7),
            lastError: r.textOrNil(8),
            plaintextHash: r.textOrNil(9),
            ciphertextHash: r.textOrNil(10),
            journaled: r.int(11) == 1,
            hidden: r.int(14) == 1)   // 12 deletedAt, 13 localSeen (not carried)
    }
}

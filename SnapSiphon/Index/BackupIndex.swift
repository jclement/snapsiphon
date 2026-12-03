import Foundation

/// The local cache of repository state: a SQLite table of `AssetRecord`s plus
/// a small meta table tracking the journal chain position. NOT the source of
/// truth — the bucket's checkpoint + journals are; this database can be
/// rebuilt from them at any time (`importSnapshot` + `apply(journal:)`).
/// All access is serialized on a private queue.
final class BackupIndex {
    private let db: SQLiteDatabase
    private let dbURL: URL
    /// The saved bytes of the outstanding metadata write.
    let outbox: Outbox
    private let queue = DispatchQueue(label: "ca.straybits.snapsiphon.index")

    init(directory: URL) throws {
        self.dbURL = directory.appendingPathComponent("index.sqlite")
        self.outbox = Outbox(directory: directory.appendingPathComponent("outbox", isDirectory: true))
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
        // Records about requests this phone has sent. They outlive a reset,
        // because the requests do too, and never go into a checkpoint.
        // `destination` is a hash (see S3Config.destinationID).
        db.exec("""
            CREATE TABLE IF NOT EXISTS chain_attempts (
                destination TEXT PRIMARY KEY, generation INTEGER NOT NULL, seq INTEGER NOT NULL
            );
        """)
        db.exec("""
            CREATE TABLE IF NOT EXISTS multipart_uploads (
                uploadID TEXT NOT NULL, destination TEXT NOT NULL, key TEXT NOT NULL,
                startedAt REAL NOT NULL, refusals INTEGER NOT NULL DEFAULT 0,
                mayComplete INTEGER NOT NULL DEFAULT 1,
                PRIMARY KEY (destination, key, uploadID)
            );
        """)
        // Versions up to 1.0.2 don't save whether Complete may have been sent,
        // so the default has to be that it was. That covers their old rows,
        // and any they add after a downgrade.
        let hasMayComplete = db.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('multipart_uploads') WHERE name='mayComplete';")
        if hasMayComplete == 0 {
            db.exec("ALTER TABLE multipart_uploads ADD COLUMN mayComplete INTEGER NOT NULL DEFAULT 1;")
        }
        try createStoredCopies()
        try createRepairs()
        try createClipChecks()
        db.exec("""
            CREATE TABLE IF NOT EXISTS sent_blobs (
                key TEXT NOT NULL, plaintextHash TEXT NOT NULL, ciphertextHash TEXT NOT NULL,
                PRIMARY KEY (key, ciphertextHash)
            );
            """)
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

    // MARK: Meta

    func metaValue(_ key: String) -> String? {
        queue.sync {
            (try? readMeta(key)) ?? nil
        }
    }

    func setMeta(_ key: String, _ value: String?) {
        queue.sync {
            try? writeMeta(key, value)   // a failure sticks in `databaseError`
        }
    }

    // MARK: Chain position and write intents

    /// Where this device stands in the bucket's metadata chain, and the one
    /// write that may be outstanding. Every change of position clears the rest
    /// of these in the same transaction. The highest slot ever attempted at
    /// each destination is kept separately and never goes down, because it
    /// protects against requests nothing else remembers (see `ChainPlan`).
    private enum ChainMeta {
        static let generation = "repo.generation"
        static let nextSeq = "repo.nextSeq"
        static let lastHash = "repo.lastHash"
        static let pending = "repo.pendingWrite"
        static let abandoned = "repo.abandonedWrites"
        static let recipientsDue = "repo.recipientsDue"
        /// Only meaningful on this phone, so kept out of checkpoints. The
        /// position has always been in them, and RepositoryReplay relies on it.
        static let unpublished = [pending, abandoned, recipientsDue]
        static let writerLocal = Set([generation, nextSeq, lastHash] + unpublished)
    }

    /// Tables that must never leave this phone.
    private static let unpublishedTables = ["chain_attempts", "multipart_uploads", "stored_copies", "repairs", "clip_checks", "sent_blobs"]

    enum ChainError: Error, LocalizedError {
        case positionChanged
        case writeOutstanding
        case slotNotAllowed
        case unreadableRecord

        var errorDescription: String? {
            switch self {
            case .positionChanged:
                return "The repository position changed while its metadata was being written. Pending changes stay queued."
            case .writeOutstanding:
                return "An earlier repository write hasn't been confirmed yet. It has to finish first. Pending changes stay queued."
            case .slotNotAllowed:
                return "This write could hide committed changes if an earlier request arrives late, so it was stopped. Pending changes stay queued."
            case .unreadableRecord:
                return "The local record of an unfinished repository write is damaged, so backup is blocked. Use Settings → Reload index from repository, which needs the private key, or reset the index and use a new folder."
            }
        }
    }

    var chainPosition: ChainPosition {
        queue.sync { (try? readChainPosition()) ?? .unattached }
    }

    /// The write that must be settled before any other. Throws if there's a
    /// record but it can't be read: treating it as none could allow a second.
    func pendingWrite() throws -> WriteIntent? {
        try queue.sync { try readRecord(ChainMeta.pending, as: WriteIntent.self) }
    }

    /// Writes that can no longer be re-sent but may still land. Remembered
    /// until the position moves past them.
    func abandonedWrites() throws -> [WriteIntent] {
        try queue.sync { try readRecord(ChainMeta.abandoned, as: [WriteIntent].self) ?? [] }
    }

    /// What may be written next. Nothing may be while a write is outstanding.
    func chainPlan(for destination: String) throws -> ChainPlan {
        try queue.sync {
            guard try readMeta(ChainMeta.pending) == nil else { throw ChainError.writeOutstanding }
            return try readPlan(destination)
        }
    }

    /// Whether a new checkpoint has to come before the next journal: an
    /// attempt was abandoned, or the recipient list changed.
    func needsCheckpoint(for destination: String) throws -> Bool {
        try queue.sync {
            guard try readChainPosition().generation != nil else { return false }
            return try readPlan(destination).journal == nil || readMeta(ChainMeta.recipientsDue) != nil
        }
    }

    /// Remember that these recipients need a checkpoint, until one encrypted
    /// to them is confirmed. Does nothing before there's a repository.
    func requireCheckpoint(forRecipients recipients: String) {
        // A failure sticks in `databaseError`, which callers check.
        try? queue.sync {
            let hasPending = try readMeta(ChainMeta.pending) != nil
            guard try readChainPosition().generation != nil || hasPending else { return }
            try writeMeta(ChainMeta.recipientsDue, recipients)
        }
    }

    /// The list may have changed again since a checkpoint was required. The
    /// next one uses the current list, so that's the one it has to match.
    func updateRequiredRecipients(_ recipients: String) {
        // A failure sticks in `databaseError`, which callers check.
        try? queue.sync {
            if try readMeta(ChainMeta.recipientsDue) != nil {
                try writeMeta(ChainMeta.recipientsDue, recipients)
            }
        }
    }

    /// Detach from the repository. Any outstanding write is abandoned, which
    /// is safe because the destination's highest attempt is kept.
    func detachFromRepository() {
        // A failure sticks in `databaseError`, which callers check.
        try? queue.sync {
            try db.transaction { try writeChainPosition(.unattached) }
        }
        outbox.removeAll()
    }

    func checkCanWrite(_ slot: Repo.Slot, base: ChainPosition, destination: String) throws {
        try queue.sync { try requireCanWrite(slot, base: base, destination: destination) }
    }

    /// Record the outstanding write, so that it survives even power loss. Its
    /// bytes must already be in the outbox, and nothing may be sent before
    /// this returns. The rules are enforced here so no caller can skip them.
    func beginWrite(_ intent: WriteIntent) throws {
        try queue.sync {
            try db.durably {
                try db.transaction {
                    try requireCanWrite(intent.slot, base: intent.base, destination: intent.destination)
                    try writeRecord(ChainMeta.pending, intent)
                    try raiseHighestAttempt(intent.destination, to: intent.slot)
                }
            }
        }
    }

    /// Stop waiting for a write that can't be re-sent. Its slot and hash are
    /// kept, in case it lands. The highest attempt already covers its slot, so
    /// the next write has to go past it.
    func abandonWrite(_ intent: WriteIntent) throws {
        try queue.sync {
            try db.durably {
                try db.transaction {
                    guard try readRecord(ChainMeta.pending, as: WriteIntent.self) == intent else {
                        throw ChainError.positionChanged
                    }
                    let others = try readRecord(ChainMeta.abandoned, as: [WriteIntent].self) ?? []
                    try writeRecord(ChainMeta.abandoned, others + [intent])
                    try writeMeta(ChainMeta.pending, nil)
                }
            }
        }
    }

    /// Move past a metadata file now known to be in the bucket. In the same
    /// transaction, mark the rows it contains and remove the ones it purges.
    /// Throws `positionChanged` if the position moved, or if `intent` was
    /// dropped (a reset, take-over or destination change during the write).
    func advanceChain(from base: ChainPosition, to position: ChainPosition,
                      consuming intent: WriteIntent?, journaled: [AssetRecord] = [],
                      purged: [PurgedRow] = []) throws {
        try queue.sync {
            try db.transaction {
                guard try readChainPosition() == base,
                      try readRecord(ChainMeta.pending, as: WriteIntent.self) == intent else {
                    throw ChainError.positionChanged
                }
                for record in journaled { try markJournaledIfUnchanged(record) }
                for row in purged { try removeIfUnchanged(row) }
                let due = try readMeta(ChainMeta.recipientsDue)
                let covered = intent.map { $0.slot.seq == 0 && $0.recipients == due } ?? false
                try writeChainPosition(position)
                if !covered { try writeMeta(ChainMeta.recipientsDue, due) }
            }
        }
    }

    /// Replace this index with a replayed repository and take its position,
    /// all or nothing. A previous writer could still have a request on the way
    /// well ahead of this one, so everything up to `TakeOverMargin` counts as
    /// attempted. The next write here is then a checkpoint that goes past it.
    /// `tempDir` must be for plaintext, so the replayed file can become
    /// unreadable at any point if the phone locks. Its rows are copied into
    /// temporary tables first, where a failure says nothing about this index.
    /// Only then is the index changed, and errors from that do stick.
    /// `onAttached` is for tests.
    func adopt(_ replay: RepositoryReplay.Result, destination: String, tempDir: URL,
               now: Date = Date(), onAttached: () -> Void = {}) throws {
        let copy = tempDir.appendingPathComponent("\(UUID().uuidString).adopt.sqlite")
        defer { try? FileManager.default.removeItem(at: copy) }
        try replay.index.snapshot(to: copy)
        let path = copy.path.replacingOccurrences(of: "'", with: "''")
        let columns = Self.assetColumns
        try queue.sync {
            defer {
                db.exec("DROP TABLE IF EXISTS temp.replayed_assets;")
                db.exec("DROP TABLE IF EXISTS temp.replayed_meta;")
            }
            try db.withoutStickingErrors {
                try db.execThrowing("ATTACH DATABASE '\(path)' AS replayed;")
                defer { db.exec("DETACH DATABASE replayed;") }
                onAttached()
                try db.execThrowing("CREATE TEMP TABLE replayed_assets AS SELECT \(columns) FROM replayed.assets;")
                try db.execThrowing("CREATE TEMP TABLE replayed_meta AS SELECT key, value FROM replayed.meta;")
            }
            try db.durably {
                try db.transaction {
                    try db.execThrowing("DELETE FROM assets;")
                    try db.execThrowing("DELETE FROM meta;")
                    try db.execThrowing("DELETE FROM stored_copies;")
                    try db.execThrowing("DELETE FROM repairs;")
                    try db.execThrowing("DELETE FROM clip_checks;")
                    try db.execThrowing("DELETE FROM sent_blobs;")
                    try db.execThrowing("INSERT INTO assets (\(columns)) SELECT \(columns) FROM temp.replayed_assets;")
                    try db.execThrowing("INSERT INTO meta (key, value) SELECT key, value FROM temp.replayed_meta;")
                    try writeChainPosition(replay.position)
                    if let generation = replay.position.generation {
                        let highest = TakeOverMargin.highestPossibleAttempt(newest: generation, now: now)
                        try raiseHighestAttempt(destination, to: Repo.Slot(gen: highest, seq: 0))
                    }
                }
            }
        }
        outbox.removeAll()
    }

    private static let assetColumns = """
        localIdentifier, uuid, state, mediaType, filename, byteSize, createdAt, uploadedAt, \
        lastError, plaintextHash, ciphertextHash, journaled, deletedAt, localSeen, hidden
        """

    /// The position a checkpoint was built on, as recorded in its snapshot.
    static func positionEmbedded(inSnapshot url: URL) throws -> ChainPosition {
        let snapshot = try SQLiteDatabase(path: url.path)
        let values = Dictionary(try snapshot.query("SELECT key, value FROM meta;", []) {
            ($0.text(0), $0.text(1))
        }, uniquingKeysWith: { first, _ in first })
        return ChainPosition(generation: values[ChainMeta.generation].flatMap(Int.init),
                             nextSeq: values[ChainMeta.nextSeq].flatMap(Int.init) ?? 1,
                             lastHash: values[ChainMeta.lastHash] ?? "")
    }

    /// The given rows that are still tombstones for the same blob, with the
    /// time each was deleted. `cutoff` leaves out later deletions.
    func purgedRows(_ rows: [(id: String, uuid: String)],
                    deletedBy cutoff: Date = .distantFuture) throws -> [PurgedRow] {
        try queue.sync {
            try rows.compactMap { row in
                try db.query("""
                    SELECT deletedAt FROM assets
                    WHERE localIdentifier=? AND uuid=? AND state='deleted' AND deletedAt<=?;
                    """, [.text(row.id), .text(row.uuid), .date(cutoff)]) {
                        PurgedRow(localIdentifier: row.id, uuid: row.uuid, deletedAt: $0.double(0))
                    }.first
            }
        }
    }

    /// Remove a row whose purge is committed, but only if this is still the
    /// same deletion. A photo that came back keeps its row, even if it was
    /// deleted again, but its old tombstone must not reach a checkpoint.
    private func removeIfUnchanged(_ row: PurgedRow) throws {
        for table in ["assets", "stored_copies"] {
            try db.execThrowing("""
                DELETE FROM \(table)
                WHERE localIdentifier=? AND state='deleted' AND uuid=? AND deletedAt=?;
                """, [.text(row.localIdentifier), .text(row.uuid), .double(row.deletedAt)])
        }
    }

    /// Only stamps a row that still says what was journaled. One that changed
    /// mid-flight (deleted, or its blob replaced) keeps journaled=0, so the
    /// new version gets its own entry next flush. The same goes for the
    /// stored copy of a row being repaired, or queued for repair mid-flight.
    private func markJournaledIfUnchanged(_ record: AssetRecord) throws {
        for table in ["assets", "stored_copies"] {
            try db.execThrowing("""
                UPDATE \(table) SET journaled=1
                WHERE localIdentifier=? AND state=? AND uuid=? AND filename=? AND byteSize=?
                  AND plaintextHash IS ? AND ciphertextHash IS ?;
                """,
                [.text(record.localIdentifier), .text(record.state.rawValue), .text(record.uuid),
                 .text(record.filename), .int(record.byteSize),
                 .optText(record.plaintextHash), .optText(record.ciphertextHash)])
        }
    }

    // The helpers below run on `queue`.

    private func readChainPosition() throws -> ChainPosition {
        ChainPosition(generation: try readMeta(ChainMeta.generation).flatMap(Int.init),
                      nextSeq: try readMeta(ChainMeta.nextSeq).flatMap(Int.init) ?? 1,
                      lastHash: try readMeta(ChainMeta.lastHash) ?? "")
    }

    private func writeChainPosition(_ position: ChainPosition) throws {
        try writeMeta(ChainMeta.generation, position.generation.map(String.init))
        try writeMeta(ChainMeta.nextSeq, String(position.nextSeq))
        try writeMeta(ChainMeta.lastHash, position.lastHash)
        for key in ChainMeta.unpublished { try writeMeta(key, nil) }
    }

    private func requireCanWrite(_ slot: Repo.Slot, base: ChainPosition, destination: String) throws {
        guard try readMeta(ChainMeta.pending) == nil else { throw ChainError.writeOutstanding }
        guard try readChainPosition() == base else { throw ChainError.positionChanged }
        guard try readPlan(destination).allows(slot) else { throw ChainError.slotNotAllowed }
    }

    private func readPlan(_ destination: String) throws -> ChainPlan {
        let highest = try db.query(
            "SELECT generation, seq FROM chain_attempts WHERE destination=?;", [.text(destination)]) {
                Repo.Slot(gen: $0.int(0), seq: $0.int(1))
            }.first
        return ChainPlan(position: try readChainPosition(), highestAttempt: highest)
    }

    private func raiseHighestAttempt(_ destination: String, to slot: Repo.Slot) throws {
        try db.execThrowing("""
            INSERT INTO chain_attempts(destination, generation, seq) VALUES(?,?,?)
            ON CONFLICT(destination) DO UPDATE SET generation=excluded.generation, seq=excluded.seq
            WHERE (excluded.generation, excluded.seq) > (generation, seq);
            """, [.text(destination), .int(Int64(slot.gen)), .int(Int64(slot.seq))])
    }

    private func readRecord<T: Decodable>(_ key: String, as type: T.Type) throws -> T? {
        guard let json = try readMeta(key) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        } catch {
            throw ChainError.unreadableRecord
        }
    }

    private func writeRecord<T: Encodable>(_ key: String, _ value: T) throws {
        try writeMeta(key, String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }

    private func readMeta(_ key: String) throws -> String? {
        try db.query("SELECT value FROM meta WHERE key=?;", [.text(key)]) { $0.text(0) }.first
    }

    private func writeMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.execThrowing("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                                [.text(key), .text(value)])
        } else {
            try db.execThrowing("DELETE FROM meta WHERE key=?;", [.text(key)])
        }
    }

    // MARK: Upserts

    /// Save every field, including Hidden. This is for new rows and for
    /// replaying the repository. To save back a row that was read earlier, use
    /// `saveKeepingHidden`.
    func upsert(_ record: AssetRecord) {
        // A failure sticks in `databaseError`, which callers check.
        try? queue.sync { try save(record, onUpdate: ", hidden=excluded.hidden") }
    }

    /// Save back a row that was read earlier, as starting an upload does. A
    /// scan may have changed its Hidden flag since, so an existing row keeps
    /// its own, as it does for `localSeen`. An outdated one could make a photo
    /// in the locked Hidden album look deleted.
    func saveKeepingHidden(_ record: AssetRecord) {
        try? queue.sync { try save(record, onUpdate: "") }
    }

    /// Save a finished upload, which also means it's been seen on this phone.
    /// All or nothing, for the same reason as `recordScan`.
    ///
    /// Neither flag is always the newer one: Reload can bring back an old one
    /// in the row, and a scan can run after the export. So it's hidden if
    /// either says so, and only a scan or replay clears it. If that's wrong,
    /// it only delays noticing a deletion. `record` was read earlier still, so
    /// its flag only counts if there's no row.
    ///
    /// `contentChecked` says the stored file was read back or written by this
    /// upload, so it's known to be good. That ends any repair of this photo
    /// (see "Repairs").
    ///
    /// `movedFrom` is the old name of a file that had to go under a new one,
    /// and `rewroteBlob` says this upload wrote the file (so its ciphertext is
    /// new). Other stored photos with the same content follow, in the same
    /// transaction: once this is recorded, nothing would move them later.
    func recordUpload(_ record: AssetRecord, exportedAsHidden: Bool,
                      contentChecked: Bool = false, movedFrom oldUUID: String? = nil,
                      rewroteBlob: Bool = false) throws {
        var new = record
        new.hidden = record.hidden || exportedAsHidden
        try queue.sync {
            try db.transaction {
                try save(new, onUpdate: exportedAsHidden ? ", hidden=1" : "")
                try setColumn("localSeen", to: 1, for: [record.localIdentifier])
                if let hash = record.plaintextHash, let cipher = record.ciphertextHash {
                    if let oldUUID {
                        try repoint(from: oldUUID, to: record.uuid, plaintextHash: hash, ciphertextHash: cipher,
                                    byteSize: record.byteSize, excluding: record.localIdentifier)
                    }
                    if rewroteBlob {
                        try updateHashes(uuid: record.uuid, plaintextHash: hash, ciphertextHash: cipher,
                                         byteSize: record.byteSize, excluding: record.localIdentifier)
                    }
                }
                if contentChecked {
                    try db.execThrowing("DELETE FROM repairs WHERE localIdentifier=?;",
                                        [.text(record.localIdentifier)])
                    if let hash = record.plaintextHash {
                        try db.execThrowing("DELETE FROM sent_blobs WHERE plaintextHash=?;", [.text(hash)])
                    }
                }
                // From 1.0.4 a clip upload is always the original clip.
                if AssetRecord.isLiveMotion(record.localIdentifier) {
                    try db.execThrowing("""
                        INSERT INTO clip_checks(localIdentifier, checked) VALUES(?, 1)
                        ON CONFLICT(localIdentifier) DO UPDATE SET checked=1;
                        """, [.text(record.localIdentifier)])
                }
            }
        }
    }

    /// Runs on `queue`. `hidden` is never user input.
    private func save(_ record: AssetRecord, onUpdate hidden: String) throws {
        try db.execThrowing("""
            INSERT INTO assets
                (localIdentifier, uuid, state, mediaType, filename, byteSize, createdAt, uploadedAt, lastError, plaintextHash, ciphertextHash, journaled, hidden)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(localIdentifier) DO UPDATE SET
                uuid=excluded.uuid, state=excluded.state, mediaType=excluded.mediaType,
                filename=excluded.filename, byteSize=excluded.byteSize, createdAt=excluded.createdAt,
                uploadedAt=excluded.uploadedAt, lastError=excluded.lastError,
                plaintextHash=excluded.plaintextHash, ciphertextHash=excluded.ciphertextHash,
                journaled=excluded.journaled\(hidden);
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

    // MARK: Stored copies

    // While a stored photo is being repaired or uploaded again, its row says
    // pending, uploading, failed or skipped, and restore scripts ignore those.
    // `stored_copies` keeps what the row said when it was last uploaded or
    // deleted, and checkpoints use that instead. The copy is dropped once the
    // row is settled again. Triggers maintain it, so no change of state can
    // miss it. They're temporary: they exist only on this connection, never
    // in the file, so they can't get into a checkpoint.

    private static let settled = "('uploaded', 'deleted')"

    private func createStoredCopies() throws {
        let columns = Self.assetColumns
        try db.transaction {
            let exists = db.scalarInt(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='stored_copies';") > 0
            if !exists {
                try db.execThrowing("CREATE TABLE stored_copies AS SELECT \(columns) FROM assets WHERE 0;")
                try db.execThrowing("CREATE UNIQUE INDEX idx_stored_copies ON stored_copies(localIdentifier);")
            }
        }
        let old = columns.split(separator: ",")
            .map { "OLD.\($0.trimmingCharacters(in: .whitespaces))" }.joined(separator: ", ")
        try db.execThrowing("""
            CREATE TEMP TRIGGER keep_stored_copy AFTER UPDATE ON main.assets
            WHEN OLD.state IN \(Self.settled) AND NEW.state NOT IN \(Self.settled) BEGIN
                INSERT OR REPLACE INTO stored_copies (\(columns)) VALUES (\(old));
            END;
            """)
        try db.execThrowing("""
            CREATE TEMP TRIGGER drop_stored_copy AFTER UPDATE ON main.assets
            WHEN NEW.state IN \(Self.settled) BEGIN
                DELETE FROM stored_copies WHERE localIdentifier=NEW.localIdentifier;
            END;
            """)
        try db.execThrowing("""
            CREATE TEMP TRIGGER remove_stored_copy AFTER DELETE ON main.assets BEGIN
                DELETE FROM stored_copies WHERE localIdentifier=OLD.localIdentifier;
            END;
            """)
    }

    /// SQL that puts stored copies back into `schema`'s assets. The Hidden
    /// flag and "seen on this phone" aren't part of the copy, so they stay
    /// up to date.
    private static func useStoredCopies(in schema: String, where condition: String = "1") -> String {
        let restored = """
            uuid, state, mediaType, filename, byteSize, createdAt, uploadedAt, \
            lastError, plaintextHash, ciphertextHash, journaled, deletedAt
            """
        return """
            UPDATE \(schema).assets SET (\(restored)) =
                (SELECT \(restored) FROM \(schema).stored_copies AS stored
                 WHERE stored.localIdentifier = assets.localIdentifier)
            WHERE localIdentifier IN (SELECT localIdentifier FROM \(schema).stored_copies)
              AND \(condition);
            """
    }

    // Rows that were already being repaired in an older version have no copy.
    // `journaled` says they were committed somewhere, but not where: 0.2.6
    // kept it on these rows when the destination changed. So they stay
    // unconfirmed until their file is found at the current destination. Until
    // then they aren't listed as stored, stay queued, and can't be dropped.
    // Rows from this version always have a copy while `journaled` is set, and
    // starting at a new destination clears it, so nothing else matches.

    private static let unconfirmed = """
        state NOT IN \(settled) AND journaled=1 AND uuid != ''
        AND localIdentifier NOT IN (SELECT localIdentifier FROM stored_copies)
        """

    /// Rows whose files still have to be looked for (see above).
    func unconfirmedRecords() throws -> [AssetRecord] {
        try queue.sync {
            try db.query("SELECT \(Self.assetColumns) FROM assets WHERE \(Self.unconfirmed);", [], Self.mapRow)
        }
    }

    /// Record whether an unconfirmed row's file is at the current destination.
    /// The row stays in the queue either way, so a file that's there but
    /// damaged still gets repaired. Throws if the destination or position has
    /// changed since `base` was read. A row that has changed is left alone.
    func confirm(_ record: AssetRecord, isStored: Bool, at base: ChainPosition) throws {
        let columns = Self.assetColumns
        let row = "localIdentifier=? AND uuid=? AND \(Self.unconfirmed)"
        let values: [SQLiteDatabase.SQLiteValue] = [.text(record.localIdentifier), .text(record.uuid)]
        try queue.sync {
            try db.transaction {
                guard base.generation != nil, try readChainPosition() == base else {
                    throw ChainError.positionChanged
                }
                guard isStored else {
                    try db.execThrowing("UPDATE assets SET journaled=0 WHERE \(row);", values)
                    return
                }
                try db.execThrowing("""
                    INSERT INTO stored_copies (\(columns)) SELECT \(columns) FROM assets WHERE \(row);
                    """, values)
                // In 0.2.6, only uploaded rows could be queued for repair. An
                // unsettled copy can only be one just added above.
                try db.execThrowing("""
                    UPDATE stored_copies SET state='uploaded', lastError=NULL
                    WHERE localIdentifier=? AND state NOT IN \(Self.settled);
                    """, [.text(record.localIdentifier)])
            }
        }
    }

    /// Whether this photo is stored, or might be. If so, its row mustn't be
    /// dropped.
    func mayBeStored(_ localIdentifier: String) -> Bool {
        hasStoredCopy(localIdentifier) || queue.sync {
            db.scalarInt("SELECT COUNT(*) FROM assets WHERE localIdentifier=? AND \(Self.unconfirmed);",
                         [.text(localIdentifier)]) > 0
        }
    }

    /// Whether storage should hold this photo, even if it's being repaired.
    func hasStoredCopy(_ localIdentifier: String) -> Bool {
        queue.sync {
            db.scalarInt("""
                SELECT EXISTS(SELECT 1 FROM assets WHERE localIdentifier=?1 AND state IN \(Self.settled))
                    OR EXISTS(SELECT 1 FROM stored_copies WHERE localIdentifier=?1);
                """, [.text(localIdentifier)]) == 1
        }
    }

    /// Photos the index says are stored at its destination, including ones
    /// being repaired.
    func storedPhotoCount() -> Int {
        queue.sync {
            Int(db.scalarInt("""
                SELECT (SELECT COUNT(*) FROM assets WHERE state='uploaded')
                     + (SELECT COUNT(*) FROM stored_copies WHERE state='uploaded');
                """))
        }
    }

    // MARK: Repairs

    // Verify queues a photo whose stored file is missing or the wrong size,
    // and the file mustn't be trusted again until it's been checked or
    // replaced. Up to 1.0.3 the only record of that was the row's last error,
    // which parking, skipping and requeueing overwrite, and then a HEAD
    // request alone could accept the bad file. `repairs` keeps it until an
    // upload checks the content. It never goes into a checkpoint.

    private func createRepairs() throws {
        let exists = db.scalarInt(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='repairs';") > 0
        if !exists {
            try db.transaction {
                try db.execThrowing("CREATE TABLE repairs (localIdentifier TEXT PRIMARY KEY);")
                try db.execThrowing("""
                    INSERT OR IGNORE INTO repairs
                    SELECT localIdentifier FROM assets WHERE lastError LIKE 'Verify:%';
                    """)
            }
        }
        try db.execThrowing("""
            CREATE TEMP TRIGGER remove_repair AFTER DELETE ON main.assets BEGIN
                DELETE FROM repairs WHERE localIdentifier=OLD.localIdentifier;
            END;
            """)
    }

    /// Queue a photo whose stored file Verify found missing or wrong.
    func requeueForRepair(_ localIdentifier: String, reason: String) {
        try? queue.sync {
            try db.transaction {
                try db.execThrowing("UPDATE assets SET state='pending', lastError=? WHERE localIdentifier=?;",
                                    [.text(reason), .text(localIdentifier)])
                try db.execThrowing("INSERT OR IGNORE INTO repairs(localIdentifier) VALUES(?);",
                                    [.text(localIdentifier)])
            }
        }
    }

    /// Whether this photo's stored file has to be checked before it's trusted.
    /// Rows marked by a version before 1.0.4 since this one was installed
    /// only have the old marker.
    func needsRepair(_ localIdentifier: String) -> Bool {
        queue.sync {
            db.scalarInt("""
                SELECT EXISTS(SELECT 1 FROM repairs WHERE localIdentifier=?1)
                    OR EXISTS(SELECT 1 FROM assets WHERE localIdentifier=?1 AND lastError LIKE 'Verify:%');
                """, [.text(localIdentifier)]) == 1
        }
    }

    /// An upload just checked or stored a good file. Other photos with the
    /// same content that are queued for repair use it too, instead of each
    /// storing another copy (on storage that won't overwrite, a phone without
    /// its private key can't check the file under the old name, and would run
    /// out of names). Called while the upload still holds the gate for this
    /// content, so none of them can start on the old state meanwhile. Each
    /// stays queued, and its upload then finds this file in place.
    func settleRepairs(sharing stored: BlobStore.Stored, excluding localIdentifier: String) {
        guard let ciphertextHash = stored.ciphertextHash else { return }
        try? queue.sync {
            try db.transaction {
                let twins = """
                    plaintextHash=?1 AND localIdentifier != ?2 AND state NOT IN \(Self.settled)
                    AND (localIdentifier IN (SELECT localIdentifier FROM repairs) OR lastError LIKE 'Verify:%')
                    """
                let waiting = try db.query("SELECT localIdentifier FROM assets WHERE \(twins);",
                                           [.text(stored.plaintextHash), .text(localIdentifier)]) { $0.text(0) }
                for id in waiting {
                    try db.execThrowing("""
                        UPDATE assets SET uuid=?, byteSize=?, ciphertextHash=?,
                            lastError='Same content as a file just checked'
                        WHERE localIdentifier=?;
                        """, [.text(stored.uuid), .int(stored.encryptedBytes), .text(ciphertextHash), .text(id)])
                    // What checkpoints, deletion and return use must move in
                    // the same step. If the app is killed before the engine's
                    // own follow-up, nothing may still point at the bad file
                    // once the flag is gone.
                    try db.execThrowing("""
                        UPDATE stored_copies SET uuid=?, byteSize=?, plaintextHash=?, ciphertextHash=?,
                            journaled=0
                        WHERE localIdentifier=?;
                        """, [.text(stored.uuid), .int(stored.encryptedBytes), .text(stored.plaintextHash),
                              .text(ciphertextHash), .text(id)])
                    try db.execThrowing("DELETE FROM repairs WHERE localIdentifier=?;", [.text(id)])
                }
            }
        }
    }

    /// Saved, durably, before a file is sent under another name because the
    /// usual one holds a bad file that can't be replaced. If the app is killed
    /// before the upload is recorded, the next try finds that copy and, by
    /// this hash, knows it's its own, even on a phone without its private key.
    /// Otherwise each try would need another name, and they run out. Dropped
    /// once an upload of the same content is recorded.
    func rememberSentBlob(key: String, plaintextHash: String, ciphertextHash: String) throws {
        try queue.sync {
            try db.durably {
                try db.execThrowing("""
                    INSERT OR IGNORE INTO sent_blobs(key, plaintextHash, ciphertextHash) VALUES(?,?,?);
                    """, [.text(key), .text(plaintextHash), .text(ciphertextHash)])
            }
        }
    }

    func sentBlobHashes(key: String, plaintextHash: String) -> Set<String> {
        queue.sync {
            Set((try? db.query("SELECT ciphertextHash FROM sent_blobs WHERE key=? AND plaintextHash=?;",
                               [.text(key), .text(plaintextHash)]) { $0.text(0) }) ?? [])
        }
    }

    /// What the index says about a photo's file right now, for an upload
    /// that may have waited behind another with the same content.
    func blobState(_ localIdentifier: String) -> BlobStore.Current? {
        guard let record = record(for: localIdentifier) else { return nil }
        return BlobStore.Current(uuid: record.uuid, plaintextHash: record.plaintextHash,
                                 ciphertextHash: record.ciphertextHash,
                                 needsRepair: needsRepair(localIdentifier))
    }

    // MARK: Original Live Photo clips

    // Up to 1.0.3, an edited Live Photo's clip was backed up as edited, not
    // as the original (see `OriginalClips`). `clip_checks` marks the clip
    // rows known to hold the original (`checked`): every clip uploaded since,
    // and every older one that has been checked. For the others it keeps when
    // the check last looked at them, so each run starts with those it hasn't
    // tried for longest, and ones that keep failing can't take every turn. It
    // never goes into a checkpoint.

    private func createClipChecks() throws {
        try db.execThrowing("""
            CREATE TABLE IF NOT EXISTS clip_checks (
                localIdentifier TEXT PRIMARY KEY, checked INTEGER NOT NULL DEFAULT 1, attemptedAt REAL
            );
            """)
        // Earlier builds of this version had only the identifier, for checked
        // clips. Each column is checked for and added on its own, in one
        // transaction, so a table left halfway is completed too.
        try db.transaction {
            for (column, definition) in [("checked", "INTEGER NOT NULL DEFAULT 1"), ("attemptedAt", "REAL")]
            where db.scalarInt("SELECT COUNT(*) FROM pragma_table_info('clip_checks') WHERE name=?;",
                               [.text(column)]) == 0 {
                try db.execThrowing("ALTER TABLE clip_checks ADD COLUMN \(column) \(definition);")
            }
        }
        try db.execThrowing("""
            CREATE TEMP TRIGGER remove_clip_check AFTER DELETE ON main.assets BEGIN
                DELETE FROM clip_checks WHERE localIdentifier=OLD.localIdentifier;
            END;
            """)
    }

    /// Stored clips not yet known to hold the original: never tried first,
    /// then the one tried longest ago.
    func uncheckedClips() -> [AssetRecord] {
        queue.sync {
            (try? db.query("""
                SELECT assets.* FROM assets LEFT JOIN clip_checks AS c USING (localIdentifier)
                WHERE assets.state='uploaded' AND assets.localIdentifier LIKE '%' || ?
                  AND COALESCE(c.checked, 0)=0
                ORDER BY c.attemptedAt IS NOT NULL, c.attemptedAt, assets.rowid;
                """, [.text(AssetRecord.liveMotionSuffix)], Self.mapRow)) ?? []
        }
    }

    func markClipChecked(_ localIdentifier: String) {
        queue.sync {
            db.exec("""
                INSERT INTO clip_checks(localIdentifier, checked) VALUES(?, 1)
                ON CONFLICT(localIdentifier) DO UPDATE SET checked=1;
                """, [.text(localIdentifier)])
        }
    }

    /// The check looked at this clip now, whatever it decided.
    func noteClipAttempt(_ localIdentifier: String, at date: Date) {
        queue.sync {
            db.exec("""
                INSERT INTO clip_checks(localIdentifier, checked, attemptedAt) VALUES(?, 0, ?)
                ON CONFLICT(localIdentifier) DO UPDATE SET attemptedAt=excluded.attemptedAt;
                """, [.text(localIdentifier), .date(date)])
        }
    }

    /// Whether the check queued this clip and it hasn't been uploaded yet.
    func isQueuedByTheCheck(_ localIdentifier: String) -> Bool {
        queue.sync {
            db.scalarInt("""
                SELECT COUNT(*) FROM assets JOIN clip_checks AS c USING (localIdentifier)
                WHERE assets.localIdentifier=? AND assets.state IN ('pending', 'failed')
                  AND c.checked=0 AND c.attemptedAt IS NOT NULL;
                """, [.text(localIdentifier)]) > 0
        }
    }

    /// Clips the check queued that haven't been uploaded yet.
    func clipsQueuedByTheCheck() -> [String] {
        queue.sync {
            (try? db.query("""
                SELECT assets.localIdentifier FROM assets JOIN clip_checks AS c USING (localIdentifier)
                WHERE assets.state IN ('pending', 'failed') AND c.checked=0 AND c.attemptedAt IS NOT NULL;
                """, []) { $0.text(0) }) ?? []
        }
    }

    // MARK: Journal bookkeeping

    /// Rows whose latest change hasn't been committed to a bucket journal
    /// yet. For one being repaired, that's a change to its stored copy (a
    /// shared file that moved, say), never the state of the repair.
    func unjournaledRecords() -> [AssetRecord] {
        let copied = Self.assetColumns.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { ["localSeen", "hidden"].contains($0) ? "assets.\($0)" : "stored.\($0)" }
            .joined(separator: ", ")
        return queue.sync {
            (try? db.query("""
                SELECT \(Self.assetColumns) FROM assets WHERE journaled=0 AND state IN \(Self.settled)
                UNION ALL
                SELECT \(copied) FROM stored_copies AS stored
                    JOIN assets ON assets.localIdentifier = stored.localIdentifier
                    WHERE stored.journaled=0
                ORDER BY uploadedAt;
                """, [], Self.mapRow)) ?? []
        }
    }

    func markJournaled(_ localIdentifiers: [String]) {
        queue.sync {
            for id in localIdentifiers {
                db.exec("UPDATE assets SET journaled=1 WHERE localIdentifier=?;", [.text(id)])
            }
        }
    }

    func unjournaledCount() -> Int {
        queue.sync {
            Int(db.scalarInt("""
                SELECT (SELECT COUNT(*) FROM assets WHERE journaled=0 AND state IN \(Self.settled))
                     + (SELECT COUNT(*) FROM stored_copies WHERE journaled=0);
                """))
        }
    }

    /// Every blob UUID any row still references (uploaded, deleted-but-
    /// unpurged, or in flight) — the complement of "orphan" for Verify.
    func referencedUUIDs() -> Set<String> {
        queue.sync {
            Set((try? db.query("""
                SELECT uuid FROM assets WHERE uuid != ''
                UNION SELECT uuid FROM stored_copies WHERE uuid != '';
                """, []) { $0.text(0) }) ?? [])
        }
    }

    /// True when any row OUTSIDE `excluding` still points at this blob — live
    /// twins AND tombstones still inside their grace window (both restorable,
    /// both need the blob). With content addressing, identical files share one
    /// blob; a purge may only delete it when no reference outside the current
    /// purge batch remains.
    func blobReferencedOutside(_ uuid: String, excluding ids: Set<String>) -> Bool {
        queue.sync {
            // If this can't be read, keep the blob.
            guard let refs = try? db.query("""
                SELECT localIdentifier FROM assets WHERE uuid=?1
                UNION SELECT localIdentifier FROM stored_copies WHERE uuid=?1;
                """, [.text(uuid)], { $0.text(0) }) else { return true }
            return refs.contains { !ids.contains($0) }
        }
    }

    /// A shared blob was re-uploaded (verify repair): keep every referencing
    /// row's stored hashes/size in sync with the new ciphertext, and re-journal
    /// them so the repository metadata follows.
    func updateTwinHashes(uuid: String, plaintextHash: String, ciphertextHash: String,
                          byteSize: Int64, excluding localIdentifier: String) {
        try? queue.sync {
            try updateHashes(uuid: uuid, plaintextHash: plaintextHash, ciphertextHash: ciphertextHash,
                             byteSize: byteSize, excluding: localIdentifier)
        }
    }

    /// Runs on `queue`. A failure sticks in `databaseError`.
    private func updateHashes(uuid: String, plaintextHash: String, ciphertextHash: String,
                              byteSize: Int64, excluding localIdentifier: String) throws {
        for table in ["assets", "stored_copies"] {
            try db.execThrowing("""
                UPDATE \(table) SET plaintextHash=?, ciphertextHash=?, byteSize=?, journaled=0
                WHERE uuid=? AND localIdentifier != ? AND state IN \(Self.settled);
                """,
                [.text(plaintextHash), .text(ciphertextHash), .int(byteSize),
                 .text(uuid), .text(localIdentifier)])
        }
    }

    /// Content had to move to another blob name because its old address holds
    /// an unusable object that can't be replaced. Every settled row with the
    /// same content follows it, and is re-journaled. Rows still queued find
    /// the new blob themselves when they're processed, but until then their
    /// stored copies follow it too.
    func repointTwins(from oldUUID: String, to newUUID: String, plaintextHash: String,
                      ciphertextHash: String, byteSize: Int64,
                      excluding localIdentifier: String) {
        try? queue.sync {
            try repoint(from: oldUUID, to: newUUID, plaintextHash: plaintextHash,
                        ciphertextHash: ciphertextHash, byteSize: byteSize, excluding: localIdentifier)
        }
    }

    /// Runs on `queue`. A failure sticks in `databaseError`.
    private func repoint(from oldUUID: String, to newUUID: String, plaintextHash: String,
                         ciphertextHash: String, byteSize: Int64,
                         excluding localIdentifier: String) throws {
        for table in ["assets", "stored_copies"] {
            try db.execThrowing("""
                UPDATE \(table) SET uuid=?, plaintextHash=?, ciphertextHash=?, byteSize=?, journaled=0
                WHERE uuid=? AND localIdentifier != ? AND state IN \(Self.settled)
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

    // `localSeen` means a row was seen in THIS phone's photo library, or
    // uploaded from it. Absence-from-library may only tombstone those rows —
    // ones imported from another install's repository must never read as
    // "deleted" just because this phone never had them.

    /// Save what a scan saw, all or nothing. Deletion checks trust a row that
    /// has been seen and isn't hidden, so neither may be saved without the
    /// other. If this throws, deletions mustn't be checked.
    func recordScan(seen: [String], hidden: [String], visible: [String]) throws {
        try queue.sync {
            try db.transaction {
                try setColumn("hidden", to: 1, for: hidden)
                try setColumn("hidden", to: 0, for: visible)
                try setColumn("localSeen", to: 1, for: seen)
            }
        }
    }

    /// In batches, because SQLite limits the values in one statement. Runs on
    /// `queue`. `column` is never user input.
    private func setColumn(_ column: String, to value: Int, for localIdentifiers: [String]) throws {
        for start in stride(from: 0, to: localIdentifiers.count, by: 500) {
            let batch = localIdentifiers[start..<min(start + 500, localIdentifiers.count)]
            let marks = batch.map { _ in "?" }.joined(separator: ",")
            try db.execThrowing("""
                UPDATE assets SET \(column)=\(value)
                WHERE \(column) != \(value) AND localIdentifier IN (\(marks));
                """, batch.map { .text($0) })
        }
    }

    /// Uploaded rows (including ones being repaired) that this phone has
    /// actually seen locally — the only rows deletion reconciliation may
    /// tombstone. Hidden rows are exempt: a hidden
    /// item vanishing from fetches usually means the Hidden album's Face ID
    /// lock came back on, not deletion — never tombstone on that signal.
    func locallySeenUploadedPairs() -> [(id: String, uuid: String)] {
        queue.sync {
            (try? db.query("""
                SELECT localIdentifier, uuid FROM assets
                WHERE localSeen=1 AND hidden=0 AND (state='uploaded'
                    OR localIdentifier IN (SELECT localIdentifier FROM stored_copies));
                """, []) {
                (id: $0.text(0), uuid: $0.text(1))
            }) ?? []
        }
    }

    // MARK: State transitions

    /// Tombstone a photo. One being repaired becomes a tombstone for what's
    /// stored, not for whatever the repair had got to.
    func markDeleted(_ localIdentifier: String, at date: Date) {
        // A failure sticks in `databaseError`, which callers check.
        try? queue.sync {
            try db.transaction {
                let wasDeleted = db.scalarInt(
                    "SELECT COUNT(*) FROM assets WHERE localIdentifier=? AND state='deleted';",
                    [.text(localIdentifier)]) > 0
                if wasDeleted { return }
                try db.execThrowing(Self.useStoredCopies(in: "main", where: "localIdentifier=?"),
                                    [.text(localIdentifier)])
                try db.execThrowing(
                    "UPDATE assets SET state='deleted', deletedAt=?, journaled=0 WHERE localIdentifier=?;",
                    [.date(date), .text(localIdentifier)])
            }
        }
    }

    private static let purgeStarted = "Purge started"

    /// Call before deleting these tombstones' blobs. If one reappears before
    /// its purge is journaled, its blob may be gone, so it must be stored again.
    func markPurgeStarted(_ localIdentifiers: [String]) {
        queue.sync {
            for id in localIdentifiers {
                db.exec("UPDATE assets SET lastError=? WHERE localIdentifier=? AND state='deleted';",
                        [.text(Self.purgeStarted), .text(id)])
            }
        }
    }

    /// A tombstoned asset is back. It counts as backed up again, unless its
    /// blob may have been deleted, or Verify found it bad. Then it's queued,
    /// and the upload checks whatever storage still has.
    func resurrect(_ localIdentifier: String) {
        queue.sync {
            db.exec("""
                UPDATE assets SET state=CASE
                        WHEN lastError=? OR localIdentifier IN (SELECT localIdentifier FROM repairs)
                        THEN 'pending' ELSE 'uploaded' END,
                    deletedAt=NULL, journaled=0
                WHERE localIdentifier=? AND state='deleted';
                """, [.text(Self.purgeStarted), .text(localIdentifier)])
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

    /// Destination changed to a fresh location: every stored file the index
    /// knows about lives elsewhere. Requeue uploads and forget tombstones and
    /// stored copies, so the new repository is built from actual uploads, not
    /// inherited claims. Returns how many uploads were requeued.
    @discardableResult
    func startFreshDestination() throws -> Int {
        try queue.sync {
            try db.transaction {
                let uploads = Int(db.scalarInt("SELECT COUNT(*) FROM assets WHERE state='uploaded';"))
                try db.execThrowing("DELETE FROM assets WHERE state='deleted';")
                try db.execThrowing("UPDATE assets SET state='pending', lastError='Destination changed' WHERE state='uploaded';")
                try db.execThrowing("UPDATE assets SET journaled=0;")
                try db.execThrowing("DELETE FROM stored_copies;")
                try db.execThrowing("DELETE FROM repairs;")
                try db.execThrowing("DELETE FROM clip_checks;")
                try db.execThrowing("DELETE FROM sent_blobs;")
                return uploads
            }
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

    /// Put a row back in the queue as it was, because the phone locked. Keeps
    /// any Verify marker.
    func postpone(_ localIdentifier: String, lastError: String?) {
        queue.sync {
            db.exec("UPDATE assets SET state='pending', lastError=? WHERE localIdentifier=?;",
                    [.optText(lastError), .text(localIdentifier)])
        }
    }

    // MARK: Multipart uploads to clean up

    /// Saved before the first part is sent, so it survives the app being killed.
    func recordUpload(_ upload: MultipartRecord) throws {
        try recordUpload(upload, at: Date())
    }

    /// `now` is for tests.
    ///
    /// Each kind of row has its own limit. Rows that never sent Complete can't
    /// push out the ones that protect stored files. The reverse matters too: a
    /// file's row is what stops it starting another upload on every run. Each
    /// limit is what versions up to 1.0.2 used for all rows, so this normally
    /// keeps every row they would. Near the limit, it might not if the clock
    /// goes back or `markMayComplete` puts a row back. Only adding a row
    /// removes others, and never the one just added.
    func recordUpload(_ upload: MultipartRecord, at now: Date) throws {
        try queue.sync {
            try db.durably {
                // Not REPLACE, which would lose the mark if a server reuses an ID.
                try db.execThrowing("""
                    INSERT INTO multipart_uploads(uploadID, destination, key, startedAt, mayComplete)
                    VALUES(?,?,?,?,0)
                    ON CONFLICT(destination, key, uploadID)
                    DO UPDATE SET startedAt=excluded.startedAt, refusals=0;
                    """, [.text(upload.uploadID), .text(upload.destination), .text(upload.key), .date(now)])
                for mark in ["mayComplete=0", "mayComplete<>0"] {
                    try db.execThrowing("""
                        DELETE FROM multipart_uploads
                        WHERE \(mark) AND rowid NOT IN
                            (SELECT rowid FROM multipart_uploads WHERE \(mark)
                             ORDER BY (destination=? AND key=? AND uploadID=?) DESC,
                                      startedAt DESC, rowid DESC LIMIT ?);
                        """, Self.match(upload) + [.int(Int64(MultipartRecord.maximumKept))])
                }
            }
        }
    }

    /// Puts the row back if it has been removed to make room. Nothing is
    /// removed here, as that could be another row with this mark. There can
    /// be slightly more than the limit until the next upload is recorded.
    func markMayComplete(_ upload: MultipartRecord) throws {
        try queue.sync {
            // Must stay `durably`. Complete is sent as soon as this returns. If a
            // power cut lost the mark, the row would say Complete was never
            // sent, and a later run could send a PUT while storage was still
            // putting the earlier upload together. No test catches a plain write.
            try db.durably {
                try db.execThrowing("""
                    INSERT INTO multipart_uploads(uploadID, destination, key, startedAt, mayComplete)
                    VALUES(?,?,?,?,1)
                    ON CONFLICT(destination, key, uploadID) DO UPDATE SET mayComplete=1;
                    """, [.text(upload.uploadID), .text(upload.destination), .text(upload.key), .date(Date())])
            }
        }
    }

    /// Counts a row that says so. A failed read counts as 0, so it can't be
    /// mistaken for one.
    func neverSentComplete(_ upload: MultipartRecord) -> Bool {
        queue.sync {
            db.scalarInt("""
                SELECT COUNT(*) FROM multipart_uploads
                WHERE destination=? AND key=? AND uploadID=? AND mayComplete=0;
                """, Self.match(upload)) == 1
        }
    }

    /// Values for "destination=? AND key=? AND uploadID=?".
    private static func match(_ upload: MultipartRecord) -> [SQLiteDatabase.SQLiteValue] {
        [.text(upload.destination), .text(upload.key), .text(upload.uploadID)]
    }

    /// Uploads to one destination, optionally just for one key.
    func recordedUploads(destination: String, key: String? = nil) -> [MultipartRecord] {
        queue.sync {
            let all = (try? db.query(
                "SELECT destination, key, uploadID FROM multipart_uploads WHERE destination=? ORDER BY startedAt;",
                [.text(destination)]) {
                    MultipartRecord(destination: $0.text(0), key: $0.text(1), uploadID: $0.text(2))
                }) ?? []
            return key.map { key in all.filter { $0.key == key } } ?? all
        }
    }

    func forgetUpload(_ upload: MultipartRecord) {
        queue.sync {
            db.exec("DELETE FROM multipart_uploads WHERE destination=? AND key=? AND uploadID=?;",
                    [.text(upload.destination), .text(upload.key), .text(upload.uploadID)])
        }
    }

    /// Append-only keys may never be allowed to abort, so stop asking in the end.
    func noteAbortRefused(_ upload: MultipartRecord) {
        queue.sync {
            let match: [SQLiteDatabase.SQLiteValue] =
                [.text(upload.destination), .text(upload.key), .text(upload.uploadID)]
            db.exec("UPDATE multipart_uploads SET refusals=refusals+1 WHERE destination=? AND key=? AND uploadID=?;", match)
            db.exec("DELETE FROM multipart_uploads WHERE refusals >= ? AND destination=? AND key=? AND uploadID=?;",
                    [.int(Int64(MultipartRecord.maximumRefusals))] + match)
        }
    }

    // MARK: Aggregates & queries (cache reads)

    struct Counts {
        var total = 0
        var uploaded = 0
        var pending = 0
        var failed = 0
        /// Uploaded, but not yet in a journal, so a restore can't find them.
        var unrecorded = 0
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
            c.unrecorded = Int(db.scalarInt("""
                SELECT (SELECT COUNT(*) FROM assets WHERE journaled=0 AND state IN \(Self.settled))
                     + (SELECT COUNT(*) FROM stored_copies WHERE journaled=0);
                """))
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
            try db.transaction {
                try db.execThrowing("DELETE FROM assets;")
                try db.execThrowing("DELETE FROM meta;")
                try db.execThrowing("DELETE FROM stored_copies;")
                try db.execThrowing("DELETE FROM repairs;")
                try db.execThrowing("DELETE FROM clip_checks;")
                try db.execThrowing("DELETE FROM sent_blobs;")
            }
            db.clearErrorAfterSuccessfulReset()
            outbox.removeAll()
        }
    }

    // MARK: Snapshot (checkpoint) export / import

    /// Write a consistent snapshot of this database to `url` (VACUUM INTO).
    /// The encrypted result IS the checkpoint — local cache and checkpoint
    /// share one schema by construction. Records that only matter on this
    /// phone are removed from the copy, and overwritten rather than just
    /// unlinked. That also keeps the checkpoint format unchanged. Rows being
    /// repaired go in as they were last stored (see "Stored copies").
    func snapshot(to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let path = url.path.replacingOccurrences(of: "'", with: "''")
        try queue.sync {
            try db.withoutStickingErrors {
                try db.execThrowing("VACUUM INTO '\(path)';")
                try db.execThrowing("ATTACH DATABASE '\(path)' AS snapshot;")
                defer { db.exec("DETACH DATABASE snapshot;") }
                try db.execThrowing("PRAGMA snapshot.secure_delete = ON;")
                try db.execThrowing(Self.useStoredCopies(in: "snapshot"))
                for key in ChainMeta.unpublished {
                    try db.execThrowing("DELETE FROM snapshot.meta WHERE key=?;", [.text(key)])
                }
                for table in Self.unpublishedTables {
                    try db.execThrowing("DROP TABLE IF EXISTS snapshot.\(table);")
                }
            }
        }
    }

    /// Replace this database's contents with a decrypted checkpoint snapshot.
    /// Repository-level meta (the blob salt) imports; writer-position meta
    /// does not — the caller re-derives its own position from the replay. A
    /// checkpoint embeds the snapshotting device's (stale) position; importing
    /// that would let a half-finished reload silently fork the chain.
    func importSnapshot(from url: URL) throws {
        let snap = try SQLiteDatabase(path: url.path)
        let rows = try snap.query("SELECT * FROM assets;", [], Self.mapRow)
        let metaRows: [(String, String)] = try snap.query("SELECT key, value FROM meta;", []) {
            ($0.text(0), $0.text(1))
        }
        // A tombstone keeps the time it was deleted. Without it, the grace
        // period never ends, so it could never be cleaned up.
        let deletions: [(String, Double)] = try snap.query(
            "SELECT localIdentifier, deletedAt FROM assets WHERE deletedAt IS NOT NULL;", []) {
                ($0.text(0), $0.double(1))
            }
        queue.sync {
            db.exec("DELETE FROM assets;")
            db.exec("DELETE FROM meta;")
        }
        for r in rows { upsert(r) }
        queue.sync {
            for (id, deletedAt) in deletions {
                db.exec("UPDATE assets SET deletedAt=? WHERE localIdentifier=?;", [.double(deletedAt), .text(id)])
            }
        }
        for (k, v) in metaRows where !ChainMeta.writerLocal.contains(k) { setMeta(k, v) }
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
                // A deletion can be the first entry for a photo (deleted
                // before its upload was committed), and can follow its file to
                // a new name (a shared file repaired under another name). So
                // the entry is applied like an add, as a tombstone.
                guard let id = e.localIdentifier else { break }
                let deletedAt = iso.date(from: e.at) ?? Date()
                if var rec = record(for: id) {
                    if !e.uuid.isEmpty { rec.uuid = e.uuid }
                    if let filename = e.filename { rec.filename = filename }
                    if let size = e.size { rec.byteSize = size }
                    if let hash = e.plaintextHash { rec.plaintextHash = hash }
                    if let hash = e.ciphertextHash { rec.ciphertextHash = hash }
                    saveKeepingHidden(rec)
                    markDeleted(id, at: deletedAt)
                } else {
                    upsert(AssetRecord(
                        localIdentifier: id,
                        uuid: e.uuid,
                        state: .deleted,
                        mediaType: AssetRecord.MediaType(rawValue: e.mediaType ?? "") ?? .other,
                        filename: e.filename ?? "",
                        byteSize: e.size ?? 0,
                        createdAt: e.createdAt.flatMap { iso.date(from: $0) },
                        uploadedAt: nil,
                        lastError: nil,
                        plaintextHash: e.plaintextHash,
                        ciphertextHash: e.ciphertextHash,
                        journaled: true,
                        hidden: e.hidden ?? false))
                    queue.sync {
                        db.exec("UPDATE assets SET deletedAt=? WHERE localIdentifier=?;",
                                [.date(deletedAt), .text(id)])
                    }
                }
                markJournaled([id])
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

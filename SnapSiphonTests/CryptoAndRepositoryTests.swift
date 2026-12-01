import XCTest
@testable import SnapSiphon

final class CryptoAndRepositoryTests: XCTestCase {
    func testAgeRoundTripsChunkBoundariesAndRejectsTampering() throws {
        let identity = Age.Identity()
        let sizes = [0, 1, 65_535, 65_536, 65_537, 131_072]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("age-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for size in sizes {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            let ciphertext = try Age.encrypt(plaintext, to: [identity.recipient])
            let encryptedURL = directory.appendingPathComponent("\(size).age")
            let restoredURL = directory.appendingPathComponent("\(size).out")
            try ciphertext.write(to: encryptedURL)
            try Age.decryptFile(at: encryptedURL, to: restoredURL, identity: identity)
            XCTAssertEqual(try Data(contentsOf: restoredURL), plaintext, "size \(size)")
        }

        var tampered = try Age.encrypt(Data("important".utf8), to: [identity.recipient])
        tampered[tampered.index(before: tampered.endIndex)] ^= 1
        let badURL = directory.appendingPathComponent("tampered.age")
        let badOutput = directory.appendingPathComponent("tampered.out")
        try tampered.write(to: badURL)
        XCTAssertThrowsError(try Age.decryptFile(at: badURL, to: badOutput, identity: identity))
        XCTAssertFalse(FileManager.default.fileExists(atPath: badOutput.path))
    }

    func testAgeEncryptsToEveryRecipient() throws {
        let first = Age.Identity()
        let second = Age.Identity()
        let plaintext = Data("two recipients".utf8)
        let ciphertext = try Age.encrypt(plaintext, to: [first.recipient, second.recipient])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recipient-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.age")
        try ciphertext.write(to: source)
        for (index, identity) in [first, second].enumerated() {
            let output = directory.appendingPathComponent("\(index).out")
            try Age.decryptFile(at: source, to: output, identity: identity)
            XCTAssertEqual(try Data(contentsOf: output), plaintext)
        }
    }

    func testRepositoryNamingAndGraceTwinSafety() throws {
        let salt = try Repo.newSaltHex()
        XCTAssertEqual(salt.count, 64)
        XCTAssertEqual(Repo.blobName(saltHex: salt, plaintextHash: "abc"),
                       Repo.blobName(saltHex: salt, plaintextHash: "abc"))
        XCTAssertEqual(Repo.parseMetadataKey("checkpoints/000002/journal000003.age")?.gen, 2)
        XCTAssertEqual(Repo.parseMetadataKey("checkpoints/000002/journal000003.age")?.seq, 3)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("index-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = try BackupIndex(directory: directory)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func record(_ id: String) -> AssetRecord {
            AssetRecord(localIdentifier: id, uuid: "shared", state: .uploaded,
                        mediaType: .photo, filename: "\(id).jpg", byteSize: 100,
                        createdAt: now, uploadedAt: now, lastError: nil,
                        plaintextHash: "plain", ciphertextHash: "cipher", journaled: true)
        }
        index.upsert(record("old"))
        index.upsert(record("recent"))
        index.markDeleted("old", at: now.addingTimeInterval(-31 * 86_400))
        index.markDeleted("recent", at: now.addingTimeInterval(-5 * 86_400))
        let cutoff = now.addingTimeInterval(-30 * 86_400)
        XCTAssertEqual(index.purgeableRecords(before: cutoff).map(\.localIdentifier), ["old"])
        XCTAssertTrue(index.blobReferencedOutside("shared", excluding: ["old"]))
        index.resurrect("old")
        XCTAssertEqual(index.record(for: "old")?.state, .uploaded)
        XCTAssertFalse(index.record(for: "old")?.journaled ?? true)
        XCTAssertNil(index.databaseError)

        try index.reset()
        XCTAssertTrue(index.allIdentifiers().isEmpty)
        XCTAssertNil(index.databaseError)
    }

    func testSQLiteFailureIsStickyAndSettingsGraceIsClamped() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        database.exec("THIS IS NOT SQL")
        XCTAssertNotNil(database.lastError)

        var invalid = BackupSettings()
        invalid.deleteGraceDays = -90
        invalid.parallelUploads = 999
        let key = "SnapSiphon.settings.v1"
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(try JSONEncoder().encode(invalid), forKey: key)
        let loaded = BackupSettings.load()
        XCTAssertEqual(loaded.deleteGraceDays, BackupSettings.graceRange.lowerBound)
        XCTAssertEqual(loaded.parallelUploads, BackupSettings.parallelRange.upperBound)
    }

    func testSettingsFromVersionsWithBackgroundBackupKeepEverythingElse() throws {
        // What 0.2.6 saved, with every setting changed from its default.
        let saved = """
        {"includePhotos":false,"includeVideos":false,"favoritesOnly":true,"backupLivePhotoMovies":true,
         "backupHiddenPhotos":true,"backupCutoff":700000000,"parallelUploads":5,"speedLimitMBps":12.5,
         "chunkRetryLimit":7,"wifiOnly":false,"pauseOnLowBattery":false,"lowBatteryThreshold":0.4,
         "keepScreenOnWhileUploading":false,"runInLowPowerMode":true,"pewPewMode":true,
         "autoStartOnLaunch":true,"backgroundBackup":BACKGROUND,"reminderDays":4,"journalEvery":50,
         "checkpointEvery":30,"propagateDeletes":true,"deleteGraceDays":90}
        """
        var expected = BackupSettings()
        expected.includePhotos = false
        expected.includeVideos = false
        expected.favoritesOnly = true
        expected.backupLivePhotoMovies = true
        expected.backupHiddenPhotos = true
        expected.backupCutoff = Date(timeIntervalSinceReferenceDate: 700_000_000)
        expected.parallelUploads = 5
        expected.speedLimitMBps = 12.5
        expected.chunkRetryLimit = 7
        expected.wifiOnly = false
        expected.pauseOnLowBattery = false
        expected.lowBatteryThreshold = 0.4
        expected.keepScreenOnWhileUploading = false
        expected.runInLowPowerMode = true
        expected.pewPewMode = true
        expected.autoStartOnLaunch = true
        expected.reminderDays = 4
        expected.journalEvery = 50
        expected.checkpointEvery = 30
        expected.propagateDeletes = true
        expected.deleteGraceDays = 90

        let key = "SnapSiphon.settings.v1"
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        for background in ["true", "false"] {
            let json = saved.replacingOccurrences(of: "BACKGROUND", with: background)
            UserDefaults.standard.set(Data(json.utf8), forKey: key)
            XCTAssertEqual(BackupSettings.load(), expected)
            BackupSettings.load().save()
            XCTAssertEqual(BackupSettings.load(), expected, "after saving again")
            let resaved = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
            XCTAssertFalse(String(decoding: resaved, as: UTF8.self).contains("backgroundBackup"))
        }
    }

    /// Saved by running each version's own BackupSettings code.
    func testSettingsFromEarlierVersionsLoadWithOnePieceUploadsOff() throws {
        let defaults = """
        {"autoStartOnLaunch":false,BACKGROUND"chunkRetryLimit":3,"deleteGraceDays":30,"favoritesOnly":false,\
        "includePhotos":true,"includeVideos":true,"keepScreenOnWhileUploading":true,"lowBatteryThreshold":0.2,\
        "parallelUploads":3,"pauseOnLowBattery":true,"propagateDeletes":false,"reminderDays":0,\
        "runInLowPowerMode":false,"speedLimitMBps":0,"wifiOnly":true}
        """
        let changed = """
        {"autoStartOnLaunch":true,BACKGROUND"backupCutoff":700000000,"backupHiddenPhotos":true,\
        "backupLivePhotoMovies":true,"checkpointEvery":30,"chunkRetryLimit":7,"deleteGraceDays":90,\
        "favoritesOnly":true,"includePhotos":false,"includeVideos":false,"journalEvery":50,\
        "keepScreenOnWhileUploading":false,"lowBatteryThreshold":0.4,"parallelUploads":5,\
        "pauseOnLowBattery":false,"pewPewMode":true,"propagateDeletes":true,"reminderDays":4,\
        "runInLowPowerMode":true,"speedLimitMBps":12.5,"wifiOnly":false}
        """
        let key = "SnapSiphon.settings.v1"
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        // Only 0.2.6 had backgroundBackup. 1.0.0 saved the rest the same way.
        for background in ["\"backgroundBackup\":true,", ""] {
            for saved in [defaults, changed] {
                let json = Data(saved.replacingOccurrences(of: "BACKGROUND", with: background).utf8)
                UserDefaults.standard.set(json, forKey: key)
                var settings = BackupSettings.load()
                XCTAssertNil(settings.singlePutUploads)
                XCTAssertFalse(settings.uploadsInOnePiece)

                // Every value is kept, compared as saved rather than by name.
                var original = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? NSDictionary
                                             as? [String: AnyHashable])
                original["backgroundBackup"] = nil
                func resaved() throws -> [String: AnyHashable] {
                    settings.save()
                    let data = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
                    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: AnyHashable])
                }
                XCTAssertEqual(try resaved(), original)

                for isOn in [true, false] {
                    settings.singlePutUploads = isOn
                    original["singlePutUploads"] = isOn
                    XCTAssertEqual(try resaved(), original)
                    XCTAssertEqual(BackupSettings.load(), settings)
                    XCTAssertEqual(BackupSettings.load().uploadsInOnePiece, isOn)
                }
            }
        }
    }

    @MainActor
    func testOldBackgroundTasksAreCancelledOnlyOnce() throws {
        let suite = "background-tasks-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calls = 0
        for _ in 1...2 {
            BackupEngine.cancelOldBackgroundTasks(defaults: defaults) {
                calls += 1
                XCTAssertTrue(defaults.bool(forKey: BackupEngine.cancelledBackgroundTasksKey),
                              "The flag must be saved before cancelling")
            }
        }
        XCTAssertEqual(calls, 1)
    }

    /// The real call, as on the first launch after an update: nothing is
    /// registered, and Info.plist no longer permits any task.
    @MainActor
    func testCancellingBackgroundTasksWithNoHandlerDoesNotCrash() throws {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers"))
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes"))
        let suite = "background-tasks-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        BackupEngine.cancelOldBackgroundTasks(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: BackupEngine.cancelledBackgroundTasksKey))
    }

    func testRepositoryLibraryMatcherUsesPhotosNotTheClearedCache() {
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let repository = [
            AssetRecord(localIdentifier: "photo-1", uuid: "blob-1", state: .uploaded,
                        mediaType: .photo, filename: "IMG_0001.HEIC", byteSize: 123,
                        createdAt: captured, uploadedAt: captured, lastError: nil),
            AssetRecord(localIdentifier: "old-device-id", uuid: "blob-2", state: .uploaded,
                        mediaType: .video, filename: "IMG_0002.MOV", byteSize: 456,
                        createdAt: captured.addingTimeInterval(20), uploadedAt: captured,
                        lastError: nil),
        ]
        let photos = [
            LibraryComparisonRecord(localIdentifier: "photo-1", mediaType: .photo,
                                    filename: "IMG_0001.HEIC", createdAt: captured),
            // Different identifier, as can happen after a device migration;
            // the unique original metadata still provides a strong match.
            LibraryComparisonRecord(localIdentifier: "new-device-id", mediaType: .video,
                                    filename: "img_0002.mov",
                                    createdAt: captured.addingTimeInterval(20.4)),
        ]

        let result = RepositoryLibraryMatcher.compare(repository: repository, library: photos)
        XCTAssertEqual(result.repositoryCount, 2)
        XCTAssertEqual(result.libraryCount, 2)
        XCTAssertEqual(result.exactIdentifierMatches, 1)
        XCTAssertEqual(result.metadataMatches, 1)
        XCTAssertEqual(result.repositoryNotFound, 0)
    }

    func testRepositoryLibraryMatcherRefusesAmbiguousMetadata() {
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let repository = [
            AssetRecord(localIdentifier: "old-1", uuid: "blob-1", state: .uploaded,
                        mediaType: .photo, filename: "BURST.HEIC", byteSize: 123,
                        createdAt: captured, uploadedAt: captured, lastError: nil),
            AssetRecord(localIdentifier: "old-2", uuid: "blob-2", state: .uploaded,
                        mediaType: .photo, filename: "BURST.HEIC", byteSize: 123,
                        createdAt: captured, uploadedAt: captured, lastError: nil),
        ]
        let photos = [
            LibraryComparisonRecord(localIdentifier: "new-1", mediaType: .photo,
                                    filename: "BURST.HEIC", createdAt: captured),
            LibraryComparisonRecord(localIdentifier: "new-2", mediaType: .photo,
                                    filename: "BURST.HEIC", createdAt: captured),
        ]

        let result = RepositoryLibraryMatcher.compare(repository: repository, library: photos)
        XCTAssertEqual(result.matchedCount, 0)
        XCTAssertEqual(result.repositoryNotFound, 2)
    }
}

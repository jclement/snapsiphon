import Foundation
import SwiftUI
import UIKit
import BackgroundTasks
@preconcurrency import UserNotifications

/// The brain. Owns configuration, the index, and the run loop; publishes live
/// state for the UI. Everything the dashboard shows flows from here.
@MainActor
final class BackupEngine: ObservableObject {

    enum Phase: Equatable {
        case idle
        case scanning
        case preparing   // between scan and upload: repo checks, journal work
        case running
        case committing  // uploads done, recording them in the repository
        case paused
        case finished
        case failed(String)

        var isActive: Bool {
            self == .scanning || self == .preparing || self == .running || self == .committing
        }
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date: Date
        let message: String
        let kind: Kind
        enum Kind { case info, success, warning, error }
    }

    // MARK: Published state
    @Published private(set) var phase: Phase = .idle {
        didSet { updateIdleTimer() }
    }
    @Published private(set) var counts = BackupIndex.Counts()
    /// Fixed upload "lanes" — one per parallel thread, so the row count stays
    /// static during a run: a finished file's lane is reused by the next file
    /// instead of the row disappearing and a new one popping in (which jittered).
    /// `nil` = that lane is momentarily idle.
    @Published private(set) var uploadLanes: [UploadSlot?] = []

    struct UploadSlot: Identifiable, Equatable {
        let id: String            // localIdentifier
        var filename: String
        var progress: Double
        var byteSize: Int64       // original media size
        var kind: MediaKind       // colors the lane to match the donut
        var phase: AssetProcessor.Phase = .exporting
        var isVideo: Bool { kind.isVideo }
    }
    @Published private(set) var bytesPerSecond: Double = 0
    @Published private(set) var sessionUploaded: Int = 0
    @Published private(set) var sessionBytes: Int64 = 0
    @Published private(set) var photoAuth: PhotoLibrary.AuthState = PhotoLibrary.currentAuthState()
    @Published private(set) var log: [LogEntry] = []
    /// Number of library assets examined so far during a scan (for live feedback).
    @Published private(set) var scanChecked: Int = 0
    /// What the pipeline is doing RIGHT NOW during scan/prepare — keeps the
    /// dashboard honest through the quiet stretches (deletion reconcile,
    /// repository checks) between "scanning" and "uploading".
    @Published private(set) var activityDetail: String?
    /// Result of the last completed scan (shown in Settings → Automation).
    @Published private(set) var scanStatus: String?
    struct WorkProgress: Equatable {
        var title: String
        var completed: Int
        var total: Int?
        var detail: String?
    }
    /// Library totals by type (denominator) and uploaded-by-type (numerator) for
    /// the photos/videos ring. The visible library and the Hidden album are
    /// tracked as SEPARATE populations, because iOS drops the Hidden album from
    /// every PhotoKit fetch while its Face ID lock is on: any arithmetic that
    /// sums them can go wrong the moment the lock flips. Both honour the
    /// cutoff and favorites filters, so they only ever count what a scan
    /// would actually queue.
    @Published private(set) var libraryVisiblePhotos = 0
    @Published private(set) var libraryVisibleVideos = 0
    @Published private(set) var libraryHiddenPhotos = 0
    @Published private(set) var libraryHiddenVideos = 0
    /// How many items live in the Hidden album — shown on the dashboard so
    /// "what's excluded" (or included) is never invisible.
    @Published private(set) var hiddenItemCount = 0
    /// Everything in scope right now: the visible library plus, when the
    /// setting is on, whatever iOS is currently showing of the Hidden album.
    var libraryPhotos: Int { libraryVisiblePhotos + (settings.includeHidden ? libraryHiddenPhotos : 0) }
    var libraryVideos: Int { libraryVisibleVideos + (settings.includeHidden ? libraryHiddenVideos : 0) }
    @Published private(set) var uploadedPhotos = 0
    @Published private(set) var uploadedVideos = 0
    @Published private(set) var storedPhotoBytes: Int64 = 0
    @Published private(set) var storedVideoBytes: Int64 = 0
    /// Fine-grained donut segments: visible/hidden per type + Live clips.
    @Published private(set) var storedSegments = BackupIndex.StoredSegments()
    /// When the newest object in the bucket was uploaded (for the "last backup" gauge).
    @Published private(set) var lastBackupDate: Date?
    /// When the current backup run began (for throughput / ETA math).
    @Published private(set) var sessionStartedAt: Date?

    /// True while showing seeded demo data (DEBUG screenshot mode); suppresses
    /// the real index from overwriting the fake numbers.
    private let demoMode = DemoMode.isActive
    /// Demo data for the first-run screen, before anything is configured.
    private var demoUnconfigured = false
    /// Non-nil while the run loop is parked on a closed condition gate
    /// (no Wi-Fi, low battery, offline). The dashboard surfaces it.
    @Published private(set) var waitingReason: String?
    /// Face ID gate for the Settings tab once the app is configured — so nobody
    /// holding the unlocked phone can quietly add a key or redirect the bucket.
    /// Cleared whenever the app goes to the background.
    @Published var settingsUnlocked = false

    // MARK: Configuration (observed by settings screens)
    @Published var settings: BackupSettings {
        didSet {
            // Demo settings live in memory only, so a demo run on a phone
            // can't overwrite the real ones.
            if !demoMode { settings.save() }
            // Any change to what's in scope moves the dashboard's denominators
            // (the library totals honour every filter) — refresh them right
            // away so "ready to back up" never lags the switch. Scans need no
            // nudging: every scan walks the whole library, so nothing can sit
            // behind an incremental mark when a filter widens.
            if settings.includePhotos != oldValue.includePhotos ||
               settings.includeVideos != oldValue.includeVideos ||
               settings.favoritesOnly != oldValue.favoritesOnly ||
               settings.includeHidden != oldValue.includeHidden ||
               settings.backupCutoff != oldValue.backupCutoff {
                Task { await self.refreshLibraryCounts() }
            }
            PewPew.shared.enabled = settings.pewPew
            updateIdleTimer()   // honour mid-run toggling of Keep screen on
        }
    }
    @Published var s3Config: S3Config { didSet { if !demoMode { s3Config.save() } } }

    let keyManager = AgeKeyManager.shared
    let conditions = ConditionsMonitor()
    private let photos = PhotoLibrary()
    private var index: BackupIndex?
    private var runTask: Task<Void, Never>?
    /// Whole-pipeline task (scan → adopt → run) for reentrancy.
    private var pipelineTask: Task<Void, Never>?
    /// Monotonic run counter so a stale (paused, still-draining) run's cleanup
    /// can never clobber the state of a newer run.
    private var runGeneration = 0
    /// Consecutive transport-class upload failures; trips the circuit breaker
    /// so a dead endpoint doesn't churn the whole queue (export+encrypt+fail
    /// for every pending file).
    private var consecutiveTransportFailures = 0
    /// Set when a run is aborted early (endpoint unreachable); finishRun turns
    /// it into a visible failed state instead of "finished".
    private var runAbortReason: String?
    /// The previous run while its cancelled tasks finish unwinding.
    private var drainingTask: Task<Void, Never>?
    private var meter = ThroughputMeter()
    private let work: WorkFolders
    /// Files put back in the queue because the phone locked, which this run
    /// may try again once it's unlocked.
    private var postponedByLock = Set<String>()
    /// False while the phone is locked, when plaintext work files (see
    /// `WorkFolders`) can't be used.
    private var canUsePlaintext: Bool { UIApplication.shared.isProtectedDataAvailable }

    init() {
        self.settings = BackupSettings.load()
        self.s3Config = S3Config.load()
        // Emptying it stops leftovers from a crash or kill building up (each
        // dead run could strand up to 2×parallelism part-written files).
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapsiphon-work", isDirectory: true)
        self.work = WorkFolders(emptying: root)
        openIndex()
        refreshCounts()
        // Retired: scans no longer keep an incremental high-water mark.
        UserDefaults.standard.removeObject(forKey: "SnapSiphon.scanMark.v1")
        #if DEBUG && targetEnvironment(simulator)
        if let mode = DemoMode.mode { seedDemoState(mode) }
        #endif
        // First run: mint this phone's own key by default so backups can start
        // right away and the restore script is turnkey. Never touches an
        // already-configured key set.
        if !demoMode, keyManager.ensureDefaultIdentity() {
            if s3Config.isComplete {
                // Storage is configured but there was NO key: this phone was
                // migrated/restored (keys live only in the old phone's secure
                // keychain and never transfer). A silently-minted key would
                // write new backups the user thinks are protected by the OLD
                // key — say so, loudly.
                appendLog("This looks like a migrated or restored phone: storage is configured but the encryption key did not transfer (keys never leave a device's keychain). A NEW key was generated — to reconnect to your existing backups, import your saved AGE-SECRET-KEY in Settings → Encryption key BEFORE backing up.", .error)
            } else {
                appendLog("Generated this phone's encryption key. Reveal & back it up in Settings → Encryption key (requires Face ID).", .info)
            }
        }
        if !demoMode { Self.cancelOldBackgroundTasks() }
        rescheduleReminder(force: false)
        PewPew.shared.enabled = settings.pewPew
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Fills the app with made-up data for screenshots and design work. Only
    /// DEBUG simulator builds include it, so it can't run on a phone. Modes: "ready",
    /// "uploading", "complete", "hidden" (complete, with Hidden photos and big
    /// numbers, for layout checks) and "setup" (not configured yet).
    private func seedDemoState(_ mode: String) {
        // demoMode blocks real counts and, except in "setup", makes isConfigured true.
        demoUnconfigured = mode == "setup"
        settingsUnlocked = true
        guard !demoUnconfigured else { return }
        s3Config = DemoMode.storage   // not saved in demo mode
        DemoMode.seedSimulator(keyManager)

        // Match what's backed up to the data below. Change only these options:
        // launch reschedules the backup reminder from the others.
        var demoSettings = settings
        demoSettings.includePhotos = true
        demoSettings.includeVideos = true
        demoSettings.favoritesOnly = false
        demoSettings.backupLivePhotoMovies = true
        demoSettings.backupHiddenPhotos = mode == "hidden"
        demoSettings.backupCutoff = nil
        settings = demoSettings

        // Everything else is worked out from these, so the screens always agree.
        let hidden = mode == "hidden"
        let complete = mode == "complete" || hidden
        libraryVisiblePhotos = hidden ? 24_863 : 10_528
        libraryVisibleVideos = hidden ? 3_518 : 1_742
        libraryHiddenPhotos = hidden ? 2_946 : 0
        libraryHiddenVideos = hidden ? 128 : 0
        hiddenItemCount = libraryHiddenPhotos + libraryHiddenVideos
        let allClips = 1_212
        storedSegments = {
            var s = BackupIndex.StoredSegments()
            s.photoCount = complete ? libraryVisiblePhotos : 7_986
            s.videoCount = complete ? libraryVisibleVideos : 1_356
            s.clipCount = complete ? allClips : 902
            s.photoBytes = Int64(s.photoCount) * 3_300_000
            s.videoBytes = Int64(s.videoCount) * 41_000_000
            s.clipBytes = Int64(s.clipCount) * 3_900_000
            s.hiddenPhotoCount = libraryHiddenPhotos
            s.hiddenVideoCount = libraryHiddenVideos
            s.hiddenPhotoBytes = Int64(s.hiddenPhotoCount) * 3_300_000
            s.hiddenVideoBytes = Int64(s.hiddenVideoCount) * 41_000_000
            s.remainingPhotos = libraryVisiblePhotos - s.photoCount
            s.remainingVideos = libraryVisibleVideos - s.videoCount
            s.remainingClips = allClips - s.clipCount
            return s
        }()
        let s = storedSegments
        uploadedPhotos = s.photoCount + s.hiddenPhotoCount
        uploadedVideos = s.videoCount + s.hiddenVideoCount
        storedPhotoBytes = s.photoBytes + s.hiddenPhotoBytes
        storedVideoBytes = s.videoBytes + s.hiddenVideoBytes + s.clipBytes
        var c = BackupIndex.Counts()
        c.uploaded = uploadedPhotos + uploadedVideos + s.clipCount
        c.pending = s.remainingPhotos + s.remainingVideos + s.remainingClips
        c.total = c.uploaded + c.pending
        c.uploadedBytes = storedPhotoBytes + storedVideoBytes
        c.totalBytes = c.uploadedBytes
        counts = c
        lastBackupDate = Date().addingTimeInterval(complete ? -180 : -86_400)
        sessionUploaded = 143
        sessionBytes = 5_200_000_000

        if mode == "uploading" {
            phase = .running
            uploadLanes = [
                UploadSlot(id: "1", filename: "IMG_0142.HEIC", progress: 0.62, byteSize: 4_200_000, kind: .photo, phase: .uploading),
                UploadSlot(id: "2", filename: "IMG_0143.MOV", progress: 0.28, byteSize: 214_000_000, kind: .video, phase: .encrypting),
                UploadSlot(id: "3", filename: "IMG_0144.MOV", progress: 0.81, byteSize: 3_900_000, kind: .clip, phase: .uploading),
            ]
            bytesPerSecond = 8_600_000
            sessionStartedAt = Date().addingTimeInterval(-612)
            lastBackupDate = Date()
        } else {
            phase = complete ? .finished : .idle
        }

        let events: [(secondsAgo: Double, message: String, kind: LogEntry.Kind)] = [
            (180, "Verify: all \(Format.count(c.uploaded)) backups check out.", .success),
            (420, "Journal 3/12 committed.", .info),
            (660, "Uploaded IMG_0141.HEIC", .success),
            (720, "Back on Wi-Fi. Backup resumed.", .info),
            (900, "Waiting for Wi-Fi.", .warning),
            (1_020, "Uploaded IMG_0140.MOV", .success),
            (1_080, "Backup started.", .info),
        ]
        log = events.map {
            LogEntry(date: Date().addingTimeInterval(-$0.secondsAgo), message: $0.message, kind: $0.kind)
        }
    }
    #endif

    var isConfigured: Bool {
        if demoMode { return !demoUnconfigured }
        return keyManager.isConfigured && s3Config.isComplete && S3CredentialStore.hasCredentials
    }

    /// The clamped parallel-upload setting (read live by the run loop).
    var workerTarget: Int {
        max(1, min(settings.parallelUploads, BackupSettings.parallelRange.upperBound))
    }

    /// True while any pipeline/run, check or clean-up is active — settings
    /// that change the destination must not commit mid-run, and none of them
    /// may start while another is working on the same storage and index.
    var isRunActive: Bool {
        phase.isActive || runTask != nil || pipelineTask != nil ||
        drainingTask != nil || chainTask != nil || verifying || cleaningUp
    }

    /// Why Reload, Reset index or a clean-up can't start now.
    nonisolated static let busyMessage = "Wait for the current backup, check or clean-up to finish."

    struct Busy: Error, LocalizedError {
        var errorDescription: String? { BackupEngine.busyMessage }
    }

    /// Tombstones already past the grace period — what enabling automatic
    /// purge (or Clean up now) would free next.
    func purgeEligibleCount(graceDays: Int? = nil) -> Int {
        guard let index else { return 0 }
        let days = min(max(graceDays ?? settings.deleteGraceDays,
                           BackupSettings.graceRange.lowerBound),
                       BackupSettings.graceRange.upperBound)
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        return index.purgeableRecords(before: cutoff).count
    }

    /// Called after the recipient list changes with an attached repository:
    /// journals/checkpoints written so far aren't readable by the new key, so
    /// compact immediately — from the next generation on, the new key can
    /// read the index. (Existing photo BLOBS are not re-encrypted; the new
    /// key covers metadata and future uploads.)
    func noteRecipientsChanged() {
        guard let index else { return }
        // Saved first, so it still happens if this attempt fails, or if an
        // older write (encrypted to the old keys) has to finish before it.
        index.requireCheckpoint(forRecipients: RepositoryWriter.fingerprint(keyManager.recipients))
        guard repoGeneration != nil else { return }
        appendLog("Recipient list changed — writing a fresh checkpoint so the new key can read the repository index. Existing photo blobs stay encrypted to the old key set; new uploads use the new one.", .info)
        Task {
            await compactNow()
            guard let destination = makeClient()?.config.destinationID,
                  (try? index.needsCheckpoint(for: destination)) != false else { return }
            appendLog("The new checkpoint isn't confirmed yet, so a newly added key can't read the repository index. Every backup will try again until it's written.", .warning)
        }
    }

    /// Not-yet-uploaded counts per type (library total minus what the index has
    /// settled) — covers both indexed-pending items AND new photos no scan has
    /// seen yet, which is what the "ready to back up" banner needs at launch.
    ///
    /// Visible and hidden are subtracted separately: hidden items already backed
    /// up stay in the index forever, so once the Hidden album re-locks (or the
    /// setting goes off) they'd cancel out real pending visible photos and the
    /// banner would read "everything backed up" while new photos sat unqueued.
    ///
    /// "Settled" is uploaded PLUS permanently unexportable (an edited Live
    /// Photo with no original, say): those rows are in the library count but no
    /// backup will ever touch them, and counting them here made the banner
    /// promise a sync that Back Up Now then visibly failed to deliver.
    var toBackupPhotos: Int {
        guard settings.includePhotos else { return 0 }
        let s = storedSegments
        return max(0, libraryVisiblePhotos - s.photoCount - s.unexportablePhotos)
             + (hiddenCounted ? max(0, libraryHiddenPhotos - s.hiddenPhotoCount - s.unexportableHiddenPhotos) : 0)
    }
    var toBackupVideos: Int {
        guard settings.includeVideos else { return 0 }
        let s = storedSegments
        return max(0, libraryVisibleVideos - s.videoCount - s.unexportableVideos)
             + (hiddenCounted ? max(0, libraryHiddenVideos - s.hiddenVideoCount - s.unexportableHiddenVideos) : 0)
    }

    /// Whether the Hidden album belongs in the library-vs-index arithmetic right
    /// now: the setting is on AND iOS is actually showing us the album (a Face
    /// ID-locked album reports zero items to every app, indistinguishable from
    /// empty — we can only account for what we can see).
    var hiddenCounted: Bool { settings.includeHidden && hiddenItemCount > 0 }

    // MARK: Retired background backup

    static let cancelledBackgroundTasksKey = "SnapSiphon.cancelledBackgroundTasks.v1"

    /// 0.2.6 and earlier could leave a background task scheduled. Nothing
    /// handles it any more, so this cancels it, once per install. Apple requires
    /// a handler to register or run a task, but documents no such rule for
    /// cancelling. The flag is saved first, so even if that ever crashed,
    /// the app would open normally the next time.
    static func cancelOldBackgroundTasks(
        defaults: UserDefaults = .standard,
        cancel: () -> Void = { BGTaskScheduler.shared.cancelAllTaskRequests() }
    ) {
        guard !defaults.bool(forKey: cancelledBackgroundTasksKey) else { return }
        defaults.set(true, forKey: cancelledBackgroundTasksKey)
        defaults.synchronize()   // a crash in the next line mustn't lose the flag
        cancel()
    }

    // MARK: Reminder notifications

    /// (Re)schedule the "no backup for N days" local notification. Called after
    /// every completed run and whenever the setting changes, so the countdown
    /// always measures from the last backup.
    func rescheduleReminder(force: Bool = true) {
        let center = UNUserNotificationCenter.current()
        let days = settings.reminderDays
        guard days > 0 else {
            center.removePendingNotificationRequests(withIdentifiers: ["ca.straybits.snapsiphon.reminder"])
            return
        }
        if !force {
            // Launch path: keep an existing countdown (it measures from the last
            // backup); only create one if none is pending yet.
            center.getPendingNotificationRequests { pending in
                if !pending.contains(where: { $0.identifier == "ca.straybits.snapsiphon.reminder" }) {
                    Task { @MainActor in self.rescheduleReminder(force: true) }
                }
            }
            return
        }
        center.removePendingNotificationRequests(withIdentifiers: ["ca.straybits.snapsiphon.reminder"])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Photos waiting to be backed up"
            content.body = "It's been \(days) day\(days == 1 ? "" : "s") since your last SnapSiphon backup. Tap to protect what's new."
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(
                timeInterval: TimeInterval(days) * 86_400, repeats: true)
            center.add(UNNotificationRequest(identifier: "ca.straybits.snapsiphon.reminder",
                                             content: content, trigger: trigger))
        }
    }

    // MARK: Auto backup

    private static let lastRunKey = "SnapSiphon.lastRunCompletedAt"

    /// If enabled, kick off a backup when the app opens/foregrounds — but only
    /// when the last completed run is more than 30 minutes old, so quick app
    /// switches don't thrash scans.
    func autoBackupIfDue() {
        guard !demoMode, settings.autoStartOnLaunch, isConfigured, runTask == nil,
              phase != .scanning, !verifying, !cleaningUp else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastRunKey)
        if last > 0, Date().timeIntervalSince1970 - last < 30 * 60 { return }
        appendLog("Auto backup — last run more than 30 minutes ago.", .info)
        backUpNow()
    }

    /// Rough estimate of seconds remaining for the current run, from the average
    /// per-file time so far. Nil until we have a completion to extrapolate from.
    func estimatedSecondsRemaining(now: Date = Date()) -> Double? {
        guard phase == .running, sessionUploaded > 0, counts.pending > 0,
              let start = sessionStartedAt else { return nil }
        let elapsed = now.timeIntervalSince(start)
        guard elapsed > 0 else { return nil }
        let perFile = elapsed / Double(sessionUploaded)
        return perFile * Double(counts.pending)
    }

    /// Average encrypted size across everything uploaded so far.
    var averageObjectBytes: Int64 {
        guard counts.uploaded > 0 else { return 0 }
        return counts.uploadedBytes / Int64(counts.uploaded)
    }

    // MARK: Index

    private func openIndex() {
        do {
            // Demo mode gets an empty index of its own, so nothing it does can
            // reach the real one.
            let parent = demoMode
                ? FileManager.default.temporaryDirectory.appendingPathComponent("demo-\(UUID().uuidString)")
                : try FileManager.default.url(for: .applicationSupportDirectory,
                                              in: .userDomainMask, appropriateFor: nil, create: true)
            let dir = parent.appendingPathComponent("SnapSiphon", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            index = try BackupIndex(directory: dir)
        } catch {
            appendLog("Could not open index: \(error.localizedDescription)", .error)
        }
    }

    @discardableResult
    private func requireHealthyIndex(_ context: String) -> Bool {
        guard let error = index?.databaseError else { return true }
        let message = "Local index failure while \(context): \(error.localizedDescription). Backup stopped before committing more repository metadata. Reload or reset the local index after checking device storage."
        if case .failed(let existing) = phase, existing == message { return false }
        phase = .failed(message)
        appendLog(message, .error)
        return false
    }

    func refreshCounts() {
        guard let index else { return }
        if demoMode { return }
        counts = index.counts()
        let byType = index.uploadedByType()
        uploadedPhotos = byType.photos
        uploadedVideos = byType.videos
        storedPhotoBytes = byType.photoBytes
        storedVideoBytes = byType.videoBytes
        storedSegments = index.storedSegments(unexportableReason: Self.skipReasonNoResource)
        lastBackupDate = index.recentUploads(limit: 1).first?.uploadedAt
    }

    /// Called when the storage destination (bucket/endpoint) changes while an
    /// index exists: the index describes the OLD bucket, so surface it loudly
    /// and point at the healing paths instead of quietly lying.
    func noteDestinationChanged() {
        // Our position in the OLD repository's journal chain means nothing in
        // the new location — drop it so the next backup re-inspects the folder
        // (initializing it, or raising the attach prompt if a repo lives there).
        // A request may still reach the old folder. That's safe: if this phone
        // ever goes back, its first write there goes past that request.
        index?.detachFromRepository()
        repoConflict = nil
        pendingAttach = nil
        appendLog("Storage destination changed — the local index still describes the old repository. The next backup inspects the new folder; run Verify afterwards to re-queue anything the new bucket is missing, or Reset local index for a fresh start.", .warning)
    }

    /// Refresh the library totals by type (cheap PhotoKit counts). Runs off-main
    /// and only when we have read access. Called on dashboard appear and scans.
    func refreshLibraryCounts() async {
        if demoMode || !photoAuth.canRead { return }
        let photos = self.photos
        let cutoff = settings.backupCutoff
        let favoritesOnly = settings.favoritesOnly
        // The Hidden album's share is always measured (with − without), whatever
        // the setting says: the dashboard names what's excluded, and the toggle
        // needs the number before it's on.
        let (without, with) = await Task.detached(priority: .utility) { () -> ((photos: Int, videos: Int), (photos: Int, videos: Int)) in
            (photos.libraryCounts(since: cutoff, includeHidden: false, favoritesOnly: favoritesOnly),
             photos.libraryCounts(since: cutoff, includeHidden: true, favoritesOnly: favoritesOnly))
        }.value
        libraryVisiblePhotos = without.photos
        libraryVisibleVideos = without.videos
        libraryHiddenPhotos = max(0, with.photos - without.photos)
        libraryHiddenVideos = max(0, with.videos - without.videos)
        hiddenItemCount = libraryHiddenPhotos + libraryHiddenVideos
    }

    // MARK: Permissions

    func requestPhotoAccess() async {
        photoAuth = await PhotoLibrary.requestAccess()
    }

    // MARK: Credentials

    func saveCredentials(accessKeyID: String, secret: String, sessionToken: String?) throws {
        try S3CredentialStore.save(S3Credentials(accessKeyID: accessKeyID,
                                                 secretAccessKey: secret,
                                                 sessionToken: sessionToken))
    }

    func makeClient() -> S3Client? {
        guard !demoMode, s3Config.isComplete, let creds = S3CredentialStore.load() else { return nil }
        return Self.client(config: s3Config, credentials: creds, settings: settings, ledger: index)
    }

    /// A backup keeps its client until it's paused or finishes, so a file never
    /// changes upload method partway through.
    nonisolated static func client(config: S3Config, credentials: S3Credentials,
                                   settings: BackupSettings, ledger: MultipartLedger?) -> S3Client {
        S3Client(config: config, credentials: credentials,
                 limits: settings.uploadLimits(), ledger: ledger)
    }

    /// Whether a file's failure means it was paused rather than failed.
    /// URLSession reports task cancellation as URLError.cancelled, not
    /// CancellationError, so both count. Looks through
    /// `UnsettledEarlierUpload` to its cause.
    nonisolated static func isCancellation(_ error: Error) -> Bool {
        let cause = UnsettledEarlierUpload.cause(of: error)
        return cause is CancellationError || (cause as? URLError)?.code == .cancelled
    }

    func testConnection() async -> Result<Void, Error> {
        guard let client = makeClient() else {
            return .failure(S3Error.badConfig)
        }
        do {
            try await client.testConnection()
            appendLog("Connection to \(s3Config.bucket) OK.", .success)
            return .success(())
        } catch {
            appendLog("Connection failed: \(error.localizedDescription)", .error)
            return .failure(error)
        }
    }

    // MARK: Scan

    /// Walk the whole library and register every eligible, not-yet-seen asset
    /// as pending.
    ///
    /// Deliberately NOT incremental. One oldest-first pass over cheap PhotoKit
    /// properties (no resource lookups) is a couple of seconds even for a
    /// six-figure library, and the deletion reconcile needed a full walk on
    /// every scan anyway — this is that walk, reused. A high-water mark used
    /// to bound the pass, and it was the one thing that could quietly disagree
    /// with the dashboard: assets behind the mark (an iCloud backfill, a filter
    /// widened, the Hidden album unlocked outside the app) stayed unqueued
    /// while the "ready to back up" count said otherwise, and a tower of
    /// count-comparison heuristics tried to notice. Now whatever the dashboard
    /// can count, the scan sees — there is nothing to fall behind.
    func scan() async {
        guard !demoMode else { return }
        guard let index else { return }
        if !photoAuth.canRead {
            await requestPhotoAccess()
            guard photoAuth.canRead else {
                appendLog("Photo access is required to scan.", .warning)
                return
            }
        }
        phase = .scanning

        let includeLiveMotion = settings.includeLiveMotion
        let includeHidden = settings.includeHidden
        // The settings bound what gets QUEUED, never what gets seen: an asset
        // older than the cutoff, say, is out of scope by user choice, but it
        // still exists — it must keep its row alive and its Hidden flag current.
        let scope = settings
        let photos = self.photos
        appendLog("Scanning library…", .info)

        // Three membership sets up front, then pure in-memory checks per asset
        // — no per-asset database round-trips.
        let known = index.allIdentifiers()
        // Rows skipped for provably-recheckable reasons: an enumeration that
        // includes the asset AND finds it in scope proves it eligible again
        // (unhidden, the setting flipped on, a filter widened) — requeue.
        let recheckable = index.skippedIdentifiers(reasons: Self.recheckableSkipReasons)
        // Rows waiting to upload: if the settings have narrowed since they were
        // queued, they get parked below rather than uploaded out of scope.
        let queued = index.identifiers(inStates: [.pending, .failed])
        let idx = index
        scanChecked = 0

        struct Outcome {
            var added = 0
            var parked = 0
            var checked = 0
            var hiddenSeen = 0
            /// Every asset iOS showed us — the "still exists on this phone"
            /// set that deletion reconciliation is allowed to tombstone against.
            var liveIDs = Set<String>()
            /// What the scan saw was saved. If not, its results can't be used.
            var isSaved = false
            /// Live Photos whose clips are in scope (see `OriginalClips`).
            var liveEligible = Set<String>()
        }

        // Enumerate AND index off the main actor so the UI stays live and we can
        // report progress as we go.
        let outcome: Outcome = await Task.detached(priority: .utility) {
            let infos = photos.enumerateAll()
            var out = Outcome()
            out.checked = infos.count
            out.liveIDs.reserveCapacity(infos.count)
            var seenIDs: [String] = []
            var hiddenIDs: [String] = []
            var visibleIDs: [String] = []
            seenIDs.reserveCapacity(infos.count)

            func park(_ id: String) {
                guard queued.contains(id) else { return }
                idx.markSkipped(id, reason: Self.skipReasonExcluded)
                out.parked += 1
            }
            func pendingRecord(_ id: String, mediaType: AssetRecord.MediaType, createdAt: Date?) -> AssetRecord {
                AssetRecord(
                    localIdentifier: id,
                    // Blob name is a salted content address, computed at
                    // upload time once the bytes have been hashed.
                    uuid: "",
                    state: .pending,
                    mediaType: mediaType,
                    filename: "",             // filled in at upload (deferred PHAssetResource lookup)
                    byteSize: 0,
                    createdAt: createdAt,
                    uploadedAt: nil,
                    lastError: nil)
            }

            for (i, info) in infos.enumerated() {
                if i % 250 == 0 {
                    let checked = i
                    await MainActor.run { self.scanChecked = checked }
                }
                let id = info.localIdentifier
                let clipID = AssetRecord.liveMotionIdentifier(for: id)

                // Presence and Hidden-album membership are recorded for EVERY
                // asset, in scope or not: the setting governs what we back up,
                // not what we're allowed to know about. The hidden flag is what
                // keeps the visible and hidden tallies from contaminating each
                // other (dashboard donut, delete reconciliation), and presence
                // is the precondition for ever tombstoning a row later. Clip
                // rows ride on their still.
                out.liveIDs.insert(id)
                seenIDs.append(id)
                if info.isLivePhoto { seenIDs.append(clipID) }
                if info.isHidden {
                    out.hiddenSeen += 1
                    hiddenIDs.append(id)
                    if info.isLivePhoto { hiddenIDs.append(clipID) }
                } else {
                    visibleIDs.append(id)
                    if info.isLivePhoto { visibleIDs.append(clipID) }
                }

                // Eligibility under the CURRENT settings. The cutoff test is
                // `>=`, matching `PhotoLibrary.libraryCounts` exactly — the
                // dashboard must never count something this loop won't queue.
                // The same rule decides whether a Live Photo clip is still in
                // scope when a run resumes without a scan (`OriginalClips`).
                let inScope = scope.includes(isPhoto: info.mediaType == .photo,
                                             isVideo: info.mediaType == .video,
                                             isFavorite: info.isFavorite, isHidden: info.isHidden,
                                             created: info.creationDate)
                guard inScope else {
                    // Queued earlier under wider settings (videos since turned
                    // off, favorites-only turned on, the cutoff moved later,
                    // hidden turned off): park it, recheckable, instead of
                    // uploading content the user just excluded.
                    park(id)
                    park(clipID)
                    continue
                }

                if recheckable.contains(id) {
                    idx.requeue(id, reason: "Eligible again")
                    out.added += 1
                } else if !known.contains(id) {
                    idx.upsert(pendingRecord(id, mediaType: info.mediaType, createdAt: info.creationDate))
                    out.added += 1
                }
                // Live Photo motion clips get their own suffixed record —
                // checked independently of the still, so enabling the toggle
                // later back-fills clips for already-uploaded stills.
                guard info.isLivePhoto else { continue }
                if includeLiveMotion {
                    out.liveEligible.insert(id)
                    if recheckable.contains(clipID) {
                        idx.requeue(clipID, reason: "Eligible again")
                        out.added += 1
                    } else if !known.contains(clipID) {
                        // mediaType .other: not counted in the photo/video ring.
                        idx.upsert(pendingRecord(clipID, mediaType: .other, createdAt: info.creationDate))
                        out.added += 1
                    }
                } else {
                    park(clipID)
                }
            }
            out.isSaved = (try? idx.recordScan(seen: seenIDs, hidden: hiddenIDs,
                                               visible: visibleIDs)) != nil
            return out
        }.value

        scanChecked = 0
        // Stops before deletions are checked. A failed save sticks, so the
        // backup that follows stops too.
        guard requireHealthyIndex("saving the scan"), outcome.isSaved else {
            scanStatus = "✗ The scan couldn't be saved, so it wasn't used"
            return
        }
        let added = outcome.added
        refreshCounts()
        await refreshLibraryCounts()

        // An explicit result — "found nothing new" is the common case and used
        // to be indistinguishable from a no-op.
        scanStatus = added == 0
            ? "✓ Scan checked \(Format.count(outcome.checked)) item\(outcome.checked == 1 ? "" : "s") — nothing new, everything already indexed"
            : "✓ Scan checked \(Format.count(outcome.checked)) — \(Format.count(added)) new queued"
        if outcome.parked > 0 {
            appendLog("\(Format.count(outcome.parked)) queued item\(outcome.parked == 1 ? " falls" : "s fall") outside the current backup settings — set aside, not uploaded. Widen the settings again and the next scan re-queues them.", .info)
        }
        // Hidden visibility is genuinely murky (iOS 16 Face ID gate), so say
        // what the scan actually SAW — turns "why isn't it syncing?" into a
        // one-glance diagnosis.
        let hiddenNote = includeHidden
            ? " iOS showed \(outcome.hiddenSeen == 0 ? "no" : Format.count(outcome.hiddenSeen)) hidden item\(outcome.hiddenSeen == 1 ? "" : "s")\(outcome.hiddenSeen == 0 ? " (empty, or Face ID-locked)" : "")."
            : ""
        appendLog("Scan complete — \(added) new item\(added == 1 ? "" : "s") queued.\(hiddenNote)", .success)

        // Deletions are ALWAYS reconciled (tombstones + resurrections) so
        // restores reflect reality; the toggle only governs whether blobs are
        // physically purged.
        activityDetail = "Checking for deleted photos…"
        await reconcileDeletes(liveIDs: outcome.liveIDs)
        originalClipCandidates = outcome.liveEligible
        activityDetail = nil
        phase = .idle
    }

    /// Live Photos whose clips were in scope at the last scan. Only their
    /// clips are checked by `checkOriginalClips`.
    private var originalClipCandidates = Set<String>()

    /// Edited Live Photos that 1.0.3 or earlier backed up with their edited
    /// clip get their original clip backed up too (see `OriginalClips`). Part
    /// of the run: Pause stops it, and it waits for the run's conditions.
    private func checkOriginalClips() async {
        guard let index else { return }
        let photos = self.photos
        let allowHidden = settings.includeHidden
        let outcome = await OriginalClips.check(
            index, eligible: settings.includeLiveMotion ? originalClipCandidates : [],
            shouldContinue: { await self.waitForFavorableConditions() && !Task.isCancelled },
            // The settings as they are at each clip, not at the last scan.
            stillInScope: { photos.liveClipInScope(localIdentifier: $0, settings: self.settings) },
            clips: { photos.liveClips(localIdentifier: $0, allowHidden: allowHidden) },
            hashOriginal: { await photos.hashOriginalClip(localIdentifier: $0, allowHidden: allowHidden) },
            progress: { done, total in
                self.activityDetail = total == 0 ? nil
                    : "Checking edited Live Photos — \(Format.count(done)) of \(Format.count(total))"
            })
        activityDetail = nil
        if outcome.parked > 0 {
            appendLog("\(Format.count(outcome.parked)) original Live Photo clip\(outcome.parked == 1 ? " falls" : "s fall") outside the current backup settings — set aside, not uploaded.", .info)
        }
        if outcome.left > 0 {
            appendLog("\(Format.count(outcome.left)) Live Photo clip\(outcome.left == 1 ? " is" : "s are") still to be checked for an original. Later backups carry on.", .info)
        }
        guard outcome.queued > 0 || outcome.parked > 0 else { return }
        refreshCounts()
        guard outcome.queued > 0 else { return }
        appendLog("\(Format.count(outcome.queued)) edited Live Photo\(outcome.queued == 1 ? " was" : "s were") backed up with \(outcome.queued == 1 ? "its" : "their") edited motion clip. The original clip\(outcome.queued == 1 ? " is" : "s are") being backed up now. The edited clip\(outcome.queued == 1 ? " stays" : "s stay") in storage.", .info)
    }

    // MARK: Repository chain state

    /// Index-meta keys for repository properties. Our position in the chain
    /// is kept separately (see `ChainPosition`).
    private enum RepoMeta {
        static let salt = "repo.salt"      // blob-naming HMAC salt (hex)
        static let layout = "repo.layout"  // blob key layout (absent = flat)
    }

    /// The repository's blob-naming salt. Minted once at repo init; travels
    /// inside the encrypted checkpoint (the meta table is part of the
    /// snapshot), so an attach/reload recovers it automatically.
    private var repoSalt: String? { index?.metaValue(RepoMeta.salt) }

    /// Whether this repository uses the sharded blob layout (objects/ab/…).
    /// Recorded at init; old repositories stay flat forever — the layout is a
    /// repository property, never a per-device choice.
    var repoSharded: Bool { index?.metaValue(RepoMeta.layout) == Repo.shardedLayout }

    @discardableResult
    private func ensureRepoSalt() throws -> String {
        if let salt = repoSalt { return salt }
        let salt = try Repo.newSaltHex()
        index?.setMeta(RepoMeta.salt, salt)
        guard requireHealthyIndex("saving the repository salt") else {
            throw index?.databaseError ?? CocoaError(.fileWriteUnknown)
        }
        return salt
    }

    /// Stable random ID for THIS device's install. Journals carry it, which is
    /// how a second device writing to the same folder becomes detectable — and
    /// how an interrupted flush recognizes its own head journal. Stored in the
    /// ThisDeviceOnly keychain, NOT UserDefaults: a device-transfer/iCloud
    /// restore clones UserDefaults, and two phones sharing one instance ID
    /// would sail straight past every two-writer check.
    static var instanceID: String {
        let account = "engineInstanceID"
        if let v = AgeKeyManager.shared.deviceScopedValue(account: account) { return v }
        let v = UUID().uuidString.lowercased()
        AgeKeyManager.shared.setDeviceScopedValue(v, account: account)
        UserDefaults.standard.removeObject(forKey: "SnapSiphon.instanceID")   // retire the migratable copy
        return v
    }

    private var repoGeneration: Int? { index?.chainPosition.generation }

    private func repositoryChain(client: S3Client, index: BackupIndex) -> RepositoryChain {
        RepositoryChain(
            client: client, index: index, work: work,
            identity: keyManager.exportSecret().flatMap { try? Age.Identity(bech32: $0) },
            instanceID: Self.instanceID,
            onEvent: { [weak self] event in
                Task { @MainActor in self?.logChainEvent(event) }
            })
    }

    private func logChainEvent(_ event: RepositoryChain.Event) {
        switch event {
        case .conditionalWritesUnsupported:
            appendLog("This provider doesn't support conditional writes — using plain journal writes from now on (the pre-write ownership check and post-write read-back still apply).", .info)
        case .savedWriteLost(let slot):
            appendLog("An unfinished repository write (generation \(slot.gen), \(slot.seq == 0 ? "checkpoint" : "journal \(slot.seq)")) can't be sent again, because its saved copy is missing or damaged. The changes are still in this phone's index. The next write is a full checkpoint in a newer generation, past the old one in case it arrives late.", .warning)
        }
    }

    // MARK: Skip reasons

    /// Skip reasons that scans can prove wrong later (the asset shows up in an
    /// enumeration, in scope) — such rows are re-queued automatically.
    nonisolated static let skipReasonHidden = "In Hidden album (excluded)"
    nonisolated static let skipReasonGone = "Asset no longer in library"
    nonisolated static let skipReasonExcluded = "Outside the current backup settings"
    nonisolated static let recheckableSkipReasons = [skipReasonHidden, skipReasonGone, skipReasonExcluded]
    /// The one permanent reason: nothing to export, ever. These rows are in the
    /// library count but no backup will touch them, so the dashboard's "to back
    /// up" arithmetic treats them as settled.
    nonisolated static let skipReasonNoResource = "No exportable resource"

    /// Reconcile on-device deletions — runs on EVERY scan:
    ///
    /// - Photos removed on-device become **tombstones**, stamped with the time,
    ///   and are immediately marked deleted in the manifest (restores skip them
    ///   by default; `restore.py --all` can still recover un-purged ones).
    /// - Tombstoned photos that have **reappeared** in the library are
    ///   resurrected — the accidental-erase recovery.
    /// - Only when "Purge deleted backups" is on does `purgeTombstones` then
    ///   physically free blobs past the grace period (Object Lock permitting).
    ///
    /// `liveIDs` is every asset the scan just saw (hidden ones included, as far
    /// as iOS shows them) — the definition of "still exists on this phone".
    private func reconcileDeletes(liveIDs: Set<String>) async {
        guard let index else { return }
        // Absence-from-library only means "deleted" under FULL photo access.
        // Under .limited, unselected photos vanish from fetches while still
        // existing on the phone — tombstoning them would mark valid backups
        // deleted (and purge could destroy them).
        guard photoAuth == .authorized else { return }
        // Nor while the phone is locked: Photos may not show everything then.
        guard canUsePlaintext else { return }

        // Resurrect tombstones whose asset is back in the library. Motion-clip
        // records (#live suffix) follow their still's presence.
        var resurrected = 0
        for id in index.tombstonedIdentifiers() where liveIDs.contains(AssetRecord.baseIdentifier(id)) {
            index.resurrect(id); resurrected += 1
        }
        if resurrected > 0 {
            appendLog("\(resurrected) previously-deleted photo\(resurrected == 1 ? "" : "s") reappeared — kept.", .success)
        }

        // Tombstone assets THIS PHONE has seen and uploaded that are no longer
        // anywhere in the library. Rows imported from another install's
        // repository (never seen here) are excluded — a photo this phone never
        // had is not a deletion, and after a take-over on a new device the old
        // rows would otherwise all read as "deleted" and trip the fuse forever.
        let uploadedPairs = index.locallySeenUploadedPairs()
        let orphans = uploadedPairs.filter { !liveIDs.contains(AssetRecord.baseIdentifier($0.id)) }
        // Mass-deletion fuse: if a huge fraction of the archive suddenly reads
        // as deleted, it's far more likely an access/App-state anomaly than a
        // real intent — refuse to tombstone and tell the user.
        if orphans.count > 50 && orphans.count * 4 > uploadedPairs.count {
            appendLog("\(orphans.count) of \(uploadedPairs.count) backed-up photos are missing from the library — refusing to mark them deleted (safety fuse). If this is intentional, delete in smaller batches or reset the index.", .warning)
            return
        }
        // Rows whose asset is gone and that were never stored at this
        // destination: drop them so they don't retry (and fail) forever.
        // Stored photos being repaired are left to the rules above, like any
        // other stored photo. They may never have been on this phone.
        let liveSet = liveIDs
        let now = Date()
        for rec in index.pendingRecords(limit: 100_000)
        where !liveSet.contains(AssetRecord.baseIdentifier(rec.localIdentifier))
            && !index.mayBeStored(rec.localIdentifier) {
            index.hardDeleteRecord(rec.localIdentifier)
        }
        for orphan in orphans { index.markDeleted(orphan.id, at: now) }
        if !orphans.isEmpty {
            // Name names (up to a few) — "3 photos deleted" is unactionable.
            let names = orphans.prefix(4).compactMap { index.record(for: $0.id)?.filename }
                .filter { !$0.isEmpty }
            let sample = names.isEmpty ? "" :
                " (\(names.joined(separator: ", "))\(orphans.count > names.count ? ", …" : ""))"
            // Gentle wording: under the iOS 16+ Face ID lock, a photo moved to
            // the Hidden album is indistinguishable from a deleted one — don't
            // claim "deleted" when we can't know.
            appendLog("\(orphans.count) photo\(orphans.count == 1 ? "" : "s") no longer visible in the library\(sample) — deleted, or moved to the locked Hidden album. Marked deleted in the journal; the backup stays until purged, and anything that reappears is restored automatically.", .warning)
        }

        if resurrected > 0 || !orphans.isEmpty {
            refreshCounts()
            await flushJournal()   // tombstones/resurrections are journal ops
        }

        // Physical space reclamation is opt-in; marking above is unconditional.
        if settings.propagateDeletes {
            activityDetail = "Cleaning up deleted backups…"
            await purgeTombstones()
        }
    }

    /// Physically remove tombstones past the grace period, freeing bucket bytes.
    /// Each is version-deleted; Object Lock rejects any still under retention, so
    /// those stay tombstoned and are retried on a later scan — nothing recent can
    /// be wiped by a bulk mistake.
    /// Manual "Clean up now" status (garbage-collection box in Settings).
    @Published private(set) var gcStatus: String?
    /// True while Clean up now runs. It deletes from storage outside any
    /// backup, so nothing else may start meanwhile: a backup could accept a
    /// file it's about to delete (see `isRunActive`).
    @Published private(set) var cleaningUp = false

    #if DEBUG
    /// Tests stand in for a clean-up's storage work.
    var cleanupWorkForTesting: (() async -> (freed: Int, freedBytes: Int64, blocked: Int))?
    #endif

    /// Run garbage collection on demand — even when automatic purging is off.
    /// Same grace-period rules as the automatic path: recent deletions are the
    /// accident window and are never touched.
    func garbageCollectNow() async {
        guard !isRunActive else {
            gcStatus = "✗ \(Self.busyMessage)"
            return
        }
        guard let index else { return }
        cleaningUp = true
        defer { cleaningUp = false }
        gcStatus = "Cleaning up…"
        let tombstones = index.tombstonedIdentifiers().count
        let stats: (freed: Int, freedBytes: Int64, blocked: Int)
        #if DEBUG
        if let work = cleanupWorkForTesting { stats = await work() } else { stats = await purgeTombstones() }
        #else
        stats = await purgeTombstones()
        #endif
        let waiting = tombstones - stats.freed
        if tombstones == 0 {
            gcStatus = "✓ Nothing to clean up — no deleted backups"
        } else {
            var parts: [String] = []
            if stats.freed > 0 { parts.append("freed \(Format.count(stats.freed)) (\(Format.bytes(stats.freedBytes)))") }
            if stats.blocked > 0 { parts.append("\(stats.blocked) blocked by Object Lock") }
            let inGrace = waiting - stats.blocked
            if inGrace > 0 { parts.append("\(inGrace) still inside the grace period") }
            gcStatus = (stats.freed > 0 ? "✓ " : "") + parts.joined(separator: " · ")
        }
    }

    @discardableResult
    private func purgeTombstones() async -> (freed: Int, freedBytes: Int64, blocked: Int) {
        guard let index, let client = makeClient() else { return (0, 0, 0) }
        let days = min(max(settings.deleteGraceDays, BackupSettings.graceRange.lowerBound),
                       BackupSettings.graceRange.upperBound)
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        guard !index.purgeableRecords(before: cutoff).isEmpty else { return (0, 0, 0) }
        guard let writer = repositoryWriter(client: client, index: index, for: "Cleanup") else { return (0, 0, 0) }
        // Never delete blobs from a repository we can't write to. An
        // outstanding write is settled first, so a purge can't overtake it.
        guard await exclusively({
            guard self.repoConflict == nil,
                  await self.ownsChainHead(client: client, index: index) else { return false }
            return await self.writeCheckpoint(with: writer, onlyIfNeeded: true)
        }) else {
            appendLog("Cleanup skipped — the repository isn't ready to record it.", .warning)
            return (0, 0, 0)
        }
        let records = index.purgeableRecords(before: cutoff)
        guard !records.isEmpty else { return (0, 0, 0) }
        index.markPurgeStarted(records.map(\.localIdentifier))
        guard requireHealthyIndex("starting a cleanup") else { return (0, 0, 0) }

        var freed: [AssetRecord] = []
        var blocked = 0
        // Dedup guard: identical content shares one blob. The blob may only be
        // deleted when NOTHING outside this purge batch references it — a live
        // twin, or a tombstoned twin still inside its grace window (both are
        // restorable and both need the blob). References inside the batch are
        // fine: the blob is deleted once, all batch rows are purged together.
        let batchIDs = Set(records.map(\.localIdentifier))
        var blobHandled = Set<String>()
        for record in records where !record.uuid.isEmpty {
            if Task.isCancelled { break }
            if blobHandled.contains(record.uuid) {
                freed.append(record)                    // twin's blob already freed
                continue
            }
            if index.blobReferencedOutside(record.uuid, excluding: batchIDs) {
                freed.append(record)                    // drop the row, keep the blob
                continue
            }
            let key = client.fullKey(for: Repo.objectKey(uuid: record.uuid, sharded: repoSharded))
            do {
                let versions: [S3Client.ObjectVersion]
                var supportsVersionListing = true
                do {
                    versions = try await S3Client.withRetries {
                        try await client.listVersions(forKey: key)
                    }
                } catch S3Error.http(let code, _) where code == 400 || code == 405 || code == 501 {
                    // Minimal/unversioned S3 servers may not implement the
                    // version-listing API at all (and say so as 501, 405, or
                    // a 400 that would otherwise read as "blocked by Object
                    // Lock" forever). Their ordinary DELETE is the complete
                    // physical deletion operation — and absence is still
                    // HEAD-confirmed below before anything is journaled.
                    supportsVersionListing = false
                    versions = []
                }
                for v in versions {
                    try await S3Client.withRetries {
                        try await client.deleteObjectVersion(key: key, versionId: v.versionId)
                    }
                }
                // Unversioned/minimal S3 servers return no versions. Delete
                // the ordinary object there; on versioned stores HEAD is nil
                // after every version and marker above has been removed.
                if try await client.headObject(key: key) != nil {
                    try await S3Client.withRetries { try await client.deleteObject(key: key) }
                }
                // Never journal a purge from a partial page or optimistic
                // delete response: re-list and HEAD-confirm physical absence.
                let remaining = supportsVersionListing
                    ? try await S3Client.withRetries { try await client.listVersions(forKey: key) }
                    : []
                let stillCurrent = try await client.headObject(key: key) != nil
                if remaining.isEmpty && !stillCurrent {
                    freed.append(record)
                    blobHandled.insert(record.uuid)
                } else {
                    blocked += 1
                }
            } catch {
                blocked += 1                            // listing failed — retry later
            }
        }
        if !freed.isEmpty {
            // The deletion tombstone was journaled when the photo disappeared.
            // Once absence is confirmed above, journal the final purge. The
            // rows go in the same transaction, so no checkpoint can include
            // them after that. If this fails, the tombstones stay and are
            // purged again next time, which is harmless.
            await flushJournal(purging: freed)
            let names = freed.prefix(4).map(\.filename).filter { !$0.isEmpty }
            let sample = names.isEmpty ? "" :
                " (\(names.joined(separator: ", "))\(freed.count > names.count ? ", …" : ""))"
            appendLog("Freed \(freed.count) deleted backup\(freed.count == 1 ? "" : "s") from the bucket\(sample).", .info)
        }
        if blocked > 0 {
            appendLog("\(blocked) deletion\(blocked == 1 ? "" : "s") still locked — will retry once Object Lock retention expires.", .info)
        }
        refreshCounts()
        return (freed.count, freed.reduce(0) { $0 + $1.byteSize }, blocked)
    }

    // MARK: Journal & checkpoint (the bucket IS the source of truth)

    /// Set when journaling detects another writer (or a chain anomaly) in the
    /// repository. Journaling stops until the user resolves it — two devices
    /// interleaving journals WILL corrupt both backups.
    @Published private(set) var repoConflict: String?
    /// Set when Back Up Now finds an existing repository this install has never
    /// attached to. Upload is blocked until the user picks an option (sheet).
    @Published var pendingAttach: ExistingRepoInfo?
    @Published private(set) var attachStatus: String?
    @Published private(set) var attachProgress: WorkProgress?
    @Published private(set) var checkpointStatus: String?

    struct ExistingRepoInfo: Identifiable, Equatable {
        let id = UUID()
        var generations: Int
        var journalFiles: Int
    }

    /// Raised when Back Up Now points at an EMPTY folder while the cache still
    /// lists uploads from a previous destination.
    @Published var pendingFreshInit: FreshInitInfo?
    struct FreshInitInfo: Identifiable, Equatable {
        let id = UUID()
        var staleUploads: Int
    }
    private var allowInitWithStaleCache = false

    /// User confirmed the fresh-init prompt: requeue every "uploaded" row (the
    /// blobs live elsewhere), then let the next Back Up Now initialize here
    /// and re-establish everything by re-uploading.
    func confirmFreshInitRequeueAll() {
        guard let index else { return }
        guard let n = try? index.startFreshDestination() else {
            requireHealthyIndex("starting at a new destination")
            return
        }
        allowInitWithStaleCache = true
        pendingFreshInit = nil
        refreshCounts()
        appendLog("Re-queued \(Format.count(n)) item\(n == 1 ? "" : "s") for upload to the new destination.", .info)
    }

    /// Uncommitted changes before a mid-run journal write (also always flushed
    /// at the end of every run). User-tunable.
    private var journalFlushThreshold: Int { settings.journalFlushEvery }
    /// Journals per generation before compacting into a fresh checkpoint.
    /// User-tunable.
    private var journalsPerGeneration: Int { settings.checkpointEveryJournals }

    /// The running chain operation, if any. Everything that checks, extends or
    /// replaces our chain position takes its turn here: a journal committed
    /// between a checkpoint's snapshot and its PUT would be missing from the
    /// new generation. Overlapping calls WAIT, then run their own work. Never
    /// skip-and-report-success — purge relies on the result.
    private var chainTask: Task<Bool, Never>?

    /// Not reentrant: `operation` must not call this again.
    private func exclusively(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        while let inflight = chainTask { _ = await inflight.value }
        let task = Task { @MainActor in
            defer { self.chainTask = nil }
            return await operation()
        }
        chainTask = task
        return await task.value
    }

    /// Commit every un-journaled cache change (uploads, tombstones,
    /// resurrections) plus any purges to the next journal
    /// file in the chain. Returns true when there was nothing to do or the
    /// write succeeded. Blobs are already uploaded by the time their entries
    /// are journaled — the upload-before-commit rule.
    @discardableResult
    func flushJournal(purging purged: [AssetRecord] = []) async -> Bool {
        await exclusively { await self.performFlush(purging: purged) }
    }

    private func raiseConflict(_ conflict: RepositoryChain.Conflict) {
        repoConflict = conflict.localizedDescription
        appendLog(conflict.localizedDescription, .error)
    }

    /// Log a failed metadata write, blocking backups if it was a conflict.
    private func reportWriteFailure(_ what: String, _ error: Error) {
        if let conflict = error as? RepositoryChain.Conflict {
            raiseConflict(conflict)
        } else if DeviceLock.explains(error, protectedDataAvailable: canUsePlaintext) {
            appendLog("\(what): \(DeviceLock.Locked().localizedDescription)", .warning)
        } else {
            appendLog("\(what): \(error.localizedDescription)", .error)
        }
    }

    /// Check the bucket's head against our position (see
    /// `RepositoryChain.settleHead`), logging a settled write and raising any
    /// conflict. Returns nil when storage or the index couldn't be read, or an
    /// outstanding write couldn't be settled yet.
    private func settleHead(client: S3Client, index: BackupIndex) async -> RepositoryChain.Head? {
        do {
            let head = try await repositoryChain(client: client, index: index).settleHead()
            switch head {
            case .settled(let slot):
                let what = slot.seq == 0 ? "checkpoint \(slot.gen)" : "journal \(slot.gen)/\(slot.seq)"
                appendLog("Finished an interrupted write — \(what) is confirmed.", .info)
            case .conflict(let conflict):
                raiseConflict(conflict)
            case .empty, .unattached, .current:
                break
            }
            return requireHealthyIndex("checking the repository head") ? head : nil
        } catch let conflict as RepositoryChain.Conflict {
            raiseConflict(conflict)
            return .conflict(conflict)
        } catch {
            appendLog("Could not confirm the repository head: \(error.localizedDescription) No new repository changes will be written until this works.", .warning)
            return nil
        }
    }

    /// Whether this device is attached and holds the chain head, after
    /// settling any interrupted write of its own.
    private func ownsChainHead(client: S3Client, index: BackupIndex) async -> Bool {
        switch await settleHead(client: client, index: index) {
        case .current, .settled: return true
        case .empty, .unattached, .conflict, nil: return false
        }
    }

    private func performFlush(purging purged: [AssetRecord]) async -> Bool {
        guard let index, let client = makeClient() else { return false }
        guard repoConflict == nil else { return false }
        guard repoGeneration != nil else { return false }   // repo not attached yet
        guard requireHealthyIndex("preparing a journal") else { return false }

        let destination = client.config.destinationID
        do {
            if index.unjournaledCount() == 0, purged.isEmpty, try index.pendingWrite() == nil,
               try !index.needsCheckpoint(for: destination) { return true }
        } catch {
            reportWriteFailure("Could not read the repository state", error)
            return false
        }
        guard let writer = repositoryWriter(client: client, index: index, for: "Journal") else { return false }
        guard await ownsChainHead(client: client, index: index),
              await writeCheckpoint(with: writer, onlyIfNeeded: true) else { return false }
        do {
            guard let journal = try await writer.writeJournal(purging: purged) else { return true }
            guard requireHealthyIndex("recording a journal commit") else { return false }
            let (slot, entries) = (journal.slot, journal.entries)
            // Break the commit down by operation so deletions are visible in
            // the activity feed, not buried inside "N changes".
            var parts: [String] = []
            let adds = entries.filter { $0.op == .add }.count
            let deletes = entries.filter { $0.op == .delete }.count
            let purges = entries.filter { $0.op == .purge }.count
            if adds > 0 { parts.append("\(adds) added") }
            if deletes > 0 { parts.append("\(deletes) deleted") }
            if purges > 0 { parts.append("\(purges) purged") }
            appendLog("Journal \(slot.gen)/\(slot.seq) committed — \(parts.isEmpty ? "\(entries.count) changes" : parts.joined(separator: " · ")).", .info)
            PewPew.shared.play(.journal)
            // Compaction: enough journals → roll a fresh self-contained
            // generation (checkpoint carries the whole state).
            if slot.seq + 1 > journalsPerGeneration {
                await writeCheckpoint(with: writer)
            }
            return true
        } catch {
            reportWriteFailure("Journal write failed (changes stay queued)", error)
            return false
        }
    }

    /// nil, after logging why, if a recipient is invalid or there are none.
    private func repositoryWriter(client: S3Client, index: BackupIndex,
                                  for what: String) -> RepositoryWriter? {
        do {
            let recipients = try keyManager.validatedRecipients()
            guard !recipients.isEmpty else { return nil }
            return RepositoryWriter(chain: repositoryChain(client: client, index: index),
                                    recipients: recipients, deviceName: UIDevice.current.name,
                                    canUsePlaintext: { self.canUsePlaintext })
        } catch {
            appendLog("\(what) blocked: a configured encryption recipient is invalid. No recipient was silently skipped.", .error)
            return nil
        }
    }

    /// Start a new generation with a checkpoint of the whole index. The
    /// previous one stays in storage, fully self-contained (append-only
    /// friendly). With `onlyIfNeeded`, it's written only if it has to come
    /// before the next journal. Returns false if a write was needed and
    /// failed. Call inside `exclusively`, once the head is settled.
    @discardableResult
    private func writeCheckpoint(with writer: RepositoryWriter,
                                 onlyIfNeeded: Bool = false) async -> Bool {
        do {
            let slot = onlyIfNeeded ? try await writer.writeCheckpointIfNeeded()
                                    : try await writer.writeCheckpoint()
            guard requireHealthyIndex("recording a checkpoint") else { return false }
            if let slot {
                appendLog("Checkpoint written — generation \(slot.gen) begins.", .success)
                PewPew.shared.play(.checkpoint)
            }
            return true
        } catch {
            reportWriteFailure("Checkpoint write failed", error)
            return false
        }
    }

    /// "Write checkpoint now" — flush pending changes, then compact into a new
    /// generation regardless of the rollover threshold.
    func compactNow() async {
        guard repoConflict == nil else { checkpointStatus = "✗ Resolve the repository conflict first"; return }
        guard let index, repoGeneration != nil, let client = makeClient() else {
            checkpointStatus = "✗ No repository yet — run a backup first"; return
        }
        guard let writer = repositoryWriter(client: client, index: index, for: "Checkpoint") else {
            checkpointStatus = "✗ No valid encryption recipient"; return
        }
        checkpointStatus = "Writing checkpoint…"
        guard await flushJournal() else { checkpointStatus = "✗ Could not commit pending changes"; return }
        // A clean cache skips the flush's head check entirely — verify
        // ownership explicitly so a retired-and-revived device can't clobber
        // the new writer's checkpoint.
        _ = await exclusively {
            guard await self.ownsChainHead(client: client, index: index) else {
                self.checkpointStatus = "✗ Could not confirm this device holds the repository head (see activity log)"
                return false
            }
            let written = await self.writeCheckpoint(with: writer)
            self.checkpointStatus = written
                ? "✓ Checkpoint written — repository compacted"
                : "✗ Checkpoint write failed (see activity log)"
            return written
        }
    }

    /// Called before the first upload of a pipeline. Returns true when the
    /// repository is ready to receive journals. On a fresh cache pointed at a
    /// bucket that ALREADY contains a repository, this refuses to proceed and
    /// raises the attach sheet — silently taking over someone else's chain (or
    /// double-writing it) is the one unrecoverable mistake this design has.
    func prepareRepository() async -> Bool {
        await exclusively { await self.performPrepare() }
    }

    private func performPrepare() async -> Bool {
        guard let index, let client = makeClient() else { return false }
        guard requireHealthyIndex("checking the repository") else { return false }
        if repoConflict != nil {
            appendLog("Backup blocked — resolve the repository conflict first.", .error)
            return false
        }
        guard let writer = repositoryWriter(client: client, index: index, for: "Backup") else { return false }
        // Checked even when attached, before any new blobs upload: same-folder
        // multi-device use is unsupported, so any foreign advance or history
        // gap is a hard conflict.
        switch await settleHead(client: client, index: index) {
        case .current, .settled: return await writeCheckpoint(with: writer, onlyIfNeeded: true)
        case .conflict, nil: return false
        case .empty: return await initializeRepository(index: index, writer: writer)
        case .unattached(let slots):
            // Existing repository, and this install has no position in it.
            let gens = Set(slots.map(\.gen))
            pendingAttach = ExistingRepoInfo(generations: gens.count,
                                             journalFiles: slots.filter { $0.seq > 0 }.count)
            appendLog("This folder already contains a SnapSiphon repository (\(gens.count) generation\(gens.count == 1 ? "" : "s")). Backup is paused until you choose how to attach — see the prompt.", .warning)
            return false
        }
    }

    /// Start a repository in an empty bucket or folder, normally at generation 1.
    private func initializeRepository(index: BackupIndex, writer: RepositoryWriter) async -> Bool {
        // If the cache still lists uploads, they came from a DIFFERENT
        // destination — a checkpoint written now would claim backups this
        // bucket doesn't hold. Requeue them first (content addressing makes
        // re-upload skip nothing that is actually present) so the repository
        // never lies.
        let stale = index.storedPhotoCount()
        if stale > 0, !allowInitWithStaleCache {
            pendingFreshInit = FreshInitInfo(staleUploads: stale)
            appendLog("This folder is empty, but the index lists \(Format.count(stale)) backups from a previous destination. Choose how to proceed — see the prompt.", .warning)
            return false
        }
        allowInitWithStaleCache = false
        appendLog("Initializing repository…", .info)
        do {
            // Nothing is stored here yet. This also forgets tombstones, which
            // the prompt above doesn't count.
            try index.startFreshDestination()
            // Salt and layout must exist BEFORE the checkpoint so the snapshot
            // carries them (readers learn both from it).
            try ensureRepoSalt()
        } catch {
            appendLog("Could not initialize the repository: \(error.localizedDescription)", .error)
            return false
        }
        index.setMeta(RepoMeta.layout, Repo.shardedLayout)
        guard requireHealthyIndex("initializing repository metadata") else { return false }
        return await writeCheckpoint(with: writer)
    }

    /// Rebuild the local cache from the bucket: newest complete checkpoint,
    /// then every journal after it, verifying the tamper-evidence chain. On
    /// success this device owns the chain head (it may append next).
    @discardableResult
    func restoreIndexFromRepo() async -> Bool {
        // Called from the attach prompt too, once Back Up Now has stopped to
        // show it, so only work that's still going counts.
        guard runTask == nil, pipelineTask == nil, drainingTask == nil, !phase.isActive,
              !verifying, !cleaningUp else {
            attachStatus = "✗ \(Self.busyMessage)"
            return false
        }
        return await exclusively { await self.performRestoreIndex() }
    }

    private func performRestoreIndex() async -> Bool {
        guard let index, let client = makeClient() else {
            attachStatus = "✗ Storage not configured"; return false
        }
        guard let secret = keyManager.exportSecret(), let identity = try? Age.Identity(bech32: secret) else {
            attachStatus = "✗ This phone has no private key that can decrypt the repository"
            return false
        }
        attachProgress = WorkProgress(
            title: "Reading repository", completed: 1, total: 3,
            detail: "Reading the newest checkpoint…")
        defer { attachProgress = nil }
        attachStatus = "Reading repository…"
        let scratch = work.plaintext.appendingPathComponent("reload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let replay = try await repositoryReplay(client: client, identity: identity,
                                                    step: 2, of: 3).run(in: scratch)
            attachProgress = WorkProgress(
                title: "Finalizing local index", completed: 3, total: 3,
                detail: "Saving the verified repository…")
            // Nothing local has changed until this point.
            try index.adopt(replay, destination: client.config.destinationID,
                            tempDir: work.plaintext)
            guard requireHealthyIndex("saving the reloaded repository") else { return false }
            try ensureRepoSalt()   // pre-salt repos: mint one now (rides the next checkpoint)
            repoConflict = nil
            pendingAttach = nil
            refreshCounts()
            let c = index.counts()
            attachProgress = WorkProgress(
                title: "Repository loaded", completed: 3, total: 3,
                detail: "\(Format.count(c.uploaded)) backed-up items")
            let unconfirmed = try index.unconfirmedRecords().count
            let unchecked = unconfirmed == 0 ? "" :
                " \(Format.count(unconfirmed)) more \(unconfirmed == 1 ? "was" : "were") being repaired by an older version. They aren't counted, and are looked for in storage before the next checkpoint."
            let recovered = replay.recovered == 0 ? "" :
                " This includes changes from \(replay.recovered) journal\(replay.recovered == 1 ? "" : "s") that the newest checkpoint was missing. This only checks one generation back, so if an older version already built on an affected backup, some changes may still be missing. Restore scripts can't see the recovered changes until the next backup writes a new checkpoint. After that, scripts exported by version 0.2 or later can, so run a backup before relying on one."
            attachStatus = "✓ Loaded \(Format.count(c.uploaded)) backed-up item\(c.uploaded == 1 ? "" : "s") (generation \(replay.position.generation ?? 0), \(replay.journals) journal\(replay.journals == 1 ? "" : "s")).\(recovered)\(unchecked) This device now owns the journal chain. Its next backup starts with a new checkpoint."
            appendLog(attachStatus!, .success)
            return true
        } catch {
            let reason = DeviceLock.explains(error, protectedDataAvailable: canUsePlaintext)
                ? DeviceLock.Locked().localizedDescription : error.localizedDescription
            attachStatus = "✗ \(reason)"
            appendLog("Reload from repository failed, and the local index wasn't changed: \(reason)", .error)
            return false
        }
    }

    private func repositoryReplay(client: S3Client, identity: Age.Identity,
                                  step: Int, of steps: Int) -> RepositoryReplay {
        RepositoryReplay(client: client, identity: identity, work: work,
                         canUsePlaintext: { self.canUsePlaintext }) { [weak self] number, total in
            Task { @MainActor in
                // Late updates must not bring back a finished progress bar.
                guard let self, self.attachProgress != nil,
                      self.attachProgress!.completed <= step else { return }
                self.attachProgress = WorkProgress(
                    title: "Replaying history", completed: step, total: steps,
                    detail: "Journal \(number) of \(total)")
            }
        }
    }

    /// "Verify match" for the attach sheet: read the repository into a
    /// throwaway index, enumerate the actual Apple Photos library, and compare
    /// those two sources without touching the real cache or repository.
    /// Exact PhotoKit identifiers are strongest; unique filename + capture time
    /// + media-kind matches cover identifiers that changed after migration.
    /// Blob presence and size are checked separately from library provenance.
    func compareWithRepo() async {
        guard makeClient() != nil else {
            attachStatus = "✗ Storage not configured"; return
        }
        guard let secret = keyManager.exportSecret(), let identity = try? Age.Identity(bech32: secret) else {
            attachStatus = "✗ This phone has no private key that can decrypt the repository"; return
        }
        if !photoAuth.canRead {
            await requestPhotoAccess()
        }
        guard photoAuth.canRead else {
            attachStatus = "✗ Photos access is required to compare this repository with the Apple Photos library"
            return
        }

        let limitedAccess: Bool
        switch photoAuth {
        case .limited: limitedAccess = true
        default: limitedAccess = false
        }

        attachProgress = WorkProgress(
            title: "Reading repository", completed: 1, total: 4,
            detail: "Finding and decrypting a checkpoint…")
        defer { attachProgress = nil }
        attachStatus = "Reading and chain-checking repository…"
        let scratchDir = work.plaintext.appendingPathComponent("compare-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        do {
            try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
            guard let client = makeClient() else {
                attachStatus = "✗ Storage configuration changed during comparison"; return
            }
            let replay = try await repositoryReplay(client: client, identity: identity,
                                                    step: 2, of: 4).run(in: scratchDir)
            let scratch = replay.index

            attachStatus = "Enumerating Apple Photos…"
            attachProgress = WorkProgress(
                title: "Scanning Apple Photos", completed: 3, total: 4,
                detail: "Reading asset identifiers and original-file metadata…")
            let photos = self.photos
            let libraryRecords = await Task.detached(priority: .utility) {
                photos.comparisonRecords()
            }.value
            let repositoryRecords = scratch.allUploaded()
            let unconfirmed = try scratch.unconfirmedRecords().count
            if let error = scratch.databaseError { throw error }
            let match = RepositoryLibraryMatcher.compare(
                repository: repositoryRecords,
                library: libraryRecords)

            // Blob presence and size under objects/ (both come free with LIST).
            attachStatus = "Checking repository blobs…"
            attachProgress = WorkProgress(
                title: "Checking backup files", completed: 4, total: 4,
                detail: "Listing encrypted blobs from storage…")
            var blobs: [String: Int64] = [:]
            var pages = client.listing(subPrefix: "objects/")
            while let page = try await pages.next() {
                for o in page.objects {
                    // Last path component = the blob address, in both the
                    // flat and sharded (objects/ab/…) layouts.
                    if let addr = o.key.split(separator: "/").last {
                        blobs[String(addr)] = o.size
                    }
                }
                attachProgress = WorkProgress(
                    title: "Checking backup files", completed: 4, total: 4,
                    detail: "\(Format.count(blobs.count)) encrypted blobs listed")
            }

            // Deduplicated files: several library records may intentionally
            // share one content-addressed blob.
            var expectedSizes: [String: Int64] = [:]
            for record in repositoryRecords where expectedSizes[record.uuid] == nil {
                expectedSizes[record.uuid] = record.byteSize
            }
            let missingBlobs = expectedSizes.keys.filter { blobs[$0] == nil }.count
            let wrongSizedBlobs = expectedSizes.filter { uuid, expected in
                guard let actual = blobs[uuid] else { return false }
                return expected > 0 && actual != expected
            }.count

            let repositoryHasHiddenRecords = repositoryRecords.contains(where: \.hidden)
            let allLibraryRecordsFound = match.repositoryCount > 0 && match.repositoryNotFound == 0
            let blobsHealthy = missingBlobs == 0 && wrongSizedBlobs == 0
            let headline: String
            if allLibraryRecordsFound && blobsHealthy && unconfirmed > 0 {
                headline = "⚠ Photos match, but some couldn't be checked"
            } else if allLibraryRecordsFound && blobsHealthy {
                headline = "✓ Repository matches this Photos library"
            } else if allLibraryRecordsFound {
                headline = "⚠ Photos match, but repository files have problems"
            } else if match.repositoryCount == 0 {
                headline = "⚠ Repository has no active backup records"
            } else if match.matchedCount == 0 {
                headline = "⚠ No match with the visible Photos library"
            } else {
                headline = "⚠ Partial Photos-library match"
            }
            var lines = [
                headline,
                "Repository: \(Format.count(match.repositoryCount)) active record\(match.repositoryCount == 1 ? "" : "s") · Photos visible: \(Format.count(match.libraryCount)) resource\(match.libraryCount == 1 ? "" : "s")",
                "Found in Photos: \(Format.count(match.matchedCount)) (\(Format.count(match.exactIdentifierMatches)) exact ID\(match.metadataMatches > 0 ? " · \(Format.count(match.metadataMatches)) unique metadata" : ""))"
            ]
            if match.repositoryNotFound > 0 {
                lines.append("• \(Format.count(match.repositoryNotFound)) repository record\(match.repositoryNotFound == 1 ? "" : "s") not found in the visible Photos library")
            }
            let healthyBlobs = expectedSizes.count - missingBlobs - wrongSizedBlobs
            lines.append("Bucket blobs: \(Format.count(healthyBlobs)) present with expected size\(missingBlobs > 0 ? " · \(Format.count(missingBlobs)) missing" : "")\(wrongSizedBlobs > 0 ? " · \(Format.count(wrongSizedBlobs)) wrong size" : "")")
            if limitedAccess {
                lines.append("• Photos access is Limited, so unmatched records are inconclusive until Full Access is granted.")
            } else if match.repositoryNotFound > 0 && repositoryHasHiddenRecords {
                lines.append("• Hidden-album records may be invisible while its Face ID lock is enabled.")
            }
            if match.metadataMatches > 0 {
                lines.append("• Metadata matches are best-effort; originals were not downloaded or hashed.")
            }
            if unconfirmed > 0 {
                lines.append("• \(Format.count(unconfirmed)) more item\(unconfirmed == 1 ? " was" : "s were") being repaired by an older version, and \(unconfirmed == 1 ? "isn't" : "aren't") included here. After a take-over or reload, they're looked for in storage before the next checkpoint.")
            }
            if replay.recovered > 0 {
                lines.append("• The newest checkpoint is missing changes from \(replay.recovered) earlier journal\(replay.recovered == 1 ? "" : "s"). They're included here, but restore scripts can't see them. This only checks one generation back, so others may be missing. To let scripts exported by version 0.2 or later see the recovered changes, take over or reload this repository, then run a backup.")
            }
            lines.append("This check is read-only. A match does not prove another device has stopped writing; retire the old writer before taking over.")
            attachProgress = WorkProgress(
                title: "Comparison complete", completed: 4, total: 4,
                detail: "\(Format.count(match.matchedCount)) of \(Format.count(match.repositoryCount)) active records found in Photos")
            attachStatus = lines.joined(separator: "\n")
        } catch {
            let reason = DeviceLock.explains(error, protectedDataAvailable: canUsePlaintext)
                ? DeviceLock.Locked().localizedDescription : error.localizedDescription
            attachStatus = "✗ \(reason)"
            appendLog("Repository/Photos comparison failed: \(reason)", .error)
        }
    }

    /// Build the break-glass restore script (bucket creds + age secret baked in),
    /// gated behind Face ID / passcode. Nil if storage isn't configured or auth
    /// fails. Without an on-device identity, the script carries a placeholder
    /// the user must fill with a secret key.
    /// `includeSecrets: false` builds the prompting variant — no SECRET_KEY, SESSION_TOKEN or
    /// AGE_SECRET in the file, the script asks at run time — and therefore
    /// needs no biometric gate (the remaining contents identify the bucket but
    /// can't read it).
    func buildRestoreScript(includeSecrets: Bool = true) async -> String? {
        guard s3Config.isComplete, let creds = S3CredentialStore.load() else { return nil }
        guard includeSecrets else {
            return RestoreScript.build(config: s3Config, credentials: creds,
                                       ageSecret: nil, includeSecrets: false)
        }
        let what = keyManager.hasIdentity ? "bucket credentials and encryption secret key" : "bucket credentials"
        guard await DeviceAuth.authenticate(reason: "Export a restore script containing your \(what)") else {
            return nil
        }
        return RestoreScript.build(config: s3Config, credentials: creds,
                                   ageSecret: keyManager.exportSecret(), includeSecrets: true)
    }

    // MARK: Verification

    @Published private(set) var verifying = false {
        didSet { updateIdleTimer() }
    }

    /// "Keep screen on" applies to ALL long foreground work — scanning,
    /// repository checks, uploading, verifying — not just the upload run.
    /// A sleeping screen suspends the app and silently stalls all of them.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled =
            settings.keepScreenOnWhileUploading && (phase.isActive || verifying)
    }
    @Published private(set) var verifyStatus: String?
    @Published private(set) var verifyProgress: WorkProgress?

    /// Egress-free backup verification: pages ListObjectsV2 over `objects/`
    /// (~10 requests per 10k blobs, zero downloads) and checks every uploaded
    /// record's blob exists remotely with the expected size. Missing or
    /// wrong-size blobs are re-queued. The repair checks the blob's content
    /// first and only writes if it's really bad: in place where storage allows
    /// it, under a new name where it doesn't (see `BlobStore`). ETags are ignored — the repository stores its own hashes.
    func verifyBackups() async {
        guard !verifying, !cleaningUp, !phase.isActive, runTask == nil, pipelineTask == nil else { return }
        guard let index, let client = makeClient() else {
            verifyStatus = "✗ Storage not configured"
            return
        }
        verifying = true
        verifyStatus = "Listing encrypted blobs in storage…"
        verifyProgress = WorkProgress(
            title: "Listing storage", completed: 0, total: nil,
            detail: "Waiting for the first page…")
        defer {
            verifying = false
            verifyProgress = nil
        }
        do {
            var remote: [String: Int64] = [:]   // uuid → ciphertext size
            var pages = client.listing(subPrefix: "objects/")
            while let page = try await pages.next() {
                for o in page.objects {
                    // Last path component = blob address (flat or sharded layout).
                    if let addr = o.key.split(separator: "/").last { remote[String(addr)] = o.size }
                }
                verifyStatus = "Listing bucket… \(Format.count(remote.count)) blobs"
                verifyProgress = WorkProgress(
                    title: "Listing storage", completed: remote.count, total: nil,
                    detail: "\(Format.count(remote.count)) encrypted blobs found")
            }

            let uploaded = index.allUploaded().filter { !$0.uuid.isEmpty }
            let deleted = index.deletedRecords().filter { !$0.uuid.isEmpty }
            let totalRecords = uploaded.count + deleted.count
            var checkedRecords = 0
            verifyStatus = "Comparing \(Format.count(totalRecords)) index records with \(Format.count(remote.count)) blobs…"
            verifyProgress = WorkProgress(
                title: "Checking backup records", completed: 0, total: totalRecords,
                detail: "Comparing expected names and ciphertext sizes")
            var ok = 0, missing = 0, mismatched = 0
            for r in uploaded {
                guard let size = remote[r.uuid] else {
                    missing += 1
                    index.requeueForRepair(r.localIdentifier, reason: "Verify: missing from bucket")
                    continue
                }
                if r.byteSize > 0 && size != r.byteSize {
                    mismatched += 1
                    index.requeueForRepair(r.localIdentifier, reason: "Verify: size mismatch")
                } else {
                    ok += 1
                }
                checkedRecords += 1
                if checkedRecords.isMultiple(of: 250) {
                    verifyProgress = WorkProgress(
                        title: "Checking backup records", completed: checkedRecords, total: totalRecords,
                        detail: "\(Format.count(ok)) good · \(missing) missing · \(mismatched) wrong size")
                    await Task.yield()
                }
            }
            // Tombstoned (deleted-but-unpurged) records are still restorable
            // via --all, so their blobs are part of "verified" too. Missing
            // ones are reported, not re-queued — the asset is gone locally.
            var missingTombstones = 0
            for r in deleted {
                if remote[r.uuid] == nil {
                    missingTombstones += 1
                }
                checkedRecords += 1
                if checkedRecords.isMultiple(of: 250) {
                    verifyProgress = WorkProgress(
                        title: "Checking backup records", completed: checkedRecords, total: totalRecords,
                        detail: "\(Format.count(ok)) good · \(missing) missing · \(mismatched) wrong size")
                    await Task.yield()
                }
            }
            verifyProgress = WorkProgress(
                title: "Checking backup records", completed: totalRecords, total: totalRecords,
                detail: "\(Format.count(ok)) good · \(missing) missing · \(mismatched) wrong size")

            // Blobs no cache row references: tombstones already purged from the
            // cache, another install's uploads, or a crash between blob upload
            // and journal commit (harmless by design — never auto-deleted).
            let referenced = index.referencedUUIDs()
            let orphans = remote.keys.filter { !referenced.contains($0) }.count

            refreshCounts()
            let summary = Self.verifySummary(ok: ok, missing: missing, mismatched: mismatched,
                                             unrecorded: index.unjournaledCount())
            verifyStatus = summary.status
            appendLog(summary.log, summary.kind)
            if missingTombstones > 0 {
                appendLog("Verify: \(missingTombstones) deleted-but-unpurged item\(missingTombstones == 1 ? "" : "s") no longer have a blob (removed outside the app?) — a --all restore would skip them.", .warning)
            }
            if orphans > 0 {
                appendLog("Verify: \(orphans) unreferenced blob\(orphans == 1 ? "" : "s") in the bucket (purged tombstones, another install, or an interrupted upload). Harmless.", .info)
            }
        } catch {
            verifyStatus = "✗ \(error.localizedDescription)"
            appendLog("Verify failed: \(error.localizedDescription)", .error)
        }
    }

    /// What Verify reports. Files whose upload isn't recorded in storage yet
    /// can't be restored, so they keep it from saying everything checks out.
    static func verifySummary(ok: Int, missing: Int, mismatched: Int,
                              unrecorded: Int) -> (status: String, log: String, kind: LogEntry.Kind) {
        if missing > 0 || mismatched > 0 {
            return ("⚠ \(Format.count(ok)) ok · \(missing) missing · \(mismatched) wrong size — re-queued",
                    "Verify: \(missing) missing, \(mismatched) wrong size — re-queued for upload.", .warning)
        }
        if unrecorded > 0 {
            return ("⚠ \(Format.count(ok)) blobs present with the expected size, but \(unrecordedMessage(unrecorded))",
                    "Verify: every blob is present, but \(unrecordedMessage(unrecorded))", .warning)
        }
        return ("✓ \(Format.count(ok)) backups verified — every blob present with the expected size",
                "Verify: all \(Format.count(ok)) backups check out.", .success)
    }

    // MARK: Backup run

    /// One-tap entry point for the dashboard: scan for new photos, make sure
    /// the repository is attached (initializing a virgin folder, or raising the
    /// attach prompt when the folder already holds a repository), then upload.
    func backUpNow() {
        guard !demoMode else { return }
        guard runTask == nil, pipelineTask == nil, phase != .scanning, !verifying, !cleaningUp else { return }
        pipelineTask = Task { [weak self] in
            await self?.scan()
            // The repository checks are real network work (LIST + possibly a
            // checkpoint) — show them, don't dead-air on "READY".
            await MainActor.run { [weak self] in
                self?.phase = .preparing
                self?.activityDetail = "Checking the repository…"
            }
            let ready = await self?.prepareRepository() ?? false
            await MainActor.run { [weak self] in
                self?.activityDetail = nil
                if ready { self?.start() }
                else if self?.phase == .scanning || self?.phase == .preparing { self?.phase = .idle }
                self?.pipelineTask = nil
            }
        }
    }

    func start() {
        guard !demoMode else { return }
        guard runTask == nil else { return }
        guard requireHealthyIndex("starting a backup") else { return }
        guard repoConflict == nil, repoGeneration != nil else {
            phase = .failed("Repository is not attached or has a hard conflict. Use Back Up Now to inspect it before uploading.")
            return
        }
        guard isConfigured else {
            appendLog("Finish setup (key + storage) before backing up.", .warning)
            return
        }
        let recipients: [Age.Recipient]
        do {
            recipients = try keyManager.validatedRecipients()
        } catch {
            phase = .failed("A configured encryption recipient is invalid. Backup stopped; no recipient was silently skipped.")
            appendLog("A configured encryption recipient is invalid. Repair the recipient list before backing up.", .error)
            return
        }
        guard !recipients.isEmpty, let client = makeClient() else {
            phase = .failed("Missing key or storage configuration.")
            return
        }
        let salt: String
        do {
            salt = try ensureRepoSalt()
        } catch {
            phase = .failed(error.localizedDescription)
            appendLog("Could not create repository encryption salt: \(error.localizedDescription)", .error)
            return
        }

        phase = .running
        sessionUploaded = 0
        sessionBytes = 0
        consecutiveTransportFailures = 0
        runAbortReason = nil
        sessionStartedAt = Date()
        // One fixed lane per parallel thread — the row count stays put all run.
        let concurrency = max(1, min(settings.parallelUploads, BackupSettings.parallelRange.upperBound))
        uploadLanes = Array(repeating: nil, count: concurrency)
        meter.reset()
        appendLog("Backup started.", .info)
        // Doesn't hold up the backup, and leaves uploads in progress alone.
        Task.detached { await client.cleanUpEarlierUploads() }

        let blobs = BlobStore(client: client, recipients: recipients,
                              identity: keyManager.exportSecret().flatMap { try? Age.Identity(bech32: $0) },
                              work: work, saltHex: salt, shardedLayout: repoSharded,
                              knownName: { [index] in index?.blobName(forPlaintextHash: $0) },
                              current: { [index] in index?.blobState($0) },
                              onChecked: { [index] in index?.settleRepairs(sharing: $1, excluding: $0) },
                              rememberSent: { [index] key, plain, cipher in
                                  guard let index else { throw CocoaError(.fileWriteUnknown) }
                                  try index.rememberSentBlob(key: key, plaintextHash: plain, ciphertextHash: cipher)
                              },
                              sentHashes: { [index] in index?.sentBlobHashes(key: $0, plaintextHash: $1) ?? [] })
        let processor = AssetProcessor(photos: photos, client: client, work: work,
                                       blobs: blobs, allowHidden: settings.includeHidden)

        let draining = drainingTask
        drainingTask = nil
        runGeneration += 1
        let generation = runGeneration
        runTask = Task { [weak self] in
            // Let a just-paused run finish unwinding before touching the same
            // records, so a stale cancellation can't stamp over fresh state.
            await draining?.value
            await self?.runLoop(processor: processor)
            await self?.finishRun(generation: generation)
        }
    }

    /// Resume is deliberately a repository operation, not just a task restart:
    /// re-check the single-writer chain before uploading another blob.
    func resume() {
        guard !demoMode else { return }
        guard runTask == nil, pipelineTask == nil, !verifying, !cleaningUp else { return }
        phase = .preparing
        activityDetail = "Checking the repository before resuming…"
        pipelineTask = Task { [weak self] in
            let ready = await self?.prepareRepository() ?? false
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.activityDetail = nil
                self.pipelineTask = nil
                if ready { self.start() }
                else if self.phase == .preparing { self.phase = .paused }
            }
        }
    }

    func pause() {
        // Nothing to cancel if this is called again while the last run is
        // still finishing, or in demo mode. That run must stay in
        // `drainingTask`, or storage could be changed too soon.
        let draining = runTask
        if let draining {
            draining.cancel()
            drainingTask = draining  // cancellation is cooperative; remember it so a
            runTask = nil            // quick Resume waits for the old run to unwind
        }
        phase = .paused
        waitingReason = nil
        uploadLanes.removeAll()
        appendLog("Paused.", .warning)
        guard let draining else { return }
        Task { [weak self] in
            await draining.value
            await MainActor.run { [weak self] in
                // After Resume and another Pause, this can be a newer run that
                // hasn't finished. Clearing it would let storage be changed.
                guard let self, self.drainingTask == draining else { return }
                self.drainingTask = nil
            }
        }
    }

    /// Ends a run once its uploads are done. The run stays active, and the
    /// dashboard says it's recording the backup, until the end-of-run journal
    /// has been written: until then a restore can't find what was uploaded,
    /// so nothing may say the backup finished, and storage settings stay
    /// locked so a journal can never follow its blobs to a new destination.
    /// It runs for a paused run too, which stays paused.
    private func finishRun(generation: Int) async {
        // A paused run drains asynchronously; if the user already resumed, this
        // cleanup belongs to the OLD run and must not touch the new one.
        guard generation == runGeneration else { return }
        waitingReason = nil
        refreshCounts()
        uploadLanes.removeAll()
        bytesPerSecond = 0
        let abortReason = runAbortReason
        runAbortReason = nil
        let completed = await Self.endRun(
            abortReason: abortReason, wasRunning: phase == .running, uploaded: sessionUploaded,
            // Includes changes a PREVIOUS run failed to commit (they stay
            // flagged in the cache until a flush succeeds). In a task of its
            // own, so pausing the run can't cancel it.
            commit: { await Task { @MainActor in await self.flushJournal() }.value },
            uncommitted: { self.index?.unjournaledCount() ?? 0 },
            show: { phase in
                // Pause or a newer run may have taken over meanwhile.
                guard generation == self.runGeneration,
                      phase == .committing || self.phase == .committing else { return }
                self.phase = phase
            },
            log: { self.appendLog($0, $1) })
        if generation == runGeneration { runTask = nil }
        refreshCounts()
        if completed {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastRunKey)
            rescheduleReminder()   // reset only after an actually-successful run
        }
    }

    static func unrecordedMessage(_ count: Int) -> String {
        "\(Format.count(count)) change\(count == 1 ? " isn't" : "s aren't") recorded in storage yet, so a restore wouldn't include \(count == 1 ? "it" : "them"). The next backup records \(count == 1 ? "it" : "them")."
    }

    /// The end of a run, in order: say it's being recorded, commit, then
    /// decide how it ended from what's still uncommitted. Returns true for a
    /// run that finished with everything recorded.
    static func endRun(abortReason: String?, wasRunning: Bool, uploaded: Int,
                       commit: () async -> Bool, uncommitted: () -> Int,
                       show: (Phase) -> Void,
                       log: (String, LogEntry.Kind) -> Void) async -> Bool {
        let ends = wasRunning || abortReason != nil
        if ends { show(.committing) }
        _ = await commit()   // a failure is logged where it happens
        let left = uncommitted()
        let unrecorded = left > 0 ? " " + unrecordedMessage(left) : ""
        if let abortReason {
            show(.failed(abortReason + unrecorded))
            log(abortReason + unrecorded, .error)
            return false
        }
        guard wasRunning else { return false }   // paused: it stays paused
        guard left == 0 else {
            let message = "Uploaded, but not recorded yet:" + unrecorded + " You don't need to do anything else."
            show(.failed(message))
            log(message, .warning)
            return false
        }
        show(.finished)
        log(uploaded == 0
            ? "Backup finished — everything was already backed up."
            : "Backup finished — \(uploaded) uploaded this session.", .success)
        return true
    }

    // MARK: Per-stream upload slots

    private func beginSlot(_ record: AssetRecord) {
        let slot = UploadSlot(id: record.localIdentifier,
                              filename: record.filename.isEmpty ? "Preparing…" : record.filename,
                              progress: 0,
                              byteSize: record.byteSize,
                              kind: MediaKind.of(record: record))
        // Claim the first idle lane; grow only if somehow all are busy.
        if let i = uploadLanes.firstIndex(where: { $0 == nil }) {
            uploadLanes[i] = slot
        } else {
            uploadLanes.append(slot)
        }
    }

    private func updateSlot(_ id: String, filename: String? = nil, byteSize: Int64? = nil,
                            phase: AssetProcessor.Phase? = nil, progress: Double? = nil) {
        guard let i = uploadLanes.firstIndex(where: { $0?.id == id }) else { return }
        if let filename { uploadLanes[i]?.filename = filename }
        if let byteSize { uploadLanes[i]?.byteSize = byteSize }
        if let phase, uploadLanes[i]?.phase != phase {
            uploadLanes[i]?.phase = phase
            switch phase {
            case .exporting: PewPew.shared.play(.export)
            case .encrypting: PewPew.shared.play(.encrypt)
            case .uploading: PewPew.shared.play(.upload)
            }
        }
        if let progress, let slot = uploadLanes[i] {
            // Feed the throughput meter from byte-level progress, not file
            // completions — a single long video used to starve the 5s window
            // for minutes and the speed gauge read "—".
            let delta = (progress - slot.progress) * Double(slot.byteSize)
            if delta > 0 {
                meter.record(bytes: Int64(delta))
                bytesPerSecond = meter.bytesPerSecond()
            }
            uploadLanes[i]?.progress = progress
        }
    }

    private func endSlot(_ id: String) {
        // Free the lane (keep the row) so the next file reuses this position.
        if let i = uploadLanes.firstIndex(where: { $0?.id == id }) { uploadLanes[i] = nil }
        // If the worker slider was lowered mid-run, let excess lanes drain away:
        // trailing idle rows disappear as their files finish (never mid-upload).
        let target = max(1, min(settings.parallelUploads, BackupSettings.parallelRange.upperBound))
        while uploadLanes.count > target, let last = uploadLanes.last, last == nil {
            uploadLanes.removeLast()
        }
    }

    private func runLoop(processor: AssetProcessor) async {
        guard let index else { return }
        // Convert the MB/s knob to bytes/s once per run (0 = unlimited). The
        // limit is TOTAL: divided across lanes so N parallel uploads can't
        // multiply it.
        let totalBudget = settings.speedLimitMBps * 1_000_000
        let bytesPerSecond = totalBudget > 0 ? totalBudget / Double(workerTarget) : 0
        let includePhotos = settings.includePhotos
        let includeVideos = settings.includeVideos
        let includeLiveMotion = settings.includeLiveMotion
        // Live worker count: refreshed at every refill, so moving the slider
        // mid-run takes effect as files finish — more lanes spawn up to the new
        // target, or excess lanes drain away.
        let initialTarget = workerTarget

        if await !waitForFavorableConditions() { return }

        // Preflight: one cheap LIST against the endpoint before exporting and
        // encrypting anything. A self-hosted node that's offline (or a tailnet
        // the phone isn't on) should fail in seconds with a clear message, not
        // churn the entire queue through export→encrypt→retry→fail.
        do {
            try await S3Client.withRetries(attempts: 2) { try await processor.client.testConnection() }
        } catch {
            runAbortReason = "Storage endpoint unreachable — server offline, or this network can't reach it (Tailscale/VPN off?). Nothing was uploaded; backup will retry next run."
            return
        }

        // Queues any original clips still to back up, so this run uploads them.
        await checkOriginalClips()
        if Task.isCancelled { return }

        // Continuous refill — one new file starts the moment any lane frees up.
        // The old design processed fixed batches of 200 with a barrier at the
        // end of each: a multi-GB video in flight at a batch boundary idled
        // every other lane until it finished. No batches, no barrier, no stall.
        var inFlight = Set<String>()
        var attempted = Set<String>()   // one try per record per run; failures wait for the next run

        let photos = self.photos
        await withTaskGroup(of: String.self) { group in
            var target = initialTarget
            // The settings now, not at the start of the run: refreshed below
            // every time a lane frees up.
            var current = self.settings

            @discardableResult
            func spawnNext() -> Bool {
                let candidates = index.pendingRecords(limit: target * 2 + attempted.count)
                guard let record = candidates.first(where: {
                    !inFlight.contains($0.localIdentifier) && !attempted.contains($0.localIdentifier)
                        // Honour type filters for items queued before a toggle changed.
                        && !($0.mediaType == .photo && !includePhotos)
                        && !($0.mediaType == .video && !includeVideos)
                        && !(AssetRecord.isLiveMotion($0.localIdentifier) && !includeLiveMotion)
                        // A clip the original-clip check queued, under the
                        // settings as they are now.
                        && OriginalClips.mayUpload(index, $0.localIdentifier, stillInScope: {
                            photos.liveClipInScope(localIdentifier: $0, settings: current)
                        })
                }) else { return false }
                inFlight.insert(record.localIdentifier)
                attempted.insert(record.localIdentifier)
                group.addTask { [weak self] in
                    await self?.processOne(record, processor: processor, bytesPerSecond: bytesPerSecond)
                    return record.localIdentifier
                }
                return true
            }

            while inFlight.count < target, spawnNext() {}
            while let finished = await group.next() {
                inFlight.remove(finished)
                if postponedByLock.remove(finished) != nil { attempted.remove(finished) }
                if Task.isCancelled { continue }                      // drain without refilling
                // Circuit breaker: several consecutive transport failures means
                // the endpoint died mid-run — stop cleanly instead of failing
                // every remaining file one by one.
                if consecutiveTransportFailures >= 3 {
                    runAbortReason = "Storage endpoint became unreachable mid-backup — pausing the run. Uploaded files are safe; the rest retry next run."
                    group.cancelAll()
                    continue
                }
                if await !waitForFavorableConditions() { continue }   // park refills; in-flight uploads run on
                // Journal every ~25 uploads so a mid-run crash loses at most a
                // small tail of uncommitted (but re-flushable) changes.
                let unjournaled = self.pendingJournalCount()
                if unjournaled >= journalFlushThreshold {
                    await self.flushJournal()
                }
                // Top up to the (possibly changed) worker target.
                target = self.workerTarget
                current = self.settings
                while inFlight.count < target, spawnNext() {}
            }
        }
        refreshCounts()
    }

    /// Blocks until the user's network/battery gates all open, or the task is
    /// cancelled. Returns false if cancelled while waiting.
    private func waitForFavorableConditions() async -> Bool {
        while !Task.isCancelled {
            let reason = canUsePlaintext ? conditions.blockReason(for: settings)
                : "Waiting for the iPhone to be unlocked…"
            if reason == nil {
                if waitingReason != nil { waitingReason = nil }
                return true
            }
            if waitingReason != reason {
                waitingReason = reason
                appendLog(reason!, .warning)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)  // re-check every 3s
        }
        return false
    }

    private func processOne(_ record: AssetRecord, processor: AssetProcessor,
                            bytesPerSecond: Double) async {
        guard let index else { return }
        guard requireHealthyIndex("starting an upload") else {
            runAbortReason = "Local index failed; backup stopped before uploading more data."
            return
        }
        let rid = record.localIdentifier
        beginSlot(record)
        do {
            // Verify flagged this blob, so its presence alone proves nothing.
            // The flag stays until an upload checks the file (see "Repairs"
            // in BackupIndex), so a crash, a skip or a filter change mid-repair
            // can't turn it back into a trusted one.
            let forceUpload = index.needsRepair(rid)
            var uploaded = record
            uploaded.state = .uploading
            uploaded.uploadedAt = nil
            uploaded.lastError = forceUpload ? record.lastError : nil
            index.saveKeepingHidden(uploaded)
            guard requireHealthyIndex("marking an upload in progress") else {
                runAbortReason = "Local index failed; backup stopped before uploading more data."
                endSlot(rid)
                return
            }

            let result = try await processor.process(
                record, forceUpload: forceUpload, bytesPerSecond: bytesPerSecond,
                onMeta: { filename, size in
                    Task { @MainActor in self.updateSlot(rid, filename: filename, byteSize: size) }
                },
                onPhase: { phase in
                    Task { @MainActor in self.updateSlot(rid, phase: phase) }
                },
                onRetry: { attempt, error in
                    Task { @MainActor in
                        let name = record.filename.isEmpty ? "Upload" : record.filename
                        self.appendLog("\(name): transient storage error — retry \(attempt + 1)/3…", .warning)
                    }
                },
                progress: { p in
                    Task { @MainActor in self.updateSlot(rid, progress: p) }
                })

            // Persist what upload time taught us (filename/size/hashes). The
            // row is NOT yet journaled — the blob is safely in the bucket, and
            // the journal entry follows at the next flush (upload-before-
            // commit; a crash in between strands only an ignorable orphan).
            uploaded.state = .uploaded
            uploaded.lastError = nil
            uploaded.uuid = result.uuid          // salted content address
            uploaded.filename = result.filename
            uploaded.byteSize = result.encryptedBytes
            uploaded.uploadedAt = Date()
            uploaded.plaintextHash = result.plaintextHash
            uploaded.ciphertextHash = result.ciphertextHash.isEmpty ? nil : result.ciphertextHash
            uploaded.journaled = false
            // Twins sharing this content move in the same transaction.
            let isSaved = (try? index.recordUpload(uploaded, exportedAsHidden: result.isHidden,
                                                   contentChecked: result.contentChecked,
                                                   movedFrom: result.replacedUUID,
                                                   rewroteBlob: !result.alreadyPresent)) != nil
            guard requireHealthyIndex("recording a completed upload"), isSaved else {
                runAbortReason = "Local index failed after upload; the unreferenced encrypted blob is safe to ignore, and backup has stopped."
                endSlot(rid)
                return
            }
            if result.replacedUUID != nil {
                appendLog("\(result.filename): the stored copy couldn't be verified and storage won't replace it, so a good copy is kept under a new name.", .warning)
            }
            endSlot(rid)
            PewPew.shared.play(result.alreadyPresent ? .dedup : .done)
            consecutiveTransportFailures = 0
            sessionUploaded += 1
            if !result.alreadyPresent {
                // Session totals only — the speed meter is fed by byte-level
                // progress in updateSlot, so recording here would double-count.
                sessionBytes += result.encryptedBytes
            }
            refreshCounts()
        } catch {
            let cancelled = Self.isCancellation(error)
            // Before anything else is made of it: a locked phone can also make
            // a photo look missing. Only try again in this run if it's still
            // locked, as it'll wait for the unlock. Otherwise leave it for the
            // next run, so a lasting error can't repeat endlessly.
            let available = canUsePlaintext
            if !cancelled, DeviceLock.explains(UnsettledEarlierUpload.cause(of: error),
                                               protectedDataAvailable: available) {
                index.postpone(rid, lastError: record.lastError)
                if !available { postponedByLock.insert(rid) }
                endSlot(rid)
                appendLog("\(record.filename.isEmpty ? "A file" : record.filename): \(DeviceLock.Locked().localizedDescription)", .info)
                refreshCounts()
                return
            }
            if !cancelled, S3Client.isTransient(error) { consecutiveTransportFailures += 1 }
            // Permanent conditions must not retry forever: an asset with no
            // exportable resource (an edited Live Photo whose motion clip was
            // stripped, or an asset that vanished) is SKIPPED, not failed.
            if case PhotoLibrary.ExportError.noResource = error {
                let what = AssetRecord.isLiveMotion(rid)
                    ? "Live Photo has no motion clip (edited?)"
                    : "asset has no exportable file"
                index.markSkipped(rid, reason: Self.skipReasonNoResource)
                endSlot(rid)
                appendLog("Skipped \(record.filename.isEmpty ? "an item" : record.filename) — \(what). It won't be retried.", .warning)
                refreshCounts()
                return
            }
            if case PhotoLibrary.ExportError.notFound = error {
                // Asset is gone from the library; the next scan's cleanup
                // tombstones or drops the row properly.
                index.markSkipped(rid, reason: Self.skipReasonGone)
                endSlot(rid)
                refreshCounts()
                return
            }
            if case PhotoLibrary.ExportError.hiddenExcluded = error {
                // Hidden after being queued, with the Hidden-album setting
                // off. Skipped for now; scans requeue it the moment it turns
                // eligible again (unhidden, or the setting turned on).
                index.markSkipped(rid, reason: Self.skipReasonHidden)
                endSlot(rid)
                appendLog("Skipped \(record.filename.isEmpty ? "a photo" : record.filename) — it's in the Hidden album, which isn't backed up (Settings → What to back up → Hidden album).", .info)
                refreshCounts()
                return
            }
            // A row being repaired says so. The repair flag itself is kept
            // whatever the row says.
            let reason = cancelled ? "Cancelled" : error.localizedDescription
            let hadVerify = index.needsRepair(rid)
            index.markFailed(rid, error: hadVerify ? "Verify: retry — \(reason)" : reason)
            endSlot(rid)
            if !cancelled {
                PewPew.shared.play(.fail)
                appendLog("Failed \(record.filename): \(error.localizedDescription)", .error)
            }
        }
    }

    // MARK: Maintenance

    private func pendingJournalCount() -> Int {
        index?.unjournaledCount() ?? 0
    }

    @discardableResult
    func resetIndex() -> Result<Void, Error> {
        guard !isRunActive else {
            appendLog("Local index not cleared. \(Self.busyMessage)", .warning)
            return .failure(Busy())
        }
        guard let index else {
            let error = CocoaError(.fileNoSuchFile)
            appendLog("Could not clear local index: \(error.localizedDescription)", .error)
            return .failure(error)
        }
        do {
            try index.reset()
            repoConflict = nil
            pendingAttach = nil
            refreshCounts()
            appendLog("Local index cleared (repository untouched). The next backup re-inspects the folder — use the attach prompt to reload from the repository, or a fresh folder to start over.", .warning)
            return .success(())
        } catch {
            appendLog("Could not clear local index: \(error.localizedDescription)", .error)
            return .failure(error)
        }
    }

    // MARK: Logging

    private func appendLog(_ message: String, _ kind: LogEntry.Kind) {
        log.insert(LogEntry(date: Date(), message: message, kind: kind), at: 0)
        if log.count > 200 { log.removeLast(log.count - 200) }
    }
}

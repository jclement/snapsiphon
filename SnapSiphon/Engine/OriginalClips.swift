import Foundation

/// Backs up the original motion clip of Live Photos that 1.0.3 and earlier
/// backed up with their edited clip.
///
/// Runs at the start of a backup run, so Pause stops it and it waits for
/// the same Wi-Fi, battery and unlock conditions as uploads. It looks only at
/// clips whose photo was in scope at the last scan, and checks each against
/// the settings as they are now before reading or queueing anything (a run
/// resumed without a new scan may follow a change). A clip it queued that has
/// since left the scope is set aside, not uploaded; a scan brings it back if
/// it comes back into scope.
///
/// What Photos says now doesn't prove what was stored then, and an edited
/// clip may even share the original's name. So a stored clip is taken to be
/// edited without reading only when its recorded file name is a rendered one
/// (FullSizeRender.mov); every other one is compared by hashing the original
/// Photos has now. A clip with no readable original is left for later.
///
/// Each run looks at no more than `maxLooksPerRun` clips and reads no more
/// than `maxHashesPerRun` originals. Clips it hasn't tried go first, then
/// those tried longest ago, so ones that keep failing can't take every turn.
///
/// A clip that differs is queued; the upload then stores the original under
/// its own name (blob names come from the content). The edited clip already
/// in storage is never deleted: nothing refers to it any more, and only a
/// purge of a deleted photo ever removes files. Until the original is stored,
/// checkpoints keep listing the edited one (see "Stored copies" in
/// BackupIndex), so a restore never loses the clip. A clip known to hold the
/// original is never looked at again.
enum OriginalClips {
    /// The clips Photos holds now for one Live Photo.
    struct Clips: Equatable {
        /// The original clip's file name (`.pairedVideo`).
        var originalName: String
        /// File names of edited clips (`.fullSizePairedVideo`), if any.
        var renderNames: [String] = []
    }

    static let queueReason = "Backing up the original Live Photo clip"
    /// Clips looked at, and originals read, per run.
    static let maxLooksPerRun = 500
    static let maxHashesPerRun = 20

    /// Whether the stored clip's recorded file name is a rendered clip's,
    /// which the original's never is. Nothing else decides without reading.
    static func isRenderedName(_ storedName: String, clips: Clips) -> Bool {
        if storedName.lowercased().hasPrefix("fullsizerender") { return true }
        return storedName != clips.originalName && clips.renderNames.contains(storedName)
    }

    struct Outcome: Equatable {
        var queued = 0
        var checked = 0
        /// Not decided this run: no readable original, out of scope, over
        /// the limits, or stopped. Looked at again in a later run.
        var left = 0
        /// Clips this check queued earlier that left the scope, set aside.
        var parked = 0
    }

    /// - Parameters:
    ///   - eligible: identifiers of Live Photos whose clips were in scope at
    ///     the last scan.
    ///   - shouldContinue: waits for the run's conditions; false to stop
    ///     (paused, or the run is ending).
    ///   - stillInScope: whether a Live Photo's clip is in scope under the
    ///     settings as they are now.
    ///   - clips: what Photos holds for a Live Photo, or nil when it can't be
    ///     read now or has no original clip.
    ///   - hashOriginal: SHA-256 of the original clip, or nil if it can't be
    ///     read (or the run was paused while reading it).
    ///   - progress: clips looked at so far, of those this run will look at.
    static func check(_ index: BackupIndex, eligible: Set<String>,
                      maxLooks: Int = maxLooksPerRun, maxHashes: Int = maxHashesPerRun,
                      shouldContinue: () async -> Bool,
                      stillInScope: (_ baseIdentifier: String) -> Bool,
                      now: () -> Date = Date.init,
                      clips: (_ baseIdentifier: String) async -> Clips?,
                      hashOriginal: (_ baseIdentifier: String) async -> String?,
                      progress: (_ done: Int, _ total: Int) -> Void = { _, _ in }) async -> Outcome {
        var outcome = Outcome()
        for id in index.clipsQueuedByTheCheck() where !stillInScope(AssetRecord.baseIdentifier(id)) {
            index.markSkipped(id, reason: BackupEngine.skipReasonExcluded)
            outcome.parked += 1
        }

        let rows = index.uncheckedClips().filter {
            eligible.contains(AssetRecord.baseIdentifier($0.localIdentifier))
        }
        let planned = min(rows.count, maxLooks)
        outcome.left = rows.count - planned
        var looks = 0, hashes = 0
        func queueIfInScope(_ row: AssetRecord, _ base: String) {
            guard stillInScope(base) else { outcome.left += 1; return }
            index.requeue(row.localIdentifier, reason: queueReason)
            outcome.queued += 1
        }
        for row in rows.prefix(planned) {
            progress(looks, planned)
            guard await shouldContinue() else {
                outcome.left += planned - looks
                break
            }
            looks += 1
            let base = AssetRecord.baseIdentifier(row.localIdentifier)
            let attempted = now()
            // Every look counts as a try, so it waits behind the others next
            // run, except one skipped only because no reads are left: that
            // one hasn't been tried, and goes first next time.
            guard stillInScope(base), let now = await clips(base) else {
                index.noteClipAttempt(row.localIdentifier, at: attempted)
                outcome.left += 1
                continue
            }
            if isRenderedName(row.filename, clips: now) {
                index.noteClipAttempt(row.localIdentifier, at: attempted)
                queueIfInScope(row, base)
                continue
            }
            guard hashes < maxHashes else { outcome.left += 1; continue }
            index.noteClipAttempt(row.localIdentifier, at: attempted)
            hashes += 1
            guard let hash = await hashOriginal(base) else { outcome.left += 1; continue }
            if hash == row.plaintextHash {
                index.markClipChecked(row.localIdentifier)
                outcome.checked += 1
            } else {
                queueIfInScope(row, base)
            }
        }
        progress(looks, planned)
        return outcome
    }

    /// Called as a queued row is picked for upload. The settings can change
    /// after the check queued a clip (while it waits on a slow read of another,
    /// say), so a clip it queued whose photo is out of scope now is set aside
    /// here instead of uploaded. Anything else goes ahead.
    static func mayUpload(_ index: BackupIndex, _ localIdentifier: String,
                          stillInScope: (_ baseIdentifier: String) -> Bool) -> Bool {
        guard AssetRecord.isLiveMotion(localIdentifier), index.isQueuedByTheCheck(localIdentifier),
              !stillInScope(AssetRecord.baseIdentifier(localIdentifier)) else { return true }
        index.markSkipped(localIdentifier, reason: BackupEngine.skipReasonExcluded)
        return false
    }
}

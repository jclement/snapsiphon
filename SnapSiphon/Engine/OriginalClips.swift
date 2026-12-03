import Foundation

/// Backs up the original motion clip of Live Photos that 1.0.3 and earlier
/// backed up with their edited clip.
///
/// Runs at the start of a backup run, so Pause stops it and it waits for
/// the same Wi-Fi, battery and unlock conditions as uploads. It only looks
/// at clips whose photo is in scope under the current settings (the scan
/// works that out), and at a bounded number per run, so a large library is
/// done over several runs instead of holding one up.
///
/// What Photos says about an edit now doesn't prove what was stored then:
/// an edit may have been reverted since. So each stored clip is compared
/// with the original clip Photos has now. The cheap signal comes first:
/// 1.0.3 recorded the clip's file name, which for an edited clip is the
/// rendered clip's (FullSizeRender.mov), not the original's (IMG_1234.MOV).
/// Only when names can't decide is the original read and hashed. A clip
/// with no readable original is left to be looked at again later.
///
/// A clip that differs is queued; the upload then stores the original under
/// its own name (blob names come from the content). The edited clip already
/// in storage is never deleted: nothing refers to it any more, and only a
/// purge of a deleted photo ever removes files. Until the original is stored,
/// checkpoints keep listing the edited one (see "Stored copies" in
/// BackupIndex), so a restore never loses the clip. A clip known to hold the
/// original is never looked at again (see `BackupIndex.uncheckedClips`).
enum OriginalClips {
    /// The clips Photos holds now for one Live Photo.
    struct Clips: Equatable {
        /// The original clip's file name (`.pairedVideo`).
        var originalName: String
        /// File names of edited clips (`.fullSizePairedVideo`), if any.
        var renderNames: [String] = []
    }

    enum Verdict: Equatable { case original, edited, unsure }

    static let queueReason = "Backing up the original Live Photo clip"
    /// Clips looked at, and originals read, per run.
    static let maxLooksPerRun = 500
    static let maxHashesPerRun = 20

    /// What the stored clip's recorded file name says.
    static func judge(storedName: String, clips: Clips) -> Verdict {
        guard !storedName.isEmpty else { return .unsure }
        let renders = Set(clips.renderNames)
        if storedName == clips.originalName {
            return renders.contains(storedName) ? .unsure : .original
        }
        if renders.contains(storedName) || storedName.lowercased().hasPrefix("fullsizerender") {
            return .edited
        }
        return .unsure
    }

    struct Outcome: Equatable {
        var queued = 0
        var checked = 0
        /// Not decided this run: no readable original, over the limits, or
        /// stopped. Looked at again next run.
        var left = 0
    }

    /// - Parameters:
    ///   - eligible: identifiers of Live Photos whose clips are in scope now.
    ///   - shouldContinue: waits for the run's conditions; false to stop
    ///     (paused, or the run is ending).
    ///   - clips: what Photos holds for a Live Photo, or nil when it can't be
    ///     read now or has no original clip.
    ///   - hashOriginal: SHA-256 of the original clip, or nil if it can't be
    ///     read (or the run was paused while reading it).
    static func check(_ index: BackupIndex, eligible: Set<String>,
                      maxLooks: Int = maxLooksPerRun, maxHashes: Int = maxHashesPerRun,
                      shouldContinue: () async -> Bool,
                      clips: (_ baseIdentifier: String) async -> Clips?,
                      hashOriginal: (_ baseIdentifier: String) async -> String?,
                      progress: (_ done: Int, _ total: Int) -> Void = { _, _ in }) async -> Outcome {
        let rows = index.uncheckedClips().filter {
            eligible.contains(AssetRecord.baseIdentifier($0.localIdentifier))
        }
        var outcome = Outcome()
        var looks = 0, hashes = 0
        func decide(_ row: AssetRecord, isOriginal: Bool) {
            if isOriginal {
                index.markClipChecked(row.localIdentifier)
                outcome.checked += 1
            } else {
                index.requeue(row.localIdentifier, reason: queueReason)
                outcome.queued += 1
            }
        }
        for (done, row) in rows.enumerated() {
            progress(done, rows.count)
            guard looks < maxLooks, await shouldContinue() else {
                outcome.left += rows.count - done
                break
            }
            looks += 1
            let base = AssetRecord.baseIdentifier(row.localIdentifier)
            guard let now = await clips(base) else { outcome.left += 1; continue }
            switch judge(storedName: row.filename, clips: now) {
            case .original: decide(row, isOriginal: true)
            case .edited: decide(row, isOriginal: false)
            case .unsure:
                guard hashes < maxHashes else { outcome.left += 1; continue }
                hashes += 1
                guard let hash = await hashOriginal(base) else { outcome.left += 1; continue }
                decide(row, isOriginal: hash == row.plaintextHash)
            }
        }
        progress(rows.count, rows.count)
        return outcome
    }
}

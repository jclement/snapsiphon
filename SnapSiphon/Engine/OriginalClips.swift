import Foundation

/// Backs up the original motion clip of Live Photos that 1.0.3 and earlier
/// backed up with their edited clip.
///
/// Each stored clip that isn't known to hold the original yet is looked at
/// once. If its Live Photo hasn't been edited, the stored clip is the
/// original, and nothing else happens. If it has, the original clip is hashed;
/// when that differs from what's stored, the row is queued, and the normal
/// upload stores the original under its own name (blob names come from the
/// content). The edited clip already in storage is never deleted: nothing
/// refers to it any more, and only a purge of a deleted photo ever removes
/// files. Until the original is stored, checkpoints keep listing the edited
/// one (see "Stored copies" in BackupIndex), so a restore never loses the clip.
///
/// A clip is never looked at again once it's known to hold the original:
/// the row is marked when the check finds it does, and whenever a clip is
/// uploaded. One that can't be looked at now (not found, or in the Hidden
/// album while that isn't backed up) is looked at again next time.
enum OriginalClips {
    /// What Photos says about a Live Photo's clips.
    enum State: Equatable {
        case unavailable
        case unedited
        case edited(originalHash: String)
    }

    static let queueReason = "Backing up the original Live Photo clip"

    /// Returns how many clips were queued.
    @discardableResult
    static func check(_ index: BackupIndex,
                      inspect: (_ baseIdentifier: String) async -> State) async -> Int {
        var queued = 0
        for row in index.uncheckedClips() {
            switch await inspect(AssetRecord.baseIdentifier(row.localIdentifier)) {
            case .unavailable:
                continue
            case .unedited:
                index.markClipChecked(row.localIdentifier)
            case .edited(let originalHash):
                if originalHash == row.plaintextHash {
                    index.markClipChecked(row.localIdentifier)
                } else {
                    index.requeue(row.localIdentifier, reason: queueReason)
                    queued += 1
                }
            }
        }
        return queued
    }
}

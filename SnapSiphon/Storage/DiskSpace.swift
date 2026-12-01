import Foundation
import Photos

/// Recognises "the phone is full" among the many errors that can mean it.
/// Deliberately works from the failed write: asking for free space up front
/// would be out of date by the time a large video is written, and would need
/// an entry in the privacy manifest.
enum DiskSpace {
    struct Full: Error, LocalizedError {
        var errorDescription: String? {
            "This iPhone doesn't have enough free space to back up this file. An encrypted copy is made before uploading, and checking a stored file needs room to download it. Free up space, then back up again."
        }
    }

    /// `error`, or `Full` when a full disk is what caused it.
    static func clarify(_ error: Error) -> Error {
        isFull(error as NSError) ? Full() : error
    }

    private static func isFull(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError),
             (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)),
             (PHPhotosErrorDomain, PHPhotosError.Code.notEnoughSpace.rawValue):
            return true
        default:
            return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isFull) ?? false
        }
    }
}

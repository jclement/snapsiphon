import Photos
import XCTest
@testable import SnapSiphon

/// Which of an asset's PhotoKit resources is backed up. The lists are the
/// resources Photos reports for each kind of asset.
final class PhotoResourceTests: XCTestCase {
    private func original(_ types: [PHAssetResourceType], video: Bool = false) -> PHAssetResourceType? {
        PhotoLibrary.originalResource(among: types, isVideo: video).map { types[$0] }
    }

    private func motion(_ types: [PHAssetResourceType]) -> PHAssetResourceType? {
        PhotoLibrary.motionResource(among: types).map { types[$0] }
    }

    /// An edited Live Photo has both clips. The original goes with the
    /// original still, whatever order Photos lists them in.
    func testEditedLivePhotoKeepsItsOriginalClip() {
        let edited: [PHAssetResourceType] = [.photo, .pairedVideo, .fullSizePhoto, .fullSizePairedVideo,
                                             .adjustmentData, .adjustmentBasePairedVideo]
        XCTAssertEqual(motion(edited), .pairedVideo)
        XCTAssertEqual(motion(edited.reversed()), .pairedVideo)
        XCTAssertEqual(original(edited), .photo)
        XCTAssertEqual(original(edited.reversed()), .photo)
    }

    func testUneditedLivePhoto() {
        let types: [PHAssetResourceType] = [.photo, .pairedVideo]
        XCTAssertEqual(original(types), .photo)
        XCTAssertEqual(motion(types), .pairedVideo)
    }

    /// Only the edited clip is left: that's still better than no clip.
    func testOnlyTheEditedClip() {
        XCTAssertEqual(motion([.fullSizePhoto, .fullSizePairedVideo, .adjustmentData]), .fullSizePairedVideo)
        XCTAssertEqual(original([.fullSizePhoto, .fullSizePairedVideo, .adjustmentData]), .fullSizePhoto)
    }

    func testVideos() {
        XCTAssertEqual(original([.fullSizeVideo, .video, .adjustmentData], video: true), .video)
        XCTAssertEqual(original([.adjustmentData, .fullSizeVideo], video: true), .fullSizeVideo)
        XCTAssertNil(motion([.video]))
    }

    /// With no photo or video data, there's nothing to back up. Adjustment
    /// data (an edit's recipe) or a stray clip must never stand in for it.
    func testNothingButOtherKindsOfFile() {
        XCTAssertNil(original([.adjustmentData]))
        XCTAssertNil(original([.adjustmentData, .pairedVideo]))
        XCTAssertNil(original([.adjustmentData, .photo], video: true))
        XCTAssertNil(motion([.photo, .adjustmentData]))
        XCTAssertNil(original([]))
    }
}

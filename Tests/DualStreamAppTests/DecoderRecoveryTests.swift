import XCTest
import VideoToolbox
@testable import DualStream

/// The decoder is rebuilt after errors that leave the VideoToolbox session unusable, not after ordinary
/// frame errors (those wait for a keyframe with the same session).
final class DecoderRecoveryTests: XCTestCase {
    func testOnlyLostSessionsAreRecreated() {
        XCTAssertTrue(VideoToolboxRenderer.sessionNeedsRecreation(kVTInvalidSessionErr))
        XCTAssertTrue(VideoToolboxRenderer.sessionNeedsRecreation(kVTVideoDecoderMalfunctionErr))
        XCTAssertTrue(VideoToolboxRenderer.sessionNeedsRecreation(kVTVideoDecoderNotAvailableNowErr))
        XCTAssertFalse(VideoToolboxRenderer.sessionNeedsRecreation(noErr))
        XCTAssertFalse(VideoToolboxRenderer.sessionNeedsRecreation(kVTVideoDecoderBadDataErr))
    }
}

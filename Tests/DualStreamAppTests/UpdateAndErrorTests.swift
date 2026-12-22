import XCTest
@testable import DualStream

final class UpdateBuildDetectionTests: XCTestCase {
    func testBuildParsedFromReleaseName() {
        XCTAssertEqual(UpdateManager.remoteBuild(fromReleaseName: "DualStream v1.0.6 (build 30)"), 30)
        XCTAssertEqual(UpdateManager.remoteBuild(fromReleaseName: "DualStream v1.0.8 - Build 1"), 1)
        XCTAssertNil(UpdateManager.remoteBuild(fromReleaseName: "DualStream v1.0.6"))
        XCTAssertNil(UpdateManager.remoteBuild(fromReleaseName: nil))
    }

    func testNewerBuildOfSameVersionIsOffered() {
        XCTAssertTrue(UpdateManager.isSameVersion("1.0.6", "1.0.6"))
        XCTAssertTrue(UpdateManager.isRemoteBuildNewer(releaseName: "DualStream v1.0.6 (build 30)", than: 29))
        XCTAssertFalse(UpdateManager.isRemoteBuildNewer(releaseName: "DualStream v1.0.6 (build 30)", than: 30))
        XCTAssertFalse(UpdateManager.isRemoteBuildNewer(releaseName: "DualStream v1.0.6", than: 29))
    }

    /// Builds are counted from 1 for each version since 1.0.8; the last 1.0.7 was numbered 67 inside. The version decides first.
    func testBuildCountRestartedWithVersion108() {
        XCTAssertTrue(UpdateManager.isRemoteVersionNewer("1.0.8", than: "1.0.7"))
        XCTAssertTrue(UpdateManager.isRemoteBuildNewer(releaseName: "DualStream v1.0.8 - Build 2", than: 1))
        XCTAssertFalse(UpdateManager.isRemoteBuildNewer(releaseName: "DualStream v1.0.8 - Build 1", than: 1))
    }

    func testBuildUpdateIsLabelledWithItsBuild() {
        XCTAssertEqual(UpdateManager.versionLabel("1.0.6", build: UpdateManager.remoteBuild(fromReleaseName: "DualStream v1.0.6 (build 32)")), "1.0.6 (build 32)")
        XCTAssertEqual(UpdateManager.versionLabel("1.0.7", build: UpdateManager.remoteBuild(fromReleaseName: "DualStream v1.0.7")), "1.0.7")
    }
}

@MainActor
final class PublicAddressErrorTests: XCTestCase {
    func testMessageCombinesPSNAndDirectReasons() {
        let msg = AppState.publicAddressFailureMessage(directError: "timeout", psnReason: "not bound")
        XCTAssertTrue(msg.contains("not bound"))
        XCTAssertTrue(msg.contains("timeout"))
        XCTAssertTrue(msg.contains("9295"))
    }

    func testMessageWithoutPSNAttempt() {
        let msg = AppState.publicAddressFailureMessage(directError: "timeout", psnReason: nil)
        XCTAssertFalse(msg.contains("PSN :"))
        XCTAssertTrue(msg.contains("987"))
    }
}

import XCTest
@testable import DualStream

final class GameProfilePresetTests: XCTestCase {
    func testEachProfileIsRecognisedAfterApplying() {
        for profile in GameProfile.allCases {
            var p = SettingsStore.StoredPreferences()
            profile.apply(to: &p)
            XCTAssertEqual(GameProfile.active(in: p), profile, "\(profile)")
        }
        XCTAssertNil(GameProfile.active(in: SettingsStore.StoredPreferences()), "default settings are no game profile")
    }

    func testCallOfDutyIsTheLowLatencySetup() {
        var p = SettingsStore.StoredPreferences()
        p.frameGeneration = .motionPredict
        p.streamFrameRate = .fps30
        GameProfile.callOfDuty.apply(to: &p)
        XCTAssertEqual(p.streamFrameRate, .fps60)
        XCTAssertTrue(p.lowLatencyMode)
        XCTAssertFalse(p.pacingFollowsNetwork, "minimum buffer on Wi-Fi too")
        XCTAssertEqual(p.frameGeneration, .off)
        XCTAssertEqual(p.videoQualityProfile, .performance)
    }

    func testSimsFavoursPicture() {
        var p = SettingsStore.StoredPreferences()
        GameProfile.sims.apply(to: &p)
        XCTAssertFalse(p.lowLatencyMode)
        XCTAssertTrue(p.strongFramePacing)
        XCTAssertFalse(p.allowOutputStepDown)
        XCTAssertEqual(p.videoQualityProfile, .highQuality)
        XCTAssertEqual(p.frameGeneration, .off)
    }
}

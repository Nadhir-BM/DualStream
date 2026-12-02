import XCTest
import ChiakiCore
import CChiaki

final class ChiakiCoreTests: XCTestCase {
    func testLibraryInitializationAndVideoProfile() throws {
        XCTAssertTrue(try ChiakiLibrary.initialize())
        let config = ChiakiVideoProfileConfig(resolution: .p1080, fps: .fps60, bitrateKbps: 25000, codec: .h265)
        let cProfile = config.toCProfile(isPS5: true)
        XCTAssertEqual(cProfile.width, 1920)
        XCTAssertEqual(cProfile.height, 1080)
        XCTAssertEqual(cProfile.max_fps, 60)
        XCTAssertEqual(cProfile.bitrate, 25000)
        XCTAssertEqual(cProfile.codec, CHIAKI_CODEC_H265)
    }

    func testPSNLoginURLGeneration() {
        let auth = PSNAuthService()
        let url = auth.buildLoginURL()
        XCTAssertTrue(url.absoluteString.contains("duid="))
        XCTAssertTrue(url.absoluteString.contains("client_id=\(PSNAuthService.clientID)"))
    }

    func testControllerStateIdleAndTouch() {
        var state = ChiakiControllerState()
        chiaki_controller_state_set_idle(&state)
        XCTAssertEqual(state.buttons, 0)
        let id = chiaki_controller_state_start_touch(&state, 960, 540)
        XCTAssertGreaterThanOrEqual(id, 0)
        chiaki_controller_state_stop_touch(&state, UInt8(id))
    }
}

import AVFoundation
import os
import XCTest
@testable import DualStream

/// Real microphone, only frames counted (nothing is kept). Set DS_MIC=1 to run it.
final class MicrophoneRestartTests: XCTestCase {
    func testSurvivesADeviceChangeAndStaysOffAfterStop() async throws {
        guard ProcessInfo.processInfo.environment["DS_MIC"] == "1" else { throw XCTSkip("set DS_MIC=1 to use the microphone") }
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "microphone not authorised")
        let frames = OSAllocatedUnfairLock(initialState: 0)
        func count(after seconds: Double) async throws -> Int {
            frames.withLock { $0 = 0 }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            return frames.withLock { $0 }
        }
        let mic = MicrophoneCaptureEngine()
        let outcome = await mic.requestPermissionAndStart { _ in frames.withLock { $0 += 1 } }
        try XCTSkipUnless(outcome == .started, "no microphone here")
        var n = try await count(after: 1)
        XCTAssertGreaterThan(n, 50)

        for _ in 0..<4 { mic.scheduleRestart() } // one change sends several notifications
        try await Task.sleep(nanoseconds: 800_000_000)
        n = try await count(after: 1)
        XCTAssertGreaterThan(n, 50, "captures again after the change")

        // Stopped right after a change: the pending restart must not turn the microphone back on.
        mic.scheduleRestart()
        mic.stop()
        try await Task.sleep(nanoseconds: 500_000_000)
        n = try await count(after: 0.7)
        XCTAssertEqual(n, 0)
        XCTAssertFalse(mic.restartIfCapturing())
    }
}

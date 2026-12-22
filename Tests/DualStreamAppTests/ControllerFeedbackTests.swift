import XCTest
import DualStreamKit
@testable import DualStream

/// Adaptive triggers read from the console's raw DualSense report, and PS5 haptic audio turned
/// into rumble.
final class ControllerFeedbackTests: XCTestCase {

    // MARK: Adaptive triggers

    /// Mode byte + 10 parameter bytes, as the PS5 sends them.
    private func effect(_ mode: UInt8, _ params: [UInt8]) -> DualSenseTriggerEffect {
        DualSenseTriggerEffect(mode: mode, data: params + [UInt8](repeating: 0, count: 10 - params.count))
    }

    /// Zone mask and 3-bit levels (level − 1) for zones `from`…9, like Sony's own effect builder.
    private func zones(from start: Int, level: Int) -> [UInt8] {
        var active: UInt16 = 0
        var levels: UInt32 = 0
        for i in start..<10 {
            active |= 1 << i
            levels |= UInt32(level - 1) << (3 * UInt32(i))
        }
        return [UInt8(active & 0xFF), UInt8(active >> 8),
                UInt8(levels & 0xFF), UInt8((levels >> 8) & 0xFF), UInt8((levels >> 16) & 0xFF), UInt8(levels >> 24)]
    }

    func testOffAndUnknownModesReleaseTheTrigger() {
        XCTAssertEqual(effect(0x05, []), .off)
        XCTAssertEqual(effect(0x00, []), .off)
        XCTAssertEqual(effect(0x7F, [1, 2, 3]), .off)
        XCTAssertEqual(DualSenseTriggerEffect(mode: 0x21, data: [1, 2]), .off, "short report")
    }

    func testZonedFeedbackGivesResistanceFromTheStartZone() {
        guard case .zonedFeedback(let s) = effect(0x21, zones(from: 3, level: 8)) else { return XCTFail() }
        XCTAssertEqual(s, [0, 0, 0, 1, 1, 1, 1, 1, 1, 1])
        guard case .zonedFeedback(let half) = effect(0x21, zones(from: 0, level: 4)) else { return XCTFail() }
        XCTAssertEqual(half, [Float](repeating: 0.5, count: 10))
        XCTAssertEqual(effect(0x21, [0, 0, 0, 0, 0, 0]), .off, "no active zone")
    }

    func testZonedWeaponUsesItsStartAndEndZones() {
        let mask: UInt16 = (1 << 2) | (1 << 7)
        XCTAssertEqual(effect(0x25, [UInt8(mask & 0xFF), UInt8(mask >> 8), 7]),
                       .weapon(start: 2.0 / 9, end: 7.0 / 9, strength: 1))
        XCTAssertEqual(effect(0x25, [0b100, 0, 7]), .off, "a single zone is not a range")
    }

    func testZonedVibrationKeepsAmplitudesAndFrequency() {
        var p = zones(from: 5, level: 8)
        p += [0, 0, 51]  // bytes 6, 7, then the frequency at byte 8
        guard case .zonedVibration(let a, let f) = effect(0x26, p) else { return XCTFail() }
        XCTAssertEqual(a, [0, 0, 0, 0, 0, 1, 1, 1, 1, 1])
        XCTAssertEqual(f, 0.2, accuracy: 0.001)
        XCTAssertEqual(effect(0x26, zones(from: 5, level: 8)), .off, "no frequency")
    }

    func testSimpleEffectsStillWork() {
        XCTAssertEqual(effect(0x01, [0, 255]), .feedback(start: 0, strength: 1))
        XCTAssertEqual(effect(0x02, [51, 153, 255]), .weapon(start: 0.2, end: 0.6, strength: 1))
        // Simple vibration is frequency, amplitude, start.
        XCTAssertEqual(effect(0x06, [255, 255, 0]), .vibration(start: 0, amplitude: 1, frequency: 1))
    }

    // MARK: Haptic audio → rumble

    /// One haptic packet: `frames` source frames of 30 stereo samples (120 bytes) each.
    private func withHapticUnit<T>(frameIndex: UInt16, frames: [(Int16, Int16)], haptics: Bool = true,
                                   _ body: (DSTakionMediaUnit) -> T) -> T {
        var bytes: [UInt8] = []
        for (l, r) in frames {
            for _ in 0..<30 {
                bytes += [UInt8(truncatingIfNeeded: l), UInt8(truncatingIfNeeded: l >> 8),
                          UInt8(truncatingIfNeeded: r), UInt8(truncatingIfNeeded: r >> 8)]
            }
        }
        return bytes.withUnsafeBufferPointer { buf in
            let unit = DSTakionMediaUnit(
                frameIndex: frameIndex, unitIndex: 0, unitsInFrameTotal: UInt16(frames.count),
                unitsInFrameFEC: UInt16(120 << 8 | frames.count), codec: 5, isVideo: false,
                isHaptics: haptics, adaptiveStreamIndex: 0,
                payloadPtr: buf.baseAddress!, payloadCount: buf.count)
            return body(unit)
        }
    }

    func testHapticLoudnessDrivesEachMotor() {
        let c = DSHapticsRumbleConverter()
        let level = withHapticUnit(frameIndex: 1, frames: [(32767, -16384)]) { c.ingest($0, now: 0) }
        XCTAssertEqual(level?.left, 255)
        XCTAssertEqual(level?.right, 127)
    }

    func testSmallChangesAndRepeatedFramesAreNotResent() {
        let c = DSHapticsRumbleConverter()
        _ = withHapticUnit(frameIndex: 1, frames: [(16384, 16384)]) { c.ingest($0, now: 0) }
        XCTAssertNil(withHapticUnit(frameIndex: 2, frames: [(16500, 16384)]) { c.ingest($0, now: 0.01) }, "under the step")
        XCTAssertNil(withHapticUnit(frameIndex: 2, frames: [(0, 0)]) { c.ingest($0, now: 0.02) }, "same frame again")
        XCTAssertEqual(withHapticUnit(frameIndex: 3, frames: [(0, 0)]) { c.ingest($0, now: 0.03) }?.left, 0)
    }

    func testMotorsStopWhenHapticAudioGoesQuiet() {
        let c = DSHapticsRumbleConverter()
        _ = withHapticUnit(frameIndex: 1, frames: [(20000, 20000)]) { c.ingest($0, now: 1) }
        XCTAssertNil(c.tick(now: 1.03), "still within the timeout")
        XCTAssertEqual(c.tick(now: 1.1)?.left, 0)
        XCTAssertNil(c.tick(now: 1.2), "already stopped")
    }

    func testPlainAudioIsIgnored() {
        let c = DSHapticsRumbleConverter()
        XCTAssertNil(withHapticUnit(frameIndex: 1, frames: [(30000, 30000)], haptics: false) { c.ingest($0, now: 0) })
    }

    func testTriggerAtRestIsSentAsFullyReleased() {
        XCTAssertEqual(GameControllerManager.triggerByte(0), 0)
        XCTAssertEqual(GameControllerManager.triggerByte(0.01), 0)
        XCTAssertEqual(GameControllerManager.triggerByte(0.05), 12)
        XCTAssertEqual(GameControllerManager.triggerByte(1), 255)
    }
}

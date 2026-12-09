import XCTest
@testable import DualStream

/// Drives `AudioDriftCorrector` second by second against a model of the audio queue: packets arrive at
/// 1× speed, playback consumes at the chosen rate, skips/holds move the level at once.
final class AVSyncTests: XCTestCase {
    private let sr = 48_000.0
    private let floor = 960 // ≈ 20 ms jitter margin
    private let maxLevel = 14_400 // 300 ms

    private func simulate(startLevelMs: Double, videoMs: Double, deviceMs: Double, seconds: Int) -> (driftMs: Double, minLevel: Double) {
        var level = startLevelMs / 1000 * sr
        var lowest = level
        for _ in 0..<seconds {
            let d = AudioDriftCorrector.decide(
                sampleRate: sr, minLevel: Int(level), averageLevel: level, floorLevel: floor,
                maxLevel: maxLevel, deviceLatency: deviceMs / 1000, videoLatency: videoMs / 1000,
                maxRateDeviation: 0.006)
            switch d.action {
            case .none: break
            case .rate(let r): level -= (r - 1) * sr
            case .skip(let n): level -= Double(n)
            case .hold(let n): level += Double(n)
            }
            lowest = min(lowest, level)
        }
        let drift = (level / sr + deviceMs / 1000 - videoMs / 1000) * 1000
        return (drift, lowest)
    }

    func testAudioAheadOfPictureIsDelayedToMatch() {
        // Typical case before the fix: 20 ms of audio queued, picture shown 80 ms after arrival.
        let r = simulate(startLevelMs: 20, videoMs: 80, deviceMs: 10, seconds: 30)
        XCTAssertLessThanOrEqual(abs(r.driftMs), 30, "drift \(r.driftMs) ms")
        XCTAssertGreaterThanOrEqual(r.driftMs, -15)
    }

    func testAudioBehindPictureCatchesUpWithoutGoingUnderJitterMargin() {
        // After Wi-Fi hiccups the queue had grown to 250 ms.
        let r = simulate(startLevelMs: 250, videoMs: 60, deviceMs: 10, seconds: 30)
        XCTAssertLessThanOrEqual(r.driftMs, 30, "drift \(r.driftMs) ms")
        XCTAssertGreaterThanOrEqual(r.minLevel, Double(floor), "queue went under the jitter margin")
    }

    func testStaysStableOverLongSession() {
        // One hour, already in sync: no correction keeps firing, no drift builds up.
        var level = 0.05 * sr
        var corrections = 0
        for second in 0..<3_600 {
            // ±3 ms of measurement noise on the queue level.
            let noisy = level + Double((second * 7919) % 289 - 144)
            let d = AudioDriftCorrector.decide(
                sampleRate: sr, minLevel: Int(noisy) - 200, averageLevel: noisy, floorLevel: floor,
                maxLevel: maxLevel, deviceLatency: 0.010, videoLatency: 0.060, maxRateDeviation: 0.006)
            if case .rate(let r) = d.action { level -= (r - 1) * sr; corrections += 1 }
            if case .skip = d.action { corrections += 100 }
            if case .hold = d.action { corrections += 100 }
        }
        let drift = (level / sr + 0.010 - 0.060) * 1000
        XCTAssertLessThan(abs(drift), 30)
        XCTAssertEqual(corrections, 0)
    }

    func testBluetoothOutputSlowerThanPictureOnlyDrainsToTheMargin() {
        // 180 ms Bluetooth latency > picture latency: sound can't be brought earlier than the margin allows.
        let r = simulate(startLevelMs: 100, videoMs: 60, deviceMs: 180, seconds: 60)
        XCTAssertGreaterThanOrEqual(r.minLevel, Double(floor))
        XCTAssertGreaterThan(r.driftMs, 30, "honest: still late, reported as drift")
    }

    func testWithoutPictureTimingKeepsLowestLatency() {
        let d = AudioDriftCorrector.decide(
            sampleRate: sr, minLevel: 9_600, averageLevel: 10_000, floorLevel: floor, maxLevel: maxLevel,
            deviceLatency: 0.01, videoLatency: nil, maxRateDeviation: 0.006)
        XCTAssertNil(d.driftSeconds)
        if case .skip(let n) = d.action { XCTAssertGreaterThan(n, 0) } else { XCTFail("expected skip, got \(d.action)") }
    }

    func testProtectsAgainstUnderrunBeforeSync() {
        // Queue at the margin and audio late: never speed up into a gap.
        let d = AudioDriftCorrector.decide(
            sampleRate: sr, minLevel: floor, averageLevel: Double(floor + 200), floorLevel: floor, maxLevel: maxLevel,
            deviceLatency: 0.2, videoLatency: 0.05, maxRateDeviation: 0.006)
        if case .rate(let r) = d.action { XCTAssertLessThan(r, 1) } else { XCTFail("expected slow-down, got \(d.action)") }
    }
}

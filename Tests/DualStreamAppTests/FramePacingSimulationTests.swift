import XCTest
@testable import DualStream

/// Simulated 60 FPS stream over a jittery Wi-Fi link shown on a 60 Hz screen, driven exactly like the
/// presenter drives `FramePacer` (enqueue on arrival, select one refresh ahead at each display-link tick).
/// Measures repeated frames (visible hitches) and the added delay for the pacing settings.
final class FramePacingSimulationTests: XCTestCase {
    struct Result { var repeatsPerMinute: Double; var droppedPerMinute: Double; var meanLatencyMs: Double }

    /// Deterministic jitter: mostly ±1.5 ms, 4 % of frames 5–15 ms late, 1 % 15–40 ms late (Wi-Fi hiccups).
    static func arrivals(count: Int, seed: UInt64) -> [Double] {
        var state = seed
        func rnd() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        return (0..<count).map { i in
            let sent = 1.0 + Double(i) / 60
            let r = rnd()
            var late = 0.005 + rnd() * 0.003
            if r > 0.99 { late += 0.015 + rnd() * 0.025 } else if r > 0.95 { late += 0.005 + rnd() * 0.010 }
            return sent + late
        }
    }

    static func simulate(coverage: Double, maxDelay: Double, seed: UInt64, seconds: Int = 120) -> Result {
        let period = 1.0 / 60
        var pacer = FramePacer<Int>(nominalInterval: period)
        pacer.refreshPeriod = period
        pacer.leadTime = period
        pacer.vsyncReference = 0.0031
        pacer.coverage = coverage
        pacer.maxDelay = maxDelay
        let frames = arrivals(count: seconds * 60, seed: seed)
        var next = 0
        var shownAt: [Int: Double] = [:]
        var repeats = 0
        var vsync = pacer.vsyncReference + period * 70
        let end = frames.last! + 0.2
        var started = false
        while vsync < end {
            let tick = vsync - pacer.leadTime
            while next < frames.count, frames[next] <= tick {
                let s = pacer.slot(forArrival: frames[next], slots: 1)
                pacer.enqueue([next], previous: s.previous, current: s.current, now: frames[next])
                next += 1
            }
            if let f = pacer.select(target: vsync) {
                shownAt[f] = vsync
                started = true
            } else if started && next < frames.count - 5 {
                repeats += 1
            }
            vsync += period
        }
        // Skip the start-up seconds when averaging latency.
        let lat = shownAt.filter { $0.key > 300 }.map { $0.value - frames[$0.key] }
        let minutes = Double(seconds) / 60
        return Result(repeatsPerMinute: Double(repeats) / minutes,
                      droppedPerMinute: Double(pacer.droppedFrames) / minutes,
                      meanLatencyMs: lat.reduce(0, +) / Double(max(lat.count, 1)) * 1000)
    }

    /// What Wi-Fi now gets with Performances › Automatique (stronger jitter buffer) vs the small one it used.
    func testStrongPacingHitchesLessOnJitteryWiFi() {
        let period = 1.0 / 60
        let seeds: [UInt64] = [1, 7, 42, 1234, 99]
        func average(_ coverage: Double, _ maxDelay: Double) -> Result {
            var r = Result(repeatsPerMinute: 0, droppedPerMinute: 0, meanLatencyMs: 0)
            for seed in seeds {
                let x = Self.simulate(coverage: coverage, maxDelay: maxDelay, seed: seed)
                r.repeatsPerMinute += x.repeatsPerMinute / Double(seeds.count)
                r.droppedPerMinute += x.droppedPerMinute / Double(seeds.count)
                r.meanLatencyMs += x.meanLatencyMs / Double(seeds.count)
            }
            return r
        }
        let low = average(MetalVideoPresenter.lowLatencyCoverage, MetalVideoPresenter.lowLatencyMaxDelay(nominalInterval: period))
        let strong = average(0.995, 0.12)
        print(String(format: "PACING Wi-Fi low latency:  %.1f repeats/min, %.1f drops/min, %.1f ms", low.repeatsPerMinute, low.droppedPerMinute, low.meanLatencyMs))
        print(String(format: "PACING Wi-Fi strong pacing: %.1f repeats/min, %.1f drops/min, %.1f ms", strong.repeatsPerMinute, strong.droppedPerMinute, strong.meanLatencyMs))
        XCTAssertLessThan(strong.repeatsPerMinute, low.repeatsPerMinute * 0.7)
        XCTAssertLessThan(strong.meanLatencyMs - low.meanLatencyMs, 15)
    }

    func testLowLatencyFollowsNetwork() {
        let saved = SettingsStore.StoredPreferences.networkIsWired
        defer { SettingsStore.StoredPreferences.networkIsWired = saved }
        var p = SettingsStore.StoredPreferences()
        PerformancePriority.automatic.apply(to: &p)
        SettingsStore.StoredPreferences.networkIsWired = false
        XCTAssertFalse(p.frameEnhancement.lowLatency)
        XCTAssertTrue(p.frameEnhancement.strongPacing)
        SettingsStore.StoredPreferences.networkIsWired = true
        XCTAssertTrue(p.frameEnhancement.lowLatency)
        p.pacingFollowsNetwork = false
        SettingsStore.StoredPreferences.networkIsWired = false
        XCTAssertTrue(p.frameEnhancement.lowLatency, "explicit choice: low latency everywhere")
        XCTAssertNil(PerformancePriority.matching(p))
    }
}

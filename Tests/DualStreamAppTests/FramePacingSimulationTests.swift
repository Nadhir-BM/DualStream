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

    /// 30 FPS doubled by frame generation on a clean wired network, on a 60 Hz screen whose clock is slightly off:
    /// the delay must settle on a refresh. It used to sit between two, and lost dozens of frames a minute.
    func testDelaySettlesOnARefreshWithFrameGeneration() {
        let period = 1.0 / 60, interval = 1.0 / 30, lead = period + 0.008
        for seed: UInt64 in [1, 7, 42, 1234] {
            var state = seed
            func rnd() -> Double {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Double(state >> 11) / Double(1 << 53)
            }
            var pacer = FramePacer<Int>(nominalInterval: interval)
            pacer.refreshPeriod = period
            pacer.leadTime = lead
            pacer.vsyncReference = 0.0031
            pacer.applyLimits(lowLatency: false, strongPacing: true)
            var vsync = 0.9, i = 0, missed = 0, seen = 0
            var arrival = 1.0, slot = (previous: 0.0, current: 0.0), ready = 1.0
            var isPlaced = false
            func schedule() {
                arrival = 1 + Double(i) * interval * 1.00003 + 0.003 + rnd() * 0.002 + (rnd() > 0.995 ? 0.006 : 0)
                ready = arrival + 0.005 + rnd() * 0.006
            }
            schedule()
            while i < 30 * 120 {
                while min(isPlaced ? .infinity : arrival, ready) <= vsync - lead {
                    if !isPlaced { slot = pacer.slot(forArrival: arrival, slots: 1); isPlaced = true; continue }
                    pacer.enqueue(i == 0 ? [i] : [i, i], previous: slot.previous, current: slot.current, now: ready)
                    i += 1
                    isPlaced = false
                    schedule()
                }
                pacer.vsyncReference = vsync
                // After ten seconds of settling, every refresh must have its frame.
                if pacer.select(target: vsync) == nil, vsync > 11 { missed += 1 }
                if vsync > 11 { seen += 1 }
                vsync += period
            }
            XCTAssertGreaterThan(seen, 6000)
            XCTAssertLessThan(missed, 6, "seed \(seed)")
        }
    }

    /// One frame in two hundred comes very late: it is left out rather than making every other frame wait.
    func testARareLateFrameDoesNotDelayTheOthers() {
        let period = 1.0 / 60
        var calm = FramePacer<Int>(nominalInterval: period), spiky = calm
        for (spikes, pacer) in [(false, 0), (true, 1)] {
            var p = FramePacer<Int>(nominalInterval: period)
            p.applyLimits(lowLatency: false, strongPacing: true)
            for i in 0..<3000 {
                let now = 1 + Double(i) * period + (spikes && i % 200 == 150 ? 0.045 : 0.004)
                let s = p.slot(forArrival: now, slots: 1)
                p.enqueue([i], previous: s.previous, current: s.current, now: now)
                _ = p.select(target: now + p.leadTime)
            }
            if pacer == 0 { calm = p } else { spiky = p }
        }
        XCTAssertLessThan(spiky.delay - calm.delay, period)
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

import XCTest
@testable import DualStream

/// Late-latch presentation scheduler and frame-generation governor (pure logic, no GPU).
final class LatencyPolicyTests: XCTestCase {

    // MARK: PresentationScheduler

    /// A simulated display: a picture rendered at least `latch` before the link's target can reach the screen
    /// `natural` refreshes after it, otherwise one refresh later still; and never before the refresh asked
    /// for, since `present(atTime:)` holds it until then.
    private func simulate(_ s: inout PresentationScheduler, latch: Double, refreshes: Int, natural: Int = 1,
                          gpu: Double = 0.002, start: Double = 1.0) -> (late: Int, finalLead: Double) {
        let p = s.period
        var late = 0
        var target = start
        for _ in 0..<refreshes {
            let lead = s.lead
            let asked = s.expectedOffset
            let possible = natural + (lead >= latch ? 0 : 1)
            let presented = target + Double(max(asked, possible)) * p
            if s.record(presentedTime: presented, linkTarget: target, leadUsed: lead, gpuTime: gpu, requestedOffset: asked) { late += 1 }
            target += p
        }
        return (late, s.lead)
    }

    func testSchedulerConvergesToTheLatchPointAndStaysThere() {
        var s = PresentationScheduler(period: 1.0 / 60)
        XCTAssertEqual(s.lead, s.maxLead, accuracy: 1e-9, "starts with the safe lead (render right after the callback)")
        // Machine like the M3 measured: the latch closes ~9 ms before the link's target.
        let warm = simulate(&s, latch: 0.009, refreshes: 60 * 30)
        XCTAssertEqual(s.targetOffset, 1)
        XCTAssertLessThan(warm.finalLead, 0.0125, "lead shrinks toward the latch point")
        XCTAssertGreaterThanOrEqual(warm.finalLead, 0.009, "and settles above it")
        XCTAssertLessThan(warm.late, 6, "a few probes below the latch, not a stream of late pictures")
        // Steady state: one more minute costs almost nothing.
        let steady = simulate(&s, latch: 0.009, refreshes: 60 * 60)
        XCTAssertLessThanOrEqual(steady.late, 3)
    }

    func testSchedulerBacksOffWhenTheGPUGetsBusy() {
        var s = PresentationScheduler(period: 1.0 / 60)
        _ = simulate(&s, latch: 0.006, refreshes: 60 * 20)
        let before = s.lead
        // Frame generation starts: rendering now needs 4 ms more before the latch.
        let r = simulate(&s, latch: 0.010, refreshes: 60 * 5)
        XCTAssertGreaterThanOrEqual(s.lead, 0.010)
        XCTAssertGreaterThan(s.lead, before)
        XCTAssertLessThan(r.late, 10, "adapts within a handful of pictures")
    }

    func testSchedulerAcceptsALaterRefreshWhenNothingMakesTheEarlierOne() {
        var s = PresentationScheduler(period: 1.0 / 60)
        _ = simulate(&s, latch: 0.008, refreshes: 600)
        XCTAssertEqual(s.targetOffset, 1)
        // The window moved to a path where even rendering right after the callback lands a refresh later.
        let r = simulate(&s, latch: 0.008, refreshes: 400, natural: 2, start: 100)
        XCTAssertEqual(s.targetOffset, 2, "the later refresh becomes the one asked for")
        XCTAssertLessThan(r.late, 120)
    }

    /// The trap measured at 60 FPS: a slow start (window appearing) made the later refresh the reference, and
    /// since pictures are held until the time asked, the sooner one was never seen again (+16.7 ms for good).
    func testSchedulerComesBackToTheSoonerRefreshOnceItIsPossibleAgain() {
        var s = PresentationScheduler(period: 1.0 / 60)
        _ = simulate(&s, latch: 0.008, refreshes: 600, natural: 2)
        XCTAssertEqual(s.targetOffset, 2)
        // The path is fast again: within a few probes (5 s, then 10 s…) the sooner refresh is asked for again.
        let r = simulate(&s, latch: 0.008, refreshes: 60 * 20, natural: 1, start: 100)
        XCTAssertEqual(s.targetOffset, 1)
        XCTAssertEqual(r.late, 0, "probing never shows a picture later than before")
    }

    func testFailedProbesCostNothingAndBackOff() {
        var s = PresentationScheduler(period: 1.0 / 60)
        // Windowed: offset 1 is the best this path can do; probes for offset 0 must fail quietly.
        let r = simulate(&s, latch: 0.008, refreshes: 60 * 120)
        XCTAssertEqual(s.targetOffset, 1)
        XCTAssertLessThan(r.late, 6)
        XCTAssertGreaterThan(s.probeInterval, PresentationScheduler.firstProbeInterval, "probes get rarer when they fail")
    }

    func testFullScreenDirectPathIsFoundByProbing() {
        var s = PresentationScheduler(period: 1.0 / 60)
        // A path that shows the picture at the link's own target (no compositor step).
        _ = simulate(&s, latch: 0.008, refreshes: 60 * 20, natural: 0)
        XCTAssertEqual(s.targetOffset, 0)
    }

    func testAStandingQueueIsDrainedBeforeAskingForALaterRefresh() {
        var s = PresentationScheduler(period: 1.0 / 60)
        _ = simulate(&s, latch: 0.008, refreshes: 600)
        // Pictures now land a refresh late even rendered right after the callback (a queue formed).
        var drains = 0
        var target = 100.0
        for _ in 0..<19 {
            s.record(presentedTime: target + 2 * s.period, linkTarget: target, leadUsed: s.maxLead, gpuTime: 0.002, requestedOffset: 1)
            if s.takeDrainRequest() { drains += 1 }
            target += s.period
        }
        XCTAssertEqual(drains, 0)
        s.record(presentedTime: target + 2 * s.period, linkTarget: target, leadUsed: s.maxLead, gpuTime: 0.002, requestedOffset: 1)
        XCTAssertTrue(s.takeDrainRequest(), "one refresh is skipped to drain it")
        XCTAssertFalse(s.takeDrainRequest(), "only once")
        XCTAssertEqual(s.targetOffset, 1, "the later refresh is not adopted yet")
    }

    /// Measured in a window: the system sometimes shows every picture one refresh after the time it was given.
    /// The scheduler took that for lateness and asked later and later, up to 5 refreshes: the drawables ran out
    /// and a third of the pictures were lost.
    func testAPathThatAlwaysAddsARefreshDoesNotRunAway() {
        var s = PresentationScheduler(period: 1.0 / 60)
        var target = 1.0, shown = 0
        func run(_ refreshes: Int, addsOne: Bool) {
            for _ in 0..<refreshes {
                shown = addsOne ? max(2, s.requestOffset + 1) : max(1, s.requestOffset)
                s.record(presentedTime: target + Double(shown) * s.period, linkTarget: target, leadUsed: s.lead,
                         gpuTime: 0.002, requestedOffset: s.expectedOffset)
                target += s.period
            }
        }
        run(60 * 60, addsOne: true)
        XCTAssertEqual(s.targetOffset, 2)
        XCTAssertEqual(shown, 2, "pictures come at the soonest refresh this path allows")
        // Back on the normal path: the sooner refresh is found again, and pictures are asked for exactly.
        run(60 * 60, addsOne: false)
        XCTAssertEqual(s.targetOffset, 1)
        XCTAssertEqual(s.requestOffset, s.expectedOffset)
        XCTAssertEqual(shown, 1)
    }

    /// The GPU was busy for a while on that same path (offset 3), then free again: back to 2, and it stays there
    /// instead of falling behind again every few seconds.
    func testAfterABusySpellThePathThatAddsARefreshStaysSteady() {
        var s = PresentationScheduler(period: 1.0 / 60)
        var target = 1.0, late = 0
        func run(_ refreshes: Int, soonest: Int) {
            late = 0
            for _ in 0..<refreshes {
                let shown = max(soonest, s.requestOffset + 1)
                if s.record(presentedTime: target + Double(shown) * s.period, linkTarget: target, leadUsed: s.lead,
                            gpuTime: 0.002, requestedOffset: s.expectedOffset) { late += 1 }
                target += s.period
            }
        }
        run(60 * 20, soonest: 3)
        XCTAssertEqual(s.targetOffset, 3)
        run(60 * 60, soonest: 2)
        XCTAssertEqual(s.targetOffset, 2)
        run(60 * 60, soonest: 2)
        XCTAssertEqual(s.targetOffset, 2)
        XCTAssertEqual(late, 0)
    }

    func testADisplayThatIsAlwaysLateStopsAtTheLimit() {
        var s = PresentationScheduler(period: 1.0 / 60)
        var drains = 0
        for i in 0..<3600 {
            let target = 1 + Double(i) * s.period
            s.record(presentedTime: target + Double(s.expectedOffset + 1) * s.period, linkTarget: target, leadUsed: s.maxLead,
                     gpuTime: 0.002, requestedOffset: s.expectedOffset)
            if s.takeDrainRequest() { drains += 1 }
        }
        XCTAssertEqual(s.targetOffset, PresentationScheduler.maxOffset)
        XCTAssertLessThanOrEqual(drains, 6, "and does not keep skipping refreshes")
    }

    func testSchedulerRestartsOnAnotherRefreshRate() {
        var s = PresentationScheduler(period: 1.0 / 60)
        _ = simulate(&s, latch: 0.008, refreshes: 600)
        s.updatePeriod(1.0 / 120)
        XCTAssertEqual(s.period, 1.0 / 120, accuracy: 1e-9)
        XCTAssertEqual(s.lead, s.maxLead, accuracy: 1e-9)
        XCTAssertEqual(s.expectedOffset, 1)
    }

    // MARK: FrameGenerationGovernor

    func testLowLatencyCapsTheMultiplierAtTwo() {
        var f = FrameEnhancementSettings()
        f.frameGeneration = .motionFlow
        f.lowLatency = false
        XCTAssertEqual(f.frameMultiplier(streamFPS: 30, screenMaxFPS: 120), 4)
        f.lowLatency = true
        XCTAssertEqual(f.frameMultiplier(streamFPS: 30, screenMaxFPS: 120), 2)
        XCTAssertEqual(f.frameMultiplier(streamFPS: 60, screenMaxFPS: 120), 2)
        XCTAssertEqual(f.frameMultiplier(streamFPS: 60, screenMaxFPS: 60), 1)
    }

    func testGovernorPausesGenerationThatExceedsTheLowLatencyBudget() {
        let interval = 1.0 / 30
        // Apple's interpolator measured on the M3 at 1080p: ~19–24 ms per frame.
        var g = FrameGenerationGovernor()
        var now = 0.0
        var generated = 0
        for _ in 0..<30 {
            let m = g.multiplier(wanted: 2, interval: interval, lowLatency: true, now: now)
            if m > 1 { generated += 1; g.recordTime(0.021); g.recordProduced(1); g.recordShown() }
            now += interval
        }
        XCTAssertTrue(g.isPaused, "21 ms > half of a 33 ms interval: paused in low-latency mode")
        XCTAssertLessThan(generated, 15)
        // The same speed is accepted when smoothness is the priority.
        var fluid = FrameGenerationGovernor()
        for i in 0..<60 {
            XCTAssertEqual(fluid.multiplier(wanted: 2, interval: interval, lowLatency: false, now: Double(i) * interval), 2)
            fluid.recordTime(0.021); fluid.recordProduced(1); fluid.recordShown()
        }
        XCTAssertFalse(fluid.isPaused)
    }

    func testGovernorPausesWhenGeneratedFramesComeTooLate() {
        // Generation is fast enough, but its frames are never shown (they reach the jitter buffer too late):
        // it only delays the decoded frames.
        var g = FrameGenerationGovernor()
        var now = 0.0
        for _ in 0..<70 {
            if g.multiplier(wanted: 2, interval: 1.0 / 30, lowLatency: true, now: now) > 1 {
                g.recordTime(0.006); g.recordProduced(1)
            }
            now += 1.0 / 30
        }
        XCTAssertTrue(g.isPaused)
        XCTAssertEqual(g.pausedForUselessFrames, 1)
    }

    func testGovernorPausesGrowAndResume() {
        var g = FrameGenerationGovernor()
        var now = 0.0
        /// Runs a too-slow generator until the governor pauses it; returns when that pause started.
        func runUntilPaused() -> Double {
            for _ in 0..<1000 {
                if g.multiplier(wanted: 2, interval: 1.0 / 60, lowLatency: false, now: now) > 1 {
                    g.recordTime(0.02)
                } else if g.isPaused {
                    return now
                }
                now += 1.0 / 60
            }
            XCTFail("never paused")
            return now
        }
        let first = runUntilPaused()
        XCTAssertEqual(g.pauses, 1)
        XCTAssertEqual(g.pausedUntil - first, 5, accuracy: 0.05)
        XCTAssertEqual(g.multiplier(wanted: 2, interval: 1.0 / 60, lowLatency: false, now: g.pausedUntil - 1), 1, "×1 during the pause")
        now = g.pausedUntil + 0.01
        XCTAssertEqual(g.multiplier(wanted: 2, interval: 1.0 / 60, lowLatency: false, now: now), 2, "resumes after it")
        let second = runUntilPaused()
        XCTAssertEqual(g.pauses, 2)
        XCTAssertEqual(g.pausedUntil - second, 10, accuracy: 0.05, "the second pause is longer")
    }

    func testGovernorLowersTheMultiplierBeforePausing() {
        // ×4 at 30 FPS too slow (31 ms > 90 % of 33 ms), ×3 fast enough (20 ms): settles at ×3.
        var g = FrameGenerationGovernor()
        var now = 0.0
        var last = 4
        for _ in 0..<60 {
            last = g.multiplier(wanted: 4, interval: 1.0 / 30, lowLatency: false, now: now)
            if last > 1 {
                g.recordTime(last == 4 ? 0.031 : 0.020)
                g.recordProduced(last - 1)
                for _ in 0..<(last - 1) { g.recordShown() }
            }
            now += 1.0 / 30
        }
        XCTAssertEqual(g.multiplierCap, 3)
        XCTAssertEqual(last, 3)
        XCTAssertFalse(g.isPaused)
    }
}

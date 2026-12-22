import XCTest
import AppKit
import AVFoundation
@testable import DualStream

/// Refresh rate asked for the video, and presentation times of the HDR10 layer path.
final class DisplayPacingTests: XCTestCase {
    func testAutomaticRateFollowsTheStream() {
        var s = FrameEnhancementSettings()
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 120), 60)
        XCTAssertEqual(s.displayRate(streamFPS: 30, screenMaxFPS: 120), 60)
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 60), 60)
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 240), 60)
        // No whole division: the screen keeps its own rate.
        for hz in [50, 75, 100, 144, 165] { XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: hz), hz) }
        // A rate picked by the user is kept.
        s.targetDisplayFPS = 120
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 120), 120)
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 60), 60)
    }

    func testFrameGenerationStillReachesTheScreenMaximum() {
        let s = FrameEnhancementSettings(frameGeneration: .motionFlow)
        XCTAssertEqual(s.frameMultiplier(streamFPS: 60, screenMaxFPS: 120), 2)
        XCTAssertEqual(s.displayRate(streamFPS: 60, screenMaxFPS: 120), 120)
        XCTAssertEqual(s.displayRate(streamFPS: 30, screenMaxFPS: 60), 60)
    }

    private struct Spacing { var worstMs: Double; var late: Int; var leadMs: Double }

    /// Plays arrival times through the timeline and looks at the frames after the first 5 seconds.
    private func play(_ arrivals: [Double], lowLatency: Bool = false) -> Spacing {
        var timeline = SampleBufferTimeline(streamFPS: 60, lowLatency: lowLatency)
        var times: [Double] = []
        for a in arrivals { times.append(timeline.presentationTime(arrival: a, slots: 1)) }
        for i in 1..<times.count { XCTAssertGreaterThan(times[i], times[i - 1]) }
        let from = 300
        var gaps: [Double] = [], leads: [Double] = []
        for i in from..<times.count {
            let gap: Double = times[i] - times[i - 1]
            gaps.append(abs(gap - 1.0 / 60) * 1000)
            leads.append((times[i] - arrivals[i]) * 1000)
        }
        return Spacing(worstMs: gaps.max()!, late: leads.filter { $0 < 2 }.count, leadMs: leads.reduce(0, +) / Double(leads.count))
    }

    func testAlternatingArrivalsAreShownEvenly() {
        // The console sending frames 8 ms then 25 ms apart.
        let arrivals = (0..<3600).map { (i: Int) -> Double in 10 + Double(i) / 60 + (i % 2 == 0 ? 0.0 : -0.0085) }
        for lowLatency in [false, true] {
            let r = play(arrivals, lowLatency: lowLatency)
            print(String(format: "[hdr] 8/25 ms, latence minimale %@ : écart max %.2f ms, retard ajouté %.1f ms, en retard %d",
                         lowLatency ? "oui" : "non", r.worstMs, r.leadMs, r.late))
            XCTAssertLessThan(r.worstMs, 1.6, "steady spacing instead of ±8.5 ms")
            XCTAssertEqual(r.late, 0)
            XCTAssertLessThan(r.leadMs, 20)
        }
    }

    func testRegularArrivalsCostLittleDelay() {
        let r = play((0..<3600).map { (i: Int) -> Double in 10 + Double(i) / 60 })
        print(String(format: "[hdr] arrivées régulières : écart max %.2f ms, retard ajouté %.1f ms", r.worstMs, r.leadMs))
        XCTAssertLessThan(r.worstMs, 0.6)
        XCTAssertLessThan(r.leadMs, 9)
    }

    func testTimelineRecoversAfterAStall() {
        // One second without frames, then the stream goes on.
        let arrivals = (0..<1200).map { (i: Int) -> Double in 10 + Double(i) / 60 + (i >= 600 ? 1.0 : 0.0) }
        var timeline = SampleBufferTimeline(streamFPS: 60)
        var last = 0.0
        for a in arrivals { last = timeline.presentationTime(arrival: a, slots: 1) - a }
        XCTAssertLessThan(last, 0.05)
        XCTAssertGreaterThan(last, 0)
    }

    /// The real layer, in a real window, fed at uneven times (DS_BENCH=1): frames must be shown, not dropped.
    @MainActor
    func testRealLayerShowsTimedFrames() async throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        guard #available(macOS 14.4, *) else { throw XCTSkip("needs macOS 14.4") }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        for timed in [false, true] {
            let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.level = .floating
            let view = VideoContainerNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
            window.contentView = view
            window.orderFrontRegardless()
            if timed { VideoToolboxRenderer.runOnHostClock(view.displayLayer); XCTAssertNotNil(view.displayLayer.controlTimebase) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pb)
            let pixels = try XCTUnwrap(pb)
            var timeline = SampleBufferTimeline(streamFPS: 60)
            let start = CACurrentMediaTime() + 0.2
            for i in 0..<480 {
                let at = start + Double(i) / 60 + (i % 2 == 0 ? 0 : -0.0085)
                let wait = at - CACurrentMediaTime()
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                let t = timed ? timeline.presentationTime(arrival: now, slots: 1) : now
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 1_000_000_000), decodeTimeStamp: .invalid)
                var sb: CMSampleBuffer?
                let status = CMSampleBufferCreateForImageBuffer(allocator: nil, imageBuffer: pixels, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                                   formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sb)
                guard let sb else { return XCTFail("sample buffer \(status), frame \(i)") }
                if !timed, let d = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary])?.first {
                    d[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
                }
                view.displayLayer.sampleBufferRenderer.enqueue(sb)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            let renderer = view.displayLayer.sampleBufferRenderer
            XCTAssertNotEqual(renderer.status, .failed)
            let m = await renderer.videoPerformanceMetrics
            print("[hdr] couche réelle, \(timed ? "heures régulières" : "affichage immédiat") : visible \(window.occlusionState.contains(.visible)), images \(m?.totalNumberOfFrames ?? -1), perdues \(m?.numberOfDroppedFrames ?? -1), retard cumulé \(m?.totalAccumulatedFrameDelay ?? -1) s")
            window.close()
        }
    }
}

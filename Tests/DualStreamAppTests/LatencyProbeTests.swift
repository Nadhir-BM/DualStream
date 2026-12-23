import XCTest
import CoreVideo
@testable import DualStream

final class LatencyProbeTests: XCTestCase {
    private func times(total ms: Double) -> FrameTimes {
        FrameTimes(firstPacket: 100, shown: 100 + ms / 1000)
    }

    func testStagesAddUpToTheTotal() {
        let probe = LatencyProbe()
        probe.record(FrameTimes(firstPacket: 10, complete: 10.004, decoded: 10.007, ready: 10.009, picked: 10.020, drawn: 10.022, shown: 10.036))
        let r = probe.recentReport()
        let expected: [LatencyStage: Double] = [.reception: 4, .decode: 3, .generation: 2, .buffer: 11, .render: 2, .display: 14, .total: 36]
        for (stage, ms) in expected { XCTAssertEqual(r[stage]?.mean ?? -1, ms, accuracy: 0.01, "\(stage)") }
        let parts = LatencyStage.allCases.filter { $0 != .total }.compactMap { r[$0]?.mean }.reduce(0, +)
        XCTAssertEqual(parts, r[.total]?.mean ?? 0, accuracy: 0.01)
        XCTAssertEqual(r.slowest, .display)
    }

    func testPercentilesShowTheRareSlowFramesAnAverageHides() {
        let probe = LatencyProbe()
        for i in 0..<600 { probe.record(times(total: i % 50 == 0 ? 80 : 20)) } // 2 % slow
        for r in [probe.recentReport(), probe.sessionReport()] {
            XCTAssertEqual(r[.total]?.mean ?? 0, 21.2, accuracy: 0.05)
            XCTAssertEqual(r[.total]?.p95 ?? 0, 20, accuracy: 0.26)
            XCTAssertEqual(r[.total]?.p99 ?? 0, 80, accuracy: 0.26)
        }
    }

    func testRecentForgetsOldFramesButSessionKeepsThem() {
        let probe = LatencyProbe()
        for _ in 0..<600 { probe.record(times(total: 90)) }
        for _ in 0..<LatencyProbe.windowSize { probe.record(times(total: 10)) }
        XCTAssertEqual(probe.recentReport()[.total]?.max ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(probe.recentReport().frames, LatencyProbe.windowSize)
        XCTAssertEqual(probe.sessionReport()[.total]?.max ?? 0, 90, accuracy: 0.01)
        XCTAssertEqual(probe.sessionReport().frames, 1200)
        probe.reset()
        XCTAssertEqual(probe.recentReport(), LatencyReport())
        XCTAssertEqual(probe.sessionReport(), LatencyReport())
    }

    func testUnknownOrImpossibleTimesAreLeftOut() {
        let probe = LatencyProbe()
        probe.record(FrameTimes(complete: 5, decoded: 5.003, shown: 5.02))       // first packet unknown
        probe.record(FrameTimes(firstPacket: 6, complete: 5.9, decoded: 6.1))    // out of order
        probe.record(times(total: 5000))                                         // the Mac slept
        let r = probe.recentReport()
        XCTAssertNil(r[.total])
        XCTAssertNil(r[.reception])
        XCTAssertEqual(r[.decode]?.count, 2)
        XCTAssertEqual(r.frames, 0)
    }

    func testValuesBeyondTheHistogramKeepTheRealMaximum() {
        let probe = LatencyProbe()
        for _ in 0..<10 { probe.record(times(total: 400)) }
        XCTAssertEqual(probe.sessionReport()[.total]?.p99 ?? 0, 400, accuracy: 0.01)
    }

    /// Runs at every frame of a stream: it must cost nothing noticeable (16.7 ms per frame at 60 FPS).
    func testCost() {
        let probe = LatencyProbe()
        let t = FrameTimes(firstPacket: 10, complete: 10.004, decoded: 10.007, ready: 10.009, picked: 10.020, drawn: 10.022, shown: 10.036)
        let n = 20_000
        var start = CACurrentMediaTime()
        for _ in 0..<n { probe.record(t) }
        let record = (CACurrentMediaTime() - start) / Double(n) * 1_000_000
        start = CACurrentMediaTime()
        for _ in 0..<20 { _ = probe.recentReport() }
        let report = (CACurrentMediaTime() - start) / 20 * 1_000_000
        print(String(format: "LATPROBE record %.2f µs per frame, report %.0f µs", record, report))
        XCTAssertLessThan(record, 100)
    }

    func testTableHidesWhatIsNotMeasured() {
        XCTAssertEqual(LatencyTable.lines(LatencyReport(), metal: true, layerDropped: nil, roundTripMs: 6, inputMs: 0).count, 1)
        let probe = LatencyProbe()
        probe.record(FrameTimes(firstPacket: 10, complete: 10.004, decoded: 10.007, ready: 10.007, picked: 10.020, drawn: 10.022, shown: 10.036))
        let r = probe.recentReport()
        // Title, five stages (no frame generation), total, then the button estimate once the network is known.
        XCTAssertEqual(LatencyTable.lines(r, metal: true, layerDropped: nil, roundTripMs: nil, inputMs: 0).count, 7)
        let full = LatencyTable.lines(r, metal: true, layerDropped: nil, roundTripMs: 6, inputMs: 0)
        XCTAssertEqual(full.count, 8)
        XCTAssertTrue(full[7].contains("42"), full[7])
        XCTAssertEqual(full.filter { $0.hasSuffix("◂") }.count, 1)
        // HDR10: the end of the way is unknown, so no estimate.
        let hdr = LatencyTable.lines(r, metal: false, layerDropped: 3, roundTripMs: 6, inputMs: 0)
        XCTAssertFalse(hdr.contains { $0.contains("≈") })
    }
}

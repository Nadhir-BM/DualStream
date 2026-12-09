import XCTest
@testable import DualStreamKit

final class InputPathTests: XCTestCase {
    private func events(_ a: DSGamepadState, _ b: DSGamepadState) -> [[UInt8]] {
        var out: [[UInt8]] = []
        DSFeedbackLoopSender.appendHistoryEvents(from: a, to: b) { ev in
            let all = [ev.bytes.0, ev.bytes.1, ev.bytes.2, ev.bytes.3, ev.bytes.4]
            out.append(Array(all.prefix(ev.length)))
        }
        return out
    }

    func testReleasesComeBeforePresses() {
        var a = DSGamepadState(); a.buttons = [.cross]
        var b = DSGamepadState(); b.buttons = [.circle]
        let ev = events(a, b)
        XCTAssertEqual(ev, [[0x80, 0x88, 0x00], [0x80, 0x89, 0xFF]])
    }

    func testNoEventsWhenOnlySticksMove() {
        var b = DSGamepadState(); b.leftStickX = 1200
        XCTAssertTrue(events(DSGamepadState(), b).isEmpty)
    }

    func testTriggerReleaseIsReported() {
        var a = DSGamepadState(); a.r2Analog = 200
        var released = false
        DSFeedbackLoopSender.appendHistoryEvents(from: a, to: DSGamepadState()) { _ in released = true }
        XCTAssertTrue(released)
        XCTAssertTrue(DSFeedbackLoopSender.appendHistoryEvents(from: a, to: DSGamepadState()) { _ in })
    }

    func testRTTEstimatorFollowsRFC6298() {
        var r = DSRTTEstimator()
        r.add(sampleNs: 20_000_000)
        XCTAssertEqual(r.smoothedMs, 20, accuracy: 0.001)
        XCTAssertEqual(r.variationMs, 10, accuracy: 0.001)
        r.add(sampleNs: 28_000_000)
        XCTAssertEqual(r.smoothedMs, 21, accuracy: 0.001)
        XCTAssertEqual(r.variationMs, 9.5, accuracy: 0.001)
        r.add(sampleNs: 0) // ignored
        XCTAssertEqual(r.samples, 2)
    }

    /// Before/after on this Mac: the old per-update diff (allocated arrays, 2×16 loop) vs the new one.
    func testHistoryDiffCostBeforeAfter() {
        var states: [DSGamepadState] = []
        for i in 0..<64 {
            var s = DSGamepadState()
            if i % 2 == 0 { s.buttons = [.cross] }
            s.r2Analog = UInt8(i * 3)
            s.leftStickX = Int16(i * 100)
            states.append(s)
        }
        let iterations = 200_000

        func oldDiff(_ prev: DSGamepadState, _ newState: DSGamepadState) -> Int {
            var n = 0
            let allButtons: [DSGamepadButtons] = [
                .cross, .circle, .square, .triangle, .dpadLeft, .dpadRight, .dpadUp, .dpadDown,
                .l1, .r1, .l3, .r3, .options, .share, .touchpad, .psHome
            ]
            for passPressed in [false, true] {
                for btn in allButtons {
                    let wasDown = prev.buttons.contains(btn)
                    let isDown = newState.buttons.contains(btn)
                    guard wasDown != isDown, isDown == passPressed else { continue }
                    if DSGamepadWireFormatter.HistoryEvent.button(btn, value: isDown ? 0xFF : 0) != nil { n += 1 }
                }
            }
            if prev.l2Analog != newState.l2Analog { n += 1 }
            if prev.r2Analog != newState.r2Analog { n += 1 }
            let prevTouches = [prev.touch0, prev.touch1]
            let newTouches = [newState.touch0, newState.touch1]
            for i in 0..<2 where prevTouches[i] != newTouches[i] { n += 1 }
            return n
        }

        var sink = 0
        var t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations { sink &+= oldDiff(states[i & 63], states[(i + 1) & 63]) }
        let oldNs = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(iterations)

        t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations {
            DSFeedbackLoopSender.appendHistoryEvents(from: states[i & 63], to: states[(i + 1) & 63]) { _ in sink &+= 1 }
        }
        let newNs = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(iterations)
        print(String(format: "[bench] diff entrées manette : avant %.0f ns, après %.0f ns (sink %d)", oldNs, newNs, sink))
        XCTAssertLessThan(newNs, oldNs * 1.5)
    }
}

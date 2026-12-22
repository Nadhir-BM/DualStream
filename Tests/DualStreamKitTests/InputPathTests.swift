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
        XCTAssertEqual(events(a, DSGamepadState()), [[0x80, 0x87, 0x00]])
    }

    /// The console's side: keeps the number of the last event applied and takes from each packet
    /// only as many of its newest events as that number moved.
    private struct Console {
        var lastNumber = UInt16.max
        var values: [UInt8: UInt8] = [:]

        mutating func receive(_ history: DSInputHistory, number: UInt16) {
            var bytes = [UInt8](repeating: 0, count: DSInputHistory.capacity * DSInputHistory.maxEventBytes)
            let length = bytes.withUnsafeMutableBufferPointer { history.write(to: $0.baseAddress!) }
            let moved = Int16(bitPattern: number &- lastNumber)
            guard moved > 0 else { return }
            lastNumber = number
            // 3-byte events only (triggers and the buttons these tests use).
            let events = stride(from: 0, to: length, by: 3).map { (bytes[$0 + 1], bytes[$0 + 2]) }
            for (id, value) in events.prefix(Int(moved)).reversed() { values[id] = value }
        }
    }

    /// Plays a scenario; `lost` tells which moments drop packets. Returns the R2 value the console ends with.
    private func consoleR2(steps: [(ms: UInt64, state: DSGamepadState)], endMs: UInt64,
                           lost: (UInt64) -> Bool, reassert: Bool = true) -> UInt8 {
        var history = DSInputHistory()
        var schedule = DSInputReassertSchedule()
        var state = DSGamepadState()
        var console = Console()
        // Times start at 1 s so that no deadline is ever close to 0.
        let base: UInt64 = 1_000_000_000
        for ms in 0...endMs {
            let now = base + ms * 1_000_000
            var pushed = false
            func push(_ ev: DSGamepadWireFormatter.HistoryEvent) { history.push(ev); pushed = true }
            for step in steps where step.ms == ms {
                DSFeedbackLoopSender.appendHistoryEvents(from: state, to: step.state, push)
                if reassert { schedule.track(from: state, to: step.state, nowNs: now) }
                state = step.state
            }
            schedule.takeDue(nowNs: now, state: state, push)
            if pushed, !lost(ms) { console.receive(history, number: history.newestNumber) }
        }
        return console.values[0x87] ?? 0
    }

    func testEveryChangeOfOneReportReachesTheConsole() {
        // Handbrake (cross) released in the same report as both triggers move: three events, one packet.
        let before = state(l2: 10, r2: 200, [.cross]), after = state(l2: 90, r2: 0)
        var history = DSInputHistory(), console = Console()
        DSFeedbackLoopSender.appendHistoryEvents(from: DSGamepadState(), to: before) { history.push($0) }
        console.receive(history, number: history.newestNumber)
        XCTAssertEqual(console.values, [0x88: 0xFF, 0x86: 10, 0x87: 200])

        // Numbering packets (the former way) loses everything but the newest event.
        var former = console
        DSFeedbackLoopSender.appendHistoryEvents(from: before, to: after) { history.push($0) }
        former.receive(history, number: former.lastNumber + 1)
        XCTAssertEqual(former.values[0x88], 0xFF, "the button stayed held")

        console.receive(history, number: history.newestNumber)
        XCTAssertEqual(console.values, [0x88: 0, 0x86: 90, 0x87: 0])
    }

    func testHistoryNumbersStartAtZeroAndWrap() {
        var history = DSInputHistory()
        history.push(.trigger(isRight: true, value: 1))
        XCTAssertEqual(history.newestNumber, 0)
        for _ in 0..<65_536 { history.push(.trigger(isRight: true, value: 2)) }
        XCTAssertEqual(history.newestNumber, 0)
        XCTAssertEqual(history.count, DSInputHistory.capacity)
    }

    private func state(l2: UInt8 = 0, r2: UInt8 = 0, _ buttons: DSGamepadButtons = []) -> DSGamepadState {
        var s = DSGamepadState(); s.l2Analog = l2; s.r2Analog = r2; s.buttons = buttons
        return s
    }

    func testLostReleaseOfR2WhileL2KeepsMovingIsRecovered() {
        // R2 is released at 10 ms during a 100 ms network cut, L2 moves at every report (4 ms).
        var steps: [(ms: UInt64, state: DSGamepadState)] = [(0, state(l2: 100, r2: 255))]
        for i in 0..<100 { steps.append((10 + UInt64(i) * 4, state(l2: 100 + UInt8(i % 2)))) }
        let lost: (UInt64) -> Bool = { (10..<110).contains($0) }
        XCTAssertEqual(consoleR2(steps: steps, endMs: 2_000, lost: lost, reassert: false), 255,
                       "the scenario must really hold R2 without the re-sends")
        XCTAssertEqual(consoleR2(steps: steps, endMs: 2_000, lost: lost), 0)
    }

    func testR2StoppingJustAboveZeroIsRecovered() {
        let steps: [(ms: UInt64, state: DSGamepadState)] = [(0, state(r2: 255)), (10, state(r2: 2))]
        XCTAssertEqual(consoleR2(steps: steps, endMs: 2_000, lost: { (10..<40).contains($0) }), 2)
    }

    func testR2ReleaseSurvivesALongNetworkCut() {
        let steps: [(ms: UInt64, state: DSGamepadState)] = [(0, state(r2: 255)), (10, state())]
        XCTAssertEqual(consoleR2(steps: steps, endMs: 2_000, lost: { (10..<900).contains($0) }), 0)
    }

    func testReassertStopsAndNeverReleasesAPressedButton() {
        var schedule = DSInputReassertSchedule()
        schedule.track(from: state(l2: 0, [.cross]), to: state(), nowNs: 0)
        schedule.track(from: state(), to: state(l2: 0, [.cross]), nowNs: 5_000_000)
        XCTAssertNil(schedule.nextDeadlineNs, "pressed again: its release must not be sent any more")

        schedule.track(from: state(r2: 255), to: state(), nowNs: 0)
        var sent = 0
        for ms in 0...5_000 { schedule.takeDue(nowNs: UInt64(ms) * 1_000_000, state: state()) { _ in sent += 1 } }
        XCTAssertEqual(sent, DSInputReassertSchedule.delaysNs.count)
        XCTAssertNil(schedule.nextDeadlineNs)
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

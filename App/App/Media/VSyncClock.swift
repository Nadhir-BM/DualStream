import AppKit
import CoreVideo
import os

/// Screen refresh clock for macOS 13, which has neither `CADisplayLink` nor `CAMetalDisplayLink`. Same contract as
/// a display link: one call per refresh (or every n refreshes), with the time of the previous and next one.
final class VSyncClock: NSObject, @unchecked Sendable {
    private struct State {
        var stride = 1
        var lastVSync: CFTimeInterval = 0
        var stopped = false
    }
    private let link: CVDisplayLink
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// (previous refresh, refresh to render for), in `CACurrentMediaTime` time.
    private let onTick: @Sendable (CFTimeInterval, CFTimeInterval) -> Void

    init?(display: CGDirectDisplayID, onTick: @escaping @Sendable (CFTimeInterval, CFTimeInterval) -> Void) {
        var created: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(display, &created) == kCVReturnSuccess, let created else { return nil }
        link = created
        self.onTick = onTick
        super.init()
        CVDisplayLinkSetOutputHandler(created) { [weak self] _, _, output, _, _ in
            self?.tick(output.pointee)
            return kCVReturnSuccess
        }
    }

    func start() { CVDisplayLinkStart(link) }

    /// No new call starts after this. Stopping waits for the call in progress, so it is done elsewhere: that
    /// call may be waiting for a lock held by the caller.
    func stop() {
        state.withLock { $0.stopped = true }
        DispatchQueue.global(qos: .userInitiated).async { CVDisplayLinkStop(self.link) }
    }

    func setDisplay(_ display: CGDirectDisplayID) {
        guard CVDisplayLinkGetCurrentCGDisplay(link) != display else { return }
        CVDisplayLinkSetCurrentCGDisplay(link, display)
    }

    func setRate(_ fps: Double, screenFPS: Double) {
        let stride = Self.stride(fps: fps, screenFPS: screenFPS)
        state.withLock { $0.stride = stride }
    }

    /// Refreshes between two calls for a wanted rate.
    static func stride(fps: Double, screenFPS: Double) -> Int {
        guard fps > 0, screenFPS > fps else { return 1 }
        return max(1, Int((screenFPS / fps).rounded()))
    }

    /// First refresh after `now`, from any refresh time announced by the system (it can be several ahead).
    static func nextVSync(announced: CFTimeInterval, now: CFTimeInterval, period: CFTimeInterval) -> CFTimeInterval {
        guard period > 0 else { return announced }
        return announced - ((announced - now) / period).rounded(.up) * period + period
    }

    private func tick(_ output: CVTimeStamp) {
        let measured = CVDisplayLinkGetActualOutputVideoRefreshPeriod(link)
        let period = measured > 0.002 && measured < 0.1 ? measured : 1.0 / 60.0
        let announced = Double(output.hostTime) / CVGetHostClockFrequency()
        let next = Self.nextVSync(announced: announced, now: CACurrentMediaTime(), period: period)
        let stride = state.withLock { s -> Int? in
            guard !s.stopped else { return nil }
            // The same refresh announced twice, or one skipped on purpose.
            if next - s.lastVSync < (Double(s.stride) - 0.5) * period { return nil }
            s.lastVSync = next
            return s.stride
        }
        guard let stride else { return }
        let target = next + Double(stride - 1) * period
        onTick(target - Double(stride) * period, target)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

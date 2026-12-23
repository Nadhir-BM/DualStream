import XCTest
import AppKit
import QuartzCore
import os
import DualStreamKit
@testable import DualStream

/// The latency measurement on the real chain: a 1080p60 HEVC stream goes through the app's own decoder and display
/// into a real window, on the Metal path then on the layer path (HDR10). No console: the network part is simulated
/// (first packet announced 4 ms before the frame, 24 ms for one frame in twenty).
///   DS_BENCH_LATENCY=8 swift test --filter LatencyChainTests
final class LatencyChainTests: XCTestCase {
    @MainActor
    func testStagesOnBothPaths() throws {
        guard let text = ProcessInfo.processInfo.environment["DS_BENCH_LATENCY"], let seconds = Double(text) else {
            throw XCTSkip("set DS_BENCH_LATENCY=<seconds>")
        }
        let stream = try StreamCostBenchmarkTests.annexBStream(frames: 120, width: 1920, height: 1080, bitrate: 30_000_000)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let screen = try XCTUnwrap(NSScreen.main)
        for metal in [true, false] {
            let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 1280, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = VideoContainerNSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))

            // The codec picks the path; the pictures themselves are the same.
            let renderer = VideoToolboxRenderer(codec: metal ? .hevc : .hevcHDR10)
            let presenter = metal ? MetalVideoPresenter() : nil
            if let presenter {
                presenter.streamFPS = 60
                presenter.screenMaxFPS = screen.maximumFramesPerSecond
                presenter.configure(FrameEnhancementSettings(upscaler: .fsr1, sharpness: 0.5))
                presenter.reset()
                view.setPresenter(presenter, displayMode: .fit)
                renderer.metalPresenter = presenter
            } else {
                renderer.displayLayer = view.displayLayer
                renderer.configureLayerPacing(streamFPS: 60, lowLatency: false, strongPacing: true)
            }
            let stop = OSAllocatedUnfairLock(initialState: false)
            let feeder = Thread {
                let start = CACurrentMediaTime()
                var i = 0
                while !stop.withLock({ $0 }) {
                    let wait = start + Double(i) / 60 - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                    let frame = stream[i % stream.count]
                    let reception: UInt64 = i % 20 == 0 ? 24_000_000 : 4_000_000
                    frame.withUnsafeBytes { raw in
                        _ = renderer.pushAnnexBFrame(buffer: raw.bindMemory(to: UInt8.self).baseAddress!, size: frame.count, framesLost: 0,
                                                     firstPacketNs: DispatchTime.now().uptimeNanoseconds - reception)
                    }
                    i += 1
                }
            }
            feeder.qualityOfService = .userInteractive
            feeder.start()
            let probe = presenter?.latencyProbe ?? renderer.layerProbe
            RunLoop.main.run(until: Date().addingTimeInterval(2))
            probe.reset()
            let layer = OSAllocatedUnfairLock<Int?>(initialState: nil)
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if !metal { renderer.readLayerDroppedFrames { n in layer.withLock { $0 = n } } }
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            }
            let report = probe.sessionReport()
            let ema = presenter?.measuredLatencyMs
            stop.withLock { $0 = true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            view.setPresenter(nil, displayMode: .fit)
            renderer.metalPresenter = nil
            presenter?.releaseGPUResources()
            window.orderOut(nil)

            print("LATCHAIN \(metal ? "Metal" : "HDR10") • \(report.frames) images • moyenne historique \(ema.map { String(format: "%.1f", $0) } ?? "—") ms ")
            LatencyTable.lines(report, metal: metal, layerDropped: layer.withLock { $0 }, roundTripMs: 6, inputMs: 0.1).forEach { print("LATCHAIN " + $0) }

            XCTAssertGreaterThan(Double(report.frames), seconds * 60 * 0.8)
            XCTAssertEqual(report[.reception]?.mean ?? 0, 5, accuracy: 0.5)
            XCTAssertEqual(report[.reception]?.p99 ?? 0, 24, accuracy: 1)
            // Nothing is missing between the stages: together they make the whole.
            let sum = LatencyStage.allCases.filter { $0 != .total }.compactMap { report[$0]?.mean }.reduce(0, +)
            XCTAssertEqual(sum, report[.total]?.mean ?? 0, accuracy: 0.5)
        }
    }
}

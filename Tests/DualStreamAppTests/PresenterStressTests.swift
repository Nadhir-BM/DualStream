import XCTest
import CoreVideo
@testable import DualStream

/// What a stream goes through: frames of changing size and rate, settings changed while playing, reconnections,
/// GPU memory given back, all from different threads.
final class PresenterStressTests: XCTestCase {
    private func frame(_ w: Int, _ h: Int, _ seed: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        for plane in 0..<2 {
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(pb!, plane) * CVPixelBufferGetHeightOfPlane(pb!, plane)
            memset(CVPixelBufferGetBaseAddressOfPlane(pb!, plane)!, Int32(60 + (seed * 13) % 120), bytes)
        }
        CVPixelBufferUnlockBaseAddress(pb!, [])
        return pb!
    }

    func testStreamSurvivesChangesFromEveryThread() throws {
        guard let presenter = MetalVideoPresenter() else { throw XCTSkip("Metal unavailable") }
        presenter.streamFPS = 30
        presenter.screenMaxFPS = 120
        let sizes = [(1280, 720), (1920, 1080), (960, 540)]
        let frames = sizes.map { s in (0..<4).map { frame(s.0, s.1, $0) } }
        let modes: [FrameGenerationMode] = [.motionFlow, .off, .motionPredict, .motionFlow]
        let done = DispatchGroup()
        let end = Date().addingTimeInterval(4)
        // Decode thread: a new size every 25 frames, now and then a gap.
        DispatchQueue.global(qos: .userInteractive).async(group: done) {
            var n = 0
            while Date() < end {
                presenter.submit(frames[(n / 25) % 3][n % 4], slots: n % 17 == 0 ? 3 : 1)
                n += 1
                usleep(8_000)
            }
        }
        // Settings changed while playing.
        DispatchQueue.global().async(group: done) {
            var n = 0
            while Date() < end {
                var s = FrameEnhancementSettings()
                s.frameGeneration = modes[n % modes.count]
                s.lowLatency = n % 2 == 0
                presenter.configure(s)
                presenter.streamFPS = n % 3 == 0 ? 60 : 30
                presenter.screenMaxFPS = n % 5 == 0 ? 60 : 120
                _ = presenter.diagnostics
                n += 1
                usleep(120_000)
            }
        }
        // Reconnections.
        DispatchQueue.global().async(group: done) {
            while Date() < end { usleep(700_000); presenter.reset() }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success, "nothing may block")

        presenter.releaseGPUResources()
    }

    /// Hours of play must not pile up memory: the generator reuses its textures and output pictures.
    func testGeneratorMemoryIsStable() throws {
        guard let gen = MetalOpticalFlowFrameGenerator(width: 1280, height: 720, count: 1) else { throw XCTSkip("Metal unavailable") }
        let frames = (0..<4).map { frame(1280, 720, $0) }
        func run(_ n: Int) {
            for k in 0..<n {
                autoreleasepool {
                    let sem = DispatchSemaphore(value: 0)
                    gen.generate(previous: frames[k % 4], current: frames[(k + 1) % 4], count: 1) { _ in sem.signal() }
                    XCTAssertEqual(sem.wait(timeout: .now() + 5), .success)
                }
            }
        }
        run(30)
        let before = AppState.physicalFootprintMB()
        run(600)
        XCTAssertLessThan(AppState.physicalFootprintMB() - before, 20, "MB after 600 more frames")
    }

    /// Reconnections while pictures are being drawn. Most useful with `swift test --sanitize=thread`.
    func testResetWhileDrawing() throws {
        guard !NSScreen.screens.isEmpty, let presenter = MetalVideoPresenter() else { throw XCTSkip("no screen or no Metal") }
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 640, height: 360)
        presenter.streamFPS = 60
        presenter.screenMaxFPS = 60
        presenter.attach(layer: layer)
        let frames = (0..<4).map { frame(640, 360, $0) }, done = DispatchGroup(), end = Date().addingTimeInterval(3)
        var drawn = 0
        DispatchQueue.global(qos: .userInteractive).async(group: done) {
            var n = 0
            while Date() < end { presenter.submit(frames[n % 4], slots: 1); n += 1; usleep(8_000) }
        }
        DispatchQueue.global().async(group: done) {
            var n = 0
            while Date() < end { usleep(300); n += 1; if n % 100 == 0 { presenter.reset() } else { presenter.releaseGPUResources() } }
        }
        while done.wait(timeout: .now()) != .success {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            if presenter.diagnostics.outputWidth > 0 { drawn += 1 }
        }
        presenter.stopDisplayLink()
        presenter.releaseGPUResources()
        XCTAssertGreaterThan(drawn, 0, "pictures were drawn during the test")
    }
}

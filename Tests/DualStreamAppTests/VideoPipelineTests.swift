import XCTest
import CoreVideo
import Metal
@testable import DualStream

final class FramePacerTests: XCTestCase {
    /// Regular 60 FPS source on a 60 Hz display: every frame is shown once, none is dropped.
    func testSteadyStreamDropsNothing() {
        var pacer = FramePacer<Int>(nominalInterval: 1.0 / 60)
        pacer.refreshPeriod = 1.0 / 60
        pacer.vsyncReference = 0
        var shown: [Int] = []
        var t = 1.0
        for i in 0..<300 {
            let s = pacer.slot(forArrival: t, slots: 1)
            pacer.enqueue([i], previous: s.previous, current: s.current, now: t)
            if let f = pacer.select(target: t + pacer.delay + 1.0 / 60) { shown.append(f) }
            t += 1.0 / 60
        }
        XCTAssertEqual(pacer.droppedFrames, 0)
        XCTAssertGreaterThan(shown.count, 290)
        XCTAssertEqual(shown, shown.sorted(), "frames must stay in order")
    }

    /// Three frames due at the same refresh (burst after a stall): only the newest is shown, two are counted as dropped.
    func testBurstCountsPassedOverFrames() {
        var pacer = FramePacer<Int>(nominalInterval: 1.0 / 60)
        pacer.refreshPeriod = 1.0 / 60
        let first = pacer.slot(forArrival: 1.0, slots: 1)
        pacer.enqueue([0], previous: first.previous, current: first.current, now: 1.0)
        var last = first
        for i in 1...2 {
            last = pacer.slot(forArrival: 1.0 + Double(i) / 60, slots: 1)
            pacer.enqueue([i], previous: last.previous, current: last.current, now: 1.0)
        }
        XCTAssertEqual(pacer.select(target: last.current + 1), 2)
        XCTAssertEqual(pacer.droppedFrames, 2)
        pacer.reset()
        XCTAssertEqual(pacer.droppedFrames, 0)
    }

    /// Frame generation: interpolated frames are spread between two source frames, then the source frame.
    func testGeneratedFramesAreSpreadBeforeSourceFrame() {
        var pacer = FramePacer<String>(nominalInterval: 1.0 / 60)
        pacer.refreshPeriod = 1.0 / 120
        _ = pacer.slot(forArrival: 1.0, slots: 1)
        let s = pacer.slot(forArrival: 1.0 + 1.0 / 60, slots: 1)
        pacer.enqueue(["generated", "source"], previous: s.previous, current: s.current, now: 1.0)
        let times = pacer.queue.map(\.displayAt)
        XCTAssertEqual(pacer.queue.map(\.payload), ["generated", "source"])
        XCTAssertEqual(times[1] - times[0], 1.0 / 120, accuracy: 1e-9)
    }
}

final class MetalPipelineMemoryTests: XCTestCase {
    private func makeNV12(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
        return pb
    }

    /// After a 1080p → 4K FSR session with filters, releasing gives back every intermediate texture.
    func testReleaseFreesIntermediateTextures() throws {
        guard let pipeline = MetalImagePipeline() else { throw XCTSkip("Metal unavailable") }
        let device = pipeline.device
        let baseline = device.currentAllocatedSize
        guard let pb = makeNV12(width: 1920, height: 1080),
              let work = pipeline.makeTexture(width: 1920, height: 1080) else { return XCTFail("setup") }
        for _ in 0..<3 {
            let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
            _ = pipeline.encodeConversion(pb, into: work, artifacts: .low, denoise: .low, commandBuffer: cb)
            let image = pipeline.encodeTemporalDenoise(work, commandBuffer: cb)
            _ = pipeline.encodeUpscale(image, upscaler: .fsr1, width: 3840, height: 2160, commandBuffer: cb)
            _ = pipeline.encodeUpscale(image, upscaler: .metalFXSpatial, width: 3840, height: 2160, commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
        }
        let held = pipeline.intermediateTextureBytes
        let inUse = device.currentAllocatedSize
        XCTAssertGreaterThan(held, 100_000_000, "FSR (EASU) and MetalFX at 4K each keep a 66 MB rgba16Float target")

        pipeline.releaseIntermediateTextures()
        let after = device.currentAllocatedSize
        XCTAssertEqual(pipeline.intermediateTextureBytes, 0)
        XCTAssertLessThan(after, inUse)
        print(String(format: "GPUMEM baseline %.1f MB • after 4K FSR session %.1f MB (intermediates %.1f MB) • after release %.1f MB",
                     Double(baseline) / 1e6, Double(inUse) / 1e6, Double(held) / 1e6, Double(after) / 1e6))

        // Still works after the release (textures are recreated on demand).
        let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
        let out = pipeline.encodeUpscale(work, upscaler: .fsr1, width: 2560, height: 1440, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(out.width, 2560)
        XCTAssertEqual(cb.status, .completed)
    }
}

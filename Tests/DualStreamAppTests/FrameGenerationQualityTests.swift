import XCTest
import CoreVideo
@testable import DualStream

/// What a generated frame must never show, on small pictures drawn here (no encoder, no reference image).
final class FrameGenerationQualityTests: XCTestCase {
    private let w = 640, h = 368

    /// Smooth value noise, different for each `seed`, seen through a window moved by `x` pixels.
    private func texture(_ x: Int, _ y: Int, seed: Int) -> Double {
        func hash(_ a: Int, _ b: Int) -> Double {
            var v = UInt32(truncatingIfNeeded: a &* 374761393 &+ b &* 668265263 &+ seed &* 982451653)
            v = (v ^ (v >> 13)) &* 1274126177
            return Double(v ^ (v >> 16)) / Double(UInt32.max)
        }
        let cell = 12.0, fx = Double(x) / cell, fy = Double(y) / cell
        let ix = Int(floor(fx)), iy = Int(floor(fy)), tx = fx - floor(fx), ty = fy - floor(fy)
        let sx = tx * tx * (3 - 2 * tx), sy = ty * ty * (3 - 2 * ty)
        return (hash(ix, iy) * (1 - sx) + hash(ix + 1, iy) * sx) * (1 - sy) + (hash(ix, iy + 1) * (1 - sx) + hash(ix + 1, iy + 1) * sx) * sy
    }

    private func frame(shift: Int, seed: Int = 1) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<h { for x in 0..<w {
            let v = UInt8(30 + 190 * texture(x + shift, y, seed: seed))
            let p = base + y * row + x * 4
            p[0] = v; p[1] = v; p[2] = v; p[3] = 255
        } }
        return buffer
    }

    private func generate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, count: Int = 1) throws -> [[Float]] {
        guard let g = MetalOpticalFlowFrameGenerator(width: w, height: h, count: count) else { throw XCTSkip("Metal unavailable") }
        let done = expectation(description: "generated")
        var result: [CVPixelBuffer]?
        g.generate(previous: a, current: b, count: count) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result).map(FrameGenerationBenchmarkTests.luma)
    }

    /// Mean absolute difference over the columns `xs`.
    private func difference(_ a: [Float], _ b: [Float], xs: Range<Int>) -> Float {
        var sum: Float = 0
        for y in 0..<h { for x in xs { sum += abs(a[y * w + x] - b[y * w + x]) } }
        return sum / Float(h * xs.count)
    }

    func testStillPictureIsUnchanged() throws {
        let f = try frame(shift: 0)
        let out = try generate(f, try frame(shift: 0))
        XCTAssertLessThan(difference(out[0], FrameGenerationBenchmarkTests.luma(f), xs: 0..<w), 0.6)
    }

    /// Two different scenes: the old one stays, with nothing of the new one in it.
    func testSceneChangeIsNeverMixed() throws {
        let old = try frame(shift: 0, seed: 1), new = try frame(shift: 0, seed: 2)
        let reference = FrameGenerationBenchmarkTests.luma(old)
        for picture in try generate(old, new, count: 3) {
            XCTAssertLessThan(difference(picture, reference, xs: 0..<w), 0.6)
        }
    }

    /// A camera pan: what enters or leaves the screen is as good as the middle of the picture.
    func testPanIsRightUpToTheBorders() throws {
        let out = try generate(try frame(shift: 0), try frame(shift: 48))
        let truth = FrameGenerationBenchmarkTests.luma(try frame(shift: 24))
        XCTAssertLessThan(difference(out[0], truth, xs: 100..<(w - 100)), 1.5)
        XCTAssertLessThan(difference(out[0], truth, xs: 0..<24), 4)
        XCTAssertLessThan(difference(out[0], truth, xs: (w - 24)..<w), 4)
    }

    /// Three frames between two game frames: each one stands at its own instant.
    func testQuarterPhasesStandAtTheirOwnInstant() throws {
        let out = try generate(try frame(shift: 0), try frame(shift: 32), count: 3)
        for (i, picture) in out.enumerated() {
            let truth = FrameGenerationBenchmarkTests.luma(try frame(shift: 8 * (i + 1)))
            XCTAssertLessThan(difference(picture, truth, xs: 80..<(w - 80)), 1.5, "phase \(i + 1)/4")
        }
    }
}

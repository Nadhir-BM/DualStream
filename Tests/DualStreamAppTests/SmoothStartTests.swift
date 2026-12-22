import XCTest
import AppKit
import QuartzCore
import CoreVideo
@testable import DualStream

/// Nothing slow stands in front of the game picture or of the main thread.
final class SmoothStartTests: XCTestCase {
    /// Moving stripes, in the format the decoder delivers.
    private static func frames(width: Int, height: Int, count: Int) throws -> [CVPixelBuffer] {
        try (0..<count).map { n in
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for y in 0..<height { for x in 0..<width { luma[y * row + x] = UInt8(40 + ((x + n * 8) / 16 + y / 16) % 8 * 20) } }
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
            return buffer
        }
    }

    /// The first compilation of the shaders takes about 0.4 s: game frames keep going meanwhile, and generated
    /// frames start once the generator is ready.
    func testGameFramesNeverWaitForTheGenerator() throws {
        let frames = try Self.frames(width: 1280, height: 720, count: 8)
        for mode in [FrameGenerationMode.motionFlow, .motionPredict] {
            MetalVideoPresenter.generatorBuildDelay = 0.4
            defer { MetalVideoPresenter.generatorBuildDelay = 0 }
            let presenter = try XCTUnwrap(MetalVideoPresenter())
            presenter.streamFPS = 30; presenter.screenMaxFPS = 60
            var s = FrameEnhancementSettings(); s.frameGeneration = mode
            presenter.configure(s); presenter.reset()
            func send(_ n: Int) -> Double {
                (0..<n).map { i in
                    let t = CACurrentMediaTime()
                    presenter.submit(frames[i % frames.count], slots: 1, receivedAt: t)
                    presenter.waitForGenerationQueue()
                    let spent = CACurrentMediaTime() - t
                    Thread.sleep(forTimeInterval: max(0, 1.0 / 30 - spent))
                    return spent
                }.max()!
            }
            XCTAssertLessThan(send(6), 0.15, "a game frame waited for the generator (\(mode))")
            XCTAssertEqual(presenter.diagnostics.generationMs, 0, "nothing can be generated yet")
            Thread.sleep(forTimeInterval: 0.8)
            _ = send(6)
            XCTAssertGreaterThan(presenter.diagnostics.generationMs, 0, "generation never started (\(mode))")
        }
    }

    /// A stream that ends while its generator is being prepared leaves nothing behind for the next one.
    func testStreamEndedDuringThePreparation() throws {
        let frames = try Self.frames(width: 640, height: 360, count: 4)
        MetalVideoPresenter.generatorBuildDelay = 0.2
        defer { MetalVideoPresenter.generatorBuildDelay = 0 }
        let presenter = try XCTUnwrap(MetalVideoPresenter())
        presenter.streamFPS = 30; presenter.screenMaxFPS = 60
        var s = FrameEnhancementSettings(); s.frameGeneration = .motionFlow
        presenter.configure(s)
        for _ in 0..<3 {
            presenter.reset()
            for f in frames { presenter.submit(f); presenter.waitForGenerationQueue() }
        }
        presenter.reset()
        Thread.sleep(forTimeInterval: 0.9)
        XCTAssertFalse(presenter.hasGenerator, "a generator prepared for a finished stream was kept")
    }

    /// Unpacked in the background, a picture keeps exactly the same pixels.
    func testPicturesKeepTheirPixels() throws {
        let side = 64
        for alpha in [CGImageAlphaInfo.premultipliedLast, .noneSkipLast] {
            let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: alpha.rawValue))
            for i in 0..<200 {
                context.setFillColor(CGColor(red: Double(i * 37 % 100) / 100, green: Double(i * 53 % 100) / 100, blue: Double(i * 71 % 100) / 100,
                                             alpha: alpha == .noneSkipLast ? 1 : Double(i % 10) / 10))
                context.fill(CGRect(x: i * 7 % side, y: i * 13 % side, width: 9, height: 9))
            }
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            for type in [NSBitmapImageRep.FileType.png, .jpeg] {
                let data = try XCTUnwrap(rep.representation(using: type, properties: [:]))
                let plain = try XCTUnwrap(NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let ready = try XCTUnwrap(RemoteImageMemory.decoded(data))
                func pixels(_ image: CGImage) throws -> [UInt8] {
                    let out = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    out.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                    return Array(UnsafeRawBufferPointer(start: out.data!, count: side * side * 4))
                }
                XCTAssertEqual(ready.width, plain.width)
                XCTAssertEqual(ready.colorSpace, plain.colorSpace)
                let gap = zip(try pixels(plain), try pixels(ready)).map { abs(Int($0) - Int($1)) }.max()!
                XCTAssertLessThanOrEqual(gap, alpha == .noneSkipLast ? 0 : 1, "\(type) \(alpha)")
            }
        }
        XCTAssertNil(RemoteImageMemory.decoded(Data("not a picture".utf8)))
    }
}

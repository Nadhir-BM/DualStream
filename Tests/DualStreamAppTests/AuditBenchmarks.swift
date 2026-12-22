import XCTest
import AppKit
import SwiftUI
import CoreVideo
import DualStreamKit
@testable import DualStream

/// Offline bench (DS_BENCH=1): costs the other benches do not cover — starting a frame generator, a picture
/// that arrives from the network.
@MainActor
final class AuditBenchmarks: XCTestCase {
    private func requireBench() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
    }
    private func ms(_ block: () throws -> Void) rethrows -> Double {
        let t = CACurrentMediaTime(); try block(); return (CACurrentMediaTime() - t) * 1000
    }
    private func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }

    /// Every game frame waits behind the creation of the generator (same serial queue).
    func testGeneratorStart() throws {
        try requireBench()
        for name in ["presenter", "flow", "predict"] {
            var times: [Double] = []
            for _ in 0..<6 {
                autoreleasepool {
                    times.append(ms {
                        switch name {
                        case "presenter": XCTAssertNotNil(MetalVideoPresenter())
                        case "flow": XCTAssertNotNil(MetalOpticalFlowFrameGenerator(width: 1920, height: 1080, count: 1))
                        default: XCTAssertNotNil(MetalOpticalFlowFrameGenerator(width: 1920, height: 1080, count: 1, predictive: true))
                        }
                    })
                }
            }
            print(String(format: "AUDITBENCH création %@ : première %.1f ms • suivantes %.1f ms (médiane de 5)", name, times[0], median(Array(times.dropFirst()))))
        }
    }

    /// Longest wait between two decoded frames leaving the generation queue when a stream starts.
    func testFirstFramesWithGeneration() throws {
        try requireBench()
        let frames = try LatencyBenchmarkTests.decodedFrames(width: 1920, height: 1080)
        var s = FrameEnhancementSettings(); s.frameGeneration = .motionFlow; s.lowLatency = false
        var waits: [Double] = []
        for _ in 0..<5 {
            let presenter = try XCTUnwrap(MetalVideoPresenter())
            presenter.streamFPS = 30; presenter.screenMaxFPS = 60
            presenter.configure(s); presenter.reset()
            var longest = 0.0
            for i in 0..<20 {
                let t = CACurrentMediaTime()
                presenter.submit(frames[i % frames.count], slots: 1, receivedAt: t)
                presenter.waitForGenerationQueue()
                longest = max(longest, (CACurrentMediaTime() - t) * 1000)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0 / 30))
            }
            waits.append(longest)
            presenter.releaseGPUResources()
        }
        print(String(format: "AUDITBENCH démarrage avec génération : image la plus retardée %.1f ms (médiane de 5 ; max %.1f)", median(waits), waits.max()!))
    }

    /// Main-thread time of the first drawing of a picture that has just arrived.
    func testPictureArrival() async throws {
        try requireBench()
        for side in [440, 1024] {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            var seed: UInt32 = 7
            for i in 0..<(rep.bytesPerRow * side) { seed = seed &* 1_664_525 &+ 1_013_904_223; rep.bitmapData![i] = i % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: (i / 97) &+ Int(seed >> 28)) }
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            var draws: [Double] = []
            for n in 0..<8 {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(side)-\(n).png")
                try png.write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let loaded = await RemoteImageMemory.load(url)
                let image = try XCTUnwrap(loaded)
                let target = try XCTUnwrap(CGContext(data: nil, width: 116, height: 116, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))
                draws.append(ms {
                    let g = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    if let g { target.draw(g, in: CGRect(x: 0, y: 0, width: 116, height: 116)) }
                })
            }
            print(String(format: "AUDITBENCH image %d px : premier dessin %.2f ms (médiane de 8)", side, median(draws)))
        }
    }
}

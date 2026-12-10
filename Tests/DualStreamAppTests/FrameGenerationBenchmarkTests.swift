import XCTest
import CoreVideo
import Metal
import VideoToolbox
@testable import DualStream

/// Offline bench (DS_BENCH=1): a 30 FPS game shown at 60 Hz. The console's 30 FPS frames are encoded in
/// real-time HEVC and decoded to NV12 like the app receives them; each generator creates the frame between
/// two of them, compared with the true in-between frame (PSNR / SSIM on luma), and is timed.
/// Baselines: repeating the previous frame (what plain 30 FPS shows) and a 50/50 blend.
final class FrameGenerationBenchmarkTests: XCTestCase {
    private func log(_ s: String) {
        print("FGBENCH " + s)
        if let path = ProcessInfo.processInfo.environment["DS_BENCH_OUT"] {
            let line = (s + "\n").data(using: .utf8)!
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line); h.closeFile() }
            else { FileManager.default.createFile(atPath: path, contents: line) }
        }
    }

    /// Luma (0–255) of a BGRA or 4:2:0 bi-planar (8/10-bit, video or full range) buffer.
    static func luma(_ pb: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var out = [Float](repeating: 0, count: w * h)
        switch fmt {
        case kCVPixelFormatType_32BGRA:
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<h { for x in 0..<w {
                let p = base + y * bpr + x * 4
                out[y * w + x] = 0.2126 * Float(p[2]) + 0.7152 * Float(p[1]) + 0.0722 * Float(p[0])
            } }
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let video = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            for y in 0..<h { for x in 0..<w {
                let v = Float(base[y * bpr + x])
                out[y * w + x] = video ? (v - 16) * 255 / 219 : v
            } }
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
            let video = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            for y in 0..<h { for x in 0..<w {
                let v = Float(base[y * stride + x] >> 6)
                out[y * w + x] = video ? (v - 64) * 255 / 876 : v * 255 / 1023
            } }
        default:
            return []
        }
        // Decoded/encoded luma is gamma-encoded like the BGRA reference: compare directly (clamped).
        return out.map { max(0, min(255, $0)) }
    }

    func testFrameGeneration30to60() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        guard let strip = VideoQualityBenchmarkTests.loadReferenceStrip(width: 2560, height: 1440) else { throw XCTSkip("no reference image") }
        let w = 1920, h = 1080, refW = 2560, refH = 1440
        let step = 12            // 6 px per 60 Hz refresh = 12 px per 30 FPS game frame
        let frames = 40
        let bitrate = 16_000_000

        let decoded = try VideoQualityBenchmarkTests.encodeDecodeSequence(strip: strip, refW: refW, refH: refH, srcW: w, srcH: h,
                                                                          frames: frames, step: step, bitrate: bitrate)
        XCTAssertGreaterThan(decoded.count, 20)
        // True in-between frames (what a 60 FPS game would have shown).
        let truth: [[Float]] = (0..<(decoded.count - 1)).map { k in
            Self.luma(VideoQualityBenchmarkTests.bgraBuffer(from: strip, offsetX: k * step + step / 2, refW: refW, refH: refH, outW: w, outH: h)!)
        }
        let range = 10..<(decoded.count - 1)   // skip encoder start-up
        func score(_ name: String, _ make: (Int) -> [Float]?, time: Double? = nil) {
            var p = 0.0, s = 0.0, n = 0.0
            for k in range {
                guard let y = make(k), y.count == w * h else { continue }
                p += VideoQualityBenchmarkTests.psnr(y, truth[k]); s += VideoQualityBenchmarkTests.ssim(y, truth[k], width: w, height: h); n += 1
            }
            guard n > 0 else { log("\(name): no output"); return }
            let t = time.map { String(format: " • %.2f ms par image générée (médiane)", $0) } ?? ""
            log(String(format: "%@: PSNR-Y %.2f dB • SSIM-Y %.4f%@", name, p / n, s / n, t))
        }

        let lumaDecoded = decoded.map(Self.luma)
        score("Image répétée (30 FPS simple)") { lumaDecoded[$0] }
        score("Fondu 50/50") { k in zip(lumaDecoded[k], lumaDecoded[k + 1]).map { ($0 + $1) / 2 } }

        for mode in [FrameGenerationMode.motionFlow, .appleLowLatency] where mode.isAvailableOnThisMac {
            let gen: FrameGenerator?
            switch mode {
            case .motionFlow: gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: 1)
            case .appleLowLatency:
                if #available(macOS 26.0, *) { gen = AppleLowLatencyFrameGenerator(width: w, height: h, count: 1) } else { gen = nil }
            case .off, .motionPredict: gen = nil
            }
            guard let gen else { log("\(mode.rawValue): indisponible"); continue }
            var outputs: [Int: [Float]] = [:]
            var times: [Double] = []
            for k in 0..<(decoded.count - 1) {
                let sem = DispatchSemaphore(value: 0)
                var result: [CVPixelBuffer]?
                let t0 = CACurrentMediaTime()
                gen.generate(previous: decoded[k], current: decoded[k + 1], count: 1) { r in result = r; sem.signal() }
                _ = sem.wait(timeout: .now() + 2)
                let dt = CACurrentMediaTime() - t0
                if k >= 5 { times.append(dt * 1000) }
                if let f = result?.first { outputs[k] = Self.luma(f) }
            }
            let median = times.sorted()[times.count / 2]
            score(mode.label, { outputs[$0] }, time: median)
        }
    }
}

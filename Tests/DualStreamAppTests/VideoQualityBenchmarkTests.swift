import XCTest
import Metal
import CoreVideo
import CoreMedia
import VideoToolbox
import ImageIO
import CoreText
import AppKit
@testable import DualStream

/// Offline video benchmark: GPU time of each processing chain at several output resolutions, and
/// fidelity (PSNR / SSIM on luma) of the upscaled picture against a real higher-resolution reference.
///
/// Off by default (takes ~1 min). Run with:
///   DS_BENCH=1 swift test --filter VideoQualityBenchmarkTests
/// Optional: DS_BENCH_OUT=/path/results.txt writes the lines to a file too.
///
/// Protocol: a photograph is rendered at 2560×1440 (the reference) as a slow horizontal pan of 90 frames,
/// downscaled to 1920×1080 (what the console sends), encoded in real-time HEVC by VideoToolbox at a fixed
/// bitrate, decoded to NV12 exactly like the app, then run through the Metal pipeline to 2560×1440 and
/// compared with the reference.
final class VideoQualityBenchmarkTests: XCTestCase {
    private var lines: [String] = []

    private func log(_ s: String) {
        print("BENCH " + s)
        lines.append(s)
    }

    override func tearDown() {
        if let out = ProcessInfo.processInfo.environment["DS_BENCH_OUT"], !lines.isEmpty {
            try? (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
        super.tearDown()
    }

    // MARK: Chains (the only part that depends on the pipeline API)

    struct Chain {
        let name: String
        let upscaler: VideoUpscaler
        let artifacts: ArtifactReductionLevel
        let denoise: DenoiseLevel
        let sharpness: Float
    }

    static let chains: [Chain] = [
        Chain(name: "bicubique", upscaler: .off, artifacts: .off, denoise: .off, sharpness: 0),
        Chain(name: "bicubique+netteté", upscaler: .off, artifacts: .off, denoise: .off, sharpness: 0.5),
        Chain(name: "FSR1 (EASU+RCAS 0,5)", upscaler: .fsr1, artifacts: .off, denoise: .off, sharpness: 0.5),
        Chain(name: "FSR1 + artefacts faible", upscaler: .fsr1, artifacts: .low, denoise: .off, sharpness: 0.5),
        Chain(name: "FSR1 + artefacts + débruitage faible", upscaler: .fsr1, artifacts: .low, denoise: .low, sharpness: 0.5),
        Chain(name: "MetalFX", upscaler: .metalFXSpatial, artifacts: .off, denoise: .off, sharpness: 0),
        Chain(name: "MetalFX + netteté 0,3", upscaler: .metalFXSpatial, artifacts: .off, denoise: .off, sharpness: 0.3),
        Chain(name: "MetalFX + artefacts faible", upscaler: .metalFXSpatial, artifacts: .low, denoise: .off, sharpness: 0.3),
    ]

    /// Encodes one presented frame exactly as `MetalVideoPresenter.render` does.
    private func encode(_ chain: Chain, pb: CVPixelBuffer, pipeline: MetalImagePipeline, work: MTLTexture,
                        target: MTLTexture, cb: MTLCommandBuffer) -> [AnyObject]? {
        var s = FrameEnhancementSettings(upscaler: chain.upscaler, sharpness: chain.sharpness)
        s.artifactReduction = chain.artifacts
        s.denoise = chain.denoise
        let vp = MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1)
        return pipeline.encodeFrame(pb, working: work, settings: s, viewport: vp, drawable: target, isSource: true, commandBuffer: cb)
    }

    // MARK: Test

    func testBenchmarkChains() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] != nil else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        guard let pipeline = MetalImagePipeline() else { throw XCTSkip("Metal unavailable") }
        let device = pipeline.device
        log("GPU \(device.name) • MetalFX spatial \(pipeline.supportsMetalFXSpatial ? "oui" : "non")")

        let refW = 2560, refH = 1440, srcW = 1920, srcH = 1080, frames = 90
        let reference = try XCTUnwrap(Self.loadReferenceStrip(width: refW + frames * 6, height: refH))

        for mbps in (ProcessInfo.processInfo.environment["DS_BENCH_TIMING_ONLY"] != nil ? [] : [5, 16, 50]) {
            let decoded = try Self.encodeDecodeSequence(strip: reference, refW: refW, refH: refH, srcW: srcW, srcH: srcH,
                                                        frames: frames, step: 6, bitrate: mbps * 1_000_000)
            XCTAssertGreaterThan(decoded.count, frames - 5)
            log("— Fidélité 1080p → 2560×1440, HEVC \(mbps) Mbps (\(decoded.count) images, référence 2560×1440 réelle) —")
            let work = try XCTUnwrap(pipeline.makeTexture(width: srcW, height: srcH))
            let target = try XCTUnwrap(Self.readbackTexture(device: device, width: refW, height: refH))
            for chain in Self.chains {
                if chain.upscaler == .metalFXSpatial && !pipeline.supportsMetalFXSpatial { continue }
                pipeline.resetTemporalHistory()
                var psnr = 0.0, ssim = 0.0, n = 0
                for (i, pb) in decoded.enumerated() where i >= 10 && i % 5 == 0 {
                    let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
                    let keep = encode(chain, pb: pb, pipeline: pipeline, work: work, target: target, cb: cb)
                    XCTAssertNotNil(keep)
                    cb.commit()
                    cb.waitUntilCompleted()
                    let out = Self.lumaOf(texture: target)
                    let ref = Self.lumaOfStrip(reference, offsetX: i * 6, width: refW, height: refH)
                    psnr += Self.psnr(out, ref)
                    ssim += Self.ssim(out, ref, width: refW, height: refH)
                    n += 1
                }
                log(String(format: "%@ : PSNR-Y %.2f dB • SSIM-Y %.4f", chain.name, psnr / Double(n), ssim / Double(n)))
            }
        }

        // GPU time per output resolution (16:9 picture area of each preset).
        let decoded = try Self.encodeDecodeSequence(strip: reference, refW: refW, refH: refH, srcW: srcW, srcH: srcH,
                                                    frames: 12, step: 6, bitrate: 20_000_000)
        let work = try XCTUnwrap(pipeline.makeTexture(width: srcW, height: srcH))
        let outputs: [(String, Int, Int)] = [("1280×720", 1280, 720), ("1920×1080", 1920, 1080), ("2560×1440 / 2560×1600", 2560, 1440),
                                             ("2880×1800 (image 2880×1620)", 2880, 1620), ("3200×1800", 3200, 1800), ("3840×2160", 3840, 2160)]
        log("— Temps GPU médian par image (source 1080p, cible bgr10a2 ; 6 tours entrelacés × 25 images par chaîne) —")
        for (label, w, h) in outputs {
            guard let target = pipeline.makeTexture(width: w, height: h, format: .bgr10a2Unorm, usage: [.renderTarget, .shaderRead]) else { continue }
            let chains = Self.chains.filter { $0.upscaler != .metalFXSpatial || pipeline.supportsMetalFXSpatial }
            var times = [[Double]](repeating: [], count: chains.count)
            // Warm-up, then interleave the chains so GPU clock changes (DVFS) affect them all alike.
            for i in 0..<40 {
                let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
                _ = encode(chains[i % chains.count], pb: decoded[i % decoded.count], pipeline: pipeline, work: work, target: target, cb: cb)
                cb.commit(); cb.waitUntilCompleted()
            }
            for _ in 0..<6 {
                for (ci, chain) in chains.enumerated() {
                    for i in 0..<25 {
                        let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
                        _ = encode(chain, pb: decoded[i % decoded.count], pipeline: pipeline, work: work, target: target, cb: cb)
                        cb.commit(); cb.waitUntilCompleted()
                        times[ci].append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
                    }
                }
            }
            let parts = chains.enumerated().map { ci, chain -> String in
                let t = times[ci].sorted()
                return String(format: "%@ %.2f ms", chain.name, t[t.count / 2])
            }
            log("\(label) : " + parts.joined(separator: " • "))
            pipeline.releaseIntermediateTextures()
        }

        // Same run, interleaved: conversion + artifact reduction (+ denoise) fused in one kernel vs two passes.
        log("— Conversion + filtre à 1920×1080 : noyau fusionné contre deux passes (même passage, entrelacé) —")
        let out = try XCTUnwrap(pipeline.makeTexture(width: srcW, height: srcH))
        let mid = try XCTUnwrap(pipeline.makeTexture(width: srcW, height: srcH))
        for (a, d) in [(ArtifactReductionLevel.low, DenoiseLevel.off), (.low, .low)] {
            var fusedT: [Double] = [], sepT: [Double] = []
            for i in 0..<400 {
                let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
                if i % 2 == 0 {
                    _ = pipeline.encodeConversion(decoded[i % decoded.count], into: out, artifacts: a, denoise: d, commandBuffer: cb)
                } else {
                    _ = pipeline.encodeConversion(decoded[i % decoded.count], into: mid, commandBuffer: cb)
                    pipeline.encodeSeparateFilter(mid, into: out, artifacts: a, denoise: d, commandBuffer: cb)
                }
                cb.commit(); cb.waitUntilCompleted()
                if i >= 40 { (i % 2 == 0 ? { fusedT.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } : { sepT.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) })() }
            }
            fusedT.sort(); sepT.sort()
            log(String(format: "artefacts %@, débruitage %@ : fusionné %.3f ms • deux passes %.3f ms", a.rawValue, d.rawValue,
                       fusedT[fusedT.count / 2], sepT[sepT.count / 2]))
        }
    }

    // MARK: Reference and encoding

    /// A real photograph (macOS wallpaper) scaled to `height`, `width` wide (a strip to pan over), as luma-ready BGRA bytes.
    static func loadReferenceStrip(width: Int, height: Int) -> (data: [UInt8], width: Int, height: Int)? {
        let candidates = ["/System/Library/Desktop Pictures/Sonoma.heic", "/System/Library/Desktop Pictures/Mac Blue.heic"]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }),
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            ctx.interpolationQuality = .high
            // Crop the centre of the photo to the strip's aspect ratio.
            let iw = Double(img.width), ih = Double(img.height)
            let aspect = Double(width) / Double(height)
            let cw = min(iw, ih * aspect), ch = cw / aspect
            guard let crop = img.cropping(to: CGRect(x: (iw - cw) / 2, y: (ih - ch) / 2, width: cw, height: ch)) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            // Game-like detail the photo lacks (it is mostly smooth gradients, which HEVC encodes almost
            // perfectly): HUD text and thin lines in the upper third, a fine deterministic texture (foliage /
            // gravel-like value noise, 4 octaves) blended over the lower half.
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
            for i in 0..<14 {
                let size = CGFloat(14 + (i % 5) * 7)
                let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
                let text = NSAttributedString(string: "HP 1234/5678  AMMO 30|120  QUEST: Reach the northern gate \(i)",
                                              attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                                           NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true])
                ctx.textPosition = CGPoint(x: 40 + CGFloat(i * 173 % 900), y: CGFloat(height) - 60 - CGFloat(i) * 34)
                CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
            }
            ctx.setStrokeColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            for i in 0..<40 {
                ctx.setLineWidth(i % 3 == 0 ? 1 : 2)
                ctx.move(to: CGPoint(x: CGFloat(i * 97 % width), y: CGFloat(height) * 0.55))
                ctx.addLine(to: CGPoint(x: CGFloat((i * 97 + 300) % width), y: CGFloat(height) * 0.7))
                ctx.strokePath()
            }
            return true
        }
        guard ok else { return nil }
        func hash(_ x: Int, _ y: Int, _ o: Int) -> Double {
            var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ o &* 2147483647)
            h = (h ^ (h >> 13)) &* 1274126177
            return Double(h ^ (h >> 16)) / Double(UInt32.max)
        }
        func noise(_ x: Double, _ y: Double, _ o: Int) -> Double {
            let xi = Int(floor(x)), yi = Int(floor(y))
            let fx = x - floor(x), fy = y - floor(y)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            let a = hash(xi, yi, o), b = hash(xi + 1, yi, o), c = hash(xi, yi + 1, o), d = hash(xi + 1, yi + 1, o)
            return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy
        }
        for y in (height / 2)..<height {
            for x in 0..<width {
                var n = 0.0, amp = 0.5, freq = 1.0 / 6.0
                for o in 0..<4 { n += amp * noise(Double(x) * freq, Double(y) * freq, o); amp *= 0.5; freq *= 2 }
                let p = (y * width + x) * 4
                for ch in 0..<3 {
                    let v = Double(data[p + ch]) * 0.55 + n * 255 * 0.45 * (ch == 1 ? 1.0 : 0.8)
                    data[p + ch] = UInt8(max(0, min(255, v.rounded())))
                }
            }
        }
        return (data, width, height)
    }

    static func bgraBuffer(from strip: (data: [UInt8], width: Int, height: Int), offsetX: Int, refW: Int, refH: Int, outW: Int, outH: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(nil, outW, outH, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let ok: Bool = strip.data.withUnsafeBytes { raw in
            guard let provider = CGDataProvider(data: Data(raw) as CFData),
                  let full = CGImage(width: strip.width, height: strip.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: strip.width * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
                  let crop = full.cropping(to: CGRect(x: offsetX, y: 0, width: refW, height: refH)),
                  let ctx = CGContext(data: base, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            return true
        }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return ok ? pb : nil
    }

    /// Real-time HEVC encode at a fixed bitrate, then hardware decode to NV12 (as the app receives frames).
    static func encodeDecodeSequence(strip: (data: [UInt8], width: Int, height: Int), refW: Int, refH: Int, srcW: Int, srcH: Int,
                                     frames: Int, step: Int, bitrate: Int, offsets: [Int]? = nil) throws -> [CVPixelBuffer] {
        try encodeDecode(frames: frames, srcW: srcW, srcH: srcH, bitrate: bitrate) { i in
            bgraBuffer(from: strip, offsetX: offsets?[i] ?? i * step, refW: refW, refH: refH, outW: srcW, outH: srcH)
        }
    }

    /// Same, for any pictures: `picture` gives the frame to encode at each index.
    static func encodeDecode(frames: Int, srcW: Int, srcH: Int, bitrate: Int, picture: (Int) -> CVPixelBuffer?) throws -> [CVPixelBuffer] {
        var session: VTCompressionSession?
        var samples: [CMSampleBuffer] = []
        let lock = NSLock()
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(srcW), height: Int32(srcH), codecType: kCMVideoCodecType_HEVC,
                                                encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
        guard status == noErr, let session else { throw XCTSkip("HEVC encoder unavailable (\(status))") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 600 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        for i in 0..<frames {
            guard let pb = picture(i) else { continue }
            VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                                            duration: CMTime(value: 1, timescale: 60), frameProperties: nil, infoFlagsOut: nil) { st, _, sb in
                if st == noErr, let sb { lock.lock(); samples.append(sb); lock.unlock() }
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        guard let format = samples.first.flatMap({ CMSampleBufferGetFormatDescription($0) }) else { throw XCTSkip("no encoded frame") }

        var decoder: VTDecompressionSession?
        let outAttrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                           imageBufferAttributes: outAttrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &decoder) == noErr, let decoder else { throw XCTSkip("decoder unavailable") }
        var out: [CVPixelBuffer] = []
        for sb in samples {
            VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { st, _, image, _, _ in
                if st == noErr, let image { lock.lock(); out.append(image); lock.unlock() }
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        VTDecompressionSessionInvalidate(decoder)
        return out
    }

    // MARK: Measurement

    static func readbackTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }

    /// BT.709 luma (0–255 scale) of a bgr10a2 texture.
    static func lumaOf(texture: MTLTexture) -> [Float] {
        let w = texture.width, h = texture.height
        var raw = [UInt32](repeating: 0, count: w * h)
        raw.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
        return raw.map { v in
            let b = Float(v & 0x3FF), g = Float((v >> 10) & 0x3FF), r = Float((v >> 20) & 0x3FF)
            return (0.2126 * r + 0.7152 * g + 0.0722 * b) * (255.0 / 1023.0)
        }
    }

    static func lumaOfStrip(_ strip: (data: [UInt8], width: Int, height: Int), offsetX: Int, width: Int, height: Int) -> [Float] {
        var y = [Float](repeating: 0, count: width * height)
        for row in 0..<height {
            // CGContext rows are bottom-up in memory order? No: CGBitmapContext memory row 0 is the top row.
            let base = (row * strip.width + offsetX) * 4
            for x in 0..<width {
                let p = base + x * 4
                let b = Float(strip.data[p]), g = Float(strip.data[p + 1]), r = Float(strip.data[p + 2])
                y[row * width + x] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
        }
        return y
    }

    static func psnr(_ a: [Float], _ b: [Float]) -> Double {
        var se = 0.0
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            for i in 0..<pa.count { let d = Double(pa[i] - pb[i]); se += d * d }
        } }
        let mse = se / Double(a.count)
        return mse <= 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    /// Mean SSIM over 8×8 windows (stride 8), luma.
    static func ssim(_ a: [Float], _ b: [Float], width: Int, height: Int) -> Double {
        let c1 = pow(0.01 * 255.0, 2), c2 = pow(0.03 * 255.0, 2)
        var total = 0.0, n = 0
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            var y = 0
            while y + 8 <= height {
                var x = 0
                while x + 8 <= width {
                    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                    for j in 0..<8 {
                        let row = (y + j) * width + x
                        for i in 0..<8 {
                            let va = Double(pa[row + i]), vb = Double(pb[row + i])
                            sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb
                        }
                    }
                    let ma = sa / 64, mb = sb / 64
                    let va = (saa - 64 * ma * ma) / 63, vb = (sbb - 64 * mb * mb) / 63, cov = (sab - 64 * ma * mb) / 63
                    total += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
                    n += 1
                    x += 8
                }
                y += 8
            }
        } }
        return total / Double(max(n, 1))
    }
}

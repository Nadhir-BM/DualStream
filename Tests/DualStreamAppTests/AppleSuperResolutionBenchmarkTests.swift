import XCTest
import Metal
import CoreVideo
import CoreMedia
import VideoToolbox
import SceneKit
import AppKit
@testable import DualStream

/// Apple's low-latency super resolution (macOS 26, 720p at most) against FSR 1, on a 720p stream:
/// what a standard PS4 sends. Off by default:
///   DS_BENCH_SR=/folder/for/pictures swift test -c release -Xswiftc -enable-testing --filter AppleSuperResolutionBenchmarkTests
///
/// Two contents: the photo + text + fine texture of `VideoQualityBenchmarkTests`, and a rendered 3D scene with a
/// moving camera (edges, foliage, parallax, HUD). Reference frames are 2560×1440; the 1280×720 stream is made from
/// them, encoded in real-time H.264 at PS4 bitrates and decoded to NV12 like in the app.
final class AppleSuperResolutionBenchmarkTests: XCTestCase {
    private static let refW = 2560, refH = 1440, srcW = 1280, srcH = 720

    @available(macOS 26.0, *)
    private final class AppleScaler {
        let processor = VTFrameProcessor()
        let configuration: VTLowLatencySuperResolutionScalerConfiguration
        var pool: CVPixelBufferPool?
        let formats: Set<OSType>

        init?(width: Int, height: Int, factor: Float) {
            guard VTLowLatencySuperResolutionScalerConfiguration.isSupported,
                  VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height).contains(factor) else { return nil }
            configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: factor)
            formats = Set(configuration.supportedPixelFormats)
            do { try processor.startSession(configuration: configuration) } catch { return nil }
            CVPixelBufferPoolCreate(nil, nil, configuration.destinationPixelBufferAttributes as CFDictionary, &pool)
        }

        func upscale(_ source: CVPixelBuffer, index: Int) -> (CVPixelBuffer, Double)? {
            guard formats.contains(CVPixelBufferGetPixelFormatType(source)), let pool else { return nil }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            let time = CMTime(value: CMTimeValue(index), timescale: 60)
            guard let out, let a = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
                  let b = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time) else { return nil }
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var ok = false
            let start = CFAbsoluteTimeGetCurrent()
            processor.process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: a, destinationFrame: b)) { _, error in
                ok = error == nil
                done.signal()
            }
            done.wait()
            CVBufferPropagateAttachments(source, out)
            return ok ? (out, (CFAbsoluteTimeGetCurrent() - start) * 1000) : nil
        }
    }

    func testAppleSuperResolutionAgainstFSR1() throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_BENCH_SR"] else { throw XCTSkip("set DS_BENCH_SR to run") }
        guard #available(macOS 26.0, *) else { throw XCTSkip("macOS 26 needed") }
        let pipeline = try XCTUnwrap(MetalImagePipeline())
        let count = 60
        let contents: [(String, [CGImage])] = [("photo+texte", try Self.photoFrames(count)), ("scene3D", try Self.sceneFrames(count))]
        let chains: [(name: String, apple: Bool, upscaler: VideoUpscaler, artifacts: ArtifactReductionLevel, sharpness: Float)] = [
            ("bicubique", false, .off, .off, 0),
            ("FSR1 0,5", false, .fsr1, .off, 0.5),
            ("FSR1 0,5 + artefacts (Haute qualité)", false, .fsr1, .low, 0.5),
            ("MetalFX", false, .metalFXSpatial, .off, 0),
            ("IA Apple", true, .off, .off, 0),
            ("IA Apple + netteté 0,3", true, .off, .off, 0.3),
            ("IA Apple + FSR1 0,5 ensuite", true, .fsr1, .off, 0.5),
        ]
        for (content, frames) in contents {
            for mbps in [5, 10, 15] {
                let decoded = try Self.encodeDecode(frames, bitrate: mbps * 1_000_000)
                XCTAssertEqual(decoded.count, count)
                let scaler = try XCTUnwrap(AppleScaler(width: Self.srcW, height: Self.srcH, factor: 1.5))
                var upscaled: [CVPixelBuffer] = [], times: [Double] = []
                for (i, pb) in decoded.enumerated() {
                    let (o, ms) = try XCTUnwrap(scaler.upscale(pb, index: i))
                    upscaled.append(o)
                    times.append(ms)
                }
                times.sort()
                for (w, h) in [(1920, 1080), (2560, 1440)] {
                    print("SR — \(content), H.264 \(mbps) Mbps, 720p → \(w)×\(h) (IA : médiane \(String(format: "%.2f", times[times.count / 2])) ms)")
                    let target = try XCTUnwrap(VideoQualityBenchmarkTests.readbackTexture(device: pipeline.device, width: w, height: h))
                    let work720 = try XCTUnwrap(pipeline.makeTexture(width: Self.srcW, height: Self.srcH))
                    let work1080 = try XCTUnwrap(pipeline.makeTexture(width: 1920, height: 1080))
                    for chain in chains {
                        if chain.apple && chain.upscaler == .fsr1 && h == 1080 { continue }
                        var psnr = 0.0, ssim = 0.0, flicker = 0.0, n = 0, pairs = 0
                        var previousError: [Float]?
                        for i in 10..<count where i % 5 < 2 {
                            var s = FrameEnhancementSettings(upscaler: chain.upscaler, sharpness: chain.sharpness)
                            s.artifactReduction = chain.artifacts
                            let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
                            let keep = pipeline.encodeFrame(chain.apple ? upscaled[i] : decoded[i], working: chain.apple ? work1080 : work720, settings: s,
                                                            viewport: MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1),
                                                            drawable: target, isSource: true, commandBuffer: cb)
                            XCTAssertNotNil(keep)
                            cb.commit(); cb.waitUntilCompleted()
                            let out = VideoQualityBenchmarkTests.lumaOf(texture: target)
                            let ref = Self.luma(frames[i], w, h)
                            psnr += VideoQualityBenchmarkTests.psnr(out, ref)
                            ssim += VideoQualityBenchmarkTests.ssim(out, ref, width: w, height: h)
                            n += 1
                            // Flicker: how much the error changes between two consecutive frames.
                            let error = zip(out, ref).map { $0 - $1 }
                            if i % 5 == 1, let p = previousError {
                                flicker += (zip(error, p).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) } / Double(error.count)).squareRoot()
                                pairs += 1
                            }
                            previousError = error
                            if i == 30, mbps != 5 { try Self.save(target, "\(folder)/\(content)-\(mbps)-\(h)-\(chain.name).png") }
                        }
                        print(String(format: "SR   %@ : PSNR %.2f dB • SSIM %.4f • variation %.2f", chain.name, psnr / Double(n), ssim / Double(n), flicker / Double(max(1, pairs))))
                    }
                    if mbps == 10 { try Self.save(frames[30], w, h, "\(folder)/\(content)-ref-\(h).png") }
                }
            }
        }
    }

    // MARK: Content

    private static func context(_ w: Int, _ h: Int, _ data: UnsafeMutableRawPointer? = nil, _ row: Int = 0) -> CGContext? {
        let c = CGContext(data: data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: row, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        c?.interpolationQuality = .high
        return c
    }

    private static func photoFrames(_ count: Int) throws -> [CGImage] {
        let step = 5
        let strip = try XCTUnwrap(VideoQualityBenchmarkTests.loadReferenceStrip(width: refW + count * step, height: refH))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(strip.data) as CFData))
        let full = try XCTUnwrap(CGImage(width: strip.width, height: strip.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: strip.width * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        return try (0..<count).map { try XCTUnwrap(full.cropping(to: CGRect(x: $0 * step, y: 0, width: refW, height: refH))) }
    }

    /// A small game-like world, the same at every run.
    private static func sceneFrames(_ count: Int) throws -> [CGImage] {
        var seed: UInt64 = 42
        func r(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return a + (b - a) * CGFloat(seed >> 40) / CGFloat(1 << 24)
        }
        func texture(_ size: Int, _ draw: (CGContext) -> Void) -> CGImage {
            let c = context(size, size)!
            draw(c)
            return c.makeImage()!
        }
        let ground = texture(1024) { c in
            c.setFillColor(CGColor(red: 0.25, green: 0.33, blue: 0.15, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
            for _ in 0..<40_000 {
                c.setStrokeColor(CGColor(red: r(0.15, 0.5), green: r(0.25, 0.6), blue: r(0.08, 0.25), alpha: 0.8))
                let x = r(0, 1024), y = r(0, 1024)
                c.move(to: CGPoint(x: x, y: y)); c.addLine(to: CGPoint(x: x + r(-4, 4), y: y + r(3, 12))); c.strokePath()
            }
        }
        let brick = texture(512) { c in
            c.setFillColor(CGColor(red: 0.75, green: 0.72, blue: 0.68, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            for row in 0..<32 { for col in -1..<16 {
                let v = r(0.4, 0.7)
                c.setFillColor(CGColor(red: v, green: v * 0.5, blue: v * 0.38, alpha: 1))
                c.fill(CGRect(x: col * 32 + (row % 2) * 16 + 1, y: row * 16 + 1, width: 30, height: 14))
            } }
        }
        let scene = SCNScene()
        scene.background.contents = NSColor(red: 0.55, green: 0.72, blue: 0.9, alpha: 1)
        func material(_ contents: Any, _ tiles: CGFloat = 1) -> SCNMaterial {
            let m = SCNMaterial()
            m.diffuse.contents = contents
            m.diffuse.wrapS = .repeat; m.diffuse.wrapT = .repeat
            m.diffuse.contentsTransform = SCNMatrix4MakeScale(tiles, tiles, 1)
            m.diffuse.mipFilter = .linear; m.diffuse.maxAnisotropy = 16
            return m
        }
        let floor = SCNPlane(width: 200, height: 200)
        floor.materials = [material(ground, 50)]
        let floorNode = SCNNode(geometry: floor)
        floorNode.eulerAngles.x = -.pi / 2
        scene.rootNode.addChildNode(floorNode)
        for i in 0..<260 {
            let node: SCNNode
            if i % 6 == 0 {
                let h = r(3, 9), box = SCNBox(width: r(3, 5), height: h, length: r(3, 5), chamferRadius: 0)
                box.materials = [material(brick, 2)]
                node = SCNNode(geometry: box)
                node.position.y = h / 2
            } else {
                node = SCNNode()
                for _ in 0..<60 {
                    let leaf = SCNPyramid(width: r(0.1, 0.35), height: r(0.3, 0.9), length: 0.04)
                    leaf.materials = [material(NSColor(red: r(0.1, 0.35), green: r(0.3, 0.6), blue: r(0.05, 0.2), alpha: 1))]
                    let l = SCNNode(geometry: leaf)
                    l.position = SCNVector3(r(-0.9, 0.9), r(0.8, 3), r(-0.9, 0.9))
                    l.eulerAngles = SCNVector3(r(-1, 1), r(0, 6), r(-1, 1))
                    node.addChildNode(l)
                }
                let trunk = SCNCylinder(radius: 0.09, height: 2)
                trunk.materials = [material(NSColor(red: 0.3, green: 0.2, blue: 0.12, alpha: 1))]
                let t = SCNNode(geometry: trunk); t.position.y = 1
                node.addChildNode(t)
            }
            var x = r(-45, 45)
            if abs(x) < 4 { x += x < 0 ? -5 : 5 }
            node.position.x = x
            node.position.z = r(-85, 5)
            scene.rootNode.addChildNode(node)
        }
        let sun = SCNNode(); sun.light = SCNLight(); sun.light!.type = .directional; sun.light!.intensity = 1100
        sun.eulerAngles = SCNVector3(-0.8, 0.6, 0)
        let ambient = SCNNode(); ambient.light = SCNLight(); ambient.light!.type = .ambient; ambient.light!.intensity = 450
        let camera = SCNNode(); camera.camera = SCNCamera(); camera.camera!.fieldOfView = 60; camera.camera!.zFar = 300
        [sun, ambient, camera].forEach(scene.rootNode.addChildNode)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        return try (0..<count).map { i in
            let t = CGFloat(i) / 60
            camera.position = SCNVector3(0.4 * sin(t * 3), 1.8 + 0.05 * sin(t * 12), 12 - 5 * t)
            camera.eulerAngles = SCNVector3(-0.03, 0.35 * t - 0.15, 0)
            let image = renderer.snapshot(atTime: Double(i) / 60, with: CGSize(width: refW, height: refH), antialiasingMode: .multisampling4X)
            let c = try XCTUnwrap(context(refW, refH))
            c.draw(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)), in: CGRect(x: 0, y: 0, width: refW, height: refH))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            for (k, text) in ["Santé 84/100", "Munitions 24 | 180", "Objectif : rejoindre le pont nord (340 m)", "FPS 60"].enumerated() {
                (text as NSString).draw(at: NSPoint(x: 60, y: 60 + k * 52), withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(40 - k * 6), weight: .medium), .foregroundColor: NSColor.white])
            }
            NSGraphicsContext.restoreGraphicsState()
            return try XCTUnwrap(c.makeImage())
        }
    }

    private static func encodeDecode(_ frames: [CGImage], bitrate: Int) throws -> [CVPixelBuffer] {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(srcW), height: Int32(srcH), codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                         compressionSessionOut: &session) == noErr, let session else { throw XCTSkip("H.264 encoder unavailable") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 600 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        nonisolated(unsafe) var samples: [CMSampleBuffer] = []
        let lock = NSLock()
        for (i, image) in frames.enumerated() {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, srcW, srcH, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            let buffer = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            context(srcW, srcH, CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer))?.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            // One frame at a time: the real-time encoder drops frames when it is flooded.
            VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                                            duration: CMTime(value: 1, timescale: 60), frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
                if status == noErr, let sample { lock.withLock { samples.append(sample) } }
            }
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60))
        }
        VTCompressionSessionInvalidate(session)
        let bytes = samples.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1) }
        print(String(format: "SR débit réel %.1f Mbps", Double(bytes) * 8 * 60 / Double(max(1, samples.count)) / 1e6))
        let format = try XCTUnwrap(samples.first.flatMap { CMSampleBufferGetFormatDescription($0) })
        var decoder: VTDecompressionSession?
        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                                     outputCallback: nil, decompressionSessionOut: &decoder)
        let d = try XCTUnwrap(decoder)
        nonisolated(unsafe) var out: [CVPixelBuffer] = []
        for sample in samples {
            VTDecompressionSessionDecodeFrame(d, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, let image { out.append(image) }
            }
        }
        VTDecompressionSessionInvalidate(d)
        return out
    }

    // MARK: Measurement

    private static func luma(_ image: CGImage, _ w: Int, _ h: Int) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { context(w, h, $0.baseAddress, w * 4)?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        return (0..<w * h).map { 0.2126 * Float(bytes[$0 * 4 + 2]) + 0.7152 * Float(bytes[$0 * 4 + 1]) + 0.0722 * Float(bytes[$0 * 4]) }
    }

    private static func write(_ image: CGImage?, _ path: String) throws {
        let data = NSBitmapImageRep(cgImage: try XCTUnwrap(image)).representation(using: .png, properties: [:])
        try XCTUnwrap(data).write(to: URL(fileURLWithPath: path))
    }

    private static func save(_ image: CGImage, _ w: Int, _ h: Int, _ path: String) throws {
        let c = context(w, h)
        c?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        try write(c?.makeImage(), path)
    }

    private static func save(_ t: MTLTexture, _ path: String) throws {
        let w = t.width, h = t.height
        var raw = [UInt32](repeating: 0, count: w * h)
        raw.withUnsafeMutableBytes { t.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
        var bytes = raw.map { v in 0xFF00_0000 | (((v >> 22) & 0xFF) << 16) | (((v >> 12) & 0xFF) << 8) | ((v >> 2) & 0xFF) }
        try bytes.withUnsafeMutableBytes { try write(context(w, h, $0.baseAddress, w * 4)?.makeImage(), path) }
    }
}

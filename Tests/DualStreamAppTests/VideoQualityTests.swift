import XCTest
import Metal
import CoreVideo
@testable import DualStream

/// Output resolution presets, per-Mac recommendation, settings migration and the overload governor.
final class VideoQualityAdvisorTests: XCTestCase {
    private let air13 = DisplayInfo(panelWidth: 2560, panelHeight: 1664, backingWidth: 2940, backingHeight: 1912, maxFPS: 60)
    private let mbp14 = DisplayInfo(panelWidth: 3024, panelHeight: 1964, backingWidth: 3024, backingHeight: 1964, maxFPS: 120)
    private let tv1080 = DisplayInfo(panelWidth: 1920, panelHeight: 1080)
    private let uhd = DisplayInfo(panelWidth: 3840, panelHeight: 2160)

    private func mac(_ product: String, _ chip: String, cores: Int, memory: Int = 16) -> MacVideoCapabilities {
        MacVideoCapabilities(chipName: chip, productName: product, gpuFamily: 9, gpuCores: cores, memoryGB: memory,
                             isProClass: chip.contains("Pro") || chip.contains("Max"), metalFXSpatial: true)
    }

    func testPresetsFollowScreenSizeAndShape() {
        XCTAssertEqual(VideoQualityAdvisor.availablePresets(displays: [air13]), [.p720, .p1080, .p1440, .w2560x1600])
        // 16:9 screen: no 16:10 outputs, nothing larger than the panel.
        XCTAssertEqual(VideoQualityAdvisor.availablePresets(displays: [tv1080]), [.p720, .p1080])
        XCTAssertEqual(VideoQualityAdvisor.availablePresets(displays: [uhd]), [.p720, .p1080, .p1440, .w3200x1800, .p2160])
        XCTAssertEqual(VideoQualityAdvisor.availablePresets(displays: [mbp14]), [.p720, .p1080, .p1440, .w2560x1600, .w2880x1800])
        // Built-in 16:10 screen plus a 4K monitor: both families.
        XCTAssertEqual(VideoQualityAdvisor.availablePresets(displays: [air13, uhd]).count, 7)
    }

    func testPictureSizeKeepsSixteenByNine() {
        XCTAssertEqual(OutputResolution.w2560x1600.pictureSize?.width, 2560)
        XCTAssertEqual(OutputResolution.w2560x1600.pictureSize?.height, 1440)
        XCTAssertEqual(OutputResolution.w2880x1800.pictureSize?.height, 1620)
        XCTAssertEqual(OutputResolution.w3200x1800.pictureSize?.height, 1800)
    }

    func testRecommendationStartingPoints() {
        let airM1 = VideoQualityAdvisor.recommendation(for: mac("MacBook Air (M1, 2020)", "Apple M1", cores: 7, memory: 8), display: air13)
        XCTAssertEqual(airM1.output, .p1080)
        XCTAssertEqual(airM1.profile, .balanced)
        let airM3 = VideoQualityAdvisor.recommendation(for: mac("MacBook Air (13-inch, M3, 2024)", "Apple M3", cores: 8), display: air13)
        XCTAssertEqual(airM3.output, .w2560x1600)
        XCTAssertEqual(airM3.profile, .highQuality)
        let pro = VideoQualityAdvisor.recommendation(for: mac("MacBook Pro (14-inch, Nov 2023)", "Apple M3 Pro", cores: 18), display: mbp14)
        XCTAssertEqual(pro.output, .native)
        let mini = VideoQualityAdvisor.recommendation(for: mac("Mac mini (2023)", "Apple M2", cores: 10), display: uhd)
        XCTAssertEqual(mini.output, .p1440)
        let unknown = VideoQualityAdvisor.recommendation(for: mac("", "Apple M9", cores: 0), display: uhd)
        XCTAssertEqual(unknown.output, .p1080)
    }

    func testMeasurementsAndMemoryLowerTheRecommendation() {
        let pro8GB = VideoQualityAdvisor.recommendation(for: mac("Mac mini (2024)", "Apple M4 Pro", cores: 16, memory: 8), display: uhd)
        XCTAssertEqual(pro8GB.output, .p1440)
        let measured = VideoQualityAdvisor.recommendation(for: mac("MacBook Air (13-inch, M3, 2024)", "Apple M3", cores: 8),
                                                          display: air13, measuredCeilingHeight: 1080)
        XCTAssertEqual(measured.output, .p1080)
        XCTAssertTrue(measured.reason.contains("1080"))
        // Performance steps one 16:9 preset down.
        // Step-downs compare 16:9 picture heights: 2560×1600 shows 1440 lines; native here is 2940×1654.
        XCTAssertEqual(VideoQualityAdvisor.stepDown(from: .w2560x1600, display: air13), .p1080)
        XCTAssertEqual(VideoQualityAdvisor.stepDown(from: .native, display: air13), .p1440)
    }

    func testUpscaleTargetFitsTheOutputBox() {
        var s = FrameEnhancementSettings(upscaler: .metalFXSpatial)
        s.outputWidth = 2560
        s.outputHeight = 1600
        // Full-screen 16:9 picture on a 2940×1912 backing store: 2940×1654 viewport.
        let t = s.upscaleTarget(source: (1920, 1080), viewport: (2940, 1654))
        XCTAssertEqual(t.0, 2560)
        XCTAssertEqual(t.1, 1440, accuracy: 1)
        // A small window is never rendered larger than shown.
        let small = s.upscaleTarget(source: (1920, 1080), viewport: (1280, 720))
        XCTAssertEqual(small.0, 1280)
        // Native (no box).
        s.outputWidth = 0; s.outputHeight = 0
        XCTAssertEqual(s.upscaleTarget(source: (1920, 1080), viewport: (2940, 1654)).0, 2940)
    }

    func testLegacySettingsMigrate() throws {
        func decode(_ json: String) throws -> SettingsStore.StoredPreferences {
            try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data(json.utf8))
        }
        let custom = try decode(#"{"outputResolution":"custom","customOutputHeight":1500,"videoQualityProfile":"minimumLatency"}"#)
        XCTAssertEqual(custom.outputResolution, .p1440)
        XCTAssertEqual(custom.videoQualityProfile, .performance)
        let native = try decode(#"{"outputResolution":"native","videoQualityProfile":"maximumQuality"}"#)
        XCTAssertEqual(native.outputResolution, .native)
        XCTAssertEqual(native.videoQualityProfile, .maximumQuality)
        let auto = try decode(#"{"videoQualityProfile":"automatic"}"#)
        XCTAssertNotEqual(auto.videoQualityProfile, .custom)
        // Round trip of the new values.
        var p = SettingsStore.StoredPreferences()
        p.outputResolution = .w2880x1800
        p.denoise = .medium
        p.rememberOutputCeiling(1440)
        let back = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.outputResolution, .w2880x1800)
        XCTAssertEqual(back.denoise, .medium)
        XCTAssertEqual(back.measuredOutputCeiling, 1440)
    }

    /// The limit used to stay for ever, holding a Mac able to do 1440p at 1080p.
    func testMeasuredLimitIsTriedAgainLaterAndLater() {
        var p = SettingsStore.StoredPreferences()
        let day = 86_400.0
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(p.liftExpiredOutputCeiling(now: now), "no limit")
        for days in [1.0, 2, 4, 8, 16, 30, 30] {
            p.rememberOutputCeiling(1440, now: now)
            p.rememberOutputCeiling(1080, now: now)
            XCTAssertFalse(p.liftExpiredOutputCeiling(now: now.addingTimeInterval(days * day - 60)))
            XCTAssertEqual(p.measuredOutputCeiling, 1080)
            now += days * day + 60
            XCTAssertTrue(p.liftExpiredOutputCeiling(now: now), "after \(days) days")
            XCTAssertEqual(p.measuredOutputCeiling, 0)
        }
        // Clock set back: not stuck.
        p.rememberOutputCeiling(1080, now: now)
        XCTAssertTrue(p.liftExpiredOutputCeiling(now: now.addingTimeInterval(-365 * day)))
        p.rememberOutputCeiling(1080, now: now)
        p.forgetOutputCeiling()
        p.rememberOutputCeiling(1080, now: now)
        XCTAssertEqual(p.outputCeilingRetryDate, now.addingTimeInterval(day), "forgotten by hand: starts again from one day")
    }

    func testLimitOfOlderVersionsIsForgottenOnce() throws {
        let old = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data(#"{"measuredOutputCeiling":1080}"#.utf8))
        XCTAssertEqual(old.measuredOutputCeiling, 0)
    }

    func testProfilesReallyChangeTheChain() {
        var p = SettingsStore.StoredPreferences()
        var seen: [Int] = []
        for profile in [VideoQualityProfile.performance, .balanced, .highQuality] {
            p.videoQualityProfile = profile
            let s = p.frameEnhancement
            seen.append(MetalImagePipeline.passCount(s, upscaling: true))
            switch profile {
            case .performance:
                XCTAssertEqual(s.upscaler, .off)
                XCTAssertEqual(s.artifactReduction, .off)
            case .balanced:
                XCTAssertEqual(s.upscaler, .fsr1)
                XCTAssertEqual(s.artifactReduction, .off)
            default:
                // High quality: sharper than Balanced, without the artifact reduction (cost without measured gain).
                XCTAssertEqual(s.upscaler, .fsr1)
                XCTAssertEqual(s.artifactReduction, .off)
                XCTAssertGreaterThan(s.sharpness, 0.4)
            }
        }
        XCTAssertEqual(seen, [2, 3, 3])
        p.videoQualityProfile = .highQuality
        XCTAssertEqual(p.frameEnhancement.denoise, .off)
        XCTAssertFalse(p.resolvedQuality.highBitrate)
        p.videoQualityProfile = .maximumQuality
        XCTAssertTrue(p.resolvedQuality.highBitrate)
        XCTAssertEqual(p.frameEnhancement.artifactReduction, .low)
    }

    func testGovernorStepsDownOnlyOnSustainedOverload() {
        var g = OutputResolutionGovernor()
        var dropped = 0
        // Heavy GPU but no dropped frame: no change (DVFS can inflate GPU time at low load).
        for _ in 0..<20 { XCTAssertFalse(g.update(processedGPUMs: 15, refreshPeriodMs: 16.7, droppedFrames: 0, interval: 0.5)) }
        // Heavy and dropping frames for 3 s: one step down.
        var fired = 0
        for _ in 0..<7 {
            dropped += 4
            if g.update(processedGPUMs: 15, refreshPeriodMs: 16.7, droppedFrames: dropped, interval: 0.5) { fired += 1 }
        }
        XCTAssertEqual(fired, 1)
        // The few pictures the jitter buffer always drops (2 a second in a real session): never.
        g.reset()
        for i in 0..<120 {
            dropped += i % 2 == 0 ? 2 : 0
            XCTAssertFalse(g.update(processedGPUMs: 15, refreshPeriodMs: 16.7, droppedFrames: dropped, interval: 0.5))
        }
        // Short bursts apart from each other do not add up to 3 s in a row.
        g.reset()
        for i in 0..<120 {
            dropped += i % 6 < 4 ? 5 : 0
            XCTAssertFalse(g.update(processedGPUMs: 15, refreshPeriodMs: 16.7, droppedFrames: dropped, interval: 0.5))
        }
        // Light GPU with drops (network): never.
        g.reset()
        for _ in 0..<20 {
            dropped += 3
            XCTAssertFalse(g.update(processedGPUMs: 4, refreshPeriodMs: 16.7, droppedFrames: dropped, interval: 0.5))
        }
    }
}

/// The fused GPU passes give the same pictures as separate passes, and sharpening adds no halo.
final class FusedPassTests: XCTestCase {
    private func makeNV12(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for row in 0..<height {
            for col in 0..<width {
                let v = fill(col, row)
                y[row * ys + col] = v.0
                if row % 2 == 0 && col % 2 == 0 {
                    c[(row / 2) * cs + col] = v.1
                    c[(row / 2) * cs + col + 1] = v.2
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// A 10-bit working texture as RGBA floats.
    private func read(_ tex: MTLTexture, pipeline: MetalImagePipeline) -> [Float] {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: tex.pixelFormat, width: tex.width, height: tex.height, mipmapped: false)
        d.storageMode = .shared
        let out = pipeline.device.makeTexture(descriptor: d)!
        let cb = pipeline.queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: tex, to: out)
        blit.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        var v = [UInt32](repeating: 0, count: tex.width * tex.height)
        v.withUnsafeMutableBytes { out.getBytes($0.baseAddress!, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0) }
        return v.flatMap { p in [Float(p & 0x3FF) / 1023, Float((p >> 10) & 0x3FF) / 1023, Float((p >> 20) & 0x3FF) / 1023, 1] }
    }

    /// Conversion + filters in one tiled kernel == conversion, then the separate filter pass (tile edges included).
    func testFusedFilterMatchesSeparatePasses() throws {
        guard let pipeline = MetalImagePipeline() else { throw XCTSkip("Metal unavailable") }
        let w = 100, h = 70 // not a multiple of 16: partial tiles at the edges
        var rng = SystemRandomNumberGenerator()
        var noise = [UInt8](repeating: 0, count: w * h)
        for i in noise.indices { noise[i] = UInt8.random(in: 0...6, using: &rng) }
        let pb = try XCTUnwrap(makeNV12(width: w, height: h) { x, y in
            let base = x < 50 ? 60 : 180 // a strong edge with noisy flat sides (ringing territory)
            return (UInt8(base + Int(noise[y * w + x])), UInt8(128 + (x / 10)), UInt8(128 - (y / 10)))
        })
        let fused = try XCTUnwrap(pipeline.makeTexture(width: w, height: h))
        let plain = try XCTUnwrap(pipeline.makeTexture(width: w, height: h))
        let separate = try XCTUnwrap(pipeline.makeTexture(width: w, height: h))
        for (artifacts, denoise) in [(ArtifactReductionLevel.low, DenoiseLevel.off), (.high, .medium), (.off, .high)] {
            let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
            _ = pipeline.encodeConversion(pb, into: fused, artifacts: artifacts, denoise: denoise, commandBuffer: cb)
            _ = pipeline.encodeConversion(pb, into: plain, commandBuffer: cb)
            pipeline.encodeSeparateFilter(plain, into: separate, artifacts: artifacts, denoise: denoise, commandBuffer: cb)
            cb.commit(); cb.waitUntilCompleted()
            let a = read(fused, pipeline: pipeline), b = read(separate, pipeline: pipeline), raw = read(plain, pipeline: pipeline)
            var maxDiff: Float = 0, changed: Float = 0
            for i in a.indices where i % 4 != 3 {
                maxDiff = max(maxDiff, abs(a[i] - b[i]))
                changed = max(changed, abs(a[i] - raw[i]))
            }
            // Both store 10 bits per channel; the separate pass also starts from rounded values: two steps at most.
            XCTAssertLessThan(maxDiff, 2.1 / 1023, "\(artifacts) \(denoise)")
            XCTAssertGreaterThan(changed, 3e-3, "the filter must act on the noisy flat areas")
        }
    }

    /// RCAS in the draw pass: a soft edge gets steeper, but no pixel leaves the range of the original edge.
    func testDrawSharpeningAddsNoHalo() throws {
        guard let pipeline = MetalImagePipeline() else { throw XCTSkip("Metal unavailable") }
        let w = 64, h = 16
        let pb = try XCTUnwrap(makeNV12(width: w, height: h) { x, _ in
            let u = min(max(Double(x - 26) / 12, 0), 1)
            // Soft mid-tone edge (smoothstep over 12 px). Mid-tones: RCAS never sharpens what would clip.
            let t = u * u * (3 - 2 * u)
            return (UInt8(70 + t * 100), 128, 128)
        })
        let src = try XCTUnwrap(pipeline.makeTexture(width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: w, height: h, mipmapped: false)
        d.storageMode = .shared
        d.usage = [.renderTarget, .shaderRead]
        func draw(_ sharpness: Float) -> [Float] {
            let out = pipeline.device.makeTexture(descriptor: d)!
            let cb = pipeline.queue.makeCommandBuffer()!
            _ = pipeline.encodeConversion(pb, into: src, commandBuffer: cb)
            pipeline.encodeDraw(src, to: out, viewport: MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1),
                                sharpness: sharpness, commandBuffer: cb)
            cb.commit(); cb.waitUntilCompleted()
            var v = [UInt32](repeating: 0, count: w * h)
            v.withUnsafeMutableBytes { out.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
            return (0..<w).map { Float((v[8 * w + $0] >> 10) & 0x3FF) / 1023 } // green channel of a middle row
        }
        let soft = draw(0), sharp = draw(1)
        let lo = soft.min()!, hi = soft.max()!
        for v in sharp { XCTAssertGreaterThanOrEqual(v, lo - 3e-3); XCTAssertLessThanOrEqual(v, hi + 3e-3) }
        // Sharpening pushes the transition's values away from the middle level, towards both plateaus.
        let mid = (lo + hi) / 2
        let spread = { (r: [Float]) in (24..<40).reduce(Float(0)) { $0 + abs(r[$1] - mid) } }
        XCTAssertGreaterThan(spread(sharp), spread(soft) * 1.02, "sharpening must make the edge more abrupt")
    }
}

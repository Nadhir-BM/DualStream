import Foundation
import Metal
import MetalFX
import QuartzCore
import CoreVideo
import CoreMedia
import VideoToolbox
import os

// MARK: - User-facing options

/// Spatial upscaling / sharpening applied to every displayed frame.
public enum VideoUpscaler: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case metalFXSpatial
    case fsr1

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return "Désactivé"
        case .metalFXSpatial: return "Apple MetalFX Upscaling"
        case .fsr1: return "AMD FidelityFX Super Resolution 1 (FSR)"
        }
    }

    public var summary: String {
        switch self {
        case .off: return "Image d'origine, mise à l'échelle simple."
        case .metalFXSpatial: return "Agrandissement intelligent d'Apple vers la résolution de votre écran."
        case .fsr1: return "Agrandissement AMD FSR 1 (EASU) + netteté adaptative (RCAS). Fonctionne sur tous les Mac."
        }
    }
}

/// Frame generation: creates extra frames between two received frames to raise the displayed FPS.
public enum FrameGenerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case appleLowLatency

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return "Désactivée"
        case .appleLowLatency: return "Apple Frame Generation (Metal + Neural Engine)"
        }
    }

    public var summary: String {
        switch self {
        case .off: return "Aucune image ajoutée : latence la plus faible."
        case .appleLowLatency: return "Crée des images intermédiaires en temps réel (VideoToolbox basse latence). ×2 à 60 FPS, jusqu'à ×4 à 30 FPS."
        }
    }

    /// Max multiplier (displayed frames per received frame).
    public var maxMultiplier: Int {
        switch self {
        case .off: return 1
        case .appleLowLatency: return 4
        }
    }

    public var isAvailableOnThisMac: Bool {
        switch self {
        case .off:
            return true
        case .appleLowLatency:
            if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
            return false
        }
    }
}

public struct FrameEnhancementSettings: Equatable, Sendable {
    public var upscaler: VideoUpscaler = .off
    public var frameGeneration: FrameGenerationMode = .off
    /// Desired displayed FPS (0 = as many as the screen allows).
    public var targetDisplayFPS: Int = 0
    public var sharpness: Float = 0.8

    public init(upscaler: VideoUpscaler = .off, frameGeneration: FrameGenerationMode = .off, targetDisplayFPS: Int = 0, sharpness: Float = 0.8) {
        self.upscaler = upscaler
        self.frameGeneration = frameGeneration
        self.targetDisplayFPS = targetDisplayFPS
        self.sharpness = sharpness
    }

    public var needsMetalPipeline: Bool { upscaler != .off || frameGeneration != .off }

    /// Displayed frames per received frame, bounded by the technology and by the screen.
    public func frameMultiplier(streamFPS: Int, screenMaxFPS: Int) -> Int {
        guard frameGeneration != .off, streamFPS > 0 else { return 1 }
        let target = targetDisplayFPS > 0 ? min(targetDisplayFPS, screenMaxFPS) : screenMaxFPS
        let wanted = Int((Double(target) / Double(streamFPS)).rounded(.down))
        // Generating more than one frame costs ~3-6 ms per frame: only worth it when frames are 33 ms apart.
        let techCap = streamFPS >= 50 ? 2 : frameGeneration.maxMultiplier
        return max(1, min(wanted, techCap))
    }
}

// MARK: - Metal image pipeline (conversion, FSR 1, MetalFX spatial, final draw)

/// Shared GPU helpers. All methods encode into a caller-provided command buffer.
public final class MetalImagePipeline: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let yuvPipeline: MTLComputePipelineState
    private let bgraPipeline: MTLComputePipelineState
    private let easuPipeline: MTLComputePipelineState
    private let rcasPipeline: MTLComputePipelineState
    private let drawPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState

    private var spatialScaler: MTLFXSpatialScaler?
    private var spatialKey: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var scratchTextures: [String: MTLTexture] = [:]

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice(), drawablePixelFormat: MTLPixelFormat = .bgra8Unorm) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let yuvFn = library.makeFunction(name: "dsYUVToRGB"),
              let bgraFn = library.makeFunction(name: "dsCopyRGB"),
              let easuFn = library.makeFunction(name: "dsFsrEasu"),
              let rcasFn = library.makeFunction(name: "dsFsrRcas"),
              let vfn = library.makeFunction(name: "dsFullscreenVertex"),
              let ffn = library.makeFunction(name: "dsFullscreenFragment"),
              let yuv = try? device.makeComputePipelineState(function: yuvFn),
              let bgra = try? device.makeComputePipelineState(function: bgraFn),
              let easu = try? device.makeComputePipelineState(function: easuFn),
              let rcas = try? device.makeComputePipelineState(function: rcasFn) else {
            return nil
        }
        let rpd = MTLRenderPipelineDescriptor()
        rpd.vertexFunction = vfn
        rpd.fragmentFunction = ffn
        rpd.colorAttachments[0].pixelFormat = drawablePixelFormat
        guard let draw = try? device.makeRenderPipelineState(descriptor: rpd) else { return nil }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sd) else { return nil }

        self.device = device
        self.queue = queue
        self.textureCache = cache
        self.yuvPipeline = yuv
        self.bgraPipeline = bgra
        self.easuPipeline = easu
        self.rcasPipeline = rcas
        self.drawPipeline = draw
        self.linearSampler = sampler
    }

    /// Wraps one plane of a pixel buffer as a Metal texture (zero copy).
    public func texture(from pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        let planar = CVPixelBufferIsPlanar(pixelBuffer)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) : CVPixelBufferGetWidth(pixelBuffer)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) : CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, format, w, h, plane, &cvTex)
        guard rc == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        return (tex, cvTex)
    }

    public func makeTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    private func scratch(_ key: String, width: Int, height: Int, format: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
        let fullKey = "\(key)-\(width)x\(height)-\(format.rawValue)-\(usage.rawValue)"
        if let t = scratchTextures[fullKey] { return t }
        scratchTextures = scratchTextures.filter { !$0.key.hasPrefix(key + "-") }
        let t = makeTexture(width: width, height: height, format: format, usage: usage)
        scratchTextures[fullKey] = t
        return t
    }

    /// Converts a decoded frame (NV12 4:2:0 8-bit or BGRA) into an RGBA16F working texture.
    /// Returns the texture plus the CoreVideo objects that must stay alive until the GPU is done.
    public func encodeConversion(_ pixelBuffer: CVPixelBuffer, into out: MTLTexture, commandBuffer: MTLCommandBuffer) -> [AnyObject]? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
        defer { enc.endEncoding() }
        var keep: [AnyObject] = []
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let (y, yRef) = texture(from: pixelBuffer, plane: 0, format: .r8Unorm),
                  let (c, cRef) = texture(from: pixelBuffer, plane: 1, format: .rg8Unorm) else { return nil }
            keep = [yRef, cRef]
            var fullRange: UInt32 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0
            enc.setComputePipelineState(yuvPipeline)
            enc.setTexture(y, index: 0)
            enc.setTexture(c, index: 1)
            enc.setTexture(out, index: 2)
            enc.setBytes(&fullRange, length: 4, index: 0)
            enc.setSamplerState(linearSampler, index: 0)
            dispatch(enc, pipeline: yuvPipeline, width: out.width, height: out.height)
        case kCVPixelFormatType_32BGRA:
            guard let (t, ref) = texture(from: pixelBuffer, plane: 0, format: .bgra8Unorm) else { return nil }
            keep = [ref]
            enc.setComputePipelineState(bgraPipeline)
            enc.setTexture(t, index: 0)
            enc.setTexture(out, index: 1)
            enc.setSamplerState(linearSampler, index: 0)
            dispatch(enc, pipeline: bgraPipeline, width: out.width, height: out.height)
        default:
            return nil
        }
        return keep
    }

    /// Upscales `source` to `width`×`height` with the chosen technology. Returns the texture to display.
    public func encodeUpscale(
        _ source: MTLTexture,
        upscaler: VideoUpscaler,
        width: Int,
        height: Int,
        sharpness: Float,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture {
        // Only worth it when actually enlarging the picture.
        guard upscaler != .off, width > source.width || height > source.height, width > 0, height > 0 else {
            return source
        }
        switch upscaler {
        case .off:
            return source
        case .fsr1:
            guard let easuOut = scratch("easu", width: width, height: height),
                  let rcasOut = scratch("rcas", width: width, height: height),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
            var p = SIMD4<Float>(Float(source.width), Float(source.height), Float(width), Float(height))
            enc.setComputePipelineState(easuPipeline)
            enc.setTexture(source, index: 0)
            enc.setTexture(easuOut, index: 1)
            enc.setBytes(&p, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            dispatch(enc, pipeline: easuPipeline, width: width, height: height)
            // RCAS: sharpness in [0,1] -> attenuation stops (0 = sharpest)
            var sharp = exp2(-(1.0 - max(0, min(1, sharpness))) * 2.0)
            enc.setComputePipelineState(rcasPipeline)
            enc.setTexture(easuOut, index: 0)
            enc.setTexture(rcasOut, index: 1)
            enc.setBytes(&sharp, length: 4, index: 0)
            dispatch(enc, pipeline: rcasPipeline, width: width, height: height)
            enc.endEncoding()
            return rcasOut
        case .metalFXSpatial:
            let key = (source.width, source.height, width, height)
            if spatialScaler == nil || spatialKey != key {
                let d = MTLFXSpatialScalerDescriptor()
                d.colorTextureFormat = .rgba16Float
                d.outputTextureFormat = .rgba16Float
                d.inputWidth = source.width
                d.inputHeight = source.height
                d.outputWidth = width
                d.outputHeight = height
                d.colorProcessingMode = .perceptual
                spatialScaler = d.makeSpatialScaler(device: device)
                spatialKey = key
            }
            guard let scaler = spatialScaler,
                  let out = scratch("mfx", width: width, height: height, usage: scaler.outputTextureUsage.union([.shaderRead, .renderTarget])) else {
                return source
            }
            scaler.colorTexture = source
            scaler.outputTexture = out
            scaler.inputContentWidth = source.width
            scaler.inputContentHeight = source.height
            scaler.encode(commandBuffer: commandBuffer)
            return out
        }
    }

    /// Draws `texture` into `target` inside `viewport` (letterboxing done by the caller's viewport), clearing to black.
    public func encodeDraw(_ texture: MTLTexture, to target: MTLTexture, viewport: MTLViewport, commandBuffer: MTLCommandBuffer) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(drawPipeline)
        enc.setViewport(viewport)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    // MARK: Shaders (compiled at runtime: no Metal toolchain step needed in the build)

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    // ---- Decoded frame -> RGBA (BT.709) ----
    kernel void dsYUVToRGB(texture2d<float, access::sample> lumaTex [[texture(0)]],
                           texture2d<float, access::sample> chromaTex [[texture(1)]],
                           texture2d<float, access::write> outTex [[texture(2)]],
                           constant uint &fullRange [[buffer(0)]],
                           sampler s [[sampler(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float2 uv = (float2(gid) + 0.5) / float2(outTex.get_width(), outTex.get_height());
        float y = lumaTex.sample(s, uv).r;
        float2 c = chromaTex.sample(s, uv).rg;
        if (fullRange == 0) {
            y = (y - 16.0 / 255.0) * (255.0 / 219.0);
            c = (c - 128.0 / 255.0) * (255.0 / 224.0);
        } else {
            c -= 0.5;
        }
        float3 rgb = float3(y + 1.5748 * c.y,
                            y - 0.1873 * c.x - 0.4681 * c.y,
                            y + 1.8556 * c.x);
        outTex.write(float4(saturate(rgb), 1.0), gid);
    }

    kernel void dsCopyRGB(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::write> outTex [[texture(1)]],
                          sampler s [[sampler(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float2 uv = (float2(gid) + 0.5) / float2(outTex.get_width(), outTex.get_height());
        outTex.write(float4(src.sample(s, uv).rgb, 1.0), gid);
    }

    // ---- AMD FidelityFX Super Resolution 1.0 (MIT licence) — EASU, ported to Metal ----
    static float3 fsrTap(texture2d<float, access::read> t, int2 p, int2 maxP) {
        return t.read(uint2(clamp(p, int2(0), maxP))).rgb;
    }
    static float fsrLuma(float3 c) { return c.b * 0.5 + (c.r * 0.5 + c.g); }

    static void fsrEasuSet(thread float2 &dir, thread float &len, float w,
                           float lA, float lB, float lC, float lD, float lE) {
        float dc = lD - lC;
        float cb = lC - lB;
        float lenX = max(abs(dc), abs(cb));
        lenX = 1.0 / max(lenX, 1e-5);
        float dirX = lD - lB;
        dir.x += dirX * w;
        lenX = saturate(abs(dirX) * lenX);
        lenX *= lenX;
        len += lenX * w;
        float ec = lE - lC;
        float ca = lC - lA;
        float lenY = max(abs(ec), abs(ca));
        lenY = 1.0 / max(lenY, 1e-5);
        float dirY = lE - lA;
        dir.y += dirY * w;
        lenY = saturate(abs(dirY) * lenY);
        lenY *= lenY;
        len += lenY * w;
    }

    static void fsrEasuTap(thread float3 &aC, thread float &aW, float2 off, float2 dir,
                           float2 len2, float lob, float clp, float3 c) {
        float2 v;
        v.x = off.x * dir.x + off.y * dir.y;
        v.y = off.x * (-dir.y) + off.y * dir.x;
        v *= len2;
        float d2 = min(v.x * v.x + v.y * v.y, clp);
        float wB = (2.0 / 5.0) * d2 - 1.0;
        float wA = lob * d2 - 1.0;
        wB *= wB;
        wA *= wA;
        wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);
        float w = wB * wA;
        aC += c * w;
        aW += w;
    }

    kernel void dsFsrEasu(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          constant float4 &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= uint(p.z) || gid.y >= uint(p.w)) return;
        float2 pp = (float2(gid) + 0.5) * (p.xy / p.zw) - 0.5;
        float2 fp = floor(pp);
        pp -= fp;
        int2 o = int2(fp);
        int2 m = int2(p.xy) - 1;
        float3 b = fsrTap(src, o + int2(0, -1), m), c = fsrTap(src, o + int2(1, -1), m);
        float3 e = fsrTap(src, o + int2(-1, 0), m), f = fsrTap(src, o, m);
        float3 g = fsrTap(src, o + int2(1, 0), m), h = fsrTap(src, o + int2(2, 0), m);
        float3 i = fsrTap(src, o + int2(-1, 1), m), j = fsrTap(src, o + int2(0, 1), m);
        float3 k = fsrTap(src, o + int2(1, 1), m), l = fsrTap(src, o + int2(2, 1), m);
        float3 n = fsrTap(src, o + int2(0, 2), m), oo = fsrTap(src, o + int2(1, 2), m);
        float bL = fsrLuma(b), cL = fsrLuma(c), eL = fsrLuma(e), fL = fsrLuma(f);
        float gL = fsrLuma(g), hL = fsrLuma(h), iL = fsrLuma(i), jL = fsrLuma(j);
        float kL = fsrLuma(k), lL = fsrLuma(l), nL = fsrLuma(n), oL = fsrLuma(oo);

        float2 dir = float2(0.0);
        float len = 0.0;
        fsrEasuSet(dir, len, (1.0 - pp.x) * (1.0 - pp.y), bL, eL, fL, gL, jL);
        fsrEasuSet(dir, len, pp.x * (1.0 - pp.y),         cL, fL, gL, hL, kL);
        fsrEasuSet(dir, len, (1.0 - pp.x) * pp.y,         fL, iL, jL, kL, nL);
        fsrEasuSet(dir, len, pp.x * pp.y,                 gL, jL, kL, lL, oL);

        float2 dir2 = dir * dir;
        float dirR = dir2.x + dir2.y;
        bool zro = dirR < (1.0 / 32768.0);
        dirR = rsqrt(max(dirR, 1e-8));
        dirR = zro ? 1.0 : dirR;
        dir.x = zro ? 1.0 : dir.x;
        dir *= dirR;
        len = len * 0.5;
        len *= len;
        float stretch = (dir.x * dir.x + dir.y * dir.y) / max(max(abs(dir.x), abs(dir.y)), 1e-5);
        float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
        float lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;
        float clp = 1.0 / lob;

        float3 mn4 = min(min(f, g), min(j, k));
        float3 mx4 = max(max(f, g), max(j, k));
        float3 aC = float3(0.0);
        float aW = 0.0;
        fsrEasuTap(aC, aW, float2( 0.0, -1.0) - pp, dir, len2, lob, clp, b);
        fsrEasuTap(aC, aW, float2( 1.0, -1.0) - pp, dir, len2, lob, clp, c);
        fsrEasuTap(aC, aW, float2(-1.0,  1.0) - pp, dir, len2, lob, clp, i);
        fsrEasuTap(aC, aW, float2( 0.0,  1.0) - pp, dir, len2, lob, clp, j);
        fsrEasuTap(aC, aW, float2( 0.0,  0.0) - pp, dir, len2, lob, clp, f);
        fsrEasuTap(aC, aW, float2(-1.0,  0.0) - pp, dir, len2, lob, clp, e);
        fsrEasuTap(aC, aW, float2( 1.0,  1.0) - pp, dir, len2, lob, clp, k);
        fsrEasuTap(aC, aW, float2( 2.0,  1.0) - pp, dir, len2, lob, clp, l);
        fsrEasuTap(aC, aW, float2( 2.0,  0.0) - pp, dir, len2, lob, clp, h);
        fsrEasuTap(aC, aW, float2( 1.0,  0.0) - pp, dir, len2, lob, clp, g);
        fsrEasuTap(aC, aW, float2( 1.0,  2.0) - pp, dir, len2, lob, clp, oo);
        fsrEasuTap(aC, aW, float2( 0.0,  2.0) - pp, dir, len2, lob, clp, n);
        float3 pix = min(mx4, max(mn4, aC / aW));
        dst.write(float4(pix, 1.0), gid);
    }

    // ---- AMD FSR 1.0 — RCAS (robust contrast-adaptive sharpening) ----
    kernel void dsFsrRcas(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          constant float &sharpness [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int2 sz = int2(src.get_width(), src.get_height());
        if (int(gid.x) >= sz.x || int(gid.y) >= sz.y) return;
        int2 p = int2(gid);
        int2 m = sz - 1;
        float3 b = src.read(uint2(clamp(p + int2(0, -1), int2(0), m))).rgb;
        float3 d = src.read(uint2(clamp(p + int2(-1, 0), int2(0), m))).rgb;
        float3 e = src.read(uint2(p)).rgb;
        float3 f = src.read(uint2(clamp(p + int2(1, 0), int2(0), m))).rgb;
        float3 h = src.read(uint2(clamp(p + int2(0, 1), int2(0), m))).rgb;
        float3 mn4 = min(min(b, d), min(f, h));
        float3 mx4 = max(max(b, d), max(f, h));
        float2 peakC = float2(1.0, -4.0);
        float3 hitMin = min(mn4, e) / max(4.0 * mx4, 1e-5);
        float3 hitMax = (peakC.x - max(mx4, e)) / min(4.0 * mn4 + peakC.y, -1e-5);
        float3 lobeRGB = max(-hitMin, hitMax);
        float lobe = max(-(0.25 - 1.0 / 16.0), min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * sharpness;
        float rcpL = 1.0 / (4.0 * lobe + 1.0);
        float3 pix = (lobe * b + lobe * d + lobe * h + lobe * f + e) * rcpL;
        dst.write(float4(saturate(pix), 1.0), gid);
    }

    // ---- Final draw ----
    struct DSVOut { float4 pos [[position]]; float2 uv; };
    vertex DSVOut dsFullscreenVertex(uint vid [[vertex_id]]) {
        float2 pos = float2((vid << 1) & 2, vid & 2);
        DSVOut o;
        o.pos = float4(pos * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(pos.x, 1.0 - pos.y);
        return o;
    }
    fragment float4 dsFullscreenFragment(DSVOut in [[stage_in]],
                                         texture2d<float> tex [[texture(0)]],
                                         sampler s [[sampler(0)]]) {
        return float4(tex.sample(s, in.uv).rgb, 1.0);
    }
    """
}

// MARK: - Frame generation engines

/// A displayable frame: either the decoded pixel buffer or a GPU texture produced by an interpolator.
public enum EnhancedFrame {
    case pixelBuffer(CVPixelBuffer)
    case texture(MTLTexture)
}

protocol FrameGenerator: AnyObject {
    /// Produces `count` frames between `previous` and `current` (evenly spaced), or nil if it cannot.
    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([EnhancedFrame]?) -> Void)
}

/// Apple VideoToolbox low-latency frame interpolation (macOS 26+).
@available(macOS 26.0, *)
final class AppleLowLatencyFrameGenerator: FrameGenerator {
    private let processor = VTFrameProcessor()
    private let configuration: VTLowLatencyFrameInterpolationConfiguration
    private let width: Int
    private let height: Int
    private let count: Int
    private var sourcePool: CVPixelBufferPool?
    private var destinationPool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private let supportedFormats: Set<OSType>

    init?(width: Int, height: Int, count: Int) {
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: count) else {
            return nil
        }
        do { try processor.startSession(configuration: cfg) } catch { return nil }
        self.configuration = cfg
        self.width = width
        self.height = height
        self.count = count
        self.supportedFormats = Set(cfg.supportedPixelFormats)
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, cfg.destinationPixelBufferAttributes as CFDictionary, &destinationPool)
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, cfg.sourcePixelBufferAttributes as CFDictionary, &sourcePool)
    }

    deinit { processor.endSession() }

    /// Brings a decoded buffer into a format the interpolator accepts (no-op when already compatible).
    private func compatible(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if supportedFormats.contains(CVPixelBufferGetPixelFormatType(buffer)) { return buffer }
        guard let pool = sourcePool else { return nil }
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, let transfer, VTPixelTransferSessionTransferImage(transfer, from: buffer, to: out) == noErr else { return nil }
        return out
    }

    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([EnhancedFrame]?) -> Void) {
        guard count == self.count, let pool = destinationPool,
              let prevC = compatible(previous), let curC = compatible(current),
              let prevFrame = VTFrameProcessorFrame(buffer: prevC, presentationTimeStamp: CMTime(value: 0, timescale: 1000)),
              let curFrame = VTFrameProcessorFrame(buffer: curC, presentationTimeStamp: CMTime(value: 1000, timescale: 1000)) else {
            completion(nil)
            return
        }
        var destBuffers: [CVPixelBuffer] = []
        var destFrames: [VTFrameProcessorFrame] = []
        var phases: [Float] = []
        for i in 1...count {
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            let phase = Float(i) / Float(count + 1)
            guard let b, let f = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(phase * 1000), timescale: 1000)) else {
                completion(nil)
                return
            }
            destBuffers.append(b)
            destFrames.append(f)
            phases.append(phase)
        }
        guard let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: curFrame, previousFrame: prevFrame, interpolationPhase: phases, destinationFrames: destFrames) else {
            completion(nil)
            return
        }
        processor.process(parameters: params) { _, error in
            completion(error == nil ? destBuffers.map { EnhancedFrame.pixelBuffer($0) } : nil)
        }
    }
}

/// MetalFX frame interpolation, fed with motion vectors computed by VideoToolbox optical flow (macOS 26+).
// MARK: - Presenter

/// Displays decoded frames through Metal with optional upscaling and frame generation,
/// paced by a CAMetalDisplayLink at the target refresh rate.
public final class MetalVideoPresenter: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    public let pipeline: MetalImagePipeline
    public private(set) var settings = FrameEnhancementSettings()
    public var displayMode: VideoDisplayMode = .fit

    /// Heap-allocated so its address is stable (a Swift `var` passed with `&` may be a temporary copy).
    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()
    private weak var layer: CAMetalLayer?
    private var displayLink: CAMetalDisplayLink?
    private var linkThread: Thread?

    private struct QueuedFrame { let frame: EnhancedFrame; let displayAt: CFTimeInterval }
    private var queue: [QueuedFrame] = []
    private var lastShown: EnhancedFrame?
    private var needsRedraw = false

    private var previousSource: CVPixelBuffer?
    private var lastArrival: CFTimeInterval = 0
    private var sourceInterval: CFTimeInterval = 1.0 / 60.0
    private var generator: FrameGenerator?
    private var generatorKey: String = ""
    private var generationBusy = false
    /// Average time to generate the in-between frames for one source frame.
    private var emaGenerationTime: CFTimeInterval = 0
    private var generationSamples = 0
    private var generationDisabledUntil: CFTimeInterval = 0
    private var submitSequence: UInt64 = 0
    private var lastEnqueuedSequence: UInt64 = 0
    private let generationQueue = DispatchQueue(label: "com.nadhir.dualstream.framegen", qos: .userInteractive)
    private var workingTexture: MTLTexture?

    private var presentedInWindow = 0
    private var windowStart = CACurrentMediaTime()
    public private(set) var presentedFPS: Double = 0
    public private(set) var activeMultiplier: Int = 1
    public var streamFPS: Int = 60
    public var screenMaxFPS: Int = 60

    public init?(pipeline: MetalImagePipeline? = MetalImagePipeline()) {
        guard let pipeline else { return nil }
        self.pipeline = pipeline
        super.init()
    }

    public func configure(_ newSettings: FrameEnhancementSettings) {
        os_unfair_lock_lock(lock)
        settings = newSettings
        os_unfair_lock_unlock(lock)
        updateDisplayLinkRate()
    }

    public func attach(layer: CAMetalLayer) {
        if self.layer === layer { return }
        layer.device = pipeline.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        self.layer = layer
        startDisplayLink(layer: layer)
    }

    public func setNeedsRedraw() {
        os_unfair_lock_lock(lock)
        needsRedraw = true
        os_unfair_lock_unlock(lock)
    }

    public func reset() {
        os_unfair_lock_lock(lock)
        queue.removeAll()
        lastShown = nil
        previousSource = nil
        emaGenerationTime = 0
        generationSamples = 0
        generationDisabledUntil = 0
        lastEnqueuedSequence = submitSequence
        var old = generator
        generator = nil
        generatorKey = ""
        needsRedraw = true
        os_unfair_lock_unlock(lock)
        // Release the VideoToolbox session off the lock and off the caller's thread.
        if old != nil {
            generationQueue.async { old = nil; _ = old }
        }
    }

    deinit {
        displayLink?.invalidate()
        linkThread?.cancel()
        lock.deallocate()
    }

    // MARK: Display link

    private func startDisplayLink(layer: CAMetalLayer) {
        displayLink?.invalidate()
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        displayLink = link
        updateDisplayLinkRate()
        let thread = Thread { [weak link] in
            guard let link else { return }
            link.add(to: .current, forMode: .default)
            while !Thread.current.isCancelled {
                RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
        thread.name = "com.nadhir.dualstream.present"
        thread.qualityOfService = .userInteractive
        linkThread?.cancel()
        linkThread = thread
        thread.start()
    }

    private func updateDisplayLinkRate() {
        guard let link = displayLink else { return }
        os_unfair_lock_lock(lock)
        let s = settings
        let maxFPS = Float(max(screenMaxFPS, 30))
        os_unfair_lock_unlock(lock)
        let target = Float(s.targetDisplayFPS > 0 ? min(Float(s.targetDisplayFPS), maxFPS) : maxFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, target), maximum: target, preferred: target)
    }

    public func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        // Most recent frame whose display time has come; older ones are skipped.
        var chosen: EnhancedFrame?
        while let first = queue.first, first.displayAt <= now + 0.002 {
            chosen = first.frame
            queue.removeFirst()
        }
        if chosen == nil && needsRedraw { chosen = lastShown }
        if let chosen { lastShown = chosen }
        needsRedraw = false
        let s = settings
        let mode = displayMode
        os_unfair_lock_unlock(lock)

        guard let frame = chosen else { return }
        render(frame, drawable: update.drawable, settings: s, mode: mode)

        presentedInWindow += 1
        if now - windowStart >= 1.0 {
            presentedFPS = Double(presentedInWindow) / (now - windowStart)
            presentedInWindow = 0
            windowStart = now
        }
    }

    private func render(_ frame: EnhancedFrame, drawable: CAMetalDrawable, settings s: FrameEnhancementSettings, mode: VideoDisplayMode) {
        guard let cb = pipeline.queue.makeCommandBuffer() else { return }
        var keep: [AnyObject] = []
        let source: MTLTexture
        switch frame {
        case .texture(let t):
            source = t
        case .pixelBuffer(let pb):
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if workingTexture?.width != w || workingTexture?.height != h {
                workingTexture = pipeline.makeTexture(width: w, height: h)
            }
            guard let work = workingTexture, let k = pipeline.encodeConversion(pb, into: work, commandBuffer: cb) else { return }
            keep = k + [pb]
            source = work
        }

        let target = drawable.texture
        let viewport = Self.viewport(source: (source.width, source.height), target: (target.width, target.height), mode: mode)
        let upscaled = pipeline.encodeUpscale(
            source,
            upscaler: s.upscaler,
            width: Int(viewport.width.rounded()),
            height: Int(viewport.height.rounded()),
            sharpness: s.sharpness,
            commandBuffer: cb
        )
        pipeline.encodeDraw(upscaled, to: target, viewport: viewport, commandBuffer: cb)
        cb.present(drawable)
        cb.addCompletedHandler { _ in _ = keep }
        cb.commit()
    }

    static func viewport(source: (Int, Int), target: (Int, Int), mode: VideoDisplayMode) -> MTLViewport {
        let tw = Double(target.0), th = Double(target.1)
        let sw = Double(max(source.0, 1)), sh = Double(max(source.1, 1))
        var w = tw, h = th
        switch mode {
        case .stretch:
            break
        case .fit:
            let scale = min(tw / sw, th / sh)
            w = sw * scale; h = sh * scale
        case .fill:
            let scale = max(tw / sw, th / sh)
            w = sw * scale; h = sh * scale
        }
        return MTLViewport(originX: (tw - w) / 2, originY: (th - h) / 2, width: w, height: h, znear: 0, zfar: 1)
    }

    // MARK: Frame intake (decode thread)

    /// Called for every decoded frame (may be called from several decode threads).
    public func submit(_ pixelBuffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        if lastArrival > 0 {
            let dt = now - lastArrival
            if dt > 0.004 && dt < 0.2 {
                sourceInterval = sourceInterval * 0.9 + dt * 0.1
            }
        }
        lastArrival = now
        let s = settings
        let previous = previousSource
        previousSource = pixelBuffer
        let interval = sourceInterval
        submitSequence &+= 1
        let sequence = submitSequence
        var multiplier = s.frameMultiplier(streamFPS: streamFPS, screenMaxFPS: screenMaxFPS)
        // Too slow for this resolution / FPS on this Mac: generating late frames would make it jerkier,
        // so fall back to plain display and retry a bit later.
        if multiplier > 1 && generationSamples >= 8 && emaGenerationTime > interval * 0.8 {
            generationDisabledUntil = now + 5
            emaGenerationTime = 0
            generationSamples = 0
        }
        if now < generationDisabledUntil { multiplier = 1 }
        activeMultiplier = multiplier
        let canGenerate = multiplier > 1 && !generationBusy && previous.map {
            CVPixelBufferGetWidth($0) == CVPixelBufferGetWidth(pixelBuffer)
                && CVPixelBufferGetHeight($0) == CVPixelBufferGetHeight(pixelBuffer)
        } == true
        if canGenerate { generationBusy = true }
        os_unfair_lock_unlock(lock)

        guard canGenerate, let previous else {
            enqueue([.pixelBuffer(pixelBuffer)], start: now, step: 0, sequence: sequence)
            return
        }

        let step = interval / Double(multiplier)
        let mode = s.frameGeneration
        // Generators are created, used and released only on this serial queue.
        generationQueue.async { [weak self] in
            guard let self else { return }
            guard let gen = self.generator(for: mode, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer), count: multiplier - 1) else {
                self.finishGeneration(nil, current: pixelBuffer, step: 0, sequence: sequence, startedAt: nil)
                return
            }
            let startedAt = CACurrentMediaTime()
            gen.generate(previous: previous, current: pixelBuffer, count: multiplier - 1) { [weak self] frames in
                self?.finishGeneration(frames, current: pixelBuffer, step: step, sequence: sequence, startedAt: startedAt)
            }
        }
    }

    private func finishGeneration(_ frames: [EnhancedFrame]?, current: CVPixelBuffer, step: CFTimeInterval, sequence: UInt64, startedAt: CFTimeInterval?) {
        let start = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        generationBusy = false
        if let startedAt {
            // The first runs include model warm-up (much slower): don't judge speed on them.
            generationSamples += 1
            let took = start - startedAt
            if generationSamples > 3 {
                emaGenerationTime = emaGenerationTime == 0 ? took : emaGenerationTime * 0.8 + took * 0.2
            }
        }
        os_unfair_lock_unlock(lock)
        if let frames, !frames.isEmpty {
            // previous (already shown) → generated frames → current, evenly spaced.
            enqueue(frames + [.pixelBuffer(current)], start: start, step: step, sequence: sequence)
        } else {
            enqueue([.pixelBuffer(current)], start: start, step: 0, sequence: sequence)
        }
    }

    private func enqueue(_ frames: [EnhancedFrame], start: CFTimeInterval, step: CFTimeInterval, sequence: UInt64) {
        os_unfair_lock_lock(lock)
        // A newer frame is already queued or shown: never go back in time.
        guard sequence > lastEnqueuedSequence else {
            os_unfair_lock_unlock(lock)
            return
        }
        lastEnqueuedSequence = sequence
        // Never let a backlog build up: latency matters more than showing every generated frame.
        if queue.count > 4 { queue.removeFirst(queue.count - 4) }
        for (i, f) in frames.enumerated() {
            queue.append(QueuedFrame(frame: f, displayAt: start + step * Double(i)))
        }
        os_unfair_lock_unlock(lock)
    }

    /// Only called on `generationQueue`.
    private func generator(for mode: FrameGenerationMode, width: Int, height: Int, count: Int) -> FrameGenerator? {
        let key = "\(mode.rawValue)-\(width)x\(height)-\(count)"
        os_unfair_lock_lock(lock)
        let existing = key == generatorKey ? generator : nil
        os_unfair_lock_unlock(lock)
        if let existing { return existing }

        var created: FrameGenerator?
        if #available(macOS 26.0, *), mode == .appleLowLatency {
            created = AppleLowLatencyFrameGenerator(width: width, height: height, count: count)
        }
        os_unfair_lock_lock(lock)
        var old = generator
        generator = created
        generatorKey = key
        os_unfair_lock_unlock(lock)
        // Released outside the lock: ending a VideoToolbox session waits for its pending callbacks.
        old = nil
        _ = old
        return created
    }
}

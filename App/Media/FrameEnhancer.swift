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
        case .off: return L("Désactivé")
        case .metalFXSpatial: return "Apple MetalFX Upscaling"
        case .fsr1: return "AMD FidelityFX Super Resolution 1 (FSR)"
        }
    }

    public var summary: String {
        switch self {
        case .off: return L("Image d'origine, mise à l'échelle simple.")
        case .metalFXSpatial: return L("Agrandissement intelligent d'Apple vers la résolution de votre écran.")
        case .fsr1: return L("Agrandissement AMD FSR 1 (EASU) + netteté adaptative (RCAS). Fonctionne sur tous les Mac.")
        }
    }
}

/// Frame generation: creates extra frames between two received frames to raise the displayed FPS.
public enum FrameGenerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case appleLowLatency
    case motionFlow

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivée")
        case .appleLowLatency: return "Apple Frame Generation (Metal + Neural Engine)"
        case .motionFlow: return L("DualStream Motion Flow (flux optique Metal)")
        }
    }

    public var summary: String {
        switch self {
        case .off: return L("Aucune image ajoutée : latence la plus faible.")
        case .appleLowLatency: return L("Crée des images intermédiaires en temps réel (VideoToolbox basse latence). ×2 à 60 FPS, jusqu'à ×4 à 30 FPS.")
        case .motionFlow: return L("Estime le mouvement sur le GPU (flux optique) et crée les images intermédiaires, en gardant l'interface du jeu nette. Fonctionne sur tous les Mac, sans macOS 26. ×2 à 60 FPS, jusqu'à ×4 à 30 FPS.")
        }
    }

    /// Max multiplier (displayed frames per received frame).
    public var maxMultiplier: Int {
        switch self {
        case .off: return 1
        case .appleLowLatency, .motionFlow: return 4
        }
    }

    public var isAvailableOnThisMac: Bool {
        switch self {
        case .off:
            return true
        case .appleLowLatency:
            if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
            return false
        case .motionFlow:
            return MTLCreateSystemDefaultDevice() != nil
        }
    }
}

public struct FrameEnhancementSettings: Equatable, Sendable {
    public var upscaler: VideoUpscaler = .off
    public var frameGeneration: FrameGenerationMode = .off
    /// Desired displayed FPS (0 = as many as the screen allows).
    public var targetDisplayFPS: Int = 0
    public var sharpness: Float = 0.8
    /// Jitter buffer: true = ~99.5 % of frames perfectly on time (a little more latency), false = lower latency.
    public var strongPacing: Bool = true
    /// Low-latency mode: the jitter buffer stays small (a rare repeated frame instead of extra delay).
    public var lowLatency: Bool = false

    public init(upscaler: VideoUpscaler = .off, frameGeneration: FrameGenerationMode = .off, targetDisplayFPS: Int = 0, sharpness: Float = 0.8, strongPacing: Bool = true) {
        self.upscaler = upscaler
        self.frameGeneration = frameGeneration
        self.targetDisplayFPS = targetDisplayFPS
        self.sharpness = sharpness
        self.strongPacing = strongPacing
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

// MARK: - Frame pacing

/// Schedules frames on a smoothed source clock plus an adaptive playout delay, so that every frame lands
/// on a regular vsync even when packets arrive with jitter or generation time varies.
struct FramePacer<Payload> {
    struct Entry { let payload: Payload; let displayAt: CFTimeInterval }

    private(set) var queue: [Entry] = []
    /// Playout delay added to the source clock: covers generation time and network jitter, and keeps due
    /// times in the middle of a refresh interval (no flip-flop between two vsyncs).
    private(set) var delay: CFTimeInterval = 0.008
    var nominalInterval: CFTimeInterval
    /// Time between a display-link callback and the presentation it prepares.
    var leadTime: CFTimeInterval = 1.0 / 60.0
    var refreshPeriod: CFTimeInterval = 1.0 / 60.0
    /// Any past presentation time: anchors the vsync grid.
    var vsyncReference: CFTimeInterval = 0
    /// Share of frame groups that must be ready in time (the rest costs one repeated frame each).
    var coverage: Double = 0.99
    /// Upper bound of the playout delay (low-latency mode keeps it near one frame).
    var maxDelay: CFTimeInterval = 0.12
    private(set) var lateGroups = 0
    private var lastSlot: CFTimeInterval?
    /// Recent margins (time to spare before the refresh a group is shown at).
    private var margins: [CFTimeInterval] = []
    private var groupsSinceReset = 0
    private var groupsSinceEvaluation = 0

    init(nominalInterval: CFTimeInterval) {
        self.nominalInterval = nominalInterval
    }

    mutating func reset() {
        queue.removeAll()
        lastSlot = nil
        delay = 0.008
        margins.removeAll()
        groupsSinceReset = 0
        groupsSinceEvaluation = 0
        lateGroups = 0
    }

    /// First presentation time at or after `t`.
    private func vsync(after t: CFTimeInterval) -> CFTimeInterval {
        let p = max(refreshPeriod, 0.001)
        return vsyncReference + (((t - vsyncReference) / p) - 1e-6).rounded(.up) * p
    }

    /// Places a source frame on the smoothed clock. `slots` = 1 + frames missing just before it.
    mutating func slot(forArrival arrival: CFTimeInterval, slots: Int) -> (previous: CFTimeInterval, current: CFTimeInterval) {
        guard let last = lastSlot else {
            lastSlot = arrival
            return (arrival - nominalInterval, arrival)
        }
        var slot = last + Double(max(1, slots)) * nominalInterval
        let error = arrival - slot
        if error > 6 * nominalInterval {
            // Long stall: start a new timeline from this frame.
            slot = arrival
        } else if error < -2 * nominalInterval {
            // Burst after a stall: we are behind real time, let the backlog through quickly.
            slot = max(arrival, last + 0.001)
        } else {
            // Slow phase-locked loop: follows the console clock, ignores network jitter.
            slot += max(-0.001, min(0.001, error * 0.03))
        }
        lastSlot = slot
        return (last, slot)
    }

    /// Adds frames in order: generated ones evenly spread over (previous, current), the source frame at `current`.
    mutating func enqueue(_ payloads: [Payload], previous: CFTimeInterval, current: CFTimeInterval, now: CFTimeInterval) {
        guard !payloads.isEmpty else { return }
        let step = (current - previous) / Double(payloads.count)
        let firstDue = previous + step + delay
        // Spare time before the display-link callback that prepares the refresh this frame belongs to.
        let margin = vsync(after: firstDue) - leadTime - now
        groupsSinceReset += 1
        if margin < 0 { lateGroups += 1 }
        if groupsSinceReset <= 12 {
            // Start-up: converge quickly, but never chase a single stall (Wi-Fi / AWDL hop).
            if margin < 0.0005, margin > -2 * nominalInterval {
                delay = min(maxDelay, delay + (0.001 - margin))
            }
        } else {
            // Sliding window of the last ~120 groups, re-evaluated every 30 groups.
            margins.append(margin)
            if margins.count > 120 { margins.removeFirst(margins.count - 120) }
            groupsSinceEvaluation += 1
            if margins.count >= 45, groupsSinceEvaluation >= 30 {
                groupsSinceEvaluation = 0
                // Cover `coverage` of groups: the rest costs one repeated frame, not permanent latency.
                let sorted = margins.sorted()
                let low = sorted[min(sorted.count - 1, Int(Double(sorted.count) * (1 - coverage)))]
                var change: CFTimeInterval = 0
                if low < 0.0005 {
                    change = min(maxDelay, delay + (0.001 - low)) - delay
                } else if low > refreshPeriod + 0.002 {
                    // Whole refreshes to spare: show everything that many refreshes earlier, at once.
                    let spare = ((low - 0.002) / refreshPeriod).rounded(.down) * refreshPeriod
                    change = max(0.001, delay - spare) - delay
                }
                if change != 0 {
                    delay += change
                    // Past groups would have had the same shift: keep the window consistent.
                    for i in margins.indices { margins[i] += change }
                }
            }
        }
        let base = previous + delay
        // Newer content always wins over older content still waiting.
        queue.removeAll { $0.displayAt >= base + step }
        for (i, p) in payloads.enumerated() {
            queue.append(Entry(payload: p, displayAt: base + step * Double(i + 1)))
        }
        if queue.count > 12 { queue.removeFirst(queue.count - 12) }
    }

    /// Frame to show at the presentation time `target` (nil = keep the current one).
    mutating func select(target: CFTimeInterval) -> Payload? {
        var chosen: Entry?
        while let first = queue.first, first.displayAt <= target {
            chosen = first
            queue.removeFirst()
        }
        guard let chosen else { return nil }
        // Keep due times near the middle of a refresh interval: jitter then never flips a frame
        // between two vsyncs. Only nudges within the interval, so latency is unchanged.
        let x = (target - chosen.displayAt) / refreshPeriod
        if x <= 1 {
            delay += max(-0.0002, min(0.0002, (x - 0.5) * refreshPeriod * 0.05))
        }
        return chosen.payload
    }
}

// MARK: - Presenter

/// Displays decoded frames through Metal with optional upscaling and frame generation,
/// paced by a CAMetalDisplayLink and a jitter buffer.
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

    private var pacer = FramePacer<EnhancedFrame>(nominalInterval: 1.0 / 60.0)
    private var lastShown: EnhancedFrame?
    private var needsRedraw = false
    private var lastTarget: CFTimeInterval = 0
    /// Presentations that missed their target refresh (drives the 1 → 2 frame-latency fallback).
    private var latePresentations = 0
    private var checkedPresentations = 0
    private var needsHigherFrameLatency = false

    private var previousSource: CVPixelBuffer?
    private var generator: FrameGenerator?
    private var generatorKey: String = ""
    /// Generation jobs queued or running (they run one after the other, in order).
    private var pendingJobs = 0
    /// Bumped by reset(): jobs from an older stream must not show anything.
    private var epoch: UInt64 = 0
    /// Average time to generate the in-between frames for one source frame.
    private var emaGenerationTime: CFTimeInterval = 0
    private var generationSamples = 0
    private var generationDisabledUntil: CFTimeInterval = 0
    /// Highest multiplier this Mac sustained for the current stream (lowered instead of switching off).
    private var multiplierCap = Int.max
    private var disableCount = 0
    private let generationQueue = DispatchQueue(label: "com.nadhir.dualstream.framegen", qos: .userInteractive)
    private var workingTexture: MTLTexture?

    private var presentedInWindow = 0
    private var windowStart = CACurrentMediaTime()
    public private(set) var presentedFPS: Double = 0
    public private(set) var activeMultiplier: Int = 1
    /// In-between frames produced since the last reset (diagnostics).
    public private(set) var generatedFrameCount = 0
    public var streamFPS: Int = 60 {
        didSet {
            os_unfair_lock_lock(lock)
            pacer.nominalInterval = 1.0 / Double(max(streamFPS, 1))
            applyPacingLimitsLocked()
            os_unfair_lock_unlock(lock)
        }
    }

    /// Jitter-buffer limits. Low latency still needs ~1.5 source frames of room (more with frame
    /// generation): a tighter cap turns every network hiccup into a repeated frame (stutter).
    private func applyPacingLimitsLocked() {
        if settings.lowLatency {
            pacer.coverage = 0.985
            pacer.maxDelay = 0.03 + 1.5 * pacer.nominalInterval
        } else {
            pacer.coverage = settings.strongPacing ? 0.995 : 0.97
            pacer.maxDelay = 0.12
        }
    }
    public var screenMaxFPS: Int = 60

    /// Current playout delay of the jitter buffer, in milliseconds (diagnostics).
    public var pacingDelayMs: Double {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return pacer.delay * 1000
    }

    public init?(pipeline: MetalImagePipeline? = MetalImagePipeline()) {
        guard let pipeline else { return nil }
        self.pipeline = pipeline
        super.init()
    }

    public func configure(_ newSettings: FrameEnhancementSettings) {
        os_unfair_lock_lock(lock)
        settings = newSettings
        applyPacingLimitsLocked()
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
        pacer.reset()
        pacer.nominalInterval = 1.0 / Double(max(streamFPS, 1))
        lastShown = nil
        previousSource = nil
        emaGenerationTime = 0
        generationSamples = 0
        generationDisabledUntil = 0
        multiplierCap = .max
        disableCount = 0
        generatedFrameCount = 0
        epoch &+= 1
        var old = generator
        generator = nil
        generatorKey = ""
        needsRedraw = true
        os_unfair_lock_unlock(lock)
        // Release the generator off the lock and off the caller's thread.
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
        // One frame of latency instead of the default two: rendering a video frame (conversion,
        // upscaling, draw) takes a few ms, so the extra refresh of queueing is pure lag.
        // Falls back to 2 automatically if presentations start missing their refresh.
        link.preferredFrameLatency = 1
        latePresentations = 0
        checkedPresentations = 0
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
        let target = update.targetPresentationTimestamp
        os_unfair_lock_lock(lock)
        if lastTarget > 0 {
            let d = target - lastTarget
            // Ignore skipped callbacks (2+ refreshes) when measuring the refresh period.
            if d > 0.003 && d < pacer.refreshPeriod * 1.5 {
                pacer.refreshPeriod = pacer.refreshPeriod * 0.95 + d * 0.05
            }
        }
        lastTarget = target
        pacer.vsyncReference = target
        let lead = max(0, target - now)
        pacer.leadTime = lead > pacer.leadTime ? lead : pacer.leadTime * 0.995 + lead * 0.005
        var chosen = pacer.select(target: target)
        if chosen == nil && needsRedraw { chosen = lastShown }
        if let chosen { lastShown = chosen }
        needsRedraw = false
        let s = settings
        let mode = displayMode
        os_unfair_lock_unlock(lock)

        os_unfair_lock_lock(lock)
        let raiseLatency = needsHigherFrameLatency
        needsHigherFrameLatency = false
        os_unfair_lock_unlock(lock)
        if raiseLatency { link.preferredFrameLatency = 2 }
        guard let frame = chosen else { return }
        if link.preferredFrameLatency < 2 {
            let period = pacer.refreshPeriod
            update.drawable.addPresentedHandler { [weak self] drawable in
                guard let self, drawable.presentedTime > 0 else { return }
                let late = drawable.presentedTime - target > period * 0.5
                os_unfair_lock_lock(self.lock)
                self.checkedPresentations += 1
                if late { self.latePresentations += 1 }
                let checked = self.checkedPresentations, lateCount = self.latePresentations
                if checked >= 240 { self.checkedPresentations = 0; self.latePresentations = 0 }
                os_unfair_lock_unlock(self.lock)
                if checked >= 240, Double(lateCount) / Double(checked) > 0.05 {
                    os_unfair_lock_lock(self.lock)
                    self.needsHigherFrameLatency = true
                    os_unfair_lock_unlock(self.lock)
                }
            }
        }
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

    /// Called for every decoded frame. `slots` = 1 + frames the console sent but that never reached us.
    public func submit(_ pixelBuffer: CVPixelBuffer, slots: Int = 1) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        let (previousSlot, currentSlot) = pacer.slot(forArrival: now, slots: slots)
        let s = settings
        let previous = previousSource
        previousSource = pixelBuffer
        let interval = pacer.nominalInterval
        let jobEpoch = epoch
        var multiplier = min(s.frameMultiplier(streamFPS: streamFPS, screenMaxFPS: screenMaxFPS), multiplierCap)
        // Jobs run one after the other, so each must fit in a source interval. Too slow on this Mac:
        // generate fewer frames; at ×2 already, pause generation (longer each time, so it doesn't flicker on/off).
        if multiplier > 1 && generationSamples >= 8 && emaGenerationTime > interval * 0.9 {
            if multiplier > 2 {
                multiplierCap = multiplier - 1
                multiplier -= 1
            } else {
                disableCount += 1
                generationDisabledUntil = now + min(60, 5 * pow(2, Double(disableCount - 1)))
            }
            emaGenerationTime = 0
            generationSamples = 0
        }
        if now < generationDisabledUntil { multiplier = 1 }
        activeMultiplier = multiplier
        let sameSize = previous.map {
            CVPixelBufferGetWidth($0) == CVPixelBufferGetWidth(pixelBuffer)
                && CVPixelBufferGetHeight($0) == CVPixelBufferGetHeight(pixelBuffer)
        } == true
        // At most one job waiting behind the running one: beyond that we are not keeping up.
        let shouldGenerate = multiplier > 1 && sameSize && pendingJobs < 2
        let throughQueue = s.frameGeneration != .off
        if !throughQueue {
            pacer.enqueue([.pixelBuffer(pixelBuffer)], previous: previousSlot, current: currentSlot, now: now)
            os_unfair_lock_unlock(lock)
            return
        }
        pendingJobs += 1
        os_unfair_lock_unlock(lock)

        let mode = s.frameGeneration
        // Every frame goes through this serial queue while generation is on, so the order is kept.
        generationQueue.async { [weak self] in
            guard let self else { return }
            var frames: [EnhancedFrame] = []
            if shouldGenerate, let previous,
               let gen = self.generator(for: mode, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer), count: multiplier - 1) {
                let startedAt = CACurrentMediaTime()
                let box = GenerationResult()
                gen.generate(previous: previous, current: pixelBuffer, count: multiplier - 1) { result in
                    box.set(result)
                }
                if box.wait(timeout: 0.25), let result = box.frames, !result.isEmpty {
                    frames = result
                    self.recordGeneration(time: CACurrentMediaTime() - startedAt, count: result.count)
                }
            }
            frames.append(.pixelBuffer(pixelBuffer))
            os_unfair_lock_lock(self.lock)
            self.pendingJobs -= 1
            if jobEpoch == self.epoch {
                self.pacer.enqueue(frames, previous: previousSlot, current: currentSlot, now: CACurrentMediaTime())
            }
            os_unfair_lock_unlock(self.lock)
        }
    }

    private func recordGeneration(time: CFTimeInterval, count: Int) {
        os_unfair_lock_lock(lock)
        generatedFrameCount += count
        // The first runs include model warm-up (much slower): don't judge speed on them.
        generationSamples += 1
        if generationSamples > 3 {
            emaGenerationTime = emaGenerationTime == 0 ? time : emaGenerationTime * 0.8 + time * 0.2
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
        switch mode {
        case .appleLowLatency:
            if #available(macOS 26.0, *) {
                created = AppleLowLatencyFrameGenerator(width: width, height: height, count: count)
            }
        case .motionFlow:
            created = MetalOpticalFlowFrameGenerator(width: width, height: height, count: count)
        case .off:
            break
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

/// Result slot shared between a generation job and the generator's completion callback.
private final class GenerationResult: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: [EnhancedFrame]?

    var frames: [EnhancedFrame]? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ frames: [EnhancedFrame]?) {
        lock.lock()
        stored = frames
        lock.unlock()
        semaphore.signal()
    }

    /// False when the generator did not answer in time (its late result is then ignored).
    func wait(timeout: CFTimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeout) == .success
    }
}

// MARK: - DualStream Motion Flow (Metal optical-flow interpolation, every Mac)

/// GPU frame interpolation that works without macOS 26:
/// 1. luma pyramid (1/2 → 1/16) of both frames,
/// 2. global camera motion search, then coarse-to-fine *bilateral* block matching: the motion vector is searched through the in-between
///    position (prev at x − v/2, cur at x + v/2), so the interpolated frame has no holes,
/// 3. 3×3 vector median, then a per-pixel choice among neighbouring vectors (sharp motion edges),
/// 4. per-pixel motion-compensated blend with occlusion fallback (zero motion is one of the
///    per-pixel candidates, so the game's HUD and still areas are reproduced exactly).
final class MetalOpticalFlowFrameGenerator: FrameGenerator {
    private let images: MetalImagePipeline
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let lumaPipeline: MTLComputePipelineState
    private let downPipeline: MTLComputePipelineState
    private let searchPipeline: MTLComputePipelineState
    private let medianPipeline: MTLComputePipelineState
    private let compositePipeline: MTLComputePipelineState
    private let selectPipeline: MTLComputePipelineState
    private let pixelFlow: MTLTexture
    private let width: Int
    private let height: Int
    private let count: Int

    private struct Level { let width: Int; let height: Int; let blockSize: Int; let radius: Int }
    private let levels: [Level]
    private var prevRGB: MTLTexture
    private var curRGB: MTLTexture
    private var lastCurrent: CVPixelBuffer?
    private var prevLuma: [MTLTexture]
    private var curLuma: [MTLTexture]
    private let flows: [MTLTexture]
    private let smoothedFlow: MTLTexture
    private var outputPool: CVPixelBufferPool?

    private struct SearchParams { var blocks: SIMD2<Int32>; var blockSize: Int32; var radius: Int32; var lambda: Float; var hasPrior: Int32; var subpixel: Int32; var globalScale: Float }
    private static let globalCoarseRange: Int32 = 6
    private static let globalFineRange: Int32 = 2
    private let globalCostPipeline: MTLComputePipelineState
    private let globalPickPipeline: MTLComputePipelineState
    private let globalCosts: MTLBuffer
    private let globalVector: MTLBuffer
    private let globalCoarseVector: MTLBuffer
    /// GPU time of the last generation, in seconds (diagnostics).
    private(set) var lastGPUTime: CFTimeInterval = 0
    /// Last global (camera) motion, in 1/8-level pixels (diagnostics).
    var lastGlobalMotion: SIMD2<Float> { globalVector.contents().load(as: SIMD2<Float>.self) }

    init?(width: Int, height: Int, count: Int) {
        guard width >= 64, height >= 64, count >= 1,
              let images = MetalImagePipeline(),
              let library = try? images.device.makeLibrary(source: Self.shaderSource, options: nil) else { return nil }
        let device = images.device
        func make(_ name: String) -> MTLComputePipelineState? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        guard let luma = make("dsFlowLumaFromRGB"), let down = make("dsFlowDown2"), let search = make("dsFlowSearch"),
              let median = make("dsFlowMedian"), let composite = make("dsFlowComposite"), let select = make("dsFlowSelect"),
              let gCost = make("dsFlowGlobalCost"), let gPick = make("dsFlowGlobalPick"),
              let gCosts = device.makeBuffer(length: 4 * 64 * 64, options: .storageModePrivate),
              let gVec = device.makeBuffer(length: 8, options: .storageModeShared),
              let gCoarse = device.makeBuffer(length: 8, options: .storageModePrivate),
              let queue = device.makeCommandQueue() else { return nil }
        self.images = images
        self.device = device
        self.queue = queue
        self.lumaPipeline = luma
        self.downPipeline = down
        self.searchPipeline = search
        self.medianPipeline = median
        self.compositePipeline = composite
        self.selectPipeline = select
        self.globalCostPipeline = gCost
        self.globalPickPipeline = gPick
        self.globalCosts = gCosts
        self.globalVector = gVec
        self.globalCoarseVector = gCoarse
        self.width = width
        self.height = height
        self.count = count

        // Finest level is half resolution; 8-px blocks there = 16-px blocks on screen.
        var lv: [Level] = []
        var w = (width + 1) / 2, h = (height + 1) / 2
        for i in 0..<4 {
            let coarse = i >= 2
            lv.append(Level(width: w, height: h, blockSize: coarse ? 4 : 8, radius: i == 3 ? 4 : 2))
            w = max(8, (w + 1) / 2); h = max(8, (h + 1) / 2)
        }
        self.levels = lv

        func tex(_ w: Int, _ h: Int, _ f: MTLPixelFormat) -> MTLTexture? {
            images.makeTexture(width: w, height: h, format: f, usage: [.shaderRead, .shaderWrite])
        }
        guard let pr = tex(width, height, .rgba16Float), let cr = tex(width, height, .rgba16Float) else { return nil }
        prevRGB = pr
        curRGB = cr
        var pl: [MTLTexture] = [], cl: [MTLTexture] = [], fl: [MTLTexture] = []
        for l in lv {
            guard let a = tex(l.width, l.height, .r16Float), let b = tex(l.width, l.height, .r16Float),
                  let f = tex((l.width + l.blockSize - 1) / l.blockSize, (l.height + l.blockSize - 1) / l.blockSize, .rgba16Float) else { return nil }
            pl.append(a); cl.append(b); fl.append(f)
        }
        prevLuma = pl
        curLuma = cl
        flows = fl
        guard let sm = tex(fl[0].width, fl[0].height, .rgba16Float),
              let pf = tex(lv[0].width, lv[0].height, .rg16Float) else { return nil }
        smoothedFlow = sm
        pixelFlow = pf

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary, attrs as CFDictionary, &outputPool)
        if outputPool == nil { return nil }
    }

    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([EnhancedFrame]?) -> Void) {
        guard count == self.count, CVPixelBufferGetWidth(current) == width, CVPixelBufferGetHeight(current) == height,
              let pool = outputPool, let cb = queue.makeCommandBuffer() else {
            completion(nil)
            return
        }
        var keep: [AnyObject] = [previous, current]

        // The previous "current" is this call's "previous": reuse its RGB conversion and luma pyramid.
        let reusePrevious = lastCurrent.map { $0 === previous } ?? false
        if reusePrevious {
            swap(&prevRGB, &curRGB)
            swap(&prevLuma, &curLuma)
        } else {
            guard let k = images.encodeConversion(previous, into: prevRGB, commandBuffer: cb) else { completion(nil); return }
            keep += k
        }
        guard let k2 = images.encodeConversion(current, into: curRGB, commandBuffer: cb) else {
            lastCurrent = nil
            completion(nil)
            return
        }
        keep += k2
        lastCurrent = current

        guard let enc = cb.makeComputeCommandEncoder() else { completion(nil); return }
        // 1. Luma pyramids (only the new frame's when the previous one is reused).
        for (rgb, pyr) in reusePrevious ? [(curRGB, curLuma)] : [(prevRGB, prevLuma), (curRGB, curLuma)] {
            enc.setComputePipelineState(lumaPipeline)
            enc.setTexture(rgb, index: 0)
            enc.setTexture(pyr[0], index: 1)
            dispatch(enc, lumaPipeline, pyr[0].width, pyr[0].height)
            for i in 1..<pyr.count {
                enc.setComputePipelineState(downPipeline)
                enc.setTexture(pyr[i - 1], index: 0)
                enc.setTexture(pyr[i], index: 1)
                dispatch(enc, downPipeline, pyr[i].width, pyr[i].height)
            }
        }
        // 2. Global camera motion: ±6 px on the 1/16 level (±96 px on screen), refined ±2 px on the 1/8 level.
        let globalLevel = levels.count - 2
        encodeGlobalSearch(enc, level: levels.count - 1, range: Self.globalCoarseRange, center: globalCoarseVector, centerScale: 0, output: globalCoarseVector)
        encodeGlobalSearch(enc, level: globalLevel, range: Self.globalFineRange, center: globalCoarseVector, centerScale: 2, output: globalVector)

        // 3. Coarse-to-fine bilateral block matching.
        for i in stride(from: levels.count - 1, through: 0, by: -1) {
            let l = levels[i]
            let flow = flows[i]
            var p = SearchParams(
                blocks: SIMD2(Int32(flow.width), Int32(flow.height)),
                blockSize: Int32(l.blockSize),
                radius: Int32(l.radius),
                lambda: 0.004,
                hasPrior: i == levels.count - 1 ? 0 : 1,
                subpixel: i == 0 ? 1 : 0,
                globalScale: exp2(Float(globalLevel - i))
            )
            enc.setComputePipelineState(searchPipeline)
            enc.setTexture(prevLuma[i], index: 0)
            enc.setTexture(curLuma[i], index: 1)
            enc.setTexture(i == levels.count - 1 ? flow : flows[i + 1], index: 2)
            enc.setTexture(flow, index: 3)
            enc.setBytes(&p, length: MemoryLayout<SearchParams>.stride, index: 0)
            enc.setBuffer(globalVector, offset: 0, index: 1)
            // One 32-lane SIMD group per block.
            enc.dispatchThreadgroups(MTLSize(width: flow.width, height: flow.height, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        }
        // 4. Vector median.
        enc.setComputePipelineState(medianPipeline)
        enc.setTexture(flows[0], index: 0)
        enc.setTexture(smoothedFlow, index: 1)
        dispatch(enc, medianPipeline, smoothedFlow.width, smoothedFlow.height)
        // 5. Per-pixel vector selection at half resolution.
        var bs = Int32(levels[0].blockSize)
        enc.setComputePipelineState(selectPipeline)
        enc.setTexture(prevLuma[0], index: 0)
        enc.setTexture(curLuma[0], index: 1)
        enc.setTexture(flows[0], index: 2)
        enc.setTexture(smoothedFlow, index: 3)
        enc.setTexture(pixelFlow, index: 4)
        enc.setBytes(&bs, length: 4, index: 0)
        dispatch(enc, selectPipeline, pixelFlow.width, pixelFlow.height)

        // 6. One composite per in-between frame.
        var outputs: [CVPixelBuffer] = []
        let flowScale = Float(width) / Float(levels[0].width)
        for i in 1...count {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb, let (outTex, outRef) = images.texture(from: pb, plane: 0, format: .bgra8Unorm) else {
                enc.endEncoding()
                completion(nil)
                return
            }
            keep.append(outRef)
            var params = SIMD4<Float>(Float(i) / Float(count + 1), flowScale, 0, 0)
            enc.setComputePipelineState(compositePipeline)
            enc.setTexture(prevRGB, index: 0)
            enc.setTexture(curRGB, index: 1)
            enc.setTexture(pixelFlow, index: 2)
            enc.setTexture(outTex, index: 3)
            enc.setBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            dispatch(enc, compositePipeline, width, height)
            outputs.append(pb)
        }
        enc.endEncoding()
        cb.addCompletedHandler { [weak self] buffer in
            _ = keep
            self?.lastGPUTime = buffer.gpuEndTime - buffer.gpuStartTime
            completion(buffer.status == .completed ? outputs.map { EnhancedFrame.pixelBuffer($0) } : nil)
        }
        cb.commit()
    }

    private func encodeGlobalSearch(_ enc: MTLComputeCommandEncoder, level: Int, range: Int32, center: MTLBuffer, centerScale: Float, output: MTLBuffer) {
        var range = range
        var scale = centerScale
        let side = Int(2 * range + 1)
        enc.setComputePipelineState(globalCostPipeline)
        enc.setTexture(prevLuma[level], index: 0)
        enc.setTexture(curLuma[level], index: 1)
        enc.setBuffer(globalCosts, offset: 0, index: 0)
        enc.setBytes(&range, length: 4, index: 1)
        enc.setBuffer(center, offset: 0, index: 2)
        enc.setBytes(&scale, length: 4, index: 3)
        enc.dispatchThreadgroups(MTLSize(width: side * side, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: min(256, globalCostPipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        enc.memoryBarrier(scope: .buffers)
        enc.setComputePipelineState(globalPickPipeline)
        enc.setBuffer(globalCosts, offset: 0, index: 0)
        enc.setBuffer(output, offset: 0, index: 1)
        enc.setBytes(&range, length: 4, index: 2)
        enc.setBuffer(center, offset: 0, index: 3)
        enc.setBytes(&scale, length: 4, index: 4)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.memoryBarrier(scope: .buffers)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ w: Int, _ h: Int) {
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float3 kLuma = float3(0.2126, 0.7152, 0.0722);

    // Full-res RGB -> half-res luma (one bilinear tap = 2x2 average).
    kernel void dsFlowLumaFromRGB(texture2d<float, access::sample> src [[texture(0)]],
                                  texture2d<float, access::write> dst [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        dst.write(float4(dot(src.sample(s, uv).rgb, kLuma)), gid);
    }

    kernel void dsFlowDown2(texture2d<float, access::sample> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        dst.write(float4(src.sample(s, uv).r), gid);
    }

    struct DSFlowParams { int2 blocks; int blockSize; int radius; float lambda; int hasPrior; int subpixel; float globalScale; };

    // Global (camera) motion on a coarse level: one threadgroup per candidate vector,
    // bilateral cost summed over the whole picture.
    kernel void dsFlowGlobalCost(texture2d<float, access::sample> prevL [[texture(0)]],
                                 texture2d<float, access::sample> curL [[texture(1)]],
                                 device float *costs [[buffer(0)]],
                                 constant int &range [[buffer(1)]],
                                 device const float2 *center [[buffer(2)]],
                                 constant float &centerScale [[buffer(3)]],
                                 uint cand [[threadgroup_position_in_grid]],
                                 uint tid [[thread_index_in_threadgroup]],
                                 uint tcount [[threads_per_threadgroup]],
                                 ushort lane [[thread_index_in_simdgroup]],
                                 ushort sg [[simdgroup_index_in_threadgroup]]) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        int side = 2 * range + 1;
        float2 c0 = center[0] * centerScale;
        float2 v = c0 + float2(float(int(cand) % side - range), float(int(cand) / side - range));
        float2 h = 0.5 * v;
        uint w = prevL.get_width(), hgt = prevL.get_height();
        // Skip a margin so that clamped borders do not bias the result.
        uint m = uint(ceil(max(abs(c0.x), abs(c0.y)) * 0.5)) + uint(range) + 1;
        uint iw = w - 2 * m, ih = hgt - 2 * m;
        float sum = 0.0;
        for (uint i = tid; i < iw * ih; i += tcount) {
            float2 q = float2(m + i % iw, m + i / iw) + 0.5;
            sum += abs(prevL.sample(ps, q - h).r - curL.sample(ps, q + h).r);
        }
        sum = simd_sum(sum);
        threadgroup float partial[32];
        if (lane == 0) partial[sg] = sum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            float total = 0.0;
            for (uint k = 0; k < (tcount + 31) / 32; k++) total += partial[k];
            costs[cand] = total / float(iw * ih);
        }
    }

    kernel void dsFlowGlobalPick(device const float *costs [[buffer(0)]],
                                 device float2 *global [[buffer(1)]],
                                 constant int &range [[buffer(2)]],
                                 device const float2 *center [[buffer(3)]],
                                 constant float &centerScale [[buffer(4)]],
                                 uint tid [[thread_position_in_grid]]) {
        if (tid != 0) return;
        int side = 2 * range + 1;
        int zero = range * side + range;
        int best = zero;
        // Prefer the search centre (no extra motion) unless another vector is clearly better.
        float bestCost = costs[zero] * 0.98;
        for (int i = 0; i < side * side; i++) {
            if (costs[i] < bestCost) { bestCost = costs[i]; best = i; }
        }
        global[0] = center[0] * centerScale + float2(float(best % side - range), float(best / side - range));
    }

    // Bilateral matching cost: prev at x - v/2 against cur at x + v/2 (mean absolute luma difference).
    static float dsFlowCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b,
                            float2 origin, int bs, float2 v) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 h = 0.5 * v;
        float sum = 0.0;
        // 8-px blocks are sampled on a 4x4 grid (every other pixel): 4x cheaper, same precision in practice.
        int stride = bs >= 8 ? 2 : 1;
        int n = 0;
        for (int y = 0; y < bs; y += stride) {
            for (int x = 0; x < bs; x += stride) {
                float2 q = origin + float2(x, y) + 0.5 + 0.5 * float(stride - 1);
                sum += abs(a.sample(ps, q - h).r - b.sample(ps, q + h).r);
                n++;
            }
        }
        return sum / float(n);
    }

    // One SIMD group (32 lanes) per block: lanes evaluate candidates in parallel, then a SIMD reduction
    // keeps the cheapest. Three stages: predictors, integer refinement, half-pixel refinement.
    static void dsFlowPick(float cost, float2 v, ushort lane, thread float &bestCost, thread float2 &best) {
        float m = simd_min(cost);
        ushort winner = simd_min(cost == m ? lane : ushort(0xFFFF));
        float2 w = simd_shuffle(v, winner);
        if (m < bestCost) { bestCost = m; best = w; }
    }

    kernel void dsFlowSearch(texture2d<float, access::sample> prevL [[texture(0)]],
                             texture2d<float, access::sample> curL [[texture(1)]],
                             texture2d<float, access::sample> prior [[texture(2)]],
                             texture2d<float, access::write> outFlow [[texture(3)]],
                             constant DSFlowParams &p [[buffer(0)]],
                             device const float2 *global [[buffer(1)]],
                             uint2 block [[threadgroup_position_in_grid]],
                             ushort lane [[thread_index_in_simdgroup]]) {
        if (int(block.x) >= p.blocks.x || int(block.y) >= p.blocks.y) return;
        constexpr sampler ls(coord::normalized, filter::linear, address::clamp_to_edge);
        constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
        float2 origin = float2(block) * float(p.blockSize);
        float2 uv = (float2(block) + 0.5) / float2(p.blocks);
        float maxV = float(max(prevL.get_width(), prevL.get_height())) * 0.25;
        const float INF = 1e9;

        // Stage 1: zero motion, global camera motion, the coarser estimate and its four neighbours.
        float2 globalV = global[0] * p.globalScale;
        float2 anchor = p.hasPrior != 0 ? float2(0.0) : globalV;
        float2 cand = float2(0.0);
        bool active = lane == 0;
        if (lane == 6) { cand = globalV; active = true; }
        if (p.hasPrior != 0) {
            float2 pt = 1.0 / float2(prior.get_width(), prior.get_height());
            anchor = prior.sample(ls, uv).xy * 2.0;
            float2 offs[4] = { float2(-pt.x, 0), float2(pt.x, 0), float2(0, -pt.y), float2(0, pt.y) };
            if (lane == 1) { cand = anchor; active = true; }
            else if (lane >= 2 && lane < 6) { cand = prior.sample(ns, uv + offs[lane - 2]).xy * 2.0; active = true; }
        }
        cand = clamp(cand, -maxV, maxV);
        float c = active ? dsFlowCost(prevL, curL, origin, p.blockSize, cand) + p.lambda * length(cand - anchor) : INF;
        float bestCost = INF;
        float2 best = float2(0.0);
        dsFlowPick(c, cand, lane, bestCost, best);

        // Stage 2: integer refinement around the winner (up to 81 offsets, 32 per pass).
        float2 center = best;
        int side = 2 * p.radius + 1;
        int total = side * side;
        for (int base = 0; base < total; base += 32) {
            int k = base + int(lane);
            float2 v = center;
            float cc = INF;
            if (k < total) {
                int dx = k % side - p.radius;
                int dy = k / side - p.radius;
                if (dx != 0 || dy != 0) {
                    v = clamp(center + float2(dx, dy), -maxV, maxV);
                    cc = dsFlowCost(prevL, curL, origin, p.blockSize, v) + p.lambda * length(v - anchor);
                }
            }
            dsFlowPick(cc, v, lane, bestCost, best);
        }

        // Stage 3: half-pixel refinement on the finest level.
        if (p.subpixel != 0) {
            center = best;
            float2 v = center;
            float cc = INF;
            if (lane < 9 && lane != 4) {
                v = center + 0.5 * float2(float(lane % 3) - 1.0, float(lane / 3) - 1.0);
                cc = dsFlowCost(prevL, curL, origin, p.blockSize, v) + p.lambda * length(v - anchor);
            }
            dsFlowPick(cc, v, lane, bestCost, best);
        }
        if (lane == 0) outFlow.write(float4(best, bestCost, 0.0), block);
    }

    // 3x3 component-wise median of the vector field.
    kernel void dsFlowMedian(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        int2 maxC = int2(src.get_width() - 1, src.get_height() - 1);
        float xs[9]; float ys[9];
        int n = 0;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 v = src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), maxC))).xy;
                xs[n] = v.x; ys[n] = v.y; n++;
            }
        }
        for (int i = 1; i < 9; i++) {
            float kx = xs[i]; int j = i - 1;
            while (j >= 0 && xs[j] > kx) { xs[j + 1] = xs[j]; j--; }
            xs[j + 1] = kx;
            float ky = ys[i]; j = i - 1;
            while (j >= 0 && ys[j] > ky) { ys[j + 1] = ys[j]; j--; }
            ys[j + 1] = ky;
        }
        dst.write(float4(xs[4], ys[4], 0.0, 0.0), gid);
    }

    // Per-pixel vector choice (half resolution): each pixel keeps, among the 4 nearest block vectors,
    // the median vector and zero motion, the one that best matches prev/cur around it.
    // Block vectors are unreliable in flat areas; this stops them from bleeding onto edges and text.
    kernel void dsFlowSelect(texture2d<float, access::sample> prevL [[texture(0)]],
                             texture2d<float, access::sample> curL [[texture(1)]],
                             texture2d<float, access::read> blockFlow [[texture(2)]],
                             texture2d<float, access::read> medianFlow [[texture(3)]],
                             texture2d<float, access::write> outFlow [[texture(4)]],
                             constant int &blockSize [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outFlow.get_width() || gid.y >= outFlow.get_height()) return;
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 pos = float2(gid) + 0.5;
        // The 4 blocks whose centres surround this pixel.
        float2 bf = pos / float(blockSize) - 0.5;
        int2 b0 = int2(floor(bf));
        int2 maxB = int2(blockFlow.get_width() - 1, blockFlow.get_height() - 1);
        float2 cand[6];
        cand[0] = float2(0.0);
        cand[1] = medianFlow.read(uint2(clamp(int2(round(bf)), int2(0), maxB))).xy;
        cand[2] = blockFlow.read(uint2(clamp(b0, int2(0), maxB))).xy;
        cand[3] = blockFlow.read(uint2(clamp(b0 + int2(1, 0), int2(0), maxB))).xy;
        cand[4] = blockFlow.read(uint2(clamp(b0 + int2(0, 1), int2(0), maxB))).xy;
        cand[5] = blockFlow.read(uint2(clamp(b0 + int2(1, 1), int2(0), maxB))).xy;
        float bestCost = 1e9;
        float2 best = cand[1];
        for (int i = 0; i < 6; i++) {
            float2 h = 0.5 * cand[i];
            float c = 0.0;
            // 5-tap cross window.
            const float2 taps[5] = { float2(0, 0), float2(-1.5, 0), float2(1.5, 0), float2(0, -1.5), float2(0, 1.5) };
            for (int k = 0; k < 5; k++) {
                float2 q = pos + taps[k];
                c += abs(prevL.sample(ps, q - h).r - curL.sample(ps, q + h).r);
            }
            // Ties (flat areas) go to the smooth median vector, then to zero motion.
            c += (i == 1) ? 0.0 : 0.0012;
            if (c < bestCost) { bestCost = c; best = cand[i]; }
        }
        outFlow.write(float4(best, 0.0, 0.0), gid);
    }

    // Motion-compensated in-between frame at phase t.
    kernel void dsFlowComposite(texture2d<float, access::sample> prevRGB [[texture(0)]],
                                texture2d<float, access::sample> curRGB [[texture(1)]],
                                texture2d<float, access::sample> flow [[texture(2)]],
                                texture2d<float, access::write> outTex [[texture(3)]],
                                constant float4 &params [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        constexpr sampler nn(coord::normalized, filter::nearest, address::clamp_to_edge);
        float2 size = float2(outTex.get_width(), outTex.get_height());
        float2 pos = float2(gid) + 0.5;
        float t = params.x;
        // Per-pixel vectors (zero motion included, so the HUD and still areas stay sharp).
        float2 v = flow.sample(nn, pos / size).xy * params.y;

        float4 a = prevRGB.sample(ps, pos - t * v);
        float4 b = curRGB.sample(ps, pos + (1.0 - t) * v);
        float dm = abs(dot(a.rgb - b.rgb, kLuma));
        // The two motion samples disagree (occlusion / unreliable vector): use the nearest frame.
        float4 nearest = t < 0.5 ? a : b;
        float4 outC = mix(mix(a, b, t), nearest, smoothstep(0.08, 0.25, dm));
        outTex.write(float4(saturate(outC.rgb), 1.0), gid);
    }
    """
}

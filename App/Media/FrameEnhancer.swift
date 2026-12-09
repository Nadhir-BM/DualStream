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
        case .off: return L("Pas de passe d'agrandissement : bicubique (Catmull-Rom) directement dans la passe d'affichage, la moins coûteuse.")
        case .metalFXSpatial: return L("Agrandissement spatial MetalFX d'Apple, avec sa propre netteté. Mesuré sur M3 : moins coûteux que FSR 1 (1,7 contre 2,0 ms en 1440p), mais moins fidèle que FSR 1 et le bicubique.")
        case .fsr1: return L("Agrandissement AMD FSR 1 (EASU) + netteté adaptative (RCAS avec anti-bruit, qui n'amplifie pas les blocs de compression). Fonctionne sur tous les Mac.")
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

/// FSR 1 quality level. In a game the factor is "output resolution / render resolution"; here the
/// render resolution is the stream the console encodes, so the level also drives which stream
/// resolution DualStream asks for (in automatic quality) and how far EASU enlarges it.
public enum FSRQualityLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case ultraQuality
    case quality
    case balanced
    case performance
    case ultraPerformance

    public var id: String { rawValue }

    /// Official AMD FSR 1 scale factors (per axis). nil = enlarge straight to the output resolution.
    public var factor: Double? {
        switch self {
        case .automatic: return nil
        case .ultraQuality: return 1.3
        case .quality: return 1.5
        case .balanced: return 1.7
        case .performance: return 2.0
        case .ultraPerformance: return 3.0
        }
    }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique (vers la résolution de sortie)")
        case .ultraQuality: return L("Ultra Qualité (×1,3)")
        case .quality: return L("Qualité (×1,5)")
        case .balanced: return L("Équilibré (×1,7)")
        case .performance: return L("Performance (×2,0)")
        case .ultraPerformance: return L("Ultra Performance (×3,0)")
        }
    }
}

/// Client-side reduction of compression artifacts (ringing / mosquito noise / residual blocking).
public enum ArtifactReductionLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, low, medium, high

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivée")
        case .low: return L("Faible")
        case .medium: return L("Moyenne")
        case .high: return L("Forte")
        }
    }

    /// (range sigma of the edge-preserving filter, blend with the original).
    var parameters: SIMD2<Float> {
        switch self {
        case .off: return SIMD2(0, 0)
        case .low: return SIMD2(0.022, 0.75)
        case .medium: return SIMD2(0.032, 0.9)
        case .high: return SIMD2(0.045, 1.0)
        }
    }
}

/// Spatial noise reduction of flat areas (codec noise, grain-like shimmer), at the stream resolution.
/// Textured areas and edges are left untouched: it only acts where the neighbourhood is nearly flat.
public enum DenoiseLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, low, medium, high

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivé")
        case .low: return L("Léger")
        case .medium: return L("Moyen")
        case .high: return L("Fort")
        }
    }

    /// (range sigma, blend with the original) of the flat-area smoothing.
    var parameters: SIMD2<Float> {
        switch self {
        case .off: return SIMD2(0, 0)
        case .low: return SIMD2(0.020, 0.6)
        case .medium: return SIMD2(0.028, 0.8)
        case .high: return SIMD2(0.036, 1.0)
        }
    }
}

/// "2560×1440" (pixel sizes are not localised numbers: no thousands separator).
public func pixelSize(_ width: Int, _ height: Int) -> String { "\(width)×\(height)" }

/// Local output (render) resolution: the size the picture is rendered at on the Mac (by the GPU upscaler),
/// never the stream's (the console encodes 360p–1080p). The picture keeps its 16:9 shape: in a 16:10 output
/// such as 2560×1600 it occupies 2560×1440, the rest being the black bars of the screen.
public enum OutputResolution: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The recommendation for this Mac and screen (see `VideoQualityAdvisor`).
    case automatic
    /// The window's own pixel size.
    case native
    case p720, p1080, p1440
    case w2560x1600 = "2560x1600"
    case w2880x1800 = "2880x1800"
    case w3200x1800 = "3200x1800"
    case p2160

    public var id: String { rawValue }

    /// Every fixed preset, smallest first.
    public static let presets: [OutputResolution] = [.p720, .p1080, .p1440, .w2560x1600, .w2880x1800, .w3200x1800, .p2160]

    /// Pixel size of the output (nil for automatic / native, which depend on the Mac and the window).
    public var size: (width: Int, height: Int)? {
        switch self {
        case .automatic, .native: return nil
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        case .p1440: return (2560, 1440)
        case .w2560x1600: return (2560, 1600)
        case .w2880x1800: return (2880, 1800)
        case .w3200x1800: return (3200, 1800)
        case .p2160: return (3840, 2160)
        }
    }

    /// Size of a 16:9 picture fitted in this output.
    public var pictureSize: (width: Int, height: Int)? {
        guard let s = size else { return nil }
        let h = min(Double(s.height), Double(s.width) * 9 / 16)
        return (Int((h * 16 / 9).rounded()), Int(h.rounded()))
    }

    /// True for 16:10 outputs (MacBook-style screens).
    public var isSixteenByTen: Bool {
        guard let s = size else { return false }
        return abs(Double(s.width) / Double(s.height) - 1.6) < 0.01
    }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique (recommandée pour ce Mac)")
        case .native: return L("Native de l'écran")
        case .p720: return "1280×720 (720p)"
        case .p1080: return "1920×1080 (1080p)"
        case .p1440: return "2560×1440 (1440p)"
        case .w2560x1600: return "2560×1600 (16:10)"
        case .w2880x1800: return "2880×1800 (16:10)"
        case .w3200x1800: return "3200×1800"
        case .p2160: return "3840×2160 (4K)"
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
    public var fsrLevel: FSRQualityLevel = .automatic
    public var artifactReduction: ArtifactReductionLevel = .off
    /// Temporal stabilisation of noise / shimmering (no extra frame of latency: uses the previous frame only).
    public var temporalDenoise: Bool = false
    /// Spatial denoise of flat areas (fused with the conversion and the artifact reduction).
    public var denoise: DenoiseLevel = .off
    /// Local render size cap, in pixels (0 = the window's pixel size). The picture is fitted inside, keeping
    /// its aspect ratio, and never rendered larger than it is shown.
    public var outputWidth: Int = 0
    public var outputHeight: Int = 0

    public init(upscaler: VideoUpscaler = .off, frameGeneration: FrameGenerationMode = .off, targetDisplayFPS: Int = 0, sharpness: Float = 0.8, strongPacing: Bool = true) {
        self.upscaler = upscaler
        self.frameGeneration = frameGeneration
        self.targetDisplayFPS = targetDisplayFPS
        self.sharpness = sharpness
        self.strongPacing = strongPacing
    }

    /// Displayed frames per received frame, bounded by the technology and by the screen.
    public func frameMultiplier(streamFPS: Int, screenMaxFPS: Int) -> Int {
        guard frameGeneration != .off, streamFPS > 0 else { return 1 }
        let target = targetDisplayFPS > 0 ? min(targetDisplayFPS, screenMaxFPS) : screenMaxFPS
        let wanted = Int((Double(target) / Double(streamFPS)).rounded(.down))
        // Generating more than one frame costs ~3-6 ms per frame: only worth it when frames are 33 ms apart.
        let techCap = streamFPS >= 50 ? 2 : frameGeneration.maxMultiplier
        return max(1, min(wanted, techCap))
    }

    /// Size the upscaler renders at, for a `source` stream shown in a `viewport` (both in pixels).
    /// The viewport is fitted inside the output-resolution box (aspect ratio kept, never enlarged) and,
    /// when a FSR level is chosen, bounded by source × factor.
    public func upscaleTarget(source: (Int, Int), viewport: (Int, Int)) -> (Int, Int) {
        var w = Double(viewport.0), h = Double(viewport.1)
        if outputHeight > 0 {
            let boxW = outputWidth > 0 ? Double(outputWidth) : .greatestFiniteMagnitude
            let k = min(1, boxW / max(w, 1), Double(outputHeight) / max(h, 1))
            w *= k; h *= k
        }
        if upscaler == .fsr1, let f = fsrLevel.factor {
            let maxW = Double(source.0) * f, maxH = Double(source.1) * f
            let k = min(1, maxW / max(w, 1), maxH / max(h, 1))
            w *= k; h *= k
        }
        return (max(1, Int(w.rounded())), max(1, Int(h.rounded())))
    }
}

// MARK: - Colour description of a decoded frame

/// How the decoded YCbCr samples must be turned into RGB (read from the bitstream's VUI via the
/// pixel-buffer attachments; BT.709 limited range when the stream does not say).
public struct YCbCrDescription: Equatable, Sendable {
    public enum Matrix: String, Sendable { case bt601 = "BT.601", bt709 = "BT.709", bt2020 = "BT.2020" }
    public var matrix: Matrix = .bt709
    public var fullRange = false
    public var bitDepth = 8
    /// Chroma sample position: true = left (MPEG-2 / H.264 / HEVC default), false = centre.
    public var chromaLeftSited = true

    public var summary: String {
        "\(matrix.rawValue) • \(fullRange ? L("plage complète") : L("plage limitée")) • \(bitDepth) bits"
    }

    public static func of(_ pixelBuffer: CVPixelBuffer) -> YCbCrDescription {
        var d = YCbCrDescription()
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: d.fullRange = true
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: d.bitDepth = 10
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: d.bitDepth = 10; d.fullRange = true
        default: break
        }
        if let m = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            if m == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) || m == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String) {
                d.matrix = .bt601
            } else if m == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                d.matrix = .bt2020
            }
        }
        if let loc = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String {
            d.chromaLeftSited = loc != (kCVImageBufferChromaLocation_Center as String)
        }
        return d
    }

    /// Kernel constants: code scale + offsets/ranges, chroma siting shift, matrix coefficients.
    fileprivate var shaderParams: YUVShaderParams {
        let (kr, kb): (Float, Float)
        switch matrix {
        case .bt601: (kr, kb) = (0.299, 0.114)
        case .bt709: (kr, kb) = (0.2126, 0.0722)
        case .bt2020: (kr, kb) = (0.2627, 0.0593)
        }
        let kg = 1 - kr - kb
        let tenBit = bitDepth > 8
        // Texture values are normalised: 8-bit plane → code/255, 10-bit in a 16-bit container → code·64/65535.
        let codeScale: Float = tenBit ? 65535.0 / 64.0 : 255.0
        let maxCode: Float = tenBit ? 1023 : 255
        let yOff: Float = fullRange ? 0 : (tenBit ? 64 : 16)
        let yRange: Float = fullRange ? maxCode : (tenBit ? 876 : 219)
        let cOff: Float = tenBit ? 512 : 128
        let cRange: Float = fullRange ? maxCode : (tenBit ? 896 : 224)
        return YUVShaderParams(
            code: SIMD4(codeScale, yOff, yRange, 0),
            chroma: SIMD4(cOff, cRange, chromaLeftSited ? 0 : 0.25, 0.25),
            matrix: SIMD4(2 * (1 - kr), 2 * kb * (1 - kb) / kg, 2 * kr * (1 - kr) / kg, 2 * (1 - kb))
        )
    }
}

fileprivate struct YUVShaderParams {
    var code: SIMD4<Float>
    var chroma: SIMD4<Float>
    var matrix: SIMD4<Float>
}

/// Final-draw resampling filter.
public enum DrawFilter: UInt32, Sendable { case nearest = 0, bilinear = 1, catmullRom = 2 }

// MARK: - Metal image pipeline (conversion, artifact reduction, FSR 1, MetalFX spatial, final draw)

/// Shared GPU helpers. All methods encode into a caller-provided command buffer.
public final class MetalImagePipeline: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let drawablePixelFormat: MTLPixelFormat
    private let textureCache: CVMetalTextureCache
    private let yuvPipeline: MTLComputePipelineState
    /// Conversion + artifact reduction + denoise in one pass (threadgroup tile, no intermediate texture).
    private let yuvFilteredPipeline: MTLComputePipelineState
    private let bgraPipeline: MTLComputePipelineState
    private let easuPipeline: MTLComputePipelineState
    private let deringPipeline: MTLComputePipelineState
    private let temporalPipeline: MTLComputePipelineState
    private let drawPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState

    /// MetalFX spatial scaling is available on this GPU (falls back to FSR 1 otherwise).
    public let supportsMetalFXSpatial: Bool
    private var spatialScaler: MTLFXSpatialScaler?
    private var spatialKey: (Int, Int, Int, Int) = (0, 0, 0, 0)

    private struct ScratchKey: Hashable { let slot: Int; let width: Int; let height: Int; let format: UInt; let usage: UInt }
    private var scratchTextures: [ScratchKey: MTLTexture] = [:]
    private enum Slot: Int { case easu, mfx, dering, temporalA, temporalB }

    /// Temporal history (ping-pong): `historyIsA` = the last output lives in temporalA.
    private var historyValid = false
    private var historyIsA = false
    private var framesSinceFlush = 0

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice(), drawablePixelFormat: MTLPixelFormat = .bgr10a2Unorm) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil) else { return nil }
        func compute(_ name: String) -> MTLComputePipelineState? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        guard let yuv = compute("dsYUVToRGB"),
              let yuvFiltered = compute("dsYUVToRGBFiltered"),
              let bgra = compute("dsCopyRGB"),
              let easu = compute("dsFsrEasu"),
              let dering = compute("dsDering"),
              let temporal = compute("dsTemporal"),
              let vfn = library.makeFunction(name: "dsFullscreenVertex"),
              let ffn = library.makeFunction(name: "dsFullscreenFragment") else {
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
        self.drawablePixelFormat = drawablePixelFormat
        self.textureCache = cache
        self.yuvPipeline = yuv
        self.yuvFilteredPipeline = yuvFiltered
        self.bgraPipeline = bgra
        self.easuPipeline = easu
        self.deringPipeline = dering
        self.temporalPipeline = temporal
        self.drawPipeline = draw
        self.linearSampler = sampler
        self.supportsMetalFXSpatial = MTLFXSpatialScalerDescriptor.supportsDevice(device)
    }

    /// Wraps one plane of a pixel buffer as a Metal texture (zero copy through the texture cache).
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

    /// Reused intermediate texture (allocated only when the size changes; no per-frame allocation).
    private func scratch(_ slot: Slot, width: Int, height: Int, format: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
        let key = ScratchKey(slot: slot.rawValue, width: width, height: height, format: format.rawValue, usage: usage.rawValue)
        if let t = scratchTextures[key] { return t }
        for k in scratchTextures.keys where k.slot == slot.rawValue { scratchTextures[k] = nil }
        let t = makeTexture(width: width, height: height, format: format, usage: usage)
        scratchTextures[key] = t
        return t
    }

    /// Frees every intermediate texture (FSR, MetalFX, filters, temporal history), the MetalFX scaler
    /// and the CoreVideo texture cache. Compiled pipelines are kept, so the next session starts without
    /// recompiling shaders. Must not run while a frame is being encoded (the presenter serialises it).
    public func releaseIntermediateTextures() {
        scratchTextures.removeAll()
        spatialScaler = nil
        spatialKey = (0, 0, 0, 0)
        historyValid = false
        framesSinceFlush = 0
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    /// GPU memory held by the intermediate textures, in bytes (diagnostics and tests).
    public var intermediateTextureBytes: Int {
        scratchTextures.values.reduce(0) { $0 + $1.allocatedSize }
    }

    /// Releases CoreVideo textures the cache no longer needs (call once per presented source frame).
    public func flushTextureCacheIfNeeded() {
        framesSinceFlush += 1
        if framesSinceFlush >= 120 {
            framesSinceFlush = 0
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    /// Parameters of the fused artifact-reduction / denoise filter: (range sigma, amount near strong edges,
    /// amount in flat areas, 0). Artifact reduction alone reproduces the former separate pass exactly
    /// (flat areas at 55 % of the edge amount); denoise only raises the flat-area amount.
    static func filterParameters(artifacts: ArtifactReductionLevel, denoise: DenoiseLevel) -> SIMD4<Float>? {
        guard artifacts != .off || denoise != .off else { return nil }
        let a = artifacts.parameters, d = denoise.parameters
        return SIMD4(max(a.x, d.x), a.y, max(0.55 * a.y, d.y), 0)
    }

    /// Converts a decoded frame (NV12 4:2:0 8/10-bit, any matrix/range, or BGRA) into an RGBA16F working
    /// texture of the same size, applying artifact reduction and denoise in the same pass when asked.
    /// Returns the CoreVideo objects that must stay alive until the GPU is done.
    public func encodeConversion(_ pixelBuffer: CVPixelBuffer, into out: MTLTexture,
                                 artifacts: ArtifactReductionLevel = .off, denoise: DenoiseLevel = .off,
                                 commandBuffer: MTLCommandBuffer) -> [AnyObject]? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let filter = Self.filterParameters(artifacts: artifacts, denoise: denoise)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            let tenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            guard let (y, yRef) = texture(from: pixelBuffer, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm),
                  let (c, cRef) = texture(from: pixelBuffer, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
            var params = YCbCrDescription.of(pixelBuffer).shaderParams
            enc.setTexture(y, index: 0)
            enc.setTexture(c, index: 1)
            enc.setTexture(out, index: 2)
            enc.setBytes(&params, length: MemoryLayout<YUVShaderParams>.stride, index: 0)
            enc.setSamplerState(linearSampler, index: 0)
            if var f = filter, yuvFilteredPipeline.maxTotalThreadsPerThreadgroup >= 256 {
                // 16×16 threads per group: each group converts its tile plus a 2-pixel apron into threadgroup
                // memory once, then filters from there (no intermediate texture, no second pass).
                enc.setComputePipelineState(yuvFilteredPipeline)
                enc.setBytes(&f, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
                let groups = MTLSize(width: (out.width + 15) / 16, height: (out.height + 15) / 16, depth: 1)
                enc.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            } else if var f = filter, let staging = scratch(.dering, width: out.width, height: out.height) {
                // GPU that cannot run 256 threads of the fused kernel: same filter as a second pass.
                enc.setComputePipelineState(yuvPipeline)
                enc.setTexture(staging, index: 2)
                dispatch(enc, pipeline: yuvPipeline, width: out.width, height: out.height)
                enc.setComputePipelineState(deringPipeline)
                enc.setTexture(staging, index: 0)
                enc.setTexture(out, index: 1)
                enc.setBytes(&f, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                dispatch(enc, pipeline: deringPipeline, width: out.width, height: out.height)
            } else {
                enc.setComputePipelineState(yuvPipeline)
                dispatch(enc, pipeline: yuvPipeline, width: out.width, height: out.height)
            }
            enc.endEncoding()
            return [yRef, cRef]
        case kCVPixelFormatType_32BGRA:
            // Software-decoded frames only (rare): the filter runs as a second pass here.
            guard let (t, ref) = texture(from: pixelBuffer, plane: 0, format: .bgra8Unorm),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
            let staging = filter == nil ? nil : scratch(.dering, width: out.width, height: out.height)
            enc.setComputePipelineState(bgraPipeline)
            enc.setTexture(t, index: 0)
            enc.setTexture(staging ?? out, index: 1)
            enc.setSamplerState(linearSampler, index: 0)
            dispatch(enc, pipeline: bgraPipeline, width: out.width, height: out.height)
            if var f = filter, let staging {
                enc.setComputePipelineState(deringPipeline)
                enc.setTexture(staging, index: 0)
                enc.setTexture(out, index: 1)
                enc.setBytes(&f, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                dispatch(enc, pipeline: deringPipeline, width: out.width, height: out.height)
            }
            enc.endEncoding()
            return [ref]
        default:
            return nil
        }
    }

    /// Separate artifact-reduction / denoise pass on an RGB texture (the BGRA path; also lets the tests check
    /// that the fused kernel gives the same result).
    func encodeSeparateFilter(_ source: MTLTexture, into out: MTLTexture, artifacts: ArtifactReductionLevel,
                              denoise: DenoiseLevel, commandBuffer: MTLCommandBuffer) {
        guard var f = Self.filterParameters(artifacts: artifacts, denoise: denoise),
              let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(deringPipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(out, index: 1)
        enc.setBytes(&f, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        dispatch(enc, pipeline: deringPipeline, width: out.width, height: out.height)
        enc.endEncoding()
    }

    /// Temporal stabilisation: blends with the previous output where the picture is static, with a
    /// neighbourhood clamp so moving edges never ghost. Uses only past frames (no added latency).
    public func encodeTemporalDenoise(_ source: MTLTexture, commandBuffer: MTLCommandBuffer) -> MTLTexture {
        guard let a = scratch(.temporalA, width: source.width, height: source.height),
              let b = scratch(.temporalB, width: source.width, height: source.height),
              let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
        let history = historyIsA ? a : b
        let out = historyIsA ? b : a
        var strength: Float = historyValid ? 0.55 : 0
        enc.setComputePipelineState(temporalPipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(history, index: 1)
        enc.setTexture(out, index: 2)
        enc.setBytes(&strength, length: 4, index: 0)
        dispatch(enc, pipeline: temporalPipeline, width: source.width, height: source.height)
        enc.endEncoding()
        historyIsA.toggle()
        historyValid = true
        return out
    }

    /// Forgets the temporal history (new stream, resolution change, filter switched off).
    public func resetTemporalHistory() {
        historyValid = false
    }

    /// Upscales `source` to `width`×`height` with the chosen technology. Returns the texture to display.
    /// FSR 1 runs EASU only here: its RCAS sharpening is fused into the final draw (`encodeDraw`), which
    /// saves a full-resolution write and read per frame. Upscalers are never chained.
    public func encodeUpscale(
        _ source: MTLTexture,
        upscaler: VideoUpscaler,
        width: Int,
        height: Int,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture {
        // Only worth it when actually enlarging the picture.
        guard upscaler != .off, width > source.width || height > source.height, width > 0, height > 0 else {
            return source
        }
        let useFSR = upscaler == .fsr1 || !supportsMetalFXSpatial
        if useFSR {
            guard let easuOut = scratch(.easu, width: width, height: height),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
            var p = SIMD4<Float>(Float(source.width), Float(source.height), Float(width), Float(height))
            enc.setComputePipelineState(easuPipeline)
            enc.setTexture(source, index: 0)
            enc.setTexture(easuOut, index: 1)
            enc.setBytes(&p, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            dispatch(enc, pipeline: easuPipeline, width: width, height: height)
            enc.endEncoding()
            return easuOut
        }
        let key = (source.width, source.height, width, height)
        if spatialScaler == nil || spatialKey != key {
            let d = MTLFXSpatialScalerDescriptor()
            d.colorTextureFormat = .rgba16Float
            d.outputTextureFormat = .rgba16Float
            d.inputWidth = source.width
            d.inputHeight = source.height
            d.outputWidth = width
            d.outputHeight = height
            // Our frames are gamma-encoded (perceptual), as MetalFX expects in this mode.
            d.colorProcessingMode = .perceptual
            spatialScaler = d.makeSpatialScaler(device: device)
            spatialKey = key
        }
        guard let scaler = spatialScaler,
              let out = scratch(.mfx, width: width, height: height, usage: scaler.outputTextureUsage.union([.shaderRead, .renderTarget])) else {
            return source
        }
        scaler.colorTexture = source
        scaler.outputTexture = out
        scaler.inputContentWidth = source.width
        scaler.inputContentHeight = source.height
        scaler.encode(commandBuffer: commandBuffer)
        return out
    }

    /// Draws `texture` into `target` inside `viewport` (letterboxing done by the caller's viewport), clearing to black.
    /// The filter resamples to the viewport (Catmull-Rom when enlarging). `sharpness` (0 = off) applies
    /// RCAS contrast-adaptive sharpening in the same pass: on exact texels when the sizes match, on the
    /// resampled value otherwise. Its limiter keeps every pixel inside its neighbours' range (no halos) and its
    /// noise term holds back on isolated pixels (codec noise). Dithering hides banding on 8/10-bit outputs.
    public func encodeDraw(_ texture: MTLTexture, to target: MTLTexture, viewport: MTLViewport, sharpness: Float = 0,
                           commandBuffer: MTLCommandBuffer, filter: DrawFilter? = nil) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        let exact = abs(viewport.width - Double(texture.width)) < 0.5 && abs(viewport.height - Double(texture.height)) < 0.5
        let enlarging = viewport.width > Double(texture.width) + 0.5 || viewport.height > Double(texture.height) + 0.5
        let mode = filter ?? (exact ? .nearest : (enlarging ? .catmullRom : .bilinear))
        let ditherLevels: Float = target.pixelFormat == .bgr10a2Unorm || target.pixelFormat == .rgb10a2Unorm ? 1023 : 255
        var params = SIMD4<Float>(Float(mode.rawValue), 1 / ditherLevels, Float(texture.width), Float(texture.height))
        // Sharpness in [0,1] -> RCAS strength (FSR convention: 0 stop = sharpest, 2 stops = soft).
        let s = max(0, min(1, sharpness))
        var sharp = SIMD4<Float>(s > 0.001 ? exp2(-(1.0 - s) * 2.0) : 0, 0, 0, 0)
        enc.setRenderPipelineState(drawPipeline)
        enc.setViewport(viewport)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.setFragmentBytes(&sharp, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// GPU work for one new source frame, before the final draw: conversion (with fused artifact reduction /
    /// denoise), optional temporal filter, upscale. Returns the texture to draw and the objects that must stay
    /// alive until the command buffer completes.
    public func encodeProcess(_ pixelBuffer: CVPixelBuffer, working: MTLTexture, settings s: FrameEnhancementSettings,
                              viewportSize: (Int, Int), isSource: Bool, commandBuffer cb: MTLCommandBuffer) -> (MTLTexture, [AnyObject])? {
        guard let keep = encodeConversion(pixelBuffer, into: working, artifacts: s.artifactReduction, denoise: s.denoise, commandBuffer: cb) else {
            return nil
        }
        var image: MTLTexture = working
        // Temporal filtering only on decoded frames: interpolated frames would feed it twice.
        let temporal = s.temporalDenoise && s.frameGeneration == .off
        if temporal && isSource {
            image = encodeTemporalDenoise(image, commandBuffer: cb)
        } else if !temporal {
            resetTemporalHistory()
        }
        let up = s.upscaleTarget(source: (working.width, working.height), viewport: viewportSize)
        let display = encodeUpscale(image, upscaler: s.upscaler, width: up.0, height: up.1, commandBuffer: cb)
        flushTextureCacheIfNeeded()
        return (display, keep + [pixelBuffer])
    }

    /// Whole chain for one frame into `drawable` (benchmarks and tests; the presenter keeps the processed
    /// texture between the two halves, so a repeated refresh only redraws).
    public func encodeFrame(_ pixelBuffer: CVPixelBuffer, working: MTLTexture, settings s: FrameEnhancementSettings,
                            viewport: MTLViewport, drawable: MTLTexture, isSource: Bool, commandBuffer cb: MTLCommandBuffer) -> [AnyObject]? {
        let size = (Int(viewport.width.rounded()), Int(viewport.height.rounded()))
        guard let (display, keep) = encodeProcess(pixelBuffer, working: working, settings: s, viewportSize: size,
                                                  isSource: isSource, commandBuffer: cb) else { return nil }
        encodeDraw(display, to: drawable, viewport: viewport, sharpness: s.sharpness, commandBuffer: cb)
        return keep
    }

    /// GPU passes run per new frame with these settings (diagnostics): conversion (filters fused), optional
    /// temporal filter, optional upscaler, final draw (sharpening fused).
    public static func passCount(_ s: FrameEnhancementSettings, upscaling: Bool) -> Int {
        var n = 2
        if s.temporalDenoise && s.frameGeneration == .off { n += 1 }
        if upscaling && s.upscaler != .off { n += 1 }
        return n
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: min(h, 8), depth: 1))
    }

    // MARK: Shaders (compiled at runtime: no Metal toolchain step needed in the build)

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    static float dsLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // ---- Decoded frame -> RGB, using the stream's own matrix / range / bit depth ----
    struct DSYUVParams {
        float4 code;    // x: normalised -> code value, y: Y offset, z: Y range
        float4 chroma;  // x: C offset, y: C range, z/w: chroma siting shift (in chroma samples)
        float4 matrix;  // x: Cr->R, y: Cb->G, z: Cr->G, w: Cb->B
    };

    static float4 dsCatmullRomWeights(float t) {
        return float4(t * (-0.5 + t * (1.0 - 0.5 * t)),
                      1.0 + t * t * (-2.5 + 1.5 * t),
                      t * (0.5 + t * (2.0 - 1.5 * t)),
                      t * t * (-0.5 + 0.5 * t));
    }

    // Catmull-Rom of a 2-channel texture in 9 bilinear taps, at continuous texel index `pos`
    // (integer = texel centre), clamped to the 2x2 nearest samples (no ringing).
    static float2 dsChromaCatmullRom(texture2d<float, access::sample> tex, sampler s, float2 pos) {
        float2 size = float2(tex.get_width(), tex.get_height());
        float2 samplePos = pos + 0.5;
        float2 texPos1 = floor(samplePos - 0.5) + 0.5;
        float2 f = samplePos - texPos1;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
        float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
        float2 w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2;
        float2 t0 = (texPos1 - 1.0) / size;
        float2 t3 = (texPos1 + 2.0) / size;
        float2 t12 = (texPos1 + w2 / w12) / size;
        float2 r = float2(0.0);
        r += tex.sample(s, float2(t0.x,  t0.y)).rg  * w0.x  * w0.y;
        r += tex.sample(s, float2(t12.x, t0.y)).rg  * w12.x * w0.y;
        r += tex.sample(s, float2(t3.x,  t0.y)).rg  * w3.x  * w0.y;
        r += tex.sample(s, float2(t0.x,  t12.y)).rg * w0.x  * w12.y;
        r += tex.sample(s, float2(t12.x, t12.y)).rg * w12.x * w12.y;
        r += tex.sample(s, float2(t3.x,  t12.y)).rg * w3.x  * w12.y;
        r += tex.sample(s, float2(t0.x,  t3.y)).rg  * w0.x  * w3.y;
        r += tex.sample(s, float2(t12.x, t3.y)).rg  * w12.x * w3.y;
        r += tex.sample(s, float2(t3.x,  t3.y)).rg  * w3.x  * w3.y;
        float2 quad = (texPos1 + 0.5) / size;
        float4 gx = tex.gather(s, quad, int2(0), component::x);
        float4 gy = tex.gather(s, quad, int2(0), component::y);
        float2 mn = float2(min(min(gx.x, gx.y), min(gx.z, gx.w)), min(min(gy.x, gy.y), min(gy.z, gy.w)));
        float2 mx = float2(max(max(gx.x, gx.y), max(gx.z, gx.w)), max(max(gy.x, gy.y), max(gy.z, gy.w)));
        return clamp(r, mn, mx);
    }

    static float3 dsConvertAt(texture2d<float, access::read> lumaTex, texture2d<float, access::sample> chromaTex,
                              constant DSYUVParams &p, sampler s, uint2 lp) {
        float y = (lumaTex.read(lp).r * p.code.x - p.code.y) / p.code.z;
        // 4:2:0 chroma upsampling at the true sample position (siting from the stream).
        float2 cpos = float2(lp) * 0.5 - p.chroma.zw;
        float2 c = (dsChromaCatmullRom(chromaTex, s, cpos) * p.code.x - p.chroma.x) / p.chroma.y;
        float3 rgb = float3(y + p.matrix.x * c.y,
                            y - p.matrix.y * c.x - p.matrix.z * c.y,
                            y + p.matrix.w * c.x);
        return saturate(rgb);
    }

    kernel void dsYUVToRGB(texture2d<float, access::read> lumaTex [[texture(0)]],
                           texture2d<float, access::sample> chromaTex [[texture(1)]],
                           texture2d<float, access::write> outTex [[texture(2)]],
                           constant DSYUVParams &p [[buffer(0)]],
                           sampler s [[sampler(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        uint2 lp = min(gid, uint2(lumaTex.get_width() - 1, lumaTex.get_height() - 1));
        outTex.write(float4(dsConvertAt(lumaTex, chromaTex, p, s, lp), 1.0), gid);
    }

    // ---- Compression artifact reduction + flat-area denoise (shared by the fused and separate kernels) ----
    // 5x5 bilateral filter: small differences (codec noise around edges, block steps in gradients, noise in
    // flat areas) are averaged, large ones (real edges, textures) keep a weight ~0 and stay intact. It only
    // acts where codec noise is what we see: a flat neighbourhood, or a flat side next to a strong edge
    // (ringing / mosquito noise). Textured areas are left untouched.
    // f.x: range sigma, f.y: amount next to strong edges (artifacts), f.z: amount in flat areas (denoise).
    #define DS_FILTER_BODY(FETCH) \
        float inv2s2 = 1.0 / (2.0 * f.x * f.x); \
        float3 acc = float3(0.0); float wsum = 0.0; \
        float mn3 = 1e9, mx3 = -1e9, mn5 = 1e9, mx5 = -1e9; \
        for (int dy = -2; dy <= 2; dy++) { \
            for (int dx = -2; dx <= 2; dx++) { \
                float3 sv = FETCH(dx, dy); \
                float l = dsLuma(sv); \
                mn5 = min(mn5, l); mx5 = max(mx5, l); \
                if (abs(dx) <= 1 && abs(dy) <= 1) { mn3 = min(mn3, l); mx3 = max(mx3, l); } \
                float3 d = sv - c; \
                float dr = dot(d * d, float3(0.3, 0.55, 0.15)); \
                float w = exp(-float(dx * dx + dy * dy) * 0.2222) * exp(-dr * inv2s2); \
                acc += sv * w; wsum += w; \
            } \
        } \
        float selfFlat = 1.0 - smoothstep(0.03, 0.09, mx3 - mn3); \
        float edgeNear = smoothstep(0.10, 0.25, mx5 - mn5); \
        float amount = selfFlat * mix(f.z, f.y, edgeNear); \
        float3 filtered = mix(c, acc / wsum, amount);

    // Conversion + artifact reduction + denoise in one pass. Each 16x16 threadgroup converts its tile plus a
    // 2-pixel apron (20x20) into threadgroup memory once, then filters from there: no intermediate texture,
    // no second read/write of the frame.
    kernel void dsYUVToRGBFiltered(texture2d<float, access::read> lumaTex [[texture(0)]],
                                   texture2d<float, access::sample> chromaTex [[texture(1)]],
                                   texture2d<float, access::write> outTex [[texture(2)]],
                                   constant DSYUVParams &p [[buffer(0)]],
                                   constant float4 &f [[buffer(1)]],
                                   sampler s [[sampler(0)]],
                                   uint2 tgid [[threadgroup_position_in_grid]],
                                   uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float4 tile[400];
        int2 maxP = int2(lumaTex.get_width() - 1, lumaTex.get_height() - 1);
        int2 origin = int2(tgid) * 16 - 2;
        for (uint i = tid.y * 16 + tid.x; i < 400u; i += 256u) {
            int2 tp = origin + int2(int(i % 20u), int(i / 20u));
            tile[i] = float4(dsConvertAt(lumaTex, chromaTex, p, s, uint2(clamp(tp, int2(0), maxP))), 1.0);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint2 gid = tgid * 16 + tid;
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int2 t0 = int2(tid) + 2;
        float3 c = tile[t0.y * 20 + t0.x].rgb;
        #define DS_TILE_FETCH(dx, dy) tile[(t0.y + (dy)) * 20 + t0.x + (dx)].rgb
        DS_FILTER_BODY(DS_TILE_FETCH)
        outTex.write(float4(filtered, 1.0), gid);
    }

    kernel void dsCopyRGB(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::write> outTex [[texture(1)]],
                          sampler s [[sampler(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float2 uv = (float2(gid) + 0.5) / float2(outTex.get_width(), outTex.get_height());
        outTex.write(float4(src.sample(s, uv).rgb, 1.0), gid);
    }

    // Separate artifact-reduction pass (software-decoded BGRA frames only).
    kernel void dsDering(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant float4 &f [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int2 sz = int2(src.get_width(), src.get_height());
        if (int(gid.x) >= sz.x || int(gid.y) >= sz.y) return;
        int2 m = sz - 1;
        float3 c = src.read(gid).rgb;
        #define DS_TEX_FETCH(dx, dy) src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m))).rgb
        DS_FILTER_BODY(DS_TEX_FETCH)
        dst.write(float4(filtered, 1.0), gid);
    }

    // ---- Temporal stabilisation (anti-shimmer / temporal denoise, past frames only) ----
    kernel void dsTemporal(texture2d<float, access::read> cur [[texture(0)]],
                           texture2d<float, access::read> hist [[texture(1)]],
                           texture2d<float, access::write> dst [[texture(2)]],
                           constant float &strength [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int2 sz = int2(cur.get_width(), cur.get_height());
        if (int(gid.x) >= sz.x || int(gid.y) >= sz.y) return;
        int2 m = sz - 1;
        float3 c = cur.read(gid).rgb;
        if (strength <= 0.0) { dst.write(float4(c, 1.0), gid); return; }
        float3 mn = c, mx = c;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float3 s = cur.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m))).rgb;
                mn = min(mn, s); mx = max(mx, s);
            }
        }
        float3 h = hist.read(gid).rgb;
        // Large change = motion or scene cut: trust the current frame. Textured areas are skipped too:
        // there a sub-pixel move would blur real detail, while flat areas are where codec noise shimmers.
        float diff = abs(dsLuma(h) - dsLuma(c));
        float texture = smoothstep(0.06, 0.16, dsLuma(mx) - dsLuma(mn));
        float w = strength * (1.0 - smoothstep(0.008, 0.04, diff)) * (1.0 - texture);
        float3 hc = clamp(h, mn, mx);
        dst.write(float4(mix(c, hc, w), 1.0), gid);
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

    // ---- AMD FSR 1.0 — RCAS (robust contrast-adaptive sharpening) with FSR_RCAS_DENOISE ----
    // Used inside the final draw. b/d/f/h: up/left/right/down neighbours, e: centre. The result is clamped to
    // the range of those five taps (no halo, no overshoot); the denoise term lowers sharpening where the centre
    // is noise rather than an edge, so macroblocks and mosquito noise are not amplified.
    static float3 dsRcas(float3 b, float3 d, float3 e, float3 f, float3 h, float sharpness) {
        float bL = fsrLuma(b), dL = fsrLuma(d), eL = fsrLuma(e), fL = fsrLuma(f), hL = fsrLuma(h);
        float nz = 0.25 * (bL + dL + fL + hL) - eL;
        float range = max(max(max(bL, dL), max(eL, fL)), hL) - min(min(min(bL, dL), min(eL, fL)), hL);
        nz = saturate(abs(nz) / max(range, 1e-5));
        nz = -0.5 * nz + 1.0;
        float3 mn4 = min(min(b, d), min(f, h));
        float3 mx4 = max(max(b, d), max(f, h));
        float2 peakC = float2(1.0, -4.0);
        float3 hitMin = min(mn4, e) / max(4.0 * mx4, 1e-5);
        float3 hitMax = (peakC.x - max(mx4, e)) / min(4.0 * mn4 + peakC.y, -1e-5);
        float3 lobeRGB = max(-hitMin, hitMax);
        float lobe = max(-(0.25 - 1.0 / 16.0), min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * sharpness;
        lobe *= nz;
        float rcpL = 1.0 / (4.0 * lobe + 1.0);
        float3 pix = (lobe * b + lobe * d + lobe * h + lobe * f + e) * rcpL;
        // RCAS alone only avoids clipping; clamping to the 5-tap range also rules out any halo / overshoot.
        return clamp(pix, min(mn4, e), max(mx4, e));
    }

    // ---- Final draw: resampling to the viewport + dithering ----
    struct DSVOut { float4 pos [[position]]; float2 uv; };
    vertex DSVOut dsFullscreenVertex(uint vid [[vertex_id]]) {
        float2 pos = float2((vid << 1) & 2, vid & 2);
        DSVOut o;
        o.pos = float4(pos * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(pos.x, 1.0 - pos.y);
        return o;
    }

    // Catmull-Rom bicubic in 9 bilinear taps (sharper than bilinear when enlarging).
    static float3 dsSampleCatmullRom(texture2d<float> tex, sampler s, float2 uv, float2 size) {
        float2 samplePos = uv * size;
        float2 texPos1 = floor(samplePos - 0.5) + 0.5;
        float2 f = samplePos - texPos1;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
        float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
        float2 w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2;
        float2 offset12 = w2 / w12;
        float2 texPos0 = (texPos1 - 1.0) / size;
        float2 texPos3 = (texPos1 + 2.0) / size;
        float2 texPos12 = (texPos1 + offset12) / size;
        float3 r = float3(0.0);
        r += tex.sample(s, float2(texPos0.x,  texPos0.y)).rgb  * w0.x  * w0.y;
        r += tex.sample(s, float2(texPos12.x, texPos0.y)).rgb  * w12.x * w0.y;
        r += tex.sample(s, float2(texPos3.x,  texPos0.y)).rgb  * w3.x  * w0.y;
        r += tex.sample(s, float2(texPos0.x,  texPos12.y)).rgb * w0.x  * w12.y;
        r += tex.sample(s, float2(texPos12.x, texPos12.y)).rgb * w12.x * w12.y;
        r += tex.sample(s, float2(texPos3.x,  texPos12.y)).rgb * w3.x  * w12.y;
        r += tex.sample(s, float2(texPos0.x,  texPos3.y)).rgb  * w0.x  * w3.y;
        r += tex.sample(s, float2(texPos12.x, texPos3.y)).rgb  * w12.x * w3.y;
        r += tex.sample(s, float2(texPos3.x,  texPos3.y)).rgb  * w3.x  * w3.y;
        return r;
    }

    fragment float4 dsFullscreenFragment(DSVOut in [[stage_in]],
                                         texture2d<float> tex [[texture(0)]],
                                         sampler s [[sampler(0)]],
                                         constant float4 &p [[buffer(0)]],
                                         constant float4 &sh [[buffer(1)]]) {
        float3 c;
        uint mode = uint(p.x);
        if (mode == 0u) {
            int2 ip = int2(min(in.uv * p.zw, p.zw - 1.0));
            c = tex.read(uint2(ip)).rgb;
            if (sh.x > 0.0) {
                // 1:1 texels: exact FSR RCAS on the neighbours.
                int2 m = int2(p.zw) - 1;
                float3 b = tex.read(uint2(clamp(ip + int2(0, -1), int2(0), m))).rgb;
                float3 d = tex.read(uint2(clamp(ip + int2(-1, 0), int2(0), m))).rgb;
                float3 f = tex.read(uint2(clamp(ip + int2(1, 0), int2(0), m))).rgb;
                float3 h = tex.read(uint2(clamp(ip + int2(0, 1), int2(0), m))).rgb;
                c = dsRcas(b, d, c, f, h, sh.x);
            }
        } else {
            c = mode == 2u ? dsSampleCatmullRom(tex, s, in.uv, p.zw) : tex.sample(s, in.uv).rgb;
            if (sh.x > 0.0) {
                // Resampled: RCAS around the resampled value, neighbours one source texel away.
                float2 px = 1.0 / p.zw;
                float3 b = tex.sample(s, in.uv + float2(0.0, -px.y)).rgb;
                float3 d = tex.sample(s, in.uv + float2(-px.x, 0.0)).rgb;
                float3 f = tex.sample(s, in.uv + float2(px.x, 0.0)).rgb;
                float3 h = tex.sample(s, in.uv + float2(0.0, px.y)).rgb;
                c = dsRcas(b, d, c, f, h, sh.x);
            }
        }
        // Triangular dither of one output step: no banding in skies / gradients after quantisation.
        float2 q = in.pos.xy;
        float n1 = fract(sin(dot(q, float2(12.9898, 78.233))) * 43758.5453);
        float n2 = fract(sin(dot(q, float2(39.3468, 11.1352))) * 24634.6345);
        c += (n1 - n2) * p.y;
        return float4(saturate(c), 1.0);
    }
    """
}


// MARK: - Frame generation engines

protocol FrameGenerator: AnyObject {
    /// Produces `count` frames between `previous` and `current` (evenly spaced), or nil if it cannot.
    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([CVPixelBuffer]?) -> Void)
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

    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([CVPixelBuffer]?) -> Void) {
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
            completion(error == nil ? destBuffers : nil)
        }
    }
}

/// A frame waiting in the jitter buffer, with the time its data was complete (for latency) and whether
/// it is a decoded frame (false = interpolated by frame generation).
struct PacedFrame {
    let pixelBuffer: CVPixelBuffer
    let receivedAt: CFTimeInterval
    let isSource: Bool
}

/// Measurements of the Metal presentation path.
public struct PresenterDiagnostics: Sendable {
    /// Every new frame put on screen per second (game frames + generated ones).
    public var presentedFPS: Double = 0
    /// Frames decoded from the console stream that reached the screen, per second: the real game rate.
    public var sourcePresentedFPS: Double = 0
    /// Interpolated frames (frame generation) put on screen per second. Never part of the game rate.
    public var generatedFPS: Double = 0
    /// Frames dropped by the jitter buffer since the session started (too late, or superseded by newer content).
    public var droppedFrames = 0
    /// GPU time of one presented frame (conversion, filters, upscaling, draw), smoothed.
    public var gpuMs: Double = 0
    /// Complete frame received → frame on screen, smoothed.
    public var latencyMs: Double = 0
    public var jitterBufferMs: Double = 0
    public var sourceWidth = 0, sourceHeight = 0
    /// Size the upscaler rendered at (= source when no upscaling ran).
    public var renderWidth = 0, renderHeight = 0
    /// Pixel size of the picture on screen.
    public var outputWidth = 0, outputHeight = 0
    public var upscalerActive = false
    public var metalFXAvailable = false
    /// GPU time of frames that ran the whole chain (a redraw of the same frame only draws), smoothed.
    public var processedGPUMs: Double = 0
    /// Measured display refresh period.
    public var refreshPeriodMs: Double = 0
    /// GPU passes per new frame (conversion with fused filters, temporal, upscaler, draw with fused sharpening).
    public var passes = 0
    /// Technology that actually enlarged the last frame ("MetalFX", "FSR 1", "bicubique", "aucun").
    public var upscalerName = ""
}

// MARK: - Frame pacing

/// Schedules frames on a smoothed source clock plus an adaptive playout delay, so that every frame lands
/// on a regular vsync even when packets arrive with jitter or generation time varies.
struct FramePacer<Payload> {
    struct Entry { let payload: Payload; let displayAt: CFTimeInterval }

    private(set) var queue: [Entry] = []
    /// Frames removed without being shown (superseded by newer content, overflow, or passed over at
    /// presentation time), since the last reset.
    private(set) var droppedFrames = 0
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
        droppedFrames = 0
        lastSlot = nil
        delay = 0.008
        margins.removeAll()
        groupsSinceReset = 0
        groupsSinceEvaluation = 0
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
        let waiting = queue.count
        queue.removeAll { $0.displayAt >= base + step }
        droppedFrames += waiting - queue.count
        for (i, p) in payloads.enumerated() {
            queue.append(Entry(payload: p, displayAt: base + step * Double(i + 1)))
        }
        if queue.count > 12 {
            droppedFrames += queue.count - 12
            queue.removeFirst(queue.count - 12)
        }
    }

    /// Frame to show at the presentation time `target` (nil = keep the current one).
    mutating func select(target: CFTimeInterval) -> Payload? {
        var chosen: Entry?
        var due = 0
        while let first = queue.first, first.displayAt <= target {
            chosen = first
            queue.removeFirst()
            due += 1
        }
        guard let chosen else { return nil }
        // Several frames due at one refresh: only the newest is shown, the others are lost.
        droppedFrames += due - 1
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
    private var _settings = FrameEnhancementSettings()
    public var settings: FrameEnhancementSettings {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return _settings
    }
    private var _displayMode: VideoDisplayMode = .fit
    public var displayMode: VideoDisplayMode {
        get { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return _displayMode }
        set {
            os_unfair_lock_lock(lock)
            let changed = (_displayMode != newValue)
            _displayMode = newValue
            if changed { needsRedraw = true }
            os_unfair_lock_unlock(lock)
        }
    }

    /// Heap-allocated so its address is stable (a Swift `var` passed with `&` may be a temporary copy).
    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()
    private weak var layer: CAMetalLayer?
    private var displayLink: CAMetalDisplayLink?
    private var linkThread: Thread?
    private var linkRunLoop: CFRunLoop?

    private var pacer = FramePacer<PacedFrame>(nominalInterval: 1.0 / 60.0)
    private var lastShown: PacedFrame?
    /// Last source frame processed (conversion + filters + upscale) and its result: a redraw of the
    /// same frame (resize, repeated refresh) reuses it instead of running the GPU chain again.
    private var processedBuffer: CVPixelBuffer?
    private var processedTexture: MTLTexture?
    private var processedSettings: FrameEnhancementSettings?
    private var processedTarget: (Int, Int) = (0, 0)
    private var diagnosticsState = PresenterDiagnostics()
    private var emaGPUms: Double = 0
    private var emaProcessedGPUms: Double = 0
    private var emaLatencyMs: Double = 0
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
    private var sourcePresentedInWindow = 0
    private var generatedPresentedInWindow = 0
    private var windowStart = CACurrentMediaTime()
    private var _presentedFPS: Double = 0
    private var _sourcePresentedFPS: Double = 0
    private var _generatedFPS: Double = 0
    /// Serialises frame encoding (display-link thread) with `releaseGPUResources()`.
    private let renderLock = NSLock()
    public var presentedFPS: Double {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return _presentedFPS
    }
    /// Interpolated frames shown per second (0 when frame generation is off).
    public var generatedFPS: Double {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return _generatedFPS
    }

    /// Frees the GPU memory kept for the last stream (intermediate textures, MetalFX scaler, cached
    /// frame). Call once the session is over: the display link must be stopped first. Waits for a
    /// frame still being encoded on the display-link thread.
    public func releaseGPUResources() {
        os_unfair_lock_lock(lock)
        lastShown = nil
        processedBuffer = nil
        processedTexture = nil
        processedSettings = nil
        previousSource = nil
        os_unfair_lock_unlock(lock)
        renderLock.lock()
        workingTexture = nil
        pipeline.releaseIntermediateTextures()
        renderLock.unlock()
    }
    private var _streamFPS: Int = 60
    public var streamFPS: Int {
        get { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return _streamFPS }
        set {
            os_unfair_lock_lock(lock)
            _streamFPS = newValue
            pacer.nominalInterval = 1.0 / Double(max(newValue, 1))
            applyPacingLimitsLocked()
            os_unfair_lock_unlock(lock)
        }
    }

    /// Jitter-buffer limits. Low latency still needs ~1.5 source frames of room (more with frame
    /// generation): a tighter cap turns every network hiccup into a repeated frame (stutter).
    /// Low-latency jitter buffer: share of frames that must arrive in time, and its delay cap.
    static var lowLatencyCoverage: Double { 0.985 }
    static func lowLatencyMaxDelay(nominalInterval: CFTimeInterval) -> CFTimeInterval { 0.03 + 1.5 * nominalInterval }

    private func applyPacingLimitsLocked() {
        if _settings.lowLatency {
            pacer.coverage = Self.lowLatencyCoverage
            pacer.maxDelay = Self.lowLatencyMaxDelay(nominalInterval: pacer.nominalInterval)
        } else {
            pacer.coverage = _settings.strongPacing ? 0.995 : 0.97
            pacer.maxDelay = 0.12
        }
    }

    private var _screenMaxFPS: Int = 60
    public var screenMaxFPS: Int {
        get { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return _screenMaxFPS }
        set {
            os_unfair_lock_lock(lock)
            let changed = (_screenMaxFPS != newValue)
            _screenMaxFPS = newValue
            os_unfair_lock_unlock(lock)
            if changed {
                updateDisplayLinkRate()
            }
        }
    }

    public init?(pipeline: MetalImagePipeline? = MetalImagePipeline()) {
        guard let pipeline else { return nil }
        self.pipeline = pipeline
        super.init()
    }

    public func configure(_ newSettings: FrameEnhancementSettings) {
        os_unfair_lock_lock(lock)
        _settings = newSettings
        needsRedraw = true
        applyPacingLimitsLocked()
        os_unfair_lock_unlock(lock)
        updateDisplayLinkRate()
    }

    public func attach(layer: CAMetalLayer) {
        os_unfair_lock_lock(lock)
        let alreadyAttached = (self.layer === layer && displayLink != nil)
        os_unfair_lock_unlock(lock)
        if alreadyAttached { return }

        teardownDisplayLink()

        layer.device = pipeline.device
        // 10-bit drawable + an explicit colour space: the stream is BT.709/sRGB, and without a colour
        // space Core Animation shows the values as-is on Display P3 screens (oversaturated picture).
        layer.pixelFormat = pipeline.drawablePixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.wantsExtendedDynamicRangeContent = false
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3

        os_unfair_lock_lock(lock)
        self.layer = layer
        os_unfair_lock_unlock(lock)

        startDisplayLink(layer: layer)
    }

    public func stopDisplayLink() {
        teardownDisplayLink()
        os_unfair_lock_lock(lock)
        self.layer = nil
        os_unfair_lock_unlock(lock)
    }

    private func teardownDisplayLink() {
        os_unfair_lock_lock(lock)
        let link = displayLink
        let thread = linkThread
        let rl = linkRunLoop
        displayLink = nil
        linkThread = nil
        linkRunLoop = nil
        os_unfair_lock_unlock(lock)

        thread?.cancel()
        link?.invalidate()
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    public func setNeedsRedraw() {
        os_unfair_lock_lock(lock)
        needsRedraw = true
        os_unfair_lock_unlock(lock)
    }

    public func reset() {
        os_unfair_lock_lock(lock)
        pacer.reset()
        pacer.nominalInterval = 1.0 / Double(max(_streamFPS, 1))
        lastShown = nil
        processedBuffer = nil
        processedTexture = nil
        processedSettings = nil
        emaGPUms = 0
        emaProcessedGPUms = 0
        emaLatencyMs = 0
        _presentedFPS = 0
        _sourcePresentedFPS = 0
        _generatedFPS = 0
        presentedInWindow = 0
        sourcePresentedInWindow = 0
        generatedPresentedInWindow = 0
        diagnosticsState = PresenterDiagnostics()
        pipeline.resetTemporalHistory()
        previousSource = nil
        emaGenerationTime = 0
        generationSamples = 0
        generationDisabledUntil = 0
        multiplierCap = .max
        disableCount = 0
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
        teardownDisplayLink()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: Display link

    private func startDisplayLink(layer: CAMetalLayer) {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        // One frame of latency instead of the default two: rendering a video frame (conversion,
        // upscaling, draw) takes a few ms, so the extra refresh of queueing is pure lag.
        // Falls back to 2 automatically if presentations start missing their refresh.
        link.preferredFrameLatency = 1
        os_unfair_lock_lock(lock)
        latePresentations = 0
        checkedPresentations = 0
        displayLink = link
        os_unfair_lock_unlock(lock)
        updateDisplayLinkRate()
        let thread = Thread { [weak self, weak link] in
            guard let self, let link else { return }
            let currentRL = CFRunLoopGetCurrent()
            os_unfair_lock_lock(self.lock)
            let isCurrentLink = (self.displayLink === link && !Thread.current.isCancelled)
            if isCurrentLink {
                self.linkRunLoop = currentRL
            }
            os_unfair_lock_unlock(self.lock)
            guard isCurrentLink else { return }

            link.add(to: .current, forMode: .default)
            while !Thread.current.isCancelled {
                let ran = RunLoop.current.run(mode: .default, before: .distantFuture)
                if !ran { break }
            }
        }
        thread.name = "com.nadhir.dualstream.present"
        thread.qualityOfService = .userInteractive
        os_unfair_lock_lock(lock)
        linkThread = thread
        os_unfair_lock_unlock(lock)
        thread.start()
    }

    private func updateDisplayLinkRate() {
        os_unfair_lock_lock(lock)
        let link = displayLink
        let s = _settings
        let maxFPS = Float(max(_screenMaxFPS, 30))
        os_unfair_lock_unlock(lock)
        guard let link else { return }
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
        let fresh = chosen != nil
        if chosen == nil && needsRedraw { chosen = lastShown }
        if let chosen { lastShown = chosen }
        needsRedraw = false
        let s = _settings
        let mode = _displayMode
        let raiseLatency = needsHigherFrameLatency
        needsHigherFrameLatency = false
        let period = pacer.refreshPeriod
        os_unfair_lock_unlock(lock)

        if raiseLatency { link.preferredFrameLatency = 2 }
        guard let frame = chosen else { return }
        let checkLateness = link.preferredFrameLatency < 2
        let measureLatency = fresh && frame.isSource
        let receivedAt = frame.receivedAt
        if checkLateness || measureLatency {
            update.drawable.addPresentedHandler { [weak self] drawable in
                guard let self, drawable.presentedTime > 0 else { return }
                os_unfair_lock_lock(self.lock)
                if measureLatency {
                    // Arrival of the complete frame → photons: decode + jitter buffer + GPU + display.
                    let ms = (drawable.presentedTime - receivedAt) * 1000
                    if ms > 0 && ms < 1000 {
                        self.emaLatencyMs = self.emaLatencyMs == 0 ? ms : self.emaLatencyMs * 0.9 + ms * 0.1
                    }
                }
                guard checkLateness else { os_unfair_lock_unlock(self.lock); return }
                let late = drawable.presentedTime - target > period * 0.5
                self.checkedPresentations += 1
                if late { self.latePresentations += 1 }
                let checked = self.checkedPresentations, lateCount = self.latePresentations
                if checked >= 240 { self.checkedPresentations = 0; self.latePresentations = 0 }
                if checked >= 240, Double(lateCount) / Double(checked) > 0.05 {
                    self.needsHigherFrameLatency = true
                }
                os_unfair_lock_unlock(self.lock)
            }
        }
        renderLock.lock()
        render(frame, drawable: update.drawable, settings: s, mode: mode)
        renderLock.unlock()

        os_unfair_lock_lock(lock)
        presentedInWindow += 1
        if fresh {
            if frame.isSource { sourcePresentedInWindow += 1 } else { generatedPresentedInWindow += 1 }
        }
        if now - windowStart >= 1.0 {
            let span = now - windowStart
            _presentedFPS = Double(presentedInWindow) / span
            _sourcePresentedFPS = Double(sourcePresentedInWindow) / span
            _generatedFPS = Double(generatedPresentedInWindow) / span
            presentedInWindow = 0
            sourcePresentedInWindow = 0
            generatedPresentedInWindow = 0
            windowStart = now
        }
        os_unfair_lock_unlock(lock)
    }

    private func render(_ paced: PacedFrame, drawable: CAMetalDrawable, settings s: FrameEnhancementSettings, mode: VideoDisplayMode) {
        guard let cb = pipeline.queue.makeCommandBuffer() else { return }
        var keep: [AnyObject] = []
        let target = drawable.texture
        let targetSize = (target.width, target.height)
        var display: MTLTexture
        var sourceSize: (Int, Int)
        var processedNow = false
        let pb = paced.pixelBuffer

        if pb === processedBuffer, let cached = processedTexture,
           processedSettings == s, processedTarget == targetSize {
            // Same frame shown again (resize, repeated refresh): no conversion / filtering / upscaling.
            display = cached
            sourceSize = (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
            keep = [pb]
        } else {
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if workingTexture?.width != w || workingTexture?.height != h {
                workingTexture = pipeline.makeTexture(width: w, height: h)
                pipeline.resetTemporalHistory()
            }
            sourceSize = (w, h)
            let vp = Self.viewport(source: sourceSize, target: targetSize, mode: mode)
            guard let work = workingTexture,
                  let (processed, k) = pipeline.encodeProcess(pb, working: work, settings: s,
                                                              viewportSize: (Int(vp.width.rounded()), Int(vp.height.rounded())),
                                                              isSource: paced.isSource, commandBuffer: cb) else { return }
            keep = k
            display = processed
            processedNow = true
            processedBuffer = pb
            processedTexture = display
            processedSettings = s
            processedTarget = targetSize
        }

        let viewport = Self.viewport(source: sourceSize, target: targetSize, mode: mode)
        pipeline.encodeDraw(display, to: target, viewport: viewport, sharpness: s.sharpness, commandBuffer: cb)
        cb.present(drawable)
        let upscaled = display.width > sourceSize.0 || display.height > sourceSize.1
        let renderSize = (display.width, display.height)
        let passes = MetalImagePipeline.passCount(s, upscaling: upscaled)
        let upscalerName: String
        if upscaled {
            upscalerName = s.upscaler == .off ? L("bicubique") : (s.upscaler == .fsr1 || !pipeline.supportsMetalFXSpatial ? "FSR 1" : "MetalFX")
        } else {
            upscalerName = viewport.width > Double(renderSize.0) + 0.5 ? L("bicubique") : L("aucun")
        }
        cb.addCompletedHandler { [weak self] buffer in
            _ = keep
            guard let self, buffer.status == .completed else { return }
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            os_unfair_lock_lock(self.lock)
            if ms > 0 && ms < 200 {
                self.emaGPUms = self.emaGPUms == 0 ? ms : self.emaGPUms * 0.9 + ms * 0.1
                if processedNow {
                    self.emaProcessedGPUms = self.emaProcessedGPUms == 0 ? ms : self.emaProcessedGPUms * 0.9 + ms * 0.1
                }
            }
            self.diagnosticsState.passes = passes
            self.diagnosticsState.upscalerName = upscalerName
            self.diagnosticsState.sourceWidth = sourceSize.0
            self.diagnosticsState.sourceHeight = sourceSize.1
            self.diagnosticsState.renderWidth = renderSize.0
            self.diagnosticsState.renderHeight = renderSize.1
            self.diagnosticsState.outputWidth = Int(viewport.width.rounded())
            self.diagnosticsState.outputHeight = Int(viewport.height.rounded())
            self.diagnosticsState.upscalerActive = upscaled
            os_unfair_lock_unlock(self.lock)
        }
        cb.commit()
    }

    /// Complete frame received → on screen, smoothed, in milliseconds (0 until measured).
    public var measuredLatencyMs: Double {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return emaLatencyMs
    }

    /// Live measurements of the Metal presentation path (for the diagnostics overlay).
    public var diagnostics: PresenterDiagnostics {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        var d = diagnosticsState
        d.presentedFPS = _presentedFPS
        d.sourcePresentedFPS = _sourcePresentedFPS
        d.generatedFPS = _generatedFPS
        d.droppedFrames = pacer.droppedFrames
        d.gpuMs = emaGPUms
        d.latencyMs = emaLatencyMs
        d.jitterBufferMs = pacer.delay * 1000
        d.metalFXAvailable = pipeline.supportsMetalFXSpatial
        d.processedGPUMs = emaProcessedGPUms
        d.refreshPeriodMs = pacer.refreshPeriod * 1000
        return d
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
    public func submit(_ pixelBuffer: CVPixelBuffer, slots: Int = 1, receivedAt: CFTimeInterval? = nil) {
        let arrival = receivedAt ?? CACurrentMediaTime()
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        let (previousSlot, currentSlot) = pacer.slot(forArrival: now, slots: slots)
        let s = _settings
        let previous = previousSource
        previousSource = pixelBuffer
        let interval = pacer.nominalInterval
        let jobEpoch = epoch
        var multiplier = min(s.frameMultiplier(streamFPS: _streamFPS, screenMaxFPS: _screenMaxFPS), multiplierCap)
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
        let sameSize = previous.map {
            CVPixelBufferGetWidth($0) == CVPixelBufferGetWidth(pixelBuffer)
                && CVPixelBufferGetHeight($0) == CVPixelBufferGetHeight(pixelBuffer)
        } == true
        // At most one job waiting behind the running one: beyond that we are not keeping up.
        let shouldGenerate = multiplier > 1 && sameSize && pendingJobs < 2
        // No frame to generate (e.g. 60 FPS on a 60 Hz screen, or generation paused): skip the extra
        // queue hop. Frames still queued keep the path until they are out, so the order never changes.
        let throughQueue = s.frameGeneration != .off && (multiplier > 1 || pendingJobs > 0)
        if !throughQueue {
            pacer.enqueue([PacedFrame(pixelBuffer: pixelBuffer, receivedAt: arrival, isSource: true)], previous: previousSlot, current: currentSlot, now: now)
            os_unfair_lock_unlock(lock)
            return
        }
        pendingJobs += 1
        os_unfair_lock_unlock(lock)

        let mode = s.frameGeneration
        // Every frame goes through this serial queue while generation is on, so the order is kept.
        generationQueue.async { [weak self] in
            guard let self else { return }
            var interpolated: [CVPixelBuffer] = []
            if shouldGenerate, let previous,
               let gen = self.generator(for: mode, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer), count: multiplier - 1) {
                let startedAt = CACurrentMediaTime()
                let box = GenerationResult()
                gen.generate(previous: previous, current: pixelBuffer, count: multiplier - 1) { result in
                    box.set(result)
                }
                if box.wait(timeout: 0.25), let result = box.frames, !result.isEmpty {
                    interpolated = result
                    self.recordGeneration(time: CACurrentMediaTime() - startedAt)
                }
            }
            var paced = interpolated.map { PacedFrame(pixelBuffer: $0, receivedAt: arrival, isSource: false) }
            paced.append(PacedFrame(pixelBuffer: pixelBuffer, receivedAt: arrival, isSource: true))
            os_unfair_lock_lock(self.lock)
            self.pendingJobs -= 1
            if jobEpoch == self.epoch {
                self.pacer.enqueue(paced, previous: previousSlot, current: currentSlot, now: CACurrentMediaTime())
            }
            os_unfair_lock_unlock(self.lock)
        }
    }

    private func recordGeneration(time: CFTimeInterval) {
        os_unfair_lock_lock(lock)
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
    private var stored: [CVPixelBuffer]?

    var frames: [CVPixelBuffer]? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ frames: [CVPixelBuffer]?) {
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
              let gCoarse = device.makeBuffer(length: 8, options: .storageModeShared),
              let queue = device.makeCommandQueue() else { return nil }
        memset(gVec.contents(), 0, 8)
        memset(gCoarse.contents(), 0, 8)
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

    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, count: Int, completion: @escaping ([CVPixelBuffer]?) -> Void) {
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
        cb.addCompletedHandler { buffer in
            _ = keep
            completion(buffer.status == .completed ? outputs : nil)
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
                                 ushort sg [[simdgroup_index_in_threadgroup]],
                                 ushort simdWidth [[threads_per_simdgroup]]) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        int r = max(range, 0);
        int side = 2 * r + 1;
        float2 rawC0 = center[0];
        float2 c0 = (isfinite(rawC0.x) && isfinite(rawC0.y)) ? (rawC0 * centerScale) : float2(0.0);
        float2 v = c0 + float2(float(int(cand) % side - r), float(int(cand) / side - r));
        float2 h = 0.5 * v;
        uint w = prevL.get_width(), hgt = prevL.get_height();
        // Skip a margin so that clamped borders do not bias the result, clamped safely to avoid uint underflow.
        uint rawM = uint(ceil(min(max(abs(c0.x), abs(c0.y)), 4096.0) * 0.5)) + uint(r) + 1;
        uint maxMargin = (min(w, hgt) > 2) ? ((min(w, hgt) - 2) / 2) : 0;
        uint m = min(rawM, maxMargin);
        if (w <= 2 * m || hgt <= 2 * m) {
            if (tid == 0) costs[cand] = 0.0;
            return;
        }
        uint iw = w - 2 * m, ih = hgt - 2 * m;
        float sum = 0.0;
        for (uint i = tid; i < iw * ih; i += tcount) {
            float2 q = float2(m + i % iw, m + i / iw) + 0.5;
            sum += abs(prevL.sample(ps, q - h).r - curL.sample(ps, q + h).r);
        }
        sum = simd_sum(sum);
        threadgroup float partial[64];
        if (lane == 0 && sg < 64) partial[sg] = sum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            float total = 0.0;
            uint sw = max(uint(simdWidth), 1u);
            uint sgCount = min(64u, (tcount + sw - 1) / sw);
            for (uint k = 0; k < sgCount; k++) total += partial[k];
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

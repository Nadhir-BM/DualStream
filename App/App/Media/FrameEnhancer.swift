import Foundation
import AppKit
import Metal
import MetalFX
import QuartzCore
import CoreVideo
import CoreMedia
import VideoToolbox
import os
import DualStreamCrypto

// MARK: - User-facing options

/// Spatial upscaling / sharpening applied to every displayed frame.
public enum VideoUpscaler: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    /// DualStream's own network (`SuperResolutionNetwork`), on the GPU: every game picture and every added one.
    case dualStream
    /// Apple's super resolution network (`NeuralUpscaler`, macOS 26), finished by FSR 1 up to the output size.
    case appleNeural
    case metalFXSpatial
    case fsr1

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivé")
        case .dualStream: return L("Super résolution DualStream (recommandé)")
        case .appleNeural: return L("IA Apple (super résolution)")
        case .metalFXSpatial: return "Apple MetalFX Upscaling"
        case .fsr1: return "AMD FidelityFX Super Resolution 1 (FSR)"
        }
    }

    public var summary: String {
        switch self {
        case .off: return L("Pas de passe d'agrandissement. L'image est agrandie en bicubique (Catmull-Rom) au moment de l'affichage. C'est l'option la moins coûteuse.")
        case .dualStream: return L("L'image la plus fidèle. Une petite IA, entraînée sur des jeux compressés comme un flux Remote Play, retrouve les contours et les textures sans durcir l'image. Elle n'ajoute aucun délai et traite aussi les images ajoutées.")
        case .appleNeural: return L("La plus belle image. Une IA d'Apple redessine chaque image du jeu sur le Neural Engine, avec des contours nets et sans blocs de compression. Elle ajoute environ 30 ms de délai et nécessite macOS 26. Quand DualStream ajoute des images entre celles du jeu, MetalFX prend le relais.")
        case .metalFXSpatial: return L("Agrandissement spatial MetalFX d'Apple, calculé en plus grand puis réduit pour des contours nets, sans excès. Mesuré sur un M3, il est presque aussi fidèle que FSR 1, pour un coût proche.")
        case .fsr1: return L("Agrandissement AMD FSR 1 (EASU), suivi d'une netteté adaptative (RCAS avec anti-bruit) qui n'amplifie pas les blocs de compression. Fonctionne sur tous les Mac.")
        }
    }

    public var isAvailableOnThisMac: Bool {
        switch self {
        case .off, .dualStream, .fsr1: return true
        case .metalFXSpatial: return MacVideoCapabilities.current.metalFXSpatial
        case .appleNeural:
            if #available(macOS 26.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
            return false
        }
    }

    /// Short name for the game bar and the home page.
    /// `generating`: frames are added between the game's, so the network is off.
    public func shortName(generating: Bool = false) -> String {
        switch self {
        case .off: return ""
        case .dualStream: return L("IA DualStream")
        case .appleNeural: return isAvailableOnThisMac && !generating ? L("IA Apple") : VideoUpscaler.metalFXSpatial.shortName()
        case .metalFXSpatial: return isAvailableOnThisMac ? "MetalFX" : "FSR 1"
        case .fsr1: return "FSR 1"
        }
    }

    /// What runs on the GPU. Without its network (frame generation, pause, older macOS), the Apple AI is replaced by
    /// MetalFX; after it, only the last step up to 4K is left, which FSR 1 does without adding grain.
    func enlarger(afterNetwork: Bool) -> VideoUpscaler {
        self == .appleNeural ? (afterNetwork ? .fsr1 : .metalFXSpatial) : self
    }
}

/// Frame generation: creates extra frames between two received frames to raise the displayed FPS.
public enum FrameGenerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case appleLowLatency
    case motionFlow
    /// Beta: predicts the next frame from the last two instead of waiting for it (see `FramePredictionLevel`).
    case motionPredict

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivée")
        case .appleLowLatency: return L("Meilleure image (Apple)")
        case .motionFlow: return L("Tous les Mac (DualStream)")
        case .motionPredict: return L("Moins de retard (bêta)")
        }
    }

    public var summary: String {
        switch self {
        case .off: return L("Aucune image ajoutée : latence la plus faible.")
        case .appleLowLatency: return L("Ajoute des images entre celles du jeu avec la technologie d'Apple. C'est le choix qui laisse voir le moins de défauts. Nécessite macOS 26. ×2 à 60 FPS, jusqu'à ×4 à 30 FPS.")
        case .motionFlow: return L("Suit le mouvement pour ajouter des images entre celles du jeu. L'interface du jeu reste nette. Fonctionne sur tous les Mac, même sans macOS 26. ×2 à 60 FPS, jusqu'à ×4 à 30 FPS.")
        case .motionPredict: return L("Bêta. Prolonge le mouvement des deux dernières images pour créer la suivante sans l'attendre. Les images du jeu s'affichent aussi tôt que sans génération. DualStream mesure la prédiction à chaque image et la réduit, ou la coupe, quand elle se trompe. Les bords des objets peuvent se déformer lors de mouvements brusques.")
        }
    }

    /// Max multiplier (displayed frames per received frame).
    public var maxMultiplier: Int {
        switch self {
        case .off: return 1
        case .appleLowLatency, .motionFlow, .motionPredict: return 4
        }
    }

    public var isAvailableOnThisMac: Bool {
        switch self {
        case .off:
            return true
        case .appleLowLatency:
            if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
            return false
        case .motionFlow, .motionPredict:
            return MTLCreateSystemDefaultDevice() != nil
        }
    }
}

public extension FrameGenerationMode {
    /// The engine with the fewest visible errors that keeps up. Measured on a recorded PS5 game (GTA VI at night, M3,
    /// each frame rebuilt from its two neighbours): Apple 30.6 dB, Motion Flow 28.5 dB, repeated frame 22.5 dB.
    /// Apple's takes about 19 ms per frame: right for 30 FPS, too long for the 16.7 ms between two frames at 60.
    static func recommended(receiving fps: Int) -> FrameGenerationMode {
        fps <= 30 && appleLowLatency.isAvailableOnThisMac ? .appleLowLatency : .motionFlow
    }
}

/// How far DualStream Motion Predict (beta) extends the motion of the last two frames. These levels are
/// DualStream's own: the share of the measured motion applied to the predicted frame.
public enum FramePredictionLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Follows the measured accuracy of the predictions (and stops them when they are wrong).
    case adaptive
    /// 0 %: classic interpolation (waits for the next frame, like Motion Flow).
    case interpolation
    case p50, p70, p80, p90, p100

    public var id: String { rawValue }

    /// Share of the motion applied (nil = adaptive, 0 = interpolation instead of prediction).
    public var fixedStrength: Double? {
        switch self {
        case .adaptive: return nil
        case .interpolation: return 0
        case .p50: return 0.5
        case .p70: return 0.7
        case .p80: return 0.8
        case .p90: return 0.9
        case .p100: return 1.0
        }
    }

    public var label: String {
        switch self {
        case .adaptive: return L("Adaptative (recommandé)")
        case .interpolation: return L("0 % : interpolation classique")
        case .p50: return "50 %"
        case .p70: return "70 %"
        case .p80: return "80 %"
        case .p90: return "90 %"
        case .p100: return "100 %"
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
    /// Desired displayed FPS (0 = automatic: the received FPS, or as many as the screen allows with frame generation).
    public var targetDisplayFPS: Int = 0
    public var sharpness: Float = 0.8
    /// Texture and relief brought out after the enlargement (0…1). Only with an upscaler.
    public var detail: Float = 0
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
    /// its aspect ratio, and never rendered larger than it is shown unless `supersamples`.
    public var outputWidth: Int = 0
    public var outputHeight: Int = 0
    /// The output was picked by hand: it is computed at that size even in a smaller window, then reduced (finer edges).
    public var supersamples = false
    /// Staircase taken out of slanted edges, 0…1 (see `MetalImagePipeline.encodeEdges`). Not sharpening.
    public var edges: Float = 0
    /// Colour-vision / contrast filters, applied in the final draw only (the stream is untouched).
    public var accessibility = DisplayAccessibility()
    /// Motion Predict (beta) level.
    public var predictionLevel: FramePredictionLevel = .adaptive

    /// Frames are predicted (shown after the game's frame, which never waits) rather than interpolated.
    var predicts: Bool { frameGeneration == .motionPredict && predictionLevel != .interpolation }
    /// Engine actually used: Motion Predict at 0 % is the Motion Flow interpolation.
    var generationEngine: FrameGenerationMode {
        frameGeneration == .motionPredict && predictionLevel == .interpolation ? .motionFlow : frameGeneration
    }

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
        // Low latency: ×2 at most. The decoded frame waits (N−1)/N of its interval behind the generated
        // ones (×4 at 30 FPS: 25 ms, ×2: 17 ms). Predicted frames add no wait: low latency keeps their count.
        let techCap = (streamFPS >= 50 || (lowLatency && !predicts)) ? 2 : frameGeneration.maxMultiplier
        return max(1, min(wanted, techCap))
    }

    /// Refresh rate asked for the video. Automatic follows the pictures there are to show: asking a 120 Hz
    /// screen for 120 Hz with 60 received pictures leaves each one two refreshes to hit exactly.
    /// Never under 60 Hz: with 30 received pictures, a slower clock would only make each one wait longer.
    /// A screen that cannot divide down to that rate (75, 100, 144 Hz…) keeps its own: macOS would pick a slower one.
    func displayRate(streamFPS: Int, screenMaxFPS: Int) -> Int {
        let screen = max(screenMaxFPS, 30)
        if targetDisplayFPS > 0 { return min(targetDisplayFPS, screen) }
        let shown = max(60, streamFPS * frameMultiplier(streamFPS: streamFPS, screenMaxFPS: screen))
        guard shown < screen else { return screen }
        let ratio = Double(screen) / Double(shown)
        return abs(ratio - ratio.rounded()) < 0.03 ? shown : screen
    }

    /// Size the upscaler renders at, for a `source` stream shown in a `viewport` (both in pixels).
    /// The viewport is fitted inside the output-resolution box (aspect ratio kept; enlarged to it, twice at most, when
    /// `supersamples`) and, when a FSR level is chosen, bounded by source × factor.
    public func upscaleTarget(source: (Int, Int), viewport: (Int, Int)) -> (Int, Int) {
        var w = Double(viewport.0), h = Double(viewport.1)
        if outputHeight > 0 {
            let boxW = outputWidth > 0 ? Double(outputWidth) : .greatestFiniteMagnitude
            // Past twice the window, the reduction to the screen would skip pixels: nothing gained.
            let most: Double = supersamples && upscaler != .off ? 2 : 1
            let k = min(most, boxW / max(w, 1), Double(outputHeight) / max(h, 1))
            w *= k; h *= k
            // The window rounds 16:9 to whole pixels: 3840, not 3839.
            if abs(w - boxW) < 3 { w = boxW }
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

/// What the GPU still reads, kept until it has finished. CoreVideo textures give themselves back to the cache they came
/// from, and crash when it is gone: the pipeline that owns the cache stays until they are released.
final class GPUHold: @unchecked Sendable {
    private var objects: [AnyObject]
    private let owner: AnyObject

    init(_ objects: [AnyObject], owner: AnyObject) {
        self.objects = objects
        self.owner = owner
    }

    // The objects first; the owner goes with the instance, after this.
    deinit { objects.removeAll() }
}

/// Shared GPU helpers. All methods encode into a caller-provided command buffer.
public final class MetalImagePipeline: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let drawablePixelFormat: MTLPixelFormat
    private let textureCache: CVMetalTextureCache
    private let yuvPipeline: MTLComputePipelineState
    /// Conversion + artifact reduction + denoise in one pass (threadgroup tile, no intermediate texture).
    private let yuvFilteredPipeline: MTLComputePipelineState
    private let yuvTiledPipeline: MTLComputePipelineState
    private let bgraPipeline: MTLComputePipelineState
    private let easuPipeline: MTLComputePipelineState
    private let deringPipeline: MTLComputePipelineState
    private let temporalPipeline: MTLComputePipelineState
    private let detailBasePipeline: MTLComputePipelineState
    private let detailBlurPipeline: MTLComputePipelineState
    private let detailPipeline: MTLComputePipelineState
    private let edgeMapPipeline: MTLComputePipelineState
    private let edgesPipeline: MTLComputePipelineState
    private let drawPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState

    /// Nil if this GPU cannot run it (FSR 1 takes over).
    private let superResolution: SuperResolutionNetwork?
    /// MetalFX spatial scaling is available on this GPU (falls back to FSR 1 otherwise).
    public let supportsMetalFXSpatial: Bool
    private var spatialScaler: MTLFXSpatialScaler?
    private var spatialKey: (Int, Int, Int, Int) = (0, 0, 0, 0)

    private struct ScratchKey: Hashable { let slot: Int; let width: Int; let height: Int; let format: UInt; let usage: UInt }
    private var scratchTextures: [ScratchKey: MTLTexture] = [:]
    private enum Slot: Int { case easu, mfx, dering, temporalA, temporalB, detailBase, detailBlur, detail, edgeMap, edges }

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
              let yuvTiled = compute("dsYUVToRGBTiled"),
              let bgra = compute("dsCopyRGB"),
              let easu = compute("dsFsrEasu"),
              let dering = compute("dsDering"),
              let temporal = compute("dsTemporal"),
              let detailBase = compute("dsDetailBase"),
              let detailBlur = compute("dsDetailBlur"),
              let detail = compute("dsDetail"),
              let edgeMap = compute("dsEdgeMap"),
              let edges = compute("dsEdges"),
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
        self.yuvTiledPipeline = yuvTiled
        self.bgraPipeline = bgra
        self.easuPipeline = easu
        self.deringPipeline = dering
        self.temporalPipeline = temporal
        self.detailBasePipeline = detailBase
        self.detailBlurPipeline = detailBlur
        self.detailPipeline = detail
        self.edgeMapPipeline = edgeMap
        self.edgesPipeline = edges
        self.drawPipeline = draw
        self.linearSampler = sampler
        self.supportsMetalFXSpatial = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        self.superResolution = SuperResolutionNetwork(device: device)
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

    /// Working textures: 10 bits per channel, gamma-encoded like the picture itself. That is what the final draw
    /// writes (then dithers), with half the memory traffic of 16-bit floats.
    public static let workingFormat = MTLPixelFormat.rgb10a2Unorm

    public func makeTexture(width: Int, height: Int, format: MTLPixelFormat = MetalImagePipeline.workingFormat, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// Reused intermediate texture (allocated only when the size changes; no per-frame allocation).
    private func scratch(_ slot: Slot, width: Int, height: Int, format: MTLPixelFormat = MetalImagePipeline.workingFormat, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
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
    /// `crispness` (0 = off) brings back the fine detail a generated 4:2:0 frame lost, never past its neighbours.
    /// `firstLine` (even): `out` is smaller than the frame, and holds the lines from this one on.
    /// Returns the CoreVideo objects that must stay alive until the GPU is done.
    public func encodeConversion(_ pixelBuffer: CVPixelBuffer, into out: MTLTexture,
                                 artifacts: ArtifactReductionLevel = .off, denoise: DenoiseLevel = .off,
                                 crispness: Float = 0, firstLine: Int = 0, commandBuffer: MTLCommandBuffer) -> [AnyObject]? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        // A frame to sharpen is already smoother than the game's: the filters would take away what is brought back.
        let filter = crispness > 0 ? nil : Self.filterParameters(artifacts: artifacts, denoise: denoise)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            let tenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            guard let (y, yRef) = texture(from: pixelBuffer, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm),
                  let (c, cRef) = texture(from: pixelBuffer, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
            var params = YCbCrDescription.of(pixelBuffer).shaderParams
            params.code.w = crispness
            enc.label = filter == nil ? "Conversion" : "Conversion + filters"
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
            } else if yuvTiledPipeline.maxTotalThreadsPerThreadgroup >= 256 && out.width == y.width && firstLine + out.height <= y.height {
                var first = Int32(firstLine)
                enc.setComputePipelineState(yuvTiledPipeline)
                enc.setBytes(&first, length: 4, index: 1)
                let groups = MTLSize(width: (out.width + 15) / 16, height: (out.height + 15) / 16, depth: 1)
                enc.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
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
            enc.label = filter == nil ? "Conversion" : "Conversion + filters"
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
        enc.label = "Filters"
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
        enc.label = "Temporal"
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
        if upscaler == .dualStream,
           let out = superResolution?.encode(source, width: width, height: height, commandBuffer: commandBuffer) {
            return out
        }
        let useFSR = upscaler != .metalFXSpatial || !supportsMetalFXSpatial
        if useFSR {
            guard let easuOut = scratch(.easu, width: width, height: height),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
            var p = SIMD4<Float>(Float(source.width), Float(source.height), Float(width), Float(height))
            enc.label = "FSR 1"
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
            d.colorTextureFormat = source.pixelFormat
            d.outputTextureFormat = Self.workingFormat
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
        commandBuffer.pushDebugGroup("MetalFX")
        scaler.encode(commandBuffer: commandBuffer)
        commandBuffer.popDebugGroup()
        return out
    }

    /// Takes the staircase out of slanted edges (`amount` 0…1): each edge is averaged along its own direction, never
    /// across it, so it stays as crisp. Before the enlargement, which would otherwise draw every step larger.
    func encodeEdges(_ source: MTLTexture, amount: Float, commandBuffer: MTLCommandBuffer) -> MTLTexture {
        let w = source.width, h = source.height, mw = max(1, w / 2), mh = max(1, h / 2)
        guard amount > 0.001, let map = scratch(.edgeMap, width: mw, height: mh, format: .rgba16Float),
              let out = scratch(.edges, width: w, height: h),
              let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
        enc.label = "Edges"
        enc.setSamplerState(linearSampler, index: 0)
        enc.setComputePipelineState(edgeMapPipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(map, index: 1)
        dispatch(enc, pipeline: edgeMapPipeline, width: mw, height: mh)
        enc.setComputePipelineState(edgesPipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(map, index: 1)
        enc.setTexture(out, index: 2)
        var strength = min(1, amount)
        enc.setBytes(&strength, length: MemoryLayout<Float>.size, index: 0)
        dispatch(enc, pipeline: edgesPipeline, width: w, height: h)
        enc.endEncoding()
        return out
    }

    /// Brings out the texture and the relief of the picture (`amount` 0…1), at its own size. `sourceWidth` is the
    /// stream's: the finest detail there is to bring out is one of its pixels, whatever the enlargement.
    public func encodeDetail(_ source: MTLTexture, amount: Float, sourceWidth: Int, commandBuffer: MTLCommandBuffer) -> MTLTexture {
        let w = source.width, h = source.height, bw = max(1, w / 4), bh = max(1, h / 4)
        guard amount > 0.001, let base = scratch(.detailBase, width: bw, height: bh, format: .r16Float),
              let blur = scratch(.detailBlur, width: bw, height: bh, format: .r16Float),
              let out = scratch(.detail, width: w, height: h),
              let enc = commandBuffer.makeComputeCommandEncoder() else { return source }
        enc.label = "Details"
        enc.setSamplerState(linearSampler, index: 0)
        enc.setComputePipelineState(detailBasePipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(base, index: 1)
        dispatch(enc, pipeline: detailBasePipeline, width: bw, height: bh)
        enc.setComputePipelineState(detailBlurPipeline)
        enc.setTexture(base, index: 0)
        enc.setTexture(blur, index: 1)
        dispatch(enc, pipeline: detailBlurPipeline, width: bw, height: bh)
        enc.setComputePipelineState(detailPipeline)
        enc.setTexture(source, index: 0)
        enc.setTexture(blur, index: 1)
        enc.setTexture(out, index: 2)
        var p = SIMD4<Float>(min(1, amount), max(1, Float(w) / Float(max(1, sourceWidth))), 0, 0)
        enc.setBytes(&p, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        dispatch(enc, pipeline: detailPipeline, width: w, height: h)
        enc.endEncoding()
        return out
    }

    /// Draws `texture` into `target` inside `viewport` (letterboxing done by the caller's viewport), clearing to black.
    /// The filter resamples to the viewport (Catmull-Rom when enlarging). `sharpness` (0 = off) applies
    /// RCAS contrast-adaptive sharpening in the same pass: on exact texels when the sizes match, on the
    /// resampled value otherwise. Its limiter keeps every pixel inside its neighbours' range (no halos) and its
    /// noise term holds back on isolated pixels (codec noise). Dithering hides banding on 8/10-bit outputs.
    public func encodeDraw(_ texture: MTLTexture, to target: MTLTexture, viewport: MTLViewport, sharpness: Float = 0,
                           commandBuffer: MTLCommandBuffer, filter: DrawFilter? = nil,
                           accessibility: DisplayAccessibility = DisplayAccessibility()) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.label = "Final draw"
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
        var access = accessibility.shaderParams
        enc.setFragmentBytes(&access, length: MemoryLayout<DisplayAccessibility.ShaderParams>.stride, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// Apple's interpolated frames keep 81 % of the fine detail of the game's (GTA VI, ten scenes): one picture out of
    /// two was softer, which shows as a slight shimmer. This gain brings them to 98 %.
    /// With two frames in between (×3), they keep less: 72 %.
    static func appleFrameCrispness(multiplier: Int) -> Float { multiplier == 3 ? 1.3 : (multiplier == 4 ? 0.8 : 0.7) }

    /// DualStream's network brings back more of a crisp picture than of a soft one: added pictures need a little more to
    /// come out like the game's (98 % of their detail otherwise, 100 % with it).
    static let crispnessBeforeSuperResolution: Float = 1.15
    /// Share of the "Details" setting kept before DualStream's network.
    static let detailBeforeSuperResolution: Float = 0.7

    /// False once the GPU proved too slow for the larger MetalFX size below (set by the presenter).
    var hasRoomForLargeMetalFX = true

    /// Size MetalFX computes the picture at: a quarter larger than asked (4K at most, three times the stream at
    /// most), then reduced by the final draw. Straight to the size asked for, it sharpens far too much: 132 % of the
    /// real detail, with outlines. Reduced: 106 %, and 2.4 dB closer to the real picture. Half as large again gives
    /// 0.4 dB more, but doubled the wait at 30 FPS on an M3 (9 to 17 ms).
    static func metalFXSize(source: (Int, Int), asked: (Int, Int)) -> (Int, Int) {
        let w = Double(asked.0), h = Double(asked.1)
        guard w > 0, h > 0, asked.0 > source.0 || asked.1 > source.1 else { return asked }
        let k = min(1.25, 3840 / w, 2160 / h, 3 * Double(source.0) / w, 3 * Double(source.1) / h)
        // Hardly larger: the reduction would only soften the picture.
        guard k > 1.1 else { return asked }
        return (Int((w * k).rounded()), Int((h * k).rounded()))
    }

    /// GPU work for one new source frame, before the final draw: conversion (with fused artifact reduction /
    /// denoise), optional temporal filter, upscale. Returns the texture to draw and the objects that must stay
    /// alive until the command buffer completes.
    public func encodeProcess(_ pixelBuffer: CVPixelBuffer, working: MTLTexture, settings s: FrameEnhancementSettings,
                              viewportSize: (Int, Int), isSource: Bool, streamWidth: Int? = nil, crispness: Float = 0,
                              commandBuffer cb: MTLCommandBuffer) -> (MTLTexture, [AnyObject])? {
        let requested = s.upscaleTarget(source: (working.width, working.height), viewport: viewportSize)
        let learnt = s.upscaler == .dualStream && superResolution != nil && (requested.0 > working.width || requested.1 > working.height)
        // Already enlarged by the network, which cleans what these filters are for.
        let neural = streamWidth.map { $0 < working.width } ?? false
        guard let keep = encodeConversion(pixelBuffer, into: working, artifacts: neural || learnt ? .off : s.artifactReduction, denoise: neural || learnt ? .off : s.denoise,
                                          crispness: learnt ? crispness * Self.crispnessBeforeSuperResolution : crispness, commandBuffer: cb) else {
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
        var up = requested
        if hasRoomForLargeMetalFX && supportsMetalFXSpatial && s.upscaler.enlarger(afterNetwork: neural) == .metalFXSpatial {
            up = Self.metalFXSize(source: (working.width, working.height), asked: up)
        }
        // The network smooths the edges itself.
        if s.upscaler != .off && !neural { image = encodeEdges(image, amount: s.edges, commandBuffer: cb) }
        // Before the enlargement: as visible there as after it, for a fraction of the pixels (a quarter in 4K).
        // DualStream's network brings fine texture back itself: less of it is needed.
        let detail = learnt ? s.detail * Self.detailBeforeSuperResolution : s.detail
        if s.upscaler != .off { image = encodeDetail(image, amount: detail, sourceWidth: streamWidth ?? working.width, commandBuffer: cb) }
        // The network's picture is within a few percent of the output: the final draw does the rest at no cost.
        let closeEnough = neural && Double(up.0) < Double(working.width) * 1.1
        let display = closeEnough ? image : encodeUpscale(image, upscaler: s.upscaler.enlarger(afterNetwork: neural), width: up.0, height: up.1, commandBuffer: cb)
        flushTextureCacheIfNeeded()
        return (display, keep + [pixelBuffer])
    }

    /// Whole chain for one frame into `drawable` (benchmarks and tests; the presenter keeps the processed
    /// texture between the two halves, so a repeated refresh only redraws).
    public func encodeFrame(_ pixelBuffer: CVPixelBuffer, working: MTLTexture, settings s: FrameEnhancementSettings,
                            viewport: MTLViewport, drawable: MTLTexture, isSource: Bool, streamWidth: Int? = nil, commandBuffer cb: MTLCommandBuffer) -> [AnyObject]? {
        let size = (Int(viewport.width.rounded()), Int(viewport.height.rounded()))
        guard let (display, keep) = encodeProcess(pixelBuffer, working: working, settings: s, viewportSize: size,
                                                  isSource: isSource, streamWidth: streamWidth, commandBuffer: cb) else { return nil }
        encodeDraw(display, to: drawable, viewport: viewport, sharpness: s.sharpness, commandBuffer: cb,
                   accessibility: s.accessibility)
        return keep
    }

    /// GPU passes run per new frame with these settings (diagnostics): conversion (filters fused), optional
    /// temporal filter, optional upscaler, final draw (sharpening fused).
    public static func passCount(_ s: FrameEnhancementSettings, upscaling: Bool) -> Int {
        var n = 2
        if s.temporalDenoise && s.frameGeneration == .off { n += 1 }
        if upscaling && s.upscaler != .off { n += 1 }
        if s.upscaler != .off && s.detail > 0.001 { n += 1 }
        if s.upscaler != .off && s.edges > 0.001 { n += 1 }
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
        float3 rgb = dsConvertAt(lumaTex, chromaTex, p, s, lp);
        if (p.code.w > 0.0) {
            // Generated frame, softer than the game's: its own fine detail, stronger. Kept between the darkest and
            // the brightest neighbour, so that no outline appears.
            int2 m = int2(lumaTex.get_width() - 1, lumaTex.get_height() - 1);
            float y = lumaTex.read(lp).r, sum = 0.0, lo = y, hi = y;
            for (int i = 0; i < 9; i++) {
                int2 o = int2(i % 3 - 1, i / 3 - 1);
                float v = lumaTex.read(uint2(clamp(int2(lp) + o, int2(0), m))).r;
                sum += v * float((2 - abs(o.x)) * (2 - abs(o.y)));
                lo = min(lo, v); hi = max(hi, v);
            }
            float made = clamp(y + p.code.w * (y - sum / 16.0), lo, hi);
            rgb = saturate(rgb + (made - y) * p.code.x / p.code.z);
        }
        outTex.write(float4(rgb, 1.0), gid);
    }

    // ---- Compression artifact reduction + flat-area denoise (shared by the fused and separate kernels) ----
    // 5x5 bilateral filter: small differences (codec noise around edges, block steps in gradients, noise in
    // flat areas) are averaged, large ones (real edges, textures) keep a weight ~0 and stay intact. It only
    // acts where codec noise is what we see: a flat neighbourhood, or a flat side next to a strong edge
    // (ringing / mosquito noise). Textured areas are left untouched.
    // f.x: range sigma, f.y: amount next to strong edges (artifacts), f.z: amount in flat areas (denoise).
    // One neighbour; `near` is its weight for its distance, exp(-0.2222 d²). Written out rather than looped over: this
    // is the costliest part of the conversion.
    #define DS_TAP(FETCH, dx, dy, near, mn, mx) \
        sv = FETCH(dx, dy); mn = min(mn, sv.a); mx = max(mx, sv.a); e = sv.rgb - c.rgb; \
        w = near * exp(-dot(e, e)); acc += e * w; wsum += w;
    // In half precision, on differences already divided by the range: they stay well inside what it can hold.
    // FETCH gives the colours times dsFilterScale, and the luma as it is.
    static half3 dsFilterScale(constant float4 &f) { return half3(sqrt(float3(0.3, 0.55, 0.15) * 0.5) / f.x); }
    #define DS_FILTER_BODY(FETCH) \
        half3 acc = half3(0.0h); half wsum = 1.0h; \
        half mn3 = c.a, mx3 = c.a, mn5, mx5; \
        half4 sv; half3 e; half w; \
        DS_TAP(FETCH, -1, -1, 0.64118h, mn3, mx3) DS_TAP(FETCH, 0, -1, 0.80074h, mn3, mx3) DS_TAP(FETCH, 1, -1, 0.64118h, mn3, mx3) \
        DS_TAP(FETCH, -1, 0, 0.80074h, mn3, mx3) DS_TAP(FETCH, 1, 0, 0.80074h, mn3, mx3) \
        DS_TAP(FETCH, -1, 1, 0.64118h, mn3, mx3) DS_TAP(FETCH, 0, 1, 0.80074h, mn3, mx3) DS_TAP(FETCH, 1, 1, 0.64118h, mn3, mx3) \
        mn5 = mn3; mx5 = mx3; \
        /* Strong texture or edge under the pixel: left as it is (selfFlat is 0), the wider ring has no say. */ \
        if (mx3 - mn3 < 0.09h) { \
        DS_TAP(FETCH, -2, -2, 0.16905h, mn5, mx5) DS_TAP(FETCH, -1, -2, 0.32923h, mn5, mx5) DS_TAP(FETCH, 0, -2, 0.41116h, mn5, mx5) \
        DS_TAP(FETCH, 1, -2, 0.32923h, mn5, mx5) DS_TAP(FETCH, 2, -2, 0.16905h, mn5, mx5) \
        DS_TAP(FETCH, -2, -1, 0.32923h, mn5, mx5) DS_TAP(FETCH, 2, -1, 0.32923h, mn5, mx5) \
        DS_TAP(FETCH, -2, 0, 0.41116h, mn5, mx5) DS_TAP(FETCH, 2, 0, 0.41116h, mn5, mx5) \
        DS_TAP(FETCH, -2, 1, 0.32923h, mn5, mx5) DS_TAP(FETCH, 2, 1, 0.32923h, mn5, mx5) \
        DS_TAP(FETCH, -2, 2, 0.16905h, mn5, mx5) DS_TAP(FETCH, -1, 2, 0.32923h, mn5, mx5) DS_TAP(FETCH, 0, 2, 0.41116h, mn5, mx5) \
        DS_TAP(FETCH, 1, 2, 0.32923h, mn5, mx5) DS_TAP(FETCH, 2, 2, 0.16905h, mn5, mx5) } \
        half selfFlat = 1.0h - smoothstep(0.03h, 0.09h, mx3 - mn3); \
        half edgeNear = smoothstep(0.10h, 0.25h, mx5 - mn5); \
        half amount = selfFlat * mix(half(f.z), half(f.y), edgeNear); \
        half3 filtered = (c.rgb + acc / wsum * amount) / scale;

    // Chroma for a 16x16 tile and its apron: each group reads the samples it needs once, instead of eleven texture
    // reads per pixel. Same interpolation as dsChromaCatmullRom (Catmull-Rom, clamped to the 2x2 nearest samples).
    #define DS_CHROMA_SIDE 14
    static void dsLoadChroma(texture2d<float, access::read> tex, threadgroup half2 *tile, int2 base, uint index) {
        if (index >= DS_CHROMA_SIDE * DS_CHROMA_SIDE) return;
        int2 m = int2(tex.get_width() - 1, tex.get_height() - 1);
        int2 at = base + int2(int(index % DS_CHROMA_SIDE), int(index / DS_CHROMA_SIDE));
        tile[index] = half2(tex.read(uint2(clamp(at, int2(0), m))).rg - 0.5);
    }
    static float2 dsTileChroma(threadgroup const half2 *tile, int2 base, float2 pos) {
        float2 whole = floor(pos);
        half4 wx = half4(dsCatmullRomWeights(pos.x - whole.x)), wy = half4(dsCatmullRomWeights(pos.y - whole.y));
        int2 at = int2(whole) - 1 - base;
        half2 row[4], near[4];
        for (int y = 0; y < 4; y++) {
            int k = (at.y + y) * DS_CHROMA_SIDE + at.x;
            half2 a = tile[k], b = tile[k + 1], c = tile[k + 2], d = tile[k + 3];
            row[y] = a * wx.x + b * wx.y + c * wx.z + d * wx.w;
            if (y == 1) { near[0] = b; near[1] = c; }
            if (y == 2) { near[2] = b; near[3] = c; }
        }
        half2 v = row[0] * wy.x + row[1] * wy.y + row[2] * wy.z + row[3] * wy.w;
        half2 lo = min(min(near[0], near[1]), min(near[2], near[3])), hi = max(max(near[0], near[1]), max(near[2], near[3]));
        return float2(clamp(v, lo, hi)) + 0.5;
    }
    static float3 dsToRGB(float luma, float2 chroma, constant DSYUVParams &p) {
        float y = (luma * p.code.x - p.code.y) / p.code.z;
        float2 c = (chroma * p.code.x - p.chroma.x) / p.chroma.y;
        return saturate(float3(y + p.matrix.x * c.y, y - p.matrix.y * c.x - p.matrix.z * c.y, y + p.matrix.w * c.x));
    }

    // Conversion + artifact reduction + denoise in one pass. Each 16x16 threadgroup converts its tile plus a
    // 2-pixel apron (20x20) into threadgroup memory once, then filters from there: no intermediate texture,
    // no second read/write of the frame.
    kernel void dsYUVToRGBFiltered(texture2d<float, access::read> lumaTex [[texture(0)]],
                                   texture2d<float, access::read> chromaTex [[texture(1)]],
                                   texture2d<float, access::write> outTex [[texture(2)]],
                                   constant DSYUVParams &p [[buffer(0)]],
                                   constant float4 &f [[buffer(1)]],
                                   uint2 tgid [[threadgroup_position_in_grid]],
                                   uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup half4 tile[400]; // RGB divided by the filter's range, luma
        half3 scale = dsFilterScale(f);
        threadgroup half2 chroma[DS_CHROMA_SIDE * DS_CHROMA_SIDE];
        int2 maxP = int2(lumaTex.get_width() - 1, lumaTex.get_height() - 1);
        int2 origin = int2(tgid) * 16 - 2;
        int2 base = int2(floor(float2(origin) * 0.5 - p.chroma.zw)) - 1;
        dsLoadChroma(chromaTex, chroma, base, tid.y * 16 + tid.x);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid.y * 16 + tid.x; i < 400u; i += 256u) {
            int2 tp = clamp(origin + int2(int(i % 20u), int(i / 20u)), int2(0), maxP);
            float3 rgb = dsToRGB(lumaTex.read(uint2(tp)).r, dsTileChroma(chroma, base, float2(tp) * 0.5 - p.chroma.zw), p);
            tile[i] = half4(half3(rgb) * scale, half(dsLuma(rgb)));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint2 gid = tgid * 16 + tid;
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int2 t0 = int2(tid) + 2;
        #define DS_TILE_FETCH(dx, dy) tile[at + (dy) * 20 + (dx)]
        int at = t0.y * 20 + t0.x;
        half4 c = tile[at];
        DS_FILTER_BODY(DS_TILE_FETCH)
        outTex.write(float4(float3(filtered), 1.0), gid);
    }

    // Conversion alone, by the same tiles; with the crispness of generated frames (see dsYUVToRGB).
    kernel void dsYUVToRGBTiled(texture2d<float, access::read> lumaTex [[texture(0)]],
                                texture2d<float, access::read> chromaTex [[texture(1)]],
                                texture2d<float, access::write> outTex [[texture(2)]],
                                constant DSYUVParams &p [[buffer(0)]],
                                constant int &firstLine [[buffer(1)]],
                                uint2 tgid [[threadgroup_position_in_grid]],
                                uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float tile[324]; // luma, 1-pixel apron
        threadgroup half2 chroma[DS_CHROMA_SIDE * DS_CHROMA_SIDE];
        int2 maxP = int2(lumaTex.get_width() - 1, lumaTex.get_height() - 1);
        int2 origin = int2(tgid) * 16 + int2(0, firstLine);
        int2 base = int2(floor(float2(origin) * 0.5 - p.chroma.zw)) - 1;
        uint index = tid.y * 16 + tid.x;
        dsLoadChroma(chromaTex, chroma, base, index);
        for (uint i = index; i < 324u; i += 256u) {
            tile[i] = lumaTex.read(uint2(clamp(origin - 1 + int2(int(i % 18u), int(i / 18u)), int2(0), maxP))).r;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint2 gid = tgid * 16 + tid;
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int at = int(tid.y + 1) * 18 + int(tid.x + 1);
        float y = tile[at];
        float3 rgb = dsToRGB(y, dsTileChroma(chroma, base, float2(int2(gid) + int2(0, firstLine)) * 0.5 - p.chroma.zw), p);
        if (p.code.w > 0.0) {
            float sum = 0.0, lo = y, hi = y;
            for (int i = 0; i < 9; i++) {
                int2 o = int2(i % 3 - 1, i / 3 - 1);
                float v = tile[at + o.y * 18 + o.x];
                sum += v * float((2 - abs(o.x)) * (2 - abs(o.y)));
                lo = min(lo, v); hi = max(hi, v);
            }
            float made = clamp(y + p.code.w * (y - sum / 16.0), lo, hi);
            rgb = saturate(rgb + (made - y) * p.code.x / p.code.z);
        }
        outTex.write(float4(rgb, 1.0), gid);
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
    static half4 dsWithLuma(float3 c, half3 scale) { return half4(half3(c) * scale, half(dsLuma(c))); }
    kernel void dsDering(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant float4 &f [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int2 sz = int2(src.get_width(), src.get_height());
        if (int(gid.x) >= sz.x || int(gid.y) >= sz.y) return;
        int2 m = sz - 1;
        half3 scale = dsFilterScale(f);
        half4 c = dsWithLuma(src.read(gid).rgb, scale);
        #define DS_TEX_FETCH(dx, dy) dsWithLuma(src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m))).rgb, scale)
        DS_FILTER_BODY(DS_TEX_FETCH)
        dst.write(float4(float3(filtered), 1.0), gid);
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

    // ---- Edges: the direction of each edge (structure tensor, half size), then an average along it ----
    kernel void dsEdgeMap(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          sampler s [[sampler(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        float2 px = 1.0 / float2(src.get_width(), src.get_height());
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        float a = dsLuma(src.sample(s, uv + float2(-1, -1) * px).rgb), b = dsLuma(src.sample(s, uv + float2(1, -1) * px).rgb);
        float c = dsLuma(src.sample(s, uv + float2(-1, 1) * px).rgb), d = dsLuma(src.sample(s, uv + float2(1, 1) * px).rgb);
        float2 g = float2((b + d) - (a + c), (c + d) - (a + b)) * 0.5;
        dst.write(float4(g.x * g.x, g.y * g.y, g.x * g.y, 0.0), gid);
    }
    kernel void dsEdges(texture2d<float, access::sample> src [[texture(0)]],
                        texture2d<float, access::sample> map [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant float &amount [[buffer(0)]],
                        sampler s [[sampler(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        float2 px = 1.0 / float2(dst.get_width(), dst.get_height());
        float2 uv = (float2(gid) + 0.5) * px;
        float4 c = src.read(gid);
        // The steps of a staircase must average out: directions are gathered over about ten pixels.
        float2 mpx = 1.0 / float2(map.get_width(), map.get_height());
        float3 t = map.sample(s, uv).xyz * 0.25;
        t += (map.sample(s, uv + float2(1.2, 0) * mpx).xyz + map.sample(s, uv - float2(1.2, 0) * mpx).xyz
            + map.sample(s, uv + float2(0, 1.2) * mpx).xyz + map.sample(s, uv - float2(0, 1.2) * mpx).xyz) * 0.125;
        t += (map.sample(s, uv + float2(1.8, 1.8) * mpx).xyz + map.sample(s, uv - float2(1.8, 1.8) * mpx).xyz
            + map.sample(s, uv + float2(1.8, -1.8) * mpx).xyz + map.sample(s, uv - float2(1.8, -1.8) * mpx).xyz) * 0.0625;
        float gap = sqrt((t.x - t.y) * (t.x - t.y) + 4.0 * t.z * t.z), total = t.x + t.y;
        // One clear direction only: corners, letters and foliage have several, and are left alone.
        float one = smoothstep(0.55, 0.85, gap / max(total, 1e-6));
        float strong = smoothstep(0.03, 0.09, sqrt(total));
        float w = amount * one * strong;
        if (w < 0.01) { dst.write(c, gid); return; }
        // Across the edge, then along it.
        float angle = 0.5 * atan2(2.0 * t.z, t.x - t.y);
        float2 along = float2(-sin(angle), cos(angle));
        // Exactly horizontal or vertical: no staircase to remove.
        w *= smoothstep(0.02, 0.07, min(abs(along.x), abs(along.y)));
        float3 sum = c.rgb;
        float weight = 1.0;
        const float share[4] = { 0.88, 0.61, 0.32, 0.14 };
        for (int i = 0; i < 4; i++) {
            float2 o = along * float(i + 1) * px;
            sum += (src.sample(s, uv + o).rgb + src.sample(s, uv - o).rgb) * share[i];
            weight += 2.0 * share[i];
        }
        dst.write(float4(mix(c.rgb, sum / weight, w), 1.0), gid);
    }

    // ---- Detail: texture and relief, at two scales, on the brightness only (colours keep their hue) ----
    // The picture minus a slightly blurred one is its fine texture; minus a wide blur, its relief. Both are added
    // back, except where that would hurt: tiny differences are codec noise (left alone), large ones are real edges
    // (already visible, and more would draw a halo around them).
    kernel void dsDetailBase(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             sampler s [[sampler(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        float2 px = 1.0 / float2(src.get_width(), src.get_height());
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        float y = dsLuma(src.sample(s, uv + float2(-1, -1) * px).rgb) + dsLuma(src.sample(s, uv + float2(1, -1) * px).rgb)
                + dsLuma(src.sample(s, uv + float2(-1, 1) * px).rgb) + dsLuma(src.sample(s, uv + float2(1, 1) * px).rgb);
        dst.write(float4(y * 0.25), gid);
    }
    kernel void dsDetailBlur(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             sampler s [[sampler(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        // 5x5 binomial in 9 bilinear taps.
        float2 px = 1.0 / float2(src.get_width(), src.get_height());
        float2 uv = (float2(gid) + 0.5) * px;
        float w[3] = { 0.3125, 0.375, 0.3125 }, o[3] = { -1.2, 0.0, 1.2 };
        float y = 0.0;
        for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) y += src.sample(s, uv + float2(o[i], o[j]) * px).r * w[i] * w[j];
        dst.write(float4(y), gid);
    }
    static float dsBoost(float d, float noise, float edge) {
        float a = abs(d);
        return d * smoothstep(noise * 0.5, noise * 2.0, a) * exp(-(a * a) / (edge * edge));
    }
    kernel void dsDetail(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::sample> wide [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]],
                         constant float4 &p [[buffer(0)]],
                         sampler s [[sampler(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(dst.get_width(), dst.get_height());
        float2 uv = (float2(gid) + 0.5) / size;
        float3 c = src.read(gid).rgb;
        float y = dsLuma(c);
        // Fine texture: eight neighbours one and a half stream pixels away.
        float2 r = 1.5 * p.y / size;
        float sum = 0.0, lo = y, hi = y;
        const float2 ring[8] = { float2(1, 0), float2(-1, 0), float2(0, 1), float2(0, -1),
                                 float2(0.7071, 0.7071), float2(-0.7071, 0.7071), float2(0.7071, -0.7071), float2(-0.7071, -0.7071) };
        for (int i = 0; i < 8; i++) {
            float v = dsLuma(src.sample(s, uv + ring[i] * r).rgb);
            sum += v; lo = min(lo, v); hi = max(hi, v);
        }
        float fine = y - (sum + y) / 9.0;
        float relief = (sum + y) / 9.0 - wide.sample(s, uv).r;
        // In the dark the same step is far more visible, and so is codec noise.
        float shade = smoothstep(0.0, 0.25, y);
        float gain = p.x * mix(0.45, 1.0, shade);
        float made = y + gain * (2.4 * dsBoost(fine, 0.006, 0.10) + 0.9 * dsBoost(relief, 0.004, 0.14));
        // Little room past what the neighbours show: crisp, without a bright or dark outline.
        float room = 0.16 * min(hi - lo, 0.15) + 0.015 * p.x;
        made = clamp(made, lo - room, hi + room);
        // Same change on the three channels, scaled: hue and saturation stay.
        float k = clamp(made / max(y, 1e-3), 0.5, 1.8);
        float3 scaled = c * k, shifted = c + (made - y);
        dst.write(float4(saturate(mix(shifted, scaled, 0.6)), 1.0), gid);
    }

    // ---- AMD FidelityFX Super Resolution 1.0 (MIT licence) — EASU, ported to Metal ----
    // Half precision, as AMD's own FsrEasuH (the picture has 10 bits at most; positions stay in float).
    static half3 fsrTap(texture2d<half, access::read> t, int2 p, int2 maxP) {
        return t.read(uint2(clamp(p, int2(0), maxP))).rgb;
    }
    static half fsrLuma(half3 c) { return c.b * 0.5h + (c.r * 0.5h + c.g); }

    static void fsrEasuSet(thread half2 &dir, thread half &len, half w,
                           half lA, half lB, half lC, half lD, half lE) {
        half dc = lD - lC;
        half cb = lC - lB;
        half lenX = max(abs(dc), abs(cb));
        lenX = 1.0h / max(lenX, 1e-4h);
        half dirX = lD - lB;
        dir.x += dirX * w;
        lenX = saturate(abs(dirX) * lenX);
        lenX *= lenX;
        len += lenX * w;
        half ec = lE - lC;
        half ca = lC - lA;
        half lenY = max(abs(ec), abs(ca));
        lenY = 1.0h / max(lenY, 1e-4h);
        half dirY = lE - lA;
        dir.y += dirY * w;
        lenY = saturate(abs(dirY) * lenY);
        lenY *= lenY;
        len += lenY * w;
    }

    static void fsrEasuTap(thread half3 &aC, thread half &aW, half2 off, half2 dir,
                           half2 len2, half lob, half clp, half3 c) {
        half2 v;
        v.x = off.x * dir.x + off.y * dir.y;
        v.y = off.x * (-dir.y) + off.y * dir.x;
        v *= len2;
        half d2 = min(v.x * v.x + v.y * v.y, clp);
        half wB = (2.0h / 5.0h) * d2 - 1.0h;
        half wA = lob * d2 - 1.0h;
        wB *= wB;
        wA *= wA;
        wB = (25.0h / 16.0h) * wB - (25.0h / 16.0h - 1.0h);
        half w = wB * wA;
        aC += c * w;
        aW += w;
    }

    kernel void dsFsrEasu(texture2d<half, access::read> src [[texture(0)]],
                          texture2d<half, access::write> dst [[texture(1)]],
                          constant float4 &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= uint(p.z) || gid.y >= uint(p.w)) return;
        float2 at = (float2(gid) + 0.5) * (p.xy / p.zw) - 0.5;
        float2 fp = floor(at);
        at -= fp;
        int2 o = int2(fp);
        int2 m = int2(p.xy) - 1;
        half2 pp = half2(at);
        half3 b = fsrTap(src, o + int2(0, -1), m), c = fsrTap(src, o + int2(1, -1), m);
        half3 e = fsrTap(src, o + int2(-1, 0), m), f = fsrTap(src, o, m);
        half3 g = fsrTap(src, o + int2(1, 0), m), h = fsrTap(src, o + int2(2, 0), m);
        half3 i = fsrTap(src, o + int2(-1, 1), m), j = fsrTap(src, o + int2(0, 1), m);
        half3 k = fsrTap(src, o + int2(1, 1), m), l = fsrTap(src, o + int2(2, 1), m);
        half3 n = fsrTap(src, o + int2(0, 2), m), oo = fsrTap(src, o + int2(1, 2), m);
        half bL = fsrLuma(b), cL = fsrLuma(c), eL = fsrLuma(e), fL = fsrLuma(f);
        half gL = fsrLuma(g), hL = fsrLuma(h), iL = fsrLuma(i), jL = fsrLuma(j);
        half kL = fsrLuma(k), lL = fsrLuma(l), nL = fsrLuma(n), oL = fsrLuma(oo);

        half2 dir = half2(0.0h);
        half len = 0.0h;
        fsrEasuSet(dir, len, (1.0h - pp.x) * (1.0h - pp.y), bL, eL, fL, gL, jL);
        fsrEasuSet(dir, len, pp.x * (1.0h - pp.y),         cL, fL, gL, hL, kL);
        fsrEasuSet(dir, len, (1.0h - pp.x) * pp.y,         fL, iL, jL, kL, nL);
        fsrEasuSet(dir, len, pp.x * pp.y,                 gL, jL, kL, lL, oL);

        half2 dir2 = dir * dir;
        half dirR = dir2.x + dir2.y;
        bool zro = dirR < (1.0h / 32768.0h);
        dirR = rsqrt(max(dirR, 1.0h / 32768.0h));
        dirR = zro ? 1.0h : dirR;
        dir.x = zro ? 1.0h : dir.x;
        dir *= dirR;
        len = len * 0.5h;
        len *= len;
        half stretch = (dir.x * dir.x + dir.y * dir.y) / max(max(abs(dir.x), abs(dir.y)), 1e-4h);
        half2 len2 = half2(1.0h + (stretch - 1.0h) * len, 1.0h - 0.5h * len);
        half lob = 0.5h + ((1.0h / 4.0h - 0.04h) - 0.5h) * len;
        half clp = 1.0h / lob;

        half3 mn4 = min(min(f, g), min(j, k));
        half3 mx4 = max(max(f, g), max(j, k));
        half3 aC = half3(0.0h);
        half aW = 0.0h;
        fsrEasuTap(aC, aW, half2( 0.0h, -1.0h) - pp, dir, len2, lob, clp, b);
        fsrEasuTap(aC, aW, half2( 1.0h, -1.0h) - pp, dir, len2, lob, clp, c);
        fsrEasuTap(aC, aW, half2(-1.0h,  1.0h) - pp, dir, len2, lob, clp, i);
        fsrEasuTap(aC, aW, half2( 0.0h,  1.0h) - pp, dir, len2, lob, clp, j);
        fsrEasuTap(aC, aW, half2( 0.0h,  0.0h) - pp, dir, len2, lob, clp, f);
        fsrEasuTap(aC, aW, half2(-1.0h,  0.0h) - pp, dir, len2, lob, clp, e);
        fsrEasuTap(aC, aW, half2( 1.0h,  1.0h) - pp, dir, len2, lob, clp, k);
        fsrEasuTap(aC, aW, half2( 2.0h,  1.0h) - pp, dir, len2, lob, clp, l);
        fsrEasuTap(aC, aW, half2( 2.0h,  0.0h) - pp, dir, len2, lob, clp, h);
        fsrEasuTap(aC, aW, half2( 1.0h,  0.0h) - pp, dir, len2, lob, clp, g);
        fsrEasuTap(aC, aW, half2( 1.0h,  2.0h) - pp, dir, len2, lob, clp, oo);
        fsrEasuTap(aC, aW, half2( 0.0h,  2.0h) - pp, dir, len2, lob, clp, n);
        half3 pix = min(mx4, max(mn4, aC / aW));
        dst.write(half4(pix, 1.0h), gid);
    }

    // ---- AMD FSR 1.0 — RCAS (robust contrast-adaptive sharpening) with FSR_RCAS_DENOISE ----
    // Used inside the final draw. b/d/f/h: up/left/right/down neighbours, e: centre. The result is clamped to
    // the range of those five taps (no halo, no overshoot); the denoise term lowers sharpening where the centre
    // is noise rather than an edge, so macroblocks and mosquito noise are not amplified.
    static float rcasLuma(float3 c) { return c.b * 0.5 + (c.r * 0.5 + c.g); }
    static float3 dsRcas(float3 b, float3 d, float3 e, float3 f, float3 h, float sharpness) {
        float bL = rcasLuma(b), dL = rcasLuma(d), eL = rcasLuma(e), fL = rcasLuma(f), hL = rcasLuma(h);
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

    // Accessibility (display only): colour-vision matrix in linear light, then soft mid-tone contrast that
    // keeps black and white (no clipped detail) and a light saturation lift. Skipped entirely when off.
    struct DSAccessParams { float4 r0; float4 r1; float4 r2; float4 opt; };
    static float3 dsAccessibility(float3 c, constant DSAccessParams &ax) {
        if (ax.opt.x > 0.5) {
            float3 lin = pow(max(c, 0.0), 2.2);
            float3 m = float3(dot(ax.r0.xyz, lin), dot(ax.r1.xyz, lin), dot(ax.r2.xyz, lin));
            c = pow(saturate(m), 1.0 / 2.2);
        }
        if (ax.opt.y > 0.0) {
            c = c + ax.opt.y * (c - 0.5) * 4.0 * c * (1.0 - c);
            float y = dot(c, float3(0.2126, 0.7152, 0.0722));
            c = saturate(float3(y) + (c - y) * ax.opt.z);
        }
        return c;
    }

    fragment float4 dsFullscreenFragment(DSVOut in [[stage_in]],
                                         texture2d<float> tex [[texture(0)]],
                                         sampler s [[sampler(0)]],
                                         constant float4 &p [[buffer(0)]],
                                         constant float4 &sh [[buffer(1)]],
                                         constant DSAccessParams &ax [[buffer(2)]]) {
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
        c = dsAccessibility(c, ax);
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
    private let extras: AppleFrameExtras?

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
        self.extras = AppleFrameExtras(width: width, height: height, count: count)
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
        // Same colour description as the game's frames, or they would be converted differently.
        for b in destBuffers { CVBufferPropagateAttachments(current, b) }
        let made = destBuffers
        guard let extras else {
            processor.process(parameters: params) { _, error in completion(error == nil ? made : nil) }
            return
        }
        // Both at the same time, the slower first: the GPU has done its part long before the model answers.
        let both = BothDone { modelWorked, seen in
            if !modelWorked { completion(nil); return }
            // Scene change: nothing is made up, the old scene stays until the new one arrives.
            if seen?.sceneChanged == true { completion([]); return }
            if let seen { extras.repair(made, seen) }
            completion(made)
        }
        processor.process(parameters: params) { _, error in both.modelAnswered(error == nil) }
        extras.look(previous: previous, current: current) { both.gpuAnswered($0) }
    }

    /// Runs its closure once, on the thread of the last of the two answers: no extra hop between queues.
    private final class BothDone: @unchecked Sendable {
        private let lock = NSLock()
        private var model: Bool?
        private var gpu: AppleFrameExtras.Seen??
        private let then: (Bool, AppleFrameExtras.Seen?) -> Void

        init(_ then: @escaping (Bool, AppleFrameExtras.Seen?) -> Void) { self.then = then }

        func modelAnswered(_ worked: Bool) { answer { model = worked } }
        func gpuAnswered(_ seen: AppleFrameExtras.Seen?) { answer { gpu = .some(seen) } }

        private func answer(_ note: () -> Void) {
            lock.lock()
            note()
            let (m, g) = (model, gpu)
            lock.unlock()
            if let m, let g { then(m, g) }
        }
    }
}

/// What our own engine adds to the frames of Apple's model, in one GPU job per game frame.
///
/// - The model always answers, even when the two frames have nothing in common (it then melts one scene into the
///   other): this check decides whether its frames can be shown.
/// - Beyond the edges of the picture, the model reads zeros, which are green in video. With 1080 lines (it works on
///   64-pixel blocks), a green line flickered along the bottom; along the top, when the camera looks up. It refuses any
///   other size close to 1080, so the lines at both edges come from our own engine.
final class AppleFrameExtras: @unchecked Sendable {
    struct Seen {
        var sceneChanged = false
        /// Which of the turning buffers holds our lines for these frames.
        fileprivate var slot = 0
    }

    private let check: MetalOpticalFlowFrameGenerator
    private let bands: [EdgeBand]
    private let count: Int
    private var turn = 0

    init?(width: Int, height: Int, count: Int) {
        // One set of shaders, one queue and one texture cache for all three.
        guard let check = MetalOpticalFlowFrameGenerator(width: width, height: height, count: count) else { return nil }
        self.check = check
        self.count = count
        var bands: [EdgeBand] = []
        if height % 64 != 0, let bottom = EdgeBand(width: width, height: height, count: count, isTop: false, sharing: check) { bands.append(bottom) }
        if let top = EdgeBand(width: width, height: height, count: count, isTop: true, sharing: check) { bands.append(top) }
        self.bands = bands
    }

    /// Nil when the GPU could not do it: the model's frames are then shown as they are.
    func look(previous: CVPixelBuffer, current: CVPixelBuffer, completion: @escaping (Seen?) -> Void) {
        guard let cb = check.queue.makeCommandBuffer(),
              var keep = check.encodeSceneCheck(previous: previous, current: current, commandBuffer: cb) else { completion(nil); return }
        cb.label = "Around Apple's frames"
        turn = (turn + 1) % EdgeBand.slots
        let slot = turn
        for band in bands { keep += band.encode(previous: previous, current: current, slot: slot, commandBuffer: cb) }
        let hold = GPUHold(keep, owner: check.images), check = check
        cb.addCompletedHandler { buffer in
            _ = hold
            completion(buffer.status == .completed ? Seen(sceneChanged: check.sceneChanged, slot: slot) : nil)
        }
        cb.commit()
    }

    /// Writes our lines over those of the model at both edges.
    func repair(_ made: [CVPixelBuffer], _ seen: Seen) {
        for (i, buffer) in made.enumerated() where i < count {
            CVPixelBufferLockBaseAddress(buffer, [])
            for band in bands { band.repair(buffer, index: i, slot: seen.slot) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
    }
}

/// The top or the bottom of the picture, interpolated by our own engine for the lines another engine gets wrong.
/// It works on this part only: enough to follow what moves there, for a fraction of the time.
private final class EdgeBand {
    /// Lines the motion is searched in.
    private static let lines = 256
    private static let bottomLines = 32
    private static let topLines = 20
    /// The lines furthest from the edge, blended to hide the seam.
    private static let blendedLines = 12
    /// A job given up for being late may still be read while the next one is written.
    static let slots = 3

    private let engine: MetalOpticalFlowFrameGenerator
    private let width: Int
    private let height: Int
    private let count: Int
    private let isTop: Bool
    /// Lines replaced at this edge.
    private let repaired: Int
    /// The band as made, then its brightness and its colours as a video frame stores them, ready to be copied.
    private let targets: [MTLTexture]
    private let results: [MTLBuffer]
    /// False when the frame is in a format these lines cannot be written in, slot after slot.
    private var usable = [Bool](repeating: false, count: EdgeBand.slots)

    init?(width: Int, height: Int, count: Int, isTop: Bool, sharing other: MetalOpticalFlowFrameGenerator) {
        guard width % 2 == 0, height % 2 == 0, height > Self.lines,
              let engine = MetalOpticalFlowFrameGenerator(width: width, height: Self.lines, count: count, sharing: other) else { return nil }
        repaired = isTop ? Self.topLines : Self.bottomLines
        engine.neededLines = isTop ? 0..<repaired : (Self.lines - repaired)..<Self.lines
        engine.firstLine = isTop ? 0 : height - Self.lines
        self.engine = engine
        self.width = width
        self.height = height
        self.count = count
        self.isTop = isTop
        targets = (0..<count).compactMap { _ in engine.images.makeTexture(width: width, height: Self.lines, format: .bgra8Unorm, usage: [.shaderRead, .shaderWrite]) }
        let size = width * repaired * 3 / 2 * count
        results = (0..<Self.slots).compactMap { _ in engine.images.device.makeBuffer(length: size, options: .storageModeShared) }
        guard targets.count == count, results.count == Self.slots else { return nil }
    }

    /// Adds the making of these lines to a GPU job. Returns what must stay alive until it is done.
    func encode(previous: CVPixelBuffer, current: CVPixelBuffer, slot: Int, commandBuffer cb: MTLCommandBuffer) -> [AnyObject] {
        let format = CVPixelBufferGetPixelFormatType(current)
        usable[slot] = false
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              let keep = engine.encodeBetween(previous: previous, current: current, into: targets, commandBuffer: cb) else { return [] }
        // The conversion our engine applied, the other way round.
        let matrix = YCbCrDescription.of(current).shaderParams.matrix
        let kr = 1 - matrix.x / 2, kb = 1 - matrix.w / 2, full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        usable[slot] = engine.encodeVideoLines(targets, first: isTop ? 0 : Self.lines - repaired, lines: repaired, into: results[slot],
                                               weights: SIMD4(kr, 1 - kr - kb, kb, 0), toBlue: matrix.w, toRed: matrix.x, fullRange: full, commandBuffer: cb)
        return keep
    }

    /// `made` is locked by the caller.
    func repair(_ made: CVPixelBuffer, index: Int, slot: Int) {
        guard usable[slot], CVPixelBufferGetPlaneCount(made) == 2, CVPixelBufferGetWidth(made) >= width, CVPixelBufferGetHeight(made) >= height,
              let luma = CVPixelBufferGetBaseAddressOfPlane(made, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(made, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(made, 0), chromaRow = CVPixelBufferGetBytesPerRowOfPlane(made, 1)
        let own = results[slot].contents().assumingMemoryBound(to: UInt8.self) + index * width * repaired * 3 / 2
        let first = isTop ? 0 : CVPixelBufferGetHeight(made) - repaired
        for pair in stride(from: 0, to: repaired, by: 2) {
            // 256 = our line alone. The seam is hidden over the lines furthest from the edge.
            let inside = isTop ? repaired - 1 - pair : pair + 1
            let share = Int32(min(256, (Float(inside) / Float(Self.blendedLines) * 256).rounded()))
            let y = first + pair
            ds_blend_bytes(luma + y * lumaRow, own + pair * width, width, share)
            ds_blend_bytes(luma + (y + 1) * lumaRow, own + (pair + 1) * width, width, share)
            ds_blend_bytes(chroma + (y / 2) * chromaRow, own + (repaired + pair / 2) * width, width, share)
        }
    }
}

/// A frame waiting in the jitter buffer, with the time its data was complete (for latency) and whether
/// it is a decoded frame (false = interpolated by frame generation).
struct PacedFrame {
    let pixelBuffer: CVPixelBuffer
    let receivedAt: CFTimeInterval
    let isSource: Bool
    /// When the frame entered the jitter buffer (after generation, if any).
    var readyAt: CFTimeInterval = 0
    /// When its first packet was received and when it was decoded (0 = unknown).
    var firstPacketAt: CFTimeInterval = 0
    var decodedAt: CFTimeInterval = 0
    /// Size the console sent, when `pixelBuffer` was enlarged by the network.
    var streamSize: (Int, Int)?
    /// Sharpening when drawn, for frames made softer than the game's (0 = none).
    var crispness: Float = 0
}

/// End of the GPU work of one picture: known on a Metal thread, read on a Core Animation one.
private final class DrawnAt: Sendable {
    private let time = OSAllocatedUnfairLock<CFTimeInterval>(initialState: 0)
    var value: CFTimeInterval {
        get { time.withLock { $0 } }
        set { time.withLock { $0 = newValue } }
    }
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
    var losses = PictureLosses()
    /// Game frames decoded since the session started.
    public var decodedFrames = 0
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
    /// Time the super resolution network takes per game frame, smoothed (0 when it does not run).
    public var neuralMs: Double = 0
    /// The network was too slow for this Mac: FSR 1 replaces it for a while.
    public var neuralPaused = false
    /// Technology that actually enlarged the last frame ("MetalFX", "FSR 1", "bicubique", "aucun").
    public var upscalerName = ""
    /// Breakdown of the pipeline latency of decoded frames, smoothed (ms): decoded → in the jitter
    /// buffer (frame generation waits here), in the jitter buffer → picked by the display link, picked → on screen.
    public var intakeMs: Double = 0
    public var queueMs: Double = 0
    public var presentMs: Double = 0
    /// Time to create the in-between frames of one decoded frame, smoothed (0 when not generating).
    public var generationMs: Double = 0
    /// How long before the display link's target the picture is rendered (learnt late latch), ms.
    public var presentLeadMs: Double = 0
    /// Pictures that reached the screen a refresh later than possible (they make the lead grow).
    public var latePictures = 0
    /// Refresh after the display link's target that pictures are asked for (late latch).
    public var presentOffset = 0
    /// Presentation driven by the former clock (CAMetalDisplayLink): AppKit gave no display link.
    public var formerClock = false
    /// Generations abandoned because the decoded frame could not wait any longer for them.
    public var lateGenerations = 0
    /// Frame generation paused by its governor (too slow for the latency budget, or its frames came too late).
    public var generationPaused = false
    /// Motion Predict (beta): share of the measured motion applied to predicted frames (0 = none shown).
    public var predictionStrength: Double = 0
    /// Motion Predict: error of the prediction / error of repeating the frame, averaged (lower is better;
    /// ≥ 1 means the prediction is no better than repeating the last frame).
    public var predictionErrorRatio: Double = 0
    /// Motion Predict: frames for which prediction was withheld (scene change, wrong predictions).
    public var predictionsWithheld = 0
}

/// Why pictures were thrown away, for the report at the end of a session.
struct PictureLosses: Equatable, Sendable {
    /// The refresh before went by without being handled: two pictures were due at the next one.
    var missedRefresh = 0
    /// Pictures started to take one more or one fewer refresh to be seen.
    var screenDelay = 0
    /// Two pictures due at the same refresh, for another reason.
    var sameRefresh = 0
    /// A newer picture was already there.
    var overtaken = 0

    var missedRefreshes = 0
    var drains = 0
    /// Waits of more than 5 ms for a free surface to draw in, and the longest.
    var slowSurfaces = 0
    var longestSurfaceMs = 0.0
    /// Refreshes whose work started more than 3 ms late, and the worst.
    var lateWakes = 0
    var worstWakeMs = 0.0

    var logLine: String {
        "Images jetées : rafraîchissement manqué \(missedRefresh), délai d'écran changé \(screenDelay), même rafraîchissement \(sameRefresh), doublées \(overtaken)"
            + " • rafraîchissements manqués \(missedRefreshes), laissés exprès \(drains)"
            + String(format: " • surface attendue plus de 5 ms %d fois (au pire %.0f ms), réveils tardifs %d (au pire %.0f ms)",
                     slowSurfaces, longestSurfaceMs, lateWakes, worstWakeMs)
    }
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
    /// Groups the delay is judged on (20 s at 30 FPS). With fewer, the share left uncovered rounds down to
    /// nothing: one late frame in the window was enough to delay all the others.
    static var marginWindow: Int { 600 }
    private var groupsSinceReset = 0
    private var groupsSinceEvaluation = 0
    /// Groups that came too late one after the other, and the smallest delay that would have saved them all.
    private var lateStreak = 0
    private var streakShortfall: CFTimeInterval = .infinity
    /// Groups left before a delay raised at once may come down again.
    private var holdBeforeLowering = 0
    /// Part of the delay raised at once that the clock has not taken over yet (see `slot`).
    private var borrowed: CFTimeInterval = 0
    /// One late group is a hiccup, and costs a picture. Two in a row: the stream now comes later.
    private static var lateStreakLimit: Int { 2 }
    /// 5 s at 30 FPS: a connection that slipped once often does it again shortly after.
    private static var holdLength: Int { 150 }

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
        lateStreak = 0
        streakShortfall = .infinity
        holdBeforeLowering = 0
        borrowed = 0
    }

    /// Jitter-buffer limits for the chosen latency / smoothness settings.
    mutating func applyLimits(lowLatency: Bool, strongPacing: Bool) {
        if lowLatency {
            coverage = MetalVideoPresenter.lowLatencyCoverage
            maxDelay = MetalVideoPresenter.lowLatencyMaxDelay(nominalInterval: nominalInterval)
        } else {
            coverage = strongPacing ? 0.99 : 0.97
            // "Très stable" only: a real connection slips by up to 80 ms on top of the time to generate a frame.
            maxDelay = strongPacing ? 0.15 : 0.12
        }
    }

    /// Pictures now have to leave `change` sooner before they are seen (later when negative): the window takes one more
    /// refresh to show them. Known at once, rather than learnt from the frames that miss their refresh: for a second,
    /// every other picture was lost.
    mutating func leadChanged(by change: CFTimeInterval) {
        guard change != 0 else { return }
        leadTime = max(0, leadTime + change)
        if margins.count >= Self.minimumMargins {
            for i in margins.indices { margins[i] -= change }
            groupsSinceEvaluation = Self.evaluationInterval
        } else if change > 0 {
            delay = min(maxDelay, delay + change)
        }
    }
    private static var minimumMargins: Int { 45 }
    private static var evaluationInterval: Int { 30 }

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
            let correction = max(-0.001, min(0.001, error * 0.03))
            slot += correction
            // The clock is catching up with a slip the delay already covers: counted twice, it is only latency.
            let back = min(borrowed, max(0, correction))
            borrowed -= back
            delay -= back
        }
        lastSlot = slot
        return (last, slot)
    }

    /// When the connection slips, every group comes late until the smoothed clock has followed (1 ms per frame): one
    /// picture in two was lost for up to a second or two. The delay takes the whole step at once instead.
    private mutating func catchUp(margin: CFTimeInterval) {
        guard margin < 0 else {
            lateStreak = 0
            streakShortfall = .infinity
            return
        }
        lateStreak += 1
        streakShortfall = min(streakShortfall, -margin)
        guard lateStreak >= Self.lateStreakLimit else { return }
        let step = ((streakShortfall + 0.001) / refreshPeriod).rounded(.up) * refreshPeriod
        let change = min(step, maxDelay - delay)
        lateStreak = 0
        streakShortfall = .infinity
        guard change > 0 else { return }
        delay += change
        borrowed += change
        for i in margins.indices { margins[i] += change }
        holdBeforeLowering = Self.holdLength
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
            // Sliding window, re-evaluated every 30 groups.
            margins.append(margin)
            if margins.count > Self.marginWindow { margins.removeFirst(margins.count - Self.marginWindow) }
            groupsSinceEvaluation += 1
            holdBeforeLowering = max(0, holdBeforeLowering - 1)
            catchUp(margin: margin)
            if margins.count >= Self.minimumMargins, groupsSinceEvaluation >= Self.evaluationInterval {
                groupsSinceEvaluation = 0
                // Cover `coverage` of groups: the rest costs one repeated frame, not permanent latency.
                let sorted = margins.sorted()
                let low = sorted[min(sorted.count - 1, Int(Double(sorted.count) * (1 - coverage)))]
                var change: CFTimeInterval = 0
                if low < 0.0005 {
                    // Whole refreshes: a smaller step leaves due times at the edge of a refresh, where `select`
                    // pulls them back to the middle and the frames hop from one refresh to the other.
                    let step = ((0.001 - low) / refreshPeriod).rounded(.up) * refreshPeriod
                    change = delay + step <= maxDelay ? step : max(0, min(maxDelay, delay + (0.001 - low)) - delay)
                } else if low > refreshPeriod + 0.002, holdBeforeLowering == 0 {
                    // Whole refreshes to spare: show everything that many refreshes earlier, at once.
                    let spare = ((low - 0.002) / refreshPeriod).rounded(.down) * refreshPeriod
                    change = max(0.001, delay - spare) - delay
                }
                if change != 0 {
                    delay += change
                    if change < 0 { borrowed = max(0, borrowed + change) }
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

    /// Adds predicted frames after the game frame placed at `slot`, `step` apart. They never move or delay
    /// game frames: they are dropped when a newer game frame is already in, or when they would come too late.
    /// Returns how many were kept.
    @discardableResult
    mutating func insertPredicted(_ payloads: [Payload], after slot: CFTimeInterval, step: CFTimeInterval, now: CFTimeInterval) -> Int {
        guard let last = lastSlot, last <= slot + 1e-6 else {
            droppedFrames += payloads.count
            return 0
        }
        var kept = 0
        for (i, p) in payloads.enumerated() {
            let at = slot + delay + step * Double(i + 1)
            // Its display-link callback has passed: it would land on top of the next game frame.
            if at - leadTime < now - 0.002 {
                droppedFrames += 1
                continue
            }
            queue.append(Entry(payload: p, displayAt: at))
            kept += 1
        }
        queue.sort { $0.displayAt < $1.displayAt }
        return kept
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

// MARK: - Frame generation governor

/// Decides how many frames to generate, with latency first.
///
/// An in-between frame can only be shown once the next decoded frame has arrived and been processed: with ×N,
/// that frame waits (N−1)/N of a source interval plus the generation time G before it is shown. So:
/// - in low-latency mode the multiplier is capped at ×2 (`frameMultiplier`: half an interval of waiting instead
///   of up to ¾), and G may use at most half the source interval (beyond that the in-between frame costs more delay than
///   the smoothness it brings);
/// - in any mode, G above 90 % of the interval lowers the multiplier, then pauses generation;
/// - when most generated frames reach the screen too late to be shown, generation only delays the game's
///   own frames: it is paused too. Pauses grow (5 s, 10 s … 60 s) so it never flickers on and off.
/// Motion Predict (beta): how much of the measured motion the predicted frames apply.
///
/// Each new game frame tells how good the last prediction would have been: the generator compares the game
/// frame with the previous one moved along the previous motion vectors (prediction error) and with the
/// previous one as is (error of simply repeating it). Their ratio is the accuracy signal: well under 1 on
/// steady motion (pans, running), near or above 1 on erratic motion, where prediction would only add wrong
/// pictures. A scene change (very different frames) withholds prediction for a couple of frames.
struct PredictionController {
    let level: FramePredictionLevel
    /// Share of the motion applied to the next predicted frames.
    private(set) var strength: Double
    private(set) var emaRatio: Double = 0.6
    private(set) var samples = 0
    private(set) var withheld = 0
    /// The measurement after a scene change used motion measured across it: meaningless, skipped.
    private var ignoreNext = false
    /// The pair just generated crosses a scene change: its predicted frames must not be shown. The
    /// measurement arrives with the generation itself (same GPU job), before they are queued.
    var lastPairWasCut = false

    /// Below this, predicted frames are not shown (the generator still measures, to recover).
    static let minimumStrength = 0.15
    /// Mean luma difference between two frames above which they are taken as a scene change.
    static let sceneCut = 0.10
    /// Below this the picture is still: nothing to learn about the prediction.
    static let stillScene = 0.002

    init(level: FramePredictionLevel) {
        self.level = level
        // Start halfway (adaptive) until the first measurements come in.
        self.strength = level.fixedStrength.map { min($0, 0.5) } ?? 0.5
    }

    var shouldShow: Bool { strength >= Self.minimumStrength }

    /// Ceiling applied to every level: prediction is reduced, then stopped, when it is no better than
    /// repeating the frame (ratio 0.8 → full, 1.1 → none).
    static func safetyCap(_ ratio: Double) -> Double { min(1, max(0, (1.1 - ratio) / 0.3)) }
    /// Adaptive level: full prediction on steady motion (ratio ≤ 0.5), none from 0.95.
    static func adaptiveTarget(_ ratio: Double) -> Double { min(1, max(0, (0.95 - ratio) / 0.45)) }

    mutating func record(predictionError: Double, repeatError: Double) {
        if repeatError > Self.sceneCut {
            lastPairWasCut = true
            ignoreNext = true
            withheld += 1
            return
        }
        lastPairWasCut = false
        if ignoreNext {
            ignoreNext = false
            return
        }
        if repeatError >= Self.stillScene {
            let ratio = predictionError / repeatError
            emaRatio = samples == 0 ? ratio : emaRatio * 0.7 + ratio * 0.3
            samples += 1
        }
        let cap = Self.safetyCap(emaRatio)
        let target = level.fixedStrength.map { min($0, cap) } ?? Self.adaptiveTarget(emaRatio)
        // Down at once (never keep a wrong prediction on screen), up gently.
        strength = target < strength ? target : min(target, strength + 0.1)
        if !shouldShow { withheld += 1 }
    }
}

struct FrameGenerationGovernor {
    private(set) var emaTime: CFTimeInterval = 0
    private(set) var samples = 0
    /// Since the start of the stream, pauses included.
    private(set) var total = 0
    private(set) var pausedUntil: CFTimeInterval = 0
    private(set) var multiplierCap = Int.max
    private(set) var pauses = 0
    /// Generated frames handed to the jitter buffer / actually shown, since the last evaluation.
    private(set) var produced = 0
    private(set) var shown = 0
    /// Generations abandoned because the decoded frame could not wait any longer.
    private(set) var timedOut = 0
    private(set) var pausedForUselessFrames = 0

    static func budget(interval: CFTimeInterval, lowLatency: Bool) -> CFTimeInterval {
        interval * (lowLatency ? 0.5 : 0.9)
    }

    var isPaused: Bool { pausedUntil > 0 }

    mutating func multiplier(wanted: Int, interval: CFTimeInterval, lowLatency: Bool, now: CFTimeInterval) -> Int {
        var m = min(wanted, multiplierCap)
        guard m > 1 else { return 1 }
        if now < pausedUntil { return 1 }
        if pausedUntil > 0 {
            // Pause over: measure again from scratch.
            pausedUntil = 0
            emaTime = 0; samples = 0; produced = 0; shown = 0
        }
        // The first second and a half is slower (the model, the GPU and the video decoder all start at once): just over
        // the budget there is no reason to stop. It used to remove the added pictures for five seconds.
        let settled = lowLatency || total >= 45 || emaTime > interval * 1.3
        if samples >= 8 && settled && emaTime > Self.budget(interval: interval, lowLatency: lowLatency) {
            if m > 2 {
                multiplierCap = m - 1
                m -= 1
            } else {
                pause(now: now)
                return 1
            }
            emaTime = 0
            samples = 0
        } else if produced >= 60 && Double(shown) < Double(produced) * 0.5 {
            pausedForUselessFrames += 1
            pause(now: now)
            return 1
        }
        if produced >= 600 {
            // Sliding: keep the recent behaviour only.
            produced /= 2; shown /= 2
        }
        return m
    }

    private mutating func pause(now: CFTimeInterval) {
        if total < 45 {
            // Right after the first launch, macOS is still loading the model: a short break, which does not count.
            pausedUntil = now + 1
        } else {
            pauses += 1
            pausedUntil = now + min(60, 5 * pow(2, Double(pauses - 1)))
        }
        emaTime = 0; samples = 0; produced = 0; shown = 0
    }

    mutating func recordTime(_ t: CFTimeInterval) {
        // The first runs include model warm-up (much slower): don't judge speed on them.
        samples += 1
        total += 1
        if samples > 3 {
            emaTime = emaTime == 0 ? t : emaTime * 0.8 + t * 0.2
        }
    }

    mutating func recordProduced(_ n: Int) { produced += n }
    mutating func recordShown() { shown += 1 }
    /// The decoded frame could not wait longer than `waited`: generation takes at least that long.
    mutating func recordTimeout(waited: CFTimeInterval) { timedOut += 1; recordTime(waited) }
}

// MARK: - Late-latch presentation

/// Decides how late in each refresh interval the next picture is picked and rendered.
///
/// Measured on an M3 / macOS 27 (60 Hz): a CAMetalDisplayLink calls back three refreshes (≈ 50 ms) before
/// the picture it prepares reaches the screen, whatever `preferredFrameLatency` says. A drawable presented
/// ≈ 10 ms before a display-link target is on screen one refresh after that target (≈ 25 ms after the
/// render): the same picture, 25 ms sooner. How close to the target one can render depends on the Mac,
/// the window (composited or full screen) and the GPU load, so the lead is learnt: it shrinks while
/// pictures reach the screen at the earliest refresh seen, and grows at once when one comes a refresh later.
struct PresentationScheduler {
    /// Time before the display link's target at which the picture is picked and rendered.
    private(set) var lead: CFTimeInterval
    /// Below this lead, pictures were seen to miss their refresh (re-probed slowly).
    private(set) var floorLead: CFTimeInterval
    /// Refresh after the link's target that pictures are asked for (`present(atTime:)`). The system holds a
    /// picture until that time, so a picture can never be seen sooner than asked: an earlier refresh is only
    /// discovered by asking for it, which `probe` does from time to time.
    private(set) var targetOffset = 1
    /// Beyond the first refresh, the window may be on a path that shows a picture one refresh after the time given to
    /// `present(atTime:)`, however early it is. Asking for a later refresh there only makes it later still
    /// (measured: from 1 to 5 refreshes in six seconds, with every drawable waiting for the screen). The time
    /// given is then one refresh before the one expected; harmless on the other paths, where a picture that
    /// comes sooner is adopted by the next probe.
    var asksOneSooner: Bool { targetOffset > 1 }
    /// With three drawables, waiting longer than this holds them all and the renderer stalls.
    static let maxOffset = 3
    private(set) var period: CFTimeInterval
    private(set) var latePictures = 0
    /// True while a few pictures are asked one refresh sooner, to see whether they make it.
    private(set) var probing = false
    private var onTimeStreak = 0
    private var cleanSinceFloor = 0
    /// Grows with each late picture rendered as early as possible, shrinks with each one on time: it only builds up
    /// when more than a quarter are late.
    private var latenessAtMax = 0
    private static let latePictureWeight = 3
    private var warmup = 30
    private var cleanSinceProbe = 0
    private(set) var probeInterval = PresentationScheduler.firstProbeInterval
    private var probeSeen = 0
    private var probeHits = 0
    /// Interval of the next probes once a sooner refresh adopted was lost again: going back and forth is seen, each time.
    private var intervalAfterLoss = PresentationScheduler.firstProbeInterval

    static let minimumLead: CFTimeInterval = 0.0015
    static let stepDown: CFTimeInterval = 0.0005
    static let stepUp: CFTimeInterval = 0.002
    static let firstProbeInterval = 120
    static let maxProbeInterval = 3600
    static let probeLength = 30

    init(period: CFTimeInterval) {
        self.period = max(period, 0.004)
        self.lead = self.period * 0.9
        self.floorLead = Self.minimumLead
    }

    /// Render right after the callback (the safe start, still sooner than the old display link).
    var maxLead: CFTimeInterval { period * 0.9 }
    /// Refreshes after the link's target at which the next picture is asked to reach the screen.
    var expectedOffset: Int { probing ? targetOffset - 1 : targetOffset }
    /// The refresh to give to `present(atTime:)` to be seen at `expectedOffset`.
    var requestOffset: Int { expectedOffset - (asksOneSooner ? 1 : 0) }
    /// Set when pictures keep missing their refresh even rendered right after the callback: one refresh is
    /// then left without a new picture, which drains a queue standing in front of the display (presenting
    /// on every refresh can leave one there for good). Costs one repeated picture.
    private(set) var drainRequested = false

    /// True once per drain request (the caller skips that refresh).
    mutating func takeDrainRequest() -> Bool {
        defer { drainRequested = false }
        return drainRequested
    }

    /// A new refresh period (another display, variable refresh rate): start again from the safe lead.
    mutating func updatePeriod(_ p: CFTimeInterval) {
        guard p > 0.003, p < 0.1 else { return }
        if abs(p - period) / period > 0.1 {
            self = PresentationScheduler(period: p)
        } else {
            period = period * 0.95 + p * 0.05
            lead = min(lead, maxLead)
        }
    }

    /// Feeds back where a picture rendered `leadUsed` before `linkTarget` and asked for `requestedOffset`
    /// refreshes after it actually reached the screen. Returns true when it came later than asked.
    @discardableResult
    mutating func record(presentedTime: CFTimeInterval, linkTarget: CFTimeInterval, leadUsed: CFTimeInterval,
                         gpuTime: CFTimeInterval, requestedOffset: Int) -> Bool {
        let offset = Int(((presentedTime - linkTarget) / period).rounded())
        guard offset >= 0, offset < 8 else { return false }
        // The first pictures of a stream (window appearing, GPU waking up) say nothing about the steady state.
        if warmup > 0 { warmup -= 1; return false }

        if requestedOffset < targetOffset {
            // Probe result: adopt the sooner refresh when nearly every probed picture made it.
            probeSeen += 1
            if offset <= requestedOffset { probeHits += 1 }
            if probeSeen >= Self.probeLength {
                if probeHits * 10 >= probeSeen * 9 {
                    targetOffset = requestedOffset
                    probeInterval = Self.firstProbeInterval
                } else {
                    probeInterval = min(Self.maxProbeInterval, probeInterval * 2)
                }
                probing = false
                probeSeen = 0
                probeHits = 0
                cleanSinceProbe = 0
            }
            return false
        }
        // Feedback for a picture asked before the target moved: no longer meaningful.
        if requestedOffset > targetOffset { return false }

        if offset > targetOffset {
            latePictures += 1
            onTimeStreak = 0
            cleanSinceFloor = 0
            cleanSinceProbe = 0
            floorLead = min(maxLead, max(floorLead, leadUsed + 0.0015))
            lead = min(maxLead, max(lead, leadUsed) + Self.stepUp)
            if leadUsed >= maxLead - 0.0005 {
                // Even rendering right after the callback misses that refresh (the window changed path):
                // ask for the later refresh instead of calling every picture late (probes ask again later).
                // Not only when all are late: one in two is worse to look at, the delay changing with every picture.
                let before = latenessAtMax
                latenessAtMax += Self.latePictureWeight
                if [20, 40].contains(where: { before < $0 * Self.latePictureWeight && latenessAtMax >= $0 * Self.latePictureWeight }) { drainRequested = true }
                if latenessAtMax >= 60 * Self.latePictureWeight, targetOffset < Self.maxOffset {
                    targetOffset += 1
                    latenessAtMax = 0
                    probeInterval = intervalAfterLoss
                    intervalAfterLoss = min(Self.maxProbeInterval, intervalAfterLoss * 4)
                }
            }
            return true
        }
        latenessAtMax = max(0, latenessAtMax - 1)
        onTimeStreak += 1
        cleanSinceFloor += 1
        cleanSinceProbe += 1
        let gpuFloor = gpuTime + 0.001
        if onTimeStreak >= 60 {
            onTimeStreak = 0
            lead = max(max(floorLead, gpuFloor, Self.minimumLead), lead - Self.stepDown)
        }
        if cleanSinceFloor >= 1800 {
            // 30 s without a miss: try a little closer again (the GPU may be less busy now).
            cleanSinceFloor = 0
            floorLead = max(Self.minimumLead, floorLead - Self.stepDown)
        }
        if targetOffset > 0, !probing, cleanSinceProbe >= probeInterval {
            // Ask a few pictures one refresh sooner. Costs nothing when it fails: the system shows them at
            // the earliest refresh it can, which is the one asked for until now.
            probing = true
            probeSeen = 0
            probeHits = 0
        }
        return false
    }
}

/// CADisplayLink keeps a strong reference to its target: this one forwards weakly.
private final class DisplayLinkProxy: NSObject {
    weak var owner: MetalVideoPresenter?
    @available(macOS 14.0, *)
    @objc func tick(_ link: CADisplayLink) { owner?.vsyncTick(timestamp: link.timestamp, target: link.targetTimestamp) }
}

@available(macOS 14.0, *)
extension DisplayLinkProxy: CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        owner?.metalDisplayLinkTick(update)
    }
}

/// The clock that drives presentation: a late-latch CADisplayLink (default), the CAMetalDisplayLink used
/// before (fallback when AppKit gives no display link, and for A/B measurements), or CoreVideo's on macOS 13.
private struct PresentationLink {
    let object: AnyObject
    var isFormerClock = false
    let add: (RunLoop) -> Void
    let invalidate: () -> Void
    /// (wanted rate, screen rate)
    let setRate: (Float, Float) -> Void

    @available(macOS 14.0, *)
    init(_ l: CADisplayLink) {
        object = l
        add = { l.add(to: $0, forMode: .default) }
        invalidate = { l.invalidate() }
        setRate = { target, _ in l.preferredFrameRateRange = Self.range(target) }
    }

    @available(macOS 14.0, *)
    init(_ l: CAMetalDisplayLink) {
        object = l
        isFormerClock = true
        add = { l.add(to: $0, forMode: .default) }
        invalidate = { l.invalidate() }
        setRate = { target, _ in l.preferredFrameRateRange = Self.range(target) }
    }

    /// Runs on CoreVideo's own thread.
    init(_ l: VSyncClock) {
        object = l
        add = { _ in l.start() }
        invalidate = { l.stop() }
        setRate = { target, screen in l.setRate(Double(target), screenFPS: Double(screen)) }
    }

    private static func range(_ target: Float) -> CAFrameRateRange {
        CAFrameRateRange(minimum: min(30, target), maximum: target, preferred: target)
    }
}

// MARK: - Presenter

/// Displays decoded frames through Metal with optional upscaling and frame generation,
/// paced by a display link (late latch, see `PresentationScheduler`) and a jitter buffer.
public final class MetalVideoPresenter: NSObject, @unchecked Sendable {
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
    private var displayLink: PresentationLink?
    private var linkProxy: DisplayLinkProxy?
    /// Benchmarks only: present with the former CAMetalDisplayLink clock instead of the late latch.
    static var useLegacyDisplayLink = false
    /// Tests only: the macOS 13 clock (`VSyncClock`) on a newer macOS.
    static var useCoreVideoClock = false
    /// Benchmarks only: fixed late-latch lead instead of the learnt one.
    static var forcedLead: CFTimeInterval?
    private var scheduler = PresentationScheduler(period: 1.0 / 60.0)
    private var linkThread: Thread?
    private var linkRunLoop: CFRunLoop?

    private var pacer = FramePacer<PacedFrame>(nominalInterval: 1.0 / 60.0)
    private var lastShown: PacedFrame?
    /// Last source frame processed (conversion + filters + upscale) and its result: a redraw of the
    /// same frame (resize, repeated refresh) reuses it instead of running the GPU chain again.
    private var processedBuffer: CVPixelBuffer?
    private var processedTexture: MTLTexture?
    private var processedIsSource = false
    private var processedSettings: FrameEnhancementSettings?
    private var processedTarget: (Int, Int) = (0, 0)
    private var diagnosticsState = PresenterDiagnostics()
    private var emaGPUms: Double = 0
    private var emaProcessedGPUms: Double = 0
    /// Pictures measured in a row above 70 % of a refresh, and whether MetalFX must work at the plain size since.
    private var slowPictures = 0
    private var metalFXTooSlow = false
    private var emaLatencyMs: Double = 0
    private var emaIntakeMs: Double = 0
    private var emaQueueMs: Double = 0
    private var emaPresentMs: Double = 0
    /// Measurement hook (benchmarks): (frame received, frame on screen) for every decoded frame shown.
    /// Set before frames are submitted; called on a Core Animation thread.
    var onSourcePresented: ((CFTimeInterval, CFTimeInterval) -> Void)?
    private var decodedFrames = 0
    /// Time every game frame spends in each stage (always on: see `LatencyProbe`).
    let latencyProbe = LatencyProbe()
    /// Time between the pictures on screen, for the performance dashboard.
    let frameTimeLog = FrameTimeLog()
    /// Refresh after the display link's target the pictures were last chosen for (nil: none yet).
    private var glassOffset: Int?
    private var losses = PictureLosses()
    /// What a picture lost at this refresh is put down to.
    private var lossCause: WritableKeyPath<PictureLosses, Int> = \.sameRefresh
    private var drained = false
    private var needsRedraw = false
    private var lastTarget: CFTimeInterval = 0

    private var previousSource: CVPixelBuffer?
    private var generator: FrameGenerator?
    private var generatorKey: String = ""
    /// Generation jobs queued or running (they run one after the other, in order).
    private var pendingJobs = 0
    /// Bumped by reset(): jobs from an older stream must not show anything.
    private var epoch: UInt64 = 0
    /// Average time to generate the in-between frames for one source frame.
    private var governor = FrameGenerationGovernor()
    /// Motion Predict (beta): share of the motion applied, from the measured accuracy.
    private var predictor = PredictionController(level: .adaptive)
    /// Interpolation jobs still running: game frames keep that path until they are out (order).
    private var interpolationJobs = 0
    /// Highest multiplier this Mac sustained for the current stream (lowered instead of switching off).
    private let generationQueue = DispatchQueue(label: "com.nadhir.dualstream.framegen", qos: .userInteractive)
    private let generatorBuildQueue = DispatchQueue(label: "com.nadhir.dualstream.framegen.build", qos: .userInitiated)
    /// Key of the generator being prepared ("" = none), and of the last one that could not be created.
    private var generatorBeingBuilt = ""
    private var failedGenerator: (key: String, at: CFTimeInterval) = ("", 0)
    /// Tests only: makes the preparation of a generator slow, like the first compilation of its shaders.
    static var generatorBuildDelay: TimeInterval = 0
    private var workingTexture: MTLTexture?
    /// Super resolution network for the current stream (a `NeuralUpscaler`), built like the generators. Used on `generationQueue`.
    private var neural: AnyObject?
    private var neuralKey = ""
    private var neuralBeingBuilt = ""
    private var neuralGovernor = NeuralGovernor()

    private var presentedInWindow = 0
    private var sourcePresentedInWindow = 0
    private var generatedPresentedInWindow = 0
    private var windowStart = CACurrentMediaTime()
    private var _presentedFPS: Double = 0
    private var _sourcePresentedFPS: Double = 0
    private var _generatedFPS: Double = 0
    /// Serialises frame encoding (display-link thread) with `releaseGPUResources()` and `reset()`.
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
        previousSource = nil
        var oldNeural = forgetNeuralLocked()
        os_unfair_lock_unlock(lock)
        if oldNeural != nil { generationQueue.async { oldNeural = nil; _ = oldNeural } }
        renderLock.lock()
        forgetProcessedFrame()
        workingTexture = nil
        pipeline.releaseIntermediateTextures()
        renderLock.unlock()
    }

    /// Under `renderLock`: these belong to the thread that draws.
    private func forgetProcessedFrame() {
        processedBuffer = nil
        processedTexture = nil
        processedSettings = nil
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
            updateDisplayLinkRate()
        }
    }

    /// Jitter-buffer limits. Low latency still needs ~1.5 source frames of room (more with frame
    /// generation): a tighter cap turns every network hiccup into a repeated frame (stutter).
    /// Low-latency jitter buffer: share of frames that must arrive in time, and its delay cap.
    static var lowLatencyCoverage: Double { 0.985 }
    static func lowLatencyMaxDelay(nominalInterval: CFTimeInterval) -> CFTimeInterval { 0.03 + 1.5 * nominalInterval }

    private func applyPacingLimitsLocked() {
        pacer.applyLimits(lowLatency: _settings.lowLatency, strongPacing: _settings.strongPacing)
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

    /// Starts presenting into `layer`. `view` (the layer's view) lets the display link follow the screen the
    /// view is on; without it, the main screen's refresh is used.
    public func attach(layer: CAMetalLayer, view: NSView? = nil) {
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

        startDisplayLink(layer: layer, view: view)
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
        linkProxy = nil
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
        // Waits for a picture being drawn. Order everywhere: `renderLock`, then `lock`.
        renderLock.lock()
        defer { renderLock.unlock() }
        forgetProcessedFrame()
        pipeline.resetTemporalHistory()
        os_unfair_lock_lock(lock)
        pacer.reset()
        losses = PictureLosses()
        pacer.nominalInterval = 1.0 / Double(max(_streamFPS, 1))
        lastShown = nil
        emaGPUms = 0
        emaProcessedGPUms = 0
        slowPictures = 0
        metalFXTooSlow = false
        emaLatencyMs = 0
        emaIntakeMs = 0
        emaQueueMs = 0
        emaPresentMs = 0
        _presentedFPS = 0
        _sourcePresentedFPS = 0
        _generatedFPS = 0
        presentedInWindow = 0
        sourcePresentedInWindow = 0
        generatedPresentedInWindow = 0
        diagnosticsState = PresenterDiagnostics()
        latencyProbe.reset()
        frameTimeLog.reset()
        decodedFrames = 0
        previousSource = nil
        governor = FrameGenerationGovernor()
        predictor = PredictionController(level: _settings.predictionLevel)
        epoch &+= 1
        var old = generator
        generator = nil
        generatorKey = ""
        generatorBeingBuilt = ""
        // The network stays loaded: a reconnection usually brings the same size back.
        neuralGovernor = NeuralGovernor()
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

    private func makeLink(proxy: DisplayLinkProxy, layer: CAMetalLayer, view: NSView?) -> PresentationLink? {
        // AppKit hands out display links, and screens, on the main thread only.
        func onMain<T>(_ body: @MainActor () -> T) -> T {
            if Thread.isMainThread { return MainActor.assumeIsolated(body) }
            return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
        }
        if #available(macOS 14.0, *), !Self.useCoreVideoClock {
            if !Self.useLegacyDisplayLink {
                let link: CADisplayLink? = onMain {
                    let sel = #selector(DisplayLinkProxy.tick(_:))
                    return view?.displayLink(target: proxy, selector: sel)
                        ?? (NSScreen.main ?? NSScreen.screens.first)?.displayLink(target: proxy, selector: sel)
                }
                if let link { return PresentationLink(link) }
            }
            let m = CAMetalDisplayLink(metalLayer: layer)
            m.delegate = proxy
            m.preferredFrameLatency = 1
            return PresentationLink(m)
        }
        let display = onMain { (view?.window?.screen ?? NSScreen.main)?.displayID } ?? CGMainDisplayID()
        return VSyncClock(display: display) { [weak proxy] timestamp, target in
            proxy?.owner?.vsyncTick(timestamp: timestamp, target: target)
        }.map { PresentationLink($0) }
    }

    /// The window moved to another screen. CADisplayLink follows by itself.
    func followScreen(_ screen: NSScreen?) {
        os_unfair_lock_lock(lock)
        let clock = displayLink?.object as? VSyncClock
        os_unfair_lock_unlock(lock)
        if let clock, let id = screen?.displayID { clock.setDisplay(id) }
    }

    private func startDisplayLink(layer: CAMetalLayer, view: NSView?) {
        let proxy = DisplayLinkProxy()
        proxy.owner = self
        guard let link = makeLink(proxy: proxy, layer: layer, view: view) else { return }
        let linkObject = link.object
        os_unfair_lock_lock(lock)
        scheduler = PresentationScheduler(period: pacer.refreshPeriod)
        glassOffset = nil
        lastTarget = 0
        displayLink = link
        linkProxy = proxy
        os_unfair_lock_unlock(lock)
        updateDisplayLinkRate()
        let thread = Thread { [weak self, weak linkObject] in
            guard let self, linkObject != nil else { return }
            let currentRL = CFRunLoopGetCurrent()
            os_unfair_lock_lock(self.lock)
            let isCurrentLink = (self.displayLink?.object === linkObject && !Thread.current.isCancelled)
            if isCurrentLink {
                self.linkRunLoop = currentRL
            }
            os_unfair_lock_unlock(self.lock)
            guard isCurrentLink else { return }

            Self.askForRealTime(refresh: self.diagnostics.refreshPeriodMs / 1000)
            link.add(.current)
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

    /// Real-time scheduling for the thread that draws, as audio threads have: it works a few milliseconds at every
    /// refresh, and woken up late it misses that refresh. A high priority alone does not prevent it.
    @discardableResult
    static func askForRealTime(refresh: CFTimeInterval) -> Bool {
        var base = mach_timebase_info_data_t()
        guard mach_timebase_info(&base) == KERN_SUCCESS, base.numer > 0 else { return false }
        let period = refresh > 0.003 && refresh < 0.1 ? refresh : 1.0 / 60
        func ticks(_ seconds: Double) -> UInt32 { UInt32(seconds * 1e9 * Double(base.denom) / Double(base.numer)) }
        var policy = thread_time_constraint_policy_data_t(period: ticks(period), computation: ticks(period * 0.15),
                                                          constraint: ticks(period * 0.5), preemptible: 1)
        let size = MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
        let thread = pthread_mach_thread_np(pthread_self())
        return withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: size) {
                thread_policy_set(thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, mach_msg_type_number_t(size))
            }
        } == KERN_SUCCESS
    }

    private func updateDisplayLinkRate() {
        os_unfair_lock_lock(lock)
        let link = displayLink
        let s = _settings
        let maxFPS = Float(max(_screenMaxFPS, 30))
        let target = Float(s.displayRate(streamFPS: _streamFPS, screenMaxFPS: _screenMaxFPS))
        os_unfair_lock_unlock(lock)
        guard let link else { return }
        link.setRate(target, maxFPS)
    }

    /// Called after every vsync on the presentation thread. Sleeps until the learnt late-latch point, then
    /// picks the newest due picture, renders it and presents it for the refresh it can still reach.
    fileprivate func vsyncTick(timestamp: CFTimeInterval, target linkTarget: CFTimeInterval) {
        os_unfair_lock_lock(lock)
        var missed = 0
        if lastTarget > 0 {
            let d = linkTarget - lastTarget
            missed = max(0, Int((d / pacer.refreshPeriod).rounded()) - 1)
            losses.missedRefreshes += missed
            // Ignore skipped callbacks (2+ refreshes) when measuring the refresh period.
            if d > 0.003 && d < pacer.refreshPeriod * 1.5 {
                pacer.refreshPeriod = pacer.refreshPeriod * 0.95 + d * 0.05
            }
        }
        lastTarget = linkTarget
        scheduler.updatePeriod(linkTarget - timestamp)
        // The rate itself changed (120 → 60 Hz): the measurement above takes that for skipped callbacks.
        if abs(scheduler.period - pacer.refreshPeriod) > pacer.refreshPeriod * 0.25 {
            pacer.refreshPeriod = scheduler.period
        }
        let leadUsed = Self.forcedLead ?? scheduler.lead
        if scheduler.takeDrainRequest() {
            // Leave this refresh without a new picture: drains a standing queue (see the scheduler).
            losses.drains += 1
            drained = true
            os_unfair_lock_unlock(lock)
            return
        }
        let offsetAsked = scheduler.expectedOffset
        lossCause = missed > 0 || drained ? \.missedRefresh : \.sameRefresh
        drained = false
        // While a sooner refresh is tried, pictures are still chosen for the usual one: most tries fail, and changing
        // the choice repeated a picture at the start and lost one at the end.
        if let known = glassOffset, known != scheduler.targetOffset {
            pacer.leadChanged(by: Double(scheduler.targetOffset - known) * scheduler.period)
            lossCause = \.screenDelay
        }
        glassOffset = scheduler.targetOffset
        let glass = linkTarget + Double(scheduler.targetOffset) * scheduler.period
        let presentAt = linkTarget + Double(scheduler.requestOffset) * scheduler.period
        os_unfair_lock_unlock(lock)

        // Late latch: everything that arrives before this point can still make this refresh.
        let wake = linkTarget - leadUsed
        let wait = wake - CACurrentMediaTime()
        if wait > 0.0002 { Thread.sleep(forTimeInterval: wait) }
        let lateBy = CACurrentMediaTime() - wake

        presentNext(glass: glass, presentAt: presentAt, lateBy: lateBy, drawable: { [weak self] in self?.currentLayer?.nextDrawable() }) { [weak self] presentedTime in
            guard let self else { return }
            // Lock held by the caller.
            self.scheduler.record(presentedTime: presentedTime, linkTarget: linkTarget, leadUsed: leadUsed, gpuTime: self.emaGPUms / 1000,
                                  requestedOffset: offsetAsked)
        }
    }

    /// Former clock (fallback): the CAMetalDisplayLink hands over the drawable and its target time.
    @available(macOS 14.0, *)
    fileprivate func metalDisplayLinkTick(_ update: CAMetalDisplayLink.Update) {
        let target = update.targetPresentationTimestamp
        os_unfair_lock_lock(lock)
        if lastTarget > 0 {
            let d = target - lastTarget
            if d > 0.003 && d < pacer.refreshPeriod * 1.5 {
                pacer.refreshPeriod = pacer.refreshPeriod * 0.95 + d * 0.05
            }
        }
        lastTarget = target
        os_unfair_lock_unlock(lock)
        presentNext(glass: target, presentAt: nil, drawable: { update.drawable }, feedback: nil)
    }

    private var currentLayer: CAMetalLayer? {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return layer
    }

    /// Picks the newest picture due at `glass` (the refresh the render can still reach), renders and presents it.
    /// `presentAt` is the time given to the system (nil = as soon as possible).
    /// `feedback` gets the time it actually reached the screen (called with the lock held).
    private func presentNext(glass: CFTimeInterval, presentAt: CFTimeInterval?, lateBy: CFTimeInterval = 0, drawable getDrawable: () -> CAMetalDrawable?,
                             feedback: ((CFTimeInterval) -> Void)?) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        pacer.vsyncReference = glass
        let lead = max(0, glass - now)
        pacer.leadTime = lead > pacer.leadTime ? lead : pacer.leadTime * 0.98 + lead * 0.02
        let droppedBefore = pacer.droppedFrames
        var chosen = pacer.select(target: glass)
        losses[keyPath: lossCause] += pacer.droppedFrames - droppedBefore
        if lateBy > 0.003 {
            losses.lateWakes += 1
            losses.worstWakeMs = max(losses.worstWakeMs, lateBy * 1000)
        }
        let fresh = chosen != nil
        if let c = chosen, !c.isSource { governor.recordShown() }
        if chosen == nil && needsRedraw { chosen = lastShown }
        if let chosen { lastShown = chosen }
        needsRedraw = false
        let s = _settings
        let mode = _displayMode
        let roomy = !metalFXTooSlow
        os_unfair_lock_unlock(lock)

        guard let frame = chosen else { return }
        let asked = CACurrentMediaTime()
        let surface = getDrawable()
        let waited = (CACurrentMediaTime() - asked) * 1000
        if waited > 5 {
            os_unfair_lock_lock(lock)
            losses.slowSurfaces += 1
            losses.longestSurfaceMs = max(losses.longestSurfaceMs, waited)
            os_unfair_lock_unlock(lock)
        }
        guard let drawable = surface else { return }
        let measureLatency = fresh && frame.isSource
        let receivedAt = frame.receivedAt
        if measureLatency {
            os_unfair_lock_lock(lock)
            Self.smooth(&emaIntakeMs, (frame.readyAt - receivedAt) * 1000)
            Self.smooth(&emaQueueMs, (now - frame.readyAt) * 1000)
            os_unfair_lock_unlock(lock)
        }
        let drawnAt = measureLatency ? DrawnAt() : nil
        drawable.addPresentedHandler { [weak self] drawable in
            guard let self, drawable.presentedTime > 0 else { return }
            os_unfair_lock_lock(self.lock)
            var hook: ((CFTimeInterval, CFTimeInterval) -> Void)?
            if measureLatency {
                // Arrival of the complete frame → photons: decode + jitter buffer + GPU + display.
                let ms = (drawable.presentedTime - receivedAt) * 1000
                if ms > 0 && ms < 1000 {
                    self.emaLatencyMs = self.emaLatencyMs == 0 ? ms : self.emaLatencyMs * 0.9 + ms * 0.1
                }
                Self.smooth(&self.emaPresentMs, (drawable.presentedTime - now) * 1000)
                hook = self.onSourcePresented
            }
            feedback?(drawable.presentedTime)
            os_unfair_lock_unlock(self.lock)
            if fresh { self.frameTimeLog.record(presentedAt: drawable.presentedTime) }
            if let drawnAt {
                self.latencyProbe.record(FrameTimes(firstPacket: frame.firstPacketAt, complete: receivedAt, decoded: frame.decodedAt,
                                                    ready: frame.readyAt, picked: now, drawn: drawnAt.value, shown: drawable.presentedTime))
            }
            hook?(receivedAt, drawable.presentedTime)
        }
        renderLock.lock()
        pipeline.hasRoomForLargeMetalFX = roomy
        render(frame, drawable: drawable, presentAt: presentAt, settings: s, mode: mode, drawnAt: drawnAt)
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

    private func render(_ paced: PacedFrame, drawable: CAMetalDrawable, presentAt: CFTimeInterval?, settings s: FrameEnhancementSettings, mode: VideoDisplayMode,
                        drawnAt: DrawnAt?) {
        guard let cb = pipeline.queue.makeCommandBuffer() else { return }
        cb.label = "Game picture"
        var keep: [AnyObject] = []
        let target = drawable.texture
        let targetSize = (target.width, target.height)
        var display: MTLTexture
        var sourceSize: (Int, Int)
        var processedNow = false
        let pb = paced.pixelBuffer

        if let cached = processedTexture, let last = processedBuffer, processedSettings == s, processedTarget == targetSize,
           pb === last || (paced.isSource && processedIsSource && !(s.temporalDenoise && s.frameGeneration == .off) && StillPicture.same(last, pb)) {
            // Same frame shown again (resize, repeated refresh) or sent again (paused game, menu, 30 FPS game in a
            // 60 FPS stream): no conversion / filtering / upscaling.
            processedBuffer = pb
            display = cached
            sourceSize = paced.streamSize ?? (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
            keep = [pb]
        } else {
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if workingTexture?.width != w || workingTexture?.height != h {
                workingTexture = pipeline.makeTexture(width: w, height: h)
                pipeline.resetTemporalHistory()
            }
            sourceSize = paced.streamSize ?? (w, h)
            let vp = Self.viewport(source: sourceSize, target: targetSize, mode: mode)
            guard let work = workingTexture,
                  let (processed, k) = pipeline.encodeProcess(pb, working: work, settings: s,
                                                              viewportSize: (Int(vp.width.rounded()), Int(vp.height.rounded())),
                                                              isSource: paced.isSource, streamWidth: sourceSize.0, crispness: paced.crispness, commandBuffer: cb) else { return }
            keep = k
            display = processed
            processedNow = true
            processedBuffer = pb
            processedIsSource = paced.isSource
            processedTexture = display
            processedSettings = s
            processedTarget = targetSize
        }

        let viewport = Self.viewport(source: sourceSize, target: targetSize, mode: mode)
        pipeline.encodeDraw(display, to: target, viewport: viewport, sharpness: s.sharpness, commandBuffer: cb,
                            accessibility: s.accessibility)
        // Timed present: never queues behind an earlier picture (a standing queue costs a refresh each).
        if let presentAt { cb.present(drawable, atTime: presentAt) } else { cb.present(drawable) }
        let upscaled = display.width > sourceSize.0 || display.height > sourceSize.1
        let renderSize = (display.width, display.height)
        let passes = MetalImagePipeline.passCount(s, upscaling: upscaled)
        let upscalerName: String
        if paced.streamSize != nil {
            upscalerName = display.width > CVPixelBufferGetWidth(pb) ? L("IA Apple") + " + FSR 1" : L("IA Apple")
        } else if upscaled {
            upscalerName = s.upscaler == .off ? L("bicubique") : s.upscaler == .dualStream ? L("IA DualStream") : (s.upscaler.enlarger(afterNetwork: false) != .metalFXSpatial || !pipeline.supportsMetalFXSpatial ? "FSR 1" : "MetalFX")
        } else {
            upscalerName = viewport.width > Double(renderSize.0) + 0.5 ? L("bicubique") : L("aucun")
        }
        let hold = GPUHold(keep, owner: pipeline)
        keep = []
        cb.addCompletedHandler { [weak self] buffer in
            _ = hold
            guard let self, buffer.status == .completed else { return }
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            drawnAt?.value = buffer.gpuEndTime
            os_unfair_lock_lock(self.lock)
            if ms > 0 && ms < 200 {
                self.emaGPUms = self.emaGPUms == 0 ? ms : self.emaGPUms * 0.9 + ms * 0.1
                if processedNow {
                    self.emaProcessedGPUms = self.emaProcessedGPUms == 0 ? ms : self.emaProcessedGPUms * 0.9 + ms * 0.1
                    // Before `OutputResolutionGovernor` (80 %) has to lower the resolution: the cheaper MetalFX first.
                    let slow = self.emaProcessedGPUms > self.pacer.refreshPeriod * 1000 * 0.7
                    self.slowPictures = slow ? self.slowPictures + 1 : 0
                    if self.slowPictures >= 30, !self.metalFXTooSlow {
                        self.metalFXTooSlow = true
                        self.emaProcessedGPUms = 0
                    }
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

    private static func smooth(_ ema: inout Double, _ ms: Double) {
        guard ms >= 0 && ms < 1000 else { return }
        ema = ema == 0 ? ms : ema * 0.9 + ms * 0.1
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
        d.losses = losses
        d.decodedFrames = decodedFrames
        d.gpuMs = emaGPUms
        d.latencyMs = emaLatencyMs
        d.jitterBufferMs = pacer.delay * 1000
        d.metalFXAvailable = pipeline.supportsMetalFXSpatial
        d.processedGPUMs = emaProcessedGPUms
        d.refreshPeriodMs = pacer.refreshPeriod * 1000
        d.intakeMs = emaIntakeMs
        d.queueMs = emaQueueMs
        d.presentMs = emaPresentMs
        d.generationMs = governor.emaTime * 1000
        d.presentLeadMs = scheduler.lead * 1000
        d.latePictures = scheduler.latePictures
        d.presentOffset = scheduler.targetOffset
        if displayLink?.isFormerClock == true { d.formerClock = true }
        d.lateGenerations = governor.timedOut
        d.generationPaused = governor.isPaused
        d.neuralMs = neuralGovernor.emaTime * 1000
        d.neuralPaused = neuralGovernor.isPaused
        d.predictionStrength = _settings.predicts ? predictor.strength : 0
        d.predictionErrorRatio = predictor.emaRatio
        d.predictionsWithheld = predictor.withheld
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
    public func submit(_ pixelBuffer: CVPixelBuffer, slots: Int = 1, receivedAt: CFTimeInterval? = nil, firstPacketAt: CFTimeInterval = 0) {
        let arrival = receivedAt ?? CACurrentMediaTime()
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        decodedFrames += 1
        let (previousSlot, currentSlot) = pacer.slot(forArrival: now, slots: slots)
        let s = _settings
        let previous = previousSource
        previousSource = pixelBuffer
        let interval = pacer.nominalInterval
        let jobEpoch = epoch
        if predictor.level != s.predictionLevel { predictor = PredictionController(level: s.predictionLevel) }
        // A predicted frame only has to be ready before its own refresh, a fraction of the interval after the
        // game frame (which never waits for it): that fraction is its budget, whatever the latency mode.
        let wanted = s.frameMultiplier(streamFPS: _streamFPS, screenMaxFPS: _screenMaxFPS)
        let predicts = s.predicts && interpolationJobs == 0
        let multiplier = predicts
            ? governor.multiplier(wanted: wanted, interval: interval / Double(max(wanted, 2)), lowLatency: false, now: now)
            : governor.multiplier(wanted: wanted, interval: interval, lowLatency: s.lowLatency, now: now)
        // Latest moment the decoded frame can leave for the jitter buffer and still be shown on time:
        // generation is abandoned past it (waiting longer would only delay the game's own frame).
        let sourceDeadline = currentSlot + pacer.delay - pacer.leadTime - 0.001
        let sameSize = previous.map {
            CVPixelBufferGetWidth($0) == CVPixelBufferGetWidth(pixelBuffer)
                && CVPixelBufferGetHeight($0) == CVPixelBufferGetHeight(pixelBuffer)
        } == true
        if predicts {
            submitPredicted(pixelBuffer, previous: sameSize ? previous : nil, arrival: arrival, firstPacketAt: firstPacketAt, now: now,
                            previousSlot: previousSlot, currentSlot: currentSlot, slots: slots,
                            multiplier: multiplier, interval: interval, epoch: jobEpoch)
            return
        }
        // At most one job waiting behind the running one: beyond that we are not keeping up.
        let shouldGenerate = multiplier > 1 && sameSize && pendingJobs < 2
        // The network and frame generation do not fit together: at 30 FPS on an M3, 29 to 31 ms out of 33, up to 49. Generation comes first.
        let enlarges = s.upscaler == .appleNeural && wanted == 1 && pendingJobs < 2 && neuralGovernor.allows(now: now)
        // No frame to generate (e.g. 60 FPS on a 60 Hz screen, or generation paused): skip the extra
        // queue hop. Frames still queued keep the path until they are out, so the order never changes.
        let throughQueue = (s.frameGeneration != .off && multiplier > 1) || enlarges || pendingJobs > 0
        if !throughQueue {
            pacer.enqueue([PacedFrame(pixelBuffer: pixelBuffer, receivedAt: arrival, isSource: true, readyAt: now,
                                       firstPacketAt: firstPacketAt, decodedAt: now)], previous: previousSlot, current: currentSlot, now: now)
            os_unfair_lock_unlock(lock)
            return
        }
        pendingJobs += 1
        interpolationJobs += 1
        os_unfair_lock_unlock(lock)

        let mode = s.generationEngine
        // Every frame goes through this serial queue while generation is on, so the order is kept.
        generationQueue.async { [weak self] in
            guard let self else { return }
            var interpolated: [CVPixelBuffer] = []
            // Nothing moves: the frames in between would be the one already on screen.
            if shouldGenerate, let previous, !StillPicture.nothingBetween(previous, pixelBuffer),
               let gen = self.generator(for: mode, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer), count: multiplier - 1) {
                let startedAt = CACurrentMediaTime()
                let box = GenerationResult()
                gen.generate(previous: previous, current: pixelBuffer, count: multiplier - 1) { result in
                    box.set(result)
                }
                // Never less than a source interval: below that, a generator that fits the budget would be cut
                // while the jitter buffer is still settling, and the buffer would never learn to make room for it.
                let timeout = min(0.25, max(interval, sourceDeadline - startedAt))
                if box.wait(timeout: timeout) {
                    if let result = box.frames, !result.isEmpty {
                        interpolated = result
                        self.recordGeneration(time: CACurrentMediaTime() - startedAt)
                    }
                } else {
                    os_unfair_lock_lock(self.lock)
                    self.governor.recordTimeout(waited: timeout)
                    os_unfair_lock_unlock(self.lock)
                }
            }
            let enlarged = enlarges ? self.enlarge(pixelBuffer, interval: interval) : nil
            let readyAt = CACurrentMediaTime()
            var paced = interpolated.map { PacedFrame(pixelBuffer: $0, receivedAt: arrival, isSource: false, readyAt: readyAt, 
                                                          crispness: mode == .appleLowLatency ? MetalImagePipeline.appleFrameCrispness(multiplier: multiplier) : 0) }
            paced.append(PacedFrame(pixelBuffer: enlarged ?? pixelBuffer, receivedAt: arrival, isSource: true, readyAt: readyAt,
                                    firstPacketAt: firstPacketAt, decodedAt: now,
                                    streamSize: enlarged == nil ? nil : (CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))))
            os_unfair_lock_lock(self.lock)
            self.pendingJobs -= 1
            self.interpolationJobs -= 1
            if jobEpoch == self.epoch {
                self.governor.recordProduced(interpolated.count)
                let droppedBefore = self.pacer.droppedFrames
                self.pacer.enqueue(paced, previous: previousSlot, current: currentSlot, now: CACurrentMediaTime())
                self.losses.overtaken += self.pacer.droppedFrames - droppedBefore
            }
            os_unfair_lock_unlock(self.lock)
        }
    }

    /// Motion Predict (beta). Called with the lock held; releases it. The game frame goes straight to the
    /// jitter buffer, exactly as without frame generation; the frames that follow it are predicted from it and
    /// the one before, and join the buffer only if they are ready before their own refresh.
    private func submitPredicted(_ pixelBuffer: CVPixelBuffer, previous: CVPixelBuffer?, arrival: CFTimeInterval, firstPacketAt: CFTimeInterval, now: CFTimeInterval,
                                 previousSlot: CFTimeInterval, currentSlot: CFTimeInterval, slots: Int,
                                 multiplier: Int, interval: CFTimeInterval, epoch jobEpoch: UInt64) {
        pacer.enqueue([PacedFrame(pixelBuffer: pixelBuffer, receivedAt: arrival, isSource: true, readyAt: now,
                                       firstPacketAt: firstPacketAt, decodedAt: now)],
                      previous: previousSlot, current: currentSlot, now: now)
        // One prediction at a time (a later frame makes a waiting one pointless); none across a gap in the
        // stream (the motion between the two frames would be wrong).
        guard multiplier > 1, let previous, pendingJobs == 0, slots == 1 else {
            os_unfair_lock_unlock(lock)
            return
        }
        pendingJobs += 1
        let step = interval / Double(multiplier)
        // After this, even the last predicted frame would miss its refresh.
        let lastUseful = currentSlot + pacer.delay + step * Double(multiplier - 1) - pacer.leadTime
        let strength = predictor.strength
        let show = predictor.shouldShow
        predictor.lastPairWasCut = false
        os_unfair_lock_unlock(lock)

        generationQueue.async { [weak self] in
            guard let self else { return }
            var predicted: [CVPixelBuffer] = []
            if !StillPicture.nothingBetween(previous, pixelBuffer), let gen = self.generator(for: .motionPredict, width: CVPixelBufferGetWidth(pixelBuffer),
                                        height: CVPixelBufferGetHeight(pixelBuffer), count: multiplier - 1) as? MetalOpticalFlowFrameGenerator {
                gen.predictionStrength = Float(strength)
                gen.emitFrames = show
                let startedAt = CACurrentMediaTime()
                let box = GenerationResult()
                gen.generate(previous: previous, current: pixelBuffer, count: multiplier - 1) { box.set($0) }
                let timeout = min(0.25, max(0.002, lastUseful - startedAt))
                if box.wait(timeout: timeout) {
                    predicted = box.frames ?? []
                    self.recordGeneration(time: CACurrentMediaTime() - startedAt)
                } else {
                    os_unfair_lock_lock(self.lock)
                    self.governor.recordTimeout(waited: timeout)
                    os_unfair_lock_unlock(self.lock)
                }
            }
            let readyAt = CACurrentMediaTime()
            os_unfair_lock_lock(self.lock)
            self.pendingJobs -= 1
            // A scene change between the two frames: their motion is meaningless, show nothing predicted.
            if self.predictor.lastPairWasCut { predicted.removeAll() }
            if jobEpoch == self.epoch, !predicted.isEmpty {
                self.governor.recordProduced(predicted.count)
                let paced = predicted.map { PacedFrame(pixelBuffer: $0, receivedAt: arrival, isSource: false, readyAt: readyAt) }
                self.pacer.insertPredicted(paced, after: currentSlot, step: step, now: readyAt)
            }
            os_unfair_lock_unlock(self.lock)
        }
    }

    /// The frame enlarged by the network; nil (MetalFX then does it) while it loads or when it cannot. On `generationQueue`.
    private func enlarge(_ pixelBuffer: CVPixelBuffer, interval: CFTimeInterval) -> CVPixelBuffer? {
        guard #available(macOS 26.0, *) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer), key = "\(width)x\(height)"
        os_unfair_lock_lock(lock)
        let ready = key == neuralKey ? neural as? NeuralUpscaler : nil
        // Loading the network takes up to two seconds. A size it refuses is not asked for again (`neuralKey`).
        if key != neuralKey, key != neuralBeingBuilt {
            neuralBeingBuilt = key
            generatorBuildQueue.async { [weak self] in
                guard let self else { return }
                let made = NeuralUpscaler(width: width, height: height)
                os_unfair_lock_lock(self.lock)
                var old: AnyObject?
                if self.neuralBeingBuilt == key {
                    old = self.neural
                    self.neural = made
                    self.neuralKey = key
                    self.neuralBeingBuilt = ""
                }
                os_unfair_lock_unlock(self.lock)
                old = nil
                _ = old
            }
        }
        os_unfair_lock_unlock(lock)
        guard let ready else { return nil }
        let start = CACurrentMediaTime()
        let made = ready.upscale(pixelBuffer, timeout: max(0.04, 2 * interval))
        os_unfair_lock_lock(lock)
        neuralGovernor.record(time: CACurrentMediaTime() - start, failed: made == nil, interval: interval, now: start)
        os_unfair_lock_unlock(lock)
        return made
    }

    /// Under `lock`. Returns the network, to be released outside of it.
    private func forgetNeuralLocked() -> AnyObject? {
        let old = neural
        neural = nil
        neuralKey = ""
        neuralBeingBuilt = ""
        neuralGovernor = NeuralGovernor()
        return old
    }

    private func recordGeneration(time: CFTimeInterval) {
        os_unfair_lock_lock(lock)
        governor.recordTime(time)
        os_unfair_lock_unlock(lock)
    }

    /// Tests only: returns once the frames submitted so far have left the generation queue.
    func waitForGenerationQueue() { generationQueue.sync {} }
    /// Tests only.
    var hasGenerator: Bool { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return generator != nil }

    /// Only called on `generationQueue`. nil while the generator is being prepared: game frames go through this
    /// same queue, and compiling the shaders for the first time (after an update of the app or of macOS) takes
    /// about 0.4 s. They keep flowing without generated frames until it is ready.
    private func generator(for mode: FrameGenerationMode, width: Int, height: Int, count: Int) -> FrameGenerator? {
        let key = "\(mode.rawValue)-\(width)x\(height)-\(count)"
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if key == generatorKey, let generator { return generator }
        if key == generatorBeingBuilt { return nil }
        // Not available for this size: asked again from time to time, not at every frame.
        if key == failedGenerator.key, now - failedGenerator.at < 2 { return nil }
        generatorBeingBuilt = key
        generatorBuildQueue.async { [weak self] in
            self?.buildGenerator(key: key, mode: mode, width: width, height: height, count: count)
        }
        return nil
    }

    private func buildGenerator(key: String, mode: FrameGenerationMode, width: Int, height: Int, count: Int) {
        if Self.generatorBuildDelay > 0 { Thread.sleep(forTimeInterval: Self.generatorBuildDelay) }
        var created: FrameGenerator?
        switch mode {
        case .appleLowLatency:
            if #available(macOS 26.0, *) {
                created = AppleLowLatencyFrameGenerator(width: width, height: height, count: count)
            }
        case .motionFlow:
            created = MetalOpticalFlowFrameGenerator(width: width, height: height, count: count)
        case .motionPredict:
            let g = MetalOpticalFlowFrameGenerator(width: width, height: height, count: count, predictive: true)
            g?.onPredictionError = { [weak self] predicted, repeated in
                guard let self else { return }
                os_unfair_lock_lock(self.lock)
                self.predictor.record(predictionError: predicted, repeatError: repeated)
                os_unfair_lock_unlock(self.lock)
            }
            created = g
        case .off:
            break
        }
        os_unfair_lock_lock(lock)
        var old: FrameGenerator?
        // The stream ended or changed meanwhile: this one is no longer wanted.
        if generatorBeingBuilt == key {
            generatorBeingBuilt = ""
            old = generator
            generator = created
            generatorKey = key
            if created == nil { failedGenerator = (key, CACurrentMediaTime()) }
        }
        os_unfair_lock_unlock(lock)
        // Released outside the lock: ending a VideoToolbox session waits for its pending callbacks.
        old = nil
        _ = old
    }

    /// Compiles the shaders once in the background, so that macOS has them ready when a game starts (on the
    /// first launch after an update, starting a game otherwise waits for them on the main thread).
    static func prepareShaders() {
        DispatchQueue.global(qos: .utility).async {
            _ = MetalImagePipeline()
            _ = MetalOpticalFlowFrameGenerator(width: 64, height: 64, count: 1)
        }
    }
}

/// Two decoded frames that show the same thing: a paused game, a menu, a loading screen, a 30 FPS game sent twice.
/// While the game moves, one line in the middle of the picture is enough to know it: the answer costs next to nothing.
enum StillPicture {
    /// The very same picture.
    static func same(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool { match(a, b, tolerance: 0) }

    /// One level apart at most, everywhere: there is no value in between, so no picture to make between the two.
    static func nothingBetween(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool { match(a, b, tolerance: 1) }

    private static func match(_ a: CVPixelBuffer, _ b: CVPixelBuffer, tolerance: UInt8) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(a), planes = CVPixelBufferGetPlaneCount(a)
        guard a !== b else { return true }
        guard planes > 0, format == CVPixelBufferGetPixelFormatType(b), planes == CVPixelBufferGetPlaneCount(b),
              CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return false }
        let eightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        // Two bytes per value otherwise: a byte says nothing by itself, only equality does.
        let tolerance = eightBit ? tolerance : 0
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        func lines(_ plane: Int, _ range: Range<Int>) -> Bool {
            guard let p = CVPixelBufferGetBaseAddressOfPlane(a, plane), let q = CVPixelBufferGetBaseAddressOfPlane(b, plane) else { return false }
            let pRow = CVPixelBufferGetBytesPerRowOfPlane(a, plane), qRow = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            let used = CVPixelBufferGetWidthOfPlane(a, plane) * (plane == 0 ? 1 : 2) * (eightBit ? 1 : 2)
            guard used <= pRow, used <= qRow else { return false }
            return range.allSatisfy { ds_bytes_match(p + $0 * pRow, q + $0 * qRow, used, tolerance) }
        }
        let middle = CVPixelBufferGetHeightOfPlane(a, 0) / 2
        guard lines(0, middle..<middle + 1), YCbCrDescription.of(a) == YCbCrDescription.of(b) else { return false }
        return (0..<planes).allSatisfy { lines($0, 0..<CVPixelBufferGetHeightOfPlane(a, $0)) }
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
/// 3. each pixel chooses among the vectors around it, the camera motion and no motion (sharp motion edges, HUD and
///    still areas reproduced exactly) in agreement with its neighbours: from far to near at quarter resolution,
///    then at half resolution. A vector median removes what is left alone,
/// 4. per-pixel motion-compensated blend, resampled with a sharp filter. Parts entering or leaving the screen come
///    from the one frame that shows them; across a scene change the old scene is repeated, never mixed.
final class MetalOpticalFlowFrameGenerator: FrameGenerator {
    /// What several engines can share: the shaders, a queue and a texture cache.
    private struct Shared {
        let images: MetalImagePipeline
        let queue: MTLCommandQueue
        let luma, brightness, down, search, composite, clean, agree, globalCost, globalPick, sceneCut, predict, error, videoLines: MTLComputePipelineState

        init?() {
            guard let images = MetalImagePipeline(), let queue = images.device.makeCommandQueue(),
                  var library = try? images.device.makeLibrary(source: MetalOpticalFlowFrameGenerator.shaderSource, options: nil) else { return nil }
            let device = images.device
            // The block search runs on 32-lane SIMD groups, the size Apple GPUs have. Intel and AMD GPUs have other
            // sizes: the same search then shares its results through threadgroup memory.
            let width32 = library.makeFunction(name: "dsFlowSearch")
                .flatMap { try? device.makeComputePipelineState(function: $0) }?.threadExecutionWidth == 32
            if !width32 || MetalOpticalFlowFrameGenerator.forcePortableSearch {
                let options = MTLCompileOptions()
                options.preprocessorMacros = ["DS_PORTABLE_SEARCH": NSNumber(value: 1)]
                guard let portable = try? device.makeLibrary(source: MetalOpticalFlowFrameGenerator.shaderSource, options: options) else { return nil }
                library = portable
            }
            func make(_ name: String) -> MTLComputePipelineState? {
                library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
            }
            guard let luma = make("dsFlowLumaFromRGB"), let brightness = make("dsFlowLumaFromPlane"), let down = make("dsFlowDown2"), let search = make("dsFlowSearch"),
                  let composite = make("dsFlowComposite"), let globalCost = make("dsFlowGlobalCost"), let globalPick = make("dsFlowGlobalPick"),
                  let sceneCut = make("dsFlowSceneCut"), let clean = make("dsFlowClean"), let agree = make("dsFlowAgree"),
                  let predict = make("dsPredictComposite"), let error = make("dsPredictError"), let videoLines = make("dsFlowVideoLines") else { return nil }
            self.images = images; self.queue = queue
            self.luma = luma; self.brightness = brightness; self.down = down; self.search = search; self.composite = composite
            self.clean = clean; self.agree = agree; self.globalCost = globalCost; self.globalPick = globalPick
            self.sceneCut = sceneCut; self.predict = predict; self.error = error; self.videoLines = videoLines
        }
    }
    private let shared: Shared
    var images: MetalImagePipeline { shared.images }
    var queue: MTLCommandQueue { shared.queue }
    /// Per-pixel motion at quarter resolution, one read while the other is written.
    private let quarterFlow: [MTLTexture]
    /// Distance to the neighbours each pixel asks at quarter resolution, pass after pass.
    private static let quarterReach: [Int32] = [4, 2, 1]
    /// Per-pixel motion, half resolution: as chosen, then without its stray vectors.
    private let rawPixelFlow: MTLTexture
    private let pixelFlow: MTLTexture
    private let width: Int
    private let height: Int
    private let count: Int

    private struct Level { let width: Int; let height: Int; let blockSize: Int; let radius: Int }
    private let levels: [Level]
    private var prevRGB: MTLTexture
    private var curRGB: MTLTexture
    private var lastCurrent: CVPixelBuffer?
    /// The last frame was prepared for `isSceneChange` only: no colour picture of it.
    private var lastHasNoColour = false
    private var prevLuma: [MTLTexture]
    private var curLuma: [MTLTexture]
    private let flows: [MTLTexture]
    private var outputPool: CVPixelBufferPool?

    private struct SearchParams { var blocks: SIMD2<Int32>; var blockSize: Int32; var radius: Int32; var lambda: Float; var hasPrior: Int32; var subpixel: Int32; var globalScale: Float }
    /// Tests only: use the search of GPUs without 32-lane SIMD groups.
    static var forcePortableSearch = false
    /// On the 1/16 level: ±12 px, or ±192 px on screen (a fast camera turn at 30 FPS).
    private static let globalCoarseRange: Int32 = 12
    private static let globalFineRange: Int32 = 2
    private let globalCosts: MTLBuffer
    private let globalVector: MTLBuffer
    private let globalCoarseVector: MTLBuffer
    /// Share of the coarse blocks that match nothing in the other frame (0…1).
    private let sceneCut: MTLBuffer
    /// Above this share, the two frames are taken for two different scenes (same value in `dsFlowComposite`).
    private static let sceneCutShare: Float = 0.6

    /// Motion Predict (beta): frames are extrapolated past `current` instead of interpolated before it.
    let predictive: Bool
    private let errorPartials: MTLBuffer
    private let errorGroups: MTLSize
    /// The motion field in `pixelFlow` belongs to the pair just before `lastCurrent`.
    private var hasFlow = false
    /// The last job also measured how good the prediction before it was.
    private var isMeasuring = false
    /// Set on the generation queue before `generate`: share of the motion applied, and whether frames are
    /// produced at all (the motion and the accuracy are measured either way).
    var predictionStrength: Float = 1
    var emitFrames = true
    /// Called (GPU completion thread) with (prediction error, repeat error): mean luma differences between the
    /// new frame and the previous one moved along the previous motion, or left as is.
    var onPredictionError: ((Double, Double) -> Void)?
    /// Lines of the made frame that are read afterwards (nil = all). The motion is searched over the whole picture
    /// either way; only the per-pixel work, most of the time spent, is limited to these lines. They come out the same.
    var neededLines: Range<Int>?
    /// This engine works on a part of the frames it is given, as wide as they are: the lines from this one on.
    var firstLine = 0

    init?(width: Int, height: Int, count: Int, predictive: Bool = false, sharing other: MetalOpticalFlowFrameGenerator? = nil) {
        guard width >= 64, height >= 64, count >= 1, let shared = other?.shared ?? Shared() else { return nil }
        let images = shared.images, device = images.device
        guard let cutBuffer = device.makeBuffer(length: 16, options: .storageModeShared),
              let gCosts = device.makeBuffer(length: 4 * 64 * 64, options: .storageModePrivate),
              let gVec = device.makeBuffer(length: 8, options: .storageModeShared),
              let gCoarse = device.makeBuffer(length: 8, options: .storageModeShared) else { return nil }
        memset(gVec.contents(), 0, 8)
        memset(gCoarse.contents(), 0, 8)
        self.shared = shared
        self.globalCosts = gCosts
        self.globalVector = gVec
        self.globalCoarseVector = gCoarse
        self.sceneCut = cutBuffer
        self.predictive = predictive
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
        // Accuracy is measured on the quarter-resolution level, 16×16 pixels per threadgroup.
        errorGroups = MTLSize(width: (lv[1].width + 15) / 16, height: (lv[1].height + 15) / 16, depth: 1)
        guard let partials = device.makeBuffer(length: max(16, errorGroups.width * errorGroups.height * 16), options: .storageModeShared) else { return nil }
        errorPartials = partials

        func tex(_ w: Int, _ h: Int, _ f: MTLPixelFormat) -> MTLTexture? {
            images.makeTexture(width: w, height: h, format: f, usage: [.shaderRead, .shaderWrite])
        }
        // 10 bits per channel: more than the stream has, half the memory traffic of 16-bit floats.
        guard let pr = tex(width, height, .rgb10a2Unorm), let cr = tex(width, height, .rgb10a2Unorm) else { return nil }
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
        guard let rf = tex(lv[0].width, lv[0].height, .rgba16Float),
              let pf = tex(lv[0].width, lv[0].height, .rgba16Float) else { return nil }
        guard let quarterA = tex(lv[1].width, lv[1].height, .rgba16Float), let quarterB = tex(lv[1].width, lv[1].height, .rgba16Float) else { return nil }
        quarterFlow = [quarterA, quarterB]
        rawPixelFlow = rf
        pixelFlow = pf

        // An engine that works for another one draws into the textures it is given.
        if other != nil { return }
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
        cb.label = predictive ? "Motion Predict" : "Motion Flow"
        var generated: [CVPixelBuffer] = [], targets: [MTLTexture] = [], keep: [AnyObject] = []
        for _ in 0..<(predictive && !emitFrames ? 0 : count) {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb, let (texture, ref) = images.texture(from: pb, plane: 0, format: .bgra8Unorm) else { completion(nil); return }
            generated.append(pb)
            targets.append(texture)
            keep.append(ref)
        }
        guard let frames = encodeBetween(previous: previous, current: current, into: targets, commandBuffer: cb) else {
            completion(nil)
            return
        }
        keep += frames
        let partials = errorPartials
        let groupCount = errorGroups.width * errorGroups.height
        let report = isMeasuring ? onPredictionError : nil
        let made = generated
        let hold = GPUHold(keep, owner: images)
        cb.addCompletedHandler { buffer in
            _ = hold
            if let report, buffer.status == .completed {
                // Per threadgroup: (sum of prediction errors, sum of repeat errors, pixels counted, 0).
                let p = partials.contents().bindMemory(to: SIMD4<Float>.self, capacity: groupCount)
                var sum = SIMD3<Double>(0, 0, 0)
                for g in 0..<groupCount { sum += SIMD3<Double>(Double(p[g].x), Double(p[g].y), Double(p[g].z)) }
                if sum.z > 0 { report(sum.x / sum.z, sum.y / sum.z) }
            }
            completion(buffer.status == .completed ? made : nil)
        }
        cb.commit()
    }

    /// Adds the making of the frames to a GPU job, one per texture of `targets` (none: the motion is only measured).
    /// Returns what must stay alive until it is done.
    func encodeBetween(previous: CVPixelBuffer, current: CVPixelBuffer, into targets: [MTLTexture], commandBuffer cb: MTLCommandBuffer) -> [AnyObject]? {
        guard let (enc, keep, reusePrevious) = encodeFrames(previous: previous, current: current, commandBuffer: cb) else { return nil }
        // Motion Predict: how good the last prediction was, now that the frame it predicted is here (the
        // previous motion field is still in `pixelFlow`; it is replaced just below).
        isMeasuring = predictive && reusePrevious && hasFlow
        if isMeasuring {
            var toLevel = Float(levels[1].width) / Float(levels[0].width)
            enc.setComputePipelineState(shared.error)
            enc.setTexture(prevLuma[1], index: 0)
            enc.setTexture(curLuma[1], index: 1)
            enc.setTexture(pixelFlow, index: 2)
            enc.setBuffer(errorPartials, offset: 0, index: 0)
            enc.setBytes(&toLevel, length: 4, index: 1)
            enc.dispatchThreadgroups(errorGroups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }

        // 2. Global camera motion: ±12 px on the 1/16 level (±192 px on screen), refined ±2 px on the 1/8 level.
        let globalLevel = levels.count - 2
        encodeGlobalSearch(enc, level: levels.count - 1, range: Self.globalCoarseRange, center: globalCoarseVector, centerScale: 0, output: globalCoarseVector)
        encodeGlobalSearch(enc, level: globalLevel, range: Self.globalFineRange, center: globalCoarseVector, centerScale: 2, output: globalVector)

        // 3. Coarse-to-fine bilateral block matching.
        for i in stride(from: levels.count - 1, through: 0, by: -1) { encodeSearch(enc, level: i, globalLevel: globalLevel) }
        // Scene change between the two frames (read by the composite of the same command buffer).
        if !predictive {
            encodeSceneCut(enc)
        }
        // Lines each pass must write for the next one to find what it reads. Only halfway between the frames: at another
        // phase, the composite looks for its motion further away.
        var lines: (made: Range<Int>, half: Range<Int>, raw: Range<Int>, quarter: [Range<Int>])?
        if let made = neededLines, count == 1, !predictive {
            func around(_ r: Range<Int>, _ margin: Int, _ height: Int) -> Range<Int> { max(0, r.lowerBound - margin)..<min(height, r.upperBound + margin) }
            func halved(_ r: Range<Int>, _ height: Int) -> Range<Int> { max(0, r.lowerBound / 2 - 1)..<min(height, r.upperBound / 2 + 2) }
            let half = halved(around(made, 8, height), levels[0].height), raw = around(half, 1, levels[0].height)
            var quarter = [around(halved(raw, levels[1].height), 1, levels[1].height)]
            for reach in Self.quarterReach.reversed() { quarter.insert(around(quarter[0], Int(reach), levels[1].height), at: 0) }
            lines = (made, half, raw, quarter)
        }
        // 4. Per-pixel motion. Alone, a pixel often finds a wrong vector that suits it better than the right one:
        // bodywork and signs were torn into patches. Here it takes a vector its neighbours agree with.
        encodeAgreement(enc, level: 1, from: flows[0], to: quarterFlow[0], reach: 1, lines: lines?.quarter[0])
        var last = 0
        for (i, reach) in Self.quarterReach.enumerated() {
            encodeAgreement(enc, level: 1, from: quarterFlow[last], to: quarterFlow[1 - last], reach: reach, lines: lines?.quarter[i + 1])
            last = 1 - last
        }
        encodeAgreement(enc, level: 0, from: quarterFlow[last], to: rawPixelFlow, reach: 1, lines: lines?.raw)

        enc.setComputePipelineState(shared.clean)
        enc.setTexture(rawPixelFlow, index: 0)
        enc.setTexture(pixelFlow, index: 1)
        dispatch(enc, shared.clean, pixelFlow.width, pixelFlow.height, lines: lines?.half, firstLineIndex: 0)

        hasFlow = true
        // 6. One composite per in-between (or, predicting, per following) frame.
        let flowScale = Float(width) / Float(levels[0].width)
        for (i, target) in targets.enumerated() {
            let phase = Float(i + 1) / Float(count + 1)
            if predictive {
                // Phase past the current frame, scaled by the prediction strength.
                var params = SIMD4<Float>(phase * predictionStrength, flowScale, 0, 0)
                enc.setComputePipelineState(shared.predict)
                enc.setTexture(curRGB, index: 0)
                enc.setTexture(pixelFlow, index: 1)
                enc.setTexture(target, index: 2)
                enc.setBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                dispatch(enc, shared.predict, width, height)
            } else {
                // z: camera motion, from pixels of the 1/8 level to pixels of the motion field.
                var params = SIMD4<Float>(phase, flowScale, exp2(Float(globalLevel)), 0)
                enc.setComputePipelineState(shared.composite)
                enc.setTexture(prevRGB, index: 0)
                enc.setTexture(curRGB, index: 1)
                enc.setTexture(pixelFlow, index: 2)
                enc.setTexture(target, index: 3)
                enc.setBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                enc.setBuffer(sceneCut, offset: 0, index: 1)
                enc.setBuffer(globalVector, offset: 0, index: 2)
                dispatch(enc, shared.composite, width, height, lines: lines?.made, firstLineIndex: 3)
            }
        }
        enc.endEncoding()
        return keep
    }

    /// Lines of the frames just made, as an 8-bit 4:2:0 video frame stores them: brightness then colours, frame after frame.
    func encodeVideoLines(_ frames: [MTLTexture], first: Int, lines: Int, into out: MTLBuffer, weights: SIMD4<Float>, toBlue: Float, toRed: Float,
                          fullRange: Bool, commandBuffer cb: MTLCommandBuffer) -> Bool {
        guard let enc = cb.makeComputeCommandEncoder() else { return false }
        enc.label = "Video lines"
        enc.setComputePipelineState(shared.videoLines)
        for (i, frame) in frames.enumerated() {
            var weights = weights, place = SIMD4<UInt32>(UInt32(first), UInt32(lines), UInt32(width), 0)
            // Offset and range of the brightness, then the range of the colours over what they are divided by.
            var ranges = fullRange ? SIMD4<Float>(0, 255, 255 / toBlue, 255 / toRed) : SIMD4<Float>(16, 219, 224 / toBlue, 224 / toRed)
            enc.setTexture(frame, index: 0)
            enc.setBuffer(out, offset: i * width * lines * 3 / 2, index: 0)
            enc.setBytes(&weights, length: 16, index: 1)
            enc.setBytes(&ranges, length: 16, index: 2)
            enc.setBytes(&place, length: 16, index: 3)
            dispatch(enc, shared.videoLines, width / 2, lines / 2)
        }
        enc.endEncoding()
        return true
    }

    /// Brings the two frames on the GPU (RGB and luma pyramids). Returns the open encoder, what must stay alive
    /// until the commands complete, and whether the previous frame was already there.
    private func encodeFrames(previous: CVPixelBuffer, current: CVPixelBuffer,
                              commandBuffer cb: MTLCommandBuffer) -> (MTLComputeCommandEncoder, [AnyObject], Bool)? {
        var keep: [AnyObject] = [previous, current]

        // The previous "current" is this call's "previous": reuse its RGB conversion and luma pyramid.
        let reusePrevious = !lastHasNoColour && lastCurrent.map { $0 === previous } ?? false
        lastHasNoColour = false
        if reusePrevious {
            swap(&prevRGB, &curRGB)
            swap(&prevLuma, &curLuma)
        } else {
            hasFlow = false
            guard let k = images.encodeConversion(previous, into: prevRGB, firstLine: firstLine, commandBuffer: cb) else { return nil }
            keep += k
        }
        guard let k2 = images.encodeConversion(current, into: curRGB, firstLine: firstLine, commandBuffer: cb) else {
            lastCurrent = nil
            return nil
        }
        keep += k2
        lastCurrent = current

        guard let enc = cb.makeComputeCommandEncoder() else { return nil }
        // 1. Luma pyramids (only the new frame's when the previous one is reused).
        enc.label = "Motion"
        for (rgb, pyr) in reusePrevious ? [(curRGB, curLuma)] : [(prevRGB, prevLuma), (curRGB, curLuma)] {
            enc.setComputePipelineState(shared.luma)
            enc.setTexture(rgb, index: 0)
            enc.setTexture(pyr[0], index: 1)
            dispatch(enc, shared.luma, pyr[0].width, pyr[0].height)
            encodeReductions(enc, pyr)
        }
        return (enc, keep, reusePrevious)
    }

    /// The brightness pyramids alone, for `isSceneChange`: straight from the decoded frame, whose first plane is its
    /// brightness. The colour picture took most of the time of this check, which has no use for it.
    private func encodeBrightness(previous: CVPixelBuffer, current: CVPixelBuffer, commandBuffer cb: MTLCommandBuffer) -> (MTLComputeCommandEncoder, [AnyObject])? {
        guard CVPixelBufferGetPlaneCount(current) == 2, CVPixelBufferGetPlaneCount(previous) == 2 else {
            return encodeFrames(previous: previous, current: current, commandBuffer: cb).map { ($0.0, $0.1) }
        }
        var keep: [AnyObject] = [previous, current]
        let reusePrevious = lastCurrent.map { $0 === previous } ?? false
        if reusePrevious { swap(&prevLuma, &curLuma) }
        lastCurrent = nil
        guard let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.label = "Motion"
        for (buffer, pyramid) in reusePrevious ? [(current, curLuma)] : [(previous, prevLuma), (current, curLuma)] {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            let eightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            guard let (plane, ref) = images.texture(from: buffer, plane: 0, format: eightBit ? .r8Unorm : .r16Unorm) else { enc.endEncoding(); return nil }
            keep.append(ref)
            var code = YCbCrDescription.of(buffer).shaderParams.code
            enc.setComputePipelineState(shared.brightness)
            enc.setTexture(plane, index: 0)
            enc.setTexture(pyramid[0], index: 1)
            enc.setBytes(&code, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            dispatch(enc, shared.brightness, pyramid[0].width, pyramid[0].height)
            encodeReductions(enc, pyramid)
        }
        lastCurrent = current
        lastHasNoColour = true
        return (enc, keep)
    }

    private func encodeReductions(_ enc: MTLComputeCommandEncoder, _ pyramid: [MTLTexture]) {
        for i in 1..<pyramid.count {
            enc.setComputePipelineState(shared.down)
            enc.setTexture(pyramid[i - 1], index: 0)
            enc.setTexture(pyramid[i], index: 1)
            dispatch(enc, shared.down, pyramid[i].width, pyramid[i].height)
        }
    }

    private func encodeSearch(_ enc: MTLComputeCommandEncoder, level i: Int, globalLevel: Int) {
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
        enc.setComputePipelineState(shared.search)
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

    /// One round of agreement on a level. `reach` counts pixels of `from`, which may be coarser than `to`.
    private func encodeAgreement(_ enc: MTLComputeCommandEncoder, level: Int, from: MTLTexture, to: MTLTexture, reach: Int32, lines: Range<Int>? = nil) {
        var reach = reach
        // Vectors are in pixels of the finest level, the camera's in pixels of the 1/8 level.
        var scales = SIMD2<Float>(exp2(-Float(level)), exp2(Float(levels.count - 2)))
        enc.setComputePipelineState(shared.agree)
        enc.setTexture(prevLuma[level], index: 0)
        enc.setTexture(curLuma[level], index: 1)
        enc.setTexture(from, index: 2)
        enc.setTexture(to, index: 3)
        enc.setBytes(&reach, length: 4, index: 0)
        enc.setBuffer(globalVector, offset: 0, index: 1)
        enc.setBytes(&scales, length: 8, index: 2)
        dispatch(enc, shared.agree, to.width, to.height, lines: lines, firstLineIndex: 3)
    }

    private func encodeSceneCut(_ enc: MTLComputeCommandEncoder) {
        enc.setComputePipelineState(shared.sceneCut)
        enc.setTexture(flows[levels.count - 1], index: 0)
        enc.setBuffer(sceneCut, offset: 0, index: 0)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
    }

    // MARK: Check for another engine's frames

    /// Tells whether the two frames belong to two different scenes, whatever the motion between them.
    /// Coarsest levels only: a fraction of a full motion search.
    func isSceneChange(previous: CVPixelBuffer, current: CVPixelBuffer, completion: @escaping (Bool) -> Void) {
        guard let cb = queue.makeCommandBuffer(), let keep = encodeSceneCheck(previous: previous, current: current, commandBuffer: cb) else {
            completion(false)
            return
        }
        cb.label = "Scene change"
        let hold = GPUHold(keep, owner: images)
        cb.addCompletedHandler { buffer in
            _ = hold
            completion(buffer.status == .completed && self.sceneChanged)
        }
        cb.commit()
    }

    /// The answer of the last check, once its GPU job is done.
    var sceneChanged: Bool { sceneCut.contents().load(as: Float.self) > Self.sceneCutShare }

    /// Adds the check to a GPU job. Returns what must stay alive until it is done.
    func encodeSceneCheck(previous: CVPixelBuffer, current: CVPixelBuffer, commandBuffer cb: MTLCommandBuffer) -> [AnyObject]? {
        guard CVPixelBufferGetWidth(current) == width, CVPixelBufferGetHeight(current) == height,
              let (enc, keep) = encodeBrightness(previous: previous, current: current, commandBuffer: cb) else { return nil }
        hasFlow = false
        let globalLevel = levels.count - 2
        encodeGlobalSearch(enc, level: levels.count - 1, range: Self.globalCoarseRange, center: globalCoarseVector, centerScale: 0, output: globalCoarseVector)
        encodeGlobalSearch(enc, level: globalLevel, range: Self.globalFineRange, center: globalCoarseVector, centerScale: 2, output: globalVector)
        encodeSearch(enc, level: levels.count - 1, globalLevel: globalLevel)
        encodeSceneCut(enc)
        enc.endEncoding()
        return keep
    }

    private func encodeGlobalSearch(_ enc: MTLComputeCommandEncoder, level: Int, range: Int32, center: MTLBuffer, centerScale: Float, output: MTLBuffer) {
        var range = range
        var scale = centerScale
        let side = Int(2 * range + 1)
        enc.setComputePipelineState(shared.globalCost)
        enc.setTexture(prevLuma[level], index: 0)
        enc.setTexture(curLuma[level], index: 1)
        enc.setBuffer(globalCosts, offset: 0, index: 0)
        enc.setBytes(&range, length: 4, index: 1)
        enc.setBuffer(center, offset: 0, index: 2)
        enc.setBytes(&scale, length: 4, index: 3)
        enc.dispatchThreadgroups(MTLSize(width: side * side, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: min(256, shared.globalCost.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        enc.memoryBarrier(scope: .buffers)
        enc.setComputePipelineState(shared.globalPick)
        enc.setBuffer(globalCosts, offset: 0, index: 0)
        enc.setBuffer(output, offset: 0, index: 1)
        enc.setBytes(&range, length: 4, index: 2)
        enc.setBuffer(center, offset: 0, index: 3)
        enc.setBytes(&scale, length: 4, index: 4)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.memoryBarrier(scope: .buffers)
    }

    /// `lines` limits the work to a part of the picture; the kernel gets the first one at `firstLineIndex`.
    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ w: Int, _ h: Int,
                          lines: Range<Int>?, firstLineIndex: Int) {
        var first = UInt32(lines?.lowerBound ?? 0)
        enc.setBytes(&first, length: 4, index: firstLineIndex)
        dispatch(enc, pipeline, w, lines?.count ?? h)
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

    // Brightness as the motion search sees it. In a night scene everything differs by very little, and any motion
    // seemed to match: dark tones are spread out, bright ones brought closer.
    static float dsFlowCurve(float luma) { return 1.5 * pow(luma + 0.02, 0.6); }
    static float dsFlowLinear(float seen) { return pow(seen / 1.5, 1.0 / 0.6) - 0.02; }

    // Full-res RGB -> half-res luma (one bilinear tap = 2x2 average).
    kernel void dsFlowLumaFromRGB(texture2d<float, access::sample> src [[texture(0)]],
                                  texture2d<float, access::write> dst [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        dst.write(float4(dsFlowCurve(dot(src.sample(s, uv).rgb, kLuma))), gid);
    }

    // The same from the brightness plane of a decoded frame (code: see DSYUVParams).
    kernel void dsFlowLumaFromPlane(texture2d<float, access::sample> src [[texture(0)]],
                                    texture2d<float, access::write> dst [[texture(1)]],
                                    constant float4 &code [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
        dst.write(float4(dsFlowCurve(saturate((src.sample(s, uv).r * code.x - code.y) / code.z))), gid);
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
            // A very fast turn matches far better than no motion at all. Without this, two different scenes always
            // end up with some large vector that looks passable, and the scene change goes unnoticed.
            int reach = max(abs(i % side - range), abs(i / side - range));
            float c = reach > 6 ? costs[i] * 1.8 : costs[i];
            if (c < bestCost) { bestCost = c; best = i; }
        }
        global[0] = center[0] * centerScale + float2(float(best % side - range), float(best / side - range));
    }

    // Bilateral matching cost: prev at x - v/2 against cur at x + v/2 (mean absolute luma difference).
    static float dsFlowCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b,
                            float2 origin, int bs, float2 v) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 h = 0.5 * v;
        float sum = 0.0;
        // 4x4 points over a square twice as wide as the block: its surroundings tell apart two places that look
        // the same up close (a grille, letters, a plain wall).
        float gap = float(bs) * 0.5;
        float2 first = origin - gap + 0.5 * gap;
        for (int y = 0; y < 4; y++) {
            for (int x = 0; x < 4; x++) {
                float2 q = first + gap * float2(x, y);
                sum += abs(a.sample(ps, q - h).r - b.sample(ps, q + h).r);
            }
        }
        return sum / 16.0;
    }

    // One SIMD group (32 lanes) per block: lanes evaluate candidates in parallel, then a SIMD reduction
    // keeps the cheapest. Three stages: predictors, integer refinement, half-pixel refinement.
    // DS_PORTABLE_SEARCH: 32 threads of any SIMD size, sharing costs through threadgroup memory. Same result.
    #ifdef DS_PORTABLE_SEARCH
    #define DS_LANE thread_index_in_threadgroup
    #define DS_PICK(cost, v) dsFlowPick(cost, v, lane, sharedCost, sharedV, bestCost, best)
    static void dsFlowPick(float cost, float2 v, ushort lane, threadgroup float *sharedCost, threadgroup float2 *sharedV,
                           thread float &bestCost, thread float2 &best) {
        sharedCost[lane] = cost;
        sharedV[lane] = v;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int winner = 0;
        for (int i = 1; i < 32; i++) { if (sharedCost[i] < sharedCost[winner]) winner = i; }
        float m = sharedCost[winner];
        float2 w = sharedV[winner];
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (m < bestCost) { bestCost = m; best = w; }
    }
    #else
    #define DS_LANE thread_index_in_simdgroup
    #define DS_PICK(cost, v) dsFlowPick(cost, v, lane, bestCost, best)
    static void dsFlowPick(float cost, float2 v, ushort lane, thread float &bestCost, thread float2 &best) {
        float m = simd_min(cost);
        ushort winner = simd_min(cost == m ? lane : ushort(0xFFFF));
        float2 w = simd_shuffle(v, winner);
        if (m < bestCost) { bestCost = m; best = w; }
    }
    #endif

    kernel void dsFlowSearch(texture2d<float, access::sample> prevL [[texture(0)]],
                             texture2d<float, access::sample> curL [[texture(1)]],
                             texture2d<float, access::sample> prior [[texture(2)]],
                             texture2d<float, access::write> outFlow [[texture(3)]],
                             constant DSFlowParams &p [[buffer(0)]],
                             device const float2 *global [[buffer(1)]],
                             uint2 block [[threadgroup_position_in_grid]],
                             ushort lane [[DS_LANE]]) {
    #ifdef DS_PORTABLE_SEARCH
        threadgroup float sharedCost[32];
        threadgroup float2 sharedV[32];
    #endif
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
        DS_PICK(c, cand);

        // Already matching to within the codec's noise (still picture, plain area): nothing to refine.
        if (bestCost < 0.002) { if (lane == 0) outFlow.write(float4(best, bestCost, 0.0), block); return; }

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
            DS_PICK(cc, v);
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
            DS_PICK(cc, v);
            // Skipped where the match is already close.
            if (bestCost < 0.008) { if (lane == 0) outFlow.write(float4(best, bestCost, 0.0), block); return; }
            // Quarter-pixel step: slow pans, zooms and rotations rarely move by whole half-pixels.
            center = best;
            v = center;
            cc = INF;
            if (lane < 9 && lane != 4) {
                v = center + 0.25 * float2(float(lane % 3) - 1.0, float(lane / 3) - 1.0);
                cc = dsFlowCost(prevL, curL, origin, p.blockSize, v) + p.lambda * length(v - anchor);
            }
            DS_PICK(cc, v);
        }
        if (lane == 0) outFlow.write(float4(best, bestCost, 0.0), block);
    }

    // Scene change: on the coarsest level, most blocks find no match anywhere near. One thread reads the
    // few hundred blocks. cut[0] = 1 when the two frames do not belong to the same scene.
    kernel void dsFlowSceneCut(texture2d<float, access::read> coarse [[texture(0)]],
                               device float *cut [[buffer(0)]],
                               uint tid [[thread_position_in_grid]]) {
        if (tid != 0) return;
        uint w = coarse.get_width(), h = coarse.get_height();
        uint bad = 0;
        for (uint y = 0; y < h; y++) {
            for (uint x = 0; x < w; x++) { bad += coarse.read(uint2(x, y)).z > 0.05 ? 1 : 0; }
        }
        cut[0] = float(bad) / float(max(w * h, 1u));
    }

    // How much the two frames differ at one point under a motion (h: half of it). A point off the screen in one of
    // them says nothing: neither right nor wrong. Compared with the border, it would rule out the camera's motion.
    static float dsFlowDifference(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 q, float2 h, float2 size) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 from = q - h, to = q + h;
        bool onScreen = all(from >= 0.0) && all(from <= size) && all(to >= 0.0) && all(to <= size);
        return onScreen ? abs(a.sample(ps, from).r - b.sample(ps, to).r) : 0.03;
    }

    // Where a pixel looks for neighbours, and where it compares the two frames: a 5-tap cross and, lighter, a ring
    // 4.5 pixels around it. In constant memory: written inside the kernel, each thread made its own copy.
    constant int2 kFlowAround[8] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1) };
    constant float2 kFlowTaps[13] = { float2(0, 0), float2(-1.5, 0), float2(1.5, 0), float2(0, -1.5), float2(0, 1.5),
                                      float2(4.5, 0), float2(-4.5, 0), float2(0, 4.5), float2(0, -4.5),
                                      float2(3.15, 3.15), float2(-3.15, 3.15), float2(3.15, -3.15), float2(-3.15, -3.15) };

    // One round of agreement between neighbours. Each pixel tries its own vector, those of 8 pixels
    // `reach` away, no motion and the camera motion, and keeps the one that matches best while staying close to
    // what its near neighbours have. Real motion edges survive: beyond 8 pixels, a difference costs no more.
    // z: which frame has this part of the picture. 0.5: both, 0: only the previous one (it leaves the screen),
    // 1: only the current one (it enters the screen).
    kernel void dsFlowAgree(texture2d<float, access::sample> prevL [[texture(0)]],
                            texture2d<float, access::sample> curL [[texture(1)]],
                            texture2d<float, access::read> src [[texture(2)]],
                            texture2d<float, access::write> dst [[texture(3)]],
                            constant int &reach [[buffer(0)]],
                            device const float2 *global [[buffer(1)]],
                            constant float2 &scales [[buffer(2)]],
                            constant uint &firstLine [[buffer(3)]],
                            uint2 gid [[thread_position_in_grid]]) {
        gid.y += firstLine;
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        int2 maxC = int2(src.get_width() - 1, src.get_height() - 1);
        float2 pos = float2(gid) + 0.5;
        float2 size = float2(prevL.get_width(), prevL.get_height());
        // The field read may be coarser than the one written.
        int2 at = clamp(int2(pos / float2(dst.get_width(), dst.get_height()) * float2(src.get_width(), src.get_height())), int2(0), maxC);
        float2 cand[11], near[8];
        cand[0] = src.read(uint2(at)).xy;
        for (int i = 0; i < 8; i++) {
            cand[i + 1] = src.read(uint2(clamp(at + kFlowAround[i] * reach, int2(0), maxC))).xy;
            near[i] = src.read(uint2(clamp(at + kFlowAround[i] * max(reach / 2, 1), int2(0), maxC))).xy;
        }
        cand[9] = float2(0.0);
        const float2 camera = global[0] * scales.y;
        cand[10] = camera;
        // Each motion once, side by side: the threads of a group then compare their first one together, then their second...
        int n = 1;
        for (int i = 1; i < 11; i++) {
            bool seen = false;
            for (int j = 0; j < n; j++) seen = seen || all(cand[i] == cand[j]);
            if (!seen) cand[n++] = cand[i];
        }
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float bestCost = 1e9;
        float2 best = cand[0];
        for (int i = 0; i < n; i++) {
            float c = 0.0;
            for (int j = 0; j < 8; j++) c += 0.02 * min(distance(cand[i], near[j]), 8.0);
            float2 h = 0.5 * scales.x * cand[i];
            // The whole neighbourhood on screen: no need to ask again for each point.
            const bool whole = all(pos - abs(h) >= 4.5) && all(pos + abs(h) <= size - 4.5);
            for (int k = 0; k < 13 && c < bestCost; k++) {
                float2 q = pos + kFlowTaps[k];
                // Limited: a point hidden in one of the frames must not decide for the others.
                c += (k < 5 ? 1.7 : 0.9) * min(whole ? abs(prevL.sample(ps, q - h).r - curL.sample(ps, q + h).r) : dsFlowDifference(prevL, curL, q, h, size), 0.15);
            }
            if (c < bestCost) { bestCost = c; best = cand[i]; }
        }
        // Nothing matches, and the camera's motion brings this place onto the screen or takes it away: that is why.
        float2 ga = pos - 0.5 * scales.x * camera, gb = pos + 0.5 * scales.x * camera;
        bool gInA = all(ga >= 0.0) && all(ga <= size), gInB = all(gb >= 0.0) && all(gb <= size);
        if (bestCost > 1.3 && gInA != gInB) best = camera;
        float2 a = pos - 0.5 * scales.x * best, b = pos + 0.5 * scales.x * best;
        bool inA = all(a >= 0.0) && all(a <= size), inB = all(b >= 0.0) && all(b <= size);
        dst.write(float4(best, inA == inB ? 0.5 : (inA ? 0.0 : 1.0), 0.0), gid);
    }

    // Vector median (3x3) of the per-pixel field: a stray pixel takes the motion of its neighbourhood, real
    // motion edges stay where they are.
    kernel void dsFlowClean(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant uint &firstLine [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        gid.y += firstLine;
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        int2 maxC = int2(src.get_width() - 1, src.get_height() - 1);
        float4 n[9];
        int same = 0;
        for (int i = 0; i < 9; i++) {
            n[i] = src.read(uint2(clamp(int2(gid) + int2(i % 3 - 1, i / 3 - 1), int2(0), maxC)));
        }
        // Shared by most of the 9 pixels: it is the median, no need to compute it.
        for (int i = 0; i < 9; i++) same += all(n[i].xyz == n[4].xyz) ? 1 : 0;
        float4 best = n[4];
        if (same < 5) {
            float bestD = 1e9;
            for (int i = 0; i < 9; i++) {
                float d = i == 4 ? -0.01 : 0.0;
                for (int j = 0; j < 9; j++) d += min(distance(n[i].xy, n[j].xy), 4.0);
                if (d < bestD) { bestD = d; best = n[i]; }
            }
        }
        dst.write(best, gid);
    }

    // Motion Predict: the frame `t` source intervals past the current one, the current frame's content moved
    // further along its motion. The vectors are measured at the midpoint between the two frames, so each
    // output pixel looks for the midpoint m it comes from (m + (0.5 + t)·v(m) = pos, two fixed-point steps).
    kernel void dsPredictComposite(texture2d<float, access::sample> curRGB [[texture(0)]],
                                   texture2d<float, access::sample> flow [[texture(1)]],
                                   texture2d<float, access::write> outTex [[texture(2)]],
                                   constant float4 &params [[buffer(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        constexpr sampler nn(coord::normalized, filter::nearest, address::clamp_to_edge);
        float2 size = float2(outTex.get_width(), outTex.get_height());
        float2 pos = float2(gid) + 0.5;
        float t = params.x;
        float k = 0.5 + t;
        float2 v0 = flow.sample(nn, pos / size).xy * params.y;
        float2 v1 = flow.sample(nn, (pos - k * v0) / size).xy * params.y;
        float2 v = flow.sample(nn, (pos - k * v1) / size).xy * params.y;
        float4 moved = curRGB.sample(ps, pos - t * v);
        // No stable answer (an object edge uncovering what is behind it): use the local vector, which keeps
        // the area in place rather than smearing it.
        float conflict = smoothstep(1.0, 4.0, length(v - v1));
        float4 local = curRGB.sample(ps, pos - t * v0);
        outTex.write(float4(saturate(mix(moved, local, conflict).rgb), 1.0), gid);
    }

    // Motion Predict accuracy (quarter resolution): the new frame against the previous one moved along the
    // previous motion (prediction) and left as is (repeat). Sums per threadgroup, over the pixels whose
    // predicted source lies inside the picture.
    kernel void dsPredictError(texture2d<float, access::sample> lumaPrev [[texture(0)]],
                               texture2d<float, access::sample> lumaNew [[texture(1)]],
                               texture2d<float, access::sample> flow [[texture(2)]],
                               device float4 *partials [[buffer(0)]],
                               constant float &toLevel [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]],
                               uint2 tg [[threadgroup_position_in_grid]],
                               uint2 tgCount [[threadgroups_per_grid]],
                               uint2 tpos [[thread_position_in_threadgroup]],
                               uint2 tsize [[threads_per_threadgroup]],
                               ushort lane [[thread_index_in_simdgroup]],
                               ushort sg [[simdgroup_index_in_threadgroup]],
                               ushort simdWidth [[threads_per_simdgroup]]) {
        uint tid = tpos.y * tsize.x + tpos.x;
        uint tcount = tsize.x * tsize.y;
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        constexpr sampler nn(coord::normalized, filter::nearest, address::clamp_to_edge);
        float w = float(lumaNew.get_width()), h = float(lumaNew.get_height());
        float3 e = float3(0.0);
        if (float(gid.x) < w && float(gid.y) < h) {
            float2 pos = float2(gid) + 0.5;
            float2 v = flow.sample(nn, pos / float2(w, h)).xy * toLevel;
            float2 src = pos - v;
            if (src.x >= 0.0 && src.y >= 0.0 && src.x < w && src.y < h) {
                float target = dsFlowLinear(lumaNew.sample(ps, pos).r);
                e = float3(abs(dsFlowLinear(lumaPrev.sample(ps, src).r) - target), abs(dsFlowLinear(lumaPrev.sample(ps, pos).r) - target), 1.0);
            }
        }
        e = simd_sum(e);
        threadgroup float3 part[32];
        if (lane == 0 && sg < 32) part[sg] = e;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            float3 total = float3(0.0);
            uint sw = max(uint(simdWidth), 1u);
            uint n = min(32u, (tcount + sw - 1) / sw);
            for (uint i = 0; i < n; i++) total += part[i];
            partials[tg.y * tgCount.x + tg.x] = float4(total, 0.0);
        }
    }

    // Catmull-Rom in 5 bilinear taps (corners left out), clamped to the 4 nearest texels: generated frames stay
    // as sharp as the game's, a soft frame between two sharp ones would flicker.
    static float3 dsFlowSharp(texture2d<float, access::sample> tex, float2 p) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 c = floor(p - 0.5) + 0.5;
        float2 f = p - c;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
        float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
        float2 w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2;
        float2 t12 = c + w2 / w12;
        float3 centre = tex.sample(ps, t12).rgb;
        float4 sum = float4(centre, 1.0) * (w12.x * w12.y);
        sum += float4(tex.sample(ps, float2(t12.x, c.y - 1.0)).rgb, 1.0) * (w12.x * w0.y);
        sum += float4(tex.sample(ps, float2(t12.x, c.y + 2.0)).rgb, 1.0) * (w12.x * w3.y);
        sum += float4(tex.sample(ps, float2(c.x - 1.0, t12.y)).rgb, 1.0) * (w0.x * w12.y);
        sum += float4(tex.sample(ps, float2(c.x + 2.0, t12.y)).rgb, 1.0) * (w3.x * w12.y);
        return saturate(sum.rgb / sum.w);
    }

    // How much the two frames disagree around one point under a motion.
    static float dsFlowDoubt(texture2d<float, access::sample> prevRGB, texture2d<float, access::sample> curRGB, float2 from, float2 to) {
        constexpr sampler ps(coord::pixel, filter::linear, address::clamp_to_edge);
        const float2 taps[5] = { float2(0, 0), float2(-2, -1), float2(1, -2), float2(-1, 2), float2(2, 1) };
        float d = 0.0;
        for (int k = 0; k < 5; k++) d += abs(dot(prevRGB.sample(ps, from + taps[k]).rgb - curRGB.sample(ps, to + taps[k]).rgb, kLuma));
        return d * 0.2;
    }

    // Lines of a made frame, as an 8-bit 4:2:0 video frame stores them. One thread for four pixels and their colour.
    kernel void dsFlowVideoLines(texture2d<float, access::read> src [[texture(0)]],
                                 device uchar *out [[buffer(0)]],
                                 constant float4 &weights [[buffer(1)]],
                                 constant float4 &ranges [[buffer(2)]],
                                 constant uint4 &place [[buffer(3)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        const uint lines = place.y, width = place.z;
        float3 sum = 0.0;
        for (uint j = 0; j < 2; j++) for (uint i = 0; i < 2; i++) {
            const uint2 at = gid * 2 + uint2(i, j);
            const float3 c = src.read(uint2(at.x, at.y + place.x)).rgb;
            const float y = dot(c, weights.xyz);
            out[at.y * width + at.x] = uchar(clamp(ranges.x + y * ranges.y + 0.5, 0.0, 255.0));
            sum += float3(c.b, c.r, y);
        }
        device uchar *colour = out + (lines + gid.y) * width + gid.x * 2;
        colour[0] = uchar(clamp(128.0 + (sum.x - sum.z) * 0.25 * ranges.z + 0.5, 0.0, 255.0));
        colour[1] = uchar(clamp(128.0 + (sum.y - sum.z) * 0.25 * ranges.w + 0.5, 0.0, 255.0));
    }

    static bool dsFlowInside(float2 pos, float2 v, float t, float2 size) {
        float2 from = pos - t * v, to = pos + (1.0 - t) * v;
        return all(from >= 0.0) && all(from <= size) && all(to >= 0.0) && all(to <= size);
    }

    // Motion-compensated in-between frame at phase t.
    kernel void dsFlowComposite(texture2d<float, access::sample> prevRGB [[texture(0)]],
                                texture2d<float, access::sample> curRGB [[texture(1)]],
                                texture2d<float, access::sample> flow [[texture(2)]],
                                texture2d<float, access::write> outTex [[texture(3)]],
                                constant float4 &params [[buffer(0)]],
                                device const float *cut [[buffer(1)]],
                                device const float2 *global [[buffer(2)]],
                                constant uint &firstLine [[buffer(3)]],
                                uint2 gid [[thread_position_in_grid]]) {
        gid.y += firstLine;
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        // Scene change: the old scene stays until the new one arrives, nothing is mixed.
        if (cut[0] > 0.6) { outTex.write(float4(prevRGB.read(gid).rgb, 1.0), gid); return; }
        constexpr sampler nn(coord::normalized, filter::nearest, address::clamp_to_edge);
        float2 size = float2(outTex.get_width(), outTex.get_height());
        float2 pos = float2(gid) + 0.5;
        float t = params.x;
        // Per-pixel vectors (zero motion included, so the HUD and still areas stay sharp). They are measured
        // halfway between the frames: at another phase, look for the halfway point this pixel passes through.
        float3 f = flow.sample(nn, pos / size).xyz;
        if (abs(t - 0.5) > 0.01) {
            float3 g = flow.sample(nn, (pos - (t - 0.5) * f.xy * params.y) / size).xyz;
            f = flow.sample(nn, (pos - (t - 0.5) * g.xy * params.y) / size).xyz;
        }
        // The other motions around this pixel: none almost everywhere. Where there are, each gives its version and
        // the best matching ones are mixed: a hard cut between two motions drew a jagged seam.
        // Not where a motion comes from outside the picture: there is nothing to compare there.
        const float2 around[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        float3 found[7];
        found[0] = f;
        int n = 1;
        bool inside = dsFlowInside(pos, f.xy * params.y, t, size);
        for (int i = 0; i < 4 && inside; i++) {
            float3 g = flow.sample(nn, (pos + around[i] * 8.0) / size).xyz;
            bool seen = !dsFlowInside(pos, g.xy * params.y, t, size);
            for (int j = 0; j < n; j++) seen = seen || distance(g.xy, found[j].xy) < 0.3;
            if (!seen) found[n++] = g;
        }
        float2 v = f.xy * params.y;
        float doubt = dsFlowDoubt(prevRGB, curRGB, pos - t * v, pos + (1.0 - t) * v);
        // The two frames contradict each other: this motion is wrong (the game's interface over a moving
        // background, drawn twice). No motion at all or the camera's may fit.
        if (inside && doubt > 0.16 && f.z > 0.25 && f.z < 0.75) {
            found[n++] = float3(0.0, 0.0, 0.5);
            found[n++] = float3(global[0] * params.z, 0.5);
        }
        float3 sum = 0.0;
        float total = 0.0;
        for (int i = 0; i < n; i++) {
            v = found[i].xy * params.y;
            float2 from = pos - t * v, to = pos + (1.0 - t) * v;
            float w = 1.0;
            if (n > 1) {
                w = 1.0 / (0.02 + (i == 0 ? doubt : dsFlowDoubt(prevRGB, curRGB, from, to)));
                w *= i == 0 ? 1.5 * w : w;
            }
            float3 a = dsFlowSharp(prevRGB, from), b = dsFlowSharp(curRGB, to);
            // Where the two disagree, a soft mix catches the eye less than a hard cut between them.
            sum += (found[i].z < 0.25 ? a : (found[i].z > 0.75 ? b : mix(a, b, t))) * w;
            total += w;
        }
        outTex.write(float4(saturate(sum / total), 1.0), gid);
    }
    """
}

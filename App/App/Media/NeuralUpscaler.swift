import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox

/// Apple's real-time super resolution (a neural network on the Neural Engine, macOS 26) for the sizes a console sends.
///
/// The network refuses pictures over 1280 pixels a side at ×1.5 (960 at ×2), so a 1080p picture is cut into two
/// overlapping tiles, each one is enlarged, and the tiles are blended back into one 2880×1620 picture. The overlap
/// hides the seam: near its own edges the network lacks context, so those pixels are never shown.
///
/// Measured on an M3 at the pace of a 60 FPS game: 1080p ×1.5 takes 11 ms, ×2 (six tiles) 17 to 23 ms. Hence ×1.5
/// for 1080p (the GPU does the rest up to 4K) and ×2 for the smaller streams. Tiles are cut and joined by the
/// processor: between two frames the GPU slows down, and took up to 6 ms for the same copies.
@available(macOS 26.0, *)
final class NeuralUpscaler: @unchecked Sendable {
    /// How a picture is cut, in columns as high as it is. Everything is in source pixels.
    struct Layout: Equatable {
        let factor: Double
        let width: Int, height: Int
        let tileWidth: Int, tileHeight: Int
        let origins: [Int]
        var outputWidth: Int { enlarged(width) }
        var outputHeight: Int { enlarged(height) }
        func enlarged(_ size: Int) -> Int { Int((Double(size) * factor).rounded()) }
    }

    /// Source pixels shared by two neighbouring tiles, at least.
    static let overlap = 32
    /// Repeated pixels past the right edge, so that the network's own edge falls outside of the picture.
    private static let margin = 8

    /// The fewest tiles the network takes for this size, or nil when it takes none.
    static func layout(width: Int, height: Int) -> Layout? {
        // Multiples of 4 stay whole and even (the chroma planes are half the size) once multiplied by 1.5.
        guard width >= 96, height >= 96, width % 4 == 0, height % 4 == 0, VTLowLatencySuperResolutionScalerConfiguration.isSupported else { return nil }
        let factor = width * height > 1280 * 720 ? 1.5 : 2.0
        // Multiples of 32: the network is up to 30 % faster on them (what sticks out repeats the last line).
        func rounded(_ size: Int) -> Int { (size + 31) / 32 * 32 }
        let tileHeight = rounded(height)
        for parts in 1...3 {
            let covered = parts == 1 ? width : width + margin
            let tileWidth = rounded((covered + (parts - 1) * overlap + parts - 1) / parts)
            guard parts == 1 || tileWidth < width,
                  VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: tileWidth, frameHeight: tileHeight).contains(Float(factor)) else { continue }
            return Layout(factor: factor, width: width, height: height, tileWidth: tileWidth, tileHeight: tileHeight,
                          origins: parts == 1 ? [0] : (0..<parts).map { ($0 * (covered - tileWidth) / (parts - 1)) / 4 * 4 })
        }
        return nil
    }

    let layout: Layout
    private static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private let processor = VTFrameProcessor()
    private let tilePool: CVPixelBufferPool
    private let enlargedPool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    /// 10-bit or full-range streams, brought to the only format the network takes.
    private var transfer: VTPixelTransferSession?
    private var convertedPool: CVPixelBufferPool?
    private var frameIndex: CMTimeValue = 0

    init?(width: Int, height: Int) {
        guard let layout = Self.layout(width: width, height: height) else { return nil }
        let configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: layout.tileWidth, frameHeight: layout.tileHeight, scaleFactor: Float(layout.factor))
        guard configuration.supportedPixelFormats.contains(Self.format),
              let tiles = Self.pool(layout.tileWidth, layout.tileHeight, configuration.sourcePixelBufferAttributes),
              let enlarged = Self.pool(layout.enlarged(layout.tileWidth), layout.enlarged(layout.tileHeight), configuration.destinationPixelBufferAttributes),
              let outputs = Self.pool(layout.outputWidth, layout.outputHeight) else { return nil }
        do { try processor.startSession(configuration: configuration) } catch { return nil }
        self.layout = layout
        self.tilePool = tiles
        self.enlargedPool = enlarged
        self.outputPool = outputs
        // The first picture takes far longer than the others: better now than during the game.
        guard let blank = Self.pool(width, height).flatMap(Self.buffer), upscale(blank, timeout: 3) != nil else { return nil }
    }

    deinit { processor.endSession() }

    private static func pool(_ width: Int, _ height: Int, _ base: [String: Any] = [:]) -> CVPixelBufferPool? {
        var wanted = base
        wanted[kCVPixelBufferPixelFormatTypeKey as String] = format
        wanted[kCVPixelBufferWidthKey as String] = width
        wanted[kCVPixelBufferHeightKey as String] = height
        wanted[kCVPixelBufferMetalCompatibilityKey as String] = true
        wanted[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        var made: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, wanted as CFDictionary, &made)
        return made
    }

    private static func buffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        return made
    }

    private func compatible(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(source) == Self.format { return source }
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        if convertedPool == nil { convertedPool = Self.pool(layout.width, layout.height) }
        guard let transfer, let convertedPool, let made = Self.buffer(convertedPool) else { return nil }
        CVBufferPropagateAttachments(source, made)
        return VTPixelTransferSessionTransferImage(transfer, from: source, to: made) == noErr ? made : nil
    }

    /// Enlarges one decoded frame (4:2:0). Blocks until the picture is ready; nil if it cannot be made.
    /// One call at a time.
    func upscale(_ source: CVPixelBuffer, timeout: TimeInterval = 0.1) -> CVPixelBuffer? {
        guard CVPixelBufferGetWidth(source) == layout.width, CVPixelBufferGetHeight(source) == layout.height,
              let picture = compatible(source), CVPixelBufferGetPlaneCount(picture) == 2 else { return nil }
        var enlarged: [CVPixelBuffer] = []
        let group = DispatchGroup(), outcome = Outcome()
        for origin in layout.origins {
            guard let tile = Self.buffer(tilePool), let big = Self.buffer(enlargedPool), Self.cut(picture, at: origin, into: tile) else { return nil }
            let time = CMTime(value: frameIndex, timescale: 600)
            frameIndex += 1
            guard let from = VTFrameProcessorFrame(buffer: tile, presentationTimeStamp: time),
                  let to = VTFrameProcessorFrame(buffer: big, presentationTimeStamp: time) else { return nil }
            enlarged.append(big)
            group.enter()
            // The first tile is already being enlarged while the second one is cut.
            processor.process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: from, destinationFrame: to)) { _, error in
                if error != nil { outcome.fail() }
                group.leave()
            }
        }
        // A network that stalls must not hold the game's picture back.
        guard group.wait(timeout: .now() + timeout) == .success, !outcome.failed,
              let output = Self.buffer(outputPool), join(enlarged, into: output) else { return nil }
        // Same colour description as the game's frame, or it would be converted differently.
        CVBufferPropagateAttachments(picture, output)
        return output
    }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var failed: Bool { lock.withLock { value } }
        func fail() { lock.withLock { value = true } }
    }

    /// Copies the column of `picture` that starts at `origin`; lines past the bottom repeat the last one.
    private static func cut(_ picture: CVPixelBuffer, at origin: Int, into tile: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        CVPixelBufferLockBaseAddress(tile, [])
        defer {
            CVPixelBufferUnlockBaseAddress(tile, [])
            CVPixelBufferUnlockBaseAddress(picture, .readOnly)
        }
        // A chroma sample pair takes two bytes for two pixels: offsets and widths in bytes are the same in both planes.
        let wanted = CVPixelBufferGetWidth(tile), bytes = min(wanted, CVPixelBufferGetWidth(picture) - origin)
        for plane in 0..<2 {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(picture, plane), let to = CVPixelBufferGetBaseAddressOfPlane(tile, plane) else { return false }
            let fromRow = CVPixelBufferGetBytesPerRowOfPlane(picture, plane), toRow = CVPixelBufferGetBytesPerRowOfPlane(tile, plane)
            let last = CVPixelBufferGetHeightOfPlane(picture, plane) - 1, step = plane + 1
            for y in 0..<CVPixelBufferGetHeightOfPlane(tile, plane) {
                let line = to + y * toRow
                memcpy(line, from + min(y, last) * fromRow + origin, bytes)
                for x in stride(from: bytes, to: wanted, by: step) { memcpy(line + x, line + bytes - step, step) }
            }
        }
        return true
    }

    /// Puts the enlarged tiles side by side, blended over the middle half of what they share. The outer quarters show
    /// one tile only: those are the pixels the network made without seeing what is next to them.
    private func join(_ tiles: [CVPixelBuffer], into output: CVPixelBuffer) -> Bool {
        tiles.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            tiles.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) }
        }
        let starts = layout.origins.map(layout.enlarged), tileWidth = layout.enlarged(layout.tileWidth), width = layout.outputWidth
        for plane in 0..<2 {
            guard let to = CVPixelBufferGetBaseAddressOfPlane(output, plane)?.assumingMemoryBound(to: UInt8.self) else { return false }
            let toRow = CVPixelBufferGetBytesPerRowOfPlane(output, plane), lines = CVPixelBufferGetHeightOfPlane(output, plane), step = plane + 1
            for (i, tile) in tiles.enumerated() {
                guard let from = CVPixelBufferGetBaseAddressOfPlane(tile, plane)?.assumingMemoryBound(to: UInt8.self) else { return false }
                let fromRow = CVPixelBufferGetBytesPerRowOfPlane(tile, plane), start = starts[i]
                let shared = i == 0 ? 0 : starts[i - 1] + tileWidth - start
                // Even positions, so that a pair of chroma samples is never split.
                let blendStart = shared / 4 / 2 * 2, blended = shared / 2 / 2 * 2
                let copied = blendStart + blended, end = min(tileWidth, width - start)
                let shares = (0..<blended).map { Int32((Double($0 / step * step) + Double(step) / 2) / Double(max(blended, 1)) * 256) }
                shares.withUnsafeBufferPointer { share in
                    for y in 0..<lines {
                        let line = to + y * toRow + start, source = from + y * fromRow
                        for x in 0..<blended {
                            let old = Int32(line[blendStart + x]), new = Int32(source[blendStart + x])
                            line[blendStart + x] = UInt8(truncatingIfNeeded: (old * (256 - share[x]) + new * share[x] + 128) >> 8)
                        }
                        memcpy(line + copied, source + copied, end - copied)
                    }
                }
            }
        }
        return true
    }
}

/// Stops the super resolution network when it does not keep up with the game: every frame must be done before the next
/// one arrives, or they pile up. FSR 1 replaces it meanwhile; the pauses grow, so the picture does not keep changing.
struct NeuralGovernor {
    private(set) var emaTime: CFTimeInterval = 0
    private(set) var isPaused = false
    private var samples = 0
    private var failures = 0
    private var resumeAt: CFTimeInterval = 0
    private var pause: CFTimeInterval = 30

    static let warmUp = 45
    /// Share of the frame interval the network may take, on average.
    static let budget = 0.95

    mutating func allows(now: CFTimeInterval) -> Bool {
        if isPaused, now >= resumeAt {
            isPaused = false
            samples = 0
            failures = 0
            emaTime = 0
        }
        return !isPaused
    }

    mutating func record(time: CFTimeInterval, failed: Bool, interval: CFTimeInterval, now: CFTimeInterval) {
        samples += 1
        failures = failed ? failures + 1 : 0
        emaTime = emaTime == 0 ? time : emaTime * 0.95 + time * 0.05
        // One missed frame goes unnoticed (FSR 1 draws it); three in a row means the network is stuck.
        guard failures >= 3 || (samples >= Self.warmUp && emaTime > interval * Self.budget) else { return }
        isPaused = true
        emaTime = 0
        resumeAt = now + pause
        pause = min(pause * 2, 600)
    }
}

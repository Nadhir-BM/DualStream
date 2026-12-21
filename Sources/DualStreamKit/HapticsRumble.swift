import Foundation

/// A PS5 that knows a DualSense is connected sends its vibrations as "haptic audio" (16-bit stereo
/// PCM at 3 kHz, left channel = left actuator) instead of rumble messages. The Mac cannot play that
/// audio on the controller, so its loudness drives the two rumble motors instead.
/// Not thread-safe: the session calls it from its receive thread only.
public final class DSHapticsRumbleConverter {
    /// After this long without haptic audio the motors stop (the console sends nothing when idle).
    public static let silenceTimeout: Double = 0.06
    /// Changes smaller than this are not sent again (the audio arrives 100 times a second).
    static let minimumStep = 6

    private var lastSequence: UInt16?
    private var lastFrameTime: Double = 0
    public private(set) var level: (left: UInt8, right: UInt8) = (0, 0)

    public init() {}

    /// Loudness of one frame, 0…255 per side. Peak value, so short taps are felt as well.
    public static func level(ofFrame frame: UnsafeRawBufferPointer) -> (left: UInt8, right: UInt8) {
        var peakLeft: Int32 = 0
        var peakRight: Int32 = 0
        let samples = frame.count / 4
        for i in 0..<samples {
            let l = Int32(Int16(littleEndian: frame.loadUnaligned(fromByteOffset: i * 4, as: Int16.self)))
            let r = Int32(Int16(littleEndian: frame.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self)))
            peakLeft = max(peakLeft, abs(l))
            peakRight = max(peakRight, abs(r))
        }
        func scale(_ peak: Int32) -> UInt8 { UInt8(min(255, peak * 255 / 32767)) }
        return (scale(peakLeft), scale(peakRight))
    }

    /// Reads one haptic packet. Returns the new motor levels when they changed enough to send.
    public func ingest(_ unit: DSTakionMediaUnit, now: Double) -> (left: UInt8, right: UInt8)? {
        guard unit.isHaptics, unit.payloadCount >= 4 else { return nil }
        let raw = UnsafeRawBufferPointer(start: unit.payloadPtr, count: unit.payloadCount)
        let unitBytes = unit.audioUnitSize
        let sources = unit.audioSourceUnitCount
        var frames: [UnsafeRawBufferPointer] = []
        if unitBytes > 0, sources > 0, unit.payloadCount >= unitBytes * sources {
            // Source frames only: the redundant (FEC) frames repeat earlier ones.
            for i in 0..<sources {
                let sequence = unit.frameIndex &+ UInt16(i)
                if let last = lastSequence, !DSSeq16.lessThan(last, sequence) { continue }
                lastSequence = sequence
                frames.append(UnsafeRawBufferPointer(rebasing: raw[(i * unitBytes)..<((i + 1) * unitBytes)]))
            }
        } else {
            frames.append(raw)
        }
        guard let newest = frames.last else { return nil }
        lastFrameTime = now
        return update(to: Self.level(ofFrame: newest))
    }

    /// Called often while streaming: stops the motors once the haptic audio has gone quiet.
    public func tick(now: Double) -> (left: UInt8, right: UInt8)? {
        guard level.left > 0 || level.right > 0, now - lastFrameTime > Self.silenceTimeout else { return nil }
        level = (0, 0)
        return level
    }

    public func reset() {
        lastSequence = nil
        lastFrameTime = 0
        level = (0, 0)
    }

    private func update(to new: (left: UInt8, right: UInt8)) -> (left: UInt8, right: UInt8)? {
        let moved = abs(Int(new.left) - Int(level.left)) >= Self.minimumStep
            || abs(Int(new.right) - Int(level.right)) >= Self.minimumStep
            || ((new.left == 0) != (level.left == 0))
            || ((new.right == 0) != (level.right == 0))
        guard moved else { return nil }
        level = new
        return new
    }
}

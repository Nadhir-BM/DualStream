import Foundation
import AudioToolbox

// MARK: - Audio Stream Format Descriptor (14-Byte Wire Header)

public struct DSAudioStreamHeader: Sendable, Equatable {
    public static let wireByteCount = 14

    public var channels: UInt8
    public var sampleRate: UInt32
    public var samplesPerFrame: UInt32

    public init(
        channels: UInt8 = 2,
        sampleRate: UInt32 = 48_000,
        samplesPerFrame: UInt32 = 480
    ) {
        self.channels = channels
        self.sampleRate = sampleRate
        self.samplesPerFrame = samplesPerFrame
    }

    public init?(wireData: Data) {
        guard wireData.count >= Self.wireByteCount else { return nil }
        let bytes = Array(wireData.prefix(Self.wireByteCount))
        self.channels = bytes[0]
        self.sampleRate = (UInt32(bytes[2]) << 24) | (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 8) | UInt32(bytes[5])
        self.samplesPerFrame = (UInt32(bytes[6]) << 24) | (UInt32(bytes[7]) << 16) | (UInt32(bytes[8]) << 8) | UInt32(bytes[9])
    }

    public static func microphoneDefaultWireBytes() -> Data {
        var out = [UInt8](repeating: 0, count: wireByteCount)
        out[0] = 1   // 1 channel
        out[1] = 16  // 16-bit
        let rateBE = UInt32(48_000).bigEndian
        let frameBE = UInt32(480).bigEndian
        let oneBE = UInt32(1).bigEndian
        withUnsafeBytes(of: rateBE) { for i in 0..<4 { out[2 + i] = $0[i] } }
        withUnsafeBytes(of: frameBE) { for i in 0..<4 { out[6 + i] = $0[i] } }
        withUnsafeBytes(of: oneBE) { for i in 0..<4 { out[10 + i] = $0[i] } }
        return Data(out)
    }
}

// MARK: - Native Apple AudioToolbox Opus Decoder + Temporal FEC Jitter Ring

/// Non-zero sentinel returned by AudioConverter input callbacks once the current packet is consumed,
/// avoiding end-of-stream latch (`noErr` + 0 packets marks the converter drained permanently).
let dsAudioConverterNoMoreData: OSStatus = 0x6E6F_6474 // 'nodt'

public final class DSOpusAudioReceiver: @unchecked Sendable {
    private struct JitterSlot {
        var occupied: Bool = false
        var frameIndex: UInt16 = 0
        var length: Int = 0
        var bytes: [UInt8] = [UInt8](repeating: 0, count: 512)
    }

    private final class DecoderCallbackContext {
        var packetPtr: UnsafePointer<UInt8>?
        var packetSize: UInt32 = 0
        let packetDesc: UnsafeMutablePointer<AudioStreamPacketDescription> = {
            let p = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
            p.initialize(to: AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: 0))
            return p
        }()
        var consumed: Bool = false

        deinit {
            packetDesc.deinitialize(count: 1)
            packetDesc.deallocate()
        }
    }

    private static let jitterCapacity = 8
    private static let jitterPrefillCount = 2
    private static let gapSkipThreshold = 3

    private let lock = DSUnfairLock()
    private var header = DSAudioStreamHeader()
    private var converter: AudioConverterRef?
    private let callbackCtx = DecoderCallbackContext()
    private var pcmScratch: [Int16] = [Int16](repeating: 0, count: 4096)
    private var drainOutputBuffer: [Int16] = []

    private var slots: [JitterSlot] = (0..<jitterCapacity).map { _ in JitterSlot() }
    private var occupiedCount: Int = 0
    private var nextExpectedSeq: UInt16 = 0
    private var seqTrackingValid: Bool = false
    private var playbackStarted: Bool = false
    private var startupWrapGuard: Bool = true

    public var onFormatConfigured: ((UInt32, UInt32) -> Void)?
    public var onPCMDecoded: ((UnsafePointer<Int16>, Int) -> Void)?

    public init() {
        drainOutputBuffer.reserveCapacity(8192)
    }

    deinit {
        lock.withLock {
            if let conv = converter {
                AudioConverterDispose(conv)
                converter = nil
            }
        }
    }

    public func configure(with streamHeader: DSAudioStreamHeader) {
        let ch: UInt32 = (streamHeader.channels == 1) ? 1 : 2
        let rate: UInt32 = (8_000...96_000).contains(streamHeader.sampleRate) ? streamHeader.sampleRate : 48_000
        let frameSamples: UInt32 = (80...2_880).contains(streamHeader.samplesPerFrame) ? streamHeader.samplesPerFrame : 480
        let bytesPerFrame = 2 * ch

        lock.lock()
        if let old = converter {
            AudioConverterDispose(old)
            converter = nil
        }
        self.header = DSAudioStreamHeader(
            channels: UInt8(ch),
            sampleRate: rate,
            samplesPerFrame: frameSamples
        )
        resetJitterStateLocked()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(rate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: frameSamples,
            mBytesPerFrame: 0,
            mChannelsPerFrame: ch,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: ch,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var newConv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConv)
        if status == noErr {
            self.converter = newConv
        }
        let neededPCM = Int(frameSamples) * Int(ch) * 2
        if pcmScratch.count < neededPCM {
            pcmScratch = [Int16](repeating: 0, count: neededPCM)
        }
        lock.unlock()

        onFormatConfigured?(ch, rate)
    }

    private func resetJitterStateLocked() {
        for i in 0..<slots.count {
            slots[i].occupied = false
            slots[i].length = 0
        }
        occupiedCount = 0
        nextExpectedSeq = 0
        seqTrackingValid = false
        playbackStarted = false
        startupWrapGuard = true
    }

    public func ingestMediaUnit(_ unit: DSTakionMediaUnit) {
        guard !unit.isVideo, !unit.isHaptics, unit.codec == 5, unit.payloadCount > 0 else { return }

        let srcUnits = unit.audioSourceUnitCount
        let fecUnits = unit.audioFECUnitCount
        let unitBytes = unit.audioUnitSize
        guard unitBytes > 0, unitBytes <= 512 else { return }
        guard srcUnits + fecUnits == Int(unit.unitsInFrameTotal) else { return }
        guard unit.payloadCount == unitBytes * Int(unit.unitsInFrameTotal) else { return }

        var decodedSamples: [Int16] = []
        var totalDecodedFrames = 0
        let callback = onPCMDecoded

        lock.lock()
        if unit.frameIndex > 0x8000 {
            startupWrapGuard = false
        }

        for i in 0..<(srcUnits + fecUnits) {
            let seq: UInt16
            if i < srcUnits {
                seq = unit.frameIndex &+ UInt16(i)
            } else {
                let fecIdx = i - srcUnits
                if startupWrapGuard && (Int(unit.frameIndex) + fecIdx < fecUnits + 1) {
                    continue
                }
                seq = unit.frameIndex &- UInt16(fecUnits) &+ UInt16(fecIdx)
            }
            insertAudioFrameLocked(seq: seq, ptr: unit.payloadPtr + i * unitBytes, length: unitBytes)
        }

        drainOutputBuffer.removeAll(keepingCapacity: true)
        totalDecodedFrames = drainDecodableFramesLocked()
        if totalDecodedFrames > 0 && callback != nil {
            decodedSamples = drainOutputBuffer
        }
        lock.unlock()

        if totalDecodedFrames > 0, let callback {
            decodedSamples.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    callback(base, totalDecodedFrames)
                }
            }
        }
    }

    private func insertAudioFrameLocked(seq: UInt16, ptr: UnsafePointer<UInt8>, length: Int) {
        if seqTrackingValid && DSSeq16.lessThan(seq, nextExpectedSeq) {
            return
        }
        for i in 0..<slots.count where slots[i].occupied && slots[i].frameIndex == seq {
            return
        }

        var targetIdx: Int?
        for i in 0..<slots.count where !slots[i].occupied { targetIdx = i; break }
        if targetIdx == nil {
            if let oldestIdx = findOldestSlotIndexLocked() {
                let evictedSeq = slots[oldestIdx].frameIndex
                slots[oldestIdx].occupied = false
                occupiedCount -= 1
                if !seqTrackingValid || DSSeq16.lessOrEqual(nextExpectedSeq, evictedSeq) {
                    nextExpectedSeq = evictedSeq &+ 1
                    seqTrackingValid = true
                }
                targetIdx = oldestIdx
            }
        }

        guard let slotIdx = targetIdx else { return }
        slots[slotIdx].occupied = true
        slots[slotIdx].frameIndex = seq
        slots[slotIdx].length = length
        slots[slotIdx].bytes.withUnsafeMutableBufferPointer { dst in
            if let base = dst.baseAddress {
                memcpy(base, ptr, length)
            }
        }
        occupiedCount += 1

        if !seqTrackingValid {
            nextExpectedSeq = seq
            seqTrackingValid = true
        } else if !playbackStarted && DSSeq16.lessThan(seq, nextExpectedSeq) {
            nextExpectedSeq = seq
        }
    }

    private func findOldestSlotIndexLocked() -> Int? {
        var best: Int?
        for i in 0..<slots.count where slots[i].occupied {
            if let cur = best {
                if DSSeq16.lessThan(slots[i].frameIndex, slots[cur].frameIndex) {
                    best = i
                }
            } else {
                best = i
            }
        }
        return best
    }

    private func drainDecodableFramesLocked() -> Int {
        if !playbackStarted {
            guard occupiedCount >= Self.jitterPrefillCount else { return 0 }
            if let oldest = findOldestSlotIndexLocked() {
                nextExpectedSeq = slots[oldest].frameIndex
                seqTrackingValid = true
            }
            playbackStarted = true
        }

        var decodedFramesTotal = 0

        while occupiedCount > 0 {
            var exactFound: Int?
            for i in 0..<slots.count where slots[i].occupied && slots[i].frameIndex == nextExpectedSeq {
                exactFound = i
                break
            }
            if let exactIdx = exactFound {
                let len = slots[exactIdx].length
                slots[exactIdx].occupied = false
                occupiedCount -= 1
                nextExpectedSeq &+= 1

                // Decoded straight from the slot (still under the lock, nothing can overwrite it):
                // no per-packet copy or heap buffer.
                decodedFramesTotal += slots[exactIdx].bytes.withUnsafeBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return 0 }
                    return decodeSingleOpusPacketLocked(ptr: base, length: len)
                }
                continue
            }

            if occupiedCount >= Self.gapSkipThreshold, let oldestIdx = findOldestSlotIndexLocked() {
                nextExpectedSeq = slots[oldestIdx].frameIndex
                continue
            }
            break
        }
        return decodedFramesTotal
    }

    private func decodeSingleOpusPacketLocked(ptr: UnsafePointer<UInt8>, length: Int) -> Int {
        guard let conv = converter else { return 0 }
        let ch = UInt32(header.channels == 1 ? 1 : 2)
        var ioOutputFrames: UInt32 = (80...2_880).contains(header.samplesPerFrame) ? header.samplesPerFrame : 480
        let maxByteCapacity = UInt32(pcmScratch.count * MemoryLayout<Int16>.size)
        let requestedBytes = min(maxByteCapacity, UInt32(Int(ioOutputFrames) * Int(ch) * 2))

        callbackCtx.packetPtr = ptr
        callbackCtx.packetSize = UInt32(length)
        callbackCtx.packetDesc.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: ioOutputFrames,
            mDataByteSize: UInt32(length)
        )
        callbackCtx.consumed = false

        let status: OSStatus = pcmScratch.withUnsafeMutableBufferPointer { pcmBuf in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: ch,
                    mDataByteSize: requestedBytes,
                    mData: pcmBuf.baseAddress
                )
            )

            let unmanagedCtx = Unmanaged.passUnretained(callbackCtx)
            return AudioConverterFillComplexBuffer(
                conv,
                opusDecoderInputProc,
                unmanagedCtx.toOpaque(),
                &ioOutputFrames,
                &outBufferList,
                nil
            )
        }

        if (status == noErr || status == dsAudioConverterNoMoreData) && ioOutputFrames > 0 {
            let framesDecoded = Int(ioOutputFrames)
            let sampleCount = min(pcmScratch.count, framesDecoded * Int(ch))
            drainOutputBuffer.append(contentsOf: pcmScratch[0..<sampleCount])
            return framesDecoded
        }
        return 0
    }

    fileprivate static let inputCallback: AudioConverterComplexInputDataProc = { (
        _,
        ioNumberDataPackets,
        ioData,
        outDataPacketDescription,
        inUserData
    ) -> OSStatus in
        guard let inUserData else {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        let ctx = Unmanaged<DecoderCallbackContext>.fromOpaque(inUserData).takeUnretainedValue()
        if ctx.consumed || ctx.packetPtr == nil {
            ioNumberDataPackets.pointee = 0
            return dsAudioConverterNoMoreData
        }
        ctx.consumed = true
        ioNumberDataPackets.pointee = 1
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ctx.packetPtr)
        ioData.pointee.mBuffers.mDataByteSize = ctx.packetSize
        if let descOut = outDataPacketDescription {
            descOut.pointee = ctx.packetDesc
        }
        return noErr
    }
}

private let opusDecoderInputProc: AudioConverterComplexInputDataProc = DSOpusAudioReceiver.inputCallback

// MARK: - Native Apple AudioToolbox Opus Microphone Encoder (40-Byte CBR + 3-Frame Redundancy)

public final class DSOpusMicrophoneSender: @unchecked Sendable {
    private final class EncoderCallbackContext {
        var pcmPtr: UnsafePointer<Int16>?
        var frameCount: UInt32 = 0
        var consumed: Bool = false
    }

    public static let samplesPerPacket = 480 // 10 ms at 48 kHz mono
    public static let targetOpusUnitBytes = 40

    private let lock = DSUnfairLock()
    private var converter: AudioConverterRef?
    private let callbackCtx = EncoderCallbackContext()

    private var sampleRing: [Int16] = []
    private var historyOneBack = [UInt8](repeating: 0, count: targetOpusUnitBytes)
    private var historyTwoBack = [UInt8](repeating: 0, count: targetOpusUnitBytes)
    private var hasHistory = false
    private var consecutiveSilentFrames = 0
    private var nextFrameIndex: UInt16 = 0
    private var threeFrameWireScratch = [UInt8](repeating: 0, count: targetOpusUnitBytes * 3)

    public init() {
        setupEncoder()
    }

    deinit {
        if let conv = converter {
            AudioConverterDispose(conv)
        }
    }

    private func setupEncoder() {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.samplesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var newConv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &newConv) == noErr, let conv = newConv else {
            return
        }

        var cbrMode: UInt32 = kAudioCodecBitRateControlMode_Constant
        _ = AudioConverterSetProperty(
            conv,
            kAudioCodecPropertyBitRateControlMode,
            UInt32(MemoryLayout<UInt32>.size),
            &cbrMode
        )

        // 24 kbps (~30 bytes per 10 ms frame) leaves comfortable headroom within the 40-byte PlayStation unit
        var bitRate: UInt32 = 24_000
        _ = AudioConverterSetProperty(
            conv,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitRate
        )
        self.converter = conv
        self.sampleRing.reserveCapacity(Self.samplesPerPacket * 4)
    }

    /// Encodes 48 kHz mono Int16 PCM samples into 40-byte Opus packets with 3-frame rolling FEC redundancy.
    public func submitPCMSamples(
        _ samples: UnsafeBufferPointer<Int16>,
        isPS5: Bool,
        transport: DSTakionTransport
    ) {
        guard !samples.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        guard let conv = converter else { return }
        sampleRing.append(contentsOf: samples)

        var opusPacketBuf = [UInt8](repeating: 0, count: 128)

        while sampleRing.count >= Self.samplesPerPacket {
            let chunk = Array(sampleRing.prefix(Self.samplesPerPacket))
            sampleRing.removeFirst(Self.samplesPerPacket)

            var maxAmp: Int32 = 0
            for s in chunk {
                let a = abs(Int32(s))
                if a > maxAmp { maxAmp = a }
            }
            let isSilent = maxAmp < 12
            if isSilent {
                consecutiveSilentFrames += 1
                // After 2 trailing comfort-silence frames (flushing temporal FEC tail), pause UDP transmission
                if consecutiveSilentFrames > 2 {
                    hasHistory = false
                    continue
                }
            } else {
                consecutiveSilentFrames = 0
            }

            var ioPackets: UInt32 = 1
            var outPacketDesc = AudioStreamPacketDescription()

            let status: OSStatus = chunk.withUnsafeBufferPointer { pcmPtr in
                opusPacketBuf.withUnsafeMutableBufferPointer { outPtr in
                    callbackCtx.pcmPtr = pcmPtr.baseAddress
                    callbackCtx.frameCount = UInt32(Self.samplesPerPacket)
                    callbackCtx.consumed = false

                    var outBL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: UInt32(outPtr.count),
                            mData: outPtr.baseAddress
                        )
                    )
                    let unmanaged = Unmanaged.passUnretained(callbackCtx)
                    return AudioConverterFillComplexBuffer(
                        conv,
                        opusEncoderInputProc,
                        unmanaged.toOpaque(),
                        &ioPackets,
                        &outBL,
                        &outPacketDesc
                    )
                }
            }

            guard status == noErr || status == dsAudioConverterNoMoreData, ioPackets == 1 else { continue }
            let encodedLen = Int(outPacketDesc.mDataByteSize)
            guard encodedLen > 2, encodedLen <= Self.targetOpusUnitBytes else { continue }

            var unit40 = [UInt8](repeating: 0, count: Self.targetOpusUnitBytes)
            for i in 0..<encodedLen { unit40[i] = opusPacketBuf[i] }

            if !hasHistory {
                // Valid 3-byte Opus silence TOC frame (48 kHz mono CELT/SILK comfort frame) for initial history slots
                let silentUnit: [UInt8] = [0xF8, 0xFF, 0xFE] + [UInt8](repeating: 0, count: Self.targetOpusUnitBytes - 3)
                historyOneBack = silentUnit
                historyTwoBack = silentUnit
                hasHistory = true
            }

            // Wire order: [current, twoBack, oneBack]
            for i in 0..<Self.targetOpusUnitBytes {
                threeFrameWireScratch[i] = unit40[i]
                threeFrameWireScratch[Self.targetOpusUnitBytes + i] = historyTwoBack[i]
                threeFrameWireScratch[2 * Self.targetOpusUnitBytes + i] = historyOneBack[i]
            }
            historyTwoBack = historyOneBack
            historyOneBack = unit40

            let seq = nextFrameIndex
            nextFrameIndex &+= 1

            threeFrameWireScratch.withUnsafeBufferPointer { wirePtr in
                try? transport.sendMicrophonePacket(
                    frameIndex: seq,
                    threeFramesPayload: wirePtr,
                    isPS5: isPS5
                )
            }
        }
    }

    fileprivate static let inputCallback: AudioConverterComplexInputDataProc = { (
        _,
        ioNumberDataPackets,
        ioData,
        outDataPacketDescription,
        inUserData
    ) -> OSStatus in
        guard let inUserData else {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        let ctx = Unmanaged<EncoderCallbackContext>.fromOpaque(inUserData).takeUnretainedValue()
        if ctx.consumed || ctx.pcmPtr == nil {
            ioNumberDataPackets.pointee = 0
            return dsAudioConverterNoMoreData
        }
        ctx.consumed = true
        ioNumberDataPackets.pointee = ctx.frameCount
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = 1
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ctx.pcmPtr)
        ioData.pointee.mBuffers.mDataByteSize = ctx.frameCount * 2
        outDataPacketDescription?.pointee = nil
        return noErr
    }
}

private let opusEncoderInputProc: AudioConverterComplexInputDataProc = DSOpusMicrophoneSender.inputCallback

import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import ChiakiCore

public struct VideoStreamStats: Sendable {
    public var width: Int = 0
    public var height: Int = 0
    public var fps: Double = 0
    public var framesReceived: Int64 = 0
    public var framesLost: Int64 = 0
    public var framesRecovered: Int64 = 0
}

/// Parses Annex-B H.264/HEVC byte streams from libchiaki and feeds hardware-accelerated
/// CMSampleBuffers into AVSampleBufferDisplayLayer with ultra-low latency.
public final class VideoToolboxRenderer: @unchecked Sendable {
    public var displayLayer: AVSampleBufferDisplayLayer?
    public var onStatsUpdated: ((VideoStreamStats) -> Void)?
    public var onRequestIDR: (() -> Void)?

    private var codec: ChiakiVideoCodec
    private var formatDescription: CMVideoFormatDescription?
    private var h264SPS: Data?
    private var h264PPS: Data?
    private var hevcVPS: Data?
    private var hevcSPS: Data?
    private var hevcPPS: Data?

    private let lock = NSLock()
    private var stats = VideoStreamStats()
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var fpsWindowFrames: Int = 0
    private var lastIDRRequestTime: CFAbsoluteTime = 0

    public init(codec: ChiakiVideoCodec) {
        self.codec = codec
    }

    public func updateCodec(_ codec: ChiakiVideoCodec) {
        lock.lock()
        self.codec = codec
        resetFormatLocked()
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        resetFormatLocked()
        stats = VideoStreamStats()
        fpsWindowFrames = 0
        fpsWindowStart = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    public func pushAnnexBFrame(
        buffer: UnsafePointer<UInt8>,
        size: Int,
        framesLost: Int32,
        frameRecovered: Bool
    ) -> Bool {
        guard size > 0 else { return true }
        let rawData = Data(bytes: buffer, count: size)
        let nalus = Self.splitAnnexBNALUs(rawData)
        guard !nalus.isEmpty else { return true }

        lock.lock()
        let activeCodec = codec
        stats.framesReceived += 1
        if framesLost > 0 { stats.framesLost += Int64(framesLost) }
        if frameRecovered { stats.framesRecovered += 1 }
        fpsWindowFrames += 1

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - fpsWindowStart
        if elapsed >= 1.0 {
            stats.fps = Double(fpsWindowFrames) / elapsed
            fpsWindowFrames = 0
            fpsWindowStart = now
            let snapshot = stats
            onStatsUpdated?(snapshot)
        }

        var vclNALUs: [Data] = []
        var paramChanged = false
        var isIDR = false

        for nalu in nalus where !nalu.isEmpty {
            if activeCodec == .h264 {
                let naluType = nalu[0] & 0x1F
                switch naluType {
                case 7:
                    if h264SPS != nalu { h264SPS = nalu; paramChanged = true }
                case 8:
                    if h264PPS != nalu { h264PPS = nalu; paramChanged = true }
                case 9:
                    break // AUD
                default:
                    if naluType == 5 { isIDR = true }
                    vclNALUs.append(nalu)
                }
            } else {
                let naluType = (nalu[0] >> 1) & 0x3F
                switch naluType {
                case 32:
                    if hevcVPS != nalu { hevcVPS = nalu; paramChanged = true }
                case 33:
                    if hevcSPS != nalu { hevcSPS = nalu; paramChanged = true }
                case 34:
                    if hevcPPS != nalu { hevcPPS = nalu; paramChanged = true }
                case 35:
                    break // AUD
                default:
                    if (16...21).contains(naluType) { isIDR = true }
                    vclNALUs.append(nalu)
                }
            }
        }

        if paramChanged || formatDescription == nil {
            if let desc = buildFormatDescriptionLocked(codec: activeCodec) {
                formatDescription = desc
                let dims = CMVideoFormatDescriptionGetDimensions(desc)
                stats.width = Int(dims.width)
                stats.height = Int(dims.height)
                onStatsUpdated?(stats)
            }
        }

        guard let fmtDesc = formatDescription, !vclNALUs.isEmpty else {
            lock.unlock()
            return true
        }
        lock.unlock()

        guard let sampleBuffer = createSampleBuffer(nalus: vclNALUs, formatDescription: fmtDesc, isSync: isIDR) else {
            return false
        }

        enqueueSampleBuffer(sampleBuffer)
        return true
    }

    private func resetFormatLocked() {
        formatDescription = nil
        h264SPS = nil
        h264PPS = nil
        hevcVPS = nil
        hevcSPS = nil
        hevcPPS = nil
    }

    private func buildFormatDescriptionLocked(codec: ChiakiVideoCodec) -> CMVideoFormatDescription? {
        if codec == .h264 {
            guard let sps = h264SPS, let pps = h264PPS else { return nil }
            var desc: CMVideoFormatDescription?
            let status = sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    guard let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return OSStatus(-1)
                    }
                    let pointers = [spsPtr, ppsPtr]
                    let sizes = [sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 2,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &desc
                            )
                        }
                    }
                }
            }
            return status == noErr ? desc : nil
        } else {
            guard let vps = hevcVPS, let sps = hevcSPS, let pps = hevcPPS else { return nil }
            var desc: CMVideoFormatDescription?
            let status = vps.withUnsafeBytes { vpsBuf in
                sps.withUnsafeBytes { spsBuf in
                    pps.withUnsafeBytes { ppsBuf in
                        guard let vpsPtr = vpsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return OSStatus(-1)
                        }
                        let pointers = [vpsPtr, spsPtr, ppsPtr]
                        let sizes = [vps.count, sps.count, pps.count]
                        return pointers.withUnsafeBufferPointer { ptrBuf in
                            sizes.withUnsafeBufferPointer { sizeBuf in
                                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                    allocator: kCFAllocatorDefault,
                                    parameterSetCount: 3,
                                    parameterSetPointers: ptrBuf.baseAddress!,
                                    parameterSetSizes: sizeBuf.baseAddress!,
                                    nalUnitHeaderLength: 4,
                                    extensions: nil,
                                    formatDescriptionOut: &desc
                                )
                            }
                        }
                    }
                }
            }
            return status == noErr ? desc : nil
        }
    }

    private func createSampleBuffer(
        nalus: [Data],
        formatDescription: CMVideoFormatDescription,
        isSync: Bool
    ) -> CMSampleBuffer? {
        let totalLength = nalus.reduce(0) { $0 + 4 + $1.count }
        guard totalLength > 0 else { return nil }

        var payload = Data(capacity: totalLength)
        for nalu in nalus {
            var lengthBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { payload.append(contentsOf: $0) }
            payload.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let replaceStatus = payload.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: payload.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = payload.count
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
            if !isSync {
                dict[kCMSampleAttachmentKey_NotSync as String] = kCFBooleanTrue
            }
        }
        return sampleBuffer
    }

    private func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let layer = displayLayer else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            let shouldRequest = (now - lastIDRRequestTime) > 1.0
            if shouldRequest { lastIDRRequestTime = now }
            lock.unlock()
            if shouldRequest {
                onRequestIDR?()
            }
        }
        renderer.enqueue(sampleBuffer)
    }

    private static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        var result: [Data] = []
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = data.count
            var i = 0
            var naluStart: Int? = nil

            while i < count {
                var startCodeLen = 0
                if i + 3 < count && base[i] == 0 && base[i + 1] == 0 && base[i + 2] == 0 && base[i + 3] == 1 {
                    startCodeLen = 4
                } else if i + 2 < count && base[i] == 0 && base[i + 1] == 0 && base[i + 2] == 1 {
                    startCodeLen = 3
                }

                if startCodeLen > 0 {
                    if let prevStart = naluStart, i > prevStart {
                        result.append(Data(bytes: base + prevStart, count: i - prevStart))
                    }
                    i += startCodeLen
                    naluStart = i
                } else {
                    i += 1
                }
            }

            if let prevStart = naluStart, count > prevStart {
                result.append(Data(bytes: base + prevStart, count: count - prevStart))
            }
        }
        return result
    }
}

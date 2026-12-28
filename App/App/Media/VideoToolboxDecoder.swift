import Foundation
import AVFoundation
import QuartzCore
import CoreMedia
import CoreVideo
import VideoToolbox
import os
import DualStreamKit
import DualStreamCrypto

public struct VideoStreamStats: Sendable, Equatable {
    public var width: Int = 0
    public var height: Int = 0
    public var fps: Double = 0
    public var decodeTimeMs: Double = 0
    public var isHardwareAccelerated: Bool = false
    public var codecName: String = "HEVC"
    /// Frames the decoder actually produced per second (received FPS minus decode failures / skips).
    public var decodedFPS: Double = 0
    /// Bit depth of the coded stream (from the SPS) and colour description of the decoded frames.
    public var bitDepth: Int = 8
    public var colorDescription: String = ""
}

/// Presentation times for the frames given to `AVSampleBufferDisplayLayer` (HDR10): evenly spaced, one
/// stream period apart, and just far enough ahead to absorb the arrival jitter measured on this network.
struct SampleBufferTimeline {
    /// Same smoothed clock and jitter buffer as the Metal path. The layer picks the refresh by itself, so
    /// times are not snapped to a refresh grid here (1 ms grid).
    private var pacer: FramePacer<Void>
    private var appliedDelay: CFTimeInterval?
    private var lastTime: CFTimeInterval?

    /// Time the layer needs between receiving a frame and showing it.
    static let layerLead: CFTimeInterval = 0.004
    /// Most the delay goes down per frame, so that spacing stays even while it does.
    static let delayStepDown: CFTimeInterval = 0.0005

    init(streamFPS: Int = 60, lowLatency: Bool = false, strongPacing: Bool = true) {
        pacer = FramePacer(nominalInterval: 1.0 / Double(max(streamFPS, 1)))
        pacer.refreshPeriod = 0.001
        pacer.leadTime = Self.layerLead
        setLimits(lowLatency: lowLatency, strongPacing: strongPacing)
    }

    mutating func setLimits(lowLatency: Bool, strongPacing: Bool) {
        pacer.applyLimits(lowLatency: lowLatency, strongPacing: strongPacing)
    }

    mutating func reset() {
        pacer.reset()
        appliedDelay = nil
        lastTime = nil
    }

    /// Time to show the frame arriving `now`. `slots` = 1 + frames missing just before it.
    mutating func presentationTime(arrival now: CFTimeInterval, slots: Int) -> CFTimeInterval {
        let (previous, current) = pacer.slot(forArrival: now, slots: slots)
        pacer.enqueue([()], previous: previous, current: current, now: now)
        // Only the times are used: the layer holds the frames.
        _ = pacer.select(target: .greatestFiniteMagnitude)
        let delay = max(pacer.delay, (appliedDelay ?? 0) - Self.delayStepDown)
        appliedDelay = delay
        // Later than planned: show it at once. Times always go forward.
        let time = max(current + delay, now + 0.001, (lastTime ?? 0) + 0.001)
        lastTime = time
        return time
    }
}

/// Parses Annex-B H.264/HEVC byte streams with a zero-allocation C/memchr scanner,
/// decodes frames on a dedicated hardware VTDecompressionSession (Apple Silicon Media Engine),
/// and presents zero-copy IOSurface buffers via AVSampleBufferDisplayLayer.
public final class VideoToolboxRenderer: @unchecked Sendable {
    private weak var _displayLayer: AVSampleBufferDisplayLayer?
    public var displayLayer: AVSampleBufferDisplayLayer? {
        get { presenterLock.lock(); defer { presenterLock.unlock() }; return _displayLayer }
        set {
            if let newValue { Self.runOnHostClock(newValue) }
            presenterLock.lock(); _displayLayer = newValue; presenterLock.unlock()
        }
    }

    /// Presentation times of the layer path (guarded by `lock`).
    private var timeline = SampleBufferTimeline()

    /// Call before a stream starts: received FPS and jitter-buffer settings for the layer path (HDR10).
    func configureLayerPacing(streamFPS: Int, lowLatency: Bool, strongPacing: Bool) {
        lock.lock()
        timeline = SampleBufferTimeline(streamFPS: streamFPS, lowLatency: lowLatency, strongPacing: strongPacing)
        lock.unlock()
    }

    /// Same settings, changed during a stream.
    func updateLayerPacing(lowLatency: Bool, strongPacing: Bool) {
        lock.lock()
        timeline.setLimits(lowLatency: lowLatency, strongPacing: strongPacing)
        lock.unlock()
    }

    /// The layer shows each frame at its presentation time, read on the Mac's host clock.
    static func runOnHostClock(_ layer: AVSampleBufferDisplayLayer) {
        guard layer.controlTimebase == nil else { return }
        let clock = CMClockGetHostTimeClock()
        var timebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: clock, timebaseOut: &timebase) == noErr,
              let timebase else { return }
        let now = CMClockGetTime(clock)
        guard CMTimebaseSetRateAndAnchorTime(timebase, rate: 1, anchorTime: now, immediateSourceTime: now) == noErr else { return }
        layer.controlTimebase = timebase
    }

    /// Time every frame of the layer path (HDR10) spends in each stage, up to its planned display time.
    let layerProbe = LatencyProbe()

    /// Frames the layer (HDR10) did not show since the stream started; nil when macOS does not tell (before 14.4).
    /// Its other counter, the accumulated delay, is not used: it stays at zero on a 60 Hz screen, where a frame
    /// planned between two refreshes cannot be on time.
    func readLayerDroppedFrames(_ completion: @escaping @Sendable (Int?) -> Void) {
        guard #available(macOS 14.4, *), let layer = displayLayer else { completion(nil); return }
        layer.sampleBufferRenderer.loadVideoPerformanceMetrics { completion($0?.numberOfDroppedFrames) }
    }

    public var onStatsUpdated: ((VideoStreamStats) -> Void)?
    public var onRequestIDR: (() -> Void)?

    /// When set, decoded SDR frames go through the Metal presenter (upscaling / frame generation)
    /// instead of the AVSampleBufferDisplayLayer.
    private var _metalPresenter: MetalVideoPresenter?
    private let presenterLock = NSLock()
    public var metalPresenter: MetalVideoPresenter? {
        get { presenterLock.lock(); defer { presenterLock.unlock() }; return _metalPresenter }
        set { presenterLock.lock(); _metalPresenter = newValue; presenterLock.unlock() }
    }

    private var codec: DSVideoCodec
    private var formatDescription: CMVideoFormatDescription?
    private var formatGeneration: UInt64 = 0
    private var h264SPS: Data?
    private var h264PPS: Data?
    private var hevcVPS: Data?
    private var hevcSPS: Data?
    private var hevcPPS: Data?

    private let lock = NSLock()
    private var stats = VideoStreamStats()
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var fpsWindowFrames: Int = 0
    private var decodedWindowFrames: Int = 0
    private var lastColorDescription: YCbCrDescription?
    private var lastIDRRequestTime: CFAbsoluteTime = 0
    private var emaDecodeMs: Double = 0

    private let decodeQueue = DispatchQueue(label: "com.nadhir.dualstream.vtdecode", qos: .userInteractive)
    private var vtSession: VTDecompressionSession?
    private var vtSessionFormatGeneration: UInt64 = 0
    private var vtSessionCodec: DSVideoCodec?
    private var vtSessionIsHardware = false
    /// Output format description reused across frames (only rebuilt when the decoded buffer layout changes).
    private var cachedOutputFormat: CMVideoFormatDescription?

    private let inFlightLock: UnsafeMutablePointer<os_unfair_lock>
    private var inFlightFrames: Int = 0
    /// HEVC/H.264 frames reference earlier ones: once a frame could not be decoded (or was skipped),
    /// every following P-frame fails with kVTVideoDecoderBadDataErr until the next keyframe. In that
    /// state we stop feeding the decoder and periodically re-request an IDR.
    private var awaitingKeyframe = false
    /// Frames received but not sent to the decoder (waiting for a keyframe): they still took display slots.
    private var skippedSlots = 0
    private var lastAwaitIDRRequest: CFAbsoluteTime = 0
    /// When the decoder started waiting for a keyframe, and the last frame tried anyway.
    private var awaitingSince: CFAbsoluteTime = 0
    private var lastProbeTime: CFAbsoluteTime = 0
    private var resetGeneration: UInt64 = 0
    /// Screenshot waiting for the next decoded frame (guarded by `lock`). The frame is handed over
    /// once, then dropped: no decoded buffer is kept around between captures.
    private var pendingFrameCapture: ((CVPixelBuffer, Bool) -> Void)?
    /// Receives every decoded frame (video recording): buffer, arrival, display slots, HDR. Guarded by `lock`.
    private var frameTap: ((CVPixelBuffer, CFTimeInterval, Int, Bool) -> Void)?

    public init(codec: DSVideoCodec) {
        self.codec = codec
        self.inFlightLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.inFlightLock.initialize(to: os_unfair_lock())
        self.stats.codecName = Self.shortCodecLabel(codec)
    }

    deinit {
        let sessionToDestroy: VTDecompressionSession? = vtSession
        vtSession = nil
        if let sessionToDestroy {
            VTDecompressionSessionInvalidate(sessionToDestroy)
        }
        inFlightLock.deinitialize(count: 1)
        inFlightLock.deallocate()
    }

    /// Hands the next decoded frame, as the console sent it (before any Mac processing), to
    /// `handler` on a background queue. The Bool is true for an HDR10 frame. A newer request
    /// replaces one still waiting.
    public func captureNextFrame(_ handler: @escaping (CVPixelBuffer, Bool) -> Void) {
        lock.lock()
        pendingFrameCapture = handler
        lock.unlock()
    }

    /// Called on the decoding thread for each frame: must return at once.
    func setFrameTap(_ tap: ((CVPixelBuffer, CFTimeInterval, Int, Bool) -> Void)?) {
        lock.lock()
        frameTap = tap
        lock.unlock()
    }

    /// Drops a capture still waiting (no frame came in time).
    public func cancelFrameCapture() {
        lock.lock()
        pendingFrameCapture = nil
        lock.unlock()
    }

    public func updateCodec(_ codec: DSVideoCodec) {
        lock.lock()
        self.codec = codec
        self.stats.codecName = Self.shortCodecLabel(codec)
        resetFormatLocked()
        lock.unlock()
    }

    public func reset() {
        os_unfair_lock_lock(inFlightLock)
        resetGeneration &+= 1
        inFlightFrames = 0
        awaitingKeyframe = false
        awaitingSince = 0
        skippedSlots = 0
        os_unfair_lock_unlock(inFlightLock)

        lock.lock()
        resetFormatLocked()
        let currentCodec = codec
        stats = VideoStreamStats()
        stats.codecName = Self.shortCodecLabel(currentCodec)
        fpsWindowFrames = 0
        decodedWindowFrames = 0
        lastColorDescription = nil
        fpsWindowStart = CFAbsoluteTimeGetCurrent()
        emaDecodeMs = 0
        timeline.reset()
        lock.unlock()
        layerProbe.reset()

        decodeQueue.async { [weak self] in
            self?.teardownVTSession()
        }

        DispatchQueue.main.async { [weak self] in
            guard let layer = self?.displayLayer else { return }
            if #available(macOS 14.0, *) {
                layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                layer.flushAndRemoveImage()
            }
        }
    }

    public func pushAnnexBFrame(
        buffer: UnsafePointer<UInt8>,
        size: Int,
        framesLost: Int32,
        firstPacketNs: UInt64 = 0
    ) -> Bool {
        guard size >= 3 else { return true }

        return withUnsafeTemporaryAllocation(of: DSNALUnitSpan.self, capacity: 64) { initialSpans in
            let found = ds_scan_annexb_units(buffer, size, initialSpans.baseAddress, initialSpans.count)
            guard found > 0 else { return true }

            if found <= initialSpans.count {
                return processScannedNALUs(
                    buffer: buffer,
                    spans: UnsafeBufferPointer(start: initialSpans.baseAddress, count: Int(found)),
                    framesLost: framesLost,
                    firstPacketNs: firstPacketNs
                )
            }

            return withUnsafeTemporaryAllocation(of: DSNALUnitSpan.self, capacity: Int(found)) { expandedSpans in
                let total = ds_scan_annexb_units(buffer, size, expandedSpans.baseAddress, expandedSpans.count)
                let count = min(Int(total), expandedSpans.count)
                return processScannedNALUs(
                    buffer: buffer,
                    spans: UnsafeBufferPointer(start: expandedSpans.baseAddress, count: count),
                    framesLost: framesLost,
                    firstPacketNs: firstPacketNs
                )
            }
        }
    }

    private func processScannedNALUs(
        buffer: UnsafePointer<UInt8>,
        spans: UnsafeBufferPointer<DSNALUnitSpan>,
        framesLost: Int32,
        firstPacketNs: UInt64
    ) -> Bool {
        // Both clocks count the same host time.
        let firstPacketAt = Double(firstPacketNs) / 1_000_000_000
        let receivedAt = CACurrentMediaTime()
        lock.lock()
        let activeCodec = codec
        fpsWindowFrames += 1

        var paramChanged = false
        var isIDR = false
        var hasVCL = false
        var totalPayloadBytes = 0
        var retainedMask: UInt64 = 0
        var retainedOverflow: [Int]?

        for idx in 0..<spans.count {
            let span = spans[idx]
            let len = Int(span.length)
            guard len > 0 else { continue }
            let naluPtr = buffer.advanced(by: Int(span.offset))
            let firstByte = naluPtr[0]

            var keepForSampleBuffer = false
            if activeCodec == .avc {
                let naluType = firstByte & 0x1F
                switch naluType {
                case 7:
                    if !Self.dataMatches(h264SPS, ptr: naluPtr, count: len) {
                        h264SPS = Data(bytes: naluPtr, count: len)
                        paramChanged = true
                    }
                case 8:
                    if !Self.dataMatches(h264PPS, ptr: naluPtr, count: len) {
                        h264PPS = Data(bytes: naluPtr, count: len)
                        paramChanged = true
                    }
                case 9:
                    break // AUD
                default:
                    if naluType == 5 { isIDR = true }
                    if (1...5).contains(naluType) { hasVCL = true }
                    keepForSampleBuffer = true
                }
            } else {
                let naluType = (firstByte >> 1) & 0x3F
                switch naluType {
                case 32:
                    if !Self.dataMatches(hevcVPS, ptr: naluPtr, count: len) {
                        hevcVPS = Data(bytes: naluPtr, count: len)
                        paramChanged = true
                    }
                case 33:
                    if !Self.dataMatches(hevcSPS, ptr: naluPtr, count: len) {
                        hevcSPS = Data(bytes: naluPtr, count: len)
                        paramChanged = true
                    }
                case 34:
                    if !Self.dataMatches(hevcPPS, ptr: naluPtr, count: len) {
                        hevcPPS = Data(bytes: naluPtr, count: len)
                        paramChanged = true
                    }
                case 35:
                    break // AUD
                default:
                    if (16...21).contains(naluType) { isIDR = true }
                    if naluType <= 31 { hasVCL = true }
                    keepForSampleBuffer = true
                }
            }

            if keepForSampleBuffer {
                totalPayloadBytes += 4 + len
                if idx < 64 {
                    retainedMask |= (UInt64(1) << idx)
                } else {
                    if retainedOverflow == nil { retainedOverflow = [] }
                    retainedOverflow?.append(idx)
                }
            }
        }

        if paramChanged || formatDescription == nil {
            if let desc = buildFormatDescriptionLocked(codec: activeCodec) {
                formatDescription = desc
                formatGeneration &+= 1
                let dims = CMVideoFormatDescriptionGetDimensions(desc)
                stats.width = Int(dims.width)
                stats.height = Int(dims.height)
                stats.bitDepth = Self.bitDepth(of: desc)
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - fpsWindowStart
        var statsSnapshot: VideoStreamStats?
        if elapsed >= 1.0 {
            stats.fps = Double(fpsWindowFrames) / elapsed
            stats.decodedFPS = Double(decodedWindowFrames) / elapsed
            decodedWindowFrames = 0
            stats.decodeTimeMs = emaDecodeMs
            stats.isHardwareAccelerated = vtSessionIsHardware
            fpsWindowFrames = 0
            fpsWindowStart = now
            statsSnapshot = stats
        } else if paramChanged {
            statsSnapshot = stats
        }

        let fmtDesc = formatDescription
        let fmtGen = formatGeneration
        lock.unlock()

        if let statsSnapshot {
            onStatsUpdated?(statsSnapshot)
        }

        guard let fmtDesc, hasVCL, totalPayloadBytes > 0 else {
            return true
        }

        os_unfair_lock_lock(inFlightLock)
        let pending = inFlightFrames
        let generation = resetGeneration
        if isIDR {
            awaitingKeyframe = false
            awaitingSince = 0
        } else if pending > 30 {
            // Hopelessly behind (decoder stalled): skipping a frame breaks the reference chain anyway,
            // so resynchronise cleanly on the next keyframe. Never drop frames for a small backlog:
            // that was turning every later P-frame into a decode error.
            awaitingKeyframe = true
        }
        if awaitingKeyframe {
            let now = CFAbsoluteTimeGetCurrent()
            if awaitingSince == 0 { awaitingSince = now }
            // The console often answers with an intra refresh instead of a true IDR: after a short
            // wait, try a frame now and then so the picture resumes instead of staying frozen.
            if now - awaitingSince >= 0.25, now - lastProbeTime >= 0.1 {
                lastProbeTime = now
            } else {
                skippedSlots += 1 + Int(max(0, framesLost))
                let shouldAsk = now - lastAwaitIDRRequest >= 0.3
                if shouldAsk { lastAwaitIDRRequest = now }
                os_unfair_lock_unlock(inFlightLock)
                if shouldAsk { onRequestIDR?() }
                return true
            }
        }
        inFlightFrames = pending + 1
        // Display slots this frame stands for: itself, frames lost before it, frames we skipped.
        let slots = 1 + Int(max(0, framesLost)) + skippedSlots
        skippedSlots = 0
        os_unfair_lock_unlock(inFlightLock)

        guard let sampleBuffer = createCompressedSampleBuffer(
            buffer: buffer,
            spans: spans,
            retainedMask: retainedMask,
            retainedOverflow: retainedOverflow,
            totalLength: totalPayloadBytes,
            formatDescription: fmtDesc
        ) else {
            decrementInFlight(generation: generation)
            return false
        }

        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.decodeAndPresent(
                sampleBuffer: sampleBuffer,
                formatDescription: fmtDesc,
                formatGeneration: fmtGen,
                codec: activeCodec,
                resetGeneration: generation,
                slots: slots,
                receivedAt: receivedAt,
                firstPacketAt: firstPacketAt
            )
        }
        return true
    }

    private func decodeAndPresent(
        sampleBuffer: CMSampleBuffer,
        formatDescription: CMVideoFormatDescription,
        formatGeneration: UInt64,
        codec: DSVideoCodec,
        resetGeneration: UInt64,
        slots: Int,
        receivedAt: CFTimeInterval,
        firstPacketAt: CFTimeInterval
    ) {
        defer { decrementInFlight(generation: resetGeneration) }

        os_unfair_lock_lock(inFlightLock)
        let currentGen = self.resetGeneration
        os_unfair_lock_unlock(inFlightLock)
        guard currentGen == resetGeneration else { return }

        guard let session = ensureVTSession(
            formatDescription: formatDescription,
            formatGeneration: formatGeneration,
            codec: codec
        ) else {
            requestIDRThrottled(minInterval: 0.5)
            return
        }

        var decodedPixelBuffer: CVImageBuffer?
        var decodeSucceeded = false
        let startTime = CFAbsoluteTimeGetCurrent()

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { status, infoFlags, imageBuffer, _, _ in
            if status == noErr, !infoFlags.contains(.frameDropped), let imageBuffer {
                decodedPixelBuffer = imageBuffer
                decodeSucceeded = true
            }
        }

        let decodeMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

        guard status == noErr, decodeSucceeded, let pixelBuffer = decodedPixelBuffer else {
            // The decoder itself is gone (sleep/wake, display or GPU change): drop it so the keyframe
            // requested below builds a new one, instead of failing every frame until a reconnect.
            if Self.sessionNeedsRecreation(status) {
                teardownVTSession()
            }
            // Reference chain broken: wait for a keyframe instead of feeding frames that will all fail.
            os_unfair_lock_lock(inFlightLock)
            let firstFailure = !awaitingKeyframe && currentGen == self.resetGeneration
            if firstFailure {
                awaitingKeyframe = true
                awaitingSince = CFAbsoluteTimeGetCurrent()
                lastAwaitIDRRequest = awaitingSince
            }
            os_unfair_lock_unlock(inFlightLock)
            if firstFailure { onRequestIDR?() }
            return
        }

        // A frame decoded cleanly: the reference chain is usable again.
        os_unfair_lock_lock(inFlightLock)
        if awaitingKeyframe && currentGen == self.resetGeneration {
            awaitingKeyframe = false
            awaitingSince = 0
        }
        os_unfair_lock_unlock(inFlightLock)

        let color = YCbCrDescription.of(pixelBuffer)
        lock.lock()
        emaDecodeMs = emaDecodeMs == 0 ? decodeMs : (emaDecodeMs * 0.85 + decodeMs * 0.15)
        decodedWindowFrames += 1
        if lastColorDescription != color {
            lastColorDescription = color
            stats.colorDescription = color.summary
        }
        let capture = pendingFrameCapture
        pendingFrameCapture = nil
        let tap = frameTap
        lock.unlock()
        // After the picture has left for the screen: recording never comes before showing.
        defer { tap?(pixelBuffer, receivedAt, slots, codec == .hevcHDR10) }
        if let capture {
            let isHDR = codec == .hevcHDR10
            DispatchQueue.global(qos: .userInitiated).async { capture(pixelBuffer, isHDR) }
        }

        if codec != .hevcHDR10, let presenter = metalPresenter {
            presenter.submit(pixelBuffer, slots: slots, receivedAt: receivedAt, firstPacketAt: firstPacketAt)
            return
        }

        // Reuse the output format description: creating one per frame is wasted work at 60 fps.
        let outFormat: CMVideoFormatDescription
        if let cached = cachedOutputFormat,
           CMVideoFormatDescriptionMatchesImageBuffer(cached, imageBuffer: pixelBuffer) {
            outFormat = cached
        } else {
            var created: CMVideoFormatDescription?
            let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            guard fmtStatus == noErr, let created else { return }
            cachedOutputFormat = created
            outFormat = created
        }

        // Showing frames as they arrive puts all the network jitter on screen: space them evenly instead.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        lock.lock()
        let showAt = timeline.presentationTime(arrival: now.seconds, slots: slots)
        lock.unlock()
        let pts = CMTime(seconds: showAt, preferredTimescale: 1_000_000_000)
        let layer = displayLayer
        let isTimed = layer?.controlTimebase != nil
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var outSampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: outFormat,
            sampleTiming: &timing,
            sampleBufferOut: &outSampleBuffer
        )
        guard sbStatus == noErr, let outSampleBuffer else { return }

        if !isTimed, let attachments = CMSampleBufferGetSampleAttachmentsArray(outSampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
        }

        if let layer {
            enqueueSampleBuffer(outSampleBuffer, on: layer)
            if isTimed {
                // macOS does not tell when each frame reached the screen: up to the planned time only.
                layerProbe.record(FrameTimes(firstPacket: firstPacketAt, complete: receivedAt, decoded: now.seconds,
                                             ready: now.seconds, picked: showAt, shown: showAt))
            }
        }
    }

    private func ensureVTSession(
        formatDescription: CMVideoFormatDescription,
        formatGeneration: UInt64,
        codec: DSVideoCodec
    ) -> VTDecompressionSession? {
        if let existing = vtSession,
           vtSessionFormatGeneration == formatGeneration,
           vtSessionCodec == codec {
            return existing
        }

        teardownVTSession()

        // 10-bit output whenever the stream is coded in 10 bits (HDR10, or an SDR Main10 stream):
        // asking for 8 bits would make VideoToolbox truncate it (banding in gradients).
        let pixelFormat: OSType = (codec == .hevcHDR10 || Self.bitDepth(of: formatDescription) > 8)
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let destAttributes: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as Any,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: pixelFormat)
        ]

        let strictSpec: [String: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: kCFBooleanTrue as Any
        ]
        var sessionOut: VTDecompressionSession?
        var hardware = true
        var status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: strictSpec as CFDictionary,
            imageBufferAttributes: destAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )

        if status != noErr || sessionOut == nil {
            hardware = false
            let fallbackSpec: [String: Any] = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: kCFBooleanTrue as Any
            ]
            status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: formatDescription,
                decoderSpecification: fallbackSpec as CFDictionary,
                imageBufferAttributes: destAttributes as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &sessionOut
            )
        }

        guard status == noErr, let created = sessionOut else {
            return nil
        }

        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        vtSession = created
        vtSessionFormatGeneration = formatGeneration
        vtSessionCodec = codec

        lock.lock()
        vtSessionIsHardware = hardware
        stats.isHardwareAccelerated = hardware
        stats.codecName = Self.shortCodecLabel(codec)
        lock.unlock()

        return created
    }

    /// Decode errors after which the VideoToolbox session cannot be used again.
    static func sessionNeedsRecreation(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
            || status == kVTVideoDecoderNotAvailableNowErr
    }

    private func teardownVTSession() {
        guard let existing = vtSession else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(existing)
        VTDecompressionSessionInvalidate(existing)
        vtSession = nil
        vtSessionFormatGeneration = 0
        vtSessionCodec = nil
        cachedOutputFormat = nil
    }

    private func decrementInFlight(generation: UInt64) {
        os_unfair_lock_lock(inFlightLock)
        if resetGeneration == generation && inFlightFrames > 0 {
            inFlightFrames -= 1
        }
        os_unfair_lock_unlock(inFlightLock)
    }

    private func requestIDRThrottled(minInterval: CFTimeInterval) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldRequest = (now - lastIDRRequestTime) >= minInterval
        if shouldRequest {
            lastIDRRequestTime = now
        }
        lock.unlock()
        if shouldRequest {
            onRequestIDR?()
        }
    }

    private func resetFormatLocked() {
        formatDescription = nil
        formatGeneration &+= 1
        h264SPS = nil
        h264PPS = nil
        hevcVPS = nil
        hevcSPS = nil
        hevcPPS = nil
    }

    private func buildFormatDescriptionLocked(codec: DSVideoCodec) -> CMVideoFormatDescription? {
        if codec == .avc {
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
            let extensions: CFDictionary? = (codec == .hevcHDR10) ? ([
                kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
                kCMFormatDescriptionExtension_YCbCrMatrix as String: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
                kCMFormatDescriptionExtension_FullRangeVideo as String: kCFBooleanFalse as Any
            ] as CFDictionary) : nil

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
                                    extensions: extensions,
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

    private func createCompressedSampleBuffer(
        buffer: UnsafePointer<UInt8>,
        spans: UnsafeBufferPointer<DSNALUnitSpan>,
        retainedMask: UInt64,
        retainedOverflow: [Int]?,
        totalLength: Int,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        var rawPtr: UnsafeMutablePointer<CChar>?
        var lengthAtOffset: Int = 0
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: nil,
            dataPointerOut: &rawPtr
        )
        guard ptrStatus == kCMBlockBufferNoErr, let rawPtr, lengthAtOffset >= totalLength else {
            return nil
        }

        let dstBase = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        var writeOffset = 0

        @inline(__always)
        func writeNALU(at idx: Int) {
            let span = spans[idx]
            let len = Int(span.length)
            var lenBE = UInt32(len).bigEndian
            withUnsafeBytes(of: &lenBE) { lenBytes in
                dstBase.advanced(by: writeOffset).update(from: lenBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 4)
            }
            writeOffset += 4
            dstBase.advanced(by: writeOffset).update(from: buffer.advanced(by: Int(span.offset)), count: len)
            writeOffset += len
        }

        let lowerCount = min(spans.count, 64)
        for idx in 0..<lowerCount {
            if (retainedMask & (UInt64(1) << idx)) != 0 {
                writeNALU(at: idx)
            }
        }
        if let retainedOverflow {
            for idx in retainedOverflow {
                writeNALU(at: idx)
            }
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLength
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
        return sampleBuffer
    }

    private func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer, on layer: AVSampleBufferDisplayLayer) {
        if #available(macOS 14.0, *) {
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed {
                renderer.flush()
                requestIDRThrottled(minInterval: 0.5)
            }
            renderer.enqueue(sampleBuffer)
        } else {
            if layer.status == .failed {
                layer.flush()
                requestIDRThrottled(minInterval: 0.5)
            }
            layer.enqueue(sampleBuffer)
        }
    }

    private static func dataMatches(_ existing: Data?, ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard let existing, existing.count == count else { return false }
        return existing.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return false }
            return memcmp(base, ptr, count) == 0
        }
    }

    /// Bit depth announced by the parameter sets (8 when the format description does not say).
    private static func bitDepth(of desc: CMVideoFormatDescription) -> Int {
        if let n = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber {
            return n.intValue
        }
        return 8
    }

    private static func shortCodecLabel(_ codec: DSVideoCodec) -> String {
        codec.shortBadge
    }
}

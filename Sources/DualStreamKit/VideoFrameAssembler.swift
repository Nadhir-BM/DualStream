import Foundation
import os
import DualStreamCrypto

// MARK: - Video Stream Profile Descriptor

public struct DSVideoStreamProfile: Sendable {
    public var width: UInt32
    public var height: UInt32
    public var parameterSetHeader: Data

    public init(width: UInt32, height: UInt32, parameterSetHeader: Data) {
        self.width = width
        self.height = height
        self.parameterSetHeader = parameterSetHeader
    }
}

// MARK: - Assembled Frame Metadata

public struct DSAssembledVideoFrame {
    public var frameIndex: UInt16
    public var isKeyframe: Bool
    public var recoveredViaFEC: Bool
    public var missingFramesBefore: Int
}

// MARK: - 4-Slot Concurrent Frame Ring + Zero-Wait NEON FEC Assembler

public final class DSVideoFrameAssembler: @unchecked Sendable {
    private final class FrameSlot {
        var active: Bool = false
        var flushed: Bool = false
        var frameIndex: UInt16 = 0
        var firstSeenNs: UInt64 = 0

        @inline(__always) var isReady: Bool { sourceReceived + fecReceived >= sourceExpected }

        var sourceExpected: Int = 0
        var fecExpected: Int = 0
        var sourceReceived: Int = 0
        var fecReceived: Int = 0

        var unitSize: Int = 0
        var unitStride: Int = 0

        var unitDataSizes: [Int] = []
        var slab: [UInt8] = []
        var contiguousOutput: [UInt8] = []

        func prepare(
            frameIndex: UInt16,
            nowNs: UInt64,
            sourceCount: Int,
            fecCount: Int,
            derivedUnitSize: Int
        ) {
            self.active = true
            self.flushed = false
            self.frameIndex = frameIndex
            self.firstSeenNs = nowNs
            self.sourceExpected = sourceCount
            self.fecExpected = max(fecCount, 1)
            self.sourceReceived = 0
            self.fecReceived = 0
            self.unitSize = derivedUnitSize
            self.unitStride = (derivedUnitSize + 15) & ~15

            let totalSlots = self.sourceExpected + self.fecExpected
            if unitDataSizes.count < totalSlots {
                unitDataSizes = [Int](repeating: 0, count: totalSlots)
            } else {
                for i in 0..<totalSlots { unitDataSizes[i] = 0 }
            }

            let requiredSlabBytes = totalSlots * self.unitStride + 64
            if slab.count < requiredSlabBytes {
                slab = [UInt8](repeating: 0, count: requiredSlabBytes)
            } else {
                slab.withUnsafeMutableBytes { ptr in
                    if let base = ptr.baseAddress {
                        memset(base, 0, requiredSlabBytes)
                    }
                }
            }
        }
    }

    private static let ringCapacity = 4
    private static let maxUnitsPerFrame = 512
    /// Grace granted to an incomplete older frame once a NEWER frame is already complete.
    /// Absorbs Wi-Fi packet reordering instead of declaring a loss (which costs a corrupt report + artifacts).
    private static let stragglerGraceNs: UInt64 = 4_000_000
    /// Minimum spacing between two IDR requests. IDRs are large and re-sending them too often
    /// causes bitrate spikes that create *more* packet loss.
    private static let idrRequestSpacingNs: UInt64 = 500_000_000

    public let codec: DSVideoCodec
    public let requestIDROnFECFailure: Bool
    public let logger: DSTelemetryLogger?

    private var slots: [FrameSlot]
    private var profiles: [DSVideoStreamProfile] = []
    private var activeProfileIndex: Int = -1

    private var hasCompletedAnyFrame = false
    private var lastCompletedFrameIndex: UInt16 = 0
    private var lastRetiredFrameIndex: Int = -1
    private var pendingLostFramesCount: Int = 0
    /// Time at which a newer complete frame started waiting behind an incomplete older one (0 = none).
    private var stragglerWaitStartNs: UInt64 = 0
    private var presentFlagsScratch = [UInt8](repeating: 0, count: 512)

    private let stateLock = DSUnfairLock()
    private var waitingForIDR: Bool = false
    private var lastIDRRequestNs: UInt64 = 0
    private var totalFramesRecoveredByFEC: UInt64 = 0
    private var totalFramesLost: UInt64 = 0

    // Callbacks invoked on the real-time receive thread (zero dispatch hop)
    public var onParameterSetHeader: ((Data, UInt32, UInt32) -> Void)?
    public var onVideoFrame: ((UnsafeBufferPointer<UInt8>, DSAssembledVideoFrame) -> Bool)?
    public var onCorruptFrameRange: ((UInt16, UInt16) -> Void)?
    public var onRequestIDR: (() -> Void)?

    public init(
        codec: DSVideoCodec,
        requestIDROnFECFailure: Bool = true,
        logger: DSTelemetryLogger? = nil
    ) {
        self.codec = codec
        self.requestIDROnFECFailure = requestIDROnFECFailure
        self.logger = logger
        self.slots = (0..<Self.ringCapacity).map { _ in FrameSlot() }
    }

    public func configureProfiles(_ newProfiles: [DSVideoStreamProfile]) {
        stateLock.lock()
        self.profiles = newProfiles
        self.activeProfileIndex = -1
        stateLock.unlock()
    }

    public func telemetrySnapshot() -> (fecRecovered: UInt64, framesLost: UInt64, waitingForIDR: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (totalFramesRecoveredByFEC, totalFramesLost, waitingForIDR)
    }

    public func triggerManualIDRRequest() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.lock()
        waitingForIDR = true
        lastIDRRequestNs = nowNs
        stateLock.unlock()
        onRequestIDR?()
    }

    /// Periodic tick hook from `DSTakionTransport` to flush aged-out incomplete slots.
    public func pollTimeouts() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        expireStaleIncompleteSlots(nowNs: nowNs)
    }

    /// Ingests a decrypted `DSTakionMediaUnit` with zero heap allocations and immediate Cauchy Reed-Solomon FEC.
    public func ingestMediaUnit(_ unit: DSTakionMediaUnit) {
        guard unit.isVideo, unit.payloadCount > 0 else { return }
        guard unit.unitsInFrameTotal >= unit.unitsInFrameFEC else { return }

        let sourceCount = Int(unit.unitsInFrameTotal - unit.unitsInFrameFEC)
        let fecCount = Int(unit.unitsInFrameFEC)
        guard sourceCount > 0, sourceCount + max(fecCount, 1) <= Self.maxUnitsPerFrame else { return }
        guard Int(unit.unitIndex) < Int(unit.unitsInFrameTotal) else { return }

        // Ignore packets belonging to frames already retired or completed
        if lastRetiredFrameIndex >= 0 {
            let retiredSeq = UInt16(truncatingIfNeeded: lastRetiredFrameIndex)
            if DSSeq16.lessOrEqual(unit.frameIndex, retiredSeq) {
                return
            }
        }

        // Check adaptive profile header switch
        let profileIdx = Int(unit.adaptiveStreamIndex)
        if profileIdx != activeProfileIndex {
            var switchedProfile: DSVideoStreamProfile?
            stateLock.lock()
            if profileIdx < profiles.count {
                activeProfileIndex = profileIdx
                switchedProfile = profiles[profileIdx]
            }
            stateLock.unlock()

            if let prof = switchedProfile {
                onParameterSetHeader?(prof.parameterSetHeader, prof.width, prof.height)
            }
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds

        // Locate existing slot for `unit.frameIndex` or claim an available / oldest slot
        guard let slot = acquireSlot(for: unit, sourceCount: sourceCount, fecCount: fecCount, nowNs: nowNs) else {
            return
        }

        if slot.flushed {
            return // Frame was already completed via Zero-Wait Early FEC; ignore trailing redundant parity shards!
        }

        let uIdx = Int(unit.unitIndex)
        guard uIdx < slot.sourceExpected + slot.fecExpected else { return }
        guard unit.payloadCount <= slot.unitSize else { return }
        guard slot.unitDataSizes[uIdx] == 0 else { return } // Duplicate UDP packet

        slot.unitDataSizes[uIdx] = unit.payloadCount
        let dstOffset = uIdx * slot.unitStride
        slot.slab.withUnsafeMutableBufferPointer { slabPtr in
            if let base = slabPtr.baseAddress {
                memcpy(base + dstOffset, unit.payloadPtr, unit.payloadCount)
            }
        }

        if uIdx < slot.sourceExpected {
            slot.sourceReceived += 1
        } else {
            slot.fecReceived += 1
        }

        // ZERO-WAIT EARLY FEC FLUSH:
        // As soon as total received shards (source + parity) >= sourceExpected, we have 100% mathematical certainty
        // to assemble the frame right now without waiting for missing UDP packets!
        if slot.isReady {
            flushReadyFramesInOrder(nowNs: nowNs)
        } else {
            expireStaleIncompleteSlots(nowNs: nowNs)
        }
    }

    // MARK: - Ring Slot Management

    private func acquireSlot(
        for unit: DSTakionMediaUnit,
        sourceCount: Int,
        fecCount: Int,
        nowNs: UInt64
    ) -> FrameSlot? {
        for slot in slots where slot.active && slot.frameIndex == unit.frameIndex {
            return slot
        }

        // Compute derived unit size: source units store 16-bit BE padding in their first 2 bytes
        var derivedUnitSize = unit.payloadCount
        if Int(unit.unitIndex) < sourceCount {
            guard unit.payloadCount >= 2 else { return nil }
            let padding = Int((UInt16(unit.payloadPtr[0]) << 8) | UInt16(unit.payloadPtr[1]))
            derivedUnitSize += padding
        }
        guard derivedUnitSize > 0 else { return nil }

        // Prefer an inactive or already-flushed slot
        var freeSlotFound: FrameSlot?
        for s in slots where !s.active { freeSlotFound = s; break }
        if let freeSlot = freeSlotFound {
            freeSlot.prepare(
                frameIndex: unit.frameIndex,
                nowNs: nowNs,
                sourceCount: sourceCount,
                fecCount: fecCount,
                derivedUnitSize: derivedUnitSize
            )
            return freeSlot
        }

        if let flushedSlot = slots.min(by: { a, b in
            if a.flushed != b.flushed { return a.flushed }
            return DSSeq16.lessThan(a.frameIndex, b.frameIndex)
        }), flushedSlot.flushed {
            flushedSlot.prepare(
                frameIndex: unit.frameIndex,
                nowNs: nowNs,
                sourceCount: sourceCount,
                fecCount: fecCount,
                derivedUnitSize: derivedUnitSize
            )
            return flushedSlot
        }

        // All 4 slots are active and incomplete: evict the oldest frame in sequence order
        guard let oldestSlot = slots.min(by: { DSSeq16.lessThan($0.frameIndex, $1.frameIndex) }) else {
            return nil
        }

        if DSSeq16.lessThan(unit.frameIndex, oldestSlot.frameIndex) {
            return nil
        }

        retireIncompleteSlot(oldestSlot, nowNs: nowNs)
        oldestSlot.prepare(
            frameIndex: unit.frameIndex,
            nowNs: nowNs,
            sourceCount: sourceCount,
            fecCount: fecCount,
            derivedUnitSize: derivedUnitSize
        )
        return oldestSlot
    }

    /// Earliest (in sequence order) active, not-yet-flushed slot, plus whether any newer slot is already complete.
    /// Allocation-free: runs on every packet and every transport tick.
    @inline(__always)
    private func earliestPendingSlot() -> (slot: FrameSlot?, newerReady: Bool) {
        var earliest: FrameSlot?
        for s in slots where s.active && !s.flushed {
            if let e = earliest {
                if DSSeq16.lessThan(s.frameIndex, e.frameIndex) { earliest = s }
            } else {
                earliest = s
            }
        }
        guard let e = earliest else { return (nil, false) }
        var newerReady = false
        for s in slots where s.active && !s.flushed && s !== e && s.isReady
            && DSSeq16.greaterThan(s.frameIndex, e.frameIndex) {
            newerReady = true
            break
        }
        return (e, newerReady)
    }

    private func flushReadyFramesInOrder(nowNs: UInt64) {
        while true {
            let (earliestOpt, newerReady) = earliestPendingSlot()
            guard let earliest = earliestOpt else {
                stragglerWaitStartNs = 0
                break
            }

            if earliest.isReady {
                stragglerWaitStartNs = 0
                completeAndDeliverSlot(earliest, nowNs: nowNs)
                continue
            }

            guard newerReady else {
                stragglerWaitStartNs = 0
                break
            }

            // A newer frame is complete but an older one is still missing packets: give the
            // straggler a short grace (Wi-Fi reordering) measured from the moment we started blocking.
            if stragglerWaitStartNs == 0 {
                stragglerWaitStartNs = nowNs
            }
            if nowNs &- stragglerWaitStartNs >= Self.stragglerGraceNs {
                stragglerWaitStartNs = 0
                retireIncompleteSlot(earliest, nowNs: nowNs)
                continue
            }
            break
        }
    }

    private func expireStaleIncompleteSlots(nowNs: UInt64) {
        var hasReady = false
        for s in slots where s.active && !s.flushed && s.isReady { hasReady = true; break }
        if hasReady {
            flushReadyFramesInOrder(nowNs: nowNs)
        }
    }

    private func completeAndDeliverSlot(_ slot: FrameSlot, nowNs: UInt64) {
        slot.flushed = true
        var usedFEC = false

        // Detect skipped frame indices before this frame
        if hasCompletedAnyFrame {
            let expectedNext = lastCompletedFrameIndex &+ 1
            if DSSeq16.greaterThan(slot.frameIndex, expectedNext) {
                let endMissing = slot.frameIndex &- 1
                let skipped = Int(slot.frameIndex &- expectedNext)
                pendingLostFramesCount += skipped
                stateLock.lock()
                totalFramesLost &+= UInt64(skipped)
                stateLock.unlock()
                onCorruptFrameRange?(expectedNext, endMissing)
            }
        }

        // Reconstruct missing source shards via ARM64 NEON Cauchy Reed-Solomon if needed
        if slot.sourceReceived < slot.sourceExpected {
            let totalShards = slot.sourceExpected + slot.fecExpected
            for i in 0..<totalShards {
                presentFlagsScratch[i] = slot.unitDataSizes[i] > 0 ? 1 : 0
            }

            let rc: Int32 = slot.slab.withUnsafeMutableBufferPointer { slabBuf in
                presentFlagsScratch.withUnsafeBufferPointer { presBuf in
                    guard let slabBase = slabBuf.baseAddress,
                          let presBase = presBuf.baseAddress else { return -1 }
                    return ds_reed_solomon_reconstruct(
                        slabBase,
                        slot.unitSize,
                        slot.unitStride,
                        UInt32(slot.sourceExpected),
                        UInt32(slot.fecExpected),
                        presBase
                    )
                }
            }

            guard rc == 0 else {
                retireFailedFECSlot(slot, nowNs: nowNs)
                return
            }

            // Restore exact payload length of each reconstructed source shard from its 2-byte BE padding prefix
            var validLengths = true
            slot.slab.withUnsafeBufferPointer { slabBuf in
                guard let slabBase = slabBuf.baseAddress else { validLengths = false; return }
                for i in 0..<slot.sourceExpected where slot.unitDataSizes[i] == 0 {
                    let p = slabBase + i * slot.unitStride
                    let pad = Int((UInt16(p[0]) << 8) | UInt16(p[1]))
                    if pad >= slot.unitSize || (slot.unitSize - pad) < 2 {
                        validLengths = false
                        break
                    }
                    slot.unitDataSizes[i] = slot.unitSize - pad
                }
            }

            guard validLengths else {
                retireFailedFECSlot(slot, nowNs: nowNs)
                return
            }

            usedFEC = true
            stateLock.lock()
            totalFramesRecoveredByFEC &+= 1
            stateLock.unlock()
        }

        // Assemble contiguous Annex-B bitstream from source shards (skipping 2-byte padding header per shard)
        var totalPayloadBytes = 0
        for i in 0..<slot.sourceExpected {
            let sz = slot.unitDataSizes[i]
            if sz > 2 {
                totalPayloadBytes += (sz - 2)
            }
        }
        guard totalPayloadBytes > 0 else {
            lastRetiredFrameIndex = Int(slot.frameIndex)
            markFrameAccountedFor(slot.frameIndex)
            return
        }

        if slot.contiguousOutput.count < totalPayloadBytes + 32 {
            slot.contiguousOutput = [UInt8](repeating: 0, count: totalPayloadBytes + 32)
        }

        var writeCursor = 0
        slot.slab.withUnsafeBufferPointer { slabBuf in
            slot.contiguousOutput.withUnsafeMutableBufferPointer { outBuf in
                guard let srcBase = slabBuf.baseAddress,
                      let dstBase = outBuf.baseAddress else { return }
                for i in 0..<slot.sourceExpected {
                    let sz = slot.unitDataSizes[i]
                    guard sz > 2 else { continue }
                    let chunkLen = sz - 2
                    memcpy(dstBase + writeCursor, srcBase + i * slot.unitStride + 2, chunkLen)
                    writeCursor += chunkLen
                }
            }
        }

        let isKeyframe = slot.contiguousOutput.withUnsafeBufferPointer { buf in
            inspectIsKeyframe(ptr: buf.baseAddress!, count: writeCursor)
        }

        // NOTE: frames are never withheld while waiting for an IDR. Freezing the picture until a
        // keyframe round-trip completes was the main source of visible stutter. The console reacts to
        // our corrupt-frame report with an intra refresh; meanwhile we keep decoding (brief artifacts
        // instead of a frozen image), exactly like chiaki-ng.
        if isKeyframe {
            stateLock.lock()
            waitingForIDR = false
            stateLock.unlock()
        }

        let meta = DSAssembledVideoFrame(
            frameIndex: slot.frameIndex,
            isKeyframe: isKeyframe,
            recoveredViaFEC: usedFEC,
            missingFramesBefore: pendingLostFramesCount
        )

        let decodedOK = slot.contiguousOutput.withUnsafeBufferPointer { outBuf in
            let slice = UnsafeBufferPointer(start: outBuf.baseAddress, count: writeCursor)
            return onVideoFrame?(slice, meta) ?? true
        }

        lastRetiredFrameIndex = Int(slot.frameIndex)
        markFrameAccountedFor(slot.frameIndex)
        if decodedOK {
            pendingLostFramesCount = 0
        } else {
            // Decoder rejected the frame: report it once and ask for a refresh.
            onCorruptFrameRange?(slot.frameIndex, slot.frameIndex)
            if requestIDROnFECFailure {
                requestImmediateIDR(nowNs: nowNs)
            }
        }
    }

    /// Advances the "last accounted" frame so the same gap is never reported or counted twice.
    @inline(__always)
    private func markFrameAccountedFor(_ frameIndex: UInt16) {
        if !hasCompletedAnyFrame || DSSeq16.greaterThan(frameIndex, lastCompletedFrameIndex) {
            hasCompletedAnyFrame = true
            lastCompletedFrameIndex = frameIndex
        }
    }

    private func retireIncompleteSlot(_ slot: FrameSlot, nowNs: UInt64) {
        if slot.flushed || !slot.active {
            slot.active = false
            return
        }
        slot.flushed = true
        slot.active = false
        retireFailedFECSlot(slot, nowNs: nowNs)
    }

    private func retireFailedFECSlot(_ slot: FrameSlot, nowNs: UInt64) {
        let startCorrupt = hasCompletedAnyFrame ? (lastCompletedFrameIndex &+ 1) : slot.frameIndex
        var lostCount = 1
        if DSSeq16.lessOrEqual(startCorrupt, slot.frameIndex) {
            lostCount = Int(slot.frameIndex &- startCorrupt) + 1
        }
        // One report for the whole gap; the console answers with an intra refresh.
        onCorruptFrameRange?(startCorrupt, slot.frameIndex)

        pendingLostFramesCount += lostCount
        stateLock.lock()
        totalFramesLost &+= UInt64(lostCount)
        waitingForIDR = true // telemetry only: "recovering", frames keep flowing
        stateLock.unlock()

        lastRetiredFrameIndex = Int(slot.frameIndex)
        markFrameAccountedFor(slot.frameIndex)
    }

    private func requestImmediateIDR(nowNs: UInt64) {
        var shouldSend = false
        stateLock.lock()
        if lastIDRRequestNs == 0 || nowNs &- lastIDRRequestNs >= Self.idrRequestSpacingNs {
            waitingForIDR = true
            lastIDRRequestNs = nowNs
            shouldSend = true
        }
        stateLock.unlock()

        if shouldSend {
            onRequestIDR?()
        }
    }

    // MARK: - Fast Hardware Annex-B Keyframe & Intra-Slice Inspector

    private func inspectIsKeyframe(ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard count >= 5 else { return false }
        var spans = (
            DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(),
            DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(),
            DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(),
            DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan(), DSNALUnitSpan()
        )

        // The C scanner writes up to 16 spans: give it the whole tuple's storage, not a pointer to `.0`.
        return withUnsafeMutableBytes(of: &spans) { raw in
            let spansBase = raw.baseAddress!.assumingMemoryBound(to: DSNALUnitSpan.self)
            // The scanner returns the TOTAL number of NAL units but fills at most 16 spans: a PS4
            // H.264 frame often has more slices than that, so only the filled spans may be read.
            let found = min(ds_scan_annexb_units(ptr, count, spansBase, 16), 16)
            guard found > 0 else { return false }

            for i in 0..<found {
                let span = spansBase[i]
                guard span.length > 0, Int(span.offset) + Int(span.length) <= count else { continue }
                let nalPtr = ptr + Int(span.offset)
                let nalHeader = nalPtr[0]

                if codec.isHEVC {
                    let hevcType = (nalHeader >> 1) & 0x3F
                    // IRAP NAL units (BLA_W_LP=16 .. CRA_NUT=21) or VPS/SPS (32/33)
                    if (16...21).contains(hevcType) {
                        return true
                    }
                } else {
                    let avcType = nalHeader & 0x1F
                    if avcType == 5 { // Coded slice of an IDR picture
                        return true
                    }
                    if avcType == 1 && span.length >= 4 {
                        // Check Exp-Golomb slice_type on non-IDR slice: I-slice has slice_type 2 or 7
                        if Self.isAVCSliceIntra(nalPayload: nalPtr + 1, count: Int(span.length) - 1) {
                            return true
                        }
                    }
                }
            }
            return false
        }
    }

    @inline(__always)
    private static func isAVCSliceIntra(nalPayload: UnsafePointer<UInt8>, count: Int) -> Bool {
        var bitPos = 0
        let maxBits = min(count * 8, 64)

        func readBit() -> UInt32? {
            guard bitPos < maxBits else { return nil }
            let byte = nalPayload[bitPos >> 3]
            let shift = 7 - (bitPos & 7)
            bitPos += 1
            return UInt32((byte >> shift) & 1)
        }

        func readUE() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let b = readBit() else { return nil }
                if b == 1 { break }
                leadingZeros += 1
                if leadingZeros > 16 { return nil }
            }
            if leadingZeros == 0 { return 0 }
            var suffix: UInt32 = 0
            for _ in 0..<leadingZeros {
                guard let b = readBit() else { return nil }
                suffix = (suffix << 1) | b
            }
            return ((1 << leadingZeros) - 1) + suffix
        }

        _ = readUE() // first_mb_in_slice
        guard let sliceType = readUE() else { return false }
        return (sliceType % 5) == 2
    }
}

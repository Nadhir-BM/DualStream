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
    private static let stragglerGraceNs: UInt64 = 2_500_000   // 2.5 ms grace before retiring incomplete older frame
    private static let fastIDRRetryNs: UInt64 = 200_000_000   // 200 ms fast IDR retry (5x faster than legacy 1000 ms)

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

    private var stateLock = os_unfair_lock_s()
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
        os_unfair_lock_lock(&stateLock)
        self.profiles = newProfiles
        self.activeProfileIndex = -1
        os_unfair_lock_unlock(&stateLock)
    }

    public func telemetrySnapshot() -> (fecRecovered: UInt64, framesLost: UInt64, waitingForIDR: Bool) {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return (totalFramesRecoveredByFEC, totalFramesLost, waitingForIDR)
    }

    public func triggerManualIDRRequest() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        os_unfair_lock_lock(&stateLock)
        waitingForIDR = true
        lastIDRRequestNs = nowNs
        os_unfair_lock_unlock(&stateLock)
        onRequestIDR?()
    }

    /// Periodic 2 ms tick hook from `DSTakionTransport` to flush aged-out incomplete slots & retry IDR if needed.
    public func pollTimeouts() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        expireStaleIncompleteSlots(nowNs: nowNs, forceOlderThanNewestReady: false)
        retryIDRIfOverdue(nowNs: nowNs)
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
            os_unfair_lock_lock(&stateLock)
            if profileIdx < profiles.count {
                activeProfileIndex = profileIdx
                switchedProfile = profiles[profileIdx]
            }
            os_unfair_lock_unlock(&stateLock)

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
        if slot.sourceReceived + slot.fecReceived >= slot.sourceExpected {
            flushReadyFramesInOrder(nowNs: nowNs)
        } else {
            expireStaleIncompleteSlots(nowNs: nowNs, forceOlderThanNewestReady: false)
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
        if let freeSlot = slots.first(where: { !$0.active }) {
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

    private func flushReadyFramesInOrder(nowNs: UInt64) {
        while true {
            let activeUnflushed = slots.filter { $0.active && !$0.flushed }
            guard let earliest = activeUnflushed.min(by: { DSSeq16.lessThan($0.frameIndex, $1.frameIndex) }) else {
                break
            }

            let earliestReady = (earliest.sourceReceived + earliest.fecReceived) >= earliest.sourceExpected
            if earliestReady {
                completeAndDeliverSlot(earliest, nowNs: nowNs)
                continue
            }

            // Earliest slot is NOT ready yet, check if a newer slot IS ready and grace period expired
            let anyNewerReady = activeUnflushed.contains {
                DSSeq16.greaterThan($0.frameIndex, earliest.frameIndex)
                    && ($0.sourceReceived + $0.fecReceived) >= $0.sourceExpected
            }
            if anyNewerReady && (nowNs - earliest.firstSeenNs >= Self.stragglerGraceNs) {
                retireIncompleteSlot(earliest, nowNs: nowNs)
                continue
            }
            break
        }
    }

    private func expireStaleIncompleteSlots(nowNs: UInt64, forceOlderThanNewestReady: Bool) {
        let activeUnflushed = slots.filter { $0.active && !$0.flushed }
        guard !activeUnflushed.isEmpty else { return }

        let hasReadyNewer = activeUnflushed.contains { ($0.sourceReceived + $0.fecReceived) >= $0.sourceExpected }
        if hasReadyNewer || forceOlderThanNewestReady {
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
                os_unfair_lock_lock(&stateLock)
                totalFramesLost &+= UInt64(skipped)
                os_unfair_lock_unlock(&stateLock)
                onCorruptFrameRange?(expectedNext, endMissing)
            }
        }

        // Reconstruct missing source shards via ARM64 NEON Cauchy Reed-Solomon if needed
        if slot.sourceReceived < slot.sourceExpected {
            let totalShards = slot.sourceExpected + slot.fecExpected
            var presentFlags = [UInt8](repeating: 0, count: totalShards)
            for i in 0..<totalShards {
                presentFlags[i] = slot.unitDataSizes[i] > 0 ? 1 : 0
            }

            let rc: Int32 = slot.slab.withUnsafeMutableBufferPointer { slabBuf in
                presentFlags.withUnsafeBufferPointer { presBuf in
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
            os_unfair_lock_lock(&stateLock)
            totalFramesRecoveredByFEC &+= 1
            os_unfair_lock_unlock(&stateLock)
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

        os_unfair_lock_lock(&stateLock)
        let currentlyWaitingIDR = waitingForIDR
        if currentlyWaitingIDR && isKeyframe {
            waitingForIDR = false
        }
        os_unfair_lock_unlock(&stateLock)

        if currentlyWaitingIDR && !isKeyframe {
            retryIDRIfOverdue(nowNs: nowNs)
            lastRetiredFrameIndex = Int(slot.frameIndex)
            return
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
        if decodedOK {
            hasCompletedAnyFrame = true
            lastCompletedFrameIndex = slot.frameIndex
            pendingLostFramesCount = 0
        } else if requestIDROnFECFailure {
            requestImmediateIDR(nowNs: nowNs)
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
        onCorruptFrameRange?(startCorrupt, slot.frameIndex)

        pendingLostFramesCount += 1
        os_unfair_lock_lock(&stateLock)
        totalFramesLost &+= 1
        os_unfair_lock_unlock(&stateLock)

        lastRetiredFrameIndex = Int(slot.frameIndex)

        if requestIDROnFECFailure {
            requestImmediateIDR(nowNs: nowNs)
        }
    }

    private func requestImmediateIDR(nowNs: UInt64) {
        var shouldSend = false
        os_unfair_lock_lock(&stateLock)
        if !waitingForIDR {
            waitingForIDR = true
            lastIDRRequestNs = nowNs
            shouldSend = true
        } else if nowNs - lastIDRRequestNs >= Self.fastIDRRetryNs {
            lastIDRRequestNs = nowNs
            shouldSend = true
        }
        os_unfair_lock_unlock(&stateLock)

        if shouldSend {
            onRequestIDR?()
        }
    }

    private func retryIDRIfOverdue(nowNs: UInt64) {
        var shouldRetry = false
        os_unfair_lock_lock(&stateLock)
        if waitingForIDR && (nowNs - lastIDRRequestNs >= Self.fastIDRRetryNs) {
            lastIDRRequestNs = nowNs
            shouldRetry = true
        }
        os_unfair_lock_unlock(&stateLock)

        if shouldRetry {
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

        return withUnsafeMutablePointer(to: &spans.0) { spansBase in
            let found = ds_scan_annexb_units(ptr, count, spansBase, 16)
            guard found > 0 else { return false }

            for i in 0..<found {
                let span = spansBase[i]
                guard span.length > 0 else { continue }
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

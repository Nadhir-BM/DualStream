import Foundation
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
    /// When its first packet was received (`DispatchTime` uptime, nanoseconds).
    public var firstPacketNs: UInt64 = 0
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

    private static let ringCapacity = 16
    private static let maxUnitsPerFrame = 512
    private static let maxShardPaddingBytes = 2048
    /// Grace granted to an incomplete older frame once a NEWER frame is already complete.
    private static let stragglerGraceNs: UInt64 = 25_000_000
    /// Maximum time an incomplete frame may sit without any newer complete frame before being retired.
    private static let maxIncompleteFrameAgeNs: UInt64 = 200_000_000
    /// Minimum spacing between two IDR requests.
    private static let idrRequestSpacingNs: UInt64 = 500_000_000

    public let codec: DSVideoCodec
    public let requestIDROnFECFailure: Bool

    private let assemblyLock = DSUnfairLock()
    private var slots: [FrameSlot]
    private var profiles: [DSVideoStreamProfile] = []
    private var activeProfileIndex: Int = -1

    private var hasCompletedAnyFrame = false
    private var lastCompletedFrameIndex: UInt16 = 0
    private var lastRetiredFrameIndex: Int = -1
    private var pendingLostFramesCount: Int = 0
    private var stragglerWaitStartNs: UInt64 = 0
    private var presentFlagsScratch = [UInt8](repeating: 0, count: 512)

    private let stateLock = DSUnfairLock()
    private var waitingForIDR: Bool = false
    private var lastIDRRequestNs: UInt64 = 0
    private var totalFramesRecoveredByFEC: UInt64 = 0
    private var totalFramesLost: UInt64 = 0

    // Callbacks invoked on the real-time receive thread
    public var onParameterSetHeader: ((Data, UInt32, UInt32) -> Void)?
    public var onVideoFrame: ((UnsafeBufferPointer<UInt8>, DSAssembledVideoFrame) -> Bool)?
    public var onCorruptFrameRange: ((UInt16, UInt16) -> Void)?
    public var onRequestIDR: (() -> Void)?

    public init(
        codec: DSVideoCodec,
        requestIDROnFECFailure: Bool = true
    ) {
        self.codec = codec
        self.requestIDROnFECFailure = requestIDROnFECFailure
        self.slots = (0..<Self.ringCapacity).map { _ in FrameSlot() }
    }

    public func configureProfiles(_ newProfiles: [DSVideoStreamProfile]) {
        assemblyLock.withLock {
            stateLock.withLock {
                self.profiles = newProfiles
                self.activeProfileIndex = -1
            }
        }
    }

    public func telemetrySnapshot() -> (fecRecovered: UInt64, framesLost: UInt64, waitingForIDR: Bool) {
        stateLock.withLock {
            (totalFramesRecoveredByFEC, totalFramesLost, waitingForIDR)
        }
    }

    public func triggerManualIDRRequest() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.withLock {
            waitingForIDR = true
            lastIDRRequestNs = nowNs
        }
        onRequestIDR?()
    }

    /// Periodic tick hook from `DSTakionTransport` to flush aged-out incomplete slots.
    /// Returns true while a frame is still waiting for packets: its delays have to be checked closely.
    @discardableResult
    public func pollTimeouts() -> Bool {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        return assemblyLock.withLock {
            expireStaleIncompleteSlotsLocked(nowNs: nowNs)
            return slots.contains { $0.active && !$0.flushed }
        }
    }

    /// Ingests a decrypted `DSTakionMediaUnit` with zero heap allocations and immediate Cauchy Reed-Solomon FEC.
    public func ingestMediaUnit(_ unit: DSTakionMediaUnit) {
        guard unit.isVideo, unit.payloadCount > 0 else { return }
        guard unit.unitsInFrameTotal >= unit.unitsInFrameFEC else { return }

        let sourceCount = Int(unit.unitsInFrameTotal - unit.unitsInFrameFEC)
        let fecCount = Int(unit.unitsInFrameFEC)
        guard sourceCount > 0, sourceCount + max(fecCount, 1) <= Self.maxUnitsPerFrame else { return }
        guard Int(unit.unitIndex) < Int(unit.unitsInFrameTotal) else { return }

        assemblyLock.lock()
        defer { assemblyLock.unlock() }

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
            let switchedProfile: DSVideoStreamProfile? = stateLock.withLock {
                guard profileIdx < profiles.count else { return nil }
                activeProfileIndex = profileIdx
                return profiles[profileIdx]
            }
            if let prof = switchedProfile {
                onParameterSetHeader?(prof.parameterSetHeader, prof.width, prof.height)
            }
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds

        guard let slot = acquireSlotLocked(for: unit, sourceCount: sourceCount, fecCount: fecCount, nowNs: nowNs) else {
            return
        }

        if slot.flushed {
            return
        }

        let uIdx = Int(unit.unitIndex)
        guard uIdx < slot.sourceExpected + slot.fecExpected else { return }
        guard unit.payloadCount <= slot.unitSize else { return }
        guard slot.unitDataSizes[uIdx] == 0 else { return }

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

        if slot.isReady {
            flushReadyFramesInOrderLocked(nowNs: nowNs)
        } else {
            expireStaleIncompleteSlotsLocked(nowNs: nowNs)
        }
    }

    // MARK: - Ring Slot Management

    private func acquireSlotLocked(
        for unit: DSTakionMediaUnit,
        sourceCount: Int,
        fecCount: Int,
        nowNs: UInt64
    ) -> FrameSlot? {
        for slot in slots where slot.active && slot.frameIndex == unit.frameIndex {
            return slot
        }

        var derivedUnitSize = unit.payloadCount
        if Int(unit.unitIndex) < sourceCount {
            guard unit.payloadCount >= 2 else { return nil }
            let padding = Int((UInt16(unit.payloadPtr[0]) << 8) | UInt16(unit.payloadPtr[1]))
            guard padding <= Self.maxShardPaddingBytes else { return nil }
            derivedUnitSize += padding
        }
        guard derivedUnitSize > 0, derivedUnitSize <= 4096 else { return nil }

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

        guard let oldestSlot = slots.min(by: { DSSeq16.lessThan($0.frameIndex, $1.frameIndex) }) else {
            return nil
        }

        if DSSeq16.lessThan(unit.frameIndex, oldestSlot.frameIndex) {
            return nil
        }

        retireIncompleteSlotLocked(oldestSlot, nowNs: nowNs)
        oldestSlot.prepare(
            frameIndex: unit.frameIndex,
            nowNs: nowNs,
            sourceCount: sourceCount,
            fecCount: fecCount,
            derivedUnitSize: derivedUnitSize
        )
        return oldestSlot
    }

    @inline(__always)
    private func earliestPendingSlotLocked() -> (slot: FrameSlot?, newerReady: Bool) {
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

    private func flushReadyFramesInOrderLocked(nowNs: UInt64) {
        while true {
            let (earliestOpt, newerReady) = earliestPendingSlotLocked()
            guard let earliest = earliestOpt else {
                stragglerWaitStartNs = 0
                break
            }

            if earliest.isReady {
                stragglerWaitStartNs = 0
                completeAndDeliverSlotLocked(earliest, nowNs: nowNs)
                continue
            }

            guard newerReady else {
                stragglerWaitStartNs = 0
                break
            }

            if stragglerWaitStartNs == 0 {
                stragglerWaitStartNs = nowNs
            }
            if nowNs >= stragglerWaitStartNs && (nowNs - stragglerWaitStartNs) >= Self.stragglerGraceNs {
                stragglerWaitStartNs = 0
                retireIncompleteSlotLocked(earliest, nowNs: nowNs)
                continue
            }
            break
        }
    }

    private func expireStaleIncompleteSlotsLocked(nowNs: UInt64) {
        var hasReady = false
        for s in slots where s.active && !s.flushed && s.isReady { hasReady = true; break }
        if hasReady {
            flushReadyFramesInOrderLocked(nowNs: nowNs)
        }

        while true {
            let (earliestOpt, _) = earliestPendingSlotLocked()
            guard let earliest = earliestOpt, !earliest.isReady else { break }
            if nowNs >= earliest.firstSeenNs && (nowNs - earliest.firstSeenNs) >= Self.maxIncompleteFrameAgeNs {
                retireIncompleteSlotLocked(earliest, nowNs: nowNs)
            } else {
                break
            }
        }
    }

    private func completeAndDeliverSlotLocked(_ slot: FrameSlot, nowNs: UInt64) {
        slot.flushed = true
        var usedFEC = false

        if slot.sourceReceived < slot.sourceExpected {
            let totalShards = slot.sourceExpected + slot.fecExpected
            guard totalShards <= 256 else {
                retireFailedFECSlotLocked(slot, nowNs: nowNs)
                return
            }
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
                retireFailedFECSlotLocked(slot, nowNs: nowNs)
                return
            }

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
                retireFailedFECSlotLocked(slot, nowNs: nowNs)
                return
            }

            usedFEC = true
            stateLock.withLock {
                totalFramesRecoveredByFEC &+= 1
            }
        }

        // Frames skipped before this one. Reported only now: when the repair above fails,
        // `retireFailedFECSlotLocked` already reports them together with this frame.
        if hasCompletedAnyFrame {
            let expectedNext = lastCompletedFrameIndex &+ 1
            if DSSeq16.greaterThan(slot.frameIndex, expectedNext) {
                let endMissing = slot.frameIndex &- 1
                let skipped = Int(slot.frameIndex &- expectedNext)
                pendingLostFramesCount += skipped
                stateLock.withLock {
                    totalFramesLost &+= UInt64(skipped)
                }
                onCorruptFrameRange?(expectedNext, endMissing)
            }
        }

        var totalPayloadBytes = 0
        for i in 0..<slot.sourceExpected {
            let sz = slot.unitDataSizes[i]
            if sz > 2 {
                totalPayloadBytes += (sz - 2)
            }
        }
        guard totalPayloadBytes > 0 else {
            lastRetiredFrameIndex = Int(slot.frameIndex)
            markFrameAccountedForLocked(slot.frameIndex)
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

        let isKeyframe = slot.contiguousOutput.withUnsafeBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return inspectIsKeyframe(ptr: base, count: writeCursor)
        }

        if isKeyframe {
            stateLock.withLock { waitingForIDR = false }
        }

        let meta = DSAssembledVideoFrame(
            frameIndex: slot.frameIndex,
            isKeyframe: isKeyframe,
            recoveredViaFEC: usedFEC,
            missingFramesBefore: pendingLostFramesCount,
            firstPacketNs: slot.firstSeenNs
        )

        let decodedOK = slot.contiguousOutput.withUnsafeBufferPointer { outBuf in
            let slice = UnsafeBufferPointer(start: outBuf.baseAddress, count: writeCursor)
            return onVideoFrame?(slice, meta) ?? true
        }

        lastRetiredFrameIndex = Int(slot.frameIndex)
        markFrameAccountedForLocked(slot.frameIndex)
        if decodedOK {
            pendingLostFramesCount = 0
        } else {
            onCorruptFrameRange?(slot.frameIndex, slot.frameIndex)
            if requestIDROnFECFailure {
                requestImmediateIDR(nowNs: nowNs)
            }
        }
    }

    @inline(__always)
    private func markFrameAccountedForLocked(_ frameIndex: UInt16) {
        if !hasCompletedAnyFrame || DSSeq16.greaterThan(frameIndex, lastCompletedFrameIndex) {
            hasCompletedAnyFrame = true
            lastCompletedFrameIndex = frameIndex
        }
    }

    private func retireIncompleteSlotLocked(_ slot: FrameSlot, nowNs: UInt64) {
        stragglerWaitStartNs = 0
        if slot.flushed || !slot.active {
            slot.active = false
            return
        }
        slot.flushed = true
        slot.active = false
        retireFailedFECSlotLocked(slot, nowNs: nowNs)
    }

    private func retireFailedFECSlotLocked(_ slot: FrameSlot, nowNs: UInt64) {
        let startCorrupt = hasCompletedAnyFrame ? (lastCompletedFrameIndex &+ 1) : slot.frameIndex
        var lostCount = 1
        if DSSeq16.lessOrEqual(startCorrupt, slot.frameIndex) {
            lostCount = Int(slot.frameIndex &- startCorrupt) + 1
        }
        onCorruptFrameRange?(startCorrupt, slot.frameIndex)

        pendingLostFramesCount += lostCount
        stateLock.withLock {
            totalFramesLost &+= UInt64(lostCount)
            waitingForIDR = true
        }

        lastRetiredFrameIndex = Int(slot.frameIndex)
        markFrameAccountedForLocked(slot.frameIndex)
        _ = nowNs
    }

    private func requestImmediateIDR(nowNs: UInt64) {
        let shouldSend = stateLock.withLock { () -> Bool in
            if lastIDRRequestNs == 0 || (nowNs >= lastIDRRequestNs && (nowNs - lastIDRRequestNs) >= Self.idrRequestSpacingNs) {
                waitingForIDR = true
                lastIDRRequestNs = nowNs
                return true
            }
            return false
        }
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

        return withUnsafeMutableBytes(of: &spans) { raw in
            guard let base = raw.baseAddress else { return false }
            let spansBase = base.assumingMemoryBound(to: DSNALUnitSpan.self)
            let found = min(ds_scan_annexb_units(ptr, count, spansBase, 16), 16)
            guard found > 0 else { return false }

            for i in 0..<found {
                let span = spansBase[i]
                guard span.length > 0, Int(span.offset) <= count - Int(span.length) else { continue }
                let nalPtr = ptr + Int(span.offset)
                let nalHeader = nalPtr[0]

                if codec.isHEVC {
                    let hevcType = (nalHeader >> 1) & 0x3F
                    if (16...21).contains(hevcType) {
                        return true
                    }
                } else {
                    let avcType = nalHeader & 0x1F
                    if avcType == 5 {
                        return true
                    }
                    if avcType == 1 && span.length >= 4 {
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

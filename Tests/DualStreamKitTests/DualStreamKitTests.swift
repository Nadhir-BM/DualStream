import XCTest
import AudioToolbox
import DualStreamCrypto
@testable import DualStreamKit

final class DualStreamKitTests: XCTestCase {

    func testSecp256k1KeyAgreementRoundTrip() throws {
        let alice = try DSECDHKeyAgreement()
        let bob = try DSECDHKeyAgreement()
        let handshakeKey = Data((0..<16).map { UInt8($0 * 7) })

        let aliceSig = alice.localPublicKeySignature(handshakeKey: handshakeKey)
        let bobSig = bob.localPublicKeySignature(handshakeKey: handshakeKey)

        let secretAlice = try alice.deriveSharedSecret(
            remotePublicKey: bob.localPublicKey,
            handshakeKey: handshakeKey,
            remoteSignature: bobSig
        )
        let secretBob = try bob.deriveSharedSecret(
            remotePublicKey: alice.localPublicKey,
            handshakeKey: handshakeKey,
            remoteSignature: aliceSig
        )

        XCTAssertEqual(secretAlice.count, 32)
        XCTAssertEqual(secretAlice, secretBob)

        // Tampered signature must be rejected
        var badSig = bobSig
        badSig[0] ^= 0xFF
        XCTAssertThrowsError(
            try alice.deriveSharedSecret(
                remotePublicKey: bob.localPublicKey,
                handshakeKey: handshakeKey,
                remoteSignature: badSig
            )
        )
    }

    func testCauchyReedSolomonNEONMultiErasureRecovery() {
        let k = 8
        let m = 4
        let unitSize = 1317
        let stride = (unitSize + 15) & ~15
        var slab = [UInt8](repeating: 0, count: (k + m) * stride)

        // Populate deterministic pseudo-random source shards
        for s in 0..<k {
            for b in 0..<unitSize {
                slab[s * stride + b] = UInt8((s * 37 + b * 13 + 7) & 0xFF)
            }
        }
        let originalSources = Array(slab.prefix(k * stride))

        let encRC = slab.withUnsafeMutableBufferPointer { buf in
            ds_reed_solomon_encode(buf.baseAddress!, unitSize, stride, UInt32(k), UInt32(m))
        }
        XCTAssertEqual(encRC, 0)

        // Erase 4 shards (3 source + 1 parity = maximum m erasures)
        var present = [UInt8](repeating: 1, count: k + m)
        let erasures = [0, 3, 6, 9]
        for e in erasures {
            present[e] = 0
            let off = e * stride
            for b in 0..<stride { slab[off + b] = 0 }
        }

        let decRC = slab.withUnsafeMutableBufferPointer { buf in
            present.withUnsafeBufferPointer { presPtr in
                ds_reed_solomon_reconstruct(buf.baseAddress!, unitSize, stride, UInt32(k), UInt32(m), presPtr.baseAddress!)
            }
        }
        XCTAssertEqual(decRC, 0)

        // Verify bit-for-bit restoration of every single source byte
        for s in 0..<k {
            for b in 0..<unitSize {
                XCTAssertEqual(slab[s * stride + b], originalSources[s * stride + b], "Mismatch at shard \(s) byte \(b)")
            }
        }
    }

    func testAnnexBStartCodeScanner() {
        let stream: [UInt8] = [
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E,
            0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C,
            0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21
        ]
        var spans = [DSNALUnitSpan](repeating: DSNALUnitSpan(), count: 8)
        let count = stream.withUnsafeBufferPointer { sPtr in
            spans.withUnsafeMutableBufferPointer { spPtr in
                ds_scan_annexb_units(sPtr.baseAddress!, stream.count, spPtr.baseAddress!, spPtr.count)
            }
        }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(spans[0].offset, 4)
        XCTAssertEqual(spans[0].length, 4)
        XCTAssertEqual(spans[1].offset, 11)
        XCTAssertEqual(spans[1].length, 3)
        XCTAssertEqual(spans[2].offset, 18)
        XCTAssertEqual(spans[2].length, 4)
    }

    func testHandshakeAndStreamCipherRoundTrip() throws {
        let nonce = Data((0..<16).map { UInt8($0 + 1) })
        let morning = Data((0..<16).map { UInt8(0xA0 ^ $0) })
        let hs = try DSHandshakeCipher(authPlatform: .ps5, nonce: nonce, morningKey: morning)

        let plain = Data("DualStream Native Engine Zero-Loss Verification Payload 1234567890".utf8)
        let enc = try hs.encrypt(counter: 7, data: plain)
        XCTAssertNotEqual(enc, plain)
        let dec = try hs.decrypt(counter: 7, data: enc)
        XCTAssertEqual(dec, plain)

        let secret = Data((0..<32).map { UInt8($0 * 5 + 3) })
        let scEnc = try DSStreamCipher(streamIndex: 2, handshakeKey: nonce, sharedSecret: secret)
        let scDec = try DSStreamCipher(streamIndex: 2, handshakeKey: nonce, sharedSecret: secret)

        var packet = plain
        try scEnc.transform(&packet, keyPosition: 48_000 + 5)
        XCTAssertNotEqual(packet, plain)
        try scDec.transform(&packet, keyPosition: 48_000 + 5)
        XCTAssertEqual(packet, plain)

        var tagA = [UInt8](repeating: 0, count: 4)
        var tagB = [UInt8](repeating: 0, count: 4)
        try plain.withUnsafeBytes { raw in
            try scEnc.computeGMAC(keyPosition: 90_000, buffer: raw.baseAddress!, count: plain.count, tagOut: &tagA)
            try scDec.computeGMAC(keyPosition: 90_000, buffer: raw.baseAddress!, count: plain.count, tagOut: &tagB)
        }
        XCTAssertEqual(tagA, tagB)
    }

    func testTakionProtobufRoundTrip() throws {
        let pubKey = Data(repeating: 0x04, count: 65)
        let sig = Data(repeating: 0x5A, count: 32)
        let encodedBig = TakionWireProtobuf.encodeBig(
            clientVersion: 12,
            sessionKey: "test-session-key",
            launchSpec: "dGVzdC1sYXVuY2gtc3BlYw==",
            encryptedKey: Data([0, 0, 0, 0]),
            ecdhPubKey: pubKey,
            ecdhSignature: sig
        )
        XCTAssertGreaterThan(encodedBig.count, 100)

        let encodedDisconnect = TakionWireProtobuf.encodeDisconnect(reason: "Session Closed")
        let decoded = try XCTUnwrap(TakionWireProtobuf.decode(encodedDisconnect))
        XCTAssertEqual(decoded.type, .disconnect)
        XCTAssertEqual(decoded.disconnectReason, "Session Closed")
    }

    func testZeroWaitVideoFrameAssemblerFEC() {
        let assembler = DSVideoFrameAssembler(codec: .hevc, requestIDROnFECFailure: true)
        var deliveredPayload: Data?
        var deliveredMeta: DSAssembledVideoFrame?

        assembler.onVideoFrame = { slice, meta in
            deliveredPayload = Data(slice)
            deliveredMeta = meta
            return true
        }

        // Build a 3-source + 1-FEC HEVC IDR frame (4 shards total, shard 1 lost on UDP!)
        let k = 3
        let m = 1
        let unitSize = 64
        let stride = 64
        var slab = [UInt8](repeating: 0, count: (k + m) * stride)

        // Shard 0: padding=0, Annex-B HEVC IDR (type 19 -> header byte = 19 << 1 = 0x26)
        slab[0] = 0; slab[1] = 0
        slab[2] = 0x00; slab[3] = 0x00; slab[4] = 0x00; slab[5] = 0x01; slab[6] = 0x26; slab[7] = 0x01
        for b in 8..<64 { slab[b] = UInt8(b) }

        // Shard 1 (will be dropped): padding=0
        slab[stride + 0] = 0; slab[stride + 1] = 0
        for b in 2..<64 { slab[stride + b] = UInt8((b + 100) & 0xFF) }

        // Shard 2: padding=10 (so real data_size = 54 bytes, payload = 52 bytes)
        slab[2 * stride + 0] = 0; slab[2 * stride + 1] = 10
        for b in 2..<54 { slab[2 * stride + b] = UInt8((b + 200) & 0xFF) }

        let encRC = slab.withUnsafeMutableBufferPointer {
            ds_reed_solomon_encode($0.baseAddress!, unitSize, stride, UInt32(k), UInt32(m))
        }
        XCTAssertEqual(encRC, 0)

        // Deliver shard 0, shard 2 (out of order / missing shard 1), and parity shard 3 -> MUST reconstruct immediately!
        let arrivals: [(Int, Int)] = [(2, 54), (0, 64), (3, 64)]
        for (uIdx, dataLen) in arrivals {
            slab.withUnsafeBufferPointer { buf in
                let unit = DSTakionMediaUnit(
                    packetIndex: UInt16(uIdx),
                    frameIndex: 1,
                    unitIndex: UInt16(uIdx),
                    unitsInFrameTotal: UInt16(k + m),
                    unitsInFrameFEC: UInt16(m),
                    codec: 0,
                    isVideo: true,
                    isHaptics: false,
                    hasNALUInfo: true,
                    wordAt0x18: 0,
                    adaptiveStreamIndex: 0,
                    byteAt0x2C: 0,
                    keyPosition: 0,
                    payloadPtr: buf.baseAddress! + uIdx * stride,
                    payloadCount: dataLen
                )
                assembler.ingestMediaUnit(unit)
            }
        }

        XCTAssertNotNil(deliveredPayload)
        XCTAssertEqual(deliveredMeta?.recoveredViaFEC, true)
        XCTAssertEqual(deliveredMeta?.isKeyframe, true)
        // Expected assembled payload: 62 + 62 + 52 = 176 bytes
        XCTAssertEqual(deliveredPayload?.count, 176)
        // Check recovered byte from dropped shard 1 (offset 62 in assembled frame)
        XCTAssertEqual(deliveredPayload?[62], UInt8(102))
    }

    // MARK: - v1.0.3 loss-handling regressions

    /// Feeds one source shard of a (non-keyframe) HEVC P-frame.
    private func feedShard(
        _ assembler: DSVideoFrameAssembler,
        frame: UInt16,
        unit: UInt16,
        sourceUnits: UInt16
    ) {
        // 2-byte padding header (0) + Annex-B start code + HEVC TRAIL_R slice header (type 1 -> 0x02 0x01)
        var bytes: [UInt8] = [0, 0, 0, 0, 0, 1, 0x02, 0x01]
        bytes += (0..<24).map { UInt8(truncatingIfNeeded: Int(frame) &* 31 &+ $0) }
        bytes.withUnsafeBufferPointer { buf in
            let mu = DSTakionMediaUnit(
                packetIndex: frame &* 8 &+ unit,
                frameIndex: frame,
                unitIndex: unit,
                unitsInFrameTotal: sourceUnits,
                unitsInFrameFEC: 0,
                codec: 0,
                isVideo: true,
                isHaptics: false,
                hasNALUInfo: true,
                wordAt0x18: 0,
                adaptiveStreamIndex: 0,
                byteAt0x2C: 0,
                keyPosition: 0,
                payloadPtr: buf.baseAddress!,
                payloadCount: buf.count
            )
            assembler.ingestMediaUnit(mu)
        }
    }

    func testLostFrameDoesNotFreezeFollowingFrames() {
        let assembler = DSVideoFrameAssembler(codec: .hevc, requestIDROnFECFailure: true)
        var delivered: [UInt16] = []
        var corruptReports: [(UInt16, UInt16)] = []
        assembler.onVideoFrame = { _, meta in delivered.append(meta.frameIndex); return true }
        assembler.onCorruptFrameRange = { a, b in corruptReports.append((a, b)) }

        feedShard(assembler, frame: 1, unit: 0, sourceUnits: 1)
        // Frame 2 is entirely lost on the network.
        for f: UInt16 in 3...6 {
            feedShard(assembler, frame: f, unit: 0, sourceUnits: 1)
        }

        // Every received frame must still be displayed (no "wait for IDR" freeze).
        XCTAssertEqual(delivered, [1, 3, 4, 5, 6])
        // The gap is reported exactly once and counted once.
        XCTAssertEqual(corruptReports.count, 1)
        XCTAssertEqual(corruptReports.first?.0, 2)
        XCTAssertEqual(corruptReports.first?.1, 2)
        XCTAssertEqual(assembler.telemetrySnapshot().framesLost, 1)
    }

    func testReorderedStragglerIsNotDeclaredLost() {
        let assembler = DSVideoFrameAssembler(codec: .hevc, requestIDROnFECFailure: true)
        var delivered: [UInt16] = []
        var corruptReports = 0
        assembler.onVideoFrame = { _, meta in delivered.append(meta.frameIndex); return true }
        assembler.onCorruptFrameRange = { _, _ in corruptReports += 1 }

        feedShard(assembler, frame: 1, unit: 0, sourceUnits: 1)
        feedShard(assembler, frame: 2, unit: 0, sourceUnits: 2)   // frame 2 half received
        feedShard(assembler, frame: 3, unit: 0, sourceUnits: 1)   // newer frame already complete
        feedShard(assembler, frame: 2, unit: 1, sourceUnits: 2)   // late (reordered) packet arrives

        XCTAssertEqual(delivered, [1, 2, 3])
        XCTAssertEqual(corruptReports, 0)
        XCTAssertEqual(assembler.telemetrySnapshot().framesLost, 0)
    }

    func testReportedPacketLossIsCapped() {
        // 10% real loss is reported as at most 1.5% so the console keeps its bitrate.
        XCTAssertEqual(DSTakionTransport.cappedLossForReport(received: 900, lost: 100, maxRatio: 0.015), 15)
        // Loss under the cap is reported unchanged.
        XCTAssertEqual(DSTakionTransport.cappedLossForReport(received: 1000, lost: 5, maxRatio: 0.015), 5)
        XCTAssertEqual(DSTakionTransport.cappedLossForReport(received: 1000, lost: 0, maxRatio: 0.015), 0)
    }

    /// Regression: the Opus decoder input callback used to signal end-of-stream after the first
    /// packet, so only ~360 samples of game audio were ever played.
    func testOpusReceiverDecodesEveryPacket() throws {
        let rate = 48_000.0
        var pcmDesc = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var opusDesc = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var encoder: AudioConverterRef?
        XCTAssertEqual(AudioConverterNew(&pcmDesc, &opusDesc, &encoder), noErr)
        let enc = try XCTUnwrap(encoder)
        defer { AudioConverterDispose(enc) }

        final class Source { var samples: [Int16] = []; var position = 0 }
        let source = Source()
        source.samples = (0..<(48_000 * 2)).map { i in
            Int16(12_000 * sin(2 * Double.pi * 440 * Double(i / 2) / rate))
        }
        let inputProc: AudioConverterComplexInputDataProc = { _, count, data, _, user in
            let src = Unmanaged<Source>.fromOpaque(user!).takeUnretainedValue()
            let remaining = (src.samples.count - src.position) / 2
            guard remaining > 0 else { count.pointee = 0; return 1 }
            let take = min(Int(count.pointee), remaining)
            src.samples.withUnsafeMutableBufferPointer {
                data.pointee.mBuffers.mData = UnsafeMutableRawPointer($0.baseAddress! + src.position)
            }
            data.pointee.mBuffers.mDataByteSize = UInt32(take * 4)
            data.pointee.mBuffers.mNumberChannels = 2
            count.pointee = UInt32(take)
            src.position += take * 2
            return noErr
        }
        var packets: [[UInt8]] = []
        for _ in 0..<60 {
            var out = [UInt8](repeating: 0, count: 1500)
            var desc = AudioStreamPacketDescription()
            var packetCount: UInt32 = 1
            _ = out.withUnsafeMutableBytes { raw -> OSStatus in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: 1500, mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(
                    enc, inputProc, Unmanaged.passUnretained(source).toOpaque(), &packetCount, &list, &desc)
            }
            guard packetCount == 1 else { break }
            let start = Int(desc.mStartOffset)
            packets.append(Array(out[start..<(start + Int(desc.mDataByteSize))]))
        }
        XCTAssertEqual(packets.count, 60)

        let receiver = DSOpusAudioReceiver()
        receiver.configure(with: DSAudioStreamHeader(channels: 2, bitsPerSample: 16, sampleRate: 48_000, samplesPerFrame: 480))
        var decodedFrames = 0
        var loudPackets = 0
        receiver.onPCMDecoded = { pcm, frames in
            decodedFrames += frames
            var peak: Int16 = 0
            for i in 0..<(frames * 2) { peak = max(peak, abs(pcm[i])) }
            if peak > 6_000 { loudPackets += 1 }
        }
        for (index, packet) in packets.enumerated() where packet.count <= 255 {
            packet.withUnsafeBufferPointer { buf in
                let unit = DSTakionMediaUnit(
                    packetIndex: UInt16(index), frameIndex: UInt16(index + 1), unitIndex: 0,
                    unitsInFrameTotal: 1, unitsInFrameFEC: UInt16(packet.count) << 8 | 1,
                    codec: 5, isVideo: false, isHaptics: false, hasNALUInfo: false,
                    wordAt0x18: 0, adaptiveStreamIndex: 0, byteAt0x2C: 0, keyPosition: 0,
                    payloadPtr: buf.baseAddress!, payloadCount: packet.count)
                receiver.ingestMediaUnit(unit)
            }
        }
        // Everything except the jitter prefill / Opus priming must come out as audible PCM.
        XCTAssertGreaterThan(decodedFrames, 50 * 480, "decoded \(decodedFrames) frames")
        XCTAssertGreaterThan(loudPackets, 50)
    }

    func testMergeKeepsControllerMotion() {
        var pad = DSGamepadState()
        pad.gyroX = 1.5
        pad.accelZ = -1
        let merged = DSGamepadState.merged(DSGamepadState(), pad)
        XCTAssertEqual(merged.gyroX, 1.5)
        XCTAssertEqual(merged.accelZ, -1)
        let withKeyboard = DSGamepadState.merged(merged, DSGamepadState())
        XCTAssertEqual(withKeyboard.gyroX, 1.5)
    }
}

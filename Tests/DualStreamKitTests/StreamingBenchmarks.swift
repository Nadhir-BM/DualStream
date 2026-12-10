import XCTest
import AudioToolbox
@testable import DualStreamKit
import DualStreamCrypto

/// Timings of the streaming hot paths, per packet / per frame (decryption, frame assembly, Annex-B
/// scan, Opus receive + decode). Run with DS_BENCH=1; results are printed as `BENCH name: value`.
final class StreamingBenchmarks: XCTestCase {
    private func bench(_ name: String, iterations: Int, _ body: () -> Void) {
        for _ in 0..<max(1, iterations / 10) { body() } // warm-up
        var best = Double.greatestFiniteMagnitude
        for _ in 0..<5 {
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<iterations { body() }
            best = min(best, (CFAbsoluteTimeGetCurrent() - start) / Double(iterations))
        }
        let text = best < 1e-3 ? String(format: "%.0f ns", best * 1e9) : String(format: "%.3f ms", best * 1e3)
        print("BENCH \(name): \(text) per call (best of 5 × \(iterations))")
    }

    private func requireBench() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] != nil else { throw XCTSkip("set DS_BENCH=1") }
    }

    /// Media payload decryption, one 1400-byte video packet.
    func testCipherPerPacket() throws {
        try requireBench()
        let secret = Data((0..<32).map { UInt8($0 * 5 + 3) })
        let cipher = try DSStreamCipher(streamIndex: 2, handshakeKey: Data((0..<16).map { UInt8($0) }), sharedSecret: secret)
        var packet = [UInt8](repeating: 0x5A, count: 1400)
        var pos: UInt64 = 0
        bench("cipher 1400 B packet", iterations: 20_000) {
            packet.withUnsafeMutableBufferPointer { buf in
                try? cipher.transformInPlace(keyPosition: pos, buffer: buf.baseAddress!, count: buf.count)
            }
            pos &+= 1400
        }
    }

    /// A 1080p-sized P-frame: 40 shards of 1400 bytes, no loss → assembled and delivered.
    func testFrameAssemblyPerFrame() throws {
        try requireBench()
        let assembler = DSVideoFrameAssembler(codec: .hevc, requestIDROnFECFailure: true)
        var delivered = 0
        assembler.onVideoFrame = { slice, _ in delivered += slice.count; return true }
        let shards = 40
        var shard = [UInt8](repeating: 0x33, count: 1400)
        shard[0] = 0; shard[1] = 0
        let header: [UInt8] = [0, 0, 0, 1, 0x02, 0x01]
        var frame: UInt16 = 1
        bench("assemble 40×1400 B frame", iterations: 2_000) {
            for u in 0..<shards {
                if u == 0 { for (i, b) in header.enumerated() { shard[2 + i] = b } } else { shard[2] = 0x33; shard[5] = 0x33 }
                shard.withUnsafeBufferPointer { buf in
                    assembler.ingestMediaUnit(DSTakionMediaUnit(
                        frameIndex: frame, unitIndex: UInt16(u), unitsInFrameTotal: UInt16(shards), unitsInFrameFEC: 0,
                        codec: 0, isVideo: true, isHaptics: false, adaptiveStreamIndex: 0,
                        payloadPtr: buf.baseAddress!, payloadCount: buf.count))
                }
            }
            frame &+= 1
        }
        XCTAssertGreaterThan(delivered, 0)
    }

    /// NAL unit scan of a 56 KB frame.
    func testAnnexBScanPerFrame() throws {
        try requireBench()
        var frame = [UInt8](repeating: 0x33, count: 56_000)
        frame[0...5] = [0, 0, 0, 1, 0x02, 0x01]
        var spans = [DSNALUnitSpan](repeating: DSNALUnitSpan(), count: 64)
        bench("Annex-B scan 56 KB frame", iterations: 5_000) {
            _ = frame.withUnsafeBufferPointer { f in
                spans.withUnsafeMutableBufferPointer { s in
                    ds_scan_annexb_units(f.baseAddress!, f.count, s.baseAddress!, s.count)
                }
            }
        }
    }

    /// One 10 ms stereo Opus packet received and decoded (what happens ~100 times a second).
    func testOpusReceivePerPacket() throws {
        try requireBench()
        let packets = try Self.encodeOpusPackets(count: 200)
        let receiver = DSOpusAudioReceiver()
        receiver.configure(with: DSAudioStreamHeader(channels: 2, sampleRate: 48_000, samplesPerFrame: 480))
        var frames = 0
        receiver.onPCMDecoded = { _, n in frames += n }
        var seq: UInt16 = 1
        var i = 0
        bench("Opus receive + decode 1 packet", iterations: 2_000) {
            let packet = packets[i % packets.count]
            i += 1
            packet.withUnsafeBufferPointer { buf in
                receiver.ingestMediaUnit(DSTakionMediaUnit(
                    frameIndex: seq, unitIndex: 0, unitsInFrameTotal: 1, unitsInFrameFEC: UInt16(packet.count) << 8 | 1,
                    codec: 5, isVideo: false, isHaptics: false, adaptiveStreamIndex: 0,
                    payloadPtr: buf.baseAddress!, payloadCount: packet.count))
            }
            seq &+= 1
        }
        XCTAssertGreaterThan(frames, 0)
    }

    static func encodeOpusPackets(count: Int) throws -> [[UInt8]] {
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
        guard AudioConverterNew(&pcmDesc, &opusDesc, &encoder) == noErr, let enc = encoder else { throw XCTSkip("no Opus encoder") }
        defer { AudioConverterDispose(enc) }
        final class Source {
            let samples: UnsafeMutableBufferPointer<Int16>
            var position = 0
            init(count: Int) { samples = .allocate(capacity: count) }
            deinit { samples.deallocate() }
        }
        let source = Source(count: 480 * 2 * (count + 4))
        for i in 0..<source.samples.count {
            source.samples[i] = Int16(12_000 * sin(2 * Double.pi * 440 * Double(i / 2) / rate))
        }
        let inputProc: AudioConverterComplexInputDataProc = { _, n, data, _, user in
            let src = Unmanaged<Source>.fromOpaque(user!).takeUnretainedValue()
            let remaining = (src.samples.count - src.position) / 2
            guard remaining > 0 else { n.pointee = 0; return 1 }
            let take = min(Int(n.pointee), remaining)
            data.pointee.mBuffers.mData = UnsafeMutableRawPointer(src.samples.baseAddress! + src.position)
            data.pointee.mBuffers.mDataByteSize = UInt32(take * 4)
            data.pointee.mBuffers.mNumberChannels = 2
            n.pointee = UInt32(take)
            src.position += take * 2
            return noErr
        }
        var packets: [[UInt8]] = []
        for _ in 0..<count {
            var out = [UInt8](repeating: 0, count: 1500)
            var desc = AudioStreamPacketDescription()
            var packetCount: UInt32 = 1
            let status = out.withUnsafeMutableBytes { raw -> OSStatus in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 1500, mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(enc, inputProc, Unmanaged.passUnretained(source).toOpaque(), &packetCount, &list, &desc)
            }
            guard status == noErr, packetCount == 1 else { break }
            let start = Int(desc.mStartOffset)
            let packet = Array(out[start..<(start + Int(desc.mDataByteSize))])
            if packet.count <= 255 { packets.append(packet) }
        }
        return packets
    }
}

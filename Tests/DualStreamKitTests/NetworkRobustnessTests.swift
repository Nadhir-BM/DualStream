import XCTest
@testable import DualStreamCrypto
@testable import DualStreamKit

/// Whatever comes from the network must never crash the app. Random and truncated data, with a fixed seed;
/// most useful with `swift test --sanitize=address`.
final class NetworkRobustnessTests: XCTestCase {
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func bytes(_ count: Int, _ rng: inout SeededGenerator) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
    }

    func testRandomTextAndMessages() {
        var rng = SeededGenerator(state: 1)
        let real = Array("HTTP/1.1 620 Server Standby\r\nhost-id:0123456789AB\r\nhost-type:PS4\r\nRP-Nonce: AAAA\r\n\r\n".utf8)
        for _ in 0..<4_000 {
            var sample = Bool.random(using: &rng) ? real : bytes(Int.random(in: 0...300, using: &rng), &rng)
            if !sample.isEmpty {
                for _ in 0..<3 { sample[Int.random(in: 0..<sample.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
                sample.removeLast(Int.random(in: 0...sample.count, using: &rng))
            }
            _ = DSWireHTTPMessage.parseResponse(from: Data(sample))
            _ = DSWireHTTPMessage.parseKeyValueLines(from: Data(sample))
            _ = DSRUDPChannel.parse(sample)
            _ = TakionWireProtobuf.decode(Data(sample))
            sample.withUnsafeBufferPointer { buffer in
                var spans = [DSNALUnitSpan](repeating: DSNALUnitSpan(), count: 4)
                if let base = buffer.baseAddress { _ = ds_scan_annexb_units(base, buffer.count, &spans, spans.count) }
            }
        }
    }

    func testRandomVideoPackets() {
        var rng = SeededGenerator(state: 2)
        for codec in [DSVideoCodec.avc, .hevc] {
            let assembler = DSVideoFrameAssembler(codec: codec)
            assembler.configureProfiles([DSVideoStreamProfile(width: 1280, height: 720, parameterSetHeader: Data([0, 0, 0, 1]))])
            var delivered = 0
            assembler.onVideoFrame = { slice, _ in delivered += slice.reduce(0) { $0 &+ Int($1) } > 0 ? 1 : 0; return true }
            var frame: UInt16 = 65_000
            for i in 0..<30_000 {
                if i % 6 == 0 { frame &+= UInt16.random(in: 0...2, using: &rng) }
                let total = UInt16.random(in: 1...12, using: &rng)
                var payload = bytes(Int.random(in: 1...1500, using: &rng), &rng)
                if Bool.random(using: &rng) { payload[0] = 0 }
                payload.withUnsafeBufferPointer { p in
                    assembler.ingestMediaUnit(DSTakionMediaUnit(
                        frameIndex: frame, unitIndex: UInt16.random(in: 0...12, using: &rng), unitsInFrameTotal: total,
                        unitsInFrameFEC: UInt16.random(in: 0...6, using: &rng), codec: 3, isVideo: true, isHaptics: false,
                        adaptiveStreamIndex: UInt8.random(in: 0...3, using: &rng), payloadPtr: p.baseAddress!, payloadCount: p.count))
                }
            }
            XCTAssertGreaterThan(delivered, 0, "the test data must reach the end of the pipeline")
        }
    }

    /// Frames skipped before a frame that cannot be repaired are lost once, not twice.
    func testSkippedFramesBeforeAFailedRepairCountOnce() {
        let assembler = DSVideoFrameAssembler(codec: .avc)
        assembler.configureProfiles([DSVideoStreamProfile(width: 1280, height: 720, parameterSetHeader: Data([0, 0, 0, 1]))])
        assembler.onVideoFrame = { _, _ in true }
        var ranges: [(UInt16, UInt16)] = []
        assembler.onCorruptFrameRange = { ranges.append(($0, $1)) }
        func send(frame: UInt16, unit: UInt16, total: UInt16, fec: UInt16, _ payload: [UInt8]) {
            payload.withUnsafeBufferPointer { p in
                assembler.ingestMediaUnit(DSTakionMediaUnit(
                    frameIndex: frame, unitIndex: unit, unitsInFrameTotal: total, unitsInFrameFEC: fec, codec: 3, isVideo: true,
                    isHaptics: false, adaptiveStreamIndex: 0, payloadPtr: p.baseAddress!, payloadCount: p.count))
            }
        }
        let picture: [UInt8] = [0, 0, 0, 0, 0, 1, 0x65, 0x88] + [UInt8](repeating: 0x5A, count: 56)
        send(frame: 1, unit: 0, total: 1, fec: 0, picture)
        XCTAssertEqual(assembler.telemetrySnapshot().framesLost, 0)
        // Frames 2 and 3 never arrive; frame 4 misses a unit and its repair data is nonsense.
        send(frame: 4, unit: 0, total: 3, fec: 1, picture)
        send(frame: 4, unit: 2, total: 3, fec: 1, [UInt8](repeating: 0xC3, count: 64))
        send(frame: 5, unit: 0, total: 1, fec: 0, picture)
        XCTAssertEqual(assembler.telemetrySnapshot().framesLost, 3)
        XCTAssertEqual(ranges.map { [$0.0, $0.1] }, [[2, 4]])
    }

    /// The cipher's 128-bit counter: same result as a byte-by-byte addition, carries included.
    func testCipherCounterCarries() {
        var rng = SeededGenerator(state: 3)
        for round in 0..<2_000 {
            var base = bytes(16, &rng)
            if round % 3 == 0 { for i in 0..<Int.random(in: 1...16, using: &rng) { base[i] = 0xFF } }
            let increment = round % 2 == 0 ? UInt64.random(in: 0...70_000, using: &rng) : .random(in: 0...(.max), using: &rng)
            var expected = base, rest = increment, carry = 0
            for i in 0..<16 {
                let sum = Int(base[i]) + Int(rest & 0xFF) + carry
                rest >>= 8
                expected[i] = UInt8(sum & 0xFF)
                carry = sum >> 8
            }
            var out = [UInt8](repeating: 0, count: 16)
            out.withUnsafeMutableBufferPointer { DSStreamCipher.addLittleEndianCounter(into: $0.baseAddress!, base: base, increment: increment) }
            XCTAssertEqual(out, expected)
        }
    }

    /// A console that is not here must not keep the Mac searching the whole network every few seconds.
    func testNetworkSearchSlowsDown() {
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 0), 2)
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 6), 10)
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 12), 60)
    }
}

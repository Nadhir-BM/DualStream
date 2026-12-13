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

    /// A console that is not here must not keep the Mac searching the whole network every few seconds.
    func testNetworkSearchSlowsDown() {
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 0), 2)
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 6), 10)
        XCTAssertEqual(DSConsoleBeaconScanner.sweepInterval(after: 12), 60)
    }
}

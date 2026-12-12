import XCTest
import Darwin
import DualStreamKit
@testable import DualStream

/// "Test the connection by itself on a network not tested yet": recognising the network, remembering it.
@MainActor
final class NetworkFingerprintTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-net-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// On this Mac: the network is recognised without any permission (no SSID, no ARP access needed), by the
    /// signature macOS keeps for it, which names the same router as `route` and `arp`; stable between calls.
    func testNetworkIdentityMatchesTheSystemTools() throws {
        func run(_ tool: String, _ args: [String]) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            try? p.run()
            p.waitUntilExit()
            return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }
        let route = run("/sbin/route", ["-n", "get", "default"])
        guard let gwLine = route.split(separator: "\n").first(where: { $0.contains("gateway:") }) else { throw XCTSkip("no IPv4 default route") }
        let gateway = gwLine.split(separator: " ").last.map(String.init) ?? ""
        // Phone hotspots on IPv6-only mobile networks (464XLAT): macOS keeps no IPv4 identity for them.
        try XCTSkipIf(gateway.hasPrefix("192.0.0."), "IPv6-only network")
        guard let signature = NetworkFingerprint.networkSignature(interface: nil) else { return XCTFail("no network signature") }
        XCTAssertTrue(signature.contains("IPv4.Router=\(gateway)"), signature)

        // The router's hardware address in the signature is the one `arp` reports (bytes compared numerically:
        // arp prints them without leading zeros).
        let arp = run("/usr/sbin/arp", ["-n", gateway])
        let norm: (Substring) -> [Int] = { $0.split(separator: ":").compactMap { Int($0, radix: 16) } }
        if let printed = arp.split(separator: " ").first(where: { $0.split(separator: ":").count == 6 }),
           let range = signature.range(of: "RouterHardwareAddress=") {
            let inSignature = signature[range.upperBound...].prefix { $0 != ";" }
            XCTAssertEqual(norm(inSignature), norm(printed), "arp says: \(arp)")
        }

        let first = NetworkFingerprint.current()
        XCTAssertNotNil(first)
        XCTAssertEqual(first, NetworkFingerprint.current(), "same network, same identity")
        XCTAssertEqual(first?.count, 32, "a hash only: no name or address stored")
        XCTAssertFalse(first!.contains(gateway))
    }

    func testTestedNetworksAreRememberedNewestFirstAndCapped() {
        let store = SettingsStore(directory: dir, useUserDefaults: false)
        XCTAssertTrue(store.preferences.testedNetworks.isEmpty)
        for i in 0..<70 { store.markNetworkTested("net\(i)") }
        XCTAssertEqual(store.preferences.testedNetworks.count, 64)
        XCTAssertEqual(store.preferences.testedNetworks.first, "net69")
        store.markNetworkTested("net10")
        XCTAssertEqual(store.preferences.testedNetworks.first, "net10")
        XCTAssertEqual(store.preferences.testedNetworks.filter { $0 == "net10" }.count, 1)
        store.flushPendingPersistence()

        // Survives a relaunch; an older settings file without the field decodes to "none tested".
        let reloaded = SettingsStore(directory: dir, useUserDefaults: false)
        XCTAssertEqual(reloaded.preferences.testedNetworks.first, "net10")
        let old = try! JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(old.testedNetworks, [])
    }

    func testOnANewNetworkAHigherBitrateIsAlsoProposed() {
        let current = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 15_000)
        func rec(_ kbps: Int, _ res: DSResolutionPreset = .p1080, _ fps: DSFrameRatePreset = .fps60) -> StreamRecommendation {
            StreamRecommendation(tier: .good, resolution: res, frameRate: fps, bitrateKbps: kbps, reasons: [])
        }
        XCTAssertTrue(rec(30_000).differs(from: current), "the new network carries twice the bitrate")
        XCTAssertFalse(rec(30_000).isBelow(current), "…which the before-every-game test never proposes")
        XCTAssertFalse(rec(16_000).differs(from: current), "nothing worth asking about")
        XCTAssertTrue(rec(10_000).differs(from: current))
        XCTAssertTrue(rec(15_000, .p720).differs(from: current))
        XCTAssertTrue(rec(15_000, .p1080, .fps30).differs(from: current))
    }
}

import XCTest
@testable import DualStream
@testable import DualStreamKit

final class RemoteAccessTests: XCTestCase {
    private func rules(offset: UInt16, ip: String) -> [FreeboxClient.Redirection] {
        RemoteAccessHelper.ps4Ports.enumerated().map { i, item in
            .init(id: i, lan_ip: ip, lan_port: Int(item.port), wan_port_start: FreeboxClient.wanPort(item.port, offset: offset),
                  ip_proto: item.proto.lowercased(), enabled: true)
        }
    }

    func testAuditFindsWhatIsMissing() {
        let all = rules(offset: 40_000, ip: "192.168.1.187")
        XCTAssertEqual(FreeboxClient.missingPorts(in: all, lanIP: "192.168.1.187", offset: 40_000), [])
        XCTAssertEqual(FreeboxClient.missingPorts(in: [], lanIP: "192.168.1.187", offset: 40_000),
                       ["TCP 49295", "UDP 49295", "UDP 49296", "UDP 49297", "UDP 49987"])
        XCTAssertEqual(FreeboxClient.missingPorts(in: all, lanIP: "192.168.1.50", offset: 40_000).count, 5, "the PS4 changed address")
        var disabled = all
        disabled[0].enabled = false
        XCTAssertEqual(FreeboxClient.missingPorts(in: disabled, lanIP: "192.168.1.187", offset: 40_000), ["TCP 49295"])
    }

    func testEverySharedAddressSliceGetsUsablePorts() throws {
        for range in [[1, 65535], [1, 16383], [16384, 32767], [32768, 49151], [49152, 65535]] {
            let offset = try XCTUnwrap(FreeboxClient.portOffset(range: range), "\(range)")
            for item in RemoteAccessHelper.ps4Ports {
                let wan = FreeboxClient.wanPort(item.port, offset: offset)
                XCTAssertTrue((range[0]...range[1]).contains(wan), "\(range): \(wan)")
            }
        }
    }

    func testLocalAddressWinsOverThePublicOne() {
        func beacon(_ ip: String, age: TimeInterval = 0) -> DSDiscoveredBeacon {
            DSDiscoveredBeacon(state: .standby, hostAddress: ip, systemVersion: "", discoveryProtocolVersion: "00020020",
                               hostName: "PS4", hostType: "PS4", hostID: "a", runningAppName: "", lastSeenAt: Date().addingTimeInterval(-age))
        }
        XCTAssertTrue(DSConsoleBeaconScanner.keepsKnownBeacon(beacon("192.168.1.2"), over: "203.0.113.5"))
        XCTAssertFalse(DSConsoleBeaconScanner.keepsKnownBeacon(beacon("192.168.1.2", age: 20), over: "203.0.113.5"), "left home")
        XCTAssertFalse(DSConsoleBeaconScanner.keepsKnownBeacon(beacon("203.0.113.5"), over: "192.168.1.2"), "back home")
        XCTAssertFalse(DSConsoleBeaconScanner.keepsKnownBeacon(nil, over: "203.0.113.5"))
    }

    func testConsoleGoingToSleepIsStillAtHome() {
        let seen = AppState.LocalSighting(host: "192.168.1.187", network: "home")
        XCTAssertTrue(seen.isCurrent(network: "home"))
        XCTAssertFalse(seen.isCurrent(network: "phone hotspot"))
        XCTAssertFalse(AppState.LocalSighting(host: "192.168.1.187", network: nil).isCurrent(network: nil), "unknown network")
    }

    func testPairingSearchCoversTheLocalNetwork() {
        let me: UInt32 = 0xC0A8_0141 // 192.168.1.65
        let home = DSConsoleBeaconScanner.hosts(address: me, mask: 0xFFFF_FF00)
        XCTAssertEqual(home.count, 253)
        XCTAssertTrue(home.contains(0xC0A8_01BB)) // 192.168.1.187
        XCTAssertFalse(home.contains(me))
        XCTAssertEqual(DSConsoleBeaconScanner.hosts(address: me, mask: 0xFFFF_0000).count, 253, "large network: neighbours only")
        XCTAssertEqual(DSConsoleBeaconScanner.hosts(address: me, mask: 0xFFFF_FFFF), [])
    }

    func testConsoleAlreadyOnIsNotWoken() {
        typealias Answer = AppState.HostAnswer
        let home = "192.168.1.2", box = "203.0.113.5"
        XCTAssertEqual(AppState.awakeHost(in: [Answer(host: home, state: .ready), Answer(host: box, state: .ready)]), home, "local first")
        XCTAssertEqual(AppState.awakeHost(in: [Answer(host: home, state: nil), Answer(host: box, state: .ready)]), box,
                       "the Wi-Fi hides the console but the box reaches it")
        XCTAssertNil(AppState.awakeHost(in: [Answer(host: home, state: .standby), Answer(host: box, state: nil)]))
    }

    func testConnectionProbe() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9295).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        XCTAssertFalse(DSConsoleBeaconScanner.acceptsConnections(hostAddress: "127.0.0.1"), "closed: rest mode")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try XCTSkipIf(bound != 0 || listen(fd, 1) != 0, "port 9295 in use")
        XCTAssertTrue(DSConsoleBeaconScanner.acceptsConnections(hostAddress: "127.0.0.1"), "open: on")
    }

    func testControlChannelRetriesARefusedConnection() throws {
        let port: UInt16 = 49_871
        XCTAssertThrowsError(try DSControlChannel.openSocket(host: "127.0.0.1", port: port, retryUntil: Date()) { false }, "still refused")
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            listen(server, 1)
        }
        let fd = try DSControlChannel.openSocket(host: "127.0.0.1", port: port, retryUntil: Date().addingTimeInterval(5)) { false }
        close(fd)
    }

    func testWaitsForAConsoleThatIsStarting() {
        XCTAssertGreaterThan(AppState.wakeTimeout(starting: true), 75, "a PS4 was measured ready after about 60 s")
        XCTAssertLessThan(AppState.wakeTimeout(starting: false), 60)
    }

    @MainActor
    func testWakeFailureSaysWhatToDo() {
        XCTAssertTrue(AppState.wakeFailureMessage(.ignored, name: "Salon", isPS5: false)?.contains("PS4") == true)
        XCTAssertTrue(AppState.wakeFailureMessage(.ignored, name: "Salon", isPS5: true)?.contains("PS5") == true)
        XCTAssertNil(AppState.wakeFailureMessage(.awake, name: "Salon", isPS5: false))
        XCTAssertNotEqual(AppState.wakeFailureMessage(.silent, name: "Salon", isPS5: false),
                          AppState.wakeFailureMessage(.ignored, name: "Salon", isPS5: false))
    }
}

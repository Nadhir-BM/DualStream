import Foundation
import CoreWLAN
import Darwin
import DualStreamKit

// MARK: - Measurements

/// Round trips to the console itself, measured with its own discovery service (UDP "SRCH" request, the
/// one DualStream already uses to find consoles). Small packets only: it never loads the network.
public struct ConsoleProbeResult: Equatable, Sendable {
    public var sent: Int
    /// Round trips of the probes that got a reply, in milliseconds, in sending order.
    public var roundTripsMs: [Double]

    public var received: Int { roundTripsMs.count }
    public var lossRatio: Double { sent > 0 ? Double(sent - received) / Double(sent) : 1 }
    public var medianMs: Double? { Self.percentile(roundTripsMs, 0.5) }
    public var p95Ms: Double? { Self.percentile(roundTripsMs, 0.95) }
    /// Mean difference between consecutive round trips (RFC 3550 style jitter).
    public var jitterMs: Double? {
        guard roundTripsMs.count >= 2 else { return nil }
        var sum = 0.0
        for i in 1..<roundTripsMs.count { sum += abs(roundTripsMs[i] - roundTripsMs[i - 1]) }
        return sum / Double(roundTripsMs.count - 1)
    }
    /// Enough replies for the figures to mean something.
    public var isReliable: Bool { sent >= 10 && received >= 8 }

    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[index]
    }
}

/// The Mac's own link to the network, as macOS reports it (not a throughput measurement).
public struct LocalLinkInfo: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case ethernet, wifi, other }
    public var kind: Kind
    public var interfaceName: String
    /// Negotiated link rate in Mbit/s (Wi-Fi transmit rate, or Ethernet link speed); nil if unknown.
    public var linkRateMbps: Double?
    /// Wi-Fi only.
    public var rssiDBm: Int?
    public var noiseDBm: Int?
    public var band: String?
}

/// Internet capacity of the Mac, measured by macOS's own `networkQuality` tool (Apple test servers).
public struct InternetQualityResult: Equatable, Sendable {
    public var downloadMbps: Double
    public var uploadMbps: Double
    /// Idle round trip to the test server.
    public var baseRTTMs: Double?
    /// Round trips per minute under load (Apple's responsiveness metric).
    public var responsivenessRPM: Double?
}

public struct ConnectionTestReport: Equatable, Sendable {
    public var consoleName: String
    public var isPS5: Bool
    public var overInternet: Bool
    public var link: LocalLinkInfo?
    public var console: ConsoleProbeResult?
    public var internet: InternetQualityResult?
    public var recommendation: StreamRecommendation?
    public var date = Date()
}

// MARK: - Recommendation

/// Settings suggested from a test. Never applied without the user's approval.
public struct StreamRecommendation: Equatable, Sendable {
    public enum Tier: Int, Comparable, Sendable {
        case limited, medium, good, excellent
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        public var label: String {
            switch self {
            case .limited: return L("Connexion limitée")
            case .medium: return L("Connexion moyenne")
            case .good: return L("Bonne connexion")
            case .excellent: return L("Excellente connexion")
            }
        }
    }

    public var tier: Tier
    public var resolution: DSResolutionPreset
    public var frameRate: DSFrameRatePreset
    public var bitrateKbps: Int
    /// What limited the recommendation, in plain words.
    public var reasons: [String]
    /// The Mac's own Wi-Fi is what holds the game back: moving closer to the router helps.
    public var weakWiFi = false

    /// The answer in one line, before any figure.
    public var headline: String {
        if weakWiFi && tier <= .medium { return L("Wi-Fi trop faible : rapprochez-vous de la box") }
        let picture = "\(resolutionName) \(frameRate.displayName)"
        return tier == .limited ? L("Connexion instable : %@ conseillé", picture) : L("%@ conseillé", picture)
    }

    public var summary: String {
        L("Votre connexion devrait tenir du %@ %@ à %ld Mb/s.", resolutionName, frameRate.displayName, bitrateKbps / 1000)
    }

    public var resolutionName: String { "\(resolution.dimensions.height)p" }

    /// True when these settings differ enough from `profile` to be worth proposing: less than it asks for,
    /// or a clearly higher bitrate the connection can carry (applying never raises the resolution or FPS).
    public func differs(from profile: DSVideoEncodingProfile) -> Bool {
        isBelow(profile) || Double(bitrateKbps) > Double(profile.bitrateKbps) * 1.15
    }

    /// True when these settings ask the console for less than `profile` (lower resolution, FPS or bitrate).
    public func isBelow(_ profile: DSVideoEncodingProfile) -> Bool {
        resolution.rawValue < profile.resolution.rawValue
            || frameRate.rawValue < profile.frameRate.rawValue
            || Double(bitrateKbps) < Double(profile.bitrateKbps) * 0.85
    }
}

public enum StreamRecommender {
    /// - Parameters:
    ///   - link: the Mac's link (Wi-Fi rate and signal, or Ethernet).
    ///   - console: round trips to the console (local network only).
    ///   - internet: the Mac's Internet capacity (Internet play only).
    /// - Returns: nil when the measurements are not reliable enough to recommend anything.
    public static func recommend(isPS5: Bool, overInternet: Bool, link: LocalLinkInfo?,
                                 console: ConsoleProbeResult?, internet: InternetQualityResult?) -> StreamRecommendation? {
        var reasons: [String] = []
        var weakWiFi = false
        let maxKbps = isPS5 ? 40_000 : 25_000
        var capacityKbps = Double(maxKbps)

        if overInternet {
            // The console's own upload is not measurable from here: keep a wide margin on the Mac's download.
            guard let internet, internet.downloadMbps > 0 else { return nil }
            capacityKbps = min(capacityKbps, internet.downloadMbps * 1000 * 0.5)
            reasons.append(L("DualStream ne peut pas mesurer d'ici le débit d'envoi de la box de la console. Il garde donc une marge."))
            if let rtt = internet.baseRTTMs, rtt > 60 {
                capacityKbps *= 0.8
                reasons.append(L("Internet met du temps à répondre (%.0f ms).", rtt))
            }
        } else {
            guard let console, console.isReliable else { return nil }
            if let link, link.kind == .wifi {
                if let rate = link.linkRateMbps, rate > 0 {
                    // Real Wi-Fi throughput is about half the link rate, and the console's own link is unknown.
                    capacityKbps = min(capacityKbps, rate * 1000 * 0.3)
                    if rate < 150 { weakWiFi = true; reasons.append(L("La liaison Wi-Fi est lente (%.0f Mb/s).", rate)) }
                }
                if let rssi = link.rssiDBm, rssi < -70 {
                    weakWiFi = true
                    capacityKbps *= 0.6
                    reasons.append(L("Signal Wi-Fi faible (%ld dBm).", rssi))
                }
            }
        }

        if let console {
            let loss = console.lossRatio
            if loss > 0.10 {
                capacityKbps *= 0.4
                reasons.append(L("Beaucoup de données se perdent vers la console (%.0f %%).", loss * 100))
            } else if loss > 0.02 {
                capacityKbps *= 0.7
                reasons.append(L("Quelques données se perdent vers la console (%.0f %%).", loss * 100))
            }
            if let jitter = console.jitterMs, jitter > 15 {
                capacityKbps *= 0.6
                reasons.append(L("Latence très irrégulière (gigue %.0f ms).", jitter))
            } else if let jitter = console.jitterMs, jitter > 6 {
                capacityKbps *= 0.8
                reasons.append(L("Latence un peu irrégulière (gigue %.0f ms).", jitter))
            }
        }

        let choices = isPS5 ? SettingsStore.StoredPreferences.ps5BitrateChoices : SettingsStore.StoredPreferences.ps4BitrateChoices
        let bitrate = choices.last { Double($0) <= capacityKbps } ?? choices[0]

        let resolution: DSResolutionPreset
        switch bitrate {
        case 10_000...: resolution = .p1080
        case 6_000..<10_000: resolution = .p720
        default: resolution = .p540
        }
        let jitter = console?.jitterMs ?? 0
        let unstable = jitter > 15 || (console?.lossRatio ?? 0) > 0.05
        let frameRate: DSFrameRatePreset = (bitrate < 6_000 || unstable) ? .fps30 : .fps60

        let tier: StreamRecommendation.Tier
        switch bitrate {
        case 25_000...: tier = .excellent
        case 15_000..<25_000: tier = .good
        case 8_000..<15_000: tier = .medium
        default: tier = .limited
        }
        if reasons.isEmpty { reasons.append(L("Aucune limite détectée.")) }
        return StreamRecommendation(tier: tier, resolution: resolution, frameRate: frameRate, bitrateKbps: bitrate, reasons: reasons, weakWiFi: weakWiFi)
    }
}

// MARK: - Measuring

public enum ConnectionQualityTester {
    static let ps5Port: UInt16 = 9302
    static let ps4Port: UInt16 = 987
    static let ps5Version = "00030010"
    static let ps4Version = "00020020"

    /// Sends `count` discovery requests to the console, one at a time, and times each reply.
    /// Blocking: call off the main thread. About `count × interval` seconds (≈ 2 s by default).
    public static func probeConsole(host: String, isPS5: Bool, count: Int = 20,
                                    interval: TimeInterval = 0.1, timeout: TimeInterval = 0.4) -> ConsoleProbeResult? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = (isPS5 ? ps5Port : ps4Port).bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let request = Array("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(isPS5 ? ps5Version : ps4Version)\n".utf8) + [0]
        var buffer = [UInt8](repeating: 0, count: 2048)
        var rtts: [Double] = []

        func drain() {
            while recv(fd, &buffer, buffer.count, 0) > 0 {}
        }

        for _ in 0..<count {
            drain() // a late reply to the previous request must not be timed as this one
            let start = DispatchTime.now().uptimeNanoseconds
            let sent = request.withUnsafeBytes { raw in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, request.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent > 0 {
                let deadline = start + UInt64(timeout * 1e9)
                waiting: while true {
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now < deadline else { break }
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let rc = poll(&pfd, 1, Int32((deadline - now) / 1_000_000) + 1)
                    guard rc > 0 else { break }
                    var from = sockaddr_in()
                    var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLen)
                        }
                    }
                    let arrived = DispatchTime.now().uptimeNanoseconds
                    // Only a discovery reply ("HTTP/1.1 200" or "620") from the console itself counts.
                    if n > 8, from.sin_addr.s_addr == addr.sin_addr.s_addr,
                       buffer[0] == UInt8(ascii: "H"), buffer[1] == UInt8(ascii: "T") {
                        rtts.append(Double(arrived - start) / 1e6)
                        break waiting
                    }
                }
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if elapsed < interval { usleep(useconds_t((interval - elapsed) * 1e6)) }
        }
        return ConsoleProbeResult(sent: count, roundTripsMs: rtts)
    }

    /// The Mac's link used to reach `host` (or the default route when nil).
    public static func linkInfo(toward host: String?) -> LocalLinkInfo? {
        guard let name = interfaceName(toward: host ?? "1.1.1.1") else { return nil }
        if let wifi = CWWiFiClient.shared().interface(withName: name), wifi.powerOn(), wifi.wlanChannel() != nil {
            let band: String?
            switch wifi.wlanChannel()?.channelBand {
            case .band2GHz: band = "2,4 GHz"
            case .band5GHz: band = "5 GHz"
            case .band6GHz: band = "6 GHz"
            default: band = nil
            }
            let rate = wifi.transmitRate()
            return LocalLinkInfo(kind: .wifi, interfaceName: name, linkRateMbps: rate > 0 ? rate : nil,
                                 rssiDBm: wifi.rssiValue() != 0 ? wifi.rssiValue() : nil,
                                 noiseDBm: wifi.noiseMeasurement() != 0 ? wifi.noiseMeasurement() : nil, band: band)
        }
        let speed = interfaceBaudrate(name).map { Double($0) / 1_000_000 }
        let kind: LocalLinkInfo.Kind = name.hasPrefix("en") ? .ethernet : .other
        return LocalLinkInfo(kind: kind, interfaceName: name, linkRateMbps: speed.flatMap { $0 > 0 ? $0 : nil },
                             rssiDBm: nil, noiseDBm: nil, band: nil)
    }

    /// Interface the system routes `host` through (UDP connect + getsockname: no packet is sent).
    static func interfaceName(toward host: String) -> String? {
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = UInt16(9).bigEndian
        guard inet_pton(AF_INET, host, &dest.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let connected = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard ok == 0 else { return nil }

        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            if let a = entry.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
                let match = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr == local.sin_addr.s_addr }
                if match { return String(cString: entry.pointee.ifa_name) }
            }
            cursor = entry.pointee.ifa_next
        }
        return nil
    }

    /// Link speed macOS reports for an interface (bit/s), from its link-layer statistics.
    static func interfaceBaudrate(_ name: String) -> UInt64? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            if String(cString: entry.pointee.ifa_name) == name,
               let a = entry.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_LINK),
               let data = entry.pointee.ifa_data {
                return UInt64(data.assumingMemoryBound(to: if_data.self).pointee.ifi_baudrate)
            }
            cursor = entry.pointee.ifa_next
        }
        return nil
    }

    /// Runs macOS's `networkQuality` (download and upload in parallel, `seconds` at most).
    /// It saturates the Internet link while it runs: never call it during a stream.
    public static func measureInternet(seconds: Int = 8) async -> InternetQualityResult? {
        let tool = URL(fileURLWithPath: "/usr/bin/networkQuality")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { return nil }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = tool
            process.arguments = ["-c", "-M", String(seconds)]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: parseNetworkQuality(data))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    static func parseNetworkQuality(_ data: Data) -> InternetQualityResult? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dl = (json["dl_throughput"] as? NSNumber)?.doubleValue,
              let ul = (json["ul_throughput"] as? NSNumber)?.doubleValue,
              dl > 0 || ul > 0 else { return nil }
        return InternetQualityResult(downloadMbps: dl / 1_000_000, uploadMbps: ul / 1_000_000,
                                     baseRTTMs: (json["base_rtt"] as? NSNumber)?.doubleValue,
                                     responsivenessRPM: (json["responsiveness"] as? NSNumber)?.doubleValue)
    }
}

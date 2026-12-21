import Foundation
import Darwin
import Security

// MARK: - Lightweight Wire HTTP-Like Header Parser

internal struct DSWireHTTPMessage {
    var statusCode: Int
    var headers: [String: String]

    static func parseResponse(from data: Data) -> DSWireHTTPMessage? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return nil }

        var dict: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIdx].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            dict[key] = val
        }
        return DSWireHTTPMessage(statusCode: code, headers: dict)
    }

    static func parseKeyValueLines(from data: Data) -> [String: String] {
        let cleanData = data.prefix(while: { $0 != 0 })
        guard let text = String(data: cleanData, encoding: .utf8) ?? String(data: cleanData, encoding: .isoLatin1) else {
            return [:]
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var dict: [String: String] = [:]
        for line in normalized.split(separator: "\n") {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIdx].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            dict[key] = val
        }
        return dict
    }

    func value(caseInsensitive key: String) -> String? {
        if let exact = headers[key] { return exact }
        let lower = key.lowercased()
        return headers.first(where: { $0.key.lowercased() == lower })?.value
    }
}

// MARK: - LAN Console Beacon Scanner & Wake-on-LAN Sender (UDP 987 & 9302)

public final class DSConsoleBeaconScanner: @unchecked Sendable {
    static let ps4Port: UInt16 = 987
    static let ps5Port: UInt16 = 9302
    static let ps4DiscoveryVersion = "00020020"
    static let ps5DiscoveryVersion = "00030010"

    private let lock = DSUnfairLock()
    private var socketFD: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var running = false
    private var scanThread: Thread?
    private let scanExitSemaphore = DispatchSemaphore(value: 0)
    private var beaconsByID: [String: DSDiscoveredBeacon] = [:]
    private var manualEndpoints: [String] = []
    private var sweeping = true
    private var lastSweep = Date.distantPast
    private var sweepCount = 0

    public var onBeaconsUpdated: (([DSDiscoveredBeacon]) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func setManualEndpoints(_ endpoints: [String]) {
        lock.withLock {
            manualEndpoints = endpoints
        }
        sendProbeBurst()
    }

    /// Also ask every host of the local network directly: many Wi-Fi networks do not deliver the broadcast search
    /// to the consoles. Turned off once every known console was found, and during a game.
    public func setSweeping(_ on: Bool) {
        lock.withLock { sweeping = on }
    }

    /// Sweeps now (the user is about to play).
    public func sweepNow() {
        lock.withLock { lastSweep = .distantPast; sweepCount = 0; sweeping = true }
        sendProbeBurst()
    }

    /// The Mac joined a network: look for the consoles there as at launch (unless that is already going on).
    public func restartSweep() {
        lock.withLock {
            guard sweepCount >= 6 else { return }
            lastSweep = .distantPast
            sweepCount = 0
        }
    }

    /// At each search for 15 s, every 10 s for a minute, then once a minute: a console that is not here (another
    /// home, a hotel network) must not keep the Mac sending hundreds of packets for hours.
    static func sweepInterval(after count: Int) -> TimeInterval {
        count < 6 ? 2 : (count < 12 ? 10 : 60)
    }

    public func start() {
        let alreadyRunning = lock.withLock { running }
        if alreadyRunning { return }

        var pfds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pfds) == 0 else { return }
        _ = fcntl(pfds[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(pfds[1], F_SETFL, O_NONBLOCK)

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            Darwin.close(pfds[0])
            Darwin.close(pfds[1])
            return
        }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var bound = false
        for candidatePort in (UInt16(9303)...UInt16(9319)) {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidatePort.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                bound = true
                break
            }
        }
        if !bound {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        let thread = Thread { [weak self] in
            self?.scanLoop()
        }
        thread.name = "com.nadhir.dualstream.beacon"
        thread.qualityOfService = .utility

        let started = lock.withLock { () -> Bool in
            if running { return false }
            running = true
            socketFD = fd
            wakePipeReadFD = pfds[0]
            wakePipeWriteFD = pfds[1]
            scanThread = thread
            return true
        }
        if !started {
            Darwin.close(fd)
            Darwin.close(pfds[0])
            Darwin.close(pfds[1])
            return
        }
        thread.start()
    }

    public func stop() {
        let (wasRunning, pipeWrite, activeThread) = lock.withLock { () -> (Bool, Int32, Thread?) in
            let was = running
            running = false
            return (was, wakePipeWriteFD, scanThread)
        }
        guard wasRunning else { return }

        if pipeWrite >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(pipeWrite, &b, 1)
        }

        if let activeThread, Thread.current !== activeThread {
            _ = scanExitSemaphore.wait(timeout: .now() + .milliseconds(120))
        }

        let (sock, readP, writeP) = lock.withLock { () -> (Int32, Int32, Int32) in
            let s = socketFD; socketFD = -1
            let r = wakePipeReadFD; wakePipeReadFD = -1
            let w = wakePipeWriteFD; wakePipeWriteFD = -1
            scanThread = nil
            return (s, r, w)
        }
        if sock >= 0 { Darwin.close(sock) }
        if readP >= 0 { Darwin.close(readP) }
        if writeP >= 0 { Darwin.close(writeP) }
    }

    /// Strips optional `:port` from an IPv4/hostname string while preserving IPv6 literals.
    static func cleanHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
        }
        let colons = trimmed.filter { $0 == ":" }.count
        if colons == 1, let colonIdx = trimmed.firstIndex(of: ":") {
            return String(trimmed[..<colonIdx])
        }
        return trimmed
    }

    /// Asks one console for its state with a direct (unicast) request, without relying on broadcasts, which
    /// some Wi-Fi networks drop. Also works on a public address with forwarded ports. Blocking: call it off
    /// the main thread. Returns nil when the console does not answer.
    public static func queryState(hostAddress: String, isPS5: Bool, timeout: TimeInterval = 1.5) -> DSConsolePowerState? {
        let host = cleanHost(hostAddress)
        guard !host.isEmpty else { return nil }
        let port = DSRemotePortMap.port(isPS5 ? ps5Port : ps4Port, host: host)
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resPtr) == 0, let info = resPtr else { return nil }
        defer { freeaddrinfo(resPtr) }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let version = isPS5 ? ps5DiscoveryVersion : ps4DiscoveryVersion
        let probe = Array("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(version)\n".utf8) + [0]
        var buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = Date().addingTimeInterval(timeout)
        while deadline.timeIntervalSinceNow > 0 {
            _ = probe.withUnsafeBytes {
                Darwin.sendto(fd, $0.baseAddress, probe.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(1, min(500, deadline.timeIntervalSinceNow * 1000)))
            guard Darwin.poll(&pfd, 1, wait) > 0 else { continue }
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard n > 0, let reply = DSWireHTTPMessage.parseResponse(from: Data(buffer.prefix(n))) else { continue }
            switch reply.statusCode {
            case 200: return .ready
            case 620: return .standby
            default: return .unknown
            }
        }
        return nil
    }

    /// True when the console accepts Remote Play connections (TCP 9295, or its forwarded port): it is then on.
    /// In rest mode this port is closed. A PS4 does not answer state requests coming from outside its network,
    /// so this is the only way to know through a public address. Blocking: call it off the main thread.
    public static func acceptsConnections(hostAddress: String, timeout: TimeInterval = 1.5) -> Bool {
        let host = cleanHost(hostAddress)
        guard !host.isEmpty else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(DSRemotePortMap.port(9295, host: host)), &hints, &resPtr) == 0, let info = resPtr else { return false }
        defer { freeaddrinfo(resPtr) }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 else { return false }
        return err == 0
    }

    /// RFC 1918 / link-local IPv4 address.
    static func isPrivateIPv4(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1]))
            || (p[0] == 169 && p[1] == 254)
    }

    /// The saved public address of a console is probed too. At home, a box that loops the request back makes the
    /// same console answer twice: the local address must win, or the stream would go through the box's public side.
    static func keepsKnownBeacon(_ known: DSDiscoveredBeacon?, over sourceIP: String, now: Date = Date()) -> Bool {
        guard let known, known.hostAddress != sourceIP else { return false }
        return isPrivateIPv4(known.hostAddress) && !isPrivateIPv4(sourceIP)
            && now.timeIntervalSince(known.lastSeenAt) < 12
    }

    /// Sends UDP WAKEUP datagram to bring a paired PS4 or PS5 out of Rest Mode.
    public static func sendWakeupSignal(
        hostAddress: String,
        registKey: Data,
        isPS5: Bool
    ) throws {
        let asciiBytes = registKey.prefix(while: { $0 != 0 })
        guard let hexStr = String(data: asciiBytes, encoding: .utf8),
              !hexStr.isEmpty,
              hexStr.count <= 8,
              let credential = UInt64(hexStr, radix: 16) else {
            throw DualStreamError.pairingFailed("Clé de réveil console invalide")
        }

        let cleanedHost = cleanHost(hostAddress)
        let protoVer = isPS5 ? ps5DiscoveryVersion : ps4DiscoveryVersion
        let basePort = isPS5 ? ps5Port : ps4Port
        let targetPort = DSRemotePortMap.port(basePort, host: cleanedHost)
        let message = "WAKEUP * HTTP/1.1\n"
            + "client-type:vr\n"
            + "auth-type:R\n"
            + "model:w\n"
            + "app-type:r\n"
            + "user-credential:\(credential)\n"
            + "device-discovery-protocol-version:\(protoVer)\n"

        var payload = Array(message.utf8)
        payload.append(0)

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(cleanedHost, String(targetPort), &hints, &resPtr) == 0,
              let info = resPtr else {
            throw DualStreamError.networkFailure(DSLf("Adresse hôte introuvable pour le réveil (%@)", cleanedHost))
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure("Impossible d'ouvrir le socket Wake-on-LAN")
        }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Also include LAN subnet broadcast targets on IPv4 so sleeping consoles with expired ARP entries wake up.
        var broadcastAddrs: [sockaddr_in] = []
        if info.pointee.ai_family == AF_INET && targetPort == basePort {
            var bcastHosts = localBroadcastAddresses()
            if !bcastHosts.contains("255.255.255.255") {
                bcastHosts.append("255.255.255.255")
            }
            for bh in bcastHosts {
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                sin.sin_port = basePort.bigEndian
                if inet_pton(AF_INET, bh, &sin.sin_addr) == 1 {
                    broadcastAddrs.append(sin)
                }
            }
        }

        for _ in 0..<3 {
            _ = payload.withUnsafeBytes { raw in
                Darwin.sendto(fd, raw.baseAddress, payload.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
            }
            for var bcast in broadcastAddrs {
                _ = payload.withUnsafeBytes { raw in
                    withUnsafePointer(to: &bcast) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.sendto(fd, raw.baseAddress, payload.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
            usleep(35_000)
        }
    }

    private func scanLoop() {
        defer { scanExitSemaphore.signal() }
        var lastProbeNs: UInt64 = 0
        var rxBuf = [UInt8](repeating: 0, count: 2048)

        while true {
            let (isRun, sock, pipeFD) = lock.withLock { (running, socketFD, wakePipeReadFD) }
            if !isRun || sock < 0 { break }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastProbeNs == 0 || (nowNs >= lastProbeNs && nowNs - lastProbeNs >= 2_500_000_000) {
                sendProbeBurst()
                pruneExpiredBeacons()
                lastProbeNs = nowNs
            }

            var pfds = (
                pollfd(fd: sock, events: Int16(POLLIN), revents: 0),
                pollfd(fd: pipeFD, events: Int16(POLLIN), revents: 0)
            )
            let nfds: nfds_t = pipeFD >= 0 ? 2 : 1
            let rc = withUnsafeMutableBytes(of: &pfds) { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.poll(base.assumingMemoryBound(to: pollfd.self), nfds, 600)
            }
            if rc <= 0 { continue }
            if pipeFD >= 0 && (pfds.1.revents & Int16(POLLIN)) != 0 { break }
            if (pfds.0.revents & Int16(POLLNVAL)) != 0 { break }

            if (pfds.0.revents & Int16(POLLIN)) != 0 {
                let activeSock = lock.withLock { running ? socketFD : -1 }
                guard activeSock >= 0 else { break }

                var senderStorage = sockaddr_storage()
                var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = rxBuf.withUnsafeMutableBytes { bufRaw in
                    withUnsafeMutablePointer(to: &senderStorage) { saPtr in
                        saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(activeSock, bufRaw.baseAddress, bufRaw.count, 0, sa, &senderLen)
                        }
                    }
                }
                if n > 0 {
                    let senderIP = Self.ipString(from: &senderStorage)
                    if !senderIP.isEmpty {
                        parseBeaconResponse(Data(rxBuf.prefix(n)), sourceIP: senderIP)
                    }
                }
            }
        }
    }

    private func sendProbeBurst() {
        let (fd, extras) = lock.withLock { (running ? socketFD : -1, manualEndpoints) }
        guard fd >= 0 else { return }

        var targets = Self.localBroadcastAddresses()
        if !targets.contains("255.255.255.255") {
            targets.append("255.255.255.255")
        }
        for raw in extras {
            let cleaned = Self.cleanHost(raw)
            if !cleaned.isEmpty && !targets.contains(cleaned) {
                targets.append(cleaned)
            }
        }

        let ps5Probe = Array(("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(Self.ps5DiscoveryVersion)\n").utf8) + [0]
        let ps4Probe = Array(("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(Self.ps4DiscoveryVersion)\n").utf8) + [0]

        for host in targets {
            sendUDP(fd: fd, host: host, port: DSRemotePortMap.port(Self.ps5Port, host: host), bytes: ps5Probe)
            sendUDP(fd: fd, host: host, port: DSRemotePortMap.port(Self.ps4Port, host: host), bytes: ps4Probe)
        }

        let sweep = lock.withLock { () -> Bool in
            guard sweeping, Date().timeIntervalSince(lastSweep) >= Self.sweepInterval(after: sweepCount) else { return false }
            lastSweep = Date()
            sweepCount += 1
            return true
        }
        guard sweep else { return }
        for host in Self.localNetworkHosts() {
            let text = "\(host >> 24).\(host >> 16 & 255).\(host >> 8 & 255).\(host & 255)"
            sendUDP(fd: fd, host: text, port: Self.ps5Port, bytes: ps5Probe)
            sendUDP(fd: fd, host: text, port: Self.ps4Port, bytes: ps4Probe)
        }
    }

    private func sendUDP(fd: Int32, host: String, port: UInt16, bytes: [UInt8]) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) == 1 {
            let activeFD = lock.withLock { running ? socketFD : -1 }
            guard activeFD == fd else { return }
            _ = bytes.withUnsafeBytes { raw in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(activeFD, raw.baseAddress, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            return
        }

        // DNS hostname fallback (e.g. DDNS or .local) for manual endpoints
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resPtr) == 0, let info = resPtr else { return }
        defer { freeaddrinfo(resPtr) }

        let activeFD = lock.withLock { running ? socketFD : -1 }
        guard activeFD == fd else { return }
        _ = bytes.withUnsafeBytes { raw in
            Darwin.sendto(activeFD, raw.baseAddress, bytes.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
        }
    }

    private func parseBeaconResponse(_ data: Data, sourceIP: String) {
        guard let parsed = DSWireHTTPMessage.parseResponse(from: data) else { return }
        let power: DSConsolePowerState
        switch parsed.statusCode {
        case 200: power = .ready
        case 620: power = .standby
        default: power = .unknown
        }

        let sysVer = parsed.value(caseInsensitive: "system-version") ?? ""
        let discVer = parsed.value(caseInsensitive: "device-discovery-protocol-version") ?? ""
        let hostName = parsed.value(caseInsensitive: "host-name") ?? "PlayStation"
        let hostType = parsed.value(caseInsensitive: "host-type") ?? ""
        let hostID = (parsed.value(caseInsensitive: "host-id") ?? "").lowercased()
        let appName = parsed.value(caseInsensitive: "running-app-name") ?? ""
        let appTitleID = parsed.value(caseInsensitive: "running-app-titleid") ?? ""

        let beacon = DSDiscoveredBeacon(
            state: power,
            hostAddress: sourceIP,
            systemVersion: sysVer,
            discoveryProtocolVersion: discVer,
            hostName: hostName,
            hostType: hostType,
            hostID: hostID,
            runningAppName: appName,
            runningAppTitleID: appTitleID,
            lastSeenAt: Date()
        )

        let snapshot: [DSDiscoveredBeacon] = lock.withLock {
            if !Self.keepsKnownBeacon(beaconsByID[beacon.id], over: sourceIP) {
                beaconsByID[beacon.id] = beacon
            }
            return Array(beaconsByID.values).sorted { $0.hostName < $1.hostName }
        }

        onBeaconsUpdated?(snapshot)
    }

    private func pruneExpiredBeacons() {
        let now = Date()
        let snapshot: [DSDiscoveredBeacon]? = lock.withLock {
            var changed = false
            for (k, v) in beaconsByID where now.timeIntervalSince(v.lastSeenAt) > 12.0 {
                beaconsByID.removeValue(forKey: k)
                changed = true
            }
            return changed ? Array(beaconsByID.values).sorted { $0.hostName < $1.hostName } : nil
        }

        if let snapshot {
            onBeaconsUpdated?(snapshot)
        }
    }

    static func ipString(from storage: inout sockaddr_storage) -> String {
        var cbuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if storage.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    guard inet_ntop(AF_INET, &a, &cbuf, socklen_t(cbuf.count)) != nil else { return "" }
                    return String(cString: cbuf)
                }
            }
        } else if storage.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var a = sin6.pointee.sin6_addr
                    guard inet_ntop(AF_INET6, &a, &cbuf, socklen_t(cbuf.count)) != nil else { return "" }
                    return String(cString: cbuf)
                }
            }
        }
        return ""
    }

    /// Every host address of a subnet (host byte order), at most the 254 around `address` on large networks.
    static func hosts(address: UInt32, mask: UInt32) -> [UInt32] {
        let mask = max(mask, 0xFFFF_FF00)
        guard mask < 0xFFFF_FFFE else { return [] }
        let network = address & mask, last = network | ~mask
        return ((network + 1)..<last).filter { $0 != address }
    }

    /// Other hosts of the private networks this Mac is on (VPN tunnels and the like excluded).
    static func localNetworkHosts() -> [UInt32] {
        var result: [UInt32] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cur = list
        while let iface = cur {
            defer { cur = iface.pointee.ifa_next }
            let flags = Int32(iface.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_BROADCAST) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = iface.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = iface.pointee.ifa_netmask else { continue }
            func value(_ p: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let ip = value(addr)
            let text = "\(ip >> 24).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)"
            guard isPrivateIPv4(text), !text.hasPrefix("169.254.") else { continue }
            for host in hosts(address: ip, mask: value(mask)) where !result.contains(host) { result.append(host) }
        }
        return result
    }

    private static func localBroadcastAddresses() -> [String] {
        var result: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return result }
        defer { freeifaddrs(ifaddrPtr) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = cur {
            let flags = Int32(iface.pointee.ifa_flags)
            if (flags & IFF_UP) != 0,
               (flags & IFF_BROADCAST) != 0,
               (flags & IFF_LOOPBACK) == 0,
               let dst = iface.pointee.ifa_dstaddr,
               dst.pointee.sa_family == sa_family_t(AF_INET) {
                dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count)) != nil {
                        let str = String(cString: buf)
                        if !result.contains(str) {
                            result.append(str)
                        }
                    }
                }
            }
            cur = iface.pointee.ifa_next
        }
        return result
    }
}

// MARK: - Console PIN Pairing Client (UDP 9295 SRC2/SRC3 + TCP 9295 Encrypted Registration)

public enum DSConsolePairingClient {
    private static let pairingPort: UInt16 = 9295
    internal static let modernClientType = "dabfa2ec873de5839bee8d3f4c0239c4282c07c25c6077a2931afcf0adc0d34f"

    /// Human explanation of the RP-Application-Reason codes a console sends back on refusal.
    static func pairingRefusalMessage(reasonHex: String, isPS5: Bool) -> String {
        let console = isPS5 ? "PS5" : "PS4"
        switch reasonHex.lowercased().replacingOccurrences(of: "0x", with: "") {
        case "80108b02":
            return String(format: DSL("La %@ refuse ce compte PSN (code 80108b02). Le profil qui affiche le code PIN sur la console doit être le compte PSN utilisé par DualStream. Ouvrez la session de votre compte sur la console avant de générer le code, ou indiquez l'Account ID du profil de la console dans « Autre compte PSN »."), console)
        case "80108b09":
            return DSL("Code PIN refusé (code 80108b09). Le code expire au bout de quelques minutes : générez-en un nouveau sur la console et saisissez-le aussitôt.")
        case "80108b10":
            return String(format: DSL("La %@ est déjà utilisée en Lecture à distance (code 80108b10). Fermez l'autre session puis réessayez."), console)
        case "80108b11":
            return DSL("Version du système incompatible (code 80108b11). Essayez l'autre choix de « Modèle de console ».")
        default:
            return String(format: DSL("Refusé par la console (code %@). Vérifiez le code PIN à 8 chiffres et le compte PSN."), reasonHex)
        }
    }

    /// Registers this Mac with a PlayStation 4 or PlayStation 5 using the 8-digit PIN displayed on screen.
    public static func pairConsole(
        hostAddress: String,
        broadcast: Bool = false,
        platform: DSConsolePlatform,
        accountIDBytes: Data,       // 8-byte little-endian PSN Account ID
        pinCode: UInt32,
        consolePasscode: String? = nil
    ) async throws -> DSPairedConsole {
        guard accountIDBytes.count == 8 else {
            throw DualStreamError.pairingFailed("Account ID PSN invalide (8 octets attendus)")
        }
        let cleanedHost = DSConsoleBeaconScanner.cleanHost(hostAddress)
        if !broadcast && cleanedHost.isEmpty {
            throw DualStreamError.invalidInput("Veuillez saisir l'adresse IP ou le nom d'hôte de la console.")
        }

        return try await Task.detached(priority: .userInitiated) {
            // 1. Generate random 16-byte seed vector & build 0x1E0 + inner encrypted payload
            var seedBytes = [UInt8](repeating: 0, count: 16)
            if SecRandomCopyBytes(kSecRandomDefault, 16, &seedBytes) != errSecSuccess {
                for i in 0..<16 { seedBytes[i] = UInt8.random(in: 0...255) }
            }
            let seed = Data(seedBytes)

            var outer = [UInt8](repeating: UInt8(ascii: "A"), count: 0x1E0)
            let cipher: DSHandshakeCipher

            if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
                cipher = try DSHandshakeCipher(
                    pairingPlatform: platform,
                    seedVector: seed,
                    offset: 0,
                    pinCode: pinCode
                )
                let token = try DSHandshakeCipher.computeSessionToken(
                    platform: platform,
                    offset: 0,
                    seedVector: seed
                )
                for i in 0..<16 { outer[0x11C + i] = token[token.startIndex + i] }
            } else {
                let key0Off = Int(outer[0x18D] & 0x1F)
                let key1Off = Int(outer[0x00] >> 3)
                cipher = try DSHandshakeCipher(
                    pairingPlatform: platform,
                    seedVector: seed,
                    offset: key0Off,
                    pinCode: pinCode
                )
                let token = try DSHandshakeCipher.computeSessionToken(
                    platform: platform,
                    offset: key1Off,
                    seedVector: seed
                )
                for i in 0..<8 {
                    outer[0xC7 + i] = token[token.startIndex + 8 + i]
                    outer[0x191 + i] = token[token.startIndex + i]
                }
            }

            let accountB64 = accountIDBytes.base64EncodedString()
            let clientTypeVal = (platform == .ps4Legacy8 || platform == .ps4Legacy9) ? "Windows" : modernClientType
            let innerPlain = "Client-Type: \(clientTypeVal)\r\nNp-AccountId: \(accountB64)\r\n"
            let innerEncrypted = try cipher.encrypt(counter: 0, data: Data(innerPlain.utf8))

            var bodyData = Data(outer)
            bodyData.append(innerEncrypted)

            // 2. Perform UDP 9295 search (`SRC3\0` for PS5, `SRC2\0` for PS4) -> `RES3` / `RES2`
            let mappedPort = broadcast ? pairingPort : DSRemotePortMap.port(pairingPort, host: cleanedHost)
            let resolvedIP = try performPairingUDPSearch(
                hostAddress: cleanedHost,
                port: mappedPort,
                broadcast: broadcast,
                isPS5: platform.isPS5
            )

            // Mandatory 100 ms settle window so console opens TCP 9295 registration listener
            usleep(100_000)

            // 3. Connect TCP 9295 (or shifted port) and send registration POST request
            let regPath: String
            if platform.isPS5 {
                regPath = "/sie/ps5/rp/sess/rgst"
            } else if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
                regPath = "/sce/rp/regist"
            } else {
                regPath = "/sie/ps4/rp/sess/rgst"
            }

            var httpHead = "POST \(regPath) HTTP/1.1\r\n HTTP/1.1\r\n"
                + "HOST: 10.0.2.15\r\n"
                + "User-Agent: remoteplay Windows\r\n"
                + "Connection: close\r\n"
                + "Content-Length: \(bodyData.count)\r\n"
            if let rpVer = platform.rpVersionHeader, platform != .ps4Legacy8 {
                httpHead += "RP-Version: \(rpVer)\r\n"
            }
            httpHead += "\r\n"

            var fullRequest = Data(httpHead.utf8)
            fullRequest.append(bodyData)

            let tcpPort = broadcast ? pairingPort : mappedPort
            let responseData = try sendTCPRequestAndReadAll(
                hostAddress: resolvedIP,
                port: tcpPort,
                request: fullRequest,
                timeoutMs: 5000
            )

            guard let headerEndRange = responseData.range(of: Data("\r\n\r\n".utf8)) else {
                throw DualStreamError.pairingFailed("Réponse HTTP console incomplète")
            }

            let headerSlice = responseData.subdata(in: responseData.startIndex..<headerEndRange.lowerBound)
            guard let httpResp = DSWireHTTPMessage.parseResponse(from: headerSlice) else {
                throw DualStreamError.pairingFailed("En-tête HTTP console illisible")
            }

            if httpResp.statusCode != 200 {
                let reasonHex = httpResp.value(caseInsensitive: "RP-Application-Reason") ?? "\(httpResp.statusCode)"
                throw DualStreamError.pairingFailed(pairingRefusalMessage(reasonHex: reasonHex, isPS5: platform.isPS5))
            }

            let encryptedBody = responseData.subdata(in: headerEndRange.upperBound..<responseData.endIndex)
            guard !encryptedBody.isEmpty else {
                throw DualStreamError.pairingFailed("Corps de réponse d'appairage vide")
            }

            let decryptedBody = try cipher.decrypt(counter: 0, data: encryptedBody)
            let kv = DSWireHTTPMessage.parseKeyValueLines(from: decryptedBody)

            let isPS5 = platform.isPS5
            let regKeyField = isPS5 ? "PS5-RegistKey" : "PS4-RegistKey"
            let macField = isPS5 ? "PS5-Mac" : "PS4-Mac"
            let nickField = isPS5 ? "PS5-Nickname" : "PS4-Nickname"

            guard let regKeyHex = kv[regKeyField],
                  let rawRegKey = Data(hexEncoded: regKeyHex),
                  let rpKeyHex = kv["RP-Key"],
                  let morningKey = Data(hexEncoded: rpKeyHex),
                  morningKey.count == 16,
                  let macHex = kv[macField],
                  let macBytes = Data(hexEncoded: macHex),
                  macBytes.count == 6 else {
                throw DualStreamError.pairingFailed("Clés d'appairage manquantes dans la réponse déchiffrée")
            }

            var paddedRegKey = Data(count: 16)
            let copyCount = min(rawRegKey.count, 16)
            paddedRegKey.replaceSubrange(0..<copyCount, with: rawRegKey.prefix(copyCount))

            let nickname = kv[nickField] ?? (isPS5 ? "PlayStation 5" : "PlayStation 4")

            return DSPairedConsole(
                platform: isPS5 ? .ps5 : platform,
                serverMAC: macBytes,
                serverNickname: nickname,
                registKey: paddedRegKey,
                morningKey: morningKey,
                consolePasscode: consolePasscode
            )
        }.value
    }

    private static func performPairingUDPSearch(
        hostAddress: String,
        port: UInt16,
        broadcast: Bool,
        isPS5: Bool
    ) throws -> String {
        let probeBytes = Array((isPS5 ? "SRC3" : "SRC2").utf8) + [0]
        let expectedPrefix = Array((isPS5 ? "RES3" : "RES2").utf8)
        let dstHost = broadcast ? "255.255.255.255" : hostAddress

        var hints = addrinfo()
        hints.ai_family = broadcast ? AF_INET : AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(dstHost, String(port), &hints, &resPtr) == 0, let info = resPtr else {
            throw DualStreamError.networkFailure(DSLf("Impossible de résoudre l'adresse : %@", "\(dstHost)"))
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure(DSLf("Impossible d'ouvrir le socket UDP %@", "\(port)"))
        }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if broadcast {
            _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        }

        // Without an address, ask every host of the local network directly too: many Wi-Fi networks do not
        // deliver broadcasts to the consoles.
        let neighbours = broadcast ? DSConsoleBeaconScanner.localNetworkHosts() : []
        var rx = [UInt8](repeating: 0, count: 256)
        // Consoles on a weak Wi-Fi miss requests: insist for about 10 s.
        for _ in 0..<8 {
            _ = probeBytes.withUnsafeBytes { raw in
                Darwin.sendto(fd, raw.baseAddress, probeBytes.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
            }
            for neighbour in neighbours {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr = in_addr(s_addr: neighbour.bigEndian)
                _ = probeBytes.withUnsafeBytes { raw in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.sendto(fd, raw.baseAddress, probeBytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }

            let attemptDeadline = DispatchTime.now().uptimeNanoseconds &+ 1_200_000_000
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < attemptDeadline else { break }
                let leftMs = Int32((attemptDeadline - now) / 1_000_000)
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, max(1, leftMs))
                if rc <= 0 { break }
                guard (pfd.revents & Int16(POLLIN)) != 0 else { continue }

                var senderStorage = sockaddr_storage()
                var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = rx.withUnsafeMutableBytes { bufRaw in
                    withUnsafeMutablePointer(to: &senderStorage) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(fd, bufRaw.baseAddress, bufRaw.count, 0, sa, &senderLen)
                        }
                    }
                }
                guard n >= expectedPrefix.count,
                      Array(rx.prefix(expectedPrefix.count)) == expectedPrefix else {
                    continue
                }
                let senderIP = DSConsoleBeaconScanner.ipString(from: &senderStorage)
                return senderIP.isEmpty ? hostAddress : senderIP
            }
        }

        throw DualStreamError.pairingFailed(
            DSLf("Aucune réponse sur le port %@. Gardez l'écran « Associer un périphérique » ouvert sur votre PlayStation.", "\(port)")
        )
    }

    internal static func sendTCPRequestAndReadAll(
        hostAddress: String,
        port: UInt16,
        request: Data,
        timeoutMs: Int32
    ) throws -> Data {
        let cleanedHost = DSConsoleBeaconScanner.cleanHost(hostAddress)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(cleanedHost, String(port), &hints, &resPtr) == 0,
              let info = resPtr else {
            throw DualStreamError.networkFailure(DSLf("Impossible de résoudre %@:%@", cleanedHost, "\(port)"))
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure("Impossible de créer le socket TCP")
        }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let connRes = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if connRes < 0 && errno != EINPROGRESS {
            if errno == ECONNREFUSED {
                throw DualStreamError.connectionRefused(DSLf("Connexion TCP refusée par %@:%@", cleanedHost, "\(port)"))
            }
            throw DualStreamError.networkFailure(DSLf("Échec connexion TCP (%@) vers %@:%@", "\(errno)", cleanedHost, "\(port)"))
        }

        var wpfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&wpfd, 1, timeoutMs) > 0, (wpfd.revents & Int16(POLLOUT)) != 0 else {
            throw DualStreamError.timeout(DSLf("Délai dépassé lors de la connexion TCP à %@:%@", cleanedHost, "\(port)"))
        }

        var soErr: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
        guard soErr == 0 else {
            if soErr == ECONNREFUSED {
                throw DualStreamError.connectionRefused(DSLf("Connexion TCP refusée par %@:%@", cleanedHost, "\(port)"))
            }
            throw DualStreamError.networkFailure(DSLf("Erreur TCP (%@) sur %@:%@", "\(soErr)", cleanedHost, "\(port)"))
        }

        // Switch back to blocking mode with bounded SO_SNDTIMEO / SO_RCVTIMEO
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        let clampedSec = max(1, Int(timeoutMs) / 1000)
        let remUsec = Int32((max(0, Int(timeoutMs)) % 1000) * 1000)
        var tv = timeval(tv_sec: clampedSec, tv_usec: remUsec)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        try request.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sentTotal = 0
            while sentTotal < request.count {
                let s = Darwin.send(fd, base + sentTotal, request.count - sentTotal, 0)
                if s < 0 && errno == EINTR { continue }
                if s <= 0 {
                    throw DualStreamError.networkFailure(DSLf("Échec d'envoi TCP vers %@:%@", cleanedHost, "\(port)"))
                }
                sentTotal += s
            }
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let delimiter = Data("\r\n\r\n".utf8)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(500, Int(timeoutMs))) * 1_000_000

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNs else { break }
            let leftMs = Int32(min(500, max(1, (deadlineNs - now) / 1_000_000)))

            var rpfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = Darwin.poll(&rpfd, 1, leftMs)
            if r < 0 {
                if errno == EINTR { continue }
                break
            }
            if r == 0 {
                // Keep waiting until full Content-Length or EOF or overall timeoutMs expires!
                continue
            }

            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n > 0 {
                response.append(contentsOf: chunk.prefix(n))
                // Console replies are a few KB: stop reading a peer that keeps sending.
                if response.count > 1_048_576 { break }
                if let sepRange = response.range(of: delimiter),
                   let head = DSWireHTTPMessage.parseResponse(from: response.subdata(in: response.startIndex..<sepRange.lowerBound)),
                   let clStr = head.value(caseInsensitive: "Content-Length"),
                   let expectedBody = Int(clStr) {
                    let receivedBody = response.distance(from: sepRange.upperBound, to: response.endIndex)
                    if receivedBody >= expectedBody {
                        break
                    }
                }
            } else if n == 0 {
                break // Clean TCP EOF
            } else if errno != EINTR && errno != EAGAIN {
                break
            }
        }

        return response
    }
}

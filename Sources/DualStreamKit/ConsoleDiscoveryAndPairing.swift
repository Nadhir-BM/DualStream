import Foundation
import Darwin
import os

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
        // Trim trailing null bytes if any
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
    public static let ps4Port: UInt16 = 987
    public static let ps5Port: UInt16 = 9302
    public static let ps4DiscoveryVersion = "00020020"
    public static let ps5DiscoveryVersion = "00030010"

    private var socketFD: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var workerThread: Thread?
    private let lock = DSUnfairLock()
    private var running = false
    private var beaconsByID: [String: DSDiscoveredBeacon] = [:]
    private var manualEndpoints: [String] = []

    public var onBeaconsUpdated: (([DSDiscoveredBeacon]) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func setManualEndpoints(_ endpoints: [String]) {
        lock.lock()
        manualEndpoints = endpoints
        lock.unlock()
        sendProbeBurst()
    }

    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        var pfds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pfds) == 0 else { return }
        wakePipeReadFD = pfds[0]
        wakePipeWriteFD = pfds[1]
        _ = fcntl(wakePipeReadFD, F_SETFL, O_NONBLOCK)
        _ = fcntl(wakePipeWriteFD, F_SETFL, O_NONBLOCK)

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        socketFD = fd

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        // Bind local discovery port in 9303...9319 (fallback ephemeral 0)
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
        workerThread = thread
        thread.start()
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()

        if wasRunning && wakePipeWriteFD >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(wakePipeWriteFD, &b, 1)
        }
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
        }
        if wakePipeReadFD >= 0 {
            Darwin.close(wakePipeReadFD)
            wakePipeReadFD = -1
        }
        if wakePipeWriteFD >= 0 {
            Darwin.close(wakePipeWriteFD)
            wakePipeWriteFD = -1
        }
    }

    public func refreshNow() {
        sendProbeBurst()
    }

    /// Sends UDP WAKEUP datagram to bring a paired PS4 or PS5 out of Rest Mode.
    public static func sendWakeupSignal(
        hostAddress: String,
        registKey: Data,
        isPS5: Bool
    ) throws {
        // RegistKey is stored as ASCII hex characters (up to 8 bytes)
        let asciiBytes = registKey.prefix(while: { $0 != 0 })
        guard let hexStr = String(data: asciiBytes, encoding: .utf8),
              hexStr.count <= 8,
              let credential = UInt64(hexStr, radix: 16) else {
            throw DualStreamError.pairingFailed("Clé de réveil console invalide")
        }

        let protoVer = isPS5 ? ps5DiscoveryVersion : ps4DiscoveryVersion
        let targetPort = DSRemotePortMap.port(isPS5 ? ps5Port : ps4Port, host: hostAddress)
        let message = "WAKEUP * HTTP/1.1\n"
            + "client-type:vr\n"
            + "auth-type:R\n"
            + "model:w\n"
            + "app-type:r\n"
            + "user-credential:\(credential)\n"
            + "device-discovery-protocol-version:\(protoVer)\n"

        var payload = Array(message.utf8)
        payload.append(0) // Null-terminated per wire protocol

        var hints = addrinfo()
        hints.ai_family = hostAddress.contains(":") ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostAddress, String(targetPort), &hints, &resPtr) == 0,
              let info = resPtr else {
            throw DualStreamError.networkFailure("Adresse hôte introuvable pour le réveil")
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure("Impossible d'ouvrir le socket Wake-on-LAN")
        }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))

        // Send 3 wakeup bursts spaced by 35 ms for high Wi-Fi delivery reliability
        for _ in 0..<3 {
            _ = payload.withUnsafeBytes { raw in
                Darwin.sendto(fd, raw.baseAddress, payload.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
            }
            usleep(35_000)
        }
    }

    private func scanLoop() {
        var lastProbeNs: UInt64 = 0
        var rxBuf = [UInt8](repeating: 0, count: 2048)

        while true {
            lock.lock()
            let isRun = running
            lock.unlock()
            if !isRun { break }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs - lastProbeNs >= 2_500_000_000 {
                sendProbeBurst()
                pruneExpiredBeacons()
                lastProbeNs = nowNs
            }

            var pfds = (
                pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakePipeReadFD, events: Int16(POLLIN), revents: 0)
            )
            let rc = withUnsafeMutableBytes(of: &pfds) { raw in
                Darwin.poll(raw.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, 600)
            }
            if rc <= 0 { continue }
            if (pfds.1.revents & Int16(POLLIN)) != 0 { break }

            if (pfds.0.revents & Int16(POLLIN)) != 0 {
                var senderStorage = sockaddr_storage()
                var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = rxBuf.withUnsafeMutableBytes { bufRaw in
                    withUnsafeMutablePointer(to: &senderStorage) { saPtr in
                        saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(socketFD, bufRaw.baseAddress, bufRaw.count, 0, sa, &senderLen)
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
        let fd = socketFD
        guard fd >= 0 else { return }

        lock.lock()
        let extras = manualEndpoints
        lock.unlock()

        var targets = Self.localBroadcastAddresses()
        if !targets.contains("255.255.255.255") {
            targets.append("255.255.255.255")
        }
        targets.append(contentsOf: extras)

        let ps5Probe = Array(("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(Self.ps5DiscoveryVersion)\n").utf8) + [0]
        let ps4Probe = Array(("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:\(Self.ps4DiscoveryVersion)\n").utf8) + [0]

        for host in targets {
            sendUDP(fd: fd, host: host, port: Self.ps5Port, bytes: ps5Probe)
            sendUDP(fd: fd, host: host, port: DSRemotePortMap.port(Self.ps4Port, host: host), bytes: ps4Probe)
        }
    }

    private func sendUDP(fd: Int32, host: String, port: UInt16, bytes: [UInt8]) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return }

        _ = bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(fd, raw.baseAddress, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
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

        let reqPort = UInt16(parsed.value(caseInsensitive: "host-request-port") ?? "997") ?? 997
        let sysVer = parsed.value(caseInsensitive: "system-version") ?? ""
        let discVer = parsed.value(caseInsensitive: "device-discovery-protocol-version") ?? ""
        let hostName = parsed.value(caseInsensitive: "host-name") ?? "PlayStation"
        let hostType = parsed.value(caseInsensitive: "host-type") ?? ""
        let hostID = (parsed.value(caseInsensitive: "host-id") ?? "").lowercased()
        let appID = parsed.value(caseInsensitive: "running-app-titleid") ?? ""
        let appName = parsed.value(caseInsensitive: "running-app-name") ?? ""

        let beacon = DSDiscoveredBeacon(
            state: power,
            requestPort: reqPort,
            hostAddress: sourceIP,
            systemVersion: sysVer,
            discoveryProtocolVersion: discVer,
            hostName: hostName,
            hostType: hostType,
            hostID: hostID,
            runningAppTitleID: appID,
            runningAppName: appName,
            lastSeenAt: Date()
        )

        lock.lock()
        beaconsByID[beacon.id] = beacon
        let snapshot = Array(beaconsByID.values).sorted { $0.hostName < $1.hostName }
        lock.unlock()

        onBeaconsUpdated?(snapshot)
    }

    private func pruneExpiredBeacons() {
        let now = Date()
        var changed = false
        lock.lock()
        for (k, v) in beaconsByID where now.timeIntervalSince(v.lastSeenAt) > 12.0 {
            beaconsByID.removeValue(forKey: k)
            changed = true
        }
        let snapshot = changed ? Array(beaconsByID.values).sorted { $0.hostName < $1.hostName } : []
        lock.unlock()

        if changed {
            onBeaconsUpdated?(snapshot)
        }
    }

    private static func ipString(from storage: inout sockaddr_storage) -> String {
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
    private static let modernClientType = "dabfa2ec873de5839bee8d3f4c0239c4282c07c25c6077a2931afcf0adc0d34f"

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

        return try await Task.detached(priority: .userInitiated) {
            // 1. Generate random 16-byte seed vector (`ambassador`) & build 0x1E0 + inner encrypted payload
            var seed = Data(count: 16)
            _ = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }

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
                for i in 0..<16 { outer[0x11C + i] = token[i] }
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
                    outer[0xC7 + i] = token[8 + i]
                    outer[0x191 + i] = token[i]
                }
            }

            let accountB64 = accountIDBytes.base64EncodedString()
            let clientTypeVal = (platform == .ps4Legacy8 || platform == .ps4Legacy9) ? "Windows" : modernClientType
            let innerPlain = "Client-Type: \(clientTypeVal)\r\nNp-AccountId: \(accountB64)\r\n"
            let innerEncrypted = try cipher.encrypt(counter: 0, data: Data(innerPlain.utf8))

            var bodyData = Data(outer)
            bodyData.append(innerEncrypted)

            // 2. Perform UDP 9295 search (`SRC3\0` for PS5, `SRC2\0` for PS4) -> `RES3` / `RES2`
            let resolvedIP = try performPairingUDPSearch(
                hostAddress: hostAddress,
                broadcast: broadcast,
                isPS5: platform.isPS5
            )

            // Mandatory 100 ms settle window so console opens TCP 9295 registration listener
            usleep(100_000)

            // 3. Connect TCP 9295 and send registration POST request
            let regPath: String
            if platform.isPS5 {
                regPath = "/sie/ps5/rp/sess/rgst"
            } else if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
                regPath = "/sce/rp/regist"
            } else {
                regPath = "/sie/ps4/rp/sess/rgst"
            }

            // Exact wire format required by Sony HTTP parser (including double HTTP/1.1 token)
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

            let responseData = try sendTCPRequestAndReadAll(
                hostAddress: resolvedIP,
                port: pairingPort,
                request: fullRequest,
                timeoutMs: 4000
            )

            guard let headerEndRange = responseData.range(of: Data("\r\n\r\n".utf8)) else {
                throw DualStreamError.pairingFailed("Réponse HTTP console incomplète")
            }

            let headerSlice = responseData.subdata(in: 0..<headerEndRange.lowerBound)
            guard let httpResp = DSWireHTTPMessage.parseResponse(from: headerSlice) else {
                throw DualStreamError.pairingFailed("En-tête HTTP console illisible")
            }

            if httpResp.statusCode != 200 {
                let reasonHex = httpResp.value(caseInsensitive: "RP-Application-Reason") ?? "\(httpResp.statusCode)"
                throw DualStreamError.pairingFailed(pairingRefusalMessage(reasonHex: reasonHex, isPS5: platform.isPS5))
            }

            let encryptedBody = responseData.subdata(in: headerEndRange.upperBound..<responseData.count)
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

            let keyType = UInt32(kv["RP-KeyType"] ?? "0") ?? 0
            let nickname = kv[nickField] ?? (isPS5 ? "PlayStation 5" : "PlayStation 4")
            let apSSID = kv["AP-Ssid"] ?? ""
            let apName = kv["AP-Name"] ?? ""

            return DSPairedConsole(
                platform: isPS5 ? .ps5 : platform,
                serverMAC: macBytes,
                serverNickname: nickname,
                registKey: paddedRegKey,
                morningKey: morningKey,
                keyType: keyType,
                consolePasscode: consolePasscode,
                apSSID: apSSID,
                apName: apName
            )
        }.value
    }

    private static func performPairingUDPSearch(
        hostAddress: String,
        broadcast: Bool,
        isPS5: Bool
    ) throws -> String {
        let probeBytes = Array((isPS5 ? "SRC3" : "SRC2").utf8) + [0]
        let expectedPrefix = Array((isPS5 ? "RES3" : "RES2").utf8)

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure("Impossible d'ouvrir le socket UDP 9295")
        }
        defer { Darwin.close(fd) }

        if broadcast {
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        }

        var targetAddr = sockaddr_in()
        targetAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        targetAddr.sin_family = sa_family_t(AF_INET)
        targetAddr.sin_port = pairingPort.bigEndian
        let dstHost = broadcast ? "255.255.255.255" : hostAddress
        guard inet_pton(AF_INET, dstHost, &targetAddr.sin_addr) == 1 else {
            throw DualStreamError.networkFailure("Adresse IPv4 invalide : \(dstHost)")
        }

        _ = probeBytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &targetAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(fd, raw.baseAddress, probeBytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 3000)
        guard rc > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
            throw DualStreamError.pairingFailed(
                "Aucune réponse sur le port 9295. Gardez l'écran « Associer un périphérique » ouvert sur votre PlayStation."
            )
        }

        var rx = [UInt8](repeating: 0, count: 256)
        var sender = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = rx.withUnsafeMutableBytes { bufRaw in
            withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.recvfrom(fd, bufRaw.baseAddress, bufRaw.count, 0, sa, &senderLen)
                }
            }
        }

        guard n >= expectedPrefix.count,
              Array(rx.prefix(expectedPrefix.count)) == expectedPrefix else {
            throw DualStreamError.pairingFailed("Réponse de recherche d'appairage inattendue")
        }

        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = sender.sin_addr
        guard inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(ipBuf.count)) != nil else {
            return hostAddress
        }
        return String(cString: ipBuf)
    }

    internal static func sendTCPRequestAndReadAll(
        hostAddress: String,
        port: UInt16,
        request: Data,
        timeoutMs: Int32
    ) throws -> Data {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostAddress, String(port), &hints, &resPtr) == 0,
              let info = resPtr else {
            throw DualStreamError.networkFailure("Impossible de résoudre \(hostAddress):\(port)")
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw DualStreamError.networkFailure("Impossible de créer le socket TCP")
        }
        defer { Darwin.close(fd) }

        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let connRes = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if connRes < 0 && errno != EINPROGRESS {
            throw DualStreamError.networkFailure("Connexion TCP refusée par \(hostAddress):\(port)")
        }

        var wpfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&wpfd, 1, timeoutMs) > 0, (wpfd.revents & Int16(POLLOUT)) != 0 else {
            throw DualStreamError.timeout("Délai dépassé lors de la connexion TCP à \(hostAddress):\(port)")
        }

        var soErr: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
        guard soErr == 0 else {
            throw DualStreamError.networkFailure("Erreur TCP (\(soErr)) sur \(hostAddress):\(port)")
        }

        // Switch back to blocking mode with receive timeout
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)

        try request.withUnsafeBytes { raw in
            var sentTotal = 0
            while sentTotal < request.count {
                let s = Darwin.send(fd, raw.baseAddress! + sentTotal, request.count - sentTotal, 0)
                if s <= 0 {
                    throw DualStreamError.networkFailure("Échec d'envoi TCP")
                }
                sentTotal += s
            }
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000

        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            var rpfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = Darwin.poll(&rpfd, 1, 500)
            if r <= 0 {
                if !response.isEmpty { break }
                continue
            }
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n > 0 {
                response.append(contentsOf: chunk.prefix(n))
                if let sepRange = response.range(of: Data("\r\n\r\n".utf8)),
                   let head = DSWireHTTPMessage.parseResponse(from: response.subdata(in: 0..<sepRange.lowerBound)) {
                    let expectedBody = Int(head.value(caseInsensitive: "Content-Length") ?? "0") ?? 0
                    if response.count >= sepRange.upperBound + expectedBody {
                        break
                    }
                }
            } else {
                break
            }
        }

        return response
    }
}

import Foundation
import Darwin
import Security
import DualStreamCrypto

// MARK: - LaunchSpec JSON Builder & Keystream Encryptor

internal enum DSLaunchSpecBuilder {
    static func buildEncryptedBase64(
        platform: DSConsolePlatform,
        videoProfile: DSVideoEncodingProfile,
        mtu: UInt32,
        rttMicroseconds: UInt64,
        handshakeKey: Data,
        handshakeCipher: DSHandshakeCipher
    ) throws -> String {
        let handshakeB64 = handshakeKey.prefix(16).base64EncodedString()
        let rttMs = UInt32(max(1, rttMicroseconds / 1000))

        let adaptiveExtra: String
        let codecExtra: String
        let rangeExtra: String
        if platform.isPS5 {
            adaptiveExtra = ",\"adaptiveStreamMode\": \"resize\""
            codecExtra = videoProfile.codec.isHEVC ? "\"videoCodec\":\"hevc\"," : "\"videoCodec\":\"avc\","
            rangeExtra = videoProfile.codec.isHDR ? "\"dynamicRange\":\"HDR\"," : "\"dynamicRange\":\"SDR\","
        } else {
            adaptiveExtra = ""
            codecExtra = ""
            rangeExtra = ""
        }

        let json = "{"
            + "\"sessionId\":\"sessionId4321\","
            + "\"streamResolutions\":[{\"resolution\":{\"width\":\(videoProfile.width),\"height\":\(videoProfile.height)},\"maxFps\":\(videoProfile.maxFPS),\"score\":10}],"
            + "\"network\":{\"bwKbpsSent\":\(videoProfile.bitrateKbps),\"bwLoss\":0.001000,\"mtu\":\(mtu),\"rtt\":\(rttMs),\"ports\":[53,2053]},"
            + "\"slotId\":1,"
            + "\"appSpecification\":{\"minFps\":30,\"minBandwidth\":0,\"extTitleId\":\"ps3\",\"version\":1,\"timeLimit\":1,\"startTimeout\":100,\"afkTimeout\":100,\"afkTimeoutDisconnect\":100},"
            + "\"konan\":{\"ps3AccessToken\":\"accessToken\",\"ps3RefreshToken\":\"refreshToken\"},"
            + "\"requestGameSpecification\":{\"model\":\"bravia_tv\",\"platform\":\"android\",\"audioChannels\":\"5.1\",\"language\":\"sp\",\"acceptButton\":\"X\",\"connectedControllers\":[\"xinput\",\"ds3\",\"ds4\"],\"yuvCoefficient\":\"bt601\",\"videoEncoderProfile\":\"hw4.1\",\"audioEncoderProfile\":\"audio1\"\(adaptiveExtra)},"
            + "\"userProfile\":{\"onlineId\":\"psnId\",\"npId\":\"npId\",\"region\":\"US\",\"languagesUsed\":[\"en\",\"jp\"]},"
            + "\(codecExtra)\(rangeExtra)"
            + "\"handshakeKey\":\"\(handshakeB64)\""
            + "}"

        var plainBytes = Array(json.utf8)
        plainBytes.append(0)

        let zeroStream = try handshakeCipher.encrypt(
            counter: 0,
            data: Data(count: plainBytes.count)
        )
        var xored = Data(count: plainBytes.count)
        xored.withUnsafeMutableBytes { outRaw in
            zeroStream.withUnsafeBytes { ksRaw in
                guard let dst = outRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ks = ksRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<plainBytes.count {
                    dst[i] = plainBytes[i] ^ ks[i]
                }
            }
        }
        return xored.base64EncodedString()
    }
}

// MARK: - Persistent TCP / RUDP 9295 Control Channel (`sess/ctrl`)

internal final class DSControlChannel: @unchecked Sendable {
    enum MessageType: UInt16 {
        case displayA = 0x0001
        case loginPinRequest = 0x0004
        case loginStatus = 0x0005
        case keyboardEnable = 0x000D
        case dualSenseConnect = 0x0011
        case enableDualSense = 0x0013
        case goHome = 0x0014
        case displayB = 0x0016
        case keyboardToggle = 0x0020
        case keyboardOpen = 0x0021
        case keyboardCloseRemote = 0x0022
        case keyboardTextChangeReq = 0x0023
        case keyboardTextChangeRes = 0x0024
        case keyboardCloseReq = 0x0025
        case micConnect = 0x0030
        case sessionID = 0x0033
        case switchToStream = 0x0034
        case micToggle = 0x0036
        case standby = 0x0050
        case heartbeatRequest = 0x00FE
        case heartbeatReply = 0x01FE
        case displayDevices = 0x0910
        case loginPinReply = 0x8004
    }

    private static let port: UInt16 = 9295

    private let hostAddress: String
    private let platform: DSConsolePlatform
    private let codec: DSVideoCodec
    private let registKey: Data
    private let didBytes: Data
    private let cipher: DSHandshakeCipher
    private let enableDualSense: Bool
    private let enableKeyboard: Bool
    private let logger: DSTelemetryLogger?

    private let lock = DSUnfairLock()
    private let sendLock = DSUnfairLock()
    private var socketFD: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var rxThread: Thread?
    private let rxExitSemaphore = DispatchSemaphore(value: 0)
    private var rxLoopStarted = false

    private var stopping = false
    private var localCounter: UInt64 = 0
    private var remoteCounter: UInt64 = 0
    private var keyboardCounter: UInt32 = 0
    private var sessionIDDelivered = false
    private var lastHeartbeatSentNs: UInt64 = 0
    private var receivedFirstHeartbeat = false

    private var _lastLoginStatus: UInt8?
    private var _usedFallbackSessionID = false
    private var _detectedServerType: UInt8?

    var lastLoginStatus: UInt8? { lock.withLock { _lastLoginStatus } }
    var usedFallbackSessionID: Bool { lock.withLock { _usedFallbackSessionID } }
    /// `0` = Base PS4, `1` = PS4 Pro, `2` = PS5.
    var detectedServerType: UInt8? { lock.withLock { _detectedServerType } }

    var onSessionIDReceived: ((String) -> Void)?
    var onLoginPINRequested: ((Bool) -> Void)?
    var onRemoteKeyboardOpened: ((String) -> Void)?
    var onRemoteKeyboardTextChanged: ((String) -> Void)?
    var onRemoteKeyboardClosed: (() -> Void)?
    var onVideoContentProtected: ((Bool) -> Void)?
    var onChannelClosed: ((String?) -> Void)?
    var onStreamConnectionSwitchAck: (() -> Void)?

    /// Internet mode: control frames travel as RUDP messages on the punched socket.
    private let rudp: DSRUDPChannel?
    private let rudpHostHeader: String

    init(
        hostAddress: String,
        platform: DSConsolePlatform,
        codec: DSVideoCodec,
        registKey: Data,
        didBytes: Data,
        cipher: DSHandshakeCipher,
        enableDualSense: Bool,
        enableKeyboard: Bool,
        logger: DSTelemetryLogger?,
        rudp: DSRUDPChannel? = nil,
        rudpHostHeader: String = ""
    ) {
        self.rudp = rudp
        self.rudpHostHeader = rudpHostHeader
        self.hostAddress = DSConsoleBeaconScanner.cleanHost(hostAddress)
        self.platform = platform
        self.codec = codec
        self.registKey = registKey
        self.didBytes = didBytes
        self.cipher = cipher
        self.enableDualSense = enableDualSense
        self.enableKeyboard = enableKeyboard
        self.logger = logger
    }

    deinit {
        stop()
    }

    private static func formatHTTPAuthority(host: String, port: UInt16) -> String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    func connectAndStart() throws {
        var pfds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pfds) == 0 else {
            throw DualStreamError.networkFailure("Pipe de contrôle indisponible")
        }
        _ = fcntl(pfds[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(pfds[1], F_SETFL, O_NONBLOCK)
        lock.withLock {
            wakePipeReadFD = pfds[0]
            wakePipeWriteFD = pfds[1]
        }

        if let rudp {
            try connectOverRUDP(rudp)
            return
        }

        let targetPort = DSRemotePortMap.port(Self.port, host: hostAddress)
        // Built once: its encrypted fields use the first counters of the session, so a new try sends the same bytes.
        let httpReq = try sendLock.withLock {
            try buildControlRequestLocked(hostHeader: Self.formatHTTPAuthority(host: hostAddress, port: targetPort))
        }

        var initialBuffer = Data()
        var headerEndOffset: Int?
        let delimiter = Data("\r\n\r\n".utf8)
        // Right after the previous connection (nonce request), a PS4 can refuse the next one or drop it at
        // once: try again for a few seconds, as long as it did not answer anything.
        let retryDeadline = Date().addingTimeInterval(6)
        while true {
            let fd: Int32
            do {
                fd = try Self.openSocket(host: hostAddress, port: targetPort, retryUntil: retryDeadline) { [weak self] in
                    guard let self else { return true }
                    return self.lock.withLock { self.stopping }
                }
            } catch {
                stop()
                throw error
            }
            let stoppedNow = lock.withLock { () -> Bool in
                if stopping { return true }
                socketFD = fd
                return false
            }
            if stoppedNow {
                Darwin.close(fd)
                throw DualStreamError.canceled
            }

            var dropped = false
            do {
                try sendLock.withLock { try sendAllLocked(Data(httpReq.utf8)) }
            } catch {
                dropped = true
            }

            var chunk = [UInt8](repeating: 0, count: 1024)
            let deadline = DispatchTime.now().uptimeNanoseconds &+ 5_000_000_000
            while !dropped {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { break }
                var rpfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let prc = Darwin.poll(&rpfd, 1, 1000)
                if prc < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if prc == 0 { continue }
                let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
                guard n > 0 else {
                    dropped = initialBuffer.isEmpty
                    break
                }
                initialBuffer.append(contentsOf: chunk.prefix(n))
                if let range = initialBuffer.range(of: delimiter) {
                    headerEndOffset = range.upperBound
                    break
                }
            }

            guard dropped, Date() < retryDeadline else { break }
            let cancelled = lock.withLock { () -> Bool in
                if stopping { return true }
                socketFD = -1
                return false
            }
            guard !cancelled else { throw DualStreamError.canceled }
            Darwin.close(fd)
            logger?.log(.info, category: "Control", "Canal de contrôle fermé aussitôt par la console, nouvelle tentative…")
            Thread.sleep(forTimeInterval: 0.3)
        }

        guard let bodyStart = headerEndOffset,
              let parsedResp = DSWireHTTPMessage.parseResponse(from: initialBuffer.subdata(in: initialBuffer.startIndex..<(bodyStart - 4))),
              parsedResp.statusCode == 200 else {
            stop()
            throw DualStreamError.handshakeFailed("Échec d'ouverture du canal de contrôle (HTTP != 200)")
        }

        logger?.log(.debug, category: "Control", "Canal de contrôle ouvert (HTTP 200), \(initialBuffer.count - bodyStart) octets déjà reçus")
        consumeServerTypeAndProhibitHeaders(parsedResp)

        let leftover = bodyStart < initialBuffer.count
            ? initialBuffer.subdata(in: bodyStart..<initialBuffer.count)
            : Data()

        let thread = Thread { [weak self] in
            self?.receiveLoop(initialBytes: leftover)
        }
        thread.name = "com.nadhir.dualstream.ctrl"
        thread.qualityOfService = .userInitiated
        let shouldStart = lock.withLock { () -> Bool in
            if stopping { return false }
            rxThread = thread
            rxLoopStarted = true
            return true
        }
        if shouldStart {
            thread.start()
        } else {
            throw DualStreamError.canceled
        }
    }

    /// Connected, blocking TCP socket. A refused connection is tried again until `retryUntil`; no answer at all
    /// fails after 5 s.
    static func openSocket(host: String, port: UInt16, retryUntil: Date, isCancelled: () -> Bool) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resPtr) == 0, let info = resPtr else {
            throw DualStreamError.networkFailure(DSLf("Hôte de contrôle introuvable : %@", "\(host)"))
        }
        defer { freeaddrinfo(resPtr) }

        while true {
            guard !isCancelled() else { throw DualStreamError.canceled }
            let fd = Darwin.socket(info.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                throw DualStreamError.networkFailure(DSLf("Impossible d'ouvrir le socket TCP %@", "\(port)"))
            }
            ds_tune_control_tcp_socket(fd)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)

            var failure: Int32 = 0
            if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) < 0 {
                failure = errno
                if failure == EINPROGRESS {
                    var wpfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    guard Darwin.poll(&wpfd, 1, 5000) > 0 else {
                        Darwin.close(fd)
                        throw DualStreamError.timeout(DSLf("Délai dépassé sur le canal de contrôle %@", "\(port)"))
                    }
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    failure = 0
                    _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &len)
                    // Closed by the other side before the error could be read.
                    if failure == 0, (wpfd.revents & Int16(POLLOUT)) == 0 { failure = ECONNRESET }
                }
            }
            if failure == 0 {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) & ~O_NONBLOCK)
                var sndTimeout = timeval(tv_sec: 2, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
                return fd
            }
            Darwin.close(fd)
            guard Date() < retryUntil else {
                throw DualStreamError.networkFailure(DSLf("Connexion de contrôle refusée sur %@:%@ (%@)", "\(host)", "\(port)", String(cString: strerror(failure))))
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    private func connectOverRUDP(_ rudp: DSRUDPChannel) throws {
        var remoteCounterRUDP = try rudp.handshake()
        let httpReq = try sendLock.withLock { () -> String in
            let req = try buildControlRequestLocked(hostHeader: rudpHostHeader)
            if platform.isPS5 {
                _ = nextLocalCounterLocked()
            }
            return req
        }
        let (header, rest) = try rudp.sendReceiveHTTP(remoteCounter: &remoteCounterRUDP, request: Array(httpReq.utf8))
        rudp.sendAck(remoteCounter: remoteCounterRUDP)

        guard let parsedResp = DSWireHTTPMessage.parseResponse(from: header.dropLast(4)),
              parsedResp.statusCode == 200 else {
            stop()
            throw DualStreamError.handshakeFailed("Échec d'ouverture du canal de contrôle via Internet")
        }
        logger?.log(.debug, category: "Control", "Canal de contrôle ouvert via Internet (RUDP)")
        consumeServerTypeAndProhibitHeaders(parsedResp)

        let leftover = Data(rest)
        let thread = Thread { [weak self] in
            self?.rudpReceiveLoop(rudp, initialBytes: leftover)
        }
        thread.name = "com.nadhir.dualstream.ctrl.rudp"
        thread.qualityOfService = .userInitiated
        let shouldStart = lock.withLock { () -> Bool in
            if stopping { return false }
            rxThread = thread
            rxLoopStarted = true
            return true
        }
        if shouldStart {
            thread.start()
        } else {
            throw DualStreamError.canceled
        }
    }

    private func consumeServerTypeAndProhibitHeaders(_ parsedResp: DSWireHTTPMessage) {
        if let serverTypeB64 = parsedResp.value(caseInsensitive: "RP-Server-Type"),
           let serverTypeEnc = Data(base64Encoded: serverTypeB64), serverTypeEnc.count == 16 {
            let serverType = try? cipher.decrypt(counter: nextRemoteCounter(), data: serverTypeEnc)
            if let typeByte = serverType?.first {
                lock.withLock { _detectedServerType = typeByte }
                logger?.log(.debug, category: "Control", "Type de console : \(typeByte) (0 = PS4, 1 = PS4 Pro, 2 = PS5)")
            }
        }
        if parsedResp.value(caseInsensitive: "RP-Prohibit") == "1" {
            // Consoles waking from Rest Mode or showing a temporary system overlay send RP-Prohibit=1
            // initially and lift it once streaming begins. Do not abort the session!
            logger?.log(.info, category: "Control", "La console signale un affichage temporairement protégé")
            onVideoContentProtected?(true)
        }
    }

    private func rudpReceiveLoop(_ rudp: DSRUDPChannel, initialBytes: Data) {
        defer { rxExitSemaphore.signal() }
        var streamBuf = Data(initialBytes)
        var closeReason: String? = "Le canal de contrôle avec la console a été interrompu"

        if !drainFrames(from: &streamBuf) {
            if !lock.withLock({ stopping }) {
                onChannelClosed?("Trame de contrôle RUDP corrompue")
            }
            return
        }

        lock.withLock { lastHeartbeatSentNs = DispatchTime.now().uptimeNanoseconds }
        var errorSince: UInt64 = 0

        loop: while true {
            if lock.withLock({ stopping }) { break }

            let now = DispatchTime.now().uptimeNanoseconds
            let shouldHeartbeat = lock.withLock { () -> Bool in
                guard receivedFirstHeartbeat || sessionIDDelivered else { return false }
                if now >= lastHeartbeatSentNs && (now - lastHeartbeatSentNs) >= 4_950_000_000 {
                    lastHeartbeatSentNs = now
                    return true
                }
                return false
            }
            if shouldHeartbeat {
                try? sendFramedMessage(type: .heartbeatReply, payload: nil)
            }
            rudp.resendDue()

            let messages: [DSRUDPMessage]?
            do {
                messages = try rudp.receive(timeoutMs: 200)
                errorSince = 0
            } catch {
                if lock.withLock({ stopping }) { break }
                if errorSince == 0 { errorSince = now }
                if now >= errorSince && (now - errorSince) > 10_000_000_000 { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            guard let messages, !messages.isEmpty else { continue }
            let remoteCounter = messages[0].remoteCounter
            for message in messages {
                let data = message.data
                if data.count < 4 && message.subtype != 0xC0 { continue }
                switch message.subtype {
                case 0x12, 0x26, 0x36, 0x02:
                    if message.subtype != 0x02 {
                        rudp.acknowledge(UInt16(data[2]) << 8 | UInt16(data[3]))
                    }
                    rudp.sendAck(remoteCounter: remoteCounter)
                    let offset = message.subtype == 0x12 ? 8 : (message.subtype == 0x26 ? 6 : 2)
                    appendControlFrame(from: data, offset: offset, into: &streamBuf)
                case 0x24:
                    rudp.acknowledge(UInt16(data[2]) << 8 | UInt16(data[3]))
                case 0xC0:
                    logger?.log(.info, category: "Control", "La console a fermé la connexion (RUDP FINISH)")
                    closeReason = "La console a fermé la connexion distante"
                    break loop
                default:
                    rudp.sendAck(remoteCounter: remoteCounter)
                    appendControlFrame(from: data, offset: 4, into: &streamBuf)
                }
            }
            if !drainFrames(from: &streamBuf) {
                closeReason = "Désynchronisation du canal de contrôle chiffré"
                break loop
            }
        }

        if !lock.withLock({ stopping }) {
            onChannelClosed?(closeReason)
        }
    }

    private func appendControlFrame(from data: [UInt8], offset: Int, into buffer: inout Data) {
        guard data.count >= offset + 8 else { return }
        let size = Int(UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3]))
        guard data.count - offset - 8 == size else { return }
        buffer.append(contentsOf: data[offset...])
    }

    private func buildControlRequestLocked(hostHeader: String) throws -> String {
        var paddedRegKey = Data(count: 16)
        let copyReg = min(registKey.count, 16)
        paddedRegKey.replaceSubrange(0..<copyReg, with: registKey.prefix(copyReg))

        let authEnc = try cipher.encrypt(counter: nextLocalCounterLocked(), data: paddedRegKey)
        let didEnc = try cipher.encrypt(counter: nextLocalCounterLocked(), data: didBytes.prefix(32))
        var osTypeData = Data("Win10.0.0".utf8)
        osTypeData.append(0)
        let osTypeEnc = try cipher.encrypt(counter: nextLocalCounterLocked(), data: osTypeData)

        let haveBitrate = (platform.rawValue >= DSConsolePlatform.ps4Modern.rawValue)
        var bitrateHeaderLine = ""
        if haveBitrate {
            let brEnc = try cipher.encrypt(counter: nextLocalCounterLocked(), data: Data([0, 0, 0, 0]))
            bitrateHeaderLine = "RP-StartBitrate: \(brEnc.base64EncodedString())\r\n"
        }

        var streamingTypeHeaderLine = ""
        if platform.isPS5 {
            let stVal: UInt32
            switch codec {
            case .hevc: stVal = 2
            case .hevcHDR10: stVal = 3
            case .avc: stVal = 1
            }
            var le = stVal.littleEndian
            let stRaw = withUnsafeBytes(of: &le) { Data($0) }
            let stEnc = try cipher.encrypt(counter: nextLocalCounterLocked(), data: stRaw)
            streamingTypeHeaderLine = "RP-StreamingType: \(stEnc.base64EncodedString())\r\n"
        }

        let ctrlPath: String
        if platform.isPS5 {
            ctrlPath = "/sie/ps5/rp/sess/ctrl"
        } else if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
            ctrlPath = "/sce/rp/session/ctrl"
        } else {
            ctrlPath = "/sie/ps4/rp/sess/ctrl"
        }

        let rpVer = platform.rpVersionHeader ?? "1.0"
        let padProcLine = platform.isPS5 ? "RP-PadProcNo: 3\r\n" : ""

        return "GET \(ctrlPath) HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "User-Agent: remoteplay Windows\r\n"
            + "Connection: keep-alive\r\n"
            + "Content-Length: 0\r\n"
            + "RP-Auth: \(authEnc.base64EncodedString())\r\n"
            + "RP-Version: \(rpVer)\r\n"
            + "RP-Did: \(didEnc.base64EncodedString())\r\n"
            + "RP-ControllerType: 3\r\n"
            + "RP-ClientType: 11\r\n"
            + "RP-OSType: \(osTypeEnc.base64EncodedString())\r\n"
            + "RP-ConPath: 1\r\n"
            + padProcLine
            + bitrateHeaderLine
            + streamingTypeHeaderLine
            + "\r\n"
    }

    func stop() {
        let (wasStopping, pipeWrite, activeThread, started) = lock.withLock {
            () -> (Bool, Int32, Thread?, Bool) in
            let prev = stopping
            stopping = true
            return (prev, wakePipeWriteFD, rxThread, rxLoopStarted)
        }

        if !wasStopping && pipeWrite >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(pipeWrite, &b, 1)
        }

        if !wasStopping, started, let activeThread, Thread.current !== activeThread {
            _ = rxExitSemaphore.wait(timeout: .now() + .milliseconds(120))
        }

        let (sock, readP, writeP) = sendLock.withLock {
            lock.withLock { () -> (Int32, Int32, Int32) in
                let s = socketFD; socketFD = -1
                let r = wakePipeReadFD; wakePipeReadFD = -1
                let w = wakePipeWriteFD; wakePipeWriteFD = -1
                rxThread = nil
                return (s, r, w)
            }
        }
        if sock >= 0 { Darwin.close(sock) }
        if readP >= 0 { Darwin.close(readP) }
        if writeP >= 0 { Darwin.close(writeP) }
    }

    func sendStandbyCommand() {
        try? sendFramedMessage(type: .standby, payload: nil)
    }

    func sendSwitchToStreamConnection() {
        rudp?.sendSwitchToStreamConnection()
    }

    func sendHomeCommand() {
        var home = [UInt8](repeating: 0, count: 16)
        home[1] = 0xFF
        try? sendFramedMessage(type: .goHome, payload: Data(home))
    }

    func submitLoginPasscode(_ passcode: String) {
        let pinBytes = Data(passcode.utf8)
        try? sendFramedMessage(type: .loginPinReply, payload: pinBytes)
    }

    func setMicrophoneMuted(_ muted: Bool) {
        if !muted {
            try? sendFramedMessage(type: .micConnect, payload: Data([0x00, 0x00]))
        }
        let toggle: [UInt8] = [0x00, 0x01, muted ? 0x00 : 0x01, 89]
        try? sendFramedMessage(type: .micToggle, payload: Data(toggle))
    }

    func submitRemoteKeyboardText(_ text: String) {
        let utf8 = Data(text.utf8)
        let lenBE = UInt32(utf8.count).bigEndian
        let cntBE: UInt32 = lock.withLock {
            keyboardCounter &+= 1
            return keyboardCounter.bigEndian
        }

        var packet = Data(count: 36 + utf8.count)
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            base.storeBytes(of: cntBE, toByteOffset: 0, as: UInt32.self)
            base.storeBytes(of: lenBE, toByteOffset: 4, as: UInt32.self)
            base.storeBytes(of: lenBE, toByteOffset: 32, as: UInt32.self)
        }
        packet.replaceSubrange(36..<(36 + utf8.count), with: utf8)
        try? sendFramedMessage(type: .keyboardTextChangeReq, payload: packet)
    }

    func closeRemoteKeyboard(accepted: Bool) {
        let payload: [UInt8] = [0, 0, 0, accepted ? 0 : 1]
        try? sendFramedMessage(type: .keyboardCloseReq, payload: Data(payload))
    }

    /// Must only be called while holding `sendLock`.
    private func nextLocalCounterLocked() -> UInt64 {
        let c = localCounter
        localCounter &+= 1
        return c
    }

    private func nextRemoteCounter() -> UInt64 {
        lock.withLock {
            let c = remoteCounter
            remoteCounter &+= 1
            return c
        }
    }

    /// Strictly serializes counter allocation + AES-CFB128 encryption + TCP/RUDP wire write
    /// so concurrent callers can never reorder encrypted frames on the wire.
    private func sendFramedMessage(type: MessageType, payload: Data?) throws {
        try sendLock.withLock {
            if lock.withLock({ stopping }) {
                throw DualStreamError.disconnected("Canal de contrôle arrêté")
            }

            var wire = Data(capacity: 8 + (payload?.count ?? 0))
            let sizeBE = UInt32(payload?.count ?? 0).bigEndian
            let typeBE = type.rawValue.bigEndian
            let zeroBE: UInt16 = 0
            withUnsafeBytes(of: sizeBE) { wire.append(contentsOf: $0) }
            withUnsafeBytes(of: typeBE) { wire.append(contentsOf: $0) }
            withUnsafeBytes(of: zeroBE) { wire.append(contentsOf: $0) }

            if let payload, !payload.isEmpty {
                var counter = nextLocalCounterLocked()
                // Over RUDP the login PIN reply is encrypted with the previous counter.
                if rudp != nil && type == .loginPinReply && counter > 0 {
                    counter &-= 1
                }
                let encrypted = try cipher.encrypt(counter: counter, data: payload)
                wire.append(encrypted)
            }

            if let rudp {
                rudp.sendCtrl(Array(wire))
            } else {
                try sendAllLocked(wire)
            }
        }
    }

    /// Must only be called while holding `sendLock`.
    private func sendAllLocked(_ data: Data) throws {
        let fd = lock.withLock { stopping ? -1 : socketFD }
        guard fd >= 0 else { throw DualStreamError.disconnected("Canal de contrôle fermé") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let s = Darwin.send(fd, base + sent, data.count - sent, 0)
                if s < 0 && errno == EINTR { continue }
                if s <= 0 {
                    throw DualStreamError.networkFailure("Échec d'envoi sur le canal de contrôle")
                }
                sent += s
            }
        }
    }

    private func receiveLoop(initialBytes: Data) {
        defer { rxExitSemaphore.signal() }
        var streamBuf = Data(initialBytes)
        var rxChunk = [UInt8](repeating: 0, count: 2048)

        if !drainFrames(from: &streamBuf) {
            if !lock.withLock({ stopping }) {
                onChannelClosed?("Trame de contrôle TCP corrompue")
            }
            return
        }

        while true {
            let (isStop, sock, pipeFD) = lock.withLock { (stopping, socketFD, wakePipeReadFD) }
            if isStop || sock < 0 { break }

            var pfds = (
                pollfd(fd: sock, events: Int16(POLLIN), revents: 0),
                pollfd(fd: pipeFD, events: Int16(POLLIN), revents: 0)
            )
            let nfds: nfds_t = pipeFD >= 0 ? 2 : 1
            let rc = withUnsafeMutableBytes(of: &pfds) { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.poll(base.assumingMemoryBound(to: pollfd.self), nfds, 1000)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }
            if pipeFD >= 0 && (pfds.1.revents & Int16(POLLIN)) != 0 { break }
            if (pfds.0.revents & Int16(POLLNVAL)) != 0 { break }
            if (pfds.0.revents & Int16(POLLIN)) != 0 {
                let activeSock = lock.withLock { stopping ? -1 : socketFD }
                guard activeSock >= 0 else { break }
                let n = rxChunk.withUnsafeMutableBytes { Darwin.recv(activeSock, $0.baseAddress, $0.count, 0) }
                if n <= 0 { break }
                streamBuf.append(contentsOf: rxChunk.prefix(n))
                if !drainFrames(from: &streamBuf) { break }
            }
        }

        if !lock.withLock({ stopping }) {
            onChannelClosed?("Le canal de contrôle avec la console a été interrompu")
        }
    }

    @discardableResult
    private func drainFrames(from buffer: inout Data) -> Bool {
        while buffer.count >= 8 {
            let payloadLen: Int = buffer.withUnsafeBytes {
                Int($0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian)
            }
            let rawType: UInt16 = buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self).bigEndian
            }
            guard payloadLen <= 65_536 else {
                buffer.removeAll()
                return false
            }
            guard buffer.count >= 8 + payloadLen else { return true }

            var plainPayload = Data()
            if payloadLen > 0 {
                let base = buffer.startIndex
                let encSlice = buffer.subdata(in: (base + 8)..<(base + 8 + payloadLen))
                guard let dec = try? cipher.decrypt(counter: nextRemoteCounter(), data: encSlice) else {
                    buffer.removeAll()
                    return false
                }
                plainPayload = dec
            }
            buffer.removeFirst(8 + payloadLen)

            handleControlFrame(rawType: rawType, payload: plainPayload)
        }
        return true
    }

    private static func decodeKeyboardPayload(_ payload: Data, headerSize: Int) -> String {
        guard payload.count > headerSize else { return "" }
        let base = payload.startIndex
        let textSlice = payload.subdata(in: (base + headerSize)..<payload.endIndex)
            .prefix(while: { $0 != 0 })
        if let utf8 = String(data: textSlice, encoding: .utf8) {
            return utf8
        }
        return String(data: textSlice, encoding: .utf16LittleEndian) ?? ""
    }

    private func handleControlFrame(rawType: UInt16, payload: Data) {
        logger?.log(.debug, category: "Control", String(format: "Trame contrôle 0x%04X (%d octets)", rawType, payload.count))
        guard let msgType = MessageType(rawValue: rawType) else { return }

        switch msgType {
        case .sessionID:
            let sessionKey: String
            if payload.count >= 2 {
                let body = payload.dropFirst().prefix(while: { $0 != 0 })
                sessionKey = String(data: body, encoding: .utf8) ?? Self.generateFallbackSessionID()
            } else {
                sessionKey = Self.generateFallbackSessionID()
            }
            deliverSessionID(sessionKey)

        case .heartbeatRequest:
            lock.withLock {
                receivedFirstHeartbeat = true
                lastHeartbeatSentNs = DispatchTime.now().uptimeNanoseconds
            }
            try? sendFramedMessage(type: .heartbeatReply, payload: nil)

        case .loginPinRequest:
            onLoginPINRequested?(false)

        case .loginStatus:
            logger?.log(.debug, category: "Control", "Statut de connexion console : \(payload.first.map { String($0) } ?? "vide")")
            lock.withLock { _lastLoginStatus = payload.first }
            if let first = payload.first, first == 0x01 {
                onLoginPINRequested?(true)
            }

        case .displayA, .displayB:
            // PS5 sends 0x0013/0x0014 with non-zero payload during normal Home Menu streaming;
            // do not treat these as protected-scene blockers.
            break

        case .keyboardOpen:
            let initialText = Self.decodeKeyboardPayload(payload, headerSize: 32)
            onRemoteKeyboardOpened?(initialText)

        case .keyboardTextChangeRes:
            let updatedText = Self.decodeKeyboardPayload(payload, headerSize: 36)
            onRemoteKeyboardTextChanged?(updatedText)

        case .keyboardCloseRemote:
            onRemoteKeyboardClosed?()

        case .switchToStream:
            onStreamConnectionSwitchAck?()

        default:
            break
        }
    }

    private func deliverSessionID(_ sessionKey: String) {
        let alreadyDelivered = lock.withLock { () -> Bool in
            let prev = sessionIDDelivered
            sessionIDDelivered = true
            return prev
        }
        guard !alreadyDelivered else { return }
        enableConsoleFeatures()
        onSessionIDReceived?(sessionKey)
    }

    func applyFallbackSessionID() {
        let alreadyDelivered = lock.withLock { sessionIDDelivered }
        guard !alreadyDelivered else { return }
        logger?.log(.info, category: "Control", "Aucun identifiant de session reçu : utilisation d'un identifiant de secours")
        lock.withLock { _usedFallbackSessionID = true }
        deliverSessionID(Self.generateFallbackSessionID())
    }

    private func enableConsoleFeatures() {
        if enableDualSense {
            try? sendFramedMessage(type: .enableDualSense, payload: Data([0x00, 0x40, 0x00]))
            let dsConnect: [UInt8] = [
                0xA0, 0xAB, 0x51, 0xBD, 0xD1, 0x7E, 0x00, 0x00,
                0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00
            ]
            try? sendFramedMessage(type: .dualSenseConnect, payload: Data(dsConnect))
        }
        if enableKeyboard {
            let kbSig: [UInt8] = [
                0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x05, 0xAE,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
            ]
            try? sendFramedMessage(type: .keyboardEnable, payload: Data(kbSig))
            try? sendFramedMessage(type: .keyboardToggle, payload: Data([0x01]))
        }
        setMicrophoneMuted(true)
        try? sendFramedMessage(type: .displayDevices, payload: Data([0, 0, 0, 0]))
    }

    private static func generateFallbackSessionID() -> String {
        let secs = Int(ProcessInfo.processInfo.systemUptime)
        var rand = [UInt8](repeating: 0, count: 48)
        if SecRandomCopyBytes(kSecRandomDefault, 48, &rand) != errSecSuccess {
            for i in 0..<48 { rand[i] = UInt8.random(in: 0...255) }
        }
        return "\(secs)\(Data(rand).base64EncodedString())"
    }
}

// MARK: - High-Precision 125 Hz Gamepad Feedback Loop + Release Tail Burst

/// Controls whose last value is sent again for a while after they change: the history packets are
/// plain UDP and the periodic state packets carry no button or trigger, so a lost release would
/// otherwise leave the control held on the console until its next change.
internal struct DSInputReassertSchedule {
    enum Control: Equatable {
        case button(DSGamepadButtons)
        case l2, r2
    }

    static let delaysNs: [UInt64] = [
        20_000_000, 50_000_000, 100_000_000, 200_000_000, 500_000_000, 1_000_000_000
    ]

    private struct Entry {
        var control: Control
        var changedAtNs: UInt64
        var step = 0
        var deadlineNs: UInt64 { changedAtNs &+ DSInputReassertSchedule.delaysNs[step] }
    }

    private var entries: [Entry] = []

    /// Each control has its own delays: a trigger that keeps moving must not hold back the others.
    /// Buttons are sent again only after a release, triggers after any change (they may stop just above 0).
    mutating func track(from prev: DSGamepadState, to new: DSGamepadState, nowNs: UInt64) {
        if prev.buttons != new.buttons {
            for button in DSFeedbackLoopSender.orderedButtons {
                let isDown = new.buttons.contains(button)
                guard prev.buttons.contains(button) != isDown else { continue }
                entries.removeAll { $0.control == .button(button) }
                if !isDown { entries.append(Entry(control: .button(button), changedAtNs: nowNs)) }
            }
        }
        if prev.l2Analog != new.l2Analog { restart(.l2, nowNs: nowNs) }
        if prev.r2Analog != new.r2Analog { restart(.r2, nowNs: nowNs) }
    }

    private mutating func restart(_ control: Control, nowNs: UInt64) {
        entries.removeAll { $0.control == control }
        entries.append(Entry(control: control, changedAtNs: nowNs))
    }

    var nextDeadlineNs: UInt64? { entries.lazy.map(\.deadlineNs).min() }

    /// Fresh events, with the current values, for every control whose delay has passed.
    mutating func takeDue(nowNs: UInt64, state: DSGamepadState,
                          _ push: (DSGamepadWireFormatter.HistoryEvent) -> Void) {
        guard let next = nextDeadlineNs, nowNs >= next else { return }
        for i in entries.indices where nowNs >= entries[i].deadlineNs {
            switch entries[i].control {
            case .button(let button):
                if let ev = DSGamepadWireFormatter.HistoryEvent.button(button, value: 0x00) { push(ev) }
            case .l2: push(.trigger(isRight: false, value: state.l2Analog))
            case .r2: push(.trigger(isRight: true, value: state.r2Analog))
            }
            entries[i].step += 1
        }
        entries.removeAll { $0.step >= Self.delaysNs.count }
    }
}

/// The last button / trigger / touch events, newest first, as every history packet repeats them.
/// Each event has its own number and a packet carries the number of its newest one: the console applies
/// as many events as that number moved. Counting packets instead made it skip every change but the
/// newest when one controller report held several (a release got lost and the button stayed held).
internal struct DSInputHistory {
    static let capacity = 16
    static let maxEventBytes = 5

    private var events: [DSGamepadWireFormatter.HistoryEvent] = []
    private var nextNumber: UInt16 = 0

    init() { events.reserveCapacity(Self.capacity + 1) }

    var count: Int { events.count }
    /// Number of the newest event (the first one ever is 0).
    var newestNumber: UInt16 { nextNumber &- 1 }

    mutating func push(_ event: DSGamepadWireFormatter.HistoryEvent) {
        events.insert(event, at: 0)
        if events.count > Self.capacity { events.removeLast() }
        nextNumber &+= 1
    }

    /// Writes the events, newest first, and returns the length (at most `capacity` × `maxEventBytes`).
    func write(to out: UnsafeMutablePointer<UInt8>) -> Int {
        var length = 0
        for ev in events {
            let n = min(ev.length, Self.maxEventBytes)
            if n >= 1 { out[length] = ev.bytes.0 }
            if n >= 2 { out[length + 1] = ev.bytes.1 }
            if n >= 3 { out[length + 2] = ev.bytes.2 }
            if n >= 4 { out[length + 3] = ev.bytes.3 }
            if n >= 5 { out[length + 4] = ev.bytes.4 }
            length += n
        }
        return length
    }
}

/// Copies of the last history packet, sent again shortly after a change. History packets are plain UDP: when the
/// one carrying a press was lost, the console only learnt of it with the next change (often the release, so the
/// press was late by its whole length). A copy keeps the number of its newest event, so the console takes from it
/// only what it has not applied yet: nothing when the first packet arrived.
internal struct DSHistoryTail {
    /// The first copy fits before the controller's next report (7.5 ms on Bluetooth); the others are spread out
    /// because Wi-Fi losses come in bursts.
    static let delaysNs: [UInt64] = [4_000_000, 12_000_000, 30_000_000, 60_000_000, 120_000_000, 250_000_000]

    private var changedAtNs: UInt64 = 0
    private var step = DSHistoryTail.delaysNs.count

    var nextDeadlineNs: UInt64? { step < Self.delaysNs.count ? changedAtNs &+ Self.delaysNs[step] : nil }

    mutating func restart(nowNs: UInt64) {
        changedAtNs = nowNs
        step = 0
    }

    /// True when a copy has to leave now. Several delays passed at once ask for a single copy.
    mutating func takeDue(nowNs: UInt64) -> Bool {
        var due = false
        while let next = nextDeadlineNs, nowNs >= next {
            step += 1
            due = true
        }
        return due
    }
}

internal final class DSFeedbackLoopSender: @unchecked Sendable {
    private static let stateIntervalNs: UInt64 = 8_000_000 // 8 ms = 125 Hz continuous motion/sticks
    private static let minStateSpacingNs: UInt64 = 1_000_000

    private let transport: DSTakionTransport
    private let lock = DSUnfairLock()
    private var running = false

    private var previousState = DSGamepadState()
    private var latestState = DSGamepadState()
    private var stateSeq: UInt16 = 0
    private var history = DSInputHistory()
    private var reassert = DSInputReassertSchedule()
    private var tail = DSHistoryTail()
    private let wake = DispatchSemaphore(value: 0)

    init(transport: DSTakionTransport) {
        self.transport = transport
    }

    func start() {
        let shouldStart = lock.withLock { () -> Bool in
            if running { return false }
            running = true
            return true
        }
        guard shouldStart else { return }

        let thread = Thread { [weak self] in
            self?.loop()
        }
        thread.name = "com.nadhir.dualstream.feedback"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            let prev = running
            running = false
            return prev
        }
        if wasRunning {
            wake.signal()
        }
    }

    /// Buttons in the order the console expects their history events (presses after releases).
    static let orderedButtons: [DSGamepadButtons] = [
        .cross, .circle, .square, .triangle,
        .dpadLeft, .dpadRight, .dpadUp, .dpadDown,
        .l1, .r1, .l3, .r3, .options, .share, .touchpad, .psHome
    ]

    // Measurements (guarded by `lock`).
    private var statsWindowStartNs: UInt64 = 0
    private var inputEventsInWindow = 0
    private var historyPacketsInWindow = 0
    private var statePacketsInWindow = 0
    private var processingMaxInWindowNs: UInt64 = 0
    private var stats = DSInputPathStats()

    /// History events for every change between two controller states: releases first, then presses,
    /// then analog triggers and touches.
    static func appendHistoryEvents(from prev: DSGamepadState, to new: DSGamepadState,
                                    _ push: (DSGamepadWireFormatter.HistoryEvent) -> Void) {
        let changed = prev.buttons.symmetricDifference(new.buttons)
        if !changed.isEmpty {
            for btn in orderedButtons where changed.contains(btn) && !new.buttons.contains(btn) {
                if let ev = DSGamepadWireFormatter.HistoryEvent.button(btn, value: 0x00) {
                    push(ev)
                }
            }
            for btn in orderedButtons where changed.contains(btn) && new.buttons.contains(btn) {
                if let ev = DSGamepadWireFormatter.HistoryEvent.button(btn, value: 0xFF) { push(ev) }
            }
        }
        if prev.l2Analog != new.l2Analog {
            push(.trigger(isRight: false, value: new.l2Analog))
        }
        if prev.r2Analog != new.r2Analog {
            push(.trigger(isRight: true, value: new.r2Analog))
        }
        if prev.touch0 != new.touch0 {
            let t = new.touch0.isActive ? new.touch0 : prev.touch0
            push(.touch(active: new.touch0.isActive, pointerID: UInt8(max(0, t.id)), x: new.touch0.x, y: new.touch0.y))
        }
        if prev.touch1 != new.touch1 {
            let t = new.touch1.isActive ? new.touch1 : prev.touch1
            push(.touch(active: new.touch1.isActive, pointerID: UInt8(max(0, t.id)), x: new.touch1.x, y: new.touch1.y))
        }
    }

    func updateGamepadState(_ newState: DSGamepadState) {
        let nowNs = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        let prev = latestState
        latestState = newState
        inputEventsInWindow += 1
        var pushed = false
        Self.appendHistoryEvents(from: prev, to: newState) { ev in
            history.push(ev)
            pushed = true
        }
        reassert.track(from: prev, to: newState, nowNs: nowNs)
        if pushed { tail.restart(nowNs: nowNs) }
        let changed = newState != prev
        lock.unlock()

        if pushed {
            // Buttons / triggers / touches leave right now, on the caller's thread: no queue, no wake-up.
            flushHistoryNow(startedAtNs: nowNs)
        }
        if changed { wake.signal() }
    }

    func inputStats() -> DSInputPathStats {
        lock.withLock { stats }
    }

    /// Rolls the one-second measurement window (lock held).
    private func rollStatsLocked(nowNs: UInt64) {
        if statsWindowStartNs == 0 { statsWindowStartNs = nowNs; return }
        let span = nowNs &- statsWindowStartNs
        guard span >= 1_000_000_000 else { return }
        let seconds = Double(span) / 1_000_000_000
        stats.inputEventsPerSecond = Double(inputEventsInWindow) / seconds
        stats.historyPacketsPerSecond = Double(historyPacketsInWindow) / seconds
        stats.statePacketsPerSecond = Double(statePacketsInWindow) / seconds
        stats.processingMaxMicros = Double(processingMaxInWindowNs) / 1_000
        inputEventsInWindow = 0
        historyPacketsInWindow = 0
        statePacketsInWindow = 0
        processingMaxInWindowNs = 0
        statsWindowStartNs = nowNs
    }

    private func flushHistoryNow(startedAtNs: UInt64? = nil) {
        // 16 events × 5 bytes max: stack buffer, no heap allocation on the input path.
        var wire = (UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                    UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        withUnsafeMutableBytes(of: &wire) { raw in
            guard let out = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var length = 0
            var count: UInt8 = 0
            var seq: UInt16 = 0

            lock.lock()
            length = history.write(to: out)
            count = UInt8(history.count)
            seq = history.newestNumber
            lock.unlock()

            guard count > 0 else { return }
            let sent = (try? transport.sendFeedbackHistory(
                sequence: seq, eventCount: count,
                eventsPayload: UnsafeBufferPointer(start: out, count: length))) ?? false
            let doneNs = DispatchTime.now().uptimeNanoseconds

            lock.lock()
            historyPacketsInWindow += 1
            if !sent { stats.sendFailures &+= 1 }
            if let startedAtNs, doneNs > startedAtNs {
                let took = doneNs - startedAtNs
                let us = Double(took) / 1_000
                stats.processingMicros = stats.processingMicros == 0 ? us : stats.processingMicros * 0.9 + us * 0.1
                processingMaxInWindowNs = max(processingMaxInWindowNs, took)
            }
            rollStatsLocked(nowNs: doneNs)
            lock.unlock()
        }
    }

    private func loop() {
        ds_elevate_realtime_thread("com.nadhir.dualstream.feedback")
        var lastStateSentNs: UInt64 = 0

        while true {
            lock.lock()
            let isRun = running
            let curState = latestState
            var dueHistoryTail = false
            let nowNs = DispatchTime.now().uptimeNanoseconds
            reassert.takeDue(nowNs: nowNs, state: curState) { ev in
                history.push(ev)
                dueHistoryTail = true
            }
            if tail.takeDue(nowNs: nowNs) { dueHistoryTail = true }
            let sSeq: UInt16
            let sinceLast = nowNs >= lastStateSentNs ? (nowNs - lastStateSentNs) : Self.stateIntervalNs
            let shouldSendState = sinceLast >= Self.stateIntervalNs
                || (curState != previousState && sinceLast >= Self.minStateSpacingNs)
            if shouldSendState {
                sSeq = stateSeq
                stateSeq &+= 1
                previousState = curState
                lastStateSentNs = nowNs
            } else {
                sSeq = 0
            }
            // Next wake-up: the next 125 Hz tick, the next re-send, or a state change (signal).
            var waitNs = shouldSendState ? Self.stateIntervalNs : Self.stateIntervalNs - min(sinceLast, Self.stateIntervalNs)
            if !shouldSendState && curState != previousState {
                waitNs = min(waitNs, Self.minStateSpacingNs - min(sinceLast, Self.minStateSpacingNs))
            }
            for next in [reassert.nextDeadlineNs, tail.nextDeadlineNs] {
                guard let next else { continue }
                waitNs = min(waitNs, next > nowNs ? next - nowNs : 0)
            }
            lock.unlock()

            if !isRun { break }

            if dueHistoryTail {
                flushHistoryNow()
            }
            if shouldSendState {
                let sent = (try? transport.sendFeedbackState(sequence: sSeq, state: curState)) ?? false
                lock.lock()
                statePacketsInWindow += 1
                if !sent { stats.sendFailures &+= 1 }
                rollStatsLocked(nowNs: DispatchTime.now().uptimeNanoseconds)
                lock.unlock()
            }

            if waitNs > 0 {
                _ = wake.wait(timeout: .now() + .nanoseconds(Int(waitNs)))
            }
        }
    }
}

// MARK: - Complete Native PlayStation Remote Play Session Coordinator

public final class DSRemotePlaySession: @unchecked Sendable {
    private enum StreamStage {
        case awaitingConnection
        case awaitingBang
        case awaitingStreamInfo
        case activeStreaming
        case terminated
    }

    let configuration: DSSessionConfiguration
    let logger: DSTelemetryLogger

    private let lock = DSUnfairLock()
    private var isStopped = false
    /// Set by `stop()`: the transport keeps receiving until its (asynchronous) close, and nothing it
    /// still decodes may reach the app's decoder / audio engine, which may already serve the next session.
    private let mediaStopLock = DSUnfairLock()
    private var mediaStopped = false
    private var stage: StreamStage = .awaitingConnection
    private var negotiatedPlatform: DSConsolePlatform
    private var effectiveVideoProfile: DSVideoEncodingProfile

    private var handshakeKey = Data(count: 16)
    private var didBytes = Data(count: 32)
    private var sessionKeyString: String = ""
    private var handshakeCipher: DSHandshakeCipher?
    private var ecdhAgreement: DSECDHKeyAgreement?

    private var controlChannel: DSControlChannel?
    /// For the tests.
    var openControlChannel: DSControlChannel? { lock.withLock { controlChannel } }
    private var internetConnection: DSInternetConnection?
    private var onLoginPasscodeSubmitted: (() -> Void)?
    private var takionTransport: DSTakionTransport?
    private var feedbackSender: DSFeedbackLoopSender?
    private let videoAssembler: DSVideoFrameAssembler
    private let audioReceiver = DSOpusAudioReceiver()
    /// PS5 haptic audio turned into motor levels, merged with plain rumble messages (under `lock`).
    private let hapticsRumble = DSHapticsRumbleConverter()
    private var packetRumble: (left: UInt8, right: UInt8) = (0, 0)
    private var sentRumble: (left: UInt8, right: UInt8) = (0, 0)
    /// The last haptic frame was played by the controller itself (receive thread, under `lock`).
    private var hapticsPlayedNatively = false
    private var sentIntensity: (haptics: DSEffectIntensity, triggers: DSEffectIntensity) = (.strong, .strong)
    private let microphoneSender = DSOpusMicrophoneSender()
    private var earlyStreamInfoPayload: Data?
    private var lastRejectionReasonCode: UInt32 = 0

    private var heartbeatTimer: DispatchSourceTimer?

    // Zero-hop media & event callbacks
    public var onEvent: ((DSSessionEvent) -> Void)?
    public var onVideoParameterSets: ((Data, UInt32, UInt32) -> Void)?
    public var onVideoFrame: ((UnsafeBufferPointer<UInt8>, DSAssembledVideoFrame) -> Bool)?
    public var onAudioConfigured: ((UInt32, UInt32) -> Void)?
    public var onAudioPCM: ((UnsafePointer<Int16>, Int) -> Void)?
    /// Haptic audio of the PS5 (16-bit stereo, 3 kHz), called on the receive thread: must return at once.
    /// Returns true when a controller plays it as it is; its loudness then no longer drives the rumble.
    public var onHapticAudio: ((UnsafeRawBufferPointer) -> Bool)?

    public init(configuration: DSSessionConfiguration, logger: DSTelemetryLogger = DSTelemetryLogger()) {
        self.configuration = configuration
        self.logger = logger
        self.negotiatedPlatform = configuration.platform
        var initialProfile = configuration.videoProfile
        if !configuration.platform.isPS5 && configuration.autoDowngradeProfile {
            initialProfile.codec = .avc
        }
        self.effectiveVideoProfile = initialProfile
        self.videoAssembler = DSVideoFrameAssembler(
            codec: initialProfile.codec,
            requestIDROnFECFailure: configuration.requestIDROnFECFailure
        )

        setupMediaPipelines()
    }

    deinit {
        stop(synchronous: true)
    }

    private var isMediaStopped: Bool { mediaStopLock.withLock { mediaStopped } }

    private func setupMediaPipelines() {
        videoAssembler.onParameterSetHeader = { [weak self] headerData, width, height in
            guard let self, !self.isMediaStopped else { return }
            self.onVideoParameterSets?(headerData, width, height)
        }
        videoAssembler.onVideoFrame = { [weak self] frameSlice, meta in
            guard let self, !self.isMediaStopped else { return true }
            return self.onVideoFrame?(frameSlice, meta) ?? true
        }
        videoAssembler.onCorruptFrameRange = { [weak self] startSeq, endSeq in
            guard let self, let transport = self.lock.withLock({ self.takionTransport }) else { return }
            let msg = TakionWireProtobuf.encodeCorruptFrame(start: startSeq, end: endSeq)
            _ = try? transport.sendControlData(channel: 2, payload: msg)
        }
        videoAssembler.onRequestIDR = { [weak self] in
            guard let self, let transport = self.lock.withLock({ self.takionTransport }) else { return }
            let msg = TakionWireProtobuf.encodeIDRRequest()
            _ = try? transport.sendControlData(channel: 2, payload: msg)
        }

        audioReceiver.onFormatConfigured = { [weak self] channels, sampleRate in
            guard let self, !self.isMediaStopped else { return }
            self.onAudioConfigured?(channels, sampleRate)
        }
        audioReceiver.onPCMDecoded = { [weak self] pcmPtr, frameCount in
            guard let self, !self.isMediaStopped else { return }
            self.onAudioPCM?(pcmPtr, frameCount)
        }
    }

    // MARK: - Public Controls

    public func start() {
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runSessionBootstrap()
        }
    }

    public func stop(enterConsoleStandby: Bool = false, synchronous: Bool = false) {
        mediaStopLock.withLock { mediaStopped = true }
        let components = lock.withLock {
            () -> (Bool, DSControlChannel?, DSTakionTransport?, DSFeedbackLoopSender?, DispatchSourceTimer?, DSInternetConnection?) in
            let alreadyStopped = isStopped
            isStopped = true
            stage = .terminated
            let ctrl = controlChannel; controlChannel = nil
            let transport = takionTransport; takionTransport = nil
            let fb = feedbackSender; feedbackSender = nil
            let timer = heartbeatTimer; heartbeatTimer = nil
            let internet = internetConnection; internetConnection = nil
            onLoginPasscodeSubmitted = nil
            return (alreadyStopped, ctrl, transport, fb, timer, internet)
        }

        let (alreadyStopped, ctrl, transport, fb, timer, internet) = components
        guard !alreadyStopped else { return }

        internet?.cancel()
        timer?.cancel()
        fb?.stop()

        let teardownWork = {
            if enterConsoleStandby {
                ctrl?.sendStandbyCommand()
                usleep(60_000)
            }
            if let transport {
                let bye = TakionWireProtobuf.encodeDisconnect(reason: "Client Disconnecting")
                _ = try? transport.sendControlData(channel: 1, payload: bye)
                usleep(25_000)
                transport.close()
            }
            ctrl?.stop()
            internet?.close()
        }

        if synchronous || !Thread.isMainThread {
            teardownWork()
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: teardownWork)
        }
    }

    public func updateGamepadState(_ state: DSGamepadState) {
        let fb = lock.withLock { feedbackSender }
        fb?.updateGamepadState(state)
    }

    /// Measured controller path figures (nil before the stream starts).
    public func inputPathStats() -> DSInputPathStats? {
        let fb = lock.withLock { feedbackSender }
        return fb?.inputStats()
    }

    /// Round trip measured on the stream's reliable control channel (nil before the stream starts).
    public func roundTripStats() -> DSRTTEstimator? {
        let t = lock.withLock { takionTransport }
        return t?.roundTripSnapshot()
    }

    public func requestIDRKeyframe() {
        videoAssembler.triggerManualIDRRequest()
    }

    public func submitLoginPasscode(_ passcode: String) {
        let (ctrl, callback) = lock.withLock { (controlChannel, onLoginPasscodeSubmitted) }
        ctrl?.submitLoginPasscode(passcode)
        callback?()
    }

    public func sendHomeButtonCommand() {
        let ctrl = lock.withLock { controlChannel }
        DispatchQueue.global(qos: .userInteractive).async {
            ctrl?.sendHomeCommand()
        }
    }

    public func setMicrophoneMuted(_ muted: Bool) {
        let ctrl = lock.withLock { controlChannel }
        DispatchQueue.global(qos: .userInitiated).async {
            ctrl?.setMicrophoneMuted(muted)
        }
    }

    public func submitMicrophonePCM(_ samples: UnsafeBufferPointer<Int16>) {
        let (transport, isPS5) = lock.withLock { (takionTransport, negotiatedPlatform.isPS5) }
        guard let transport else { return }
        microphoneSender.submitPCMSamples(
            samples,
            isPS5: isPS5,
            transport: transport
        )
    }

    public func submitRemoteKeyboardText(_ text: String) {
        let ctrl = lock.withLock { controlChannel }
        DispatchQueue.global(qos: .userInitiated).async {
            ctrl?.submitRemoteKeyboardText(text)
        }
    }

    public func closeRemoteKeyboard(accepted: Bool) {
        let ctrl = lock.withLock { controlChannel }
        DispatchQueue.global(qos: .userInitiated).async {
            ctrl?.closeRemoteKeyboard(accepted: accepted)
        }
    }

    public func telemetrySnapshot() -> (fecRecovered: UInt64, framesLost: UInt64, waitingForIDR: Bool) {
        videoAssembler.telemetrySnapshot()
    }

    // MARK: - Bootstrap Pipeline

    private func runSessionBootstrap() async {
        do {
            if ds_is_awdl_interface_running() {
                logger.log(
                    .info,
                    category: "Wi-Fi",
                    "Interface AWDL détectée : tampon noyau UDP 6 Mo et FEC immédiat activés contre les sauts AirDrop"
                )
            }

            var did = [UInt8](repeating: 0, count: 32)
            let prefix: [UInt8] = [0x00, 0x18, 0x00, 0x00, 0x00, 0x07, 0x00, 0x40, 0x00, 0x80]
            for i in 0..<prefix.count { did[i] = prefix[i] }
            var randDid = [UInt8](repeating: 0, count: 16)
            if SecRandomCopyBytes(kSecRandomDefault, 16, &randDid) != errSecSuccess {
                for i in 0..<16 { randDid[i] = UInt8.random(in: 0...255) }
            }
            for i in 0..<16 { did[10 + i] = randDid[i] }

            var hsKeyBytes = [UInt8](repeating: 0, count: 16)
            if SecRandomCopyBytes(kSecRandomDefault, 16, &hsKeyBytes) != errSecSuccess {
                for i in 0..<16 { hsKeyBytes[i] = UInt8.random(in: 0...255) }
            }

            lock.withLock {
                self.didBytes = Data(did)
                self.handshakeKey = Data(hsKeyBytes)
            }

            var morningKey = configuration.morningKey
            var activeInternet: DSInternetConnection?

            if let target = configuration.internetTarget {
                let plat = lock.withLock { () -> DSConsolePlatform in
                    if negotiatedPlatform == .ps5Unknown { negotiatedPlatform = .ps5 }
                    if negotiatedPlatform == .ps4Unknown { negotiatedPlatform = .ps4Modern }
                    return negotiatedPlatform
                }
                let connection = DSInternetConnection(target: target, platform: plat, logger: logger)
                let stoppedEarly = lock.withLock { () -> Bool in
                    if isStopped { return true }
                    internetConnection = connection
                    return false
                }
                if stoppedEarly {
                    connection.close()
                    return
                }
                try connection.establish(accountIDBytes: target.accountIDBytes)
                guard !checkStopped() else { return }

                if let paired = connection.autoPairedConsole {
                    onEvent?(.autoPaired(paired))
                } else if let nick = connection.resolvedNickname {
                    onEvent?(.consoleNicknameResolved(nick))
                }
                morningKey = connection.morningKey
                activeInternet = connection
            }

            // Step 1: Request Session Challenge Nonce
            let challengeNonce = try activeInternet.map { try requestSessionNonceInternet($0) }
                ?? requestSessionNonceWithAutoRetry()
            guard !checkStopped() else { return }

            // Step 2: Derive AES-CFB128 Handshake Cipher & secp256k1 Keypair
            let plat = lock.withLock { negotiatedPlatform }
            let hsCipher = try DSHandshakeCipher(
                authPlatform: plat,
                nonce: challengeNonce,
                morningKey: morningKey
            )
            let ecdh = try DSECDHKeyAgreement()
            lock.withLock {
                self.handshakeCipher = hsCipher
                self.ecdhAgreement = ecdh
            }

            // Step 3: Connect Persistent Control Channel & await session key
            let sessionKey = try await connectControlChannelAndAwaitSessionKey(cipher: hsCipher, internet: activeInternet)
            guard !checkStopped() else { return }

            // Adapt video profile to actual console hardware if autoDowngradeProfile is enabled
            lock.withLock {
                self.sessionKeyString = sessionKey
                if configuration.autoDowngradeProfile {
                    if !negotiatedPlatform.isPS5 {
                        effectiveVideoProfile.codec = .avc
                    }
                    if controlChannel?.detectedServerType == 0 {
                        // Base (non-Pro) PS4 hardware maxes out at 720p Remote Play
                        if effectiveVideoProfile.resolution == .p1080 {
                            effectiveVideoProfile.resolution = .p720
                            effectiveVideoProfile.bitrateKbps = min(effectiveVideoProfile.bitrateKbps, 15_000)
                        }
                    }
                }
            }

            // Step 4: MTU / RTT & Internet Data Socket
            let cleanHost = DSConsoleBeaconScanner.cleanHost(configuration.hostAddress)
            let isLocalPrivateLAN = Self.isPrivateRFC1918(cleanHost)
            var probeResult: (mtuIn: UInt32, mtuOut: UInt32, rttUs: UInt64, dontFragment: Bool) = isLocalPrivateLAN
                ? (1454, 1454, 1000, false)
                : (1280, 1280, 15_000, false)
            var dataSocket: Int32?
            if let connection = activeInternet {
                let fd = try openInternetStreamSocket(connection)
                dataSocket = fd
                // When ICMP echo is filtered on 4G/5G/hotel/campus/VPN networks, `udpPayloadLimit` is nil -> use 1280 B safe minimum MTU.
                let limit = UInt32(min(1454, max(1200, connection.udpPayloadLimit ?? 1280)))
                probeResult = (limit, limit, 30_000, false)
                logger.log(.info, category: "Internet", "Taille de paquet limitée à \(limit) octets")
            } else if !isLocalPrivateLAN {
                logger.log(.info, category: "Session", "Hôte distant / VPN détecté : MTU sécurisé à 1280 octets")
            }

            // Step 5: Connect High-Throughput Media Transport (UDP 9296, Takion v12 for PS5 / v9 for PS4)
            try startStreamConnection(
                mtuIn: probeResult.mtuIn,
                mtuOut: probeResult.mtuOut,
                rttUs: probeResult.rttUs,
                dontFragment: probeResult.dontFragment,
                adoptedSocket: dataSocket
            )
        } catch DualStreamError.canceled {
            stop()
        } catch let dsErr as DualStreamError {
            guard !checkStopped() else { return }
            let reason = classifyTerminationReason(for: dsErr)
            logger.log(.error, category: "Session", dsErr.localizedDescription)
            stop()
            onEvent?(.terminated(reason: reason, detail: dsErr.localizedDescription))
        } catch {
            guard !checkStopped() else { return }
            logger.log(.error, category: "Session", error.localizedDescription)
            stop()
            onEvent?(.terminated(reason: .networkFailure, detail: error.localizedDescription))
        }
    }

    private func classifyTerminationReason(for error: DualStreamError) -> DSSessionTerminationReason {
        let code = lock.withLock { lastRejectionReasonCode }
        switch code {
        case 0x80108b09: return .pairingFailed
        case 0x80108b10: return .remotePlayAlreadyInUse
        case 0x80108b15: return .remotePlayCrashedOnConsole
        case 0x80108b11: return .protocolVersionMismatch
        default: break
        }
        switch error {
        case .pairingFailed:
            return .pairingFailed
        case .authenticationFailed, .handshakeFailed:
            return .sessionRefused
        case .protocolError:
            return .controlChannelFailed
        default:
            return .networkFailure
        }
    }

    /// `/sess/init` over RUDP, retrying automatically when the console is still cleaning up a prior session (e.g. PS Portal).
    private func requestSessionNonceInternet(_ connection: DSInternetConnection) throws -> Data {
        try retrySessionInitWhileBusy {
            try requestSessionNonceInternetOnce(connection)
        }
    }

    private func requestSessionNonceInternetOnce(_ connection: DSInternetConnection) throws -> Data {
        for attempt in 0..<2 {
            let currentPlat = lock.withLock { negotiatedPlatform }
            let (nonce, response) = try connection.requestSessionNonce(platform: currentPlat)
            if let nonce { return nonce }
            if attempt == 0, let serverVer = response.value(caseInsensitive: "RP-Version") {
                let adapted = DSConsolePlatform.fromRPVersion(serverVer, isPS5: currentPlat.isPS5)
                if !adapted.isUnknownVariant && adapted != currentPlat {
                    lock.withLock { negotiatedPlatform = adapted }
                    continue
                }
            }
            let reasonHex = response.value(caseInsensitive: "RP-Application-Reason") ?? ""
            let reasonCode = UInt32(reasonHex.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
            lock.withLock { lastRejectionReasonCode = reasonCode }
            let message = Self.describeApplicationReason(reasonHex, httpCode: response.statusCode)
            if reasonCode == 0x80108b10 || reasonCode == 0x80108b15 {
                throw ConsoleBusyError(message: message)
            }
            throw DualStreamError.handshakeFailed(message)
        }
        throw DualStreamError.handshakeFailed(DSL("Impossible de négocier la version Remote Play avec la console"))
    }

    /// Punches the data hole, then asks the console (over RUDP) to stream to it.
    /// Ensures `fd` is closed if the switch ACK times out or the session is cancelled before handoff.
    private func openInternetStreamSocket(_ connection: DSInternetConnection) throws -> Int32 {
        guard let ctrl = lock.withLock({ controlChannel }) else {
            throw DualStreamError.invalidState("Canal de contrôle absent")
        }
        logger.log(.info, category: "Internet", "Ouverture du canal vidéo…")
        let fd: Int32
        do {
            fd = try connection.punchDataHole()
        } catch DualStreamError.timeout {
            throw DualStreamError.timeout("La console n'a pas ouvert le canal vidéo. Elle ferme peut-être encore une partie précédente : attendez une minute, puis réessayez.")
        }
        var handedOff = false
        defer {
            if !handedOff && fd >= 0 {
                Darwin.close(fd)
            }
        }

        let ack = DispatchSemaphore(value: 0)
        ctrl.onStreamConnectionSwitchAck = { ack.signal() }
        ctrl.sendSwitchToStreamConnection()
        guard ack.wait(timeout: .now() + 5) == .success else {
            throw DualStreamError.timeout("La console n'a pas basculé le flux vers le canal Internet")
        }
        guard !checkStopped() else {
            throw DualStreamError.canceled
        }
        handedOff = true
        return fd
    }

    private static func isPrivateRFC1918(_ host: String) -> Bool {
        let p = host.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10
            || (p[0] == 192 && p[1] == 168)
            || (p[0] == 172 && (16...31).contains(p[1]))
            || p[0] == 127
    }

    private func checkStopped() -> Bool {
        lock.withLock { isStopped }
    }

    private struct ConsoleBusyError: Error { let message: String }

    private func requestSessionNonceWithAutoRetry() throws -> Data {
        try retrySessionInitWhileBusy {
            try requestSessionNonceOnce()
        }
    }

    private func retrySessionInitWhileBusy(_ attempt: () throws -> Data) throws -> Data {
        // PS5 holds a previous Remote Play / PS Portal session slot for ~30s after Rest Mode wake
        // or an unclean disconnect; 45s covers the full console-side keepalive expiry.
        let deadline = Date().addingTimeInterval(45)
        var announced = false
        while true {
            do {
                do {
                    return try attempt()
                } catch DualStreamError.timeout(let detail) where announced {
                    // While it closes the previous session, the console may also leave a request unanswered.
                    throw ConsoleBusyError(message: detail)
                }
            } catch let busy as ConsoleBusyError {
                guard Date() < deadline, !checkStopped() else {
                    throw DualStreamError.handshakeFailed(busy.message)
                }
                if !announced {
                    announced = true
                    logger.log(.info, category: "Session", "La console termine la session précédente (ou finalise son réveil), nouvelle tentative…")
                }
                for _ in 0..<4 {
                    guard !checkStopped() else { throw DualStreamError.canceled }
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
        }
    }

    private func requestSessionNonceOnce() throws -> Data {
        lock.withLock {
            if negotiatedPlatform == .ps4Unknown {
                negotiatedPlatform = .ps4Modern
            } else if negotiatedPlatform == .ps5Unknown {
                negotiatedPlatform = .ps5
            }
        }

        let cleanHost = DSConsoleBeaconScanner.cleanHost(configuration.hostAddress)
        let targetPort = DSRemotePortMap.port(9295, host: cleanHost)
        let hostAuthority = cleanHost.contains(":") && !cleanHost.hasPrefix("[")
            ? "[\(cleanHost)]:\(targetPort)"
            : "\(cleanHost):\(targetPort)"

        for attempt in 0..<2 {
            let currentPlat = lock.withLock { negotiatedPlatform }
            let initPath: String
            if currentPlat.isPS5 {
                initPath = "/sie/ps5/rp/sess/init"
            } else if currentPlat == .ps4Legacy8 || currentPlat == .ps4Legacy9 {
                initPath = "/sce/rp/session"
            } else {
                initPath = "/sie/ps4/rp/sess/init"
            }

            let trimmedRegKey = configuration.registKey.prefix(while: { $0 != 0 })
            let regKeyHex = trimmedRegKey.hexLower
            let rpVer = currentPlat.rpVersionHeader ?? "1.0"

            let reqText = "GET \(initPath) HTTP/1.1\r\n"
                + "Host: \(hostAuthority)\r\n"
                + "User-Agent: remoteplay Windows\r\n"
                + "Connection: close\r\n"
                + "Content-Length: 0\r\n"
                + "RP-Registkey: \(regKeyHex)\r\n"
                + "Rp-Version: \(rpVer)\r\n\r\n"

            let respData: Data
            do {
                respData = try DSConsolePairingClient.sendTCPRequestAndReadAll(
                    hostAddress: cleanHost,
                    port: targetPort,
                    request: Data(reqText.utf8),
                    timeoutMs: 5000
                )
            } catch let err as DualStreamError {
                if case .connectionRefused = err {
                    throw ConsoleBusyError(message: err.localizedDescription)
                }
                throw err
            }

            // Connection closed without a word: the console is still closing the previous session.
            guard !respData.isEmpty else {
                throw ConsoleBusyError(message: "Réponse d'initialisation console invalide")
            }

            let headSlice: Data
            if let sep = respData.range(of: Data("\r\n\r\n".utf8)) {
                headSlice = respData.subdata(in: respData.startIndex..<sep.lowerBound)
            } else {
                headSlice = respData
            }

            guard let parsed = DSWireHTTPMessage.parseResponse(from: headSlice) else {
                throw DualStreamError.handshakeFailed("Réponse d'initialisation console invalide")
            }

            if parsed.statusCode == 200,
               let nonceB64 = parsed.value(caseInsensitive: "RP-Nonce"),
               let nonceData = Data(base64Encoded: nonceB64),
               nonceData.count == 16 {
                return nonceData
            }

            if attempt == 0,
               let serverVer = parsed.value(caseInsensitive: "RP-Version") {
                let adapted = DSConsolePlatform.fromRPVersion(serverVer, isPS5: currentPlat.isPS5)
                if !adapted.isUnknownVariant && adapted != currentPlat {
                    lock.withLock { negotiatedPlatform = adapted }
                    continue
                } else if serverVer == "5.0" && !currentPlat.isPS5 {
                    lock.withLock { negotiatedPlatform = .ps4Legacy9 }
                    continue
                }
            }

            let reasonHex = parsed.value(caseInsensitive: "RP-Application-Reason") ?? ""
            let reasonCode = UInt32(reasonHex.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
            lock.withLock { lastRejectionReasonCode = reasonCode }
            let message = Self.describeApplicationReason(reasonHex, httpCode: parsed.statusCode)
            if reasonCode == 0x80108b10 || reasonCode == 0x80108b15 {
                throw ConsoleBusyError(message: message)
            }
            throw DualStreamError.handshakeFailed(message)
        }

        throw DualStreamError.handshakeFailed("Impossible de négocier la version Remote Play avec la console")
    }

    private static func describeApplicationReason(_ hex: String, httpCode: Int) -> String {
        let code = UInt32(hex.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
        switch code {
        case 0x80108b09:
            return DSL("Cette console n'est pas associée à ce Mac. Associez-la de nouveau avec un code PIN.")
        case 0x80108b10:
            return DSL("Une autre partie à distance est déjà en cours sur cette PlayStation. Si un PS Portal était connecté récemment, attendez environ 30 secondes, ou désactivez puis réactivez la Lecture à distance sur la console.")
        case 0x80108b15:
            return DSL("La dernière partie à distance a planté sur la console. Attendez quelques secondes ou redémarrez la console.")
        case 0x80108b11:
            return DSL("Version du protocole Remote Play incompatible.")
        default:
            return hex.isEmpty
                ? String(format: DSL("Session refusée par la console (HTTP %ld)"), httpCode)
                : String(format: DSL("Session refusée par la console (code 0x%@)"), hex)
        }
    }

    private final class WeakControlChannel: @unchecked Sendable {
        private(set) weak var value: DSControlChannel?
        init(_ value: DSControlChannel) { self.value = value }
    }

    func connectControlChannelAndAwaitSessionKey(
        cipher: DSHandshakeCipher,
        internet: DSInternetConnection?
    ) async throws -> String {
        let (plat, did) = lock.withLock { (negotiatedPlatform, didBytes) }
        let ctrl = DSControlChannel(
            hostAddress: internet?.consoleAddress ?? configuration.hostAddress,
            platform: plat,
            codec: configuration.videoProfile.codec,
            registKey: internet?.registKey ?? configuration.registKey,
            didBytes: did,
            cipher: cipher,
            enableDualSense: configuration.enableDualSenseFeatures,
            enableKeyboard: configuration.enableKeyboard,
            logger: logger,
            rudp: internet?.rudp,
            rudpHostHeader: internet.map { "\($0.consoleAddress):\($0.controlPort)" } ?? ""
        )

        let stoppedBeforeCtrl = lock.withLock { () -> Bool in
            if isStopped { return true }
            self.controlChannel = ctrl
            return false
        }
        if stoppedBeforeCtrl {
            throw DualStreamError.canceled
        }

        return try await withCheckedThrowingContinuation { continuation in
            let resumeLock = DSUnfairLock()
            var resumed = false
            var timerGeneration = 0
            // The callbacks below are kept by the channel itself: a strong reference would keep it in memory for good.
            let channel = WeakControlChannel(ctrl)

            func finishOnce(_ result: Result<String, Error>) {
                let shouldResume = resumeLock.withLock { () -> Bool in
                    let ok = !resumed
                    resumed = true
                    timerGeneration &+= 1
                    return ok
                }
                if shouldResume {
                    continuation.resume(with: result)
                }
            }

            func scheduleSessionKeyTimers(fallbackSeconds: Double, hardTimeoutSeconds: Double) {
                let gen = resumeLock.withLock { () -> Int in
                    timerGeneration &+= 1
                    return timerGeneration
                }
                // Over PSN Internet, give a slightly shorter fallback (2.5 s) so we don't stall the
                // console's incoming data OFFER unnecessarily when recent PS5 firmware omits session_id.
                DispatchQueue.global().asyncAfter(deadline: .now() + fallbackSeconds) { [weak self] in
                    let stillValid = resumeLock.withLock { !resumed && gen == timerGeneration }
                    guard stillValid, let self, !self.checkStopped() else { return }
                    channel.value?.applyFallbackSessionID()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + hardTimeoutSeconds) {
                    let stillValid = resumeLock.withLock { !resumed && gen == timerGeneration }
                    guard stillValid else { return }
                    finishOnce(.failure(DualStreamError.timeout("Délai dépassé en attente de l'identifiant de session PlayStation")))
                }
            }

            func suspendTimersForUserPrompt() {
                resumeLock.withLock {
                    timerGeneration &+= 1
                }
            }

            let defaultFallback = internet != nil ? 2.5 : 5.0

            lock.withLock {
                self.onLoginPasscodeSubmitted = {
                    scheduleSessionKeyTimers(fallbackSeconds: defaultFallback, hardTimeoutSeconds: 20.0)
                }
            }

            ctrl.onSessionIDReceived = { sessionKey in
                finishOnce(.success(sessionKey))
            }

            ctrl.onLoginPINRequested = { [weak self] incorrect in
                guard let self else { return }
                // Pause both the fallback timer AND the hard timeout while the user enters their 4-digit passcode!
                suspendTimersForUserPrompt()
                if !incorrect, let savedPin = self.configuration.loginPasscode, !savedPin.isEmpty {
                    channel.value?.submitLoginPasscode(savedPin)
                    scheduleSessionKeyTimers(fallbackSeconds: defaultFallback, hardTimeoutSeconds: 20.0)
                } else {
                    self.onEvent?(.loginPasscodeRequested(previousIncorrect: incorrect))
                }
            }

            ctrl.onRemoteKeyboardOpened = { [weak self] initialText in
                self?.onEvent?(.remoteKeyboardOpened(initialText: initialText))
            }

            ctrl.onRemoteKeyboardTextChanged = { [weak self] updatedText in
                self?.onEvent?(.remoteKeyboardTextChanged(updatedText))
            }

            ctrl.onRemoteKeyboardClosed = { [weak self] in
                self?.onEvent?(.remoteKeyboardClosed)
            }

            ctrl.onVideoContentProtected = { [weak self] isProtected in
                self?.onEvent?(.videoContentProtected(isProtected))
            }

            ctrl.onChannelClosed = { [weak self] reason in
                finishOnce(.failure(DualStreamError.disconnected(reason ?? "Canal de contrôle fermé")))
                guard let self, !self.checkStopped() else { return }
                self.stop()
                self.onEvent?(.terminated(reason: .controlChannelFailed, detail: reason.map { DSL($0) }))
            }

            do {
                try ctrl.connectAndStart()
            } catch {
                finishOnce(.failure(error))
                return
            }

            scheduleSessionKeyTimers(fallbackSeconds: defaultFallback, hardTimeoutSeconds: 18.0)
        }
    }

    // MARK: - Stream Connection (UDP 9296, Takion v9 / v12)

    private func startStreamConnection(
        mtuIn: UInt32,
        mtuOut: UInt32,
        rttUs: UInt64,
        dontFragment: Bool,
        adoptedSocket: Int32? = nil
    ) throws {
        let (plat, internet) = lock.withLock { (negotiatedPlatform, internetConnection) }
        let cleanHost = DSConsoleBeaconScanner.cleanHost(configuration.hostAddress)
        let protoVersion: UInt8 = plat.isPS5 ? 12 : 9
        let transport = DSTakionTransport(
            protocolVersion: protoVersion,
            hostAddress: internet?.consoleAddress ?? cleanHost,
            port: internet == nil ? DSRemotePortMap.port(9296, host: cleanHost) : 9296,
            expectCrypto: true,
            dontFragment: dontFragment,
            logger: logger,
            adoptedSocket: adoptedSocket
        )

        let stoppedBeforeTransport = lock.withLock { () -> Bool in
            if isStopped { return true }
            self.takionTransport = transport
            return false
        }
        if stoppedBeforeTransport {
            transport.close()
            throw DualStreamError.canceled
        }

        let pathMTU = min(mtuIn, mtuOut)

        transport.onPeriodicTick = { [weak self] in
            guard let self else { return false }
            let isAssembling = self.videoAssembler.pollTimeouts()
            self.updateRumble { $0.hapticsRumble.tick(now: ProcessInfo.processInfo.systemUptime) != nil }
            // Motors that are on have to stop in time.
            return isAssembling || self.lock.withLock { self.hapticsRumble.level != (0, 0) }
        }

        transport.onMediaUnit = { [weak self] unit in
            guard let self else { return }
            if unit.isVideo {
                self.videoAssembler.ingestMediaUnit(unit)
            } else if unit.isHaptics {
                self.updateRumble { session in
                    var native = session.hapticsPlayedNatively
                    let level = session.hapticsRumble.ingest(unit, now: ProcessInfo.processInfo.systemUptime) { frame in
                        native = session.onHapticAudio?(frame) ?? false
                    }
                    let switched = native != session.hapticsPlayedNatively
                    session.hapticsPlayedNatively = native
                    return level != nil || switched
                }
            } else {
                self.audioReceiver.ingestMediaUnit(unit)
            }
        }

        transport.onEvent = { [weak self, weak transport] event in
            guard let self else { return }
            switch event {
            case .connected:
                self.handleStreamTakionConnected(pathMTU: pathMTU, rttUs: rttUs)
            case .disconnected:
                guard !self.checkStopped() else { return }
                var reason = DSL(transport?.lastDisconnectReason ?? "Flux UDP Takion interrompu")
                let (ctrl, isPS5) = self.lock.withLock { (self.controlChannel, self.negotiatedPlatform.isPS5) }
                let consoleLabel = isPS5 ? "PS5" : "PS4"
                if let ctrl, ctrl.usedFallbackSessionID,
                   let status = ctrl.lastLoginStatus, status != 0 {
                    reason = DSLf("la %@ n'a pas ouvert la session de jeu (état %@). Regardez l'écran de la console "
                        + "(choix de l'utilisateur, message ou mise à jour en attente) puis réessayez ; "
                        + "si rien ne s'affiche, redémarrez la %@", consoleLabel, "\(status)", consoleLabel)
                }
                self.logger.log(.error, category: "Session", "Flux interrompu : \(reason)")
                self.stop()
                self.onEvent?(.terminated(reason: .streamTransportDisconnected, detail: reason))
            case .controlData(let subtype, let payload):
                self.handleStreamControlData(subtype: subtype, payload: payload)
            }
        }

        try transport.connect()
    }

    private func handleStreamTakionConnected(pathMTU: UInt32, rttUs: UInt64) {
        let snapshot = lock.withLock {
            (isStopped, takionTransport, handshakeCipher, ecdhAgreement, negotiatedPlatform, effectiveVideoProfile, handshakeKey, sessionKeyString)
        }
        let (stopped, transportOpt, hsCipherOpt, ecdhOpt, plat, profile, hsKey, sessKey) = snapshot
        guard !stopped,
              let transport = transportOpt,
              let hsCipher = hsCipherOpt,
              let ecdh = ecdhOpt else { return }

        do {
            let launchSpecB64 = try DSLaunchSpecBuilder.buildEncryptedBase64(
                platform: plat,
                videoProfile: profile,
                mtu: pathMTU,
                rttMicroseconds: rttUs,
                handshakeKey: hsKey,
                handshakeCipher: hsCipher
            )

            let sig = ecdh.localPublicKeySignature(handshakeKey: hsKey)
            let bigData = TakionWireProtobuf.encodeBig(
                clientVersion: UInt32(transport.protocolVersion),
                sessionKey: sessKey,
                launchSpec: launchSpecB64,
                encryptedKey: Data([0, 0, 0, 0]),
                ecdhPubKey: ecdh.localPublicKey,
                ecdhSignature: sig
            )

            lock.withLock {
                if !isStopped { stage = .awaitingBang }
            }

            try transport.sendProtobufMessage(bigData, channel: 1, pathMTU: pathMTU)
        } catch {
            guard !checkStopped() else { return }
            logger.log(.error, category: "Stream", "Échec d'envoi BIG : \(error.localizedDescription)")
            stop()
            onEvent?(.terminated(reason: .streamTransportDisconnected, detail: error.localizedDescription))
        }
    }

    /// Applies a change to one rumble source, then sends the stronger of the two sources per motor
    /// if that differs from what the controller already has.
    private func updateRumble(_ change: (DSRemotePlaySession) -> Bool) {
        let send: (left: UInt8, right: UInt8)? = lock.withLock {
            guard change(self) else { return nil }
            let haptic = hapticsPlayedNatively ? (left: 0, right: 0) : hapticsRumble.level
            let merged = (left: max(packetRumble.left, haptic.left), right: max(packetRumble.right, haptic.right))
            guard merged != sentRumble else { return nil }
            sentRumble = merged
            return merged
        }
        if let send { onEvent?(.rumbleChanged(left: send.left, right: send.right)) }
    }

    private func handleStreamControlData(subtype: DSTakionControlSubtype, payload: Data) {
        let b = payload.startIndex
        switch subtype {
        case .protobuf:
            handleStreamProtobuf(payload)
        case .rumble:
            guard payload.count >= 3 else { return }
            let left = payload[b + 1], right = payload[b + 2]
            updateRumble { session in
                session.packetRumble = (left, right)
                return true
            }
        case .triggerEffects:
            guard payload.count >= 25 else { return }
            let leftType = payload[b + 1]
            let rightType = payload[b + 2]
            let leftData = Array(payload.subdata(in: (b + 5)..<(b + 15)))
            let rightData = Array(payload.subdata(in: (b + 15)..<(b + 25)))
            onEvent?(.adaptiveTriggersUpdated(leftMode: leftType, leftParams: leftData, rightMode: rightType, rightParams: rightData))
        case .padInfo:
            guard let info = DSPadInfo(payload: payload) else { return }
            onEvent?(.lightbarUpdated(red: info.red, green: info.green, blue: info.blue))
            guard let haptics = info.haptics, let triggers = info.triggers else { return }
            let changed = lock.withLock { () -> Bool in
                guard sentIntensity != (haptics, triggers) else { return false }
                sentIntensity = (haptics, triggers)
                return true
            }
            if changed { onEvent?(.effectIntensityChanged(haptics: haptics, triggers: triggers)) }
        }
    }

    private func handleStreamProtobuf(_ payload: Data) {
        guard let decoded = TakionWireProtobuf.decode(payload) else { return }

        if decoded.type == .disconnect {
            let reason = decoded.disconnectReason ?? DSL("Déconnecté par la PlayStation")
            guard !checkStopped() else { return }
            stop()
            let termReason: DSSessionTerminationReason = reason.localizedCaseInsensitiveContains("shutting down")
                ? .consoleEnteredSleep
                : .closedByConsole
            onEvent?(.terminated(reason: termReason, detail: reason))
            return
        }

        let currentStage = lock.withLock { stage }

        switch currentStage {
        case .awaitingBang:
            if decoded.type == .streamInfo {
                lock.withLock { earlyStreamInfoPayload = payload }
                return
            }
            guard decoded.type == .bang, let bang = decoded.bang else { return }
            guard bang.versionAccepted, bang.encryptedKeyAccepted else {
                guard !checkStopped() else { return }
                stop()
                let reason: DSSessionTerminationReason = !bang.versionAccepted
                    ? .protocolVersionMismatch
                    : .streamTransportDisconnected
                onEvent?(.terminated(reason: reason, detail: DSL("Paramètres Takion refusés par la console")))
                return
            }

            do {
                let (stopped, ecdhOpt, transportOpt, hsKey) = lock.withLock {
                    (isStopped, ecdhAgreement, takionTransport, handshakeKey)
                }
                guard !stopped, let ecdh = ecdhOpt, let transport = transportOpt else { return }

                let secret = try ecdh.deriveSharedSecret(
                    remotePublicKey: bang.ecdhPubKey,
                    handshakeKey: hsKey,
                    remoteSignature: bang.ecdhSignature
                )
                let localStreamCipher = try DSStreamCipher(
                    streamIndex: 2,
                    handshakeKey: hsKey,
                    sharedSecret: secret
                )
                let remoteStreamCipher = try DSStreamCipher(
                    streamIndex: 3,
                    handshakeKey: hsKey,
                    sharedSecret: secret
                )

                let pendingStreamInfo: Data? = lock.withLock {
                    guard !isStopped else { return nil }
                    stage = .awaitingStreamInfo
                    let pending = earlyStreamInfoPayload
                    earlyStreamInfoPayload = nil
                    return pending
                }

                transport.installStreamCiphers(local: localStreamCipher, remote: remoteStreamCipher)

                if let pendingStreamInfo {
                    handleStreamProtobuf(pendingStreamInfo)
                }
            } catch {
                guard !checkStopped() else { return }
                stop()
                onEvent?(.terminated(reason: .streamTransportDisconnected, detail: DSLf("Échec de dérivation ECDH secp256k1 : %@", error.localizedDescription)))
            }

        case .awaitingStreamInfo:
            guard decoded.type == .streamInfo, let info = decoded.streamInfo else { return }
            guard let transport = lock.withLock({ isStopped ? nil : takionTransport }) else { return }

            if let audioHead = DSAudioStreamHeader(wireData: info.audioHeader) {
                audioReceiver.configure(with: audioHead)
            }

            let videoProfiles = info.resolutions.map {
                DSVideoStreamProfile(width: $0.width, height: $0.height, parameterSetHeader: $0.headerBytes)
            }
            videoAssembler.configureProfiles(videoProfiles)

            let ackBytes = TakionWireProtobuf.encodeStreamInfoAck()
            _ = try? transport.sendControlData(channel: 9, payload: ackBytes)

            let ctrlConn = TakionWireProtobuf.encodeControllerConnection(
                isDualSense: configuration.enableDualSenseFeatures
            )
            _ = try? transport.sendControlData(channel: 1, payload: ctrlConn)

            let micInfo = TakionWireProtobuf.encodeMicStreamInfo(
                audioHeader: DSAudioStreamHeader.microphoneDefaultWireBytes()
            )
            _ = try? transport.sendControlData(channel: 1, payload: micInfo)

            let fb = DSFeedbackLoopSender(transport: transport)
            let timer = makeHeartbeatTimer()
            let activated = lock.withLock { () -> Bool in
                if isStopped { return false }
                self.feedbackSender = fb
                self.heartbeatTimer = timer
                self.stage = .activeStreaming
                return true
            }
            guard activated else {
                timer.cancel()
                return
            }

            fb.start()
            timer.resume()
            onEvent?(.streamConnected)

        case .activeStreaming:
            if decoded.type == .connectionQuality, let q = decoded.connectionQuality {
                networkStatsLock.withLock { consoleTargetKbps = q.targetBitrate / 1000 }
                logger.log(
                    .debug,
                    category: "QoS",
                    "Console target=\(q.targetBitrate / 1000) kbps, rtt=\(q.rtt) ms, loss=\(q.upstreamLoss)"
                )
            }

        default:
            break
        }
    }

    // MARK: - Live network telemetry (bitrate / real packet loss, for the HUD)

    private let networkStatsLock = DSUnfairLock()
    private var smoothedBitrateMbps: Double = 0
    private var smoothedLossRatio: Double = 0
    private var streamQuality = DSStreamQuality()
    /// Slow average (about 5 s), to find the rate really held rather than the spike of one full picture.
    private var slowBitrateMbps: Double = 0
    private var consoleTargetKbps: UInt32 = 0

    private func recordNetworkSample(received: UInt16, lost: UInt16, bytes: UInt64, intervalSeconds: Double) {
        guard intervalSeconds > 0 else { return }
        let mbps = Double(bytes) * 8.0 / intervalSeconds / 1_000_000.0
        let total = Double(received) + Double(lost)
        let loss = total > 0 ? Double(lost) / total : 0
        networkStatsLock.withLock {
            smoothedBitrateMbps = smoothedBitrateMbps == 0 ? mbps : smoothedBitrateMbps * 0.8 + mbps * 0.2
            smoothedLossRatio = smoothedLossRatio * 0.8 + loss * 0.2
            slowBitrateMbps = slowBitrateMbps * 0.96 + mbps * 0.04
            streamQuality.seconds += intervalSeconds
            streamQuality.receivedBytes += bytes
            streamQuality.receivedPackets += UInt64(received)
            streamQuality.lostPackets += UInt64(lost)
            streamQuality.sustainedPeakMbps = max(streamQuality.sustainedPeakMbps, slowBitrateMbps)
        }
    }

    /// Measured incoming media bitrate (Mbps) and real (uncapped) packet loss ratio, smoothed.
    /// Time since anything came from the console on the stream; nil before the first packet.
    public var secondsWithoutData: TimeInterval? { lock.withLock { takionTransport }?.secondsWithoutData }

    public func networkSnapshot() -> (bitrateMbps: Double, packetLossRatio: Double) {
        networkStatsLock.withLock { (smoothedBitrateMbps, smoothedLossRatio) }
    }

    /// What was asked of the console and what really arrived since the stream started.
    public func streamQualitySummary() -> DSStreamQuality {
        let profile = lock.withLock { effectiveVideoProfile }
        let frames = videoAssembler.telemetrySnapshot()
        return networkStatsLock.withLock {
            var q = streamQuality
            q.requestedKbps = profile.bitrateKbps
            q.requestedHeight = Int(profile.height)
            q.requestedFPS = Int(profile.maxFPS)
            q.consoleTargetKbps = consoleTargetKbps
            q.lostFrames = frames.framesLost
            q.repairedFrames = frames.fecRecovered
            return q
        }
    }

    private func makeHeartbeatTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        var tickCount = 0
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self,
                  let transport = self.lock.withLock({ self.isStopped ? nil : self.takionTransport }) else { return }
            tickCount += 1

            let stats = transport.drainCongestionCountersWithBytes()
            self.recordNetworkSample(received: stats.received, lost: stats.lost, bytes: stats.bytes, intervalSeconds: 0.2)
            let reportedLost = DSTakionTransport.cappedLossForReport(
                received: stats.received,
                lost: stats.lost,
                maxRatio: self.configuration.maxReportedPacketLoss
            )
            try? transport.sendCongestionReport(received: stats.received, lost: reportedLost)

            if tickCount % 5 == 0 {
                let hb = TakionWireProtobuf.encodeHeartbeat()
                _ = try? transport.sendControlData(channel: 1, payload: hb)
            }
        }
        return timer
    }
}

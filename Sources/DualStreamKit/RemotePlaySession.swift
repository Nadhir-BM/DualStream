import Foundation
import Darwin
import Security
import os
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

        // Include trailing null byte, then XOR against CFB128 encryption of an all-zero buffer at counter 0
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

// MARK: - Path MTU & RTT Prober (UDP 9297, Takion v7)

internal final class DSPathMTUProber: @unchecked Sendable {
    private static let probePort: UInt16 = 9297

    static func probe(
        hostAddress: String,
        logger: DSTelemetryLogger?
    ) -> (mtuIn: UInt32, mtuOut: UInt32, rttUs: UInt64, dontFragment: Bool) {
        let transport = DSTakionTransport(
            protocolVersion: 7,
            hostAddress: hostAddress,
            port: DSRemotePortMap.port(probePort, host: hostAddress),
            expectCrypto: false,
            dontFragment: true,
            logger: logger
        )

        let sem = DispatchSemaphore(value: 0)
        var connected = false
        var finished = false
        var mtuIn: UInt32 = 1454
        var mtuOut: UInt32 = 1454
        var rttUs: UInt64 = 1000
        var pingSentNs: UInt64 = 0
        var activeCommandID: UInt32?
        var activeProbeTargetCount: UInt32 = 0
        var receivedEchoFrames: Set<UInt16> = []
        let stateLock = NSLock()

        transport.onEvent = { event in
            switch event {
            case .connected:
                stateLock.lock()
                connected = true
                stateLock.unlock()
                sem.signal()
            case .disconnected:
                sem.signal()
            case .controlData(let subtype, let payload):
                guard subtype == .protobuf,
                      let msg = TakionWireProtobuf.decode(payload),
                      msg.type == .senkusha,
                      let cmd = msg.senkushaCommand else { return }

                switch cmd {
                case .echo:
                    let now = DispatchTime.now().uptimeNanoseconds
                    stateLock.lock()
                    if pingSentNs > 0 && now > pingSentNs {
                        rttUs = max(250, (now - pingSentNs) / 1000)
                    }
                    stateLock.unlock()
                    let ack = TakionWireProtobuf.encodeSenkushaEcho(enabled: false)
                    _ = try? transport.sendControlData(channel: 1, payload: ack)
                case .mtu:
                    guard let mtuData = msg.senkushaMTU else { return }
                    let reqID = mtuData.id
                    let reqMTU = mtuData.mtuReq
                    let reqNum = max(mtuData.num, 1)
                    stateLock.lock()
                    activeCommandID = reqID
                    activeProbeTargetCount = reqNum
                    receivedEchoFrames.removeAll()
                    stateLock.unlock()

                    for f in 0..<reqNum {
                        _ = transport.sendV7ProbeFrame(
                            packetIndex: UInt16(f),
                            frameIndex: UInt16(f),
                            unitIndex: 0,
                            totalUnits: 1,
                            payloadByte: 0x5A,
                            totalDatagramSize: Int(reqMTU)
                        )
                    }

                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(160)) {
                        stateLock.lock()
                        let stillCurrent = (activeCommandID == reqID)
                        let gotAny = !receivedEchoFrames.isEmpty
                        if stillCurrent && gotAny {
                            mtuIn = reqMTU
                        }
                        stateLock.unlock()

                        if stillCurrent {
                            let reply = TakionWireProtobuf.encodeSenkushaMTU(
                                id: reqID,
                                mtuReq: gotAny ? reqMTU : 0,
                                num: reqNum
                            )
                            _ = try? transport.sendControlData(channel: 1, payload: reply)
                        }
                    }
                case .clientMtu:
                    if let cmtu = msg.senkushaClientMTU, cmtu.mtuDown >= 576 {
                        stateLock.lock()
                        mtuOut = cmtu.mtuDown
                        if mtuIn < 576 { mtuIn = cmtu.mtuDown }
                        finished = true
                        stateLock.unlock()
                    } else {
                        stateLock.lock()
                        finished = true
                        stateLock.unlock()
                    }
                    sem.signal()
                case .bandwidth:
                    break
                }
            case .dataAck:
                break
            }
        }

        transport.onMediaUnit = { unit in
            stateLock.lock()
            if activeProbeTargetCount > 0 {
                receivedEchoFrames.insert(unit.frameIndex)
            }
            stateLock.unlock()
        }

        do {
            try transport.connect()
        } catch {
            transport.close()
            return (1454, 1454, 1000, false)
        }

        _ = sem.wait(timeout: .now() + .milliseconds(1500))
        stateLock.lock()
        let isConn = connected
        stateLock.unlock()

        guard isConn else {
            transport.close()
            return (1454, 1454, 1000, false)
        }

        stateLock.lock()
        pingSentNs = DispatchTime.now().uptimeNanoseconds
        stateLock.unlock()

        let echoReq = TakionWireProtobuf.encodeSenkushaEcho(enabled: true)
        _ = try? transport.sendControlData(channel: 1, payload: echoReq)

        _ = sem.wait(timeout: .now() + .milliseconds(2200))
        let disconnectMsg = TakionWireProtobuf.encodeDisconnect(reason: "Client Disconnecting")
        _ = try? transport.sendControlData(channel: 1, payload: disconnectMsg)
        transport.close()

        stateLock.lock()
        let ok = finished
        let outIn = min(max(mtuIn, 576), 1454)
        let outOut = min(max(mtuOut, 576), 1454)
        let outRTT = rttUs
        stateLock.unlock()

        if ok {
            logger?.log(.info, category: "Network", "Path MTU validé : \(outIn)/\(outOut) octets, RTT \(outRTT) µs")
            return (outIn, outOut, outRTT, true)
        } else {
            logger?.log(.info, category: "Network", "Sonde MTU ignorée, utilisation du profil optimal LAN (1454 octets)")
            return (1454, 1454, 1000, false)
        }
    }
}

// MARK: - Persistent TCP 9295 Control Channel (`sess/ctrl`)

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

    private var socketFD: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var workerThread: Thread?

    private let lock = DSUnfairLock()
    private var stopping = false
    private var localCounter: UInt64 = 0
    private var remoteCounter: UInt64 = 0
    private var keyboardCounter: UInt32 = 0
    private var sessionIDDelivered = false
    /// Last login state sent by the console (0 = OK). Non-zero with no session ID means the
    /// console refused to start the game session (screen waiting on the PS5 side).
    private(set) var lastLoginStatus: UInt8?
    private(set) var usedFallbackSessionID = false

    var onSessionIDReceived: ((String) -> Void)?
    var onLoginPINRequested: ((Bool) -> Void)?
    var onRemoteKeyboardOpened: (() -> Void)?
    var onRemoteKeyboardClosed: (() -> Void)?
    var onChannelClosed: ((String?) -> Void)?
    /// Over the Internet: the console confirmed the move of the stream to the data socket.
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
        self.hostAddress = hostAddress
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

    func connectAndStart() throws {
        var pfds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pfds) == 0 else {
            throw DualStreamError.networkFailure("Pipe de contrôle indisponible")
        }
        wakePipeReadFD = pfds[0]
        wakePipeWriteFD = pfds[1]
        _ = fcntl(wakePipeReadFD, F_SETFL, O_NONBLOCK)
        _ = fcntl(wakePipeWriteFD, F_SETFL, O_NONBLOCK)

        if let rudp {
            try connectOverRUDP(rudp)
            return
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostAddress, String(DSRemotePortMap.port(Self.port, host: hostAddress)), &hints, &resPtr) == 0,
              let info = resPtr else {
            stop()
            throw DualStreamError.networkFailure("Hôte de contrôle introuvable : \(hostAddress)")
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(info.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            stop()
            throw DualStreamError.networkFailure("Impossible d'ouvrir le socket TCP 9295")
        }
        socketFD = fd
        ds_tune_control_tcp_socket(fd)

        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if rc < 0 && errno != EINPROGRESS {
            stop()
            throw DualStreamError.networkFailure("Connexion de contrôle refusée sur \(hostAddress):9295")
        }

        var wpfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&wpfd, 1, 5000) > 0, (wpfd.revents & Int16(POLLOUT)) != 0 else {
            stop()
            throw DualStreamError.timeout("Délai dépassé sur le canal de contrôle 9295")
        }

        var soErr: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
        guard soErr == 0 else {
            stop()
            throw DualStreamError.networkFailure("Erreur socket contrôle (\(soErr))")
        }

        let curFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, curFlags & ~O_NONBLOCK)

        let httpReq = try buildControlRequest(hostHeader: "\(hostAddress):\(Self.port)")
        try sendAll(Data(httpReq.utf8))

        // Read HTTP 200 header, keeping any trailing binary ctrl frames that arrived in the same TCP segment
        var initialBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        var headerEndOffset: Int?
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000

        while DispatchTime.now().uptimeNanoseconds < deadline {
            var rpfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&rpfd, 1, 1000) > 0 else { continue }
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { break }
            initialBuffer.append(contentsOf: chunk.prefix(n))
            if let range = initialBuffer.range(of: Data("\r\n\r\n".utf8)) {
                headerEndOffset = range.upperBound
                break
            }
        }

        guard let bodyStart = headerEndOffset,
              let parsedResp = DSWireHTTPMessage.parseResponse(from: initialBuffer.subdata(in: 0..<(bodyStart - 4))),
              parsedResp.statusCode == 200 else {
            stop()
            throw DualStreamError.handshakeFailed("Échec d'ouverture du canal de contrôle (HTTP != 200)")
        }

        logger?.log(.debug, category: "Control", "Canal de contrôle ouvert (HTTP 200), \(initialBuffer.count - bodyStart) octets déjà reçus")
        // The console encrypts RP-Server-Type with remote counter 0 (chiaki-ng ctrl.c): it must be
        // consumed even if unused, otherwise every following control message is decrypted with
        // the wrong keystream (garbage login status / session ID).
        if let serverTypeB64 = parsedResp.value(caseInsensitive: "RP-Server-Type"),
           let serverTypeEnc = Data(base64Encoded: serverTypeB64), serverTypeEnc.count == 16 {
            let serverType = try? cipher.decrypt(counter: nextRemoteCounter(), data: serverTypeEnc)
            logger?.log(.debug, category: "Control", "Type de console : \(serverType?.first.map { String($0) } ?? "?") (0 = PS4, 1 = PS4 Pro, 2 = PS5)")
        }
        if parsedResp.value(caseInsensitive: "RP-Prohibit") == "1" {
            stop()
            throw DualStreamError.handshakeFailed("Lecture à distance temporairement interdite par l'écran actif de la console")
        }

        let leftover = bodyStart < initialBuffer.count
            ? initialBuffer.subdata(in: bodyStart..<initialBuffer.count)
            : Data()

        let thread = Thread { [weak self] in
            self?.receiveLoop(initialBytes: leftover)
        }
        thread.name = "com.nadhir.dualstream.ctrl"
        thread.qualityOfService = .userInitiated
        workerThread = thread
        thread.start()
    }

    private func connectOverRUDP(_ rudp: DSRUDPChannel) throws {
        var remoteCounterRUDP = try rudp.handshake()
        let httpReq = try buildControlRequest(hostHeader: rudpHostHeader)
        // chiaki-ng ctrl.c: over RUDP a PS5 expects one extra local crypt counter step here.
        if platform.isPS5 { _ = nextLocalCounter() }
        let (header, rest) = try rudp.sendReceiveHTTP(remoteCounter: &remoteCounterRUDP, request: Array(httpReq.utf8))
        rudp.sendAck(remoteCounter: remoteCounterRUDP)

        guard let parsedResp = DSWireHTTPMessage.parseResponse(from: header.dropLast(4)),
              parsedResp.statusCode == 200 else {
            stop()
            throw DualStreamError.handshakeFailed("Échec d'ouverture du canal de contrôle via Internet")
        }
        logger?.log(.debug, category: "Control", "Canal de contrôle ouvert via Internet (RUDP)")
        if let serverTypeB64 = parsedResp.value(caseInsensitive: "RP-Server-Type"),
           let serverTypeEnc = Data(base64Encoded: serverTypeB64), serverTypeEnc.count == 16 {
            _ = try? cipher.decrypt(counter: nextRemoteCounter(), data: serverTypeEnc)
        }
        if parsedResp.value(caseInsensitive: "RP-Prohibit") == "1" {
            // chiaki-ng only flags "can't display" here and keeps going: the console sends it
            // while waking up and lifts it once the stream starts.
            logger?.log(.info, category: "Control", "La console signale un affichage temporairement indisponible")
        }

        let leftover = Data(rest)
        let thread = Thread { [weak self] in
            self?.rudpReceiveLoop(rudp, initialBytes: leftover)
        }
        thread.name = "com.nadhir.dualstream.ctrl.rudp"
        thread.qualityOfService = .userInitiated
        workerThread = thread
        thread.start()
    }

    /// chiaki-ng ctrl.c RUDP branch: ack every console message, extract control frames, re-send
    /// our unacknowledged messages and send a heartbeat every ~5 s.
    private func rudpReceiveLoop(_ rudp: DSRUDPChannel, initialBytes: Data) {
        var streamBuf = Data(initialBytes)
        drainFrames(from: &streamBuf)
        var lastHeartbeat = DispatchTime.now().uptimeNanoseconds
        var errorSince: UInt64 = 0
        var closeReason: String? = "Le canal de contrôle avec la console a été interrompu"

        loop: while true {
            lock.lock()
            let isStop = stopping
            lock.unlock()
            if isStop { break }

            let now = DispatchTime.now().uptimeNanoseconds
            if now - lastHeartbeat >= 4_950_000_000 {
                lastHeartbeat = now
                try? sendFramedMessage(type: .heartbeatReply, payload: nil)
            }
            rudp.resendDue()

            let messages: [DSRUDPMessage]?
            do {
                messages = try rudp.receive(timeoutMs: 200)
                errorSince = 0
            } catch {
                if errorSince == 0 { errorSince = now }
                if now - errorSince > 10_000_000_000 { break }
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
            drainFrames(from: &streamBuf)
        }

        lock.lock()
        let intentional = stopping
        lock.unlock()
        if !intentional {
            onChannelClosed?(closeReason)
        }
    }

    private func appendControlFrame(from data: [UInt8], offset: Int, into buffer: inout Data) {
        guard data.count >= offset + 8 else { return }
        let size = Int(UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3]))
        guard data.count - offset - 8 == size else { return }
        buffer.append(contentsOf: data[offset...])
    }

    private func buildControlRequest(hostHeader: String) throws -> String {
        // Build encrypted headers using incrementing localCounter
        var paddedRegKey = Data(count: 16)
        let copyReg = min(registKey.count, 16)
        paddedRegKey.replaceSubrange(0..<copyReg, with: registKey.prefix(copyReg))

        let authEnc = try cipher.encrypt(counter: nextLocalCounter(), data: paddedRegKey)
        let didEnc = try cipher.encrypt(counter: nextLocalCounter(), data: didBytes.prefix(32))
        var osTypeData = Data("Win10.0.0".utf8)
        osTypeData.append(0)
        let osTypeEnc = try cipher.encrypt(counter: nextLocalCounter(), data: osTypeData)

        let haveBitrate = (platform.rawValue >= DSConsolePlatform.ps4Modern.rawValue)
        var bitrateHeaderLine = ""
        if haveBitrate {
            let brEnc = try cipher.encrypt(counter: nextLocalCounter(), data: Data([0, 0, 0, 0]))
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
            let stEnc = try cipher.encrypt(counter: nextLocalCounter(), data: stRaw)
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

        let httpReq = "GET \(ctrlPath) HTTP/1.1\r\n"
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

        return httpReq
    }

    func stop() {
        lock.lock()
        let wasStopping = stopping
        stopping = true
        lock.unlock()

        if !wasStopping && wakePipeWriteFD >= 0 {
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
        lock.lock()
        keyboardCounter &+= 1
        let cntBE = keyboardCounter.bigEndian
        lock.unlock()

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

    private func nextLocalCounter() -> UInt64 {
        lock.lock()
        let c = localCounter
        localCounter &+= 1
        lock.unlock()
        return c
    }

    private func nextRemoteCounter() -> UInt64 {
        lock.lock()
        let c = remoteCounter
        remoteCounter &+= 1
        lock.unlock()
        return c
    }

    private func sendFramedMessage(type: MessageType, payload: Data?) throws {
        var wire = Data(capacity: 8 + (payload?.count ?? 0))
        let sizeBE = UInt32(payload?.count ?? 0).bigEndian
        let typeBE = type.rawValue.bigEndian
        let zeroBE: UInt16 = 0
        withUnsafeBytes(of: sizeBE) { wire.append(contentsOf: $0) }
        withUnsafeBytes(of: typeBE) { wire.append(contentsOf: $0) }
        withUnsafeBytes(of: zeroBE) { wire.append(contentsOf: $0) }

        if let payload, !payload.isEmpty {
            var counter = nextLocalCounter()
            // chiaki-ng ctrl.c: over RUDP the login PIN reply is encrypted with the previous counter.
            if rudp != nil && type == .loginPinReply { counter &-= 1 }
            let encrypted = try cipher.encrypt(counter: counter, data: payload)
            wire.append(encrypted)
        }

        if let rudp {
            rudp.sendCtrl(Array(wire))
            return
        }
        try sendAll(wire)
    }

    private func sendAll(_ data: Data) throws {
        let fd = socketFD
        guard fd >= 0 else { throw DualStreamError.disconnected("Canal de contrôle fermé") }
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < data.count {
                let s = Darwin.send(fd, raw.baseAddress! + sent, data.count - sent, 0)
                if s <= 0 {
                    throw DualStreamError.networkFailure("Échec d'envoi sur TCP 9295")
                }
                sent += s
            }
        }
    }

    private func receiveLoop(initialBytes: Data) {
        var streamBuf = Data(initialBytes) // re-based copy: initialBytes is a slice of the HTTP response
        var rxChunk = [UInt8](repeating: 0, count: 2048)

        drainFrames(from: &streamBuf)

        while true {
            lock.lock()
            let isStop = stopping
            lock.unlock()
            if isStop { break }

            var pfds = (
                pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakePipeReadFD, events: Int16(POLLIN), revents: 0)
            )
            let rc = withUnsafeMutableBytes(of: &pfds) { raw in
                Darwin.poll(raw.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, 1000)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }
            if (pfds.1.revents & Int16(POLLIN)) != 0 { break }
            if (pfds.0.revents & Int16(POLLIN)) != 0 {
                let n = rxChunk.withUnsafeMutableBytes { Darwin.recv(socketFD, $0.baseAddress, $0.count, 0) }
                if n <= 0 { break }
                streamBuf.append(contentsOf: rxChunk.prefix(n))
                drainFrames(from: &streamBuf)
            }
        }

        lock.lock()
        let intentional = stopping
        lock.unlock()
        if !intentional {
            onChannelClosed?("Le canal de contrôle avec la console a été interrompu")
        }
    }

    private func drainFrames(from buffer: inout Data) {
        while buffer.count >= 8 {
            let payloadLen: Int = buffer.withUnsafeBytes {
                Int($0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian)
            }
            let rawType: UInt16 = buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self).bigEndian
            }
            guard payloadLen <= 65_536 else {
                buffer.removeAll()
                return
            }
            guard buffer.count >= 8 + payloadLen else { return }

            var plainPayload = Data()
            if payloadLen > 0 {
                // Data indices are absolute: after removeFirst() the buffer no longer starts at 0.
                let base = buffer.startIndex
                let encSlice = buffer.subdata(in: (base + 8)..<(base + 8 + payloadLen))
                if let dec = try? cipher.decrypt(counter: nextRemoteCounter(), data: encSlice) {
                    plainPayload = dec
                }
            }
            buffer.removeFirst(8 + payloadLen)

            handleControlFrame(rawType: rawType, payload: plainPayload)
        }
    }

    private func handleControlFrame(rawType: UInt16, payload: Data) {
        logger?.log(.debug, category: "Control", String(format: "Trame contrôle 0x%04X (%d octets)", rawType, payload.count))
        guard let msgType = MessageType(rawValue: rawType) else { return }

        switch msgType {
        case .sessionID:
            // First byte is length prefix (0x4A), followed by ASCII session key
            let sessionKey: String
            if payload.count >= 2 {
                let body = payload.dropFirst().prefix(while: { $0 != 0 })
                sessionKey = String(data: body, encoding: .utf8) ?? Self.generateFallbackSessionID()
            } else {
                sessionKey = Self.generateFallbackSessionID()
            }
            deliverSessionID(sessionKey)

        case .heartbeatRequest:
            try? sendFramedMessage(type: .heartbeatReply, payload: nil)

        case .loginPinRequest:
            onLoginPINRequested?(false)

        case .loginStatus:
            logger?.log(.debug, category: "Control", "Statut de connexion console : \(payload.first.map { String($0) } ?? "vide")")
            lock.lock(); lastLoginStatus = payload.first; lock.unlock()
            if let first = payload.first, first == 0x01 {
                onLoginPINRequested?(true)
            }

        case .keyboardOpen:
            onRemoteKeyboardOpened?()

        case .keyboardCloseRemote:
            onRemoteKeyboardClosed?()

        case .switchToStream:
            onStreamConnectionSwitchAck?()

        default:
            break
        }
    }

    /// Delivers the session ID exactly once (real or fallback) and enables console features.
    private func deliverSessionID(_ sessionKey: String) {
        lock.lock()
        let alreadyDelivered = sessionIDDelivered
        sessionIDDelivered = true
        lock.unlock()
        guard !alreadyDelivered else { return }
        enableConsoleFeatures()
        onSessionIDReceived?(sessionKey)
    }

    /// Recent PS5 firmware may never send a session ID: like chiaki-ng, continue with a
    /// locally generated one (seconds + 48 random bytes base64) so the stream can start.
    func applyFallbackSessionID() {
        lock.lock()
        let alreadyDelivered = sessionIDDelivered
        lock.unlock()
        guard !alreadyDelivered else { return }
        logger?.log(.info, category: "Control", "Aucun identifiant de session reçu : utilisation d'un identifiant de secours")
        lock.lock(); usedFallbackSessionID = true; lock.unlock()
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
        setMicrophoneMuted(true)
        try? sendFramedMessage(type: .displayDevices, payload: Data([0, 0, 0, 0]))
    }

    private static func generateFallbackSessionID() -> String {
        let secs = Int(ProcessInfo.processInfo.systemUptime)
        var rand = Data(count: 48)
        _ = rand.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 48, $0.baseAddress!) }
        return "\(secs)\(rand.base64EncodedString())"
    }
}

// MARK: - High-Precision 125 Hz Gamepad Feedback Loop + Release Tail Burst

internal final class DSFeedbackLoopSender: @unchecked Sendable {
    private static let historyCapacity = 16
    private static let stateIntervalNs: UInt64 = 8_000_000 // 8 ms = 125 Hz continuous motion/sticks
    /// Changes are sent right away, but never more than once per millisecond.
    private static let minStateSpacingNs: UInt64 = 1_000_000

    private let transport: DSTakionTransport
    private let lock = DSUnfairLock()
    private var running = false
    private var workerThread: Thread?

    private var previousState = DSGamepadState()
    private var latestState = DSGamepadState()
    private var stateSeq: UInt16 = 0
    private var historySeq: UInt16 = 0
    private var historyRing: [DSGamepadWireFormatter.HistoryEvent] = []
    private var pendingImmediateHistory = false
    private var releaseResendDeadlinesNs: [UInt64] = []
    /// Wakes the sender as soon as the controller moves (instead of waiting for the next 4 ms tick).
    private let wake = DispatchSemaphore(value: 0)

    init(transport: DSTakionTransport) {
        self.transport = transport
        self.historyRing.reserveCapacity(Self.historyCapacity)
    }

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.loop()
        }
        thread.name = "com.nadhir.dualstream.feedback"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    func updateGamepadState(_ newState: DSGamepadState) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        var immediateFlush = false

        lock.lock()
        let prev = latestState
        latestState = newState

        var hadButtonRelease = false
        let allButtons: [DSGamepadButtons] = [
            .cross, .circle, .square, .triangle,
            .dpadLeft, .dpadRight, .dpadUp, .dpadDown,
            .l1, .r1, .l3, .r3, .options, .share, .touchpad, .psHome
        ]

        // Record releases first, then presses (matching console history expectation)
        for passPressed in [false, true] {
            for btn in allButtons {
                let wasDown = prev.buttons.contains(btn)
                let isDown = newState.buttons.contains(btn)
                guard wasDown != isDown, isDown == passPressed else { continue }
                if let ev = DSGamepadWireFormatter.HistoryEvent.button(btn, value: isDown ? 0xFF : 0x00) {
                    pushHistoryLocked(ev)
                    immediateFlush = true
                    if !isDown { hadButtonRelease = true }
                }
            }
        }

        if prev.l2Analog != newState.l2Analog {
            pushHistoryLocked(.trigger(isRight: false, value: newState.l2Analog))
            immediateFlush = true
            if newState.l2Analog == 0 { hadButtonRelease = true }
        }

        if prev.r2Analog != newState.r2Analog {
            pushHistoryLocked(.trigger(isRight: true, value: newState.r2Analog))
            immediateFlush = true
            if newState.r2Analog == 0 { hadButtonRelease = true }
        }

        let prevTouches = [prev.touch0, prev.touch1]
        let newTouches = [newState.touch0, newState.touch1]
        for i in 0..<2 {
            let pT = prevTouches[i]
            let nT = newTouches[i]
            if pT != nT {
                let pid = UInt8(max(0, nT.isActive ? nT.id : pT.id))
                pushHistoryLocked(.touch(active: nT.isActive, pointerID: pid, x: nT.x, y: nT.y))
                immediateFlush = true
            }
        }

        if hadButtonRelease {
            // Schedule 20/50/100/200 ms tail resends so released buttons can never stick on Wi-Fi packet loss
            releaseResendDeadlinesNs = [
                nowNs + 20_000_000,
                nowNs + 50_000_000,
                nowNs + 100_000_000,
                nowNs + 200_000_000
            ]
        }

        if immediateFlush {
            pendingImmediateHistory = true
        }
        let changed = newState != prev
        lock.unlock()

        if changed { wake.signal() }

        if immediateFlush {
            flushHistoryNow()
        }
    }

    private func pushHistoryLocked(_ event: DSGamepadWireFormatter.HistoryEvent) {
        historyRing.insert(event, at: 0)
        if historyRing.count > Self.historyCapacity {
            historyRing.removeLast()
        }
    }

    private func flushHistoryNow() {
        var wireBytes = [UInt8]()
        var count: UInt8 = 0
        var seq: UInt16 = 0

        lock.lock()
        pendingImmediateHistory = false
        if !historyRing.isEmpty {
            wireBytes.reserveCapacity(historyRing.count * 5)
            for ev in historyRing {
                if ev.length >= 1 { wireBytes.append(ev.bytes.0) }
                if ev.length >= 2 { wireBytes.append(ev.bytes.1) }
                if ev.length >= 3 { wireBytes.append(ev.bytes.2) }
                if ev.length >= 4 { wireBytes.append(ev.bytes.3) }
                if ev.length >= 5 { wireBytes.append(ev.bytes.4) }
            }
            count = UInt8(historyRing.count)
            seq = historySeq
            historySeq &+= 1
        }
        lock.unlock()

        guard count > 0 else { return }
        wireBytes.withUnsafeBufferPointer { ptr in
            try? transport.sendFeedbackHistory(sequence: seq, eventCount: count, eventsPayload: ptr)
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
            if let firstDeadline = releaseResendDeadlinesNs.first, nowNs >= firstDeadline {
                releaseResendDeadlinesNs.removeFirst()
                dueHistoryTail = true
            }
            let sSeq: UInt16
            let sinceLast = nowNs &- lastStateSentNs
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
            lock.unlock()

            if !isRun { break }

            if dueHistoryTail {
                flushHistoryNow()
            }
            if shouldSendState {
                try? transport.sendFeedbackState(sequence: sSeq, state: curState)
            }

            // Sleep until the controller changes, at most 4 ms (periodic resend / release tail).
            _ = wake.wait(timeout: .now() + .milliseconds(4))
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

    public let configuration: DSSessionConfiguration
    public let logger: DSTelemetryLogger

    private let lock = DSUnfairLock()
    private var isStopped = false
    private var stage: StreamStage = .awaitingConnection
    private var negotiatedPlatform: DSConsolePlatform

    private var handshakeKey = Data(count: 16)
    private var didBytes = Data(count: 32)
    private var sessionKeyString: String = ""
    private var handshakeCipher: DSHandshakeCipher?
    private var ecdhAgreement: DSECDHKeyAgreement?

    private var controlChannel: DSControlChannel?
    private var internetConnection: DSInternetConnection?
    private var onLoginPasscodeSubmitted: (() -> Void)?
    private var takionTransport: DSTakionTransport?
    private var feedbackSender: DSFeedbackLoopSender?
    private let videoAssembler: DSVideoFrameAssembler
    private let audioReceiver = DSOpusAudioReceiver()
    private let microphoneSender = DSOpusMicrophoneSender()
    private var earlyStreamInfoPayload: Data?

    private var heartbeatTimer: DispatchSourceTimer?

    // Zero-hop media & event callbacks
    public var onEvent: ((DSSessionEvent) -> Void)?
    public var onVideoParameterSets: ((Data, UInt32, UInt32) -> Void)?
    public var onVideoFrame: ((UnsafeBufferPointer<UInt8>, DSAssembledVideoFrame) -> Bool)?
    public var onAudioConfigured: ((UInt32, UInt32) -> Void)?
    public var onAudioPCM: ((UnsafePointer<Int16>, Int) -> Void)?

    public init(configuration: DSSessionConfiguration, logger: DSTelemetryLogger = DSTelemetryLogger()) {
        self.configuration = configuration
        self.logger = logger
        self.negotiatedPlatform = configuration.platform
        self.videoAssembler = DSVideoFrameAssembler(
            codec: configuration.videoProfile.codec,
            requestIDROnFECFailure: configuration.requestIDROnFECFailure,
            logger: logger
        )

        setupMediaPipelines()
    }

    deinit {
        stop()
    }

    private func setupMediaPipelines() {
        videoAssembler.onParameterSetHeader = { [weak self] headerData, width, height in
            self?.onVideoParameterSets?(headerData, width, height)
        }
        videoAssembler.onVideoFrame = { [weak self] frameSlice, meta in
            guard let self else { return true }
            return self.onVideoFrame?(frameSlice, meta) ?? true
        }
        videoAssembler.onCorruptFrameRange = { [weak self] startSeq, endSeq in
            guard let self, let transport = self.takionTransport else { return }
            let msg = TakionWireProtobuf.encodeCorruptFrame(start: startSeq, end: endSeq)
            _ = try? transport.sendControlData(channel: 2, payload: msg)
        }
        videoAssembler.onRequestIDR = { [weak self] in
            guard let self, let transport = self.takionTransport else { return }
            let msg = TakionWireProtobuf.encodeIDRRequest()
            _ = try? transport.sendControlData(channel: 2, payload: msg)
        }

        audioReceiver.onFormatConfigured = { [weak self] channels, sampleRate in
            self?.onAudioConfigured?(channels, sampleRate)
        }
        audioReceiver.onPCMDecoded = { [weak self] pcmPtr, frameCount in
            self?.onAudioPCM?(pcmPtr, frameCount)
        }
    }

    // MARK: - Public Controls

    public func start() {
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runSessionBootstrap()
        }
    }

    public func stop(enterConsoleStandby: Bool = false) {
        lock.lock()
        let alreadyStopped = isStopped
        isStopped = true
        stage = .terminated
        let ctrl = controlChannel
        let transport = takionTransport
        let fb = feedbackSender
        let timer = heartbeatTimer
        let internet = internetConnection
        heartbeatTimer = nil
        lock.unlock()

        guard !alreadyStopped else { return }
        internet?.cancel()

        timer?.cancel()
        fb?.stop()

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
        if let internet {
            DispatchQueue.global(qos: .utility).async { internet.close() }
        }
    }

    public func updateGamepadState(_ state: DSGamepadState) {
        feedbackSender?.updateGamepadState(state)
    }

    public func requestIDRKeyframe() {
        videoAssembler.triggerManualIDRRequest()
    }

    public func submitLoginPasscode(_ passcode: String) {
        controlChannel?.submitLoginPasscode(passcode)
        onLoginPasscodeSubmitted?()
    }

    public func sendHomeButtonCommand() {
        controlChannel?.sendHomeCommand()
    }

    public func setMicrophoneMuted(_ muted: Bool) {
        controlChannel?.setMicrophoneMuted(muted)
    }

    public func submitMicrophonePCM(_ samples: UnsafeBufferPointer<Int16>) {
        guard let transport = takionTransport else { return }
        microphoneSender.submitPCMSamples(
            samples,
            isPS5: negotiatedPlatform.isPS5,
            transport: transport
        )
    }

    public func submitRemoteKeyboardText(_ text: String) {
        controlChannel?.submitRemoteKeyboardText(text)
    }

    public func closeRemoteKeyboard(accepted: Bool) {
        controlChannel?.closeRemoteKeyboard(accepted: accepted)
    }

    public func telemetrySnapshot() -> (fecRecovered: UInt64, framesLost: UInt64, waitingForIDR: Bool) {
        videoAssembler.telemetrySnapshot()
    }

    // MARK: - Bootstrap Pipeline

    private func runSessionBootstrap() async {
        do {
            // Check Apple Wireless Direct Link (`awdl0`) interference warning
            if ds_is_awdl_interface_running() {
                logger.log(
                    .info,
                    category: "Wi-Fi",
                    "Interface AWDL détectée : tampon noyau UDP 6 Mo et FEC immédiat activés contre les sauts AirDrop"
                )
            }

            // Prepare 32-byte client DID & 16-byte random session handshake key
            var did = [UInt8](repeating: 0, count: 32)
            let prefix: [UInt8] = [0x00, 0x18, 0x00, 0x00, 0x00, 0x07, 0x00, 0x40, 0x00, 0x80]
            for i in 0..<prefix.count { did[i] = prefix[i] }
            _ = did.withUnsafeMutableBufferPointer {
                SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress! + 10)
            }
            self.didBytes = Data(did)
            _ = handshakeKey.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
            }

            // Internet: PSN session, control hole punch and PSN registration first.
            var morningKey = configuration.morningKey
            if let target = configuration.internetTarget {
                if negotiatedPlatform == .ps5Unknown { negotiatedPlatform = .ps5 }
                if negotiatedPlatform == .ps4Unknown { negotiatedPlatform = .ps4Modern }
                let connection = DSInternetConnection(target: target, platform: negotiatedPlatform, logger: logger)
                lock.lock()
                internetConnection = connection
                let stoppedEarly = isStopped
                lock.unlock()
                if stoppedEarly { connection.close(); return }
                try connection.establish(accountIDBytes: target.accountIDBytes)
                guard !checkStopped() else { return }
                morningKey = connection.morningKey
            }

            // Step 1: Request Session Challenge Nonce over TCP 9295 (`/sie/ps5/rp/sess/init`)
            let challengeNonce = try internetConnection.map { try requestSessionNonceInternet($0) }
                ?? requestSessionNonceWithAutoRetry()
            guard !checkStopped() else { return }

            // Step 2: Derive AES-CFB128 Handshake Cipher & secp256k1 Keypair
            let hsCipher = try DSHandshakeCipher(
                authPlatform: negotiatedPlatform,
                nonce: challengeNonce,
                morningKey: morningKey
            )
            self.handshakeCipher = hsCipher
            self.ecdhAgreement = try DSECDHKeyAgreement()

            // Step 3: Connect Persistent Control Channel (`/sie/ps5/rp/sess/ctrl`) and await `session_id`
            let sessionKey = try await connectControlChannelAndAwaitSessionKey(cipher: hsCipher)
            self.sessionKeyString = sessionKey
            guard !checkStopped() else { return }

            // Step 4: Path-MTU / RTT. Our 9297 probe does not implement the full "senkusha" exchange
            // (version + BIG/BANG), so the console never completed it and it only cost ~2.2 s per
            // connection. chiaki-ng falls back to exactly these LAN values when senkusha fails.
            var probeResult: (mtuIn: UInt32, mtuOut: UInt32, rttUs: UInt64, dontFragment: Bool) = (1454, 1454, 1000, false)

            // Internet: punch the data hole and move the stream onto it.
            var dataSocket: Int32?
            if let connection = internetConnection {
                let fd = try openInternetStreamSocket(connection)
                dataSocket = fd
                // The uplink (e.g. a phone hotspot) can carry less than the LAN's 1454-byte packets.
                let limit = UInt32(min(1454, connection.udpPayloadLimit ?? 1280))
                probeResult = (limit, limit, 30_000, false)
                logger.log(.info, category: "Internet", "Taille de paquet limitée à \(limit) octets")
            }

            // Step 5: Connect High-Throughput Media Transport (UDP 9296, Takion v12 for PS5 / v9 for PS4)
            try startStreamConnection(
                mtuIn: probeResult.mtuIn,
                mtuOut: probeResult.mtuOut,
                rttUs: probeResult.rttUs,
                dontFragment: probeResult.dontFragment,
                adoptedSocket: dataSocket
            )
        } catch let dsErr as DualStreamError {
            guard !checkStopped() else { return }
            logger.log(.error, category: "Session", dsErr.localizedDescription)
            stop()
            onEvent?(.terminated(reason: .networkFailure, detail: dsErr.localizedDescription))
        } catch {
            guard !checkStopped() else { return }
            logger.log(.error, category: "Session", error.localizedDescription)
            stop()
            onEvent?(.terminated(reason: .networkFailure, detail: error.localizedDescription))
        }
    }

    /// `/sess/init` over RUDP, retrying once with the console's RP-Version on mismatch.
    private func requestSessionNonceInternet(_ connection: DSInternetConnection) throws -> Data {
        for attempt in 0..<2 {
            let (nonce, response) = try connection.requestSessionNonce(platform: negotiatedPlatform)
            if let nonce { return nonce }
            if attempt == 0, let serverVer = response.value(caseInsensitive: "RP-Version") {
                let adapted = DSConsolePlatform.fromRPVersion(serverVer, isPS5: negotiatedPlatform.isPS5)
                if !adapted.isUnknownVariant && adapted != negotiatedPlatform {
                    negotiatedPlatform = adapted
                    continue
                }
            }
            let reasonHex = response.value(caseInsensitive: "RP-Application-Reason") ?? ""
            throw DualStreamError.handshakeFailed(Self.describeApplicationReason(reasonHex, httpCode: response.statusCode))
        }
        throw DualStreamError.handshakeFailed("Impossible de négocier la version Remote Play avec la console")
    }

    /// Punches the data hole, then asks the console (over RUDP) to stream to it.
    private func openInternetStreamSocket(_ connection: DSInternetConnection) throws -> Int32 {
        guard let ctrl = controlChannel else { throw DualStreamError.invalidState("Canal de contrôle absent") }
        logger.log(.info, category: "Internet", "Ouverture du canal vidéo…")
        let fd = try connection.punchDataHole()
        let ack = DispatchSemaphore(value: 0)
        ctrl.onStreamConnectionSwitchAck = { ack.signal() }
        ctrl.sendSwitchToStreamConnection()
        guard ack.wait(timeout: .now() + 5) == .success else {
            throw DualStreamError.timeout("La console n'a pas basculé le flux vers le canal Internet")
        }
        return fd
    }

    private func checkStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    /// The console still holds the previous session for a few seconds after a disconnect
    /// (or refuses TCP 9295 briefly): wait and retry instead of failing.
    private struct ConsoleBusyError: Error { let message: String }

    private func requestSessionNonceWithAutoRetry() throws -> Data {
        let deadline = Date().addingTimeInterval(20)
        var announced = false
        while true {
            do {
                return try requestSessionNonceOnce()
            } catch let busy as ConsoleBusyError {
                guard Date() < deadline, !checkStopped() else {
                    throw DualStreamError.handshakeFailed(busy.message)
                }
                if !announced {
                    announced = true
                    logger.log(.info, category: "Session", "La console termine la session précédente, nouvelle tentative…")
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
    }

    private func requestSessionNonceOnce() throws -> Data {
        if negotiatedPlatform == .ps4Unknown {
            negotiatedPlatform = .ps4Modern
        } else if negotiatedPlatform == .ps5Unknown {
            negotiatedPlatform = .ps5
        }

        for attempt in 0..<2 {
            let initPath: String
            if negotiatedPlatform.isPS5 {
                initPath = "/sie/ps5/rp/sess/init"
            } else if negotiatedPlatform == .ps4Legacy8 || negotiatedPlatform == .ps4Legacy9 {
                initPath = "/sce/rp/session"
            } else {
                initPath = "/sie/ps4/rp/sess/init"
            }

            let trimmedRegKey = configuration.registKey.prefix(while: { $0 != 0 })
            let regKeyHex = trimmedRegKey.hexString
            let rpVer = negotiatedPlatform.rpVersionHeader ?? "1.0"

            let reqText = "GET \(initPath) HTTP/1.1\r\n"
                + "Host: \(configuration.hostAddress):9295\r\n"
                + "User-Agent: remoteplay Windows\r\n"
                + "Connection: close\r\n"
                + "Content-Length: 0\r\n"
                + "RP-Registkey: \(regKeyHex)\r\n"
                + "Rp-Version: \(rpVer)\r\n\r\n"

            let respData: Data
            do {
                respData = try DSConsolePairingClient.sendTCPRequestAndReadAll(
                    hostAddress: configuration.hostAddress,
                    port: DSRemotePortMap.port(9295, host: configuration.hostAddress),
                    request: Data(reqText.utf8),
                    timeoutMs: 5000
                )
            } catch let err as DualStreamError {
                // Port 9295 is briefly closed while the console tears down the previous session.
                if err.localizedDescription.contains("refusée") {
                    throw ConsoleBusyError(message: err.localizedDescription)
                }
                throw err
            }

            let headSlice: Data
            if let sep = respData.range(of: Data("\r\n\r\n".utf8)) {
                headSlice = respData.subdata(in: 0..<sep.lowerBound)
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

            // Auto-adapt RP-Version if console reports its firmware protocol version
            if attempt == 0,
               let serverVer = parsed.value(caseInsensitive: "RP-Version") {
                let adapted = DSConsolePlatform.fromRPVersion(serverVer, isPS5: negotiatedPlatform.isPS5)
                if !adapted.isUnknownVariant && adapted != negotiatedPlatform {
                    negotiatedPlatform = adapted
                    continue
                } else if serverVer == "5.0" && !negotiatedPlatform.isPS5 {
                    negotiatedPlatform = .ps4Legacy9
                    continue
                }
            }

            let reasonHex = parsed.value(caseInsensitive: "RP-Application-Reason") ?? ""
            let reasonCode = UInt32(reasonHex.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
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
            return "Console non associée à ce Mac. Relancez l'association PIN."
        case 0x80108b10:
            return "Une autre session Remote Play est déjà active sur cette PlayStation."
        case 0x80108b15:
            return "La dernière session sur la console a planté ; patientez quelques secondes ou redémarrez la console."
        case 0x80108b11:
            return "Version du protocole Remote Play incompatible."
        default:
            return hex.isEmpty
                ? "Session refusée par la console (HTTP \(httpCode))"
                : "Session refusée par la console (code 0x\(hex))"
        }
    }

    private func connectControlChannelAndAwaitSessionKey(cipher: DSHandshakeCipher) async throws -> String {
        let internet = internetConnection
        let ctrl = DSControlChannel(
            hostAddress: internet?.consoleAddress ?? configuration.hostAddress,
            platform: negotiatedPlatform,
            codec: configuration.videoProfile.codec,
            registKey: internet?.registKey ?? configuration.registKey,
            didBytes: didBytes,
            cipher: cipher,
            enableDualSense: configuration.enableDualSenseFeatures,
            enableKeyboard: configuration.enableKeyboard,
            logger: logger,
            rudp: internet?.rudp,
            rudpHostHeader: internet.map { "\($0.consoleAddress):\($0.controlPort)" } ?? ""
        )
        self.controlChannel = ctrl

        return try await withCheckedThrowingContinuation { continuation in
            let resumeLock = NSLock()
            var resumed = false

            func finishOnce(_ result: Result<String, Error>) {
                resumeLock.lock()
                let shouldResume = !resumed
                resumed = true
                resumeLock.unlock()
                if shouldResume {
                    continuation.resume(with: result)
                }
            }

            ctrl.onSessionIDReceived = { sessionKey in
                finishOnce(.success(sessionKey))
            }

            // chiaki-ng waits 5 s for the session ID, then falls back to a local one.
            // A PIN prompt suspends that wait until the PIN has been submitted.
            let fallbackLock = NSLock()
            var fallbackGeneration = 0
            func scheduleFallback(after seconds: Double) {
                fallbackLock.lock()
                fallbackGeneration += 1
                let generation = fallbackGeneration
                fallbackLock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                    fallbackLock.lock()
                    let current = generation == fallbackGeneration
                    fallbackLock.unlock()
                    guard current, let self, !self.checkStopped() else { return }
                    ctrl.applyFallbackSessionID()
                }
            }
            func suspendFallback() {
                fallbackLock.lock()
                fallbackGeneration += 1
                fallbackLock.unlock()
            }
            self.onLoginPasscodeSubmitted = { scheduleFallback(after: 5) }

            ctrl.onLoginPINRequested = { [weak self] incorrect in
                guard let self else { return }
                suspendFallback()
                if !incorrect, let savedPin = self.configuration.loginPasscode, !savedPin.isEmpty {
                    ctrl.submitLoginPasscode(savedPin)
                    scheduleFallback(after: 5)
                } else {
                    self.onEvent?(.loginPasscodeRequested(previousIncorrect: incorrect))
                }
            }

            ctrl.onRemoteKeyboardOpened = { [weak self] in
                self?.onEvent?(.remoteKeyboardOpened(initialText: ""))
            }

            ctrl.onRemoteKeyboardClosed = { [weak self] in
                self?.onEvent?(.remoteKeyboardClosed)
            }

            ctrl.onChannelClosed = { [weak self] reason in
                finishOnce(.failure(DualStreamError.disconnected(reason ?? "Canal de contrôle fermé")))
                guard let self, !self.checkStopped() else { return }
                self.stop()
                self.onEvent?(.terminated(reason: .controlChannelFailed, detail: reason))
            }

            do {
                try ctrl.connectAndStart()
            } catch {
                finishOnce(.failure(error))
                return
            }
            scheduleFallback(after: 5)

            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(15)) {
                finishOnce(.failure(DualStreamError.timeout("Délai dépassé en attente de l'identifiant de session PS5/PS4")))
            }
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
        let protoVersion: UInt8 = negotiatedPlatform.isPS5 ? 12 : 9
        let transport = DSTakionTransport(
            protocolVersion: protoVersion,
            hostAddress: internetConnection?.consoleAddress ?? configuration.hostAddress,
            port: internetConnection == nil ? DSRemotePortMap.port(9296, host: configuration.hostAddress) : 9296,
            expectCrypto: true,
            dontFragment: dontFragment,
            logger: logger,
            adoptedSocket: adoptedSocket
        )
        self.takionTransport = transport

        let pathMTU = min(mtuIn, mtuOut)

        transport.onPeriodicTick = { [weak self] in
            self?.videoAssembler.pollTimeouts()
        }

        transport.onMediaUnit = { [weak self] unit in
            guard let self else { return }
            if unit.isVideo {
                if !self.configuration.mediaMuteFlags.contains(.videoMuted) {
                    self.videoAssembler.ingestMediaUnit(unit)
                }
            } else if !self.configuration.mediaMuteFlags.contains(.audioMuted) || unit.isHaptics {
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
                var reason = transport?.lastDisconnectReason ?? "Flux UDP Takion interrompu"
                if let ctrl = self.controlChannel, ctrl.usedFallbackSessionID,
                   let status = ctrl.lastLoginStatus, status != 0 {
                    reason = "la PS5 n'a pas ouvert la session de jeu (état \(status)). Regardez l'écran de la console "
                        + "(choix de l'utilisateur, message ou mise à jour en attente) puis réessayez ; "
                        + "si rien ne s'affiche, redémarrez la PS5"
                }
                self.logger.log(.error, category: "Session", "Flux interrompu : \(reason)")
                self.stop()
                self.onEvent?(.terminated(reason: .streamTransportDisconnected, detail: reason))
            case .controlData(let subtype, let payload):
                self.handleStreamControlData(subtype: subtype, payload: payload)
            case .dataAck:
                break
            }
        }

        try transport.connect()
    }

    private func handleStreamTakionConnected(pathMTU: UInt32, rttUs: UInt64) {
        guard let transport = takionTransport,
              let hsCipher = handshakeCipher,
              let ecdh = ecdhAgreement else { return }

        do {
            let launchSpecB64 = try DSLaunchSpecBuilder.buildEncryptedBase64(
                platform: negotiatedPlatform,
                videoProfile: configuration.videoProfile,
                mtu: pathMTU,
                rttMicroseconds: rttUs,
                handshakeKey: handshakeKey,
                handshakeCipher: hsCipher
            )

            let sig = ecdh.localPublicKeySignature(handshakeKey: handshakeKey)
            let bigData = TakionWireProtobuf.encodeBig(
                clientVersion: UInt32(transport.protocolVersion),
                sessionKey: sessionKeyString,
                launchSpec: launchSpecB64,
                encryptedKey: Data([0, 0, 0, 0]),
                ecdhPubKey: ecdh.localPublicKey,
                ecdhSignature: sig
            )

            lock.lock()
            stage = .awaitingBang
            lock.unlock()

            try transport.sendProtobufMessage(bigData, channel: 1, pathMTU: pathMTU)
        } catch {
            logger.log(.error, category: "Stream", "Échec d'envoi BIG : \(error.localizedDescription)")
            stop()
            onEvent?(.terminated(reason: .streamTransportDisconnected, detail: error.localizedDescription))
        }
    }

    private func handleStreamControlData(subtype: DSTakionControlSubtype, payload: Data) {
        switch subtype {
        case .protobuf:
            handleStreamProtobuf(payload)
        case .rumble:
            guard payload.count >= 3 else { return }
            onEvent?(.rumbleChanged(left: payload[1], right: payload[2]))
        case .triggerEffects:
            guard payload.count >= 25 else { return }
            let leftType = payload[1]
            let rightType = payload[2]
            let leftData = Array(payload.subdata(in: 5..<15))
            let rightData = Array(payload.subdata(in: 15..<25))
            onEvent?(.adaptiveTriggersUpdated(leftMode: leftType, leftParams: leftData, rightMode: rightType, rightParams: rightData))
        case .padInfo:
            if payload.count >= 13 {
                let idx = payload[8]
                let r = payload[9]
                let g = payload[10]
                let b = payload[11]
                onEvent?(.playerSlotChanged(idx))
                onEvent?(.lightbarUpdated(red: r, green: g, blue: b))
            }
        }
    }

    private func handleStreamProtobuf(_ payload: Data) {
        guard let decoded = TakionWireProtobuf.decode(payload) else { return }

        if decoded.type == .disconnect {
            let reason = decoded.disconnectReason ?? "Déconnecté par la PlayStation"
            guard !checkStopped() else { return }
            stop()
            let termReason: DSSessionTerminationReason = reason.localizedCaseInsensitiveContains("shutting down")
                ? .consoleEnteredSleep
                : .streamTransportDisconnected
            onEvent?(.terminated(reason: termReason, detail: reason))
            return
        }

        lock.lock()
        let currentStage = stage
        lock.unlock()

        switch currentStage {
        case .awaitingBang:
            if decoded.type == .streamInfo {
                earlyStreamInfoPayload = payload
                return
            }
            guard decoded.type == .bang, let bang = decoded.bang else { return }
            guard bang.versionAccepted, bang.encryptedKeyAccepted else {
                stop()
                onEvent?(.terminated(reason: .streamTransportDisconnected, detail: "Paramètres de chiffrement Takion refusés par la console"))
                return
            }

            do {
                guard let ecdh = ecdhAgreement, let transport = takionTransport else { return }
                let secret = try ecdh.deriveSharedSecret(
                    remotePublicKey: bang.ecdhPubKey,
                    handshakeKey: handshakeKey,
                    remoteSignature: bang.ecdhSignature
                )
                let localStreamCipher = try DSStreamCipher(
                    streamIndex: 2,
                    handshakeKey: handshakeKey,
                    sharedSecret: secret
                )
                let remoteStreamCipher = try DSStreamCipher(
                    streamIndex: 3,
                    handshakeKey: handshakeKey,
                    sharedSecret: secret
                )

                lock.lock()
                stage = .awaitingStreamInfo
                let pendingStreamInfo = earlyStreamInfoPayload
                earlyStreamInfoPayload = nil
                lock.unlock()

                // Install hardware AES-CTR + GMAC stream ciphers IMMEDIATELY on the RX thread
                transport.installStreamCiphers(local: localStreamCipher, remote: remoteStreamCipher)

                if let pendingStreamInfo {
                    handleStreamProtobuf(pendingStreamInfo)
                }
            } catch {
                stop()
                onEvent?(.terminated(reason: .streamTransportDisconnected, detail: "Échec de dérivation ECDH secp256k1 : \(error.localizedDescription)"))
            }

        case .awaitingStreamInfo:
            guard decoded.type == .streamInfo, let info = decoded.streamInfo else { return }
            guard let transport = takionTransport else { return }

            if let audioHead = DSAudioStreamHeader(wireData: info.audioHeader) {
                audioReceiver.configure(with: audioHead)
            }

            let videoProfiles = info.resolutions.map {
                DSVideoStreamProfile(width: $0.width, height: $0.height, parameterSetHeader: $0.headerBytes)
            }
            videoAssembler.configureProfiles(videoProfiles)

            // 1. Send STREAMINFOACK on SCTP channel 9
            let ackBytes = TakionWireProtobuf.encodeStreamInfoAck()
            _ = try? transport.sendControlData(channel: 9, payload: ackBytes)

            // 2. Announce DualSense / DualShock 4 controller connection on channel 1
            let ctrlConn = TakionWireProtobuf.encodeControllerConnection(
                isDualSense: configuration.enableDualSenseFeatures
            )
            _ = try? transport.sendControlData(channel: 1, payload: ctrlConn)

            // 3. Announce upstream Opus 48 kHz microphone capability on channel 1
            let micInfo = TakionWireProtobuf.encodeMicStreamInfo(
                audioHeader: DSAudioStreamHeader.microphoneDefaultWireBytes()
            )
            _ = try? transport.sendControlData(channel: 1, payload: micInfo)

            // 4. Start 125 Hz Gamepad Feedback Sender + 200 ms Congestion / 1 s Heartbeat Timer
            let fb = DSFeedbackLoopSender(transport: transport)
            self.feedbackSender = fb
            fb.start()
            startHeartbeatAndCongestionLoop()

            lock.lock()
            stage = .activeStreaming
            lock.unlock()

            onEvent?(.streamConnected)

        case .activeStreaming:
            if decoded.type == .connectionQuality, let q = decoded.connectionQuality {
                logger.log(
                    .debug,
                    category: "QoS",
                    "Console target=\(q.targetBitrate) kbps, rtt=\(q.rtt) ms, loss=\(q.upstreamLoss)"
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

    private func recordNetworkSample(received: UInt16, lost: UInt16, bytes: UInt64, intervalSeconds: Double) {
        let mbps = Double(bytes) * 8.0 / intervalSeconds / 1_000_000.0
        let total = Double(received) + Double(lost)
        let loss = total > 0 ? Double(lost) / total : 0
        networkStatsLock.lock()
        smoothedBitrateMbps = smoothedBitrateMbps == 0 ? mbps : smoothedBitrateMbps * 0.8 + mbps * 0.2
        smoothedLossRatio = smoothedLossRatio * 0.8 + loss * 0.2
        networkStatsLock.unlock()
    }

    /// Measured incoming media bitrate (Mbps) and real (uncapped) packet loss ratio, smoothed.
    public func networkSnapshot() -> (bitrateMbps: Double, packetLossRatio: Double) {
        networkStatsLock.lock()
        defer { networkStatsLock.unlock() }
        return (smoothedBitrateMbps, smoothedLossRatio)
    }

    private func startHeartbeatAndCongestionLoop() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        var tickCount = 0
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, !self.checkStopped(), let transport = self.takionTransport else { return }
            tickCount += 1

            let stats = transport.drainCongestionCountersWithBytes()
            self.recordNetworkSample(received: stats.received, lost: stats.lost, bytes: stats.bytes, intervalSeconds: 0.2)
            let reportedLost = DSTakionTransport.cappedLossForReport(
                received: stats.received,
                lost: stats.lost,
                maxRatio: self.configuration.maxReportedPacketLoss
            )
            try? transport.sendCongestionReport(received: stats.received, lost: reportedLost)

            if tickCount % 5 == 0 { // Every 1.0 second
                let hb = TakionWireProtobuf.encodeHeartbeat()
                _ = try? transport.sendControlData(channel: 1, payload: hb)
            }
        }
        self.heartbeatTimer = timer
        timer.resume()
    }
}

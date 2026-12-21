import Foundation
import Darwin

/// What is needed to reach a console through PSN instead of the local network.
public struct DSInternetTarget: Sendable {
    public var accessToken: String
    public var accountIDBytes: Data
    public var consoleDUIDHex: String

    public init(accessToken: String, accountIDBytes: Data, consoleDUIDHex: String) {
        self.accessToken = accessToken
        self.accountIDBytes = accountIDBytes
        self.consoleDUIDHex = consoleDUIDHex
    }
}

/// A console reached over the Internet: PSN session + punched control socket running RUDP.
final class DSInternetConnection: @unchecked Sendable {
    let holepunch: DSPSNHolepunchSession

    private let lock = DSUnfairLock()
    private var _rudp: DSRUDPChannel?
    private var _isClosed = false
    private var _registKey = Data(count: 16)
    private var _morningKey = Data(count: 16)
    private var _udpPayloadLimit: Int?
    private var _autoPairedConsole: DSPairedConsole?
    private var _resolvedNickname: String?

    private let platform: DSConsolePlatform
    private let logger: DSTelemetryLogger?

    var rudp: DSRUDPChannel? { lock.withLock { _rudp } }
    var registKey: Data { lock.withLock { _registKey } }
    var morningKey: Data { lock.withLock { _morningKey } }
    var udpPayloadLimit: Int? { lock.withLock { _udpPayloadLimit } }
    var autoPairedConsole: DSPairedConsole? { lock.withLock { _autoPairedConsole } }
    var resolvedNickname: String? { lock.withLock { _resolvedNickname } }

    var consoleAddress: String { holepunch.consoleAddress }
    var controlPort: UInt16 { holepunch.controlPort }

    init(target: DSInternetTarget, platform: DSConsolePlatform, logger: DSTelemetryLogger?) {
        self.platform = platform
        self.logger = logger
        self.holepunch = DSPSNHolepunchSession(
            accessToken: target.accessToken,
            consoleDUIDHex: target.consoleDUIDHex,
            isPS5: platform.isPS5,
            logger: logger
        )
    }

    /// PSN session, control hole punch and PSN registration.
    func establish(accountIDBytes: Data) throws {
        logger?.log(.info, category: "Internet", "Connexion à la console via PSN…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let probed = DSPSNHolepunchSession.probeUDPPayloadLimit()
            self?.lock.withLock {
                self?._udpPayloadLimit = probed
            }
        }

        try holepunch.createSession()
        try holepunch.startSession()
        let fd = try holepunch.punchHole(.control)

        let channel: DSRUDPChannel = try lock.withLock {
            if _isClosed {
                Darwin.close(fd)
                throw DualStreamError.canceled
            }
            let c = DSRUDPChannel(socketFD: fd)
            _rudp = c
            return c
        }
        try register(rudp: channel, accountIDBytes: accountIDBytes)
    }

    /// PSN registration over RUDP: proves we are the account signed in on the console and
    /// returns the session keys (no PIN needed, customData1 replaces it).
    private func register(rudp: DSRUDPChannel, accountIDBytes: Data) throws {
        var outer = [UInt8](repeating: UInt8(ascii: "A"), count: 0x1E0)
        let key0Off = Int(outer[0x18D] & 0x1F)
        let key1Off = Int(outer[0x00] >> 3)
        let seed = DSPSNHolepunchSession.randomBytes(16)
        let (cipher, token) = try DSHandshakeCipher.psnRegistration(
            platform: platform,
            seedVector: seed,
            key0Offset: key0Off,
            key1Offset: key1Off,
            customData1: holepunch.customData1,
            data1: holepunch.data1,
            data2: holepunch.data2
        )
        for i in 0..<8 {
            outer[0xC7 + i] = token[token.startIndex + 8 + i]
            outer[0x191 + i] = token[token.startIndex + i]
        }
        let inner = "Client-Type: \(DSConsolePairingClient.modernClientType)\r\nNp-AccountId: \(accountIDBytes.base64EncodedString())\r\n"
        var body = Data(outer)
        body.append(try cipher.encrypt(counter: 0, data: Data(inner.utf8)))

        let path = platform.isPS5 ? "/sie/ps5/rp/sess/rgst" : "/sie/ps4/rp/sess/rgst"
        let head = "POST \(path) HTTP/1.1\r\n HTTP/1.1\r\n"
            + "HOST: \(holepunch.clientLocalIP)\r\n"
            + "User-Agent: remoteplay Windows\r\n"
            + "Connection: close\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "RP-Version: \(platform.rpVersionHeader ?? "1.0")\r\n\r\n"
        var request = Data(head.utf8)
        request.append(body)

        var remoteCounter = try rudp.handshake()
        let (header, rest) = try rudp.sendReceiveHTTP(remoteCounter: &remoteCounter, request: Array(request))
        rudp.finish(remoteCounter: remoteCounter)

        guard let response = DSWireHTTPMessage.parseResponse(from: header.dropLast(4)) else {
            throw DualStreamError.protocolError("Réponse d'enregistrement PSN illisible")
        }
        guard response.statusCode == 200 else {
            let reason = response.value(caseInsensitive: "RP-Application-Reason") ?? "\(response.statusCode)"
            let consoleLabel = platform.isPS5 ? "PS5" : "PS4"
            throw DualStreamError.handshakeFailed(DSLf("La console a refusé la connexion PSN (code %@). Vérifiez que la %@ utilise le même compte PSN.", "\(reason)", consoleLabel))
        }
        let contentLength = Int(response.value(caseInsensitive: "Content-Length") ?? "") ?? rest.count
        guard contentLength > 0, rest.count >= contentLength else {
            throw DualStreamError.protocolError("Réponse d'enregistrement PSN tronquée")
        }
        let decrypted = try cipher.decrypt(counter: 0, data: rest.prefix(contentLength))
        let kv = DSWireHTTPMessage.parseKeyValueLines(from: decrypted)
        let regField = platform.isPS5 ? "PS5-RegistKey" : "PS4-RegistKey"
        guard let regHex = kv[regField], let reg = Data(hexEncoded: regHex),
              let rpHex = kv["RP-Key"], let morning = Data(hexEncoded: rpHex), morning.count == 16 else {
            throw DualStreamError.protocolError("Clés absentes de l'enregistrement PSN")
        }
        var padded = Data(count: 16)
        padded.replaceSubrange(0..<min(16, reg.count), with: reg.prefix(16))

        let macField = platform.isPS5 ? "PS5-Mac" : "PS4-Mac"
        let nickField = platform.isPS5 ? "PS5-Nickname" : "PS4-Nickname"
        let nickname = (kv[nickField] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var paired: DSPairedConsole?
        if let macHex = kv[macField], let macData = Data(hexEncoded: macHex), macData.count == 6 {
            paired = DSPairedConsole(
                platform: platform,
                serverMAC: macData,
                serverNickname: nickname.isEmpty ? (platform.isPS5 ? "PlayStation 5" : "PlayStation 4") : nickname,
                registKey: padded,
                morningKey: morning
            )
        }

        lock.withLock {
            _registKey = padded
            _morningKey = morning
            _autoPairedConsole = paired
            _resolvedNickname = nickname.isEmpty ? nil : nickname
        }
        logger?.log(.info, category: "Internet", "Enregistrement PSN accepté par la console")
    }

    /// `/sess/init` over RUDP: returns the nonce, or the console's RP-Version on mismatch.
    func requestSessionNonce(platform: DSConsolePlatform) throws -> (nonce: Data?, response: DSWireHTTPMessage) {
        guard let rudp = self.rudp else { throw DualStreamError.invalidState("Canal RUDP fermé") }
        let path = platform.isPS5 ? "/sie/ps5/rp/sess/init" : "/sie/ps4/rp/sess/init"
        let regHex = self.registKey.prefix(while: { $0 != 0 }).hexLower
        let hostField = consoleAddress.contains(":") && !consoleAddress.hasPrefix("[")
            ? "[\(consoleAddress)]:\(controlPort)"
            : "\(consoleAddress):\(controlPort)"
        let req = "GET \(path) HTTP/1.1\r\n"
            + "Host: \(hostField)\r\n"
            + "User-Agent: remoteplay Windows\r\n"
            + "Connection: close\r\n"
            + "Content-Length: 0\r\n"
            + "RP-Registkey: \(regHex)\r\n"
            + "Rp-Version: \(platform.rpVersionHeader ?? "1.0")\r\n\r\n"
        var remoteCounter = try rudp.handshake()
        let (header, _) = try rudp.sendReceiveHTTP(remoteCounter: &remoteCounter, request: Array(req.utf8))
        rudp.finish(remoteCounter: remoteCounter)
        guard let parsed = DSWireHTTPMessage.parseResponse(from: header.dropLast(4)) else {
            throw DualStreamError.handshakeFailed("Réponse d'initialisation console invalide (Internet)")
        }
        if parsed.statusCode == 200, let b64 = parsed.value(caseInsensitive: "RP-Nonce"),
           let nonce = Data(base64Encoded: b64), nonce.count == 16 {
            return (nonce, parsed)
        }
        return (nil, parsed)
    }

    /// Second hole punch for the Takion stream.
    func punchDataHole() throws -> Int32 {
        let fd = try holepunch.punchHole(.data)
        let closed = lock.withLock { _isClosed }
        if closed {
            Darwin.close(fd)
            throw DualStreamError.canceled
        }
        return fd
    }

    func cancel() {
        holepunch.cancel()
    }

    func close() {
        let channelToClose = lock.withLock { () -> DSRUDPChannel? in
            _isClosed = true
            let c = _rudp
            _rudp = nil
            return c
        }
        holepunch.close()
        channelToClose?.close()
    }
}

/// Wakes a console over the Internet through PSN, the way the official app does when the console is
/// not on the local network: a remote play session is created and PSN sends the "remotePlay"
/// command to the console, which powers on from rest mode to join it. The session is left as soon
/// as the console has joined, so the console stays awake on its home screen.
public enum DSPSNConsoleWaker {
    public static func wake(target: DSInternetTarget, isPS5: Bool, logger: DSTelemetryLogger?) throws {
        let holepunch = DSPSNHolepunchSession(
            accessToken: target.accessToken,
            consoleDUIDHex: target.consoleDUIDHex,
            isPS5: isPS5,
            logger: logger
        )
        defer { holepunch.close() }
        logger?.log(.info, category: "Internet", "Réveil de la console via PSN…")
        try holepunch.createSession()
        try holepunch.startSession()
        logger?.log(.info, category: "Internet", "Console réveillée via PSN")
    }
}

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
/// Port of the chiaki-ng flow (streamsession.cpp + session.c + regist.c PSN branches).
final class DSInternetConnection: @unchecked Sendable {
    private static let modernClientType = "dabfa2ec873de5839bee8d3f4c0239c4282c07c25c6077a2931afcf0adc0d34f"

    let holepunch: DSPSNHolepunchSession
    private(set) var rudp: DSRUDPChannel?
    private let platform: DSConsolePlatform
    private let logger: DSTelemetryLogger?

    /// Keys returned by the PSN registration (used for the session like LAN pairing keys).
    private(set) var registKey = Data(count: 16)
    private(set) var morningKey = Data(count: 16)
    /// Largest UDP payload the local uplink carries without fragmentation.
    private(set) var udpPayloadLimit: Int?

    var consoleAddress: String { holepunch.consoleAddress }
    var controlPort: UInt16 { holepunch.controlPort }

    init(target: DSInternetTarget, platform: DSConsolePlatform, logger: DSTelemetryLogger?) {
        self.platform = platform
        self.logger = logger
        holepunch = DSPSNHolepunchSession(accessToken: target.accessToken, consoleDUIDHex: target.consoleDUIDHex,
                                         isPS5: platform.isPS5, logger: logger)
    }

    /// PSN session, control hole punch and PSN registration.
    func establish(accountIDBytes: Data) throws {
        logger?.log(.info, category: "Internet", "Connexion à la console via PSN…")
        let mtuProbe = Thread { [weak self] in
            self?.udpPayloadLimit = DSPSNHolepunchSession.probeUDPPayloadLimit()
        }
        mtuProbe.start()

        try holepunch.createSession()
        try holepunch.startSession()
        let fd = try holepunch.punchHole(.control)
        let channel = DSRUDPChannel(socketFD: fd, logger: logger)
        rudp = channel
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
            platform: platform, seedVector: seed, key0Offset: key0Off, key1Offset: key1Off,
            customData1: holepunch.customData1, data1: holepunch.data1, data2: holepunch.data2)
        for i in 0..<8 {
            outer[0xC7 + i] = token[token.startIndex + 8 + i]
            outer[0x191 + i] = token[token.startIndex + i]
        }
        let inner = "Client-Type: \(Self.modernClientType)\r\nNp-AccountId: \(accountIDBytes.base64EncodedString())\r\n"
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
            throw DualStreamError.handshakeFailed("La console a refusé la connexion PSN (code \(reason)). Vérifiez que la PS5 utilise le même compte PSN.")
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
        registKey = padded
        morningKey = morning
        logger?.log(.info, category: "Internet", "Enregistrement PSN accepté par la console")
    }

    /// `/sess/init` over RUDP: returns the nonce, or the console's RP-Version on mismatch.
    func requestSessionNonce(platform: DSConsolePlatform) throws -> (nonce: Data?, response: DSWireHTTPMessage) {
        guard let rudp else { throw DualStreamError.invalidState("Canal RUDP fermé") }
        let path = platform.isPS5 ? "/sie/ps5/rp/sess/init" : "/sie/ps4/rp/sess/init"
        let regHex = registKey.prefix(while: { $0 != 0 }).hexString
        let req = "GET \(path) HTTP/1.1\r\n"
            + "Host: \(consoleAddress):\(controlPort)\r\n"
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
        try holepunch.punchHole(.data)
    }

    func cancel() {
        holepunch.cancel()
    }

    func close() {
        holepunch.close()
        rudp?.close()
        rudp = nil
    }
}

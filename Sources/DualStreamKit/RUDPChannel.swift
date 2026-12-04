import Foundation
import Darwin

// MARK: - RUDP (reliable UDP used by the PS5 over the Internet)
//
// Port of chiaki-ng lib/src/remote/rudp.c + rudpsendbuffer.c. Over the Internet the console does
// not open TCP 9295: regist, session request and the control channel all travel as RUDP messages
// on the hole-punched control socket. A message is
//   u16 size (0xC000 | header+data length) | u32 0x244F244F | u16 type | data [| sub-message]
// Control messages are retransmitted every 400 ms until the console acknowledges them.

struct DSRUDPMessage {
    var type: UInt16
    var data: [UInt8]

    /// High byte of the type, the field the console actually switches on.
    var subtype: UInt8 { UInt8(type >> 8) }
    /// The console's sequence counter in this message, plus one (what we acknowledge).
    var remoteCounter: UInt16 {
        data.count >= 2 ? (UInt16(data[0]) << 8 | UInt16(data[1])) &+ 1 : 0
    }
}

final class DSRUDPChannel: @unchecked Sendable {
    enum PacketType: UInt16 {
        case initRequest = 0x8030
        case initResponse = 0xD000
        case cookieRequest = 0x9030
        case cookieResponse = 0xA030
        case sessionMessage = 0x2030
        case streamConnectionSwitchAck = 0x242E
        case ack = 0x2430
        case ctrlMessage = 0x0230
        case finish = 0xC000
    }

    private static let constant: UInt32 = 0x244F_244F
    private static let resendIntervalNs: UInt64 = 400_000_000
    private static let maxResends = 25

    let socketFD: Int32
    private let logger: DSTelemetryLogger?
    private let lock = DSUnfairLock()
    private var counter: UInt16
    private let header: UInt32

    private struct PendingPacket {
        var seq: UInt16
        var bytes: [UInt8]
        var lastSendNs: UInt64
        var tries: Int
    }
    private var pending: [PendingPacket] = []

    init(socketFD: Int32, logger: DSTelemetryLogger?) {
        self.socketFD = socketFD
        self.logger = logger
        counter = UInt16(UInt32.random(in: 0..<0x5E00) + 0x1FF)
        header = UInt32.random(in: 0...UInt32.max) &+ 0x8000
    }

    // MARK: Serialization

    private static func frame(type: UInt16, data: [UInt8], declaredLength: Int? = nil) -> [UInt8] {
        let length = declaredLength ?? (8 + data.count)
        var out: [UInt8] = []
        out.reserveCapacity(8 + data.count)
        let size = UInt16(0xC000 | (length & 0x0FFF))
        out.append(UInt8(size >> 8)); out.append(UInt8(size & 0xFF))
        out.append(UInt8(constant >> 24)); out.append(UInt8((constant >> 16) & 0xFF))
        out.append(UInt8((constant >> 8) & 0xFF)); out.append(UInt8(constant & 0xFF))
        out.append(UInt8(type >> 8)); out.append(UInt8(type & 0xFF))
        out.append(contentsOf: data)
        return out
    }

    static func parse(_ bytes: [UInt8]) -> [DSRUDPMessage] {
        var messages: [DSRUDPMessage] = []
        var offset = 0
        while bytes.count - offset >= 8 {
            let length = Int((UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])) & 0x0FFF)
            let type = UInt16(bytes[offset + 6]) << 8 | UInt16(bytes[offset + 7])
            let remaining = bytes.count - offset - 8
            let dataSize = length > 8 ? min(length - 8, remaining) : 0
            let start = offset + 8
            messages.append(DSRUDPMessage(type: type, data: Array(bytes[start..<(start + dataSize)])))
            offset = start + dataSize
        }
        return messages
    }

    private func nextCounter() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let c = counter
        counter = counter == UInt16.max ? 0 : counter + 1
        return c
    }

    private var currentCounter: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return counter
    }

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    // MARK: Sending

    @discardableResult
    func sendRaw(_ bytes: [UInt8]) -> Bool {
        Darwin.send(socketFD, bytes, bytes.count, 0) == bytes.count
    }

    func sendInit() {
        let data = Self.be16(nextCounter()) + [0x0B, 0x01, 0x01, 0x00, 0x01, 0x00] + Self.be32(header) + [0x05, 0x82]
        sendRaw(Self.frame(type: PacketType.initRequest.rawValue, data: data))
    }

    func sendCookie(_ initResponse: [UInt8]) {
        let data = Self.be16(nextCounter()) + [0x0B, 0x01, 0x01, 0x00, 0x01, 0x00] + Self.be32(header) + [0x05, 0x82] + initResponse
        sendRaw(Self.frame(type: PacketType.cookieRequest.rawValue, data: data))
    }

    func sendSessionMessage(remoteCounter: UInt16, payload: [UInt8]) {
        let local = nextCounter()
        let sub = Self.frame(type: PacketType.ctrlMessage.rawValue, data: Self.be16(local) + payload)
        let outer = Self.frame(type: PacketType.sessionMessage.rawValue, data: Self.be16(local) + Self.be16(remoteCounter))
        sendRaw(outer + sub)
    }

    func sendAck(remoteCounter: UInt16) {
        let data = Self.be16(currentCounter) + Self.be16(remoteCounter) + [0x00, 0x92]
        sendRaw(Self.frame(type: PacketType.ack.rawValue, data: data))
    }

    /// Sends a control-channel frame reliably (kept for retransmission until acknowledged).
    func sendCtrl(_ payload: [UInt8]) {
        let seq = nextCounter()
        let ackSeq = currentCounter
        let bytes = Self.frame(type: PacketType.ctrlMessage.rawValue, data: Self.be16(seq) + payload)
        sendRaw(bytes)
        lock.lock()
        pending.append(PendingPacket(seq: ackSeq, bytes: bytes, lastSendNs: DispatchTime.now().uptimeNanoseconds, tries: 0))
        if pending.count > 16 { pending.removeFirst(pending.count - 16) }
        lock.unlock()
    }

    /// Asks the console to move the stream to the separately punched data socket.
    func sendSwitchToStreamConnection() {
        var random = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &random)
        sendCtrl([0x00, 0x00, 0x00, 0x10, 0x00, 0x0D, 0x00, 0x00] + random)
    }

    /// The console acknowledged everything up to `seq`.
    func acknowledge(_ seq: UInt16) {
        lock.lock()
        pending.removeAll { $0.seq == seq || dsSeq16LessThan($0.seq, seq) }
        lock.unlock()
    }

    /// Re-sends unacknowledged control messages (call at least every 200 ms).
    func resendDue() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        var toSend: [[UInt8]] = []
        pending.removeAll { $0.tries >= Self.maxResends }
        for i in pending.indices where now - pending[i].lastSendNs > Self.resendIntervalNs {
            pending[i].lastSendNs = now
            pending[i].tries += 1
            toSend.append(pending[i].bytes)
        }
        lock.unlock()
        for bytes in toSend { sendRaw(bytes) }
    }

    // MARK: Receiving

    /// Waits up to `timeoutMs` for one datagram. Returns nil on timeout.
    func receive(timeoutMs: Int32) throws -> [DSRUDPMessage]? {
        var pfd = pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0)
        let rc = Darwin.poll(&pfd, 1, timeoutMs)
        if rc == 0 { return nil }
        if rc < 0 {
            if errno == EINTR { return nil }
            throw DualStreamError.networkFailure("Erreur de lecture RUDP (\(errno))")
        }
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.recv(socketFD, &buf, buf.count, 0)
        if n < 0 { throw DualStreamError.networkFailure("Erreur de lecture RUDP (\(errno))") }
        guard n > 8 else { return [] }
        return Self.parse(Array(buf[0..<n]))
    }

    /// Sends a request (re-sent up to `tries` times, 1 s apart) until a message whose subtype
    /// matches arrives.
    func sendReceive(
        tries: Int = 3, minDataSize: Int = 0,
        matches: (UInt8) -> Bool, send: () -> Void
    ) throws -> DSRUDPMessage {
        for _ in 0..<tries {
            send()
            let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline {
                let left = Int32((deadline - DispatchTime.now().uptimeNanoseconds) / 1_000_000)
                guard let messages = try receive(timeoutMs: max(1, left)) else { break }
                if let m = messages.first(where: { matches($0.subtype) }), m.data.count >= minDataSize {
                    return m
                }
            }
        }
        throw DualStreamError.timeout("La console ne répond pas (RUDP)")
    }

    /// INIT + COOKIE handshake that opens every RUDP exchange. Returns the console counter to ack.
    func handshake() throws -> UInt16 {
        let initResp = try sendReceive(minDataSize: 8, matches: { $0 == 0xD0 }, send: { sendInit() })
        let cookie = Array(initResp.data[8...])
        let cookieResp = try sendReceive(minDataSize: 2, matches: { $0 == 0xA0 }, send: { sendCookie(cookie) })
        return cookieResp.remoteCounter
    }

    /// Sends an HTTP request inside a session message and returns (header, rest) of the reply.
    func sendReceiveHTTP(remoteCounter: inout UInt16, request: [UInt8]) throws -> (header: Data, body: Data) {
        let counterIn = remoteCounter
        let reply = try sendReceive(
            minDataSize: 2,
            matches: { ($0 & 0x0F) == 0x2 || ($0 & 0x0F) == 0x6 },
            send: { sendSessionMessage(remoteCounter: counterIn, payload: request) })
        remoteCounter = reply.remoteCounter
        let payload = Data(reply.data.dropFirst(2))
        guard let end = payload.range(of: Data("\r\n\r\n".utf8)) else {
            throw DualStreamError.protocolError("Réponse HTTP incomplète de la console (RUDP)")
        }
        return (payload.subdata(in: payload.startIndex..<end.upperBound),
                payload.subdata(in: end.upperBound..<payload.endIndex))
    }

    /// Acknowledges the reply and waits for the console's FINISH (best effort).
    func finish(remoteCounter: UInt16) {
        _ = try? sendReceive(matches: { $0 == 0xC0 }, send: { sendAck(remoteCounter: remoteCounter) })
    }

    func close() {
        Darwin.close(socketFD)
    }
}

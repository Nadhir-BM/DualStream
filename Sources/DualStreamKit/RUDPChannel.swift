import Foundation
import Darwin
import Security

// MARK: - RUDP (reliable UDP used by PS5/PS4 over the Internet)
//
// Over the Internet the console does not open TCP 9295: regist, session request and the control
// channel all travel as RUDP messages on the hole-punched control socket. A message is:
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
        case cookieRequest = 0x9030
        case sessionMessage = 0x2030
        case ack = 0x2430
        case ctrlMessage = 0x0230
    }

    private static let constant: UInt32 = 0x244F_244F
    private static let resendIntervalNs: UInt64 = 400_000_000
    private static let maxResends = 25
    private static let maxPending = 64

    private let lock = DSUnfairLock()
    private var fd: Int32
    private var counter: UInt16
    private let header: UInt32

    private struct PendingPacket {
        var seq: UInt16
        var bytes: [UInt8]
        var lastSendNs: UInt64
        var tries: Int
    }
    private var pending: [PendingPacket] = []

    init(socketFD: Int32) {
        self.fd = socketFD
        self.counter = UInt16(UInt32.random(in: 0..<0x5E00) + 0x1FF)
        self.header = UInt32.random(in: 0...UInt32.max) &+ 0x8000
    }

    var isClosed: Bool {
        lock.withLock { fd < 0 }
    }

    // MARK: Serialization

    private static func frame(type: UInt16, data: [UInt8]) -> [UInt8] {
        let clampedData = data.count <= 0x0FF7 ? data : Array(data.prefix(0x0FF7))
        let length = 8 + clampedData.count
        var out: [UInt8] = []
        out.reserveCapacity(length)
        let size = UInt16(0xC000 | (length & 0x0FFF))
        out.append(UInt8(size >> 8)); out.append(UInt8(size & 0xFF))
        out.append(UInt8(constant >> 24)); out.append(UInt8((constant >> 16) & 0xFF))
        out.append(UInt8((constant >> 8) & 0xFF)); out.append(UInt8(constant & 0xFF))
        out.append(UInt8(type >> 8)); out.append(UInt8(type & 0xFF))
        out.append(contentsOf: clampedData)
        return out
    }

    static func parse(_ bytes: [UInt8]) -> [DSRUDPMessage] {
        var messages: [DSRUDPMessage] = []
        var offset = 0
        while bytes.count - offset >= 8 {
            let sizeHeader = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            guard (sizeHeader & 0xC000) == 0xC000 else { break }
            let magic = (UInt32(bytes[offset + 2]) << 24)
                | (UInt32(bytes[offset + 3]) << 16)
                | (UInt32(bytes[offset + 4]) << 8)
                | UInt32(bytes[offset + 5])
            guard magic == constant else { break }

            let length = Int(sizeHeader & 0x0FFF)
            guard length >= 8 else { break }
            let dataSize = length - 8
            let remaining = bytes.count - offset - 8
            guard dataSize <= remaining else { break }

            let type = UInt16(bytes[offset + 6]) << 8 | UInt16(bytes[offset + 7])
            let start = offset + 8
            messages.append(DSRUDPMessage(type: type, data: Array(bytes[start..<(start + dataSize)])))
            offset = start + dataSize
        }
        return messages
    }

    private func nextCounter() -> UInt16 {
        lock.withLock {
            let c = counter
            counter &+= 1
            return c
        }
    }

    private var currentCounter: UInt16 {
        lock.withLock { counter }
    }

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    // MARK: Sending

    @discardableResult
    func sendRaw(_ bytes: [UInt8]) -> Bool {
        let activeFD = lock.withLock { fd }
        guard activeFD >= 0, !bytes.isEmpty else { return false }
        return Darwin.send(activeFD, bytes, bytes.count, 0) == bytes.count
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
        let bytes: [UInt8] = lock.withLock {
            let seq = counter
            counter &+= 1
            let ackSeq = counter
            let framed = Self.frame(type: PacketType.ctrlMessage.rawValue, data: Self.be16(seq) + payload)
            let now = DispatchTime.now().uptimeNanoseconds
            pending.append(PendingPacket(seq: ackSeq, bytes: framed, lastSendNs: now, tries: 0))
            if pending.count > Self.maxPending {
                pending.removeFirst(pending.count - Self.maxPending)
            }
            return framed
        }
        sendRaw(bytes)
    }

    /// Asks the console to move the stream to the separately punched data socket.
    func sendSwitchToStreamConnection() {
        var random = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, 16, &random) != errSecSuccess {
            for i in 0..<16 { random[i] = UInt8.random(in: 0...255) }
        }
        sendCtrl([0x00, 0x00, 0x00, 0x10, 0x00, 0x0D, 0x00, 0x00] + random)
    }

    /// The console acknowledged everything up to `seq`.
    func acknowledge(_ seq: UInt16) {
        lock.withLock {
            pending.removeAll { $0.seq == seq || DSSeq16.lessThan($0.seq, seq) }
        }
    }

    /// Re-sends unacknowledged control messages (call at least every 200 ms).
    func resendDue() {
        let toSend: [[UInt8]] = lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            var batch: [[UInt8]] = []
            pending.removeAll { $0.tries >= Self.maxResends }
            for i in pending.indices where now >= pending[i].lastSendNs && (now - pending[i].lastSendNs) > Self.resendIntervalNs {
                pending[i].lastSendNs = now
                pending[i].tries += 1
                batch.append(pending[i].bytes)
            }
            return batch
        }
        for bytes in toSend { sendRaw(bytes) }
    }

    // MARK: Receiving

    /// Waits up to `timeoutMs` for one datagram. Returns nil on timeout.
    func receive(timeoutMs: Int32) throws -> [DSRUDPMessage]? {
        let activeFD = lock.withLock { fd }
        guard activeFD >= 0 else {
            throw DualStreamError.disconnected("Canal RUDP fermé")
        }
        var pfd = pollfd(fd: activeFD, events: Int16(POLLIN), revents: 0)
        let rc = Darwin.poll(&pfd, 1, timeoutMs)
        if rc == 0 { return nil }
        if rc < 0 {
            if errno == EINTR { return nil }
            if lock.withLock({ fd < 0 }) {
                throw DualStreamError.disconnected("Canal RUDP fermé")
            }
            throw DualStreamError.networkFailure("Erreur de lecture RUDP (\(errno))")
        }
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.recv(activeFD, &buf, buf.count, 0)
        if n < 0 {
            if errno == EINTR || errno == EAGAIN { return nil }
            if lock.withLock({ fd < 0 }) {
                throw DualStreamError.disconnected("Canal RUDP fermé")
            }
            throw DualStreamError.networkFailure("Erreur de lecture RUDP (\(errno))")
        }
        guard n >= 8 else { return [] }
        return Self.parse(Array(buf[0..<n]))
    }

    /// Sends a request (re-sent up to `tries` times, 1 s apart) until a message whose subtype
    /// matches arrives.
    func sendReceive(
        tries: Int = 3,
        minDataSize: Int = 0,
        matches: (UInt8) -> Bool,
        send: () -> Void
    ) throws -> DSRUDPMessage {
        for _ in 0..<tries {
            send()
            let deadline = DispatchTime.now().uptimeNanoseconds &+ 1_000_000_000
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { break }
                let left = Int32((deadline - now) / 1_000_000)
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

    /// Sends an HTTP request inside a session message and returns (header, body) of the reply,
    /// reassembling multi-packet HTTP payloads when `Content-Length` spans multiple RUDP frames.
    func sendReceiveHTTP(remoteCounter: inout UInt16, request: [UInt8]) throws -> (header: Data, body: Data) {
        let counterIn = remoteCounter
        let reply = try sendReceive(
            minDataSize: 2,
            matches: { ($0 & 0x0F) == 0x2 || ($0 & 0x0F) == 0x6 },
            send: { sendSessionMessage(remoteCounter: counterIn, payload: request) }
        )
        remoteCounter = reply.remoteCounter
        var accumulated = Data(reply.data.dropFirst(2))

        let delimiter = Data("\r\n\r\n".utf8)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ 3_000_000_000

        while true {
            if let end = accumulated.range(of: delimiter) {
                let headerData = accumulated.subdata(in: accumulated.startIndex..<end.upperBound)
                let bodyData = accumulated.subdata(in: end.upperBound..<accumulated.endIndex)
                let expectedBodyLen = Self.parseHTTPContentLength(headerData)
                if let expectedBodyLen, bodyData.count < expectedBodyLen {
                    sendAck(remoteCounter: remoteCounter)
                } else {
                    return (headerData, bodyData)
                }
            } else {
                sendAck(remoteCounter: remoteCounter)
            }

            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            let left = Int32((deadline - now) / 1_000_000)
            guard let more = try receive(timeoutMs: min(500, max(1, left))) else { continue }
            for msg in more where ((msg.subtype & 0x0F) == 0x2 || (msg.subtype & 0x0F) == 0x6) && msg.data.count > 2 {
                if msg.remoteCounter != remoteCounter {
                    remoteCounter = msg.remoteCounter
                    accumulated.append(contentsOf: msg.data.dropFirst(2))
                }
            }
        }

        guard let end = accumulated.range(of: delimiter) else {
            throw DualStreamError.protocolError("Réponse HTTP incomplète de la console (RUDP)")
        }
        return (
            accumulated.subdata(in: accumulated.startIndex..<end.upperBound),
            accumulated.subdata(in: end.upperBound..<accumulated.endIndex)
        )
    }

    private static func parseHTTPContentLength(_ headerData: Data) -> Int? {
        guard let text = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    /// Acknowledges the reply and waits for the console's FINISH (best effort).
    func finish(remoteCounter: UInt16) {
        _ = try? sendReceive(tries: 2, matches: { $0 == 0xC0 }, send: { sendAck(remoteCounter: remoteCounter) })
    }

    func close() {
        let toClose = lock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            pending.removeAll()
            return current
        }
        if toClose >= 0 {
            Darwin.close(toClose)
        }
    }
}

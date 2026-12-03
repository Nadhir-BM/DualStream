import Foundation

/// Lightweight, zero-dependency Protobuf v2 wire encoder and decoder for Takion control signaling.
public enum TakionWireProtobuf {

    // MARK: - Payload Type Identifiers (Field 1 of TakionMessage)

    public enum PayloadType: UInt32, Sendable {
        case big = 0
        case bang = 1
        case info = 2
        case heartbeat = 3
        case packetLoss = 4
        case corruptFrame = 5
        case cursor = 6
        case timer = 7
        case disconnect = 8
        case log = 9
        case headerRequest = 10
        case debug = 11
        case senkusha = 12
        case streamInfo = 13
        case streamInfoAck = 14
        case xmbCommand = 15
        case connectionQuality = 16
        case clientMetric = 17
        case playTimeLeft = 18
        case serverMessage = 19
        case fpsChange = 20
        case controllerConnection = 21
        case clientInfo = 22
        case videoCapture = 23
        case audioCapture = 24
        case idrRequest = 25
        case gkTrace = 26
        case periodicTimestamp = 27
        case serverSettings = 28
        case directMessage = 29
        case micConnection = 30
        case protocolRequest = 31
        case protocolRequestAck = 32
    }

    public enum SenkushaCommand: UInt32, Sendable {
        case echo = 0
        case mtu = 1
        case bandwidth = 3
        case clientMtu = 4
    }

    // MARK: - Decoded Message Structures

    public struct BangData: Sendable {
        public var serverVersion: UInt32 = 0
        public var token: UInt32 = 0
        public var encryptedKeyAccepted: Bool = false
        public var versionAccepted: Bool = false
        public var sessionKey: String = ""
        public var ecdhPubKey: Data = Data()
        public var ecdhSignature: Data = Data()
    }

    public struct VideoResolutionEntry: Sendable {
        public var width: UInt32 = 0
        public var height: UInt32 = 0
        public var headerBytes: Data = Data()
    }

    public struct StreamInfoData: Sendable {
        public var resolutions: [VideoResolutionEntry] = []
        public var audioHeader: Data = Data()
    }

    public struct ConnectionQualityData: Sendable {
        public var targetBitrate: UInt32 = 0
        public var upstreamBitrate: UInt32 = 0
        public var upstreamLoss: Float = 0
        public var rtt: Double = 0
        public var loss: UInt64 = 0
    }

    public struct SenkushaClientMTUData: Sendable {
        public var id: UInt32 = 0
        public var mtuReq: UInt32 = 0
        public var state: Bool = false
        public var mtuDown: UInt32 = 0
    }

    public struct SenkushaMTUData: Sendable {
        public var id: UInt32 = 0
        public var mtuReq: UInt32 = 0
        public var mtuSent: UInt32 = 0
        public var num: UInt32 = 0
    }

    public struct DecodedMessage: Sendable {
        public var type: PayloadType
        public var bang: BangData?
        public var streamInfo: StreamInfoData?
        public var disconnectReason: String?
        public var corruptStart: UInt32?
        public var corruptEnd: UInt32?
        public var connectionQuality: ConnectionQualityData?
        public var protocolAckVersion: UInt32?
        public var senkushaCommand: SenkushaCommand?
        public var senkushaClientMTU: SenkushaClientMTUData?
        public var senkushaMTU: SenkushaMTUData?
    }

    // MARK: - Low-Level Wire Writer

    private struct ProtoWriter {
        var bytes = Data()

        mutating func writeVarint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                bytes.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            bytes.append(UInt8(v))
        }

        mutating func writeTag(field: Int, wireType: Int) {
            writeVarint(UInt64((field << 3) | wireType))
        }

        mutating func writeUInt32(field: Int, value: UInt32) {
            writeTag(field: field, wireType: 0)
            writeVarint(UInt64(value))
        }

        mutating func writeInt32(field: Int, value: Int32) {
            writeTag(field: field, wireType: 0)
            writeVarint(UInt64(bitPattern: Int64(value)))
        }

        mutating func writeBool(field: Int, value: Bool) {
            writeTag(field: field, wireType: 0)
            writeVarint(value ? 1 : 0)
        }

        mutating func writeBytes(field: Int, data: Data) {
            writeTag(field: field, wireType: 2)
            writeVarint(UInt64(data.count))
            bytes.append(data)
        }

        mutating func writeString(field: Int, string: String) {
            writeBytes(field: field, data: Data(string.utf8))
        }

        mutating func writeSubmessage(field: Int, _ build: (inout ProtoWriter) -> Void) {
            var sub = ProtoWriter()
            build(&sub)
            writeBytes(field: field, data: sub.bytes)
        }
    }

    // MARK: - Low-Level Wire Reader

    private struct ProtoReader {
        let buffer: UnsafeBufferPointer<UInt8>
        var offset: Int = 0

        var isAtEnd: Bool { offset >= buffer.count }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < buffer.count && shift < 64 {
                let b = buffer[offset]
                offset += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 {
                    return result
                }
                shift += 7
            }
            return nil
        }

        mutating func readFixed32() -> UInt32? {
            guard offset + 4 <= buffer.count else { return nil }
            let v = UInt32(buffer[offset])
                | (UInt32(buffer[offset + 1]) << 8)
                | (UInt32(buffer[offset + 2]) << 16)
                | (UInt32(buffer[offset + 3]) << 24)
            offset += 4
            return v
        }

        mutating func readFixed64() -> UInt64? {
            guard offset + 8 <= buffer.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 {
                v |= UInt64(buffer[offset + i]) << (i * 8)
            }
            offset += 8
            return v
        }

        mutating func readLengthDelimited() -> Data? {
            guard let len64 = readVarint() else { return nil }
            let len = Int(len64)
            guard len >= 0, offset + len <= buffer.count else { return nil }
            let slice = Data(bytes: buffer.baseAddress!.advanced(by: offset), count: len)
            offset += len
            return slice
        }

        mutating func skip(wireType: Int) -> Bool {
            switch wireType {
            case 0:
                return readVarint() != nil
            case 1:
                return readFixed64() != nil
            case 2:
                guard let len64 = readVarint() else { return false }
                let len = Int(len64)
                guard len >= 0, offset + len <= buffer.count else { return false }
                offset += len
                return true
            case 5:
                return readFixed32() != nil
            default:
                return false
            }
        }
    }

    // MARK: - Encoders

    public static func encodeBig(
        clientVersion: UInt32,
        sessionKey: String,
        launchSpec: String,
        encryptedKey: Data,
        ecdhPubKey: Data? = nil,
        ecdhSignature: Data? = nil
    ) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.big.rawValue)
        w.writeSubmessage(field: 2) { sub in
            sub.writeUInt32(field: 1, value: clientVersion)
            sub.writeString(field: 2, string: sessionKey)
            sub.writeString(field: 3, string: launchSpec)
            sub.writeBytes(field: 4, data: encryptedKey)
            if let ecdhPubKey {
                sub.writeBytes(field: 5, data: ecdhPubKey)
            }
            if let ecdhSignature {
                sub.writeBytes(field: 6, data: ecdhSignature)
            }
        }
        return w.bytes
    }

    public static func encodeHeartbeat() -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.heartbeat.rawValue)
        return w.bytes
    }

    public static func encodeStreamInfoAck() -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.streamInfoAck.rawValue)
        return w.bytes
    }

    public static func encodeMicStreamInfo(audioHeader: Data) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.streamInfo.rawValue)
        w.writeSubmessage(field: 15) { sub in
            sub.writeBytes(field: 2, data: audioHeader)
        }
        return w.bytes
    }

    public static func encodeControllerConnection(isDualSense: Bool) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.controllerConnection.rawValue)
        w.writeSubmessage(field: 22) { sub in
            sub.writeBool(field: 2, value: true)
            sub.writeUInt32(field: 3, value: isDualSense ? 6 : 2) // 6 = DUALSENSE, 2 = DUALSHOCK4
        }
        return w.bytes
    }

    public static func encodeDisconnect(reason: String = "Client Disconnecting") -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.disconnect.rawValue)
        w.writeSubmessage(field: 10) { sub in
            sub.writeString(field: 1, string: reason)
        }
        return w.bytes
    }

    public static func encodeCorruptFrame(start: UInt16, end: UInt16) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.corruptFrame.rawValue)
        w.writeSubmessage(field: 6) { sub in
            sub.writeUInt32(field: 1, value: UInt32(start))
            sub.writeUInt32(field: 2, value: UInt32(end))
        }
        return w.bytes
    }

    public static func encodeIDRRequest() -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.idrRequest.rawValue)
        return w.bytes
    }

    public static func encodeProtocolRequest(supportedVersions: [UInt32] = [9]) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.protocolRequest.rawValue)
        w.writeSubmessage(field: 31) { sub in
            for v in supportedVersions {
                sub.writeUInt32(field: 1, value: v)
            }
        }
        return w.bytes
    }

    public static func encodeSenkushaEcho(enabled: Bool) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.senkusha.rawValue)
        w.writeSubmessage(field: 14) { sen in
            sen.writeUInt32(field: 1, value: SenkushaCommand.echo.rawValue)
            sen.writeSubmessage(field: 2) { echo in
                echo.writeBool(field: 1, value: enabled)
            }
        }
        return w.bytes
    }

    public static func encodeSenkushaMTU(id: UInt32, mtuReq: UInt32, num: UInt32 = 1) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.senkusha.rawValue)
        w.writeSubmessage(field: 14) { sen in
            sen.writeUInt32(field: 1, value: SenkushaCommand.mtu.rawValue)
            sen.writeSubmessage(field: 3) { mtu in
                mtu.writeUInt32(field: 1, value: id)
                mtu.writeUInt32(field: 2, value: mtuReq)
                mtu.writeUInt32(field: 4, value: num)
            }
        }
        return w.bytes
    }

    public static func encodeSenkushaClientMTU(id: UInt32, mtuReq: UInt32, state: Bool, mtuDown: UInt32?) -> Data {
        var w = ProtoWriter()
        w.writeUInt32(field: 1, value: PayloadType.senkusha.rawValue)
        w.writeSubmessage(field: 14) { sen in
            sen.writeUInt32(field: 1, value: SenkushaCommand.clientMtu.rawValue)
            sen.writeSubmessage(field: 5) { cmtu in
                cmtu.writeUInt32(field: 1, value: id)
                cmtu.writeUInt32(field: 2, value: mtuReq)
                cmtu.writeBool(field: 3, value: state)
                if let mtuDown {
                    cmtu.writeUInt32(field: 4, value: mtuDown)
                }
            }
        }
        return w.bytes
    }

    // MARK: - Decoder

    public static func decode(_ data: Data) -> DecodedMessage? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return decode(UnsafeBufferPointer(start: base, count: data.count))
        }
    }

    public static func decode(_ buffer: UnsafeBufferPointer<UInt8>) -> DecodedMessage? {
        var r = ProtoReader(buffer: buffer)
        var rawType: UInt32?
        var bang: BangData?
        var streamInfo: StreamInfoData?
        var disconnectReason: String?
        var corruptStart: UInt32?
        var corruptEnd: UInt32?
        var quality: ConnectionQualityData?
        var protoAckVer: UInt32?
        var senCmd: SenkushaCommand?
        var senClientMTU: SenkushaClientMTUData?
        var senMTU: SenkushaMTUData?

        while !r.isAtEnd {
            guard let tag = r.readVarint() else { return nil }
            let field = Int(tag >> 3)
            let wire = Int(tag & 0x7)

            switch (field, wire) {
            case (1, 0):
                guard let v = r.readVarint() else { return nil }
                rawType = UInt32(truncatingIfNeeded: v)

            case (3, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                bang = decodeBang(sub)

            case (6, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                let (cs, ce) = decodeCorrupt(sub)
                corruptStart = cs
                corruptEnd = ce

            case (10, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                disconnectReason = decodeDisconnect(sub)

            case (14, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                let (cmd, cmtu, mtu) = decodeSenkusha(sub)
                senCmd = cmd
                senClientMTU = cmtu
                senMTU = mtu

            case (15, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                streamInfo = decodeStreamInfo(sub)

            case (17, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                quality = decodeConnectionQuality(sub)

            case (32, 2):
                guard let sub = r.readLengthDelimited() else { return nil }
                protoAckVer = decodeProtocolAck(sub)

            default:
                if !r.skip(wireType: wire) { return nil }
            }
        }

        guard let rawType, let pType = PayloadType(rawValue: rawType) else { return nil }
        return DecodedMessage(
            type: pType,
            bang: bang,
            streamInfo: streamInfo,
            disconnectReason: disconnectReason,
            corruptStart: corruptStart,
            corruptEnd: corruptEnd,
            connectionQuality: quality,
            protocolAckVersion: protoAckVer,
            senkushaCommand: senCmd,
            senkushaClientMTU: senClientMTU,
            senkushaMTU: senMTU
        )
    }

    private static func decodeBang(_ data: Data) -> BangData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var out = BangData()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): out.serverVersion = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): out.token = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (3, 0): out.encryptedKeyAccepted = (r.readVarint() ?? 0) != 0
                case (4, 0): out.versionAccepted = (r.readVarint() ?? 0) != 0
                case (5, 2):
                    if let d = r.readLengthDelimited() { out.sessionKey = String(data: d, encoding: .utf8) ?? "" }
                case (8, 2):
                    if let d = r.readLengthDelimited() { out.ecdhPubKey = d }
                case (9, 2):
                    if let d = r.readLengthDelimited() { out.ecdhSignature = d }
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return out
        }
    }

    private static func decodeStreamInfo(_ data: Data) -> StreamInfoData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var out = StreamInfoData()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 2):
                    if let resData = r.readLengthDelimited(), let res = decodeResolution(resData) {
                        out.resolutions.append(res)
                    }
                case (2, 2):
                    if let ah = r.readLengthDelimited() { out.audioHeader = ah }
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return out
        }
    }

    private static func decodeResolution(_ data: Data) -> VideoResolutionEntry? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var res = VideoResolutionEntry()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): res.width = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): res.height = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (3, 2):
                    if let hdr = r.readLengthDelimited() { res.headerBytes = hdr }
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return res
        }
    }

    private static func decodeDisconnect(_ data: Data) -> String? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                if field == 1 && wire == 2, let d = r.readLengthDelimited() {
                    return String(data: d, encoding: .utf8)
                } else if !r.skip(wireType: wire) {
                    return nil
                }
            }
            return ""
        }
    }

    private static func decodeCorrupt(_ data: Data) -> (UInt32?, UInt32?) {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return (nil, nil) }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var s: UInt32?
            var e: UInt32?
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): s = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): e = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                default: if !r.skip(wireType: wire) { return (s, e) }
                }
            }
            return (s, e)
        }
    }

    private static func decodeConnectionQuality(_ data: Data) -> ConnectionQualityData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var q = ConnectionQualityData()
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): q.targetBitrate = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): q.upstreamBitrate = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (3, 5):
                    if let f = r.readFixed32() { q.upstreamLoss = Float(bitPattern: f) }
                case (5, 1):
                    if let d = r.readFixed64() { q.rtt = Double(bitPattern: d) }
                case (6, 0): q.loss = r.readVarint() ?? 0
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return q
        }
    }

    private static func decodeProtocolAck(_ data: Data) -> UInt32? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var ver: UInt32?
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                if field == 1 && wire == 0 {
                    ver = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                } else if !r.skip(wireType: wire) {
                    return nil
                }
            }
            return ver
        }
    }

    private static func decodeSenkusha(_ data: Data) -> (SenkushaCommand?, SenkushaClientMTUData?, SenkushaMTUData?) {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return (nil, nil, nil) }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var cmd: SenkushaCommand?
            var cmtu: SenkushaClientMTUData?
            var mtu: SenkushaMTUData?
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0):
                    if let v = r.readVarint() { cmd = SenkushaCommand(rawValue: UInt32(truncatingIfNeeded: v)) }
                case (3, 2):
                    if let sub = r.readLengthDelimited() { mtu = decodeSenkushaMTU(sub) }
                case (5, 2):
                    if let sub = r.readLengthDelimited() { cmtu = decodeSenkushaClientMTU(sub) }
                default:
                    if !r.skip(wireType: wire) { return (cmd, cmtu, mtu) }
                }
            }
            return (cmd, cmtu, mtu)
        }
    }

    private static func decodeSenkushaMTU(_ data: Data) -> SenkushaMTUData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var m = SenkushaMTUData()
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): m.id = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): m.mtuReq = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (3, 0): m.mtuSent = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (4, 0): m.num = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                default: if !r.skip(wireType: wire) { return nil }
                }
            }
            return m
        }
    }

    private static func decodeSenkushaClientMTU(_ data: Data) -> SenkushaClientMTUData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var m = SenkushaClientMTUData()
            while !r.isAtEnd, let tag = r.readVarint() {
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0): m.id = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (2, 0): m.mtuReq = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (3, 0): m.state = (r.readVarint() ?? 0) != 0
                case (4, 0): m.mtuDown = UInt32(truncatingIfNeeded: r.readVarint() ?? 0)
                default: if !r.skip(wireType: wire) { return nil }
                }
            }
            return m
        }
    }
}

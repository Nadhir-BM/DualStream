import Foundation

/// Lightweight, zero-dependency Protobuf v2 wire encoder and decoder for Takion control signaling.
public enum TakionWireProtobuf {

    // MARK: - Payload Type Identifiers (Field 1 of TakionMessage)

    public enum PayloadType: UInt32, Sendable {
        case big = 0
        case bang = 1
        case heartbeat = 3
        case corruptFrame = 5
        case disconnect = 8
        case streamInfo = 13
        case streamInfoAck = 14
        case connectionQuality = 16
        case controllerConnection = 21
        case idrRequest = 25
    }

    // MARK: - Decoded Message Structures

    public struct BangData: Sendable {
        public var encryptedKeyAccepted: Bool = false
        public var versionAccepted: Bool = false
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
        /// Bits per second.
        public var targetBitrate: UInt32 = 0
        public var upstreamLoss: Float = 0
        public var rtt: Double = 0
    }

    public struct DecodedMessage: Sendable {
        public var type: PayloadType
        public var bang: BangData?
        public var streamInfo: StreamInfoData?
        public var disconnectReason: String?
        public var connectionQuality: ConnectionQualityData?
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
                if shift == 63 && b > 1 {
                    return nil
                }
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
            guard buffer.count - offset >= 4 else { return nil }
            let v = UInt32(buffer[offset])
                | (UInt32(buffer[offset + 1]) << 8)
                | (UInt32(buffer[offset + 2]) << 16)
                | (UInt32(buffer[offset + 3]) << 24)
            offset += 4
            return v
        }

        mutating func readFixed64() -> UInt64? {
            guard buffer.count - offset >= 8 else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 {
                v |= UInt64(buffer[offset + i]) << (i * 8)
            }
            offset += 8
            return v
        }

        mutating func readLengthDelimited() -> Data? {
            guard let len64 = readVarint() else { return nil }
            let remaining = buffer.count - offset
            guard remaining >= 0, len64 <= UInt64(remaining) else { return nil }
            let len = Int(len64)
            if len == 0 {
                return Data()
            }
            guard let base = buffer.baseAddress else { return nil }
            let slice = Data(bytes: base.advanced(by: offset), count: len)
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
                let remaining = buffer.count - offset
                guard remaining >= 0, len64 <= UInt64(remaining) else { return false }
                offset += Int(len64)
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

    // MARK: - Decoder

    public static func decode(_ data: Data) -> DecodedMessage? {
        if data.isEmpty { return nil }
        return data.withUnsafeBytes { raw in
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
        var quality: ConnectionQualityData?

        while !r.isAtEnd {
            guard let tag = r.readVarint() else { return nil }
            let field = Int(tag >> 3)
            let wire = Int(tag & 0x7)

            switch (field, wire) {
            case (1, 0):
                guard let v = r.readVarint() else { return nil }
                rawType = UInt32(truncatingIfNeeded: v)

            case (3, 2):
                guard let sub = r.readLengthDelimited(), let b = decodeBang(sub) else { return nil }
                bang = b

            case (10, 2):
                guard let sub = r.readLengthDelimited(), let reason = decodeDisconnect(sub) else { return nil }
                disconnectReason = reason

            case (15, 2):
                guard let sub = r.readLengthDelimited(), let info = decodeStreamInfo(sub) else { return nil }
                streamInfo = info

            case (17, 2):
                guard let sub = r.readLengthDelimited(), let q = decodeConnectionQuality(sub) else { return nil }
                quality = q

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
            connectionQuality: quality
        )
    }

    private static func decodeBang(_ data: Data) -> BangData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty ? BangData() : nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var out = BangData()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (3, 0):
                    guard let v = r.readVarint() else { return nil }
                    out.encryptedKeyAccepted = v != 0
                case (4, 0):
                    guard let v = r.readVarint() else { return nil }
                    out.versionAccepted = v != 0
                case (8, 2):
                    guard let d = r.readLengthDelimited() else { return nil }
                    out.ecdhPubKey = d
                case (9, 2):
                    guard let d = r.readLengthDelimited() else { return nil }
                    out.ecdhSignature = d
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return out
        }
    }

    private static func decodeStreamInfo(_ data: Data) -> StreamInfoData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty ? StreamInfoData() : nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var out = StreamInfoData()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 2):
                    guard let resData = r.readLengthDelimited(), let res = decodeResolution(resData) else { return nil }
                    out.resolutions.append(res)
                case (2, 2):
                    guard let ah = r.readLengthDelimited() else { return nil }
                    out.audioHeader = ah
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return out
        }
    }

    private static func decodeResolution(_ data: Data) -> VideoResolutionEntry? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty ? VideoResolutionEntry() : nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var res = VideoResolutionEntry()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0):
                    guard let v = r.readVarint() else { return nil }
                    res.width = UInt32(truncatingIfNeeded: v)
                case (2, 0):
                    guard let v = r.readVarint() else { return nil }
                    res.height = UInt32(truncatingIfNeeded: v)
                case (3, 2):
                    guard let hdr = r.readLengthDelimited() else { return nil }
                    res.headerBytes = hdr
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return res
        }
    }

    private static func decodeDisconnect(_ data: Data) -> String? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty ? "" : nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var reason = ""
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                if field == 1 && wire == 2 {
                    guard let d = r.readLengthDelimited(), let s = String(data: d, encoding: .utf8) else { return nil }
                    reason = s
                } else if !r.skip(wireType: wire) {
                    return nil
                }
            }
            return reason
        }
    }

    private static func decodeConnectionQuality(_ data: Data) -> ConnectionQualityData? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty ? ConnectionQualityData() : nil }
            var r = ProtoReader(buffer: UnsafeBufferPointer(start: base, count: data.count))
            var q = ConnectionQualityData()
            while !r.isAtEnd {
                guard let tag = r.readVarint() else { return nil }
                let field = Int(tag >> 3)
                let wire = Int(tag & 0x7)
                switch (field, wire) {
                case (1, 0):
                    guard let v = r.readVarint() else { return nil }
                    q.targetBitrate = UInt32(truncatingIfNeeded: v)
                case (3, 5):
                    guard let f = r.readFixed32() else { return nil }
                    q.upstreamLoss = Float(bitPattern: f)
                case (5, 1):
                    guard let d = r.readFixed64() else { return nil }
                    q.rtt = Double(bitPattern: d)
                default:
                    if !r.skip(wireType: wire) { return nil }
                }
            }
            return q
        }
    }
}

import Foundation
import Darwin
import DualStreamCrypto

// MARK: - Parsed Media Unit & Control Event Types

public enum DSTakionControlSubtype: UInt8, Sendable {
    case protobuf = 0
    case rumble = 7
    case padInfo = 9
    case triggerEffects = 11
}

public struct DSTakionMediaUnit {
    public var frameIndex: UInt16
    public var unitIndex: UInt16
    public var unitsInFrameTotal: UInt16
    public var unitsInFrameFEC: UInt16
    public var codec: UInt8
    public var isVideo: Bool
    public var isHaptics: Bool
    public var adaptiveStreamIndex: UInt8
    public var payloadPtr: UnsafePointer<UInt8>
    public var payloadCount: Int

    public init(
        frameIndex: UInt16,
        unitIndex: UInt16,
        unitsInFrameTotal: UInt16,
        unitsInFrameFEC: UInt16,
        codec: UInt8,
        isVideo: Bool,
        isHaptics: Bool,
        adaptiveStreamIndex: UInt8,
        payloadPtr: UnsafePointer<UInt8>,
        payloadCount: Int
    ) {
        self.frameIndex = frameIndex
        self.unitIndex = unitIndex
        self.unitsInFrameTotal = unitsInFrameTotal
        self.unitsInFrameFEC = unitsInFrameFEC
        self.codec = codec
        self.isVideo = isVideo
        self.isHaptics = isHaptics
        self.adaptiveStreamIndex = adaptiveStreamIndex
        self.payloadPtr = payloadPtr
        self.payloadCount = payloadCount
    }

    @inline(__always)
    public var audioUnitSize: Int { Int(unitsInFrameFEC >> 8) }

    @inline(__always)
    public var audioSourceUnitCount: Int { Int(unitsInFrameFEC & 0x0F) }

    @inline(__always)
    public var audioFECUnitCount: Int { Int((unitsInFrameFEC >> 4) & 0x0F) }
}

public enum DSTakionEvent {
    case connected
    case disconnected
    case controlData(subtype: DSTakionControlSubtype, payload: Data)
}

// MARK: - Gamepad Wire Serialization (Takion v9 & v12)

public enum DSGamepadWireFormatter {
    private static let gyroMin: Float = -30.0
    private static let gyroMax: Float = 30.0
    private static let accelMin: Float = -5.0
    private static let accelMax: Float = 5.0
    private static let invSqrt2: Float = 0.7071067811865475

    @inline(__always)
    private static func quantizeSensor(_ value: Float, minVal: Float, maxVal: Float) -> UInt16 {
        guard value.isFinite else { return 32768 }
        let clamped = min(max(value, minVal), maxVal)
        let norm = (clamped - minVal) / (maxVal - minVal)
        return UInt16(clamping: Int((norm * 65535.0).rounded()))
    }

    @inline(__always)
    private static func compressQuaternion(x: Float, y: Float, z: Float, w: Float) -> UInt32 {
        let q: [Float] = [
            x.isFinite ? x : 0,
            y.isFinite ? y : 0,
            z.isFinite ? z : 0,
            w.isFinite ? w : 1
        ]
        var largestIdx = 0
        for i in 1..<4 where abs(q[i]) > abs(q[largestIdx]) {
            largestIdx = i
        }
        var packed: UInt32 = (q[largestIdx] < 0 ? 1 : 0) | (UInt32(largestIdx) << 1)
        for i in 0..<3 {
            let qi = i < largestIdx ? i : i + 1
            var v = min(max(q[qi], -invSqrt2), invSqrt2)
            v += invSqrt2
            v *= Float(0x1FF) / (2.0 * invSqrt2)
            packed |= (UInt32(v) & 0x1FF) << UInt32(3 + i * 9)
        }
        return packed
    }

    /// Formats 25-byte (v9) or 28-byte (v12) motion + analog stick state into `dst`.
    @inline(__always)
    public static func writeStatePayload(
        _ state: DSGamepadState,
        protocolVersion: UInt8,
        into dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        dst[0x00] = 0xA0

        let gx = quantizeSensor(state.gyroX, minVal: gyroMin, maxVal: gyroMax)
        dst[0x01] = UInt8(truncatingIfNeeded: gx)
        dst[0x02] = UInt8(truncatingIfNeeded: gx >> 8)

        let gy = quantizeSensor(state.gyroY, minVal: gyroMin, maxVal: gyroMax)
        dst[0x03] = UInt8(truncatingIfNeeded: gy)
        dst[0x04] = UInt8(truncatingIfNeeded: gy >> 8)

        let gz = quantizeSensor(state.gyroZ, minVal: gyroMin, maxVal: gyroMax)
        dst[0x05] = UInt8(truncatingIfNeeded: gz)
        dst[0x06] = UInt8(truncatingIfNeeded: gz >> 8)

        let ax = quantizeSensor(state.accelX, minVal: accelMin, maxVal: accelMax)
        dst[0x07] = UInt8(truncatingIfNeeded: ax)
        dst[0x08] = UInt8(truncatingIfNeeded: ax >> 8)

        let ay = quantizeSensor(state.accelY, minVal: accelMin, maxVal: accelMax)
        dst[0x09] = UInt8(truncatingIfNeeded: ay)
        dst[0x0A] = UInt8(truncatingIfNeeded: ay >> 8)

        let az = quantizeSensor(state.accelZ, minVal: accelMin, maxVal: accelMax)
        dst[0x0B] = UInt8(truncatingIfNeeded: az)
        dst[0x0C] = UInt8(truncatingIfNeeded: az >> 8)

        let qc = compressQuaternion(
            x: state.orientX,
            y: state.orientY,
            z: state.orientZ,
            w: state.orientW
        )
        dst[0x0D] = UInt8(truncatingIfNeeded: qc)
        dst[0x0E] = UInt8(truncatingIfNeeded: qc >> 8)
        dst[0x0F] = UInt8(truncatingIfNeeded: qc >> 16)
        dst[0x10] = UInt8(truncatingIfNeeded: qc >> 24)

        let lx = UInt16(bitPattern: state.leftStickX).bigEndian
        let ly = UInt16(bitPattern: state.leftStickY).bigEndian
        let rx = UInt16(bitPattern: state.rightStickX).bigEndian
        let ry = UInt16(bitPattern: state.rightStickY).bigEndian
        UnsafeMutableRawPointer(dst + 0x11).storeBytes(of: lx, as: UInt16.self)
        UnsafeMutableRawPointer(dst + 0x13).storeBytes(of: ly, as: UInt16.self)
        UnsafeMutableRawPointer(dst + 0x15).storeBytes(of: rx, as: UInt16.self)
        UnsafeMutableRawPointer(dst + 0x17).storeBytes(of: ry, as: UInt16.self)

        if protocolVersion <= 9 {
            return 25
        } else {
            dst[0x19] = 0x00
            dst[0x1A] = 0x00
            dst[0x1B] = 0x01
            return 28
        }
    }

    public struct HistoryEvent {
        public var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0)
        public var length: Int = 0

        public static func button(_ button: DSGamepadButtons, value: UInt8) -> HistoryEvent? {
            var ev = HistoryEvent()
            ev.bytes.0 = 0x80
            switch button {
            case .cross:    ev.bytes.1 = 0x88; ev.bytes.2 = value; ev.length = 3
            case .circle:   ev.bytes.1 = 0x89; ev.bytes.2 = value; ev.length = 3
            case .square:   ev.bytes.1 = 0x8A; ev.bytes.2 = value; ev.length = 3
            case .triangle: ev.bytes.1 = 0x8B; ev.bytes.2 = value; ev.length = 3
            case .dpadUp:   ev.bytes.1 = 0x80; ev.bytes.2 = value; ev.length = 3
            case .dpadDown: ev.bytes.1 = 0x81; ev.bytes.2 = value; ev.length = 3
            case .dpadLeft: ev.bytes.1 = 0x82; ev.bytes.2 = value; ev.length = 3
            case .dpadRight:ev.bytes.1 = 0x83; ev.bytes.2 = value; ev.length = 3
            case .l1:       ev.bytes.1 = 0x84; ev.bytes.2 = value; ev.length = 3
            case .r1:       ev.bytes.1 = 0x85; ev.bytes.2 = value; ev.length = 3
            case .l3:       ev.bytes.1 = (value != 0) ? 0xAF : 0x8F; ev.length = 2
            case .r3:       ev.bytes.1 = (value != 0) ? 0xB0 : 0x90; ev.length = 2
            case .options:  ev.bytes.1 = (value != 0) ? 0xAC : 0x8C; ev.length = 2
            case .share:    ev.bytes.1 = (value != 0) ? 0xAD : 0x8D; ev.length = 2
            case .psHome:   ev.bytes.1 = (value != 0) ? 0xAE : 0x8E; ev.length = 2
            case .touchpad: ev.bytes.1 = (value != 0) ? 0xB1 : 0x91; ev.length = 2
            default: return nil
            }
            return ev
        }

        public static func trigger(isRight: Bool, value: UInt8) -> HistoryEvent {
            var ev = HistoryEvent()
            ev.bytes.0 = 0x80
            ev.bytes.1 = isRight ? 0x87 : 0x86
            ev.bytes.2 = value
            ev.length = 3
            return ev
        }

        public static func touch(active: Bool, pointerID: UInt8, x: UInt16, y: UInt16) -> HistoryEvent {
            var ev = HistoryEvent()
            ev.bytes.0 = active ? 0xD0 : 0xC0
            ev.bytes.1 = pointerID & 0x7F
            ev.bytes.2 = UInt8(truncatingIfNeeded: x >> 4)
            ev.bytes.3 = UInt8(((x & 0x0F) << 4) | ((y >> 8) & 0x0F))
            ev.bytes.4 = UInt8(truncatingIfNeeded: y)
            ev.length = 5
            return ev
        }
    }
}

// MARK: - Takion Real-Time UDP Transport

public final class DSTakionTransport: @unchecked Sendable {
    private enum PacketBaseType: UInt8 {
        case control = 0
        case feedbackHistory = 1
        case video = 2
        case audio = 3
        case congestion = 5
        case feedbackState = 6
    }

    private enum ChunkType: UInt8 {
        case data = 0
        case initChunk = 1
        case initAck = 2
        case dataAck = 3
        case cookie = 0x0A
        case cookieAck = 0x0B
    }

    private struct OutboundControlEntry {
        var seqNum: UInt32
        var packetBytes: [UInt8]
        var lastSentMonotonicNs: UInt64
        var tries: Int
    }

    private struct InboundControlChunk {
        var seqNum: UInt32
        var chunkFlags: UInt8
        var rawBody: Data
    }

    private struct AssembledControlMessage {
        var subtype: UInt8
        var payload: Data
    }

    public let protocolVersion: UInt8
    public let hostAddress: String
    public let port: UInt16
    public let expectCrypto: Bool
    public let dontFragment: Bool
    public let logger: DSTelemetryLogger?

    // Advertise 2 MB receiver window instead of legacy 100 KB so PS5 never throttles high-bitrate keyframes
    private static let advertisedWindowBytes: UInt32 = 0x0020_0000
    private static let outboundStreamCount: UInt16 = 0x0064
    private static let inboundStreamCount: UInt16 = 0x0064
    private static let controlRetransmitNs: UInt64 = 150_000_000
    private static let maxControlRetries = 24
    private static let maxControlQueueSize = 64
    private static let maxFragmentedControlBytes = 262_144

    private var socketFD: Int32 = -1
    private var pendingAdoptedSocket: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var receiveThread: Thread?
    private let rxExitSemaphore = DispatchSemaphore(value: 0)
    private var rxLoopStarted = false

    private let stateLock = DSUnfairLock()
    private var isStopping: Bool = false
    private let localTag: UInt32
    private var remoteTag: UInt32 = 0
    private var nextLocalSeqNum: UInt32

    private var localCipher: DSStreamCipher?
    private var remoteCipher: DSStreamCipher?
    private var localKeyPosition: UInt64 = 0
    private let remoteKeyTracker = DSKeyPositionTracker()

    private var outboundRetransmitQueue: [OutboundControlEntry] = []
    /// Round trip measured on reliable control chunks (DATA → DATA_ACK), never on retransmitted ones (Karn).
    private var rttEstimator = DSRTTEstimator()
    private var expectedRemoteSeqNum: UInt32 = 0
    private var inboundControlReorder: [UInt32: InboundControlChunk] = [:]
    private var assemblingControlSubtype: UInt8?
    private var assemblingControlPayload = Data()
    /// A control message went over `maxFragmentedControlBytes`: its remaining chunks are skipped until its
    /// last one, instead of each being read as the start of a new message.
    private var discardingOversizedControlMessage = false
    private var postponedEncryptedDatagrams: [[UInt8]] = []

    // Sliding 256-packet congestion loss tracker (zero heap allocations)
    private let congestionLock = DSUnfairLock()
    private var packetWindowInitialized = false
    private var highestVideoPacketSeq: UInt16 = 0
    private var slidingReceivedBitmap: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    private var intervalReceivedCount: UInt32 = 0
    private var intervalLostCount: UInt32 = 0
    private var intervalReceivedBytes: UInt64 = 0
    private var gmacFailuresSinceLastLog: UInt32 = 0
    private var lastGMACLogNs: UInt64 = 0

    /// Human-readable reason of the last `.disconnected` event (shown to the user).
    public private(set) var lastDisconnectReason: String = "Flux UDP Takion interrompu"

    // Hot-path callbacks
    public var onEvent: ((DSTakionEvent) -> Void)?
    public var onMediaUnit: ((DSTakionMediaUnit) -> Void)?
    /// Called after every wake-up of the receive loop. Returns true when it has to be called again within 2 ms.
    public var onPeriodicTick: (() -> Bool)?
    /// Longest sleep of the receive loop when nothing is pending. A packet always wakes it at once.
    private static let idleWaitMs: Int32 = 20

    public init(
        protocolVersion: UInt8,
        hostAddress: String,
        port: UInt16,
        expectCrypto: Bool,
        dontFragment: Bool = false,
        logger: DSTelemetryLogger? = nil,
        adoptedSocket: Int32? = nil
    ) {
        self.pendingAdoptedSocket = adoptedSocket ?? -1
        self.protocolVersion = protocolVersion
        self.hostAddress = hostAddress
        self.port = port
        self.expectCrypto = expectCrypto
        self.dontFragment = dontFragment
        self.logger = logger

        let randTag = UInt32.random(in: 1...UInt32.max)
        self.localTag = randTag
        self.nextLocalSeqNum = randTag
    }

    deinit {
        close()
    }

    // MARK: - Lifecycle

    public func connect() throws {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            close()
            throw DualStreamError.networkFailure("Unable to create wake pipe")
        }
        stateLock.withLock {
            wakePipeReadFD = fds[0]
            wakePipeWriteFD = fds[1]
        }
        _ = fcntl(fds[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(fds[1], F_SETFL, O_NONBLOCK)

        let adopted = stateLock.withLock { () -> Int32 in
            let fd = pendingAdoptedSocket
            pendingAdoptedSocket = -1
            if fd >= 0 { socketFD = fd }
            return fd
        }

        if adopted >= 0 {
            ds_tune_realtime_udp_socket(adopted, dontFragment)
            // Drop hole-punch packets still queued on the socket.
            var scratch = [UInt8](repeating: 0, count: 1500)
            while true {
                var pfd = pollfd(fd: adopted, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&pfd, 1, 0) > 0 else { break }
                if Darwin.recv(adopted, &scratch, scratch.count, 0) < 0 { break }
            }
        } else {
            try openConnectedSocket()
        }

        let thread = Thread { [weak self] in
            self?.runReceiveLoop()
        }
        thread.name = "com.nadhir.dualstream.takion.rx"
        thread.qualityOfService = .userInteractive
        stateLock.withLock {
            self.receiveThread = thread
            self.rxLoopStarted = true
        }
        thread.start()
    }

    private func openConnectedSocket() throws {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var resPtr: UnsafeMutablePointer<addrinfo>?
        let portString = String(port)
        let gaiErr = getaddrinfo(hostAddress, portString, &hints, &resPtr)
        guard gaiErr == 0, let firstAddr = resPtr else {
            close()
            throw DualStreamError.networkFailure("Cannot resolve \(hostAddress):\(port)")
        }
        defer { freeaddrinfo(resPtr) }

        let fd = Darwin.socket(firstAddr.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            close()
            throw DualStreamError.networkFailure("Cannot allocate UDP socket")
        }

        ds_tune_realtime_udp_socket(fd, dontFragment)

        if Darwin.connect(fd, firstAddr.pointee.ai_addr, firstAddr.pointee.ai_addrlen) < 0 {
            let errCode = errno
            Darwin.close(fd)
            close()
            throw DualStreamError.networkFailure("UDP connect failed (errno \(errCode))")
        }

        let shouldCloseImmediately = stateLock.withLock { () -> Bool in
            if isStopping {
                return true
            }
            socketFD = fd
            return false
        }
        if shouldCloseImmediately {
            Darwin.close(fd)
            throw DualStreamError.canceled
        }
    }

    public func close() {
        let (alreadyStopping, pipeWrite, rxThread, started) = stateLock.withLock {
            () -> (Bool, Int32, Thread?, Bool) in
            let was = isStopping
            isStopping = true
            outboundRetransmitQueue.removeAll()
            return (was, wakePipeWriteFD, receiveThread, rxLoopStarted)
        }

        if !alreadyStopping && pipeWrite >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(pipeWrite, &b, 1)
        }

        if !alreadyStopping, started, let rxThread, Thread.current !== rxThread {
            _ = rxExitSemaphore.wait(timeout: .now() + .milliseconds(150))
        }

        let (sockToClose, unadoptedToClose, readPipeToClose, writePipeToClose) = stateLock.withLock {
            () -> (Int32, Int32, Int32, Int32) in
            let s = socketFD; socketFD = -1
            let a = pendingAdoptedSocket; pendingAdoptedSocket = -1
            let r = wakePipeReadFD; wakePipeReadFD = -1
            let w = wakePipeWriteFD; wakePipeWriteFD = -1
            receiveThread = nil
            return (s, a, r, w)
        }

        if sockToClose >= 0 { Darwin.close(sockToClose) }
        if unadoptedToClose >= 0 && unadoptedToClose != sockToClose { Darwin.close(unadoptedToClose) }
        if readPipeToClose >= 0 { Darwin.close(readPipeToClose) }
        if writePipeToClose >= 0 { Darwin.close(writePipeToClose) }
    }

    /// Installs negotiated ECDH AES-CTR/GMAC stream ciphers immediately after `BANG` verification.
    public func installStreamCiphers(local: DSStreamCipher, remote: DSStreamCipher) {
        var toReplay: [[UInt8]] = []
        stateLock.lock()
        self.localCipher = local
        self.remoteCipher = remote
        if !postponedEncryptedDatagrams.isEmpty {
            toReplay = postponedEncryptedDatagrams
            postponedEncryptedDatagrams.removeAll(keepingCapacity: false)
        }
        stateLock.unlock()

        for var pkt in toReplay {
            pkt.withUnsafeMutableBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    handleIncomingDatagram(base, count: ptr.count)
                }
            }
        }
    }

    // MARK: - Congestion Window Snapshot

    private let arrivalLock = DSUnfairLock()
    private var lastArrivalNs: UInt64 = 0

    /// Time since anything came from the console; nil before the first packet.
    var secondsWithoutData: TimeInterval? {
        let last = arrivalLock.withLock { lastArrivalNs }
        return last == 0 ? nil : Double(DispatchTime.now().uptimeNanoseconds &- last) / 1e9
    }

    /// Drains received/lost packet counts plus total media bytes received in the interval.
    public func drainCongestionCountersWithBytes() -> (received: UInt16, lost: UInt16, bytes: UInt64) {
        congestionLock.lock()
        let rx = UInt16(clamping: intervalReceivedCount)
        let lost = UInt16(clamping: intervalLostCount)
        let bytes = intervalReceivedBytes
        intervalReceivedCount = 0
        intervalLostCount = 0
        intervalReceivedBytes = 0
        congestionLock.unlock()
        return (rx, lost, bytes)
    }

    /// Caps the loss ratio we *report* to the console so minor FEC-absorbed Wi-Fi loss doesn't
    /// trigger aggressive bitrate drops.
    public static func cappedLossForReport(received: UInt16, lost: UInt16, maxRatio: Double) -> UInt16 {
        guard lost > 0, maxRatio >= 0 else { return lost }
        let total = Double(received) + Double(lost)
        guard total > 0 else { return 0 }
        let cap = (total * maxRatio).rounded(.down)
        return UInt16(clamping: Int(min(Double(lost), cap)))
    }

    @inline(__always)
    func recordVideoPacketSequence(_ seq: UInt16, byteCount: Int = 0) {
        congestionLock.lock()
        defer { congestionLock.unlock() }

        intervalReceivedBytes &+= UInt64(max(0, byteCount))

        if !packetWindowInitialized {
            packetWindowInitialized = true
            highestVideoPacketSeq = seq
            // Nothing is missing before the first packet: an empty window counted 255 lost packets at each start.
            slidingReceivedBitmap = (.max, .max, .max, .max)
            intervalReceivedCount &+= 1
            return
        }

        if DSSeq16.greaterThan(seq, highestVideoPacketSeq) {
            let delta = Int(seq &- highestVideoPacketSeq)
            if delta >= 256 {
                let setCount = slidingReceivedBitmap.0.nonzeroBitCount
                    + slidingReceivedBitmap.1.nonzeroBitCount
                    + slidingReceivedBitmap.2.nonzeroBitCount
                    + slidingReceivedBitmap.3.nonzeroBitCount
                let missedInWindow = 256 - setCount
                let extraGap = delta - 256
                intervalLostCount &+= UInt32(max(0, missedInWindow + extraGap))
                slidingReceivedBitmap = (1, 0, 0, 0)
            } else {
                for _ in 0..<delta {
                    let retiringBit = (slidingReceivedBitmap.3 >> 63) & 1
                    if retiringBit == 0 {
                        intervalLostCount &+= 1
                    }
                    slidingReceivedBitmap.3 = (slidingReceivedBitmap.3 << 1) | (slidingReceivedBitmap.2 >> 63)
                    slidingReceivedBitmap.2 = (slidingReceivedBitmap.2 << 1) | (slidingReceivedBitmap.1 >> 63)
                    slidingReceivedBitmap.1 = (slidingReceivedBitmap.1 << 1) | (slidingReceivedBitmap.0 >> 63)
                    slidingReceivedBitmap.0 = (slidingReceivedBitmap.0 << 1)
                }
                slidingReceivedBitmap.0 |= 1
            }
            highestVideoPacketSeq = seq
            intervalReceivedCount &+= 1
        } else {
            let age = Int(highestVideoPacketSeq &- seq)
            if age < 256 {
                let word = age >> 6
                let bit = UInt64(1) << UInt64(age & 63)
                switch word {
                case 0:
                    if (slidingReceivedBitmap.0 & bit) == 0 {
                        slidingReceivedBitmap.0 |= bit
                        intervalReceivedCount &+= 1
                    }
                case 1:
                    if (slidingReceivedBitmap.1 & bit) == 0 {
                        slidingReceivedBitmap.1 |= bit
                        intervalReceivedCount &+= 1
                    }
                case 2:
                    if (slidingReceivedBitmap.2 & bit) == 0 {
                        slidingReceivedBitmap.2 |= bit
                        intervalReceivedCount &+= 1
                    }
                default:
                    if (slidingReceivedBitmap.3 & bit) == 0 {
                        slidingReceivedBitmap.3 |= bit
                        intervalReceivedCount &+= 1
                    }
                }
            }
        }
    }

    // MARK: - Outbound Packet Senders

    /// Measured control round trip (nil until the console acknowledged a chunk sent once).
    public func roundTripSnapshot() -> DSRTTEstimator {
        stateLock.withLock { rttEstimator }
    }

    @discardableResult
    public func sendRawDatagram(_ ptr: UnsafeRawPointer, count: Int) -> Bool {
        let fd = stateLock.withLock { isStopping ? -1 : socketFD }
        guard fd >= 0, count > 0 else { return false }
        return Darwin.send(fd, ptr, count, 0) == count
    }

    @inline(__always)
    private func reserveLocalKeyPosition(advancingBy rawBytes: Int) -> (keyPos: UInt64, cipher: DSStreamCipher?) {
        let alignedAdvance = UInt64((max(rawBytes, 16) + 15) & ~15)
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let cipher = localCipher else {
            return (0, nil)
        }
        let current = localKeyPosition
        localKeyPosition = current &+ alignedAdvance
        return (current, cipher)
    }

    private func writeControlHeader(
        into dst: UnsafeMutablePointer<UInt8>,
        tag: UInt32,
        keyPos: UInt64,
        chunkType: ChunkType,
        chunkFlags: UInt8,
        payloadDataSize: Int
    ) {
        let clampedSize = min(max(payloadDataSize, 0), 65_531)
        UnsafeMutableRawPointer(dst + 0).storeBytes(of: tag.bigEndian, as: UInt32.self)
        UnsafeMutableRawPointer(dst + 4).storeBytes(of: UInt32(0), as: UInt32.self) // GMAC slot
        UnsafeMutableRawPointer(dst + 8).storeBytes(of: UInt32(truncatingIfNeeded: keyPos).bigEndian, as: UInt32.self)
        dst[12] = chunkType.rawValue
        dst[13] = chunkFlags
        UnsafeMutableRawPointer(dst + 14).storeBytes(of: UInt16(clampedSize + 4).bigEndian, as: UInt16.self)
    }

    private func applyControlOrCongestionMAC(
        buffer: UnsafeMutablePointer<UInt8>,
        count: Int,
        keyPos: UInt64,
        cipher: DSStreamCipher?
    ) throws {
        let baseType = buffer[0] & 0x0F
        let macOffset: Int
        let keyPosOffset: Int
        if baseType == PacketBaseType.control.rawValue {
            macOffset = 5
            keyPosOffset = 9
        } else if baseType == PacketBaseType.congestion.rawValue {
            macOffset = 7
            keyPosOffset = 11
        } else {
            return
        }

        memset(buffer + macOffset, 0, 4)
        guard let cipher else { return }

        var savedKeyPos: UInt32 = 0
        memcpy(&savedKeyPos, buffer + keyPosOffset, 4)
        memset(buffer + keyPosOffset, 0, 4)

        try cipher.computeGMAC(
            keyPosition: keyPos,
            buffer: buffer,
            count: count,
            tagOut: buffer + macOffset
        )
        memcpy(buffer + keyPosOffset, &savedKeyPos, 4)
    }

    /// Sends reliable SCTP-like control DATA chunk (with 150 ms automatic retransmission until `DATA_ACK`).
    @discardableResult
    public func sendControlData(
        channel: UInt16,
        payload: Data,
        chunkFlags: UInt8 = 1,
        isContinuation: Bool = false
    ) throws -> UInt32 {
        let headerExtra = isContinuation ? 8 : 9
        guard headerExtra + payload.count <= 65_531 else {
            throw DualStreamError.invalidInput("Control chunk payload exceeds Takion 64 KB limit")
        }
        let packetSize = 1 + 16 + headerExtra + payload.count
        var packet = [UInt8](repeating: 0, count: packetSize)

        let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: payload.count)
        let (seq, tag) = stateLock.withLock { () -> (UInt32, UInt32) in
            let s = nextLocalSeqNum
            nextLocalSeqNum &+= 1
            return (s, remoteTag)
        }

        try packet.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            base[0] = PacketBaseType.control.rawValue
            writeControlHeader(
                into: base + 1,
                tag: tag,
                keyPos: keyPos,
                chunkType: .data,
                chunkFlags: chunkFlags,
                payloadDataSize: headerExtra + payload.count
            )
            let pl = base + 17
            UnsafeMutableRawPointer(pl + 0).storeBytes(of: seq.bigEndian, as: UInt32.self)
            UnsafeMutableRawPointer(pl + 4).storeBytes(of: channel.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(pl + 6).storeBytes(of: UInt16(0), as: UInt16.self)
            if !isContinuation {
                pl[8] = 0 // Protobuf subtype
            }
            if !payload.isEmpty {
                _ = payload.copyBytes(to: UnsafeMutableBufferPointer(start: pl + headerExtra, count: payload.count))
            }

            try applyControlOrCongestionMAC(
                buffer: base,
                count: packetSize,
                keyPos: keyPos,
                cipher: cipher
            )
            _ = sendRawDatagram(base, count: packetSize)
        }

        stateLock.withLock {
            guard !isStopping else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            outboundRetransmitQueue.append(
                OutboundControlEntry(seqNum: seq, packetBytes: packet, lastSentMonotonicNs: nowNs, tries: 0)
            )
            if outboundRetransmitQueue.count > Self.maxControlQueueSize {
                outboundRetransmitQueue.removeFirst(outboundRetransmitQueue.count - Self.maxControlQueueSize)
            }
        }

        return seq
    }

    /// Sends a potentially large protobuf message (such as `BIG`), fragmenting cleanly across MTU boundaries.
    public func sendProtobufMessage(_ data: Data, channel: UInt16, pathMTU: UInt32 = 1454) throws {
        let usableMTU = max(Int(pathMTU) - 50, 256)
        if data.count + 26 <= usableMTU {
            _ = try sendControlData(channel: channel, payload: data, chunkFlags: 1, isContinuation: false)
            return
        }

        var offset = 0
        var first = true
        while offset < data.count {
            let overhead = first ? 26 : 25
            let remaining = data.count - offset
            let isLast = (remaining + overhead) <= usableMTU
            let chunkLen = isLast ? remaining : (usableMTU - overhead)
            let startIdx = data.index(data.startIndex, offsetBy: offset)
            let endIdx = data.index(startIdx, offsetBy: chunkLen)
            let slice = data.subdata(in: startIdx..<endIdx)
            _ = try sendControlData(
                channel: channel,
                payload: slice,
                chunkFlags: isLast ? 1 : 0,
                isContinuation: !first
            )
            first = false
            offset += chunkLen
        }
    }

    /// Formats, encrypts, authenticates, and transmits a 480 Hz / 125 Hz gamepad motion + stick packet on stack memory.
    @discardableResult
    public func sendFeedbackState(sequence: UInt16, state: DSGamepadState) throws -> Bool {
        var packet = (
            UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0)
        ) // 40 bytes stack buffer (max needed = 12 + 28 = 40)

        return try withUnsafeMutableBytes(of: &packet) { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            base[0] = PacketBaseType.feedbackState.rawValue
            UnsafeMutableRawPointer(base + 1).storeBytes(of: sequence.bigEndian, as: UInt16.self)
            base[3] = 0
            UnsafeMutableRawPointer(base + 4).storeBytes(of: UInt32(0), as: UInt32.self)
            UnsafeMutableRawPointer(base + 8).storeBytes(of: UInt32(0), as: UInt32.self)

            let payloadLen = DSGamepadWireFormatter.writeStatePayload(
                state,
                protocolVersion: protocolVersion,
                into: base + 12
            )
            let totalLen = 12 + payloadLen

            let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: payloadLen + 16)
            if let cipher {
                try cipher.transformInPlace(
                    keyPosition: keyPos &+ 16,
                    buffer: base + 12,
                    count: payloadLen
                )
                UnsafeMutableRawPointer(base + 4).storeBytes(
                    of: UInt32(truncatingIfNeeded: keyPos).bigEndian,
                    as: UInt32.self
                )
                try cipher.computeGMAC(
                    keyPosition: keyPos,
                    buffer: base,
                    count: totalLen,
                    tagOut: base + 8
                )
            }
            return sendRawDatagram(base, count: totalLen)
        }
    }

    /// Formats, encrypts, authenticates, and transmits button/trigger/touchpad history events.
    @discardableResult
    public func sendFeedbackHistory(
        sequence: UInt16,
        eventCount: UInt8,
        eventsPayload: UnsafeBufferPointer<UInt8>
    ) throws -> Bool {
        let payloadLen = eventsPayload.count
        let totalLen = 12 + payloadLen

        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: totalLen) { scratch -> Bool in
            guard let base = scratch.baseAddress else { return false }
            base[0] = PacketBaseType.feedbackHistory.rawValue
            UnsafeMutableRawPointer(base + 1).storeBytes(of: sequence.bigEndian, as: UInt16.self)
            base[3] = eventCount > 0 ? (eventCount - 1) : 0
            UnsafeMutableRawPointer(base + 4).storeBytes(of: UInt32(0), as: UInt32.self)
            UnsafeMutableRawPointer(base + 8).storeBytes(of: UInt32(0), as: UInt32.self)
            if payloadLen > 0, let src = eventsPayload.baseAddress {
                memcpy(base + 12, src, payloadLen)
            }

            let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: payloadLen + 16)
            if let cipher {
                try cipher.transformInPlace(
                    keyPosition: keyPos &+ 16,
                    buffer: base + 12,
                    count: payloadLen
                )
                UnsafeMutableRawPointer(base + 4).storeBytes(
                    of: UInt32(truncatingIfNeeded: keyPos).bigEndian,
                    as: UInt32.self
                )
                try cipher.computeGMAC(
                    keyPosition: keyPos,
                    buffer: base,
                    count: totalLen,
                    tagOut: base + 8
                )
            }
            return sendRawDatagram(base, count: totalLen)
        }
    }

    /// Sends periodic 15-byte congestion feedback report so the PlayStation maintains peak bitrate.
    public func sendCongestionReport(received: UInt16, lost: UInt16) throws {
        var buf = [UInt8](repeating: 0, count: 15)
        let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: 16)

        try buf.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            base[0] = PacketBaseType.congestion.rawValue
            UnsafeMutableRawPointer(base + 1).storeBytes(of: UInt16(0), as: UInt16.self)
            UnsafeMutableRawPointer(base + 3).storeBytes(of: received.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(base + 5).storeBytes(of: lost.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(base + 7).storeBytes(of: UInt32(0), as: UInt32.self)
            UnsafeMutableRawPointer(base + 11).storeBytes(
                of: UInt32(truncatingIfNeeded: keyPos).bigEndian,
                as: UInt32.self
            )
            try applyControlOrCongestionMAC(buffer: base, count: 15, keyPos: keyPos, cipher: cipher)
            _ = sendRawDatagram(base, count: 15)
        }
    }

    /// Encrypts, authenticates, and sends an outbound Opus microphone packet (3-frame redundancy).
    public func sendMicrophonePacket(
        frameIndex: UInt16,
        threeFramesPayload: UnsafeBufferPointer<UInt8>,
        isPS5: Bool
    ) throws {
        let headerLen = isPS5 ? 20 : 19
        let payloadLen = threeFramesPayload.count
        let totalLen = headerLen + payloadLen

        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: totalLen) { buf in
            guard let base = buf.baseAddress else { return }
            base[0] = PacketBaseType.audio.rawValue
            UnsafeMutableRawPointer(base + 1).storeBytes(of: frameIndex.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(base + 3).storeBytes(of: (frameIndex &+ 1).bigEndian, as: UInt16.self)
            let unitsWord: UInt32 = (10273 & 0xFFFF) | ((2 & 0xFF) << 16)
            UnsafeMutableRawPointer(base + 5).storeBytes(of: unitsWord.bigEndian, as: UInt32.self)
            base[9] = 5 // Opus mic codec tag
            UnsafeMutableRawPointer(base + 10).storeBytes(of: UInt32(0), as: UInt32.self)
            UnsafeMutableRawPointer(base + 14).storeBytes(of: UInt32(0), as: UInt32.self)
            base[18] = 0
            if isPS5 { base[19] = 0 }
            if payloadLen > 0, let src = threeFramesPayload.baseAddress {
                memcpy(base + headerLen, src, payloadLen)
            }

            let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: payloadLen + 16)
            if let cipher {
                try cipher.transformInPlace(
                    keyPosition: keyPos &+ 16,
                    buffer: base + headerLen,
                    count: payloadLen
                )
                UnsafeMutableRawPointer(base + 14).storeBytes(
                    of: UInt32(truncatingIfNeeded: keyPos).bigEndian,
                    as: UInt32.self
                )
                try cipher.computeGMAC(
                    keyPosition: keyPos,
                    buffer: base,
                    count: totalLen,
                    tagOut: base + 10
                )
            }
            _ = sendRawDatagram(base, count: totalLen)
        }
    }

    private func sendDataAck(cumulativeSeq: UInt32) {
        var buf = [UInt8](repeating: 0, count: 29) // 1 + 16 + 12
        let (keyPos, cipher) = reserveLocalKeyPosition(advancingBy: 32)
        let tag = stateLock.withLock { remoteTag }

        buf.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            base[0] = PacketBaseType.control.rawValue
            writeControlHeader(
                into: base + 1,
                tag: tag,
                keyPos: keyPos,
                chunkType: .dataAck,
                chunkFlags: 0,
                payloadDataSize: 12
            )
            let ack = base + 17
            UnsafeMutableRawPointer(ack + 0).storeBytes(of: cumulativeSeq.bigEndian, as: UInt32.self)
            UnsafeMutableRawPointer(ack + 4).storeBytes(of: Self.advertisedWindowBytes.bigEndian, as: UInt32.self)
            UnsafeMutableRawPointer(ack + 8).storeBytes(of: UInt32(0), as: UInt32.self)
            try? applyControlOrCongestionMAC(buffer: base, count: 29, keyPos: keyPos, cipher: cipher)
            _ = sendRawDatagram(base, count: 29)
        }
    }

    // MARK: - Handshake & Real-Time Receive Loop

    private func runReceiveLoop() {
        defer { rxExitSemaphore.signal() }
        ds_elevate_realtime_thread("com.nadhir.dualstream.takion.rx")

        guard performHandshake() else {
            if !stateLock.withLock({ isStopping }) {
                lastDisconnectReason = DSLf("la console n'a pas accepté la connexion du flux vidéo (port %@)", "\(port)")
                onEvent?(.disconnected)
            }
            return
        }

        onEvent?(.connected)

        // Reusable 2 KB stack-resident receive buffer: ZERO malloc/free per UDP packet
        var rxBuffer = [UInt8](repeating: 0, count: 2048)
        var isPending = true

        while true {
            if stateLock.withLock({ isStopping }) { break }

            // Between two frames there is nothing to check: waking up 500 times a second kept a core from resting.
            let ready = waitReadable(timeoutMs: isPending ? 2 : Self.idleWaitMs)
            if ready < 0 {
                if !stateLock.withLock({ isStopping }) {
                    lastDisconnectReason = DSL("le socket réseau du flux a été fermé par macOS")
                    logger?.log(.error, category: "Takion", "Boucle de réception arrêtée : socket invalide")
                }
                break
            }

            if ready > 0 {
                let activeSock = stateLock.withLock { isStopping ? -1 : socketFD }
                if activeSock < 0 { break }

                var drainedInBurst = 0
                rxBuffer.withUnsafeMutableBufferPointer { bufPtr in
                    guard let base = bufPtr.baseAddress else { return }
                    while drainedInBurst < 128 {
                        let flags: Int32 = drainedInBurst == 0 ? 0 : MSG_DONTWAIT
                        let n = Darwin.recv(activeSock, base, bufPtr.count, flags)
                        if n > 0 {
                            drainedInBurst += 1
                            handleIncomingDatagram(base, count: n)
                        } else {
                            break
                        }
                    }
                }
                if drainedInBurst > 0 {
                    let now = DispatchTime.now().uptimeNanoseconds
                    arrivalLock.withLock { lastArrivalNs = now }
                }
                if drainedInBurst == 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    if stateLock.withLock({ isStopping }) { break }
                }
            }

            retransmitPendingControlPacketsIfNeeded()
            isPending = onPeriodicTick?() ?? false
        }

        onEvent?(.disconnected)
    }

    static func hexPrefix(_ bytes: [UInt8], _ n: Int) -> String {
        guard n > 0 else { return "-" }
        return bytes.prefix(min(n, 24)).map { String(format: "%02x", $0) }.joined()
    }

    private var transientSocketErrors: UInt32 = 0
    private var lastSocketErrorLogNs: UInt64 = 0

    private func noteTransientSocketError(_ code: Int32) {
        transientSocketErrors &+= 1
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if nowNs &- lastSocketErrorLogNs >= 1_000_000_000 {
            lastSocketErrorLogNs = nowNs
            let detail = code != 0 ? String(cString: strerror(code)) : "inconnue"
            logger?.log(.warning, category: "Takion", "Erreur réseau passagère ignorée (\(detail), total \(transientSocketErrors))")
        }
    }

    private func waitReadable(timeoutMs: Int32) -> Int32 {
        let (sock, pipeFD, stopping) = stateLock.withLock { (socketFD, wakePipeReadFD, isStopping) }
        guard !stopping, sock >= 0 else { return -1 }

        var pfds = (
            pollfd(fd: sock, events: Int16(POLLIN), revents: 0),
            pollfd(fd: pipeFD, events: Int16(POLLIN), revents: 0)
        )
        let nfds: nfds_t = pipeFD >= 0 ? 2 : 1
        let rc = withUnsafeMutableBytes(of: &pfds) { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.poll(base.assumingMemoryBound(to: pollfd.self), nfds, timeoutMs)
        }
        if rc < 0 {
            return errno == EINTR ? 0 : -1
        }
        if pipeFD >= 0 && (pfds.1.revents & Int16(POLLIN)) != 0 {
            return -1
        }
        if (pfds.0.revents & Int16(POLLNVAL)) != 0 {
            return -1
        }
        if (pfds.0.revents & Int16(POLLIN)) != 0 {
            return 1
        }
        if (pfds.0.revents & Int16(POLLERR | POLLHUP)) != 0 {
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            noteTransientSocketError(soError)
            return 0
        }
        return 0
    }

    private func performHandshake() -> Bool {
        var initPacket = [UInt8](repeating: 0, count: 33) // 1 + 16 + 16
        initPacket.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            base[0] = PacketBaseType.control.rawValue
            writeControlHeader(
                into: base + 1,
                tag: 0,
                keyPos: 0,
                chunkType: .initChunk,
                chunkFlags: 0,
                payloadDataSize: 16
            )
            let pl = base + 17
            UnsafeMutableRawPointer(pl + 0).storeBytes(of: localTag.bigEndian, as: UInt32.self)
            UnsafeMutableRawPointer(pl + 4).storeBytes(of: Self.advertisedWindowBytes.bigEndian, as: UInt32.self)
            UnsafeMutableRawPointer(pl + 8).storeBytes(of: Self.outboundStreamCount.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(pl + 10).storeBytes(of: Self.inboundStreamCount.bigEndian, as: UInt16.self)
            UnsafeMutableRawPointer(pl + 12).storeBytes(of: localTag.bigEndian, as: UInt32.self)
        }

        var cookie = [UInt8](repeating: 0, count: 32)
        var gotInitAck = false
        var rx = [UInt8](repeating: 0, count: 512)

        for attempt in 0..<8 where !gotInitAck {
            if stateLock.withLock({ isStopping }) { return false }
            if attempt > 0 {
                logger?.log(.info, category: "Takion", "Connexion au flux : nouvelle tentative \(attempt + 1)/8")
            }
            let sentInit = initPacket.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return sendRawDatagram(base, count: initPacket.count)
            }
            let readyInit = waitReadable(timeoutMs: 1500)
            logger?.log(.debug, category: "Takion", "[\(port)] INIT #\(attempt + 1) envoyé=\(sentInit) attente=\(readyInit) errno=\(errno)")
            if readyInit < 0 { return false }
            if readyInit == 0 { continue }

            let activeSock = stateLock.withLock { isStopping ? -1 : socketFD }
            guard activeSock >= 0 else { return false }
            let n = rx.withUnsafeMutableBytes { Darwin.recv(activeSock, $0.baseAddress, $0.count, 0) }
            logger?.log(.debug, category: "Takion", "[\(port)] reçu \(n) octets : \(Self.hexPrefix(rx, n))")
            guard n >= 1 + 16 + 48 else { continue }
            guard rx[0] == PacketBaseType.control.rawValue else { continue }

            let echoedTag = rx.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian }
            let chunkType = rx[13]
            let chunkLen = rx.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 15, as: UInt16.self).bigEndian }
            guard echoedTag == localTag,
                  chunkType == ChunkType.initAck.rawValue,
                  Int(chunkLen) - 4 == 48 else { continue }

            let peerTag = rx.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 17, as: UInt32.self).bigEndian }
            guard peerTag != 0 else { continue }

            stateLock.withLock {
                remoteTag = peerTag
                expectedRemoteSeqNum = peerTag
            }

            for i in 0..<32 { cookie[i] = rx[33 + i] }
            gotInitAck = true
        }

        guard gotInitAck else {
            logger?.log(.error, category: "Takion", "La console ne répond pas sur le port du flux (\(hostAddress):\(port)) : vérifiez le pare-feu du Mac et que le Mac et la console sont sur le même réseau")
            return false
        }

        let negotiatedRemoteTag = stateLock.withLock { remoteTag }
        var cookiePacket = [UInt8](repeating: 0, count: 49) // 1 + 16 + 32
        cookiePacket.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            base[0] = PacketBaseType.control.rawValue
            writeControlHeader(
                into: base + 1,
                tag: negotiatedRemoteTag,
                keyPos: 0,
                chunkType: .cookie,
                chunkFlags: 0,
                payloadDataSize: 32
            )
            for i in 0..<32 { base[17 + i] = cookie[i] }
        }

        for _ in 0..<4 {
            if stateLock.withLock({ isStopping }) { return false }
            let sentCookie = cookiePacket.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return sendRawDatagram(base, count: cookiePacket.count)
            }
            let deadline = DispatchTime.now().uptimeNanoseconds &+ 1_500_000_000
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { break }
                let readyCookie = waitReadable(timeoutMs: 400)
                logger?.log(.debug, category: "Takion", "[\(port)] COOKIE envoyé=\(sentCookie) attente=\(readyCookie) errno=\(errno)")
                if readyCookie < 0 { return false }
                if readyCookie == 0 { break }

                let activeSock = stateLock.withLock { isStopping ? -1 : socketFD }
                guard activeSock >= 0 else { return false }
                let n = rx.withUnsafeMutableBytes { Darwin.recv(activeSock, $0.baseAddress, $0.count, 0) }
                logger?.log(.debug, category: "Takion", "[\(port)] reçu \(n) octets : \(Self.hexPrefix(rx, n))")
                guard n >= 17 else { continue }
                guard rx[0] == PacketBaseType.control.rawValue else { continue }
                let echoedTag = rx.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian }
                guard echoedTag == localTag else { continue }
                let chunkType = rx[13]
                if chunkType == ChunkType.initAck.rawValue {
                    continue // Duplicate INIT_ACK, keep reading for COOKIE_ACK
                }
                if chunkType == ChunkType.cookieAck.rawValue {
                    return true
                }
            }
        }

        logger?.log(.error, category: "Takion", "Handshake COOKIE_ACK timeout (\(hostAddress):\(port))")
        return false
    }

    private func retransmitPendingControlPacketsIfNeeded() {
        let toResend: [[UInt8]] = stateLock.withLock {
            guard !isStopping, !outboundRetransmitQueue.isEmpty else { return [] }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            outboundRetransmitQueue.removeAll { $0.tries >= Self.maxControlRetries }
            var batch: [[UInt8]] = []
            for i in outboundRetransmitQueue.indices {
                let lastSent = outboundRetransmitQueue[i].lastSentMonotonicNs
                if nowNs >= lastSent && (nowNs - lastSent) >= Self.controlRetransmitNs {
                    outboundRetransmitQueue[i].lastSentMonotonicNs = nowNs
                    outboundRetransmitQueue[i].tries += 1
                    batch.append(outboundRetransmitQueue[i].packetBytes)
                }
            }
            return batch
        }

        for pkt in toResend {
            _ = pkt.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return false }
                return sendRawDatagram(base, count: pkt.count)
            }
        }
    }

    // MARK: - Zero-Allocation Datagram Dispatch

    private func handleIncomingDatagram(_ base: UnsafeMutablePointer<UInt8>, count: Int) {
        guard count > 0 else { return }
        let baseTypeRaw = base[0] & 0x0F

        stateLock.lock()
        let cipher = remoteCipher
        if expectCrypto && cipher == nil && (baseTypeRaw == PacketBaseType.video.rawValue || baseTypeRaw == PacketBaseType.audio.rawValue) {
            if postponedEncryptedDatagrams.count < 64 {
                postponedEncryptedDatagrams.append(Array(UnsafeBufferPointer(start: base, count: count)))
            }
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        // Verify GMAC if remote stream cipher is active
        var verifiedKeyPos: UInt64 = 0
        if let cipher {
            let macOffset: Int
            let keyPosOffset: Int
            switch baseTypeRaw {
            case PacketBaseType.control.rawValue:
                macOffset = 5
                keyPosOffset = 9
            case PacketBaseType.video.rawValue, PacketBaseType.audio.rawValue:
                macOffset = 10
                keyPosOffset = 14
            case PacketBaseType.congestion.rawValue:
                macOffset = 7
                keyPosOffset = 11
            default:
                return
            }

            guard count >= max(macOffset + 4, keyPosOffset + 4) else { return }
            let low32 = UnsafeRawPointer(base + keyPosOffset).loadUnaligned(as: UInt32.self).bigEndian
            verifiedKeyPos = remoteKeyTracker.resolve(low32: low32, commit: false)

            let receivedTag: (UInt8, UInt8, UInt8, UInt8) = (
                base[macOffset], base[macOffset + 1], base[macOffset + 2], base[macOffset + 3]
            )
            memset(base + macOffset, 0, 4)

            var savedKeyPos: UInt32 = 0
            let zeroKeyPosForMAC = (baseTypeRaw == PacketBaseType.control.rawValue || baseTypeRaw == PacketBaseType.congestion.rawValue)
            if zeroKeyPosForMAC {
                memcpy(&savedKeyPos, base + keyPosOffset, 4)
                memset(base + keyPosOffset, 0, 4)
            }

            var expectedTag: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
            let macOK: Bool = (try? withUnsafeMutableBytes(of: &expectedTag) { tagBuf in
                guard let tagPtr = tagBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                try cipher.computeGMAC(
                    keyPosition: verifiedKeyPos,
                    buffer: base,
                    count: count,
                    tagOut: tagPtr
                )
            }) != nil

            if zeroKeyPosForMAC {
                memcpy(base + keyPosOffset, &savedKeyPos, 4)
            }

            guard macOK,
                  expectedTag.0 == receivedTag.0,
                  expectedTag.1 == receivedTag.1,
                  expectedTag.2 == receivedTag.2,
                  expectedTag.3 == receivedTag.3 else {
                gmacFailuresSinceLastLog &+= 1
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs &- lastGMACLogNs >= 1_000_000_000 {
                    let n = gmacFailuresSinceLastLog
                    gmacFailuresSinceLastLog = 0
                    lastGMACLogNs = nowNs
                    logger?.log(.warning, category: "Takion", "\(n) paquet(s) rejeté(s) (GMAC invalide) durant la dernière seconde")
                }
                return
            }
            remoteKeyTracker.commit(verifiedKeyPos)
        }

        switch baseTypeRaw {
        case PacketBaseType.control.rawValue:
            handleControlDatagram(base, count: count, authenticated: cipher != nil)
        case PacketBaseType.video.rawValue, PacketBaseType.audio.rawValue:
            handleMediaDatagram(base, count: count, cipher: cipher, preverifiedKeyPos: verifiedKeyPos)
        default:
            break
        }
    }

    private func handleControlDatagram(_ base: UnsafeMutablePointer<UInt8>, count: Int, authenticated: Bool) {
        guard count >= 17 else { return }
        let msg = base + 1
        let msgLen = count - 1

        let tag = UnsafeRawPointer(msg + 0).loadUnaligned(as: UInt32.self).bigEndian
        guard tag == localTag else { return }

        if !authenticated && !expectCrypto {
            let low32 = UnsafeRawPointer(msg + 8).loadUnaligned(as: UInt32.self).bigEndian
            _ = remoteKeyTracker.resolve(low32: low32, commit: true)
        }

        let chunkType = msg[12]
        let chunkFlags = msg[13]
        let chunkSize = Int(UnsafeRawPointer(msg + 14).loadUnaligned(as: UInt16.self).bigEndian)
        guard msgLen == chunkSize + 12, chunkSize >= 4 else { return }

        let payloadLen = chunkSize - 4
        let payloadPtr = msg + 16

        if chunkType == ChunkType.data.rawValue {
            guard payloadLen >= 8 else { return }
            let seqNum = UnsafeRawPointer(payloadPtr + 0).loadUnaligned(as: UInt32.self).bigEndian
            let rawBody = Data(bytes: payloadPtr + 8, count: payloadLen - 8)

            var readyMessages: [AssembledControlMessage] = []
            var ackToSend: UInt32?

            stateLock.lock()
            if DSSeq32.greaterOrEqual(seqNum, expectedRemoteSeqNum) {
                let dist = seqNum &- expectedRemoteSeqNum
                if dist < 64 {
                    inboundControlReorder[seqNum] = InboundControlChunk(
                        seqNum: seqNum,
                        chunkFlags: chunkFlags,
                        rawBody: rawBody
                    )
                    while let next = inboundControlReorder.removeValue(forKey: expectedRemoteSeqNum) {
                        ackToSend = expectedRemoteSeqNum
                        expectedRemoteSeqNum &+= 1

                        let isEndOfMessage = (next.chunkFlags & 1) != 0
                        if discardingOversizedControlMessage {
                            if isEndOfMessage { discardingOversizedControlMessage = false }
                        } else if let activeSubtype = assemblingControlSubtype {
                            if assemblingControlPayload.count + next.rawBody.count <= Self.maxFragmentedControlBytes {
                                assemblingControlPayload.append(next.rawBody)
                                if isEndOfMessage {
                                    readyMessages.append(
                                        AssembledControlMessage(subtype: activeSubtype, payload: assemblingControlPayload)
                                    )
                                    assemblingControlSubtype = nil
                                    assemblingControlPayload.removeAll(keepingCapacity: false)
                                }
                            } else {
                                assemblingControlSubtype = nil
                                assemblingControlPayload.removeAll(keepingCapacity: false)
                                discardingOversizedControlMessage = !isEndOfMessage
                            }
                        } else if let firstByte = next.rawBody.first {
                            let rest = Data(next.rawBody.dropFirst())
                            if isEndOfMessage {
                                readyMessages.append(AssembledControlMessage(subtype: firstByte, payload: rest))
                            } else {
                                assemblingControlSubtype = firstByte
                                assemblingControlPayload = rest
                            }
                        }
                    }
                }
            } else {
                // Peer retransmitted an already-delivered DATA packet: re-ACK latest cumulative seq
                ackToSend = expectedRemoteSeqNum &- 1
            }
            stateLock.unlock()

            if let ackSeq = ackToSend {
                sendDataAck(cumulativeSeq: ackSeq)
            }

            for item in readyMessages {
                if let knownSubtype = DSTakionControlSubtype(rawValue: item.subtype) {
                    onEvent?(.controlData(subtype: knownSubtype, payload: item.payload))
                }
            }
        } else if chunkType == ChunkType.dataAck.rawValue {
            guard payloadLen >= 12 else { return }
            let cumulativeAck = UnsafeRawPointer(payloadPtr + 0).loadUnaligned(as: UInt32.self).bigEndian
            let gapBlocks = Int(UnsafeRawPointer(payloadPtr + 8).loadUnaligned(as: UInt16.self).bigEndian)
            guard payloadLen == 12 + gapBlocks * 4 else { return }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            stateLock.withLock {
                outboundRetransmitQueue.removeAll { entry in
                    let acked = DSSeq32.lessOrEqual(entry.seqNum, cumulativeAck)
                    if acked, entry.tries == 0, nowNs > entry.lastSentMonotonicNs {
                        rttEstimator.add(sampleNs: nowNs - entry.lastSentMonotonicNs)
                    }
                    return acked
                }
            }
        }
    }

    private func handleMediaDatagram(
        _ base: UnsafeMutablePointer<UInt8>,
        count: Int,
        cipher: DSStreamCipher?,
        preverifiedKeyPos: UInt64
    ) {
        // Takion v9 (PS4) and v12 (PS5)
        let baseTypeRaw = base[0] & 0x0F
        let isVideo = (baseTypeRaw == PacketBaseType.video.rawValue)
        let hasNALUInfo = ((base[0] >> 4) & 1) != 0
        let isV12 = (protocolVersion >= 12)
        let minAVHeaderAfterType = isV12 ? (isVideo ? 0x17 : 0x13) : (isVideo ? 0x17 : 0x12)
        guard count - 1 >= minAVHeaderAfterType + 1 else { return }

        let av = base + 1
        let pktIdx = UnsafeRawPointer(av + 0).loadUnaligned(as: UInt16.self).bigEndian
        let frmIdx = UnsafeRawPointer(av + 2).loadUnaligned(as: UInt16.self).bigEndian
        let dword2 = UnsafeRawPointer(av + 4).loadUnaligned(as: UInt32.self).bigEndian

        let unitIdx: UInt16
        let totalUnits: UInt16
        let fecUnits: UInt16
        if isVideo {
            unitIdx = UInt16((dword2 >> 21) & 0x7FF)
            totalUnits = UInt16(((dword2 >> 10) & 0x7FF) + 1)
            fecUnits = UInt16(dword2 & 0x3FF)
        } else {
            unitIdx = UInt16((dword2 >> 24) & 0xFF)
            totalUnits = UInt16(((dword2 >> 16) & 0xFF) + 1)
            fecUnits = UInt16(dword2 & 0xFFFF)
        }

        let codec = av[8]
        let keyPos: UInt64
        if cipher != nil {
            keyPos = preverifiedKeyPos
        } else {
            let low32 = UnsafeRawPointer(av + 13).loadUnaligned(as: UInt32.self).bigEndian
            keyPos = remoteKeyTracker.resolve(low32: low32, commit: true)
        }

        var cursor = 1 + 0x11
        var adaptiveIdx: UInt8 = 0
        var isHaptics = false

        if isVideo {
            guard cursor + 3 <= count else { return }
            adaptiveIdx = base[cursor + 2] >> 5
            cursor += 3
        } else {
            cursor += 1
        }

        if hasNALUInfo {
            cursor += 3
        }

        if isV12 && !isVideo {
            guard cursor < count else { return }
            isHaptics = (base[cursor] == 0x02)
            cursor += 1
        }

        guard cursor <= count else { return }
        let payloadLen = count - cursor
        let payloadStart = base + cursor

        // Decrypt media payload in-place inside the stack receive buffer (zero heap allocations)
        if let cipher, payloadLen > 0 {
            do {
                try cipher.transformInPlace(
                    keyPosition: keyPos &+ 16,
                    buffer: payloadStart,
                    count: payloadLen
                )
            } catch {
                return
            }
        }

        if isVideo {
            recordVideoPacketSequence(pktIdx, byteCount: count)
        }

        let unit = DSTakionMediaUnit(
            frameIndex: frmIdx,
            unitIndex: unitIdx,
            unitsInFrameTotal: totalUnits,
            unitsInFrameFEC: fecUnits,
            codec: codec,
            isVideo: isVideo,
            isHaptics: isHaptics,
            adaptiveStreamIndex: adaptiveIdx,
            payloadPtr: UnsafePointer(payloadStart),
            payloadCount: payloadLen
        )
        onMediaUnit?(unit)
    }
}

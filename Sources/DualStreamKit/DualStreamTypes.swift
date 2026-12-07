import Foundation

/// Translation hook set by the app: DualStreamKit writes its messages in French and the app
/// swaps in the language the user chose. Without the app, strings stay as written.
public enum DSLocalizer {
    nonisolated(unsafe) public static var translate: @Sendable (String) -> String = { $0 }
}

@inline(__always) func DSL(_ s: String) -> String { DSLocalizer.translate(s) }

// MARK: - Console Platform & Capabilities

public enum DSConsolePlatform: Int, Codable, CaseIterable, Sendable {
    case ps4Unknown = 0
    case ps4Legacy8 = 800
    case ps4Legacy9 = 900
    case ps4Modern = 1000
    case ps5Unknown = 1_000_000
    case ps5 = 1_000_100

    public var isPS5: Bool {
        rawValue >= DSConsolePlatform.ps5Unknown.rawValue
    }

    public var isUnknownVariant: Bool {
        self == .ps4Unknown || self == .ps5Unknown
    }

    public var rpVersionHeader: String? {
        switch self {
        case .ps4Legacy8: return "8.0"
        case .ps4Legacy9: return "9.0"
        case .ps4Modern: return "10.0"
        case .ps5, .ps5Unknown: return "1.0"
        case .ps4Unknown: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .ps5, .ps5Unknown: return "PlayStation 5"
        case .ps4Modern: return "PlayStation 4 (FW 8.0+)"
        case .ps4Legacy9: return "PlayStation 4 (FW 7.x)"
        case .ps4Legacy8, .ps4Unknown: return "PlayStation 4"
        }
    }

    public static func fromRPVersion(_ version: String, isPS5: Bool) -> DSConsolePlatform {
        if isPS5 {
            return version == "1.0" ? .ps5 : .ps5Unknown
        }
        switch version {
        case "8.0": return .ps4Legacy8
        case "9.0": return .ps4Legacy9
        case "10.0": return .ps4Modern
        default: return .ps4Unknown
        }
    }
}

public enum DSConsolePowerState: String, Codable, Sendable {
    case unknown
    case ready
    case standby

    public var localizedLabel: String {
        switch self {
        case .ready: return DSL("Allumée • Prête")
        case .standby: return DSL("Mode repos")
        case .unknown: return DSL("Hors ligne / Inconnu")
        }
    }
}

// MARK: - Video & Audio Profiles

public enum DSVideoCodec: Int, Codable, CaseIterable, Identifiable, Sendable {
    case avc = 0
    case hevc = 1
    case hevcHDR10 = 2

    public var id: Int { rawValue }

    public var isHEVC: Bool {
        self == .hevc || self == .hevcHDR10
    }

    public var isHDR: Bool {
        self == .hevcHDR10
    }

    public var displayName: String {
        switch self {
        case .avc: return "H.264 (AVC)"
        case .hevc: return "HEVC (H.265 SDR)"
        case .hevcHDR10: return "HEVC HDR10 (BT.2020 PQ)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .avc: return "H.264"
        case .hevc: return "HEVC"
        case .hevcHDR10: return "HEVC HDR10"
        }
    }
}

public enum DSResolutionPreset: Int, Codable, CaseIterable, Identifiable, Sendable {
    case p360 = 1
    case p540 = 2
    case p720 = 3
    case p1080 = 4

    public var id: Int { rawValue }

    public var dimensions: (width: UInt32, height: UInt32) {
        switch self {
        case .p360: return (640, 360)
        case .p540: return (960, 540)
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        }
    }

    public var defaultBitrateKbps: UInt32 {
        switch self {
        case .p360: return 2_500
        case .p540: return 6_000
        case .p720: return 12_000
        case .p1080: return 22_000
        }
    }

    public var displayName: String {
        switch self {
        case .p360: return "360p (640×360)"
        case .p540: return "540p (960×540)"
        case .p720: return "720p HD (1280×720)"
        case .p1080: return "1080p Full HD (1920×1080)"
        }
    }
}

public enum DSFrameRatePreset: Int, Codable, CaseIterable, Identifiable, Sendable {
    case fps30 = 30
    case fps60 = 60

    public var id: Int { rawValue }
    public var displayName: String { "\(rawValue) FPS" }
}

public struct DSVideoEncodingProfile: Codable, Equatable, Sendable {
    public var resolution: DSResolutionPreset
    public var frameRate: DSFrameRatePreset
    public var bitrateKbps: UInt32
    public var codec: DSVideoCodec

    public init(
        resolution: DSResolutionPreset = .p1080,
        frameRate: DSFrameRatePreset = .fps60,
        bitrateKbps: UInt32 = 22_000,
        codec: DSVideoCodec = .hevc
    ) {
        self.resolution = resolution
        self.frameRate = frameRate
        self.bitrateKbps = bitrateKbps
        self.codec = codec
    }

    public var width: UInt32 { resolution.dimensions.width }
    public var height: UInt32 { resolution.dimensions.height }
    public var maxFPS: UInt32 { UInt32(frameRate.rawValue) }
}

public struct DSMediaMuteFlags: OptionSet, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let audioMuted = DSMediaMuteFlags(rawValue: 1 << 0)
    public static let videoMuted = DSMediaMuteFlags(rawValue: 1 << 1)
}

// MARK: - Discovery & Paired Console Models

public struct DSDiscoveredBeacon: Identifiable, Hashable, Sendable {
    public var id: String { hostID.isEmpty ? hostAddress : hostID }
    public var state: DSConsolePowerState
    public var requestPort: UInt16
    public var hostAddress: String
    public var systemVersion: String
    public var discoveryProtocolVersion: String
    public var hostName: String
    public var hostType: String
    public var hostID: String
    public var runningAppTitleID: String
    public var runningAppName: String
    public var lastSeenAt: Date

    public init(
        state: DSConsolePowerState,
        requestPort: UInt16,
        hostAddress: String,
        systemVersion: String,
        discoveryProtocolVersion: String,
        hostName: String,
        hostType: String,
        hostID: String,
        runningAppTitleID: String,
        runningAppName: String,
        lastSeenAt: Date = Date()
    ) {
        self.state = state
        self.requestPort = requestPort
        self.hostAddress = hostAddress
        self.systemVersion = systemVersion
        self.discoveryProtocolVersion = discoveryProtocolVersion
        self.hostName = hostName
        self.hostType = hostType
        self.hostID = hostID
        self.runningAppTitleID = runningAppTitleID
        self.runningAppName = runningAppName
        self.lastSeenAt = lastSeenAt
    }

    public var isPS5: Bool {
        discoveryProtocolVersion == "00030010" || hostType.uppercased().contains("PS5")
    }

    public var platform: DSConsolePlatform {
        let ver = Int(systemVersion) ?? 0
        if isPS5 {
            return ver >= 8_050_001 ? .ps5 : .ps5Unknown
        }
        if ver >= 8_000_000 { return .ps4Modern }
        if ver >= 7_000_000 { return .ps4Legacy9 }
        if ver > 0 { return .ps4Legacy8 }
        return .ps4Modern
    }

    public var macAddressBytes: Data? {
        Data(hexEncoded: hostID)
    }
}

public struct DSPairedConsole: Identifiable, Codable, Hashable, Sendable {
    public var id: String { macAddressHex }
    public var platform: DSConsolePlatform
    public var serverMAC: Data
    public var serverNickname: String
    public var registKey: Data      // 16 bytes (padded with 0)
    public var morningKey: Data     // 16 bytes RP-Key
    public var keyType: UInt32
    public var consolePasscode: String?
    public var apSSID: String
    public var apName: String

    public init(
        platform: DSConsolePlatform,
        serverMAC: Data,
        serverNickname: String,
        registKey: Data,
        morningKey: Data,
        keyType: UInt32 = 0,
        consolePasscode: String? = nil,
        apSSID: String = "",
        apName: String = ""
    ) {
        self.platform = platform
        self.serverMAC = serverMAC
        self.serverNickname = serverNickname
        self.registKey = registKey
        self.morningKey = morningKey
        self.keyType = keyType
        self.consolePasscode = consolePasscode
        self.apSSID = apSSID
        self.apName = apName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.platform = (try? c.decodeIfPresent(DSConsolePlatform.self, forKey: .platform)) ?? .ps5
        self.serverMAC = (try? c.decodeIfPresent(Data.self, forKey: .serverMAC)) ?? Data()
        self.serverNickname = (try? c.decodeIfPresent(String.self, forKey: .serverNickname)) ?? "PlayStation"
        self.registKey = (try? c.decodeIfPresent(Data.self, forKey: .registKey)) ?? Data(count: 16)
        self.morningKey = (try? c.decodeIfPresent(Data.self, forKey: .morningKey)) ?? Data(count: 16)
        self.keyType = (try? c.decodeIfPresent(UInt32.self, forKey: .keyType)) ?? 0
        self.consolePasscode = try? c.decodeIfPresent(String.self, forKey: .consolePasscode)
        self.apSSID = (try? c.decodeIfPresent(String.self, forKey: .apSSID)) ?? ""
        self.apName = (try? c.decodeIfPresent(String.self, forKey: .apName)) ?? ""
    }

    public var macAddressHex: String {
        serverMAC.map { String(format: "%02x", $0) }.joined()
    }

    public var formattedMAC: String {
        serverMAC.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// MARK: - Gamepad & Haptic Models

public struct DSGamepadButtons: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let cross     = DSGamepadButtons(rawValue: 1 << 0)
    public static let circle    = DSGamepadButtons(rawValue: 1 << 1)
    public static let square    = DSGamepadButtons(rawValue: 1 << 2)
    public static let triangle  = DSGamepadButtons(rawValue: 1 << 3)
    public static let dpadLeft  = DSGamepadButtons(rawValue: 1 << 4)
    public static let dpadRight = DSGamepadButtons(rawValue: 1 << 5)
    public static let dpadUp    = DSGamepadButtons(rawValue: 1 << 6)
    public static let dpadDown  = DSGamepadButtons(rawValue: 1 << 7)
    public static let l1        = DSGamepadButtons(rawValue: 1 << 8)
    public static let r1        = DSGamepadButtons(rawValue: 1 << 9)
    public static let l3        = DSGamepadButtons(rawValue: 1 << 10)
    public static let r3        = DSGamepadButtons(rawValue: 1 << 11)
    public static let options   = DSGamepadButtons(rawValue: 1 << 12)
    public static let share     = DSGamepadButtons(rawValue: 1 << 13)
    public static let touchpad  = DSGamepadButtons(rawValue: 1 << 14)
    public static let psHome    = DSGamepadButtons(rawValue: 1 << 15)

    public static let allCount = 16
}

public struct DSTouchPoint: Equatable, Sendable {
    public var id: Int8       // -1 when inactive, 0..126 when active
    public var x: UInt16
    public var y: UInt16

    public init(id: Int8 = -1, x: UInt16 = 0, y: UInt16 = 0) {
        self.id = id
        self.x = x
        self.y = y
    }

    public var isActive: Bool { id >= 0 }
}

public struct DSGamepadState: Equatable, Sendable {
    public var buttons: DSGamepadButtons = []
    public var l2Analog: UInt8 = 0
    public var r2Analog: UInt8 = 0
    public var leftStickX: Int16 = 0
    public var leftStickY: Int16 = 0
    public var rightStickX: Int16 = 0
    public var rightStickY: Int16 = 0

    public var touch0 = DSTouchPoint()
    public var touch1 = DSTouchPoint()
    public var nextTouchID: UInt8 = 0

    public var gyroX: Float = 0
    public var gyroY: Float = 0
    public var gyroZ: Float = 0
    public var accelX: Float = 0
    public var accelY: Float = 0
    public var accelZ: Float = 1.0
    public var orientX: Float = 0
    public var orientY: Float = 0
    public var orientZ: Float = 0
    public var orientW: Float = 1.0

    public init() {}

    @discardableResult
    public mutating func beginTouch(x: UInt16, y: UInt16) -> Int8 {
        let assigned = Int8(nextTouchID & 0x7F)
        nextTouchID = (nextTouchID &+ 1) & 0x7F
        if !touch0.isActive {
            touch0 = DSTouchPoint(id: assigned, x: x, y: y)
            return assigned
        } else if !touch1.isActive {
            touch1 = DSTouchPoint(id: assigned, x: x, y: y)
            return assigned
        } else {
            touch0 = DSTouchPoint(id: assigned, x: x, y: y)
            return assigned
        }
    }

    public mutating func updateTouch(id: Int8, x: UInt16, y: UInt16) {
        guard id >= 0 else { return }
        if touch0.id == id {
            touch0.x = x
            touch0.y = y
        } else if touch1.id == id {
            touch1.x = x
            touch1.y = y
        }
    }

    public mutating func endTouch(id: Int8) {
        guard id >= 0 else { return }
        if touch0.id == id { touch0 = DSTouchPoint() }
        if touch1.id == id { touch1 = DSTouchPoint() }
    }

    public static func merged(_ a: DSGamepadState, _ b: DSGamepadState) -> DSGamepadState {
        var out = DSGamepadState()
        out.buttons = a.buttons.union(b.buttons)
        out.l2Analog = max(a.l2Analog, b.l2Analog)
        out.r2Analog = max(a.r2Analog, b.r2Analog)
        out.leftStickX = abs(Int32(a.leftStickX)) >= abs(Int32(b.leftStickX)) ? a.leftStickX : b.leftStickX
        out.leftStickY = abs(Int32(a.leftStickY)) >= abs(Int32(b.leftStickY)) ? a.leftStickY : b.leftStickY
        out.rightStickX = abs(Int32(a.rightStickX)) >= abs(Int32(b.rightStickX)) ? a.rightStickX : b.rightStickX
        out.rightStickY = abs(Int32(a.rightStickY)) >= abs(Int32(b.rightStickY)) ? a.rightStickY : b.rightStickY

        if a.touch0.isActive {
            out.touch0 = a.touch0
            out.touch1 = a.touch1.isActive ? a.touch1 : b.touch0
        } else {
            out.touch0 = b.touch0
            out.touch1 = b.touch1
        }

        // Motion comes from whichever side actually has sensor data (merging into an empty state
        // used to wipe the controller's gyroscope).
        let m = a.hasMotionData || !b.hasMotionData ? a : b
        out.gyroX = m.gyroX; out.gyroY = m.gyroY; out.gyroZ = m.gyroZ
        out.accelX = m.accelX; out.accelY = m.accelY; out.accelZ = m.accelZ
        out.orientX = m.orientX; out.orientY = m.orientY; out.orientZ = m.orientZ; out.orientW = m.orientW
        return out
    }

    public var hasMotionData: Bool {
        // Anything other than the resting defaults (gravity on Z, identity orientation).
        gyroX != 0 || gyroY != 0 || gyroZ != 0 || accelX != 0 || accelY != 0 || accelZ != 1
            || orientX != 0 || orientY != 0 || orientZ != 0 || orientW != 1
    }
}

public enum DSAdaptiveIntensity: UInt8, Sendable {
    case strong = 0
    case medium = 1
    case weak = 2
    case off = 3
}

// MARK: - Session Events & Errors

public enum DSSessionTerminationReason: Sendable, Equatable {
    case userStopped
    case consoleEnteredSleep
    case sessionRefused
    case remotePlayAlreadyInUse
    case remotePlayCrashedOnConsole
    case protocolVersionMismatch
    case controlChannelFailed
    case streamTransportDisconnected
    case pairingFailed
    case networkFailure

    public var isUnexpectedError: Bool {
        self != .userStopped && self != .consoleEnteredSleep
    }

    public var localizedSummary: String {
        switch self {
        case .userStopped: return DSL("Session arrêtée")
        case .consoleEnteredSleep: return DSL("La console s'est mise en mode repos")
        case .sessionRefused: return DSL("Connexion refusée par la console (vérifiez que le Remote Play est activé)")
        case .remotePlayAlreadyInUse: return DSL("Une session Remote Play est déjà active sur cette console")
        case .remotePlayCrashedOnConsole: return DSL("Le service Remote Play de la console doit redémarrer")
        case .protocolVersionMismatch: return DSL("Version du protocole incompatible avec le firmware de la console")
        case .controlChannelFailed: return DSL("Échec du canal de contrôle sécurisé (port TCP 9295)")
        case .streamTransportDisconnected: return DSL("Flux audio/vidéo interrompu par la console")
        case .pairingFailed: return DSL("Échec de l'association avec la console")
        case .networkFailure: return DSL("Hôte injoignable sur le réseau")
        }
    }
}

public enum DSSessionEvent: Sendable {
    case streamConnected
    case loginPasscodeRequested(previousIncorrect: Bool)
    case natTraversalProgress(completed: Bool)
    case autoPaired(DSPairedConsole)
    case consoleNicknameResolved(String)
    case remoteKeyboardOpened(initialText: String)
    case remoteKeyboardTextChanged(String)
    case remoteKeyboardClosed
    case rumbleChanged(left: UInt8, right: UInt8)
    case adaptiveTriggersUpdated(leftMode: UInt8, leftParams: [UInt8], rightMode: UInt8, rightParams: [UInt8])
    case lightbarUpdated(red: UInt8, green: UInt8, blue: UInt8)
    case playerSlotChanged(UInt8)
    case hapticIntensityChanged(DSAdaptiveIntensity)
    case triggerIntensityChanged(DSAdaptiveIntensity)
    case motionCalibrationResetRequested
    case videoContentProtected(Bool)
    case fecUnrecoverableFrame(frameIndex: UInt16, idrRequested: Bool)
    case terminated(reason: DSSessionTerminationReason, detail: String?)
}

public struct DSSessionConfiguration: Sendable {
    public var platform: DSConsolePlatform
    public var hostAddress: String
    public var registKey: Data
    public var morningKey: Data
    public var videoProfile: DSVideoEncodingProfile
    public var autoDowngradeProfile: Bool
    public var mediaMuteFlags: DSMediaMuteFlags
    public var enableKeyboard: Bool
    public var enableDualSenseFeatures: Bool
    public var requestIDROnFECFailure: Bool
    public var maxReportedPacketLoss: Double
    public var loginPasscode: String?
    /// Set to reach the console through PSN (Internet) instead of the local network.
    public var internetTarget: DSInternetTarget?

    public init(
        platform: DSConsolePlatform,
        hostAddress: String,
        registKey: Data,
        morningKey: Data,
        videoProfile: DSVideoEncodingProfile,
        autoDowngradeProfile: Bool = true,
        mediaMuteFlags: DSMediaMuteFlags = [],
        enableKeyboard: Bool = true,
        enableDualSenseFeatures: Bool = true,
        requestIDROnFECFailure: Bool = true,
        maxReportedPacketLoss: Double = 0.02,
        loginPasscode: String? = nil,
        internetTarget: DSInternetTarget? = nil
    ) {
        self.internetTarget = internetTarget
        self.platform = platform
        self.hostAddress = hostAddress
        self.registKey = registKey
        self.morningKey = morningKey
        self.videoProfile = videoProfile
        self.autoDowngradeProfile = autoDowngradeProfile
        self.mediaMuteFlags = mediaMuteFlags
        self.enableKeyboard = enableKeyboard
        self.enableDualSenseFeatures = enableDualSenseFeatures
        self.requestIDROnFECFailure = requestIDROnFECFailure
        self.maxReportedPacketLoss = maxReportedPacketLoss
        self.loginPasscode = loginPasscode
    }
}

public enum DualStreamError: LocalizedError, Sendable {
    case invalidInput(String)
    case invalidState(String)
    case networkFailure(String)
    case timeout(String)
    case cryptoFailure(String)
    case protocolError(String)
    case authenticationFailed(String)
    case handshakeFailed(String)
    case pairingFailed(String)
    case pairingRejected(code: UInt32, description: String)
    case disconnected(String)
    case canceled

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return DSL(msg)
        case .invalidState(let msg): return DSL(msg)
        case .networkFailure(let msg): return DSL(msg)
        case .timeout(let msg): return DSL(msg)
        case .cryptoFailure(let msg): return DSL(msg)
        case .protocolError(let msg): return DSL(msg)
        case .authenticationFailed(let msg): return DSL(msg)
        case .handshakeFailed(let msg): return DSL(msg)
        case .pairingFailed(let msg): return DSL(msg)
        case .pairingRejected(_, let desc): return DSL(desc)
        case .disconnected(let msg): return DSL(msg)
        case .canceled: return DSL("Opération annulée.")
        }
    }
}

// MARK: - Data Hex Utilities

extension Data {
    public init?(hexEncoded hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let b = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self = bytes
    }

    public var hexLower: String {
        map { String(format: "%02x", $0) }.joined()
    }

    public var hexString: String { hexLower }
}

// MARK: - Wrapping 16-bit & 32-bit Sequence Arithmetic (RFC 1982)

public enum DSSeq16 {
    @inline(__always) public static func greaterThan(_ a: UInt16, _ b: UInt16) -> Bool { a != b && (a &- b) < 0x8000 }
    @inline(__always) public static func lessThan(_ a: UInt16, _ b: UInt16) -> Bool { a != b && (b &- a) < 0x8000 }
    @inline(__always) public static func lessOrEqual(_ a: UInt16, _ b: UInt16) -> Bool { a == b || lessThan(a, b) }
    @inline(__always) public static func greaterOrEqual(_ a: UInt16, _ b: UInt16) -> Bool { a == b || greaterThan(a, b) }
}

public enum DSSeq32 {
    @inline(__always) public static func greaterThan(_ a: UInt32, _ b: UInt32) -> Bool { a != b && (a &- b) < 0x8000_0000 }
    @inline(__always) public static func lessThan(_ a: UInt32, _ b: UInt32) -> Bool { a != b && (b &- a) < 0x8000_0000 }
    @inline(__always) public static func lessOrEqual(_ a: UInt32, _ b: UInt32) -> Bool { a == b || lessThan(a, b) }
    @inline(__always) public static func greaterOrEqual(_ a: UInt32, _ b: UInt32) -> Bool { a == b || greaterThan(a, b) }
}

@inline(__always)
public func dsSeq16GreaterThan(_ a: UInt16, _ b: UInt16) -> Bool {
    a != b && (a &- b) < 0x8000
}

@inline(__always)
public func dsSeq16LessThan(_ a: UInt16, _ b: UInt16) -> Bool {
    a != b && (b &- a) < 0x8000
}

@inline(__always)
public func dsSeq32GreaterThan(_ a: UInt32, _ b: UInt32) -> Bool {
    a != b && (a &- b) < 0x8000_0000
}

@inline(__always)
public func dsSeq32LessThan(_ a: UInt32, _ b: UInt32) -> Bool {
    a != b && (b &- a) < 0x8000_0000
}

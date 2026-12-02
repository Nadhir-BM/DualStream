import Foundation
import CChiaki

public enum ChiakiConsoleTarget: Int, Codable, CaseIterable, Sendable {
    case ps4Unknown = 0
    case ps4_8 = 800
    case ps4_9 = 900
    case ps4_10 = 1000
    case ps5Unknown = 1000000
    case ps5_1 = 1000100

    public init(cTarget: ChiakiTarget) {
        self = ChiakiConsoleTarget(rawValue: Int(cTarget.rawValue)) ?? .ps5_1
    }

    public var cTarget: ChiakiTarget {
        ChiakiTarget(rawValue: UInt32(rawValue))
    }

    public var isPS5: Bool {
        rawValue >= ChiakiConsoleTarget.ps5Unknown.rawValue
    }

    public var displayName: String {
        switch self {
        case .ps4Unknown: return "PS4"
        case .ps4_8: return "PS4 (< 7.0)"
        case .ps4_9: return "PS4 (7.0 – 7.99)"
        case .ps4_10: return "PS4 (>= 8.0)"
        case .ps5Unknown, .ps5_1: return "PS5"
        }
    }
}

public enum ChiakiVideoCodec: Int, Codable, CaseIterable, Identifiable, Sendable {
    case h264 = 0
    case h265 = 1
    case h265HDR = 2

    public var id: Int { rawValue }

    public var cCodec: ChiakiCodec {
        ChiakiCodec(rawValue: UInt32(rawValue))
    }

    public var displayName: String {
        switch self {
        case .h264: return "H.264 (AVC)"
        case .h265: return "H.265 (HEVC)"
        case .h265HDR: return "H.265 HDR (10-bit)"
        }
    }
}

public enum ChiakiResolutionPreset: Int, Codable, CaseIterable, Identifiable, Sendable {
    case p360 = 1
    case p540 = 2
    case p720 = 3
    case p1080 = 4

    public var id: Int { rawValue }

    public var cPreset: ChiakiVideoResolutionPreset {
        ChiakiVideoResolutionPreset(rawValue: UInt32(rawValue))
    }

    public var displayName: String {
        switch self {
        case .p360: return "360p (640×360)"
        case .p540: return "540p (960×540)"
        case .p720: return "720p (1280×720)"
        case .p1080: return "1080p (1920×1080)"
        }
    }

    public var dimensions: (width: Int, height: Int) {
        switch self {
        case .p360: return (640, 360)
        case .p540: return (960, 540)
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        }
    }
}

public enum ChiakiFPSPreset: Int, Codable, CaseIterable, Identifiable, Sendable {
    case fps30 = 30
    case fps60 = 60

    public var id: Int { rawValue }

    public var cPreset: ChiakiVideoFPSPreset {
        ChiakiVideoFPSPreset(rawValue: UInt32(rawValue))
    }

    public var displayName: String { "\(rawValue) FPS" }
}

public struct ChiakiVideoProfileConfig: Codable, Equatable, Sendable {
    public var resolution: ChiakiResolutionPreset
    public var fps: ChiakiFPSPreset
    public var bitrateKbps: Int
    public var codec: ChiakiVideoCodec

    public init(
        resolution: ChiakiResolutionPreset = .p1080,
        fps: ChiakiFPSPreset = .fps60,
        bitrateKbps: Int = 30000,
        codec: ChiakiVideoCodec = .h265
    ) {
        self.resolution = resolution
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.codec = codec
    }

    public func toCProfile(isPS5: Bool) -> ChiakiConnectVideoProfile {
        var profile = ChiakiConnectVideoProfile()
        chiaki_connect_video_profile_preset(&profile, resolution.cPreset, fps.cPreset)
        if bitrateKbps > 0 {
            profile.bitrate = UInt32(bitrateKbps)
        }
        profile.codec = isPS5 ? codec.cCodec : CHIAKI_CODEC_H264
        return profile
    }
}

public struct ChiakiAudioVideoDisableOption: OptionSet, Codable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let audio = ChiakiAudioVideoDisableOption(rawValue: CHIAKI_AUDIO_DISABLED.rawValue)
    public static let video = ChiakiAudioVideoDisableOption(rawValue: CHIAKI_VIDEO_DISABLED.rawValue)
}

public enum ChiakiHostState: Int, Codable, Sendable {
    case unknown = 0
    case ready = 1
    case standby = 2

    public init(cState: ChiakiDiscoveryHostState) {
        self = ChiakiHostState(rawValue: Int(cState.rawValue)) ?? .unknown
    }

    public var displayName: String {
        switch self {
        case .unknown: return "Inconnu"
        case .ready: return "Prête"
        case .standby: return "Veille"
        }
    }
}

public struct ChiakiDiscoveredHost: Identifiable, Hashable, Sendable {
    public var id: String { "\(hostID.isEmpty ? hostAddr : hostID)_\(hostAddr)" }
    public var state: ChiakiHostState
    public var hostRequestPort: UInt16
    public var hostAddr: String
    public var systemVersion: String
    public var deviceDiscoveryProtocolVersion: String
    public var hostName: String
    public var hostType: String
    public var hostID: String
    public var runningAppTitleID: String
    public var runningAppName: String
    public var isPS5: Bool
    public var target: ChiakiConsoleTarget

    public init(cHost: UnsafeMutablePointer<ChiakiDiscoveryHost>) {
        let h = cHost.pointee
        self.state = ChiakiHostState(cState: h.state)
        self.hostRequestPort = h.host_request_port
        self.hostAddr = h.host_addr.map { String(cString: $0) } ?? ""
        self.systemVersion = h.system_version.map { String(cString: $0) } ?? ""
        self.deviceDiscoveryProtocolVersion = h.device_discovery_protocol_version.map { String(cString: $0) } ?? ""
        self.hostName = h.host_name.map { String(cString: $0) } ?? ""
        self.hostType = h.host_type.map { String(cString: $0) } ?? ""
        self.hostID = h.host_id.map { String(cString: $0) } ?? ""
        self.runningAppTitleID = h.running_app_titleid.map { String(cString: $0) } ?? ""
        self.runningAppName = h.running_app_name.map { String(cString: $0) } ?? ""
        self.isPS5 = chiaki_discovery_host_is_ps5(cHost)
        self.target = ChiakiConsoleTarget(cTarget: chiaki_discovery_host_system_version_target(cHost))
    }

    public var macData: Data? {
        let cleaned = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count == 12 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 6)
        let written = cleaned.withCString { ptr in
            chiaki_swift_parse_hex(&bytes, 6, ptr)
        }
        return written == 6 ? Data(bytes) : nil
    }
}

public struct ChiakiRegisteredConsole: Codable, Identifiable, Hashable, Sendable {
    public var id: String { serverMACString }
    public var target: ChiakiConsoleTarget
    public var apSSID: String
    public var apBSSID: String
    public var apKey: String
    public var apName: String
    public var serverMAC: Data
    public var serverNickname: String
    public var rpRegistKey: Data
    public var rpKeyType: UInt32
    public var rpKey: Data
    public var consolePin: String

    public var serverMACString: String {
        serverMAC.map { String(format: "%02x", $0) }.joined()
    }

    public init(
        target: ChiakiConsoleTarget,
        apSSID: String = "",
        apBSSID: String = "",
        apKey: String = "",
        apName: String = "",
        serverMAC: Data,
        serverNickname: String,
        rpRegistKey: Data,
        rpKeyType: UInt32 = 0,
        rpKey: Data,
        consolePin: String = ""
    ) {
        self.target = target
        self.apSSID = apSSID
        self.apBSSID = apBSSID
        self.apKey = apKey
        self.apName = apName
        self.serverMAC = serverMAC
        self.serverNickname = serverNickname
        self.rpRegistKey = rpRegistKey
        self.rpKeyType = rpKeyType
        self.rpKey = rpKey
        self.consolePin = consolePin
    }

    public init(cHost: ChiakiRegisteredHost) {
        var host = cHost
        self.target = ChiakiConsoleTarget(cTarget: host.target)
        self.apSSID = withUnsafePointer(to: &host.ap_ssid) {
            $0.withMemoryRebound(to: CChar.self, capacity: 0x30) { String(cString: $0) }
        }
        self.apBSSID = withUnsafePointer(to: &host.ap_bssid) {
            $0.withMemoryRebound(to: CChar.self, capacity: 0x20) { String(cString: $0) }
        }
        self.apKey = withUnsafePointer(to: &host.ap_key) {
            $0.withMemoryRebound(to: CChar.self, capacity: 0x50) { String(cString: $0) }
        }
        self.apName = withUnsafePointer(to: &host.ap_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 0x20) { String(cString: $0) }
        }
        self.serverMAC = withUnsafeBytes(of: &host.server_mac) { Data($0) }
        self.serverNickname = withUnsafePointer(to: &host.server_nickname) {
            $0.withMemoryRebound(to: CChar.self, capacity: 0x20) { String(cString: $0) }
        }
        self.rpRegistKey = withUnsafeBytes(of: &host.rp_regist_key) { Data($0) }
        self.rpKeyType = host.rp_key_type
        self.rpKey = withUnsafeBytes(of: &host.rp_key) { Data($0) }
        self.consolePin = host.console_pin > 0 ? String(format: "%04u", host.console_pin) : ""
    }
}

public struct ChiakiControllerButtons: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let cross = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_CROSS.rawValue)
    public static let circle = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_MOON.rawValue)
    public static let square = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_BOX.rawValue)
    public static let triangle = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_PYRAMID.rawValue)
    public static let dpadLeft = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_DPAD_LEFT.rawValue)
    public static let dpadRight = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_DPAD_RIGHT.rawValue)
    public static let dpadUp = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_DPAD_UP.rawValue)
    public static let dpadDown = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_DPAD_DOWN.rawValue)
    public static let l1 = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_L1.rawValue)
    public static let r1 = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_R1.rawValue)
    public static let l3 = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_L3.rawValue)
    public static let r3 = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_R3.rawValue)
    public static let options = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_OPTIONS.rawValue)
    public static let share = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_SHARE.rawValue)
    public static let touchpad = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_TOUCHPAD.rawValue)
    public static let ps = ChiakiControllerButtons(rawValue: CHIAKI_CONTROLLER_BUTTON_PS.rawValue)
}

public enum ChiakiQuitReasonSwift: Int, Sendable {
    case none = 0
    case stopped
    case sessionRequestUnknown
    case sessionRequestConnectionRefused
    case sessionRequestRPInUse
    case sessionRequestRPCrash
    case sessionRequestRPVersionMismatch
    case ctrlUnknown
    case ctrlConnectFailed
    case ctrlConnectionRefused
    case streamConnectionUnknown
    case streamConnectionRemoteDisconnected
    case streamConnectionRemoteShutdown
    case psnRegistFailed

    public init(cReason: ChiakiQuitReason) {
        self = ChiakiQuitReasonSwift(rawValue: Int(cReason.rawValue)) ?? .none
    }

    public var isError: Bool {
        self != .stopped && self != .streamConnectionRemoteShutdown
    }

    public var localizedDescription: String {
        if let str = chiaki_quit_reason_string(ChiakiQuitReason(rawValue: UInt32(rawValue))) {
            return String(cString: str)
        }
        return "Erreur inconnue"
    }
}

public enum ChiakiEffectIntensity: Int, Sendable {
    case off = 0
    case strong = 1
    case medium = 2
    case weak = 3

    public init(cIntensity: ChiakiDualSenseEffectIntensity) {
        self = ChiakiEffectIntensity(rawValue: Int(cIntensity.rawValue)) ?? .off
    }
}

public enum ChiakiSessionEvent: Sendable {
    case connected
    case loginPinRequest(pinIncorrect: Bool)
    case holepunch(finished: Bool)
    case regist(ChiakiRegisteredConsole)
    case nicknameReceived(String)
    case keyboardOpen(String)
    case keyboardTextChange(String)
    case keyboardRemoteClose
    case rumble(left: UInt8, right: UInt8)
    case quit(reason: ChiakiQuitReasonSwift, detail: String?)
    case triggerEffects(typeLeft: UInt8, left: [UInt8], typeRight: UInt8, right: [UInt8])
    case motionReset
    case ledColor(r: UInt8, g: UInt8, b: UInt8)
    case playerIndex(UInt8)
    case hapticIntensity(ChiakiEffectIntensity)
    case triggerIntensity(ChiakiEffectIntensity)
    case videoFecFailure(frameIndex: Int32, idrSent: Bool)
}

public enum ChiakiCoreError: Error, LocalizedError, Sendable {
    case libraryError(code: Int32, message: String)
    case invalidInput(String)

    public init(cError: ChiakiErrorCode, context: String? = nil) {
        let msg = chiaki_error_string(cError).map { String(cString: $0) } ?? "Erreur libchiaki (\(cError.rawValue))"
        let full = context.map { "\($0): \(msg)" } ?? msg
        self = .libraryError(code: Int32(cError.rawValue), message: full)
    }

    public var errorDescription: String? {
        switch self {
        case .libraryError(_, let message): return message
        case .invalidInput(let message): return message
        }
    }
}

public enum ChiakiLibrary {
    private static let initOnce: ChiakiErrorCode = {
        chiaki_lib_init()
    }()

    @discardableResult
    public static func initialize() throws -> Bool {
        let err = initOnce
        if err != CHIAKI_ERR_SUCCESS {
            throw ChiakiCoreError(cError: err, context: "chiaki_lib_init")
        }
        return true
    }
}

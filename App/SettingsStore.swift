import Foundation
import SwiftUI
import ChiakiCore
import CChiaki

public enum DisconnectAction: String, Codable, CaseIterable, Identifiable {
    case ask
    case nothing
    case sleepConsole

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ask: return "Demander à chaque fois"
        case .nothing: return "Déconnecter uniquement"
        case .sleepConsole: return "Mettre la console en veille"
        }
    }
}

public enum MacSleepAction: String, Codable, CaseIterable, Identifiable {
    case nothing
    case sleepConsole

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nothing: return "Ne rien faire"
        case .sleepConsole: return "Mettre la console en veille"
        }
    }
}

public enum StreamAspectMode: String, Codable, CaseIterable, Identifiable {
    case fit
    case zoom
    case stretch

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fit: return "Adapter (Fit)"
        case .zoom: return "Remplir (Zoom)"
        case .stretch: return "Étirer (Stretch)"
        }
    }
}

public enum RumbleHapticsIntensitySetting: String, Codable, CaseIterable, Identifiable {
    case off, veryWeak, weak, normal, strong, veryStrong
    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Désactivé"
        case .veryWeak: return "Très faible"
        case .weak: return "Faible"
        case .normal: return "Normal"
        case .strong: return "Fort"
        case .veryStrong: return "Très fort"
        }
    }

    public var multiplier: Float {
        switch self {
        case .off: return 0
        case .veryWeak: return 0.2
        case .weak: return 0.5
        case .normal: return 1.0
        case .strong: return 1.5
        case .veryStrong: return 2.0
        }
    }
}

@MainActor
public final class SettingsStore: ObservableObject {
    public struct PersistedData: Codable {
        public var registeredConsoles: [ChiakiRegisteredConsole] = []
        public var manualHosts: [ManualHostConfig] = []
        public var hiddenHosts: [HiddenHostConfig] = []

        public var localPS5Profile = ChiakiVideoProfileConfig(resolution: .p1080, fps: .fps60, bitrateKbps: 30000, codec: .h265)
        public var localPS4Profile = ChiakiVideoProfileConfig(resolution: .p1080, fps: .fps60, bitrateKbps: 15000, codec: .h264)
        public var remotePS5Profile = ChiakiVideoProfileConfig(resolution: .p720, fps: .fps60, bitrateKbps: 10000, codec: .h265)
        public var remotePS4Profile = ChiakiVideoProfileConfig(resolution: .p720, fps: .fps30, bitrateKbps: 8000, codec: .h264)

        public var videoProfileAutoDowngrade: Bool = true
        public var enableIDROnFECFailure: Bool = true
        public var packetLossMax: Double = 0.05
        public var aspectMode: StreamAspectMode = .fit
        public var showStreamStats: Bool = true
        public var startFullscreen: Bool = false

        public var audioVolume: Double = 1.0
        public var audioBufferFrames: Int = 1920
        public var disableAudio: Bool = false
        public var disableVideo: Bool = false
        public var startMicUnmuted: Bool = false

        public var enableDualSense: Bool = true
        public var rumbleIntensity: RumbleHapticsIntensitySetting = .normal
        public var keyboardControllerEnabled: Bool = true
        public var mouseTouchEnabled: Bool = true
        public var dpadTouchEnabled: Bool = false

        public var disconnectAction: DisconnectAction = .ask
        public var macSleepAction: MacSleepAction = .nothing
        public var streamerMode: Bool = false
        public var verboseLogging: Bool = false

        public var psnTokens: PSNAuthTokens?
        public var portGuessingEnabled: Bool = false
        public var portGuessCount: Int = 75
        public var portGuessSocketCount: Int = 250

        // macOS KeyCode -> Chiaki button action identifier
        public var keyMappings: [String: UInt16] = SettingsStore.defaultKeyMappings()

        public init() {}
    }

    @Published public var data: PersistedData {
        didSet { save() }
    }

    private let storageKey = "com.chiaki.swift.settings.v1"

    public init() {
        if let raw = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(PersistedData.self, from: raw) {
            self.data = decoded
        } else {
            self.data = PersistedData()
        }
    }

    public func save() {
        if let encoded = try? JSONEncoder().encode(data) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }

    public func videoProfile(isPS5: Bool, isRemote: Bool) -> ChiakiVideoProfileConfig {
        switch (isPS5, isRemote) {
        case (true, false): return data.localPS5Profile
        case (false, false): return data.localPS4Profile
        case (true, true): return data.remotePS5Profile
        case (false, true): return data.remotePS4Profile
        }
    }

    public func upsertRegisteredConsole(_ console: ChiakiRegisteredConsole) {
        if let idx = data.registeredConsoles.firstIndex(where: { $0.serverMAC == console.serverMAC }) {
            data.registeredConsoles[idx] = console
        } else {
            data.registeredConsoles.append(console)
        }
    }

    public func removeRegisteredConsole(mac: Data) {
        data.registeredConsoles.removeAll { $0.serverMAC == mac }
    }

    public func registeredConsole(forMAC mac: Data?) -> ChiakiRegisteredConsole? {
        guard let mac else { return nil }
        return data.registeredConsoles.first { $0.serverMAC == mac }
    }

    public func registeredConsole(forNickname nickname: String) -> ChiakiRegisteredConsole? {
        data.registeredConsoles.first { $0.serverNickname == nickname }
    }

    public func addManualHost(_ address: String, registeredMAC: Data? = nil) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = data.manualHosts.firstIndex(where: { $0.host == trimmed }) {
            if let registeredMAC {
                data.manualHosts[idx].registeredMAC = registeredMAC
            }
        } else {
            data.manualHosts.append(ManualHostConfig(host: trimmed, registeredMAC: registeredMAC))
        }
    }

    public func removeManualHost(id: UUID) {
        data.manualHosts.removeAll { $0.id == id }
    }

    public func hideHost(mac: Data, nickname: String) {
        guard !data.hiddenHosts.contains(where: { $0.serverMAC == mac }) else { return }
        data.hiddenHosts.append(HiddenHostConfig(serverMAC: mac, serverNickname: nickname))
    }

    public func unhideHost(mac: Data) {
        data.hiddenHosts.removeAll { $0.serverMAC == mac }
    }

    public func isHidden(mac: Data?) -> Bool {
        guard let mac else { return false }
        return data.hiddenHosts.contains { $0.serverMAC == mac }
    }

    public func exportSettings(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(data)
        try bytes.write(to: url, options: .atomic)
    }

    public func importSettings(from url: URL) throws {
        let bytes = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(PersistedData.self, from: bytes)
        data = decoded
    }

    public var logLevelMask: UInt32 {
        let all = ChiakiLogger.allLevelsMask
        return data.verboseLogging ? all : (all & ~CHIAKI_LOG_VERBOSE.rawValue)
    }

    // Standard macOS virtual key codes (Carbon/HIToolbox keycodes)
    nonisolated public static func defaultKeyMappings() -> [String: UInt16] {
        [
            "cross": 36,        // Return
            "circle": 51,       // Backspace / Delete
            "square": 12,       // Q
            "triangle": 14,     // E
            "dpadUp": 126,      // Up Arrow
            "dpadDown": 125,    // Down Arrow
            "dpadLeft": 123,    // Left Arrow
            "dpadRight": 124,   // Right Arrow
            "l1": 38,           // J (or Tab/1)
            "r1": 40,           // K
            "l2": 32,           // U
            "r2": 34,           // I
            "l3": 6,            // Z
            "r3": 7,            // X
            "options": 31,      // O
            "share": 35,        // P
            "touchpad": 20,     // 3
            "ps": 53,           // Escape (or handled via Home button)
            "leftStickUp": 13,  // W
            "leftStickDown": 1, // S
            "leftStickLeft": 0, // A
            "leftStickRight": 2,// D
            "rightStickUp": 126,// Also map or I/J/K/L -> let's use 4/37/38/40 or 86/84/83/85
            "rightStickDown": 37, // L
            "rightStickLeft": 4,  // H
            "rightStickRight": 45 // N
        ]
    }
}

import Foundation
import SwiftUI
import DualStreamKit

public enum VideoDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit = "fit"
    case fill = "fill"
    case stretch = "stretch"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fit: return "Ajuster (16:9)"
        case .fill: return "Remplir (Zoom)"
        case .stretch: return "Étirer"
        }
    }
}

public enum MacPerformancePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleSiliconUltraLowLatency = "apple_silicon_ultra_low_latency"
    case maximumQuality = "maximum_quality"
    case hdrCinema = "hdr_cinema"
    case unstableWiFi = "unstable_wifi"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appleSiliconUltraLowLatency: return "Apple Silicon • Zéro Perte (Recommandé)"
        case .maximumQuality: return "Qualité Maximale Ethernet (30 Mbps)"
        case .hdrCinema: return "Cinéma HDR10 BT.2020 (Écran XDR)"
        case .unstableWiFi: return "Wi-Fi Chargé (H.264 Ultra-Stable)"
        }
    }

    public var summary: String {
        switch self {
        case .appleSiliconUltraLowLatency:
            return "HEVC 1080p 60 FPS à 22 Mbps, FEC immédiat NEON et tampon noyau 6 Mo."
        case .maximumQuality:
            return "HEVC 1080p 60 FPS à 30 Mbps pour une netteté maximale sur Ethernet ou Wi-Fi 6E."
        case .hdrCinema:
            return "HEVC 10 bits HDR10 BT.2020 PQ à 28 Mbps pour MacBook Pro Liquid Retina XDR."
        case .unstableWiFi:
            return "H.264 1080p 60 FPS à 14 Mbps avec récupération instantanée sur réseau encombré."
        }
    }
}

@MainActor
public final class SettingsStore: ObservableObject {
    public struct StoredPreferences: Codable {
        public var pairedConsoles: [DSPairedConsole] = []
        public var manualEntries: [ManualConsoleEntry] = []

        public var localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 22_000, codec: .hevc)
        public var localPS4Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 15_000, codec: .avc)

        public var audioBufferFrames: Int = 960
        public var audioVolume: Float = 1.0
        public var isAudioMuted: Bool = false
        public var enableMicrophone: Bool = false
        public var isMicMuted: Bool = true
        public var enableDualSenseFeatures: Bool = true
        public var rumbleIntensity: Float = 1.0

        public var displayMode: VideoDisplayMode = .fit
        public var startInFullscreen: Bool = false
        public var showHUDStats: Bool = true
        public var enableRemoteKeyboard: Bool = true
        public var preventMacSleepDuringStream: Bool = true
        public var autoDowngradeBitrate: Bool = false
        public var requestIDROnFECFailure: Bool = true
        public var verboseLogging: Bool = false

        public var psnCredentials: DSPSNCredentials? = nil
        public var manualPSNAccountIDBase64: String = ""

        public var keyMap: [UInt16: String] = SettingsStore.defaultKeyMap
    }

    nonisolated public static let defaultKeyMap: [UInt16: String] = [
        36: "cross",      // Return
        51: "circle",     // Delete
        1: "square",      // S
        17: "triangle",   // T
        126: "dpad_up",
        125: "dpad_down",
        123: "dpad_left",
        124: "dpad_right",
        12: "l1",         // Q
        14: "r1",         // E
        4: "l2",          // H
        5: "r2",          // G
        6: "l3",          // Z
        7: "r3",          // X
        31: "options",    // O
        48: "share",      // Tab
        53: "ps",         // Esc
        49: "touchpad",   // Space
        13: "left_stick_up",    // W
        0: "left_stick_left",   // A
        2: "left_stick_right",  // D
        38: "left_stick_down",  // J
        34: "right_stick_up",   // I
        37: "right_stick_left", // L
        40: "right_stick_down", // K
        35: "right_stick_right" // P
    ]

    @Published public var preferences: StoredPreferences {
        didSet { persist() }
    }

    private let storageKey = "com.nadhir.dualstream.preferences.v2"

    public init() {
        if let raw = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: raw) {
            self.preferences = decoded
        } else {
            self.preferences = StoredPreferences()
        }
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }

    public var activeAccountIDBase64: String {
        if let creds = preferences.psnCredentials, !creds.accountIDBase64.isEmpty {
            return creds.accountIDBase64
        }
        return preferences.manualPSNAccountIDBase64
    }

    public var activeAccountIDBytes: Data? {
        guard let decoded = Data(base64Encoded: activeAccountIDBase64), decoded.count == 8 else {
            return nil
        }
        return decoded
    }

    public func videoProfile(isPS5: Bool) -> DSVideoEncodingProfile {
        isPS5 ? preferences.localPS5Profile : preferences.localPS4Profile
    }

    public func upsertPairedConsole(_ console: DSPairedConsole) {
        if let idx = preferences.pairedConsoles.firstIndex(where: { $0.serverMAC == console.serverMAC }) {
            preferences.pairedConsoles[idx] = console
        } else {
            preferences.pairedConsoles.append(console)
        }
    }

    public func removePairedConsole(mac: Data) {
        preferences.pairedConsoles.removeAll { $0.serverMAC == mac }
    }

    public func pairedConsole(forMAC mac: Data?) -> DSPairedConsole? {
        guard let mac else { return nil }
        return preferences.pairedConsoles.first { $0.serverMAC == mac }
    }

    public func pairedConsole(forNickname name: String) -> DSPairedConsole? {
        preferences.pairedConsoles.first { $0.serverNickname.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func addManualEndpoint(address: String, name: String?, mac: Data? = nil) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = preferences.manualEntries.firstIndex(where: { $0.hostAddress == trimmed }) {
            preferences.manualEntries[idx].displayName = name
            if let mac { preferences.manualEntries[idx].registeredMAC = mac }
        } else {
            preferences.manualEntries.append(
                ManualConsoleEntry(hostAddress: trimmed, registeredMAC: mac, displayName: name)
            )
        }
    }

    public func removeManualEndpoint(id: UUID) {
        preferences.manualEntries.removeAll { $0.id == id }
    }

    public func applyPerformancePreset(_ preset: MacPerformancePreset) {
        switch preset {
        case .appleSiliconUltraLowLatency:
            preferences.localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 22_000, codec: .hevc)
            preferences.localPS4Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 15_000, codec: .avc)
            preferences.audioBufferFrames = 960
            preferences.requestIDROnFECFailure = true
            preferences.autoDowngradeBitrate = false
            preferences.preventMacSleepDuringStream = true
        case .maximumQuality:
            preferences.localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 30_000, codec: .hevc)
            preferences.localPS4Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 20_000, codec: .avc)
            preferences.audioBufferFrames = 960
            preferences.requestIDROnFECFailure = true
            preferences.autoDowngradeBitrate = false
            preferences.preventMacSleepDuringStream = true
        case .hdrCinema:
            preferences.localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 28_000, codec: .hevcHDR10)
            preferences.localPS4Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 20_000, codec: .avc)
            preferences.audioBufferFrames = 960
            preferences.requestIDROnFECFailure = true
            preferences.autoDowngradeBitrate = false
            preferences.preventMacSleepDuringStream = true
        case .unstableWiFi:
            preferences.localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 14_000, codec: .avc)
            preferences.localPS4Profile = DSVideoEncodingProfile(resolution: .p720, frameRate: .fps60, bitrateKbps: 10_000, codec: .avc)
            preferences.audioBufferFrames = 1440
            preferences.requestIDROnFECFailure = true
            preferences.autoDowngradeBitrate = true
            preferences.preventMacSleepDuringStream = true
        }
    }

    public var effectiveLogMask: UInt32 {
        preferences.verboseLogging ? DSTelemetryLogger.verboseMask : DSTelemetryLogger.standardMask
    }
}

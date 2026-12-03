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

/// Dedicated update-proof vault for paired consoles, manual endpoints, and PSN credentials.
/// Stored separately in `~/Library/Application Support/DualStream/consoles.json` with automatic `.bak` backup.
private struct ConsolesVault: Codable {
    var schemaVersion: Int = 1
    var pairedConsoles: [DSPairedConsole] = []
    var manualEntries: [ManualConsoleEntry] = []
    var psnCredentials: DSPSNCredentials? = nil
    var manualPSNAccountIDBase64: String = ""

    init(
        pairedConsoles: [DSPairedConsole] = [],
        manualEntries: [ManualConsoleEntry] = [],
        psnCredentials: DSPSNCredentials? = nil,
        manualPSNAccountIDBase64: String = ""
    ) {
        self.pairedConsoles = pairedConsoles
        self.manualEntries = manualEntries
        self.psnCredentials = psnCredentials
        self.manualPSNAccountIDBase64 = manualPSNAccountIDBase64
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.pairedConsoles = (try? c.decodeIfPresent([DSPairedConsole].self, forKey: .pairedConsoles)) ?? []
        self.manualEntries = (try? c.decodeIfPresent([ManualConsoleEntry].self, forKey: .manualEntries)) ?? []
        self.psnCredentials = try? c.decodeIfPresent(DSPSNCredentials.self, forKey: .psnCredentials)
        self.manualPSNAccountIDBase64 = (try? c.decodeIfPresent(String.self, forKey: .manualPSNAccountIDBase64)) ?? ""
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

        public init() {}

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.pairedConsoles = (try? c.decodeIfPresent([DSPairedConsole].self, forKey: .pairedConsoles)) ?? []
            self.manualEntries = (try? c.decodeIfPresent([ManualConsoleEntry].self, forKey: .manualEntries)) ?? []
            self.localPS5Profile = (try? c.decodeIfPresent(DSVideoEncodingProfile.self, forKey: .localPS5Profile))
                ?? DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 22_000, codec: .hevc)
            self.localPS4Profile = (try? c.decodeIfPresent(DSVideoEncodingProfile.self, forKey: .localPS4Profile))
                ?? DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 15_000, codec: .avc)
            self.audioBufferFrames = (try? c.decodeIfPresent(Int.self, forKey: .audioBufferFrames)) ?? 960
            self.audioVolume = (try? c.decodeIfPresent(Float.self, forKey: .audioVolume)) ?? 1.0
            self.isAudioMuted = (try? c.decodeIfPresent(Bool.self, forKey: .isAudioMuted)) ?? false
            self.enableMicrophone = (try? c.decodeIfPresent(Bool.self, forKey: .enableMicrophone)) ?? false
            self.isMicMuted = (try? c.decodeIfPresent(Bool.self, forKey: .isMicMuted)) ?? true
            self.enableDualSenseFeatures = (try? c.decodeIfPresent(Bool.self, forKey: .enableDualSenseFeatures)) ?? true
            self.rumbleIntensity = (try? c.decodeIfPresent(Float.self, forKey: .rumbleIntensity)) ?? 1.0
            self.displayMode = (try? c.decodeIfPresent(VideoDisplayMode.self, forKey: .displayMode)) ?? .fit
            self.startInFullscreen = (try? c.decodeIfPresent(Bool.self, forKey: .startInFullscreen)) ?? false
            self.showHUDStats = (try? c.decodeIfPresent(Bool.self, forKey: .showHUDStats)) ?? true
            self.enableRemoteKeyboard = (try? c.decodeIfPresent(Bool.self, forKey: .enableRemoteKeyboard)) ?? true
            self.preventMacSleepDuringStream = (try? c.decodeIfPresent(Bool.self, forKey: .preventMacSleepDuringStream)) ?? true
            self.autoDowngradeBitrate = (try? c.decodeIfPresent(Bool.self, forKey: .autoDowngradeBitrate)) ?? false
            self.requestIDROnFECFailure = (try? c.decodeIfPresent(Bool.self, forKey: .requestIDROnFECFailure)) ?? true
            self.verboseLogging = (try? c.decodeIfPresent(Bool.self, forKey: .verboseLogging)) ?? false
            self.psnCredentials = try? c.decodeIfPresent(DSPSNCredentials.self, forKey: .psnCredentials)
            self.manualPSNAccountIDBase64 = (try? c.decodeIfPresent(String.self, forKey: .manualPSNAccountIDBase64)) ?? ""
            self.keyMap = (try? c.decodeIfPresent([UInt16: String].self, forKey: .keyMap)) ?? SettingsStore.defaultKeyMap
        }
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
    private let supportDirectoryURL: URL
    private let consolesVaultURL: URL
    private let consolesBackupURL: URL
    private let preferencesFileURL: URL

    public init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("DualStream", isDirectory: true)
        self.supportDirectoryURL = dir
        self.consolesVaultURL = dir.appendingPathComponent("consoles.json")
        self.consolesBackupURL = dir.appendingPathComponent("consoles.bak.json")
        self.preferencesFileURL = dir.appendingPathComponent("preferences.json")

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Load general preferences (Application Support first, UserDefaults fallback)
        var loaded: StoredPreferences
        if let fileData = try? Data(contentsOf: preferencesFileURL),
           let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: fileData) {
            loaded = decoded
        } else if let raw = UserDefaults.standard.data(forKey: storageKey),
                  let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: raw) {
            loaded = decoded
        } else {
            loaded = StoredPreferences()
        }

        // 2. Overlay dedicated update-proof ConsolesVault (primary or backup) so consoles survive all updates
        let vault: ConsolesVault? = Self.loadVault(from: consolesVaultURL)
            ?? Self.loadVault(from: consolesBackupURL)

        if let vault {
            // Merge paired consoles by MAC without ever dropping entries
            var mergedPaired = vault.pairedConsoles
            for existing in loaded.pairedConsoles where !mergedPaired.contains(where: { $0.serverMAC == existing.serverMAC }) {
                mergedPaired.append(existing)
            }
            loaded.pairedConsoles = mergedPaired

            var mergedManual = vault.manualEntries
            for existing in loaded.manualEntries where !mergedManual.contains(where: { $0.hostAddress == existing.hostAddress }) {
                mergedManual.append(existing)
            }
            loaded.manualEntries = mergedManual

            if let creds = vault.psnCredentials {
                loaded.psnCredentials = creds
            }
            if !vault.manualPSNAccountIDBase64.isEmpty && loaded.manualPSNAccountIDBase64.isEmpty {
                loaded.manualPSNAccountIDBase64 = vault.manualPSNAccountIDBase64
            }
        }

        self.preferences = loaded
        persist()
    }

    private static func loadVault(from url: URL) -> ConsolesVault? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ConsolesVault.self, from: data)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        // 1. Save preferences to Application Support + UserDefaults mirror
        if let encodedPrefs = try? encoder.encode(preferences) {
            try? encodedPrefs.write(to: preferencesFileURL, options: .atomic)
            UserDefaults.standard.set(encodedPrefs, forKey: storageKey)
        }

        // 2. Save dedicated ConsolesVault with automatic backup rotation
        let vault = ConsolesVault(
            pairedConsoles: preferences.pairedConsoles,
            manualEntries: preferences.manualEntries,
            psnCredentials: preferences.psnCredentials,
            manualPSNAccountIDBase64: preferences.manualPSNAccountIDBase64
        )
        if let encodedVault = try? encoder.encode(vault) {
            if let previous = try? Data(contentsOf: consolesVaultURL), !previous.isEmpty {
                try? previous.write(to: consolesBackupURL, options: .atomic)
            }
            try? encodedVault.write(to: consolesVaultURL, options: .atomic)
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

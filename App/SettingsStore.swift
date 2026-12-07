import Foundation
import SwiftUI
import DualStreamKit

public enum AppIconStyle: Int, Codable, CaseIterable, Identifiable, Sendable {
    case cyberCobalt = 1
    case stealthObsidian = 2
    case visionGlass = 3
    case titaniumPro = 4
    case hyperWave = 5
    case studioCeramic = 6

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .cyberCobalt: return "PS Portal Cyber Cobalt"
        case .stealthObsidian: return "PS Portal Stealth Obsidian"
        case .visionGlass: return "PS Portal Vision Glass"
        case .titaniumPro: return "PS Portal Titanium Pro"
        case .hyperWave: return "PS Portal HyperWave 120Hz"
        case .studioCeramic: return "PS Portal Studio Ceramic"
        }
    }

    public var subtitle: String {
        switch self {
        case .cyberCobalt: return L("Néo-Verre 3D, anneau orbital & OLED")
        case .stealthObsidian: return L("Titane carbone 3D & néon saphir")
        case .visionGlass: return L("Coques givrées & aurora Sequoia")
        case .titaniumPro: return L("Titane brossé & touches rétro")
        case .hyperWave: return L("Ondes laser & double prisme 120 Hz")
        case .studioCeramic: return L("Céramique argent & orbe saphir")
        }
    }

    public var resourceName: String {
        "AppIcon-\(rawValue)"
    }
}

public enum VideoDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit = "fit"
    case fill = "fill"
    case stretch = "stretch"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fit: return L("Ajuster (16:9)")
        case .fill: return L("Remplir (Zoom)")
        case .stretch: return L("Étirer")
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
        case .appleSiliconUltraLowLatency: return L("Équilibré")
        case .maximumQuality: return L("Qualité maximale (câble Ethernet)")
        case .hdrCinema: return L("HDR (écran compatible HDR)")
        case .unstableWiFi: return L("Wi-Fi faible / instable")
        }
    }

    public var summary: String {
        switch self {
        case .appleSiliconUltraLowLatency:
            return L("1080p 60 FPS, 22 Mbps. Bon compromis qualité / stabilité.")
        case .maximumQuality:
            return L("1080p 60 FPS, 30 Mbps. Image la plus nette, idéal en Ethernet ou Wi-Fi 6.")
        case .hdrCinema:
            return L("1080p 60 FPS HDR, 28 Mbps. Pour les écrans HDR (MacBook Pro XDR…).")
        case .unstableWiFi:
            return L("1080p 60 FPS, 12 Mbps. Le plus stable quand le Wi-Fi est loin ou chargé.")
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

        /// Automatic quality (default): picks resolution / bitrate from the network type at each connection.
        public var useAutomaticQuality: Bool = true
        /// MAC of the console the user played on last, shown first with a "Reprendre" button.
        public var lastConsoleMAC: Data? = nil
        /// Keep the stats bar visible instead of auto-hiding the HUD.
        public var keepHUDVisible: Bool = false

        /// FPS requested from the console (the stream itself).
        public var streamFrameRate: DSFrameRatePreset = .fps60
        /// Image enhancement applied on the Mac.
        public var upscaler: VideoUpscaler = .off
        public var frameGeneration: FrameGenerationMode = .off
        /// FPS shown on screen (0 = maximum of the screen). Above the stream FPS, frame generation fills the gap.
        public var targetDisplayFPS: Int = 0
        public var upscalerSharpness: Float = 0.8
        /// Jitter buffer favours perfectly regular frames (a little more latency) over minimum latency.
        public var strongFramePacing: Bool = true
        /// Show the PlayStation home screen as soon as the stream starts (like pressing PS).
        public var openHomeOnConnect: Bool = true

        /// Minimum input-to-image delay: 60 FPS, no frame generation, smallest jitter buffer.
        public var lowLatencyMode: Bool = true
        /// Cut AirDrop / AWDL automatically when a stream starts on Wi-Fi (its ~100 ms radio
        /// pauses twice a second are the main cause of stutter).
        public var autoSuppressAWDL: Bool = true
        /// Freebox OS app token (granted once on the Freebox screen) used to open the PS4 ports.
        public var freeboxAppToken: String? = nil
        /// Light bar colour forced on the controller (nil = the colour the game asks for).
        public var customLightBarColor: LightBarColor? = nil
        /// Selected PlayStation Portal 3D app icon (1...6).
        public var selectedAppIcon: Int = 1

        public var frameEnhancement: FrameEnhancementSettings {
            var settings = FrameEnhancementSettings(upscaler: upscaler, frameGeneration: frameGeneration, targetDisplayFPS: targetDisplayFPS, sharpness: upscalerSharpness, strongPacing: strongFramePacing)
            if lowLatencyMode {
                // Frame generation stays available (useful on 120 Hz screens); only the jitter
                // buffer is kept small.
                settings.strongPacing = false
                settings.lowLatency = true
            }
            return settings
        }

        public var psnCredentials: DSPSNCredentials? = nil
        public var manualPSNAccountIDBase64: String = ""

        public var keyMap: [UInt16: String] = SettingsStore.defaultKeyMap
        /// Controller remapping: physical button action → PlayStation action. Missing entries keep their own action.
        public var controllerMap: [String: String] = [:]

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
            self.useAutomaticQuality = (try? c.decodeIfPresent(Bool.self, forKey: .useAutomaticQuality)) ?? true
            self.lastConsoleMAC = try? c.decodeIfPresent(Data.self, forKey: .lastConsoleMAC)
            self.keepHUDVisible = (try? c.decodeIfPresent(Bool.self, forKey: .keepHUDVisible)) ?? false
            self.streamFrameRate = (try? c.decodeIfPresent(DSFrameRatePreset.self, forKey: .streamFrameRate)) ?? .fps60
            self.upscaler = (try? c.decodeIfPresent(VideoUpscaler.self, forKey: .upscaler)) ?? .off
            self.frameGeneration = (try? c.decodeIfPresent(FrameGenerationMode.self, forKey: .frameGeneration)) ?? .off
            self.targetDisplayFPS = (try? c.decodeIfPresent(Int.self, forKey: .targetDisplayFPS)) ?? 0
            self.upscalerSharpness = (try? c.decodeIfPresent(Float.self, forKey: .upscalerSharpness)) ?? 0.8
            self.strongFramePacing = (try? c.decodeIfPresent(Bool.self, forKey: .strongFramePacing)) ?? true
            self.openHomeOnConnect = (try? c.decodeIfPresent(Bool.self, forKey: .openHomeOnConnect)) ?? true
            self.psnCredentials = try? c.decodeIfPresent(DSPSNCredentials.self, forKey: .psnCredentials)
            self.manualPSNAccountIDBase64 = (try? c.decodeIfPresent(String.self, forKey: .manualPSNAccountIDBase64)) ?? ""
            self.keyMap = (try? c.decodeIfPresent([UInt16: String].self, forKey: .keyMap)) ?? SettingsStore.defaultKeyMap
            self.controllerMap = (try? c.decodeIfPresent([String: String].self, forKey: .controllerMap)) ?? [:]
            self.lowLatencyMode = (try? c.decodeIfPresent(Bool.self, forKey: .lowLatencyMode)) ?? true
            self.autoSuppressAWDL = (try? c.decodeIfPresent(Bool.self, forKey: .autoSuppressAWDL)) ?? true
            self.freeboxAppToken = try? c.decodeIfPresent(String.self, forKey: .freeboxAppToken)
            self.customLightBarColor = try? c.decodeIfPresent(LightBarColor.self, forKey: .customLightBarColor)
            self.selectedAppIcon = (try? c.decodeIfPresent(Int.self, forKey: .selectedAppIcon)) ?? 1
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

    /// Profile to use for a connection: automatic (network-based) or the user's manual settings.
    public func effectiveVideoProfile(isPS5: Bool, wiredNetwork: Bool) -> DSVideoEncodingProfile {
        var profile = preferences.useAutomaticQuality
            ? Self.automaticProfile(isPS5: isPS5, wiredNetwork: wiredNetwork)
            : videoProfile(isPS5: isPS5)
        profile.frameRate = preferences.lowLatencyMode ? .fps60 : preferences.streamFrameRate
        return profile
    }

    /// Automatic quality:
    /// - Ethernet: high bitrate, HEVC on PS5 (best image).
    /// - Wi-Fi: a bitrate that leaves headroom for FEC so packets are not lost when the radio gets busy.
    nonisolated public static func automaticProfile(isPS5: Bool, wiredNetwork: Bool) -> DSVideoEncodingProfile {
        if isPS5 {
            return DSVideoEncodingProfile(
                resolution: .p1080,
                frameRate: .fps60,
                bitrateKbps: wiredNetwork ? 30_000 : 18_000,
                codec: .hevc
            )
        }
        return DSVideoEncodingProfile(
            resolution: .p1080,
            frameRate: .fps60,
            bitrateKbps: wiredNetwork ? 18_000 : 12_000,
            codec: .avc
        )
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
        preferences.useAutomaticQuality = false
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
            preferences.localPS5Profile = DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: 12_000, codec: .hevc)
            preferences.localPS4Profile = DSVideoEncodingProfile(resolution: .p720, frameRate: .fps60, bitrateKbps: 10_000, codec: .avc)
            preferences.audioBufferFrames = 1440
            preferences.requestIDROnFECFailure = true
            preferences.autoDowngradeBitrate = true
            preferences.preventMacSleepDuringStream = true
        }
    }

    /// Preset whose values match the current manual settings (for highlighting), if any.
    public var matchingPreset: MacPerformancePreset? {
        guard !preferences.useAutomaticQuality else { return nil }
        let p5 = preferences.localPS5Profile
        for preset in MacPerformancePreset.allCases {
            let expected: (UInt32, DSVideoCodec)
            switch preset {
            case .appleSiliconUltraLowLatency: expected = (22_000, .hevc)
            case .maximumQuality: expected = (30_000, .hevc)
            case .hdrCinema: expected = (28_000, .hevcHDR10)
            case .unstableWiFi: expected = (12_000, .hevc)
            }
            if p5.bitrateKbps == expected.0 && p5.codec == expected.1 { return preset }
        }
        return nil
    }

    public var effectiveLogMask: UInt32 {
        preferences.verboseLogging ? DSTelemetryLogger.verboseMask : DSTelemetryLogger.standardMask
    }
}


/// RGB colour of the controller light bar.
public struct LightBarColor: Codable, Equatable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
}

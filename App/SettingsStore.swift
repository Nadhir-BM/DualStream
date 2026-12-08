import Foundation
import Combine
import AppKit
import Metal
import MetalFX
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

// MARK: - Video quality profiles

/// What this Mac's GPU can do for the video pipeline (detected once at launch).
public struct MacVideoCapabilities: Sendable {
    /// e.g. "Apple M3", "Apple M1 Pro".
    public let chipName: String
    /// Apple GPU family: 7 = M1, 8 = M2, 9 = M3 / M4 and later (0 = unknown).
    public let gpuFamily: Int
    public let isProClass: Bool
    public let metalFXSpatial: Bool

    public static let current = MacVideoCapabilities.detect()

    private static func detect() -> MacVideoCapabilities {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        let name = String(cString: buffer).trimmingCharacters(in: .whitespaces)
        var family = 0
        var metalFX = false
        if let device = MTLCreateSystemDefaultDevice() {
            if device.supportsFamily(.apple9) { family = 9 }
            else if device.supportsFamily(.apple8) { family = 8 }
            else if device.supportsFamily(.apple7) { family = 7 }
            metalFX = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        }
        let pro = name.contains("Pro") || name.contains("Max") || name.contains("Ultra")
        return MacVideoCapabilities(chipName: name.isEmpty ? "Mac" : name, gpuFamily: family, isProClass: pro, metalFXSpatial: metalFX)
    }

    public var summary: String {
        let fx = metalFXSpatial ? L("MetalFX spatial disponible") : L("MetalFX indisponible (FSR 1 utilisé)")
        return gpuFamily > 0 ? "\(chipName) • GPU Apple \(gpuFamily) • \(fx)" : "\(chipName) • \(fx)"
    }
}

/// One-click combinations of the image-quality options.
public enum VideoQualityProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case maximumQuality
    case balanced
    case performance
    case minimumLatency
    case custom

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique (selon ce Mac)")
        case .maximumQuality: return L("Qualité maximale")
        case .balanced: return L("Équilibré")
        case .performance: return L("Performance (Wi-Fi chargé)")
        case .minimumLatency: return L("Latence minimale")
        case .custom: return L("Personnalisé")
        }
    }

    public var summary: String {
        switch self {
        case .automatic: return L("Choisit les traitements que le GPU de ce Mac tient sans retard.")
        case .maximumQuality: return L("FSR 1 vers l'écran, réduction d'artefacts légère et débit plus élevé en qualité automatique (26 Mbps Wi-Fi, 40 Mbps Ethernet).")
        case .balanced: return L("FSR 1 vers l'écran et réduction d'artefacts légère.")
        case .performance: return L("FSR 1 ×2 : la console envoie un flux environ deux fois plus petit que la sortie (720p pour une sortie 1440p, 1080p au-delà) ; à débit égal, chaque pixel reçoit plus de données, donc moins de blocs.")
        case .minimumLatency: return L("Aucun traitement : mise à l'échelle bicubique seule.")
        case .custom: return L("Vos propres réglages ci-dessous.")
        }
    }
}

/// Image-quality options as actually applied (from a profile or the custom settings).
public struct ResolvedVideoQuality: Equatable, Sendable {
    public var upscaler: VideoUpscaler
    public var fsrLevel: FSRQualityLevel
    public var sharpness: Float
    public var artifactReduction: ArtifactReductionLevel
    public var temporalDenoise: Bool
    /// Higher automatic bitrate (quality priority).
    public var highBitrate: Bool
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

        /// Image-quality profile (new installs: automatic; existing installs keep their own settings).
        public var videoQualityProfile: VideoQualityProfile = .automatic
        public var fsrLevel: FSRQualityLevel = .automatic
        public var artifactReduction: ArtifactReductionLevel = .off
        public var temporalDenoise: Bool = false
        /// Local render resolution (never the stream's: the console encodes 1080p at most).
        public var outputResolution: OutputResolution = .native
        public var customOutputHeight: Int = 1440
        /// Automatic quality asks the PS5 for HDR10 when the screen can show HDR (EDR).
        public var autoHDR: Bool = false
        /// Detailed video diagnostics overlay during the stream.
        public var showVideoDiagnostics: Bool = false

        /// Options actually applied: from the profile, or the custom fields.
        public var resolvedQuality: ResolvedVideoQuality {
            let caps = MacVideoCapabilities.current
            switch videoQualityProfile {
            case .custom:
                return ResolvedVideoQuality(upscaler: upscaler, fsrLevel: fsrLevel, sharpness: upscalerSharpness,
                                            artifactReduction: artifactReduction, temporalDenoise: temporalDenoise, highBitrate: false)
            case .maximumQuality:
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .automatic, sharpness: 0.5,
                                            artifactReduction: .low, temporalDenoise: false, highBitrate: true)
            case .balanced:
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .automatic, sharpness: 0.5,
                                            artifactReduction: .low, temporalDenoise: false, highBitrate: false)
            case .performance:
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .performance, sharpness: 0.6,
                                            artifactReduction: .low, temporalDenoise: false, highBitrate: false)
            case .minimumLatency:
                return ResolvedVideoQuality(upscaler: .off, fsrLevel: .automatic, sharpness: 0,
                                            artifactReduction: .off, temporalDenoise: false, highBitrate: false)
            case .automatic:
                // Measured on an M3 (1080p → 1440p): conversion + light artifact reduction + FSR 1 ≈ 3.9 ms GPU.
                // Older / unknown GPUs (M1 family or earlier) keep FSR but skip the artifact pass (~1 ms).
                let capable = caps.gpuFamily >= 8 || caps.isProClass
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .automatic, sharpness: 0.5,
                                            artifactReduction: capable ? .low : .off, temporalDenoise: false, highBitrate: false)
            }
        }

        /// Height cap of the local render (0 = window pixel size).
        public var outputHeightCap: Int {
            outputResolution == .custom ? max(360, min(4320, customOutputHeight)) : (outputResolution.fixedHeight ?? 0)
        }

        public var frameEnhancement: FrameEnhancementSettings {
            let q = resolvedQuality
            var settings = FrameEnhancementSettings(upscaler: q.upscaler, frameGeneration: frameGeneration, targetDisplayFPS: targetDisplayFPS, sharpness: q.sharpness, strongPacing: strongFramePacing)
            settings.fsrLevel = q.fsrLevel
            settings.artifactReduction = q.artifactReduction
            settings.temporalDenoise = q.temporalDenoise
            settings.outputHeight = outputHeightCap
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
            // Missing key = settings saved by an older version: keep the user's own choices.
            self.videoQualityProfile = (try? c.decodeIfPresent(VideoQualityProfile.self, forKey: .videoQualityProfile)) ?? .custom
            self.fsrLevel = (try? c.decodeIfPresent(FSRQualityLevel.self, forKey: .fsrLevel)) ?? .automatic
            self.artifactReduction = (try? c.decodeIfPresent(ArtifactReductionLevel.self, forKey: .artifactReduction)) ?? .off
            self.temporalDenoise = (try? c.decodeIfPresent(Bool.self, forKey: .temporalDenoise)) ?? false
            self.outputResolution = (try? c.decodeIfPresent(OutputResolution.self, forKey: .outputResolution)) ?? .native
            self.customOutputHeight = (try? c.decodeIfPresent(Int.self, forKey: .customOutputHeight)) ?? 1440
            self.autoHDR = (try? c.decodeIfPresent(Bool.self, forKey: .autoHDR)) ?? false
            self.showVideoDiagnostics = (try? c.decodeIfPresent(Bool.self, forKey: .showVideoDiagnostics)) ?? false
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
        didSet { schedulePersist() }
    }

    private let storageKey = "com.nadhir.dualstream.preferences.v2"
    private let supportDirectoryURL: URL
    private let consolesVaultURL: URL
    private let consolesBackupURL: URL
    private let preferencesFileURL: URL
    private var pendingPersistWorkItem: DispatchWorkItem?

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
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(ConsolesVault.self, from: data)
    }

    private func schedulePersist() {
        pendingPersistWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.persist()
            }
        }
        pendingPersistWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
    }

    /// Immediately writes any pending preference and console vault changes to disk.
    public func flushPendingPersistence() {
        if let pending = pendingPersistWorkItem {
            pending.cancel()
            pendingPersistWorkItem = nil
        }
        persist()
    }

    private func persist() {
        pendingPersistWorkItem = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        // 1. Save preferences to Application Support + UserDefaults mirror
        if let encodedPrefs = try? encoder.encode(preferences) {
            try? encodedPrefs.write(to: preferencesFileURL, options: .atomic)
            UserDefaults.standard.set(encodedPrefs, forKey: storageKey)
        }

        // 2. Save dedicated ConsolesVault with verified backup rotation (never poison backup with corrupt JSON)
        let vault = ConsolesVault(
            pairedConsoles: preferences.pairedConsoles,
            manualEntries: preferences.manualEntries,
            psnCredentials: preferences.psnCredentials,
            manualPSNAccountIDBase64: preferences.manualPSNAccountIDBase64
        )
        if let encodedVault = try? encoder.encode(vault) {
            if let previous = try? Data(contentsOf: consolesVaultURL),
               !previous.isEmpty,
               (try? JSONDecoder().decode(ConsolesVault.self, from: previous)) != nil {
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
        var profile: DSVideoEncodingProfile
        if preferences.useAutomaticQuality {
            let q = preferences.resolvedQuality
            profile = Self.automaticProfile(isPS5: isPS5, wiredNetwork: wiredNetwork, highBitrate: q.highBitrate)
            // A FSR level fixes the ratio between the local output and the stream: ask the console for
            // the matching stream resolution (fewer pixels at the same bitrate = fewer compression artifacts).
            if q.upscaler == .fsr1, let factor = q.fsrLevel.factor {
                profile.resolution = Self.streamResolution(forOutputHeight: outputHeightForStream(), factor: factor)
            }
            if isPS5, preferences.autoHDR, Self.screenSupportsHDR {
                profile.codec = .hevcHDR10
            }
        } else {
            profile = videoProfile(isPS5: isPS5)
        }
        profile.frameRate = preferences.lowLatencyMode ? .fps60 : preferences.streamFrameRate
        return profile
    }

    /// Height of the 16:9 picture on the main screen (or the chosen output resolution), in pixels.
    public func outputHeightForStream() -> Int {
        if preferences.outputHeightCap > 0 { return preferences.outputHeightCap }
        guard let screen = NSScreen.main else { return 1080 }
        let scale = screen.backingScaleFactor
        let w = screen.frame.width * scale, h = screen.frame.height * scale
        return Int(min(h, w * 9 / 16).rounded())
    }

    /// Smallest protocol resolution whose upscale by `factor` still covers the output (1080p at most:
    /// the Remote Play protocol offers 360p / 540p / 720p / 1080p only).
    nonisolated public static func streamResolution(forOutputHeight outputHeight: Int, factor: Double) -> DSResolutionPreset {
        let wanted = Double(outputHeight) / factor
        for preset in DSResolutionPreset.allCases where Double(preset.dimensions.height) >= wanted * 0.97 {
            return preset
        }
        return .p1080
    }

    /// True when a connected screen can display HDR (Extended Dynamic Range above SDR white).
    public static var screenSupportsHDR: Bool {
        NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 }
    }

    /// Switches to the custom profile, starting from the options currently applied, then applies `change`.
    public func customizeQuality(_ change: (inout StoredPreferences) -> Void) {
        var p = preferences
        if p.videoQualityProfile != .custom {
            let q = p.resolvedQuality
            p.upscaler = q.upscaler
            p.fsrLevel = q.fsrLevel
            p.upscalerSharpness = q.sharpness
            p.artifactReduction = q.artifactReduction
            p.temporalDenoise = q.temporalDenoise
            p.videoQualityProfile = .custom
        }
        change(&p)
        preferences = p
    }

    /// Automatic quality:
    /// - Ethernet: high bitrate, HEVC on PS5 (best image).
    /// - Wi-Fi: a bitrate that leaves headroom for FEC so packets are not lost when the radio gets busy.
    /// `highBitrate` (quality priority): ~16 Mbps HEVC 1080p60 is the main source of visible blocks, so the
    /// "Qualité maximale" profile asks for more when the network allows it.
    nonisolated public static func automaticProfile(isPS5: Bool, wiredNetwork: Bool, highBitrate: Bool = false) -> DSVideoEncodingProfile {
        if isPS5 {
            let kbps: UInt32 = highBitrate ? (wiredNetwork ? 40_000 : 26_000) : (wiredNetwork ? 30_000 : 18_000)
            return DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: kbps, codec: .hevc)
        }
        let kbps: UInt32 = highBitrate ? (wiredNetwork ? 22_000 : 15_000) : (wiredNetwork ? 18_000 : 12_000)
        return DSVideoEncodingProfile(resolution: .p1080, frameRate: .fps60, bitrateKbps: kbps, codec: .avc)
    }

    public func upsertPairedConsole(_ console: DSPairedConsole) {
        if let idx = preferences.pairedConsoles.firstIndex(where: { $0.serverMAC == console.serverMAC }) {
            preferences.pairedConsoles[idx] = console
        } else {
            preferences.pairedConsoles.append(console)
        }
        flushPendingPersistence()
    }

    public func removePairedConsole(mac: Data) {
        preferences.pairedConsoles.removeAll { $0.serverMAC == mac }
        flushPendingPersistence()
    }

    public func pairedConsole(forMAC mac: Data?) -> DSPairedConsole? {
        guard let mac else { return nil }
        return preferences.pairedConsoles.first { $0.serverMAC == mac }
    }

    public func pairedConsole(forNickname name: String) -> DSPairedConsole? {
        preferences.pairedConsoles.first { $0.serverNickname.caseInsensitiveCompare(name) == .orderedSame }
    }

    nonisolated public static func sanitizeHostInput(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("http://") {
            s.removeFirst(7)
        } else if s.lowercased().hasPrefix("https://") {
            s.removeFirst(8)
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func addManualEndpoint(address: String, name: String?, mac: Data? = nil) {
        let trimmed = Self.sanitizeHostInput(address)
        guard !trimmed.isEmpty else { return }
        if let idx = preferences.manualEntries.firstIndex(where: { $0.hostAddress.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            preferences.manualEntries[idx].hostAddress = trimmed
            preferences.manualEntries[idx].displayName = name
            if let mac { preferences.manualEntries[idx].registeredMAC = mac }
        } else {
            preferences.manualEntries.append(
                ManualConsoleEntry(hostAddress: trimmed, registeredMAC: mac, displayName: name)
            )
        }
        flushPendingPersistence()
    }

    public func removeManualEndpoint(id: UUID) {
        preferences.manualEntries.removeAll { $0.id == id }
        flushPendingPersistence()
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
        let p4 = preferences.localPS4Profile
        guard p5.resolution == .p1080 else { return nil }
        for preset in MacPerformancePreset.allCases {
            let expected: (UInt32, DSVideoCodec, DSResolutionPreset)
            switch preset {
            case .appleSiliconUltraLowLatency: expected = (22_000, .hevc, .p1080)
            case .maximumQuality: expected = (30_000, .hevc, .p1080)
            case .hdrCinema: expected = (28_000, .hevcHDR10, .p1080)
            case .unstableWiFi: expected = (12_000, .hevc, .p720)
            }
            if p5.bitrateKbps == expected.0 && p5.codec == expected.1 && p4.resolution == expected.2 {
                return preset
            }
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

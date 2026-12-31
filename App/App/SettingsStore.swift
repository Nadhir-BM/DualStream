import Foundation
import Combine
import AppKit
import Metal
import MetalFX
import IOKit
import DualStreamKit
import os

public enum AppIconStyle: Int, Codable, CaseIterable, Identifiable, Sendable {
    // New numbers for the current set: a choice saved from the old icons (1…6) falls back to violet.
    case violet = 11
    case red = 12
    case green = 13
    case blue = 14
    case amber = 15

    public var id: Int { rawValue }

    /// Icon used when none (or an icon that no longer exists) is saved.
    public static let defaultStyle: AppIconStyle = .violet

    public static func resolved(_ rawValue: Int) -> AppIconStyle { AppIconStyle(rawValue: rawValue) ?? defaultStyle }

    public var title: String {
        switch self {
        case .violet: return L("Violet")
        case .red: return L("Rouge")
        case .green: return L("Vert")
        case .blue: return L("Bleu")
        case .amber: return L("Ambre")
        }
    }

    public var subtitle: String {
        self == Self.defaultStyle ? L("Par défaut") : L("Verre dépoli et halo néon")
    }

    public var resourceName: String {
        switch self {
        case .violet: return "AppIcon-Violet"
        case .red: return "AppIcon-Red"
        case .green: return "AppIcon-Green"
        case .blue: return "AppIcon-Blue"
        case .amber: return "AppIcon-Amber"
        }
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

    /// Next mode for the button over the game: whole picture, then filled (edges cut), then stretched.
    public var next: VideoDisplayMode {
        switch self {
        case .fit: return .fill
        case .fill: return .stretch
        case .stretch: return .fit
        }
    }

    /// Short name under the button over the game.
    var buttonLabel: String {
        switch self {
        case .fit: return "Image entière"
        case .fill: return "Remplir"
        case .stretch: return "Étirer"
        }
    }

    var systemImage: String {
        switch self {
        case .fit: return "rectangle.inset.filled"
        case .fill: return "rectangle.fill"
        case .stretch: return "arrow.up.and.down"
        }
    }

    /// Message shown over the game once the mode is applied.
    var notice: String {
        switch self {
        case .fit: return L("Image entière")
        case .fill: return L("Écran rempli, bords coupés")
        case .stretch: return L("Image étirée, proportions déformées")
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
        case .appleSiliconUltraLowLatency: return L("Flux standard")
        case .maximumQuality: return L("Flux à débit élevé (câble Ethernet)")
        case .hdrCinema: return L("Flux HDR (écran compatible HDR)")
        case .unstableWiFi: return L("Flux pour Wi-Fi faible / instable")
        }
    }

    public var summary: String {
        switch self {
        case .appleSiliconUltraLowLatency:
            return L("1080p, 22 Mbps (PS4 : 15 Mbps). Un bon équilibre entre netteté et stabilité.")
        case .maximumQuality:
            return L("1080p, 30 Mbps (PS4 : 20 Mbps). L'image la plus nette, à choisir en Ethernet ou en Wi-Fi 6.")
        case .hdrCinema:
            return L("1080p HDR, 28 Mbps (PS4 : 20 Mbps, sans HDR). Pour les écrans HDR (MacBook Pro XDR…).")
        case .unstableWiFi:
            return L("PS5 1080p 12 Mbps, PS4 720p 10 Mbps. Le plus stable quand le Wi-Fi est loin ou chargé.")
        }
    }
}

// MARK: - Video quality profiles

/// What this Mac can do for the video pipeline (detected once at launch, from IOKit / sysctl / Metal).
public struct MacVideoCapabilities: Sendable, Equatable {
    /// e.g. "Apple M3", "Apple M1 Pro".
    public var chipName: String
    /// Marketing name, e.g. "MacBook Air (13-inch, M3, 2024)" (empty when unknown).
    public var productName: String = ""
    /// e.g. "Mac15,12".
    public var modelIdentifier: String = ""
    /// Apple GPU family: 7 = M1, 8 = M2, 9 = M3 / M4 and later (0 = unknown).
    public var gpuFamily: Int
    /// GPU cores (0 = unknown). A better guide to GPU throughput than the chip generation alone.
    public var gpuCores: Int = 0
    public var memoryGB: Int = 0
    public var isProClass: Bool
    public var metalFXSpatial: Bool
    /// Graphics card name on Intel Macs (empty on Apple silicon).
    public var intelGPUName: String = ""
    /// Intel Mac with its own graphics card (AMD), not only the processor's graphics.
    public var hasDedicatedGPU = false
    public var isIntel: Bool { !intelGPUName.isEmpty }

    public init(chipName: String, productName: String = "", modelIdentifier: String = "", gpuFamily: Int, gpuCores: Int = 0,
                memoryGB: Int = 0, isProClass: Bool, metalFXSpatial: Bool) {
        self.chipName = chipName
        self.productName = productName
        self.modelIdentifier = modelIdentifier
        self.gpuFamily = gpuFamily
        self.gpuCores = gpuCores
        self.memoryGB = memoryGB
        self.isProClass = isProClass
        self.metalFXSpatial = metalFXSpatial
    }

    public static let current = MacVideoCapabilities.detect()

    /// Apple silicon generation from the chip name ("Apple M3 Pro" → 3), 0 when unknown.
    public var chipGeneration: Int {
        guard let r = chipName.range(of: #"M(\d+)"#, options: .regularExpression) else { return 0 }
        return Int(chipName[r].dropFirst()) ?? 0
    }

    public var isMacBookAir: Bool { productName.contains("MacBook Air") }
    public var isMacBookPro: Bool { productName.contains("MacBook Pro") }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer).trimmingCharacters(in: .whitespaces)
    }

    /// A property of the first IORegistry entry of `className` (service plane) or at `path` (device tree).
    private static func ioProperty(className: String? = nil, path: String? = nil, key: String) -> Any? {
        let entry: io_registry_entry_t
        if let className {
            entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className))
        } else if let path {
            entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        } else { return nil }
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func detect() -> MacVideoCapabilities {
        let name = sysctlString("machdep.cpu.brand_string")
        let model = sysctlString("hw.model")
        var memsize: UInt64 = 0
        var len = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &memsize, &len, nil, 0)
        var product = ""
        if let data = ioProperty(path: "IODeviceTree:/product", key: "product-name") as? Data {
            product = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        }
        let cores = (ioProperty(className: "AGXAccelerator", key: "gpu-core-count") as? NSNumber)?.intValue ?? 0
        var family = 0
        var metalFX = false
        var intelGPU = "", dedicated = false
        if let device = MTLCreateSystemDefaultDevice() {
            if device.supportsFamily(.apple9) { family = 9 }
            else if device.supportsFamily(.apple8) { family = 8 }
            else if device.supportsFamily(.apple7) { family = 7 }
            metalFX = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            if family == 0, !device.name.hasPrefix("Apple") {
                intelGPU = device.name
                dedicated = !device.isLowPower
            }
        }
        // Only Apple silicon gives its product name; Intel Macs have their model ("MacBookPro16,1").
        if product.isEmpty { product = productName(forModel: model) }
        let pro = name.hasPrefix("Apple") && (name.contains("Pro") || name.contains("Max") || name.contains("Ultra"))
        var caps = MacVideoCapabilities(chipName: name.isEmpty ? "Mac" : name, productName: product, modelIdentifier: model,
                                    gpuFamily: family, gpuCores: cores, memoryGB: Int(memsize / 1_073_741_824),
                                    isProClass: pro, metalFXSpatial: metalFX)
        caps.intelGPUName = intelGPU
        caps.hasDedicatedGPU = dedicated
        return caps
    }

    static func productName(forModel model: String) -> String {
        let names = [("MacBookAir", "MacBook Air"), ("MacBookPro", "MacBook Pro"), ("MacBook", "MacBook"),
                     ("iMacPro", "iMac Pro"), ("iMac", "iMac"), ("Macmini", "Mac mini"), ("MacPro", "Mac Pro")]
        return names.first { model.hasPrefix($0.0) }?.1 ?? ""
    }

    public var summary: String {
        var parts = [productName.isEmpty ? chipName : "\(productName) • \(chipName)"]
        if gpuCores > 0 { parts.append(L("GPU %ld cœurs", gpuCores)) }
        if isIntel { parts.append(intelGPUName) }
        if memoryGB > 0 { parts.append(L("%ld Go", memoryGB)) }
        parts.append(metalFXSpatial ? L("MetalFX spatial disponible") : L("MetalFX indisponible (FSR 1 utilisé)"))
        return parts.joined(separator: " • ")
    }
}

/// A screen the picture can be shown on: its physical panel (largest native mode), the pixel size macOS
/// renders the desktop at (backing store, larger than the panel in "scaled" modes) and its refresh rate.
public struct DisplayInfo: Sendable, Equatable {
    public var panelWidth: Int
    public var panelHeight: Int
    public var backingWidth: Int
    public var backingHeight: Int
    public var maxFPS: Int

    public init(panelWidth: Int, panelHeight: Int, backingWidth: Int = 0, backingHeight: Int = 0, maxFPS: Int = 60) {
        self.panelWidth = panelWidth
        self.panelHeight = panelHeight
        self.backingWidth = backingWidth > 0 ? backingWidth : panelWidth
        self.backingHeight = backingHeight > 0 ? backingHeight : panelHeight
        self.maxFPS = maxFPS
    }

    public var aspect: Double { Double(panelWidth) / Double(max(panelHeight, 1)) }

    /// MacBook-style panel (16:10 or the notched ~1.54 panels).
    public var isSixteenByTenLike: Bool { aspect >= 1.5 && aspect <= 1.65 }

    @MainActor
    public static func of(_ screen: NSScreen) -> DisplayInfo {
        let scale = screen.backingScaleFactor
        let bw = Int((screen.frame.width * scale).rounded()), bh = Int((screen.frame.height * scale).rounded())
        var pw = bw, ph = bh
        if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
               let best = modes.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
                pw = best.pixelWidth
                ph = best.pixelHeight
            }
        }
        return DisplayInfo(panelWidth: pw, panelHeight: ph, backingWidth: bw, backingHeight: bh, maxFPS: screen.maximumFramesPerSecond)
    }

    /// Screens currently connected (refreshed by `refresh()` on the main thread).
    nonisolated(unsafe) public private(set) static var connected: [DisplayInfo] = [DisplayInfo(panelWidth: 1920, panelHeight: 1080)]
    /// The screen the stream window is on (or the main screen), refreshed with `connected`.
    nonisolated(unsafe) public private(set) static var primary = DisplayInfo(panelWidth: 1920, panelHeight: 1080)

    @MainActor
    public static func refresh(preferred: NSScreen? = nil) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        connected = screens.map { of($0) }
        if let s = preferred ?? NSScreen.main { primary = of(s) }
    }
}

/// A configuration saved by the user: the setting values only (no consoles, PSN account or tokens).
public struct SavedConfiguration: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var date = Date()
    /// Encoded `StoredPreferences`, scrubbed of personal data.
    public var values: Data
}

/// Settings categories, as shown in the settings sidebar. Used for per-category resets and to copy a
/// configuration's values: each setting belongs to exactly one category.
public enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case general, video, performance, audio, network, controller, advanced
    public var id: String { rawValue }
}

/// Simple-mode choice for smoothness vs reactivity. Each option writes real settings
/// (latency mode, jitter buffer, received FPS, automatic output step-down).
public enum PerformancePriority: String, CaseIterable, Identifiable, Sendable {
    case automatic, smoothness, quality
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique")
        case .smoothness: return L("Priorité à la fluidité")
        case .quality: return L("Priorité à la qualité")
        }
    }

    public var summary: String {
        switch self {
        case .automatic: return L("En Ethernet, la manette répond le plus vite possible. En Wi-Fi, l'image reste régulière malgré les petits ratés du réseau, avec environ 10 ms de retard en plus. Si le Mac n'arrive plus à suivre, la résolution de sortie automatique baisse d'un cran.")
        case .smoothness: return L("L'image reste la plus régulière possible, même quand le Wi-Fi varie, avec environ 10 à 20 ms de retard en plus. Si le Mac n'arrive plus à suivre, la résolution de sortie automatique peut baisser.")
        case .quality: return L("L'image reste régulière et la résolution de sortie ne baisse jamais en cours de partie. Si le Mac peine, quelques images peuvent sauter.")
        }
    }

    func apply(to p: inout SettingsStore.StoredPreferences) {
        p.streamFrameRate = .fps60
        switch self {
        case .automatic: p.lowLatencyMode = true; p.strongFramePacing = true; p.allowOutputStepDown = true; p.pacingFollowsNetwork = true
        case .smoothness: p.lowLatencyMode = false; p.strongFramePacing = true; p.allowOutputStepDown = true; p.pacingFollowsNetwork = false
        case .quality: p.lowLatencyMode = false; p.strongFramePacing = true; p.allowOutputStepDown = false; p.pacingFollowsNetwork = false
        }
    }

    /// The option the current settings correspond to, or nil when they were changed by hand.
    static func matching(_ p: SettingsStore.StoredPreferences) -> PerformancePriority? {
        allCases.first { option in
            var q = p
            option.apply(to: &q)
            return q.streamFrameRate == p.streamFrameRate && q.lowLatencyMode == p.lowLatencyMode
                && q.strongFramePacing == p.strongFramePacing && q.allowOutputStepDown == p.allowOutputStepDown
                && q.pacingFollowsNetwork == p.pacingFollowsNetwork
        }
    }
}

/// One-click profiles for specific games. Each writes real settings (and can be undone).
public enum GameProfile: String, CaseIterable, Identifiable, Sendable {
    /// Games capped at 30 FPS on the console (GTA VI…), shown at 60 FPS with frame generation.
    case thirtyToSixty
    /// Competitive shooters (Call of Duty…): least delay between the controller and the picture.
    case callOfDuty
    /// Slow-paced games (Les Sims…): best picture, delay matters little.
    case sims

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .thirtyToSixty: return L("GTA VI · 30 → 60 FPS")
        case .callOfDuty: return L("Call of Duty · latence minimale")
        case .sims: return L("Les Sims · qualité d'image")
        }
    }

    public var summary: String {
        switch self {
        case .thirtyToSixty:
            return L("Pour les jeux limités à 30 FPS sur la console (GTA VI…). Comme la console n'envoie que 30 FPS, chaque image reçoit deux fois plus de données au même débit. DualStream ajoute ensuite une image entre deux pour afficher 60 FPS. Ces images ajoutées sont estimées : le jeu en calcule toujours 30 par seconde. Comptez environ une image de retard en plus (≈ 33 ms), sans oublier celui de l'anti-saccades renforcé.")
        case .callOfDuty:
            return L("Pour les jeux de tir en ligne (Call of Duty…). C'est le réglage qui garde le moins de retard possible entre la manette et l'image : 60 FPS, aucune image générée, le plus petit tampon anti-saccades même en Wi-Fi, et une image en qualité Performance (2 passes GPU, sans filtre). En Wi-Fi, quelques micro-saccades peuvent apparaître quand le réseau varie.")
        case .sims:
            return L("Pour les jeux calmes (Les Sims…), où quelques millisecondes ne se sentent pas. DualStream affiche 60 FPS, renforce l'anti-saccades pour une image régulière et prend le profil d'image Haute qualité (FSR 1, netteté). La résolution de sortie ne baisse jamais en cours de partie. Les Sims 4 tournent à environ 60 FPS sur PS5 et à 30 FPS sur PS4.")
        }
    }

    func apply(to p: inout SettingsStore.StoredPreferences) {
        switch self {
        case .thirtyToSixty:
            p.lowLatencyMode = false
            p.pacingFollowsNetwork = false
            p.strongFramePacing = true
            p.streamFrameRate = .fps30
            p.frameGeneration = .recommended(receiving: 30)
            p.targetDisplayFPS = 60
            p.allowOutputStepDown = true
        case .callOfDuty:
            p.streamFrameRate = .fps60
            p.lowLatencyMode = true
            p.pacingFollowsNetwork = false   // minimum buffer on Wi-Fi too
            p.strongFramePacing = false
            p.frameGeneration = .off
            p.targetDisplayFPS = 0
            p.allowOutputStepDown = true
            p.videoQualityProfile = .performance
        case .sims:
            p.streamFrameRate = .fps60
            p.lowLatencyMode = false
            p.pacingFollowsNetwork = false
            p.strongFramePacing = true
            p.frameGeneration = .off
            p.targetDisplayFPS = 0
            p.allowOutputStepDown = false
            p.videoQualityProfile = .highQuality
        }
    }

    /// The profile changes the image-quality profile (turning it off goes back to the automatic one).
    var setsImageQuality: Bool { self != .thirtyToSixty }

    public static func active(in p: SettingsStore.StoredPreferences) -> GameProfile? {
        allCases.first { profile in
            var q = p
            profile.apply(to: &q)
            return q.lowLatencyMode == p.lowLatencyMode && q.streamFrameRate == p.streamFrameRate
                && q.frameGeneration == p.frameGeneration && q.targetDisplayFPS == p.targetDisplayFPS
                && q.strongFramePacing == p.strongFramePacing && q.pacingFollowsNetwork == p.pacingFollowsNetwork
                && q.allowOutputStepDown == p.allowOutputStepDown && q.videoQualityProfile == p.videoQualityProfile
        }
    }
}

/// The one question of the simple page "Image et fluidité". Each card sets everything it needs.
public enum PictureChoice: String, CaseIterable, Identifiable, Sendable {
    /// `thirtyFPS` has no card of its own: it is what the GTA VI cover sets.
    case automatic, responsive, beautiful, thirtyFPS
    static let cards: [PictureChoice] = [.automatic, .responsive, .beautiful]
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique")
        case .responsive: return L("Réactif")
        case .beautiful: return L("Belle image")
        case .thirtyFPS: return L("30 → 60 FPS")
        }
    }

    public var summary: String {
        switch self {
        case .automatic: return L("DualStream choisit tout pour votre Mac et votre réseau. En cas de doute, prenez celui-ci.")
        case .responsive: return L("Jeux de tir et de sport. La manette répond le plus vite possible ; l'image est un peu moins nette.")
        case .beautiful: return L("Jeux calmes et d'aventure. L'image la plus nette ; la manette répond un tout petit peu moins vite.")
        case .thirtyFPS: return L("DualStream ajoute des images pour afficher 60 FPS ; la manette répond un peu moins vite.")
        }
    }

    public var iconName: String {
        switch self {
        case .automatic: return "wand.and.stars"
        case .responsive: return "bolt.fill"
        case .beautiful: return "photo.fill"
        case .thirtyFPS: return "film.stack"
        }
    }

    var gameProfile: GameProfile? {
        switch self {
        case .automatic: return nil
        case .responsive: return .callOfDuty
        case .beautiful: return .sims
        case .thirtyFPS: return .thirtyToSixty
        }
    }

    func apply(to p: inout SettingsStore.StoredPreferences) {
        // Same starting point for every card, so the result never depends on the card chosen before.
        SettingsStore.applyRecommended(to: &p)
        gameProfile?.apply(to: &p)
    }

    /// The card the settings correspond to; nil when something was changed by hand.
    static func matching(_ p: SettingsStore.StoredPreferences) -> PictureChoice? {
        allCases.first { choice in
            var q = p
            choice.apply(to: &q)
            return q.useAutomaticQuality == p.useAutomaticQuality && q.videoQualityProfile == p.videoQualityProfile
                && q.outputResolution == p.outputResolution && q.streamFrameRate == p.streamFrameRate
                && q.lowLatencyMode == p.lowLatencyMode && q.strongFramePacing == p.strongFramePacing
                && q.allowOutputStepDown == p.allowOutputStepDown && q.pacingFollowsNetwork == p.pacingFollowsNetwork
                && q.targetDisplayFPS == p.targetDisplayFPS && q.frameGeneration == p.frameGeneration
        }
    }
}

/// The three questions of the advanced page "Image et fluidité". Each answer writes real settings and leaves the
/// other two answers as they are; `nil` when the settings, changed by hand, match none of them.
public enum SmoothnessAnswer: String, CaseIterable, Identifiable, Sendable {
    case thirty, sixty, screenMaximum
    public var id: String { rawValue }

    static func current(in p: SettingsStore.StoredPreferences, screenMaxFPS: Int) -> SmoothnessAnswer? {
        let received = p.lowLatencyMode ? 60 : p.streamFrameRate.rawValue
        let enhancement = p.frameEnhancement
        let shown = p.frameGeneration == .off
            ? min(received, p.targetDisplayFPS > 0 ? p.targetDisplayFPS : screenMaxFPS)
            : received * enhancement.frameMultiplier(streamFPS: received, screenMaxFPS: screenMaxFPS)
        switch shown {
        case ...30: return .thirty
        case 60: return .sixty
        default: return shown > 60 && p.targetDisplayFPS == 0 ? .screenMaximum : nil
        }
    }

    /// `gameAt30`: the console's game runs at 30 FPS, DualStream makes the pictures in between.
    func apply(to p: inout SettingsStore.StoredPreferences, gameAt30: Bool) {
        // An engine already chosen by hand is kept.
        let receives30 = self == .thirty || gameAt30
        let engine = p.frameGeneration == .off ? FrameGenerationMode.recommended(receiving: receives30 ? 30 : 60) : p.frameGeneration
        // "Latence minimale" always asks for 60 FPS: the fast answer keeps its small buffer another way.
        if receives30 && p.lowLatencyMode {
            p.strongFramePacing = p.pacingFollowsNetwork
            p.lowLatencyMode = false
            p.pacingFollowsNetwork = false
        }
        // Back to 60 FPS: the fast answer finds "Latence minimale" again.
        if !receives30 && !p.lowLatencyMode && p.streamFrameRate == .fps30 && !p.strongFramePacing { p.lowLatencyMode = true }
        p.streamFrameRate = receives30 ? .fps30 : .fps60
        switch self {
        case .thirty:
            p.frameGeneration = .off
            p.targetDisplayFPS = 0
        case .sixty:
            p.frameGeneration = gameAt30 ? engine : .off
            p.targetDisplayFPS = gameAt30 ? 60 : 0
        case .screenMaximum:
            p.frameGeneration = engine
            p.targetDisplayFPS = 0
        }
    }
}

public enum QualityAnswer: String, CaseIterable, Identifiable, Sendable {
    case automatic, light, balanced, maximum
    public var id: String { rawValue }

    var profile: VideoQualityProfile {
        switch self {
        case .automatic: return .automatic
        case .light: return .performance
        case .balanced: return .balanced
        case .maximum: return .maximumQuality
        }
    }

    static func current(in p: SettingsStore.StoredPreferences) -> QualityAnswer? {
        allCases.first { $0.profile == p.videoQualityProfile }
    }
}

public enum ResponseAnswer: String, CaseIterable, Identifiable, Sendable {
    case fast, normal, steady
    public var id: String { rawValue }

    /// "Normale" follows the network inside "Latence minimale", which needs 60 received FPS.
    static func choices(for p: SettingsStore.StoredPreferences) -> [ResponseAnswer] {
        receives30(p) ? [.fast, .steady] : allCases
    }

    static func current(in p: SettingsStore.StoredPreferences) -> ResponseAnswer? {
        if p.lowLatencyMode { return p.pacingFollowsNetwork ? .normal : .fast }
        if p.strongFramePacing { return .steady }
        return receives30(p) ? .fast : nil
    }

    func apply(to p: inout SettingsStore.StoredPreferences) {
        let at30 = Self.receives30(p)
        p.lowLatencyMode = self != .steady && !at30
        p.pacingFollowsNetwork = self == .normal && !at30
        p.strongFramePacing = self != .fast
    }

    private static func receives30(_ p: SettingsStore.StoredPreferences) -> Bool {
        !p.lowLatencyMode && p.streamFrameRate == .fps30
    }
}

/// Well-known games of "Image et fluidité": picking one picks the card that suits it.
public struct PictureGame: Identifiable, Equatable, Sendable {
    /// PlayStation title ID, used to read the cover from the PlayStation Store.
    public let id: String
    let name: String
    let choice: PictureChoice
    /// Store product whose cover is shown, when the title ID covers several games (every recent Call of Duty).
    var coverProductID: String? = nil

    static let all: [PictureGame] = [
        PictureGame(id: "PPSA01547", name: "GTA VI", choice: .thirtyFPS),
        PictureGame(id: "PPSA01649", name: "Call of Duty", choice: .responsive,
                    coverProductID: "UP0002-PPSA01649_00-CODMW4STANDARD01"), // Modern Warfare 4
        PictureGame(id: "CUSA09209", name: "Les Sims 4", choice: .beautiful),
    ]

    var label: String { id == "CUSA09209" ? L("Les Sims 4") : name }
}

/// Which parts of the app a preferences change affects (everything is "changed" for the first value).
public struct PreferenceChanges: Equatable, Sendable {
    public var logging = true
    public var audio = true
    public var input = true
    public var consoles = true
    public var appIcon = true
    public var sleep = true
    public var presentation = true

    public init(old: SettingsStore.StoredPreferences?, new: SettingsStore.StoredPreferences) {
        guard let old else { return }
        logging = old.verboseLogging != new.verboseLogging
        audio = old.audioVolume != new.audioVolume || old.isAudioMuted != new.isAudioMuted
            || old.headphoneCrossfeed != new.headphoneCrossfeed || old.microphoneGain != new.microphoneGain
            || old.microphoneDeviceUID != new.microphoneDeviceUID || old.headphoneLoss != new.headphoneLoss || old.cleansVoice != new.cleansVoice
        input = old.keyMap != new.keyMap || old.controllerMap != new.controllerMap
            || old.controlProfiles != new.controlProfiles || old.activeControlProfileID != new.activeControlProfileID || old.customLightBarColor != new.customLightBarColor
            || old.rumbleIntensity != new.rumbleIntensity
        consoles = old.manualEntries != new.manualEntries || old.pairedConsoles != new.pairedConsoles
            || old.consoleNames != new.consoleNames
        appIcon = old.selectedAppIcon != new.selectedAppIcon
        sleep = old.preventMacSleepDuringStream != new.preventMacSleepDuringStream
        presentation = old.displayMode != new.displayMode || old.frameEnhancement != new.frameEnhancement
    }
}

/// One-click combinations of the image-quality options. Each one really changes the GPU chain.
public enum VideoQualityProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Follows the recommendation for this Mac (resolved at use time, so it adapts to the screen and to measurements).
    case automatic
    case performance
    case balanced
    case highQuality
    case maximumQuality
    case custom

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "minimumLatency": self = .performance
        default: self = VideoQualityProfile(rawValue: raw) ?? .balanced
        }
    }

    public var label: String {
        switch self {
        case .automatic: return L("Automatique")
        case .performance: return L("Performance")
        case .balanced: return L("Équilibré")
        case .highQuality: return L("Haute qualité")
        case .maximumQuality: return L("Qualité maximale")
        case .custom: return L("Personnalisé")
        }
    }

    public var summary: String {
        switch self {
        case .automatic: return L("Suit la recommandation pour ce Mac et cet écran, et s'adapte quand vous changez d'écran.")
        case .performance: return L("2 passes GPU : conversion, puis agrandissement bicubique avec une netteté légère, sans filtre. La résolution automatique est un cran sous la recommandation.")
        case .balanced: return L("Agrandissement FSR 1, avec des détails et une netteté légers.")
        case .highQuality: return L("Agrandissement FSR 1, avec des détails et une netteté bien visibles, sans délai en plus.")
        case .maximumQuality: return L("La plus belle image. L'IA d'Apple redessine chaque image (macOS 26) en gardant un rendu naturel. En qualité automatique, le débit augmente aussi : 26 Mbps en Wi-Fi, 40 Mbps en Ethernet. Ajoute environ 30 ms de délai.")
        case .custom: return L("Vos propres réglages ci-dessous.")
        }
    }
}

/// Image-quality options as actually applied (from a profile or the custom settings).
public struct ResolvedVideoQuality: Equatable, Sendable {
    public var upscaler: VideoUpscaler
    public var fsrLevel: FSRQualityLevel
    public var sharpness: Float
    /// Texture and relief brought out (see `FrameEnhancementSettings.detail`).
    public var detail: Float
    public var artifactReduction: ArtifactReductionLevel
    public var denoise: DenoiseLevel = .off
    public var temporalDenoise: Bool
    /// Higher automatic bitrate (quality priority).
    public var highBitrate: Bool
}

/// Recommended output resolution and profile for a Mac and a screen. The hardware gives a starting point;
/// what the GPU really sustained in past sessions (`measuredCeilingHeight`) lowers it when needed.
public enum VideoQualityAdvisor {
    public struct Recommendation: Equatable, Sendable {
        /// A fixed preset, or `.native` (the window's own pixels).
        public var output: OutputResolution
        public var profile: VideoQualityProfile
        /// Why (shown under the setting).
        public var reason: String
    }

    /// Presets offered on these screens: not larger than the biggest panel, 16:9 always (the picture's own
    /// shape), 16:10 only when a connected panel is 16:10-like.
    public static func availablePresets(displays: [DisplayInfo]) -> [OutputResolution] {
        let maxW = displays.map(\.panelWidth).max() ?? 1920
        let maxH = displays.map(\.panelHeight).max() ?? 1080
        let tenLike = displays.contains { $0.isSixteenByTenLike }
        return OutputResolution.presets.filter { preset in
            guard let size = preset.size else { return false }
            if preset.isSixteenByTen && !tenLike { return false }
            return size.width <= maxW && size.height <= maxH
        }
    }

    /// Presets the user can pick. With an upscaler, up to 4K on any screen: the picture is computed at that size, then
    /// reduced to the screen's.
    public static func selectablePresets(displays: [DisplayInfo], upscales: Bool) -> [OutputResolution] {
        let fitting = availablePresets(displays: displays)
        guard upscales else { return fitting }
        return OutputResolution.presets.filter { fitting.contains($0) || !$0.isSixteenByTen }
    }

    /// Largest available preset whose height is at most `height`.
    static func largestPreset(atMost height: Int, in presets: [OutputResolution]) -> OutputResolution? {
        presets.filter { ($0.size?.height ?? .max) <= height }.last
    }

    public static func recommendation(for caps: MacVideoCapabilities, display: DisplayInfo,
                                      measuredCeilingHeight: Int = 0) -> Recommendation {
        let presets = availablePresets(displays: [display])
        let gen = caps.chipGeneration
        var targetHeight: Int
        var profile: VideoQualityProfile
        var why: String
        if caps.isIntel {
            // Not measured: light settings to start with. (The Performance profile shows one step lower: 1080p.)
            targetHeight = 1440
            if caps.hasDedicatedGPU {
                profile = .balanced
                why = L("Mac Intel avec carte graphique dédiée : 1440p, profil Équilibré.")
            } else {
                profile = .performance
                why = L("Mac Intel : réglages légers pour une image fluide.")
            }
        } else if caps.isMacBookAir {
            if gen > 0 && gen <= 2 {
                targetHeight = 1080; profile = .balanced
                why = L("MacBook Air M1/M2 : 1080p, GPU sans ventilateur.")
            } else {
                targetHeight = 1600; profile = .highQuality
                why = L("MacBook Air M3 ou plus récent : 1440p/1600p.")
            }
        } else if caps.isMacBookPro || caps.isProClass || caps.gpuCores >= 14 {
            targetHeight = .max; profile = .highQuality
            why = L("GPU %ld cœurs : résolution native de l'écran.", caps.gpuCores)
        } else if caps.gpuCores >= 10 {
            targetHeight = 1440; profile = .highQuality
            why = L("GPU %ld cœurs : 1440p.", caps.gpuCores)
        } else {
            targetHeight = 1080; profile = .balanced
            why = caps.gpuCores > 0 ? L("GPU %ld cœurs : 1080p.", caps.gpuCores) : L("GPU non identifié : 1080p par prudence.")
        }
        if caps.memoryGB > 0 && caps.memoryGB <= 8 && targetHeight > 1440 {
            targetHeight = 1440
            why += " " + L("8 Go de mémoire : 1440p au plus.")
        }
        if measuredCeilingHeight > 0 && measuredCeilingHeight < targetHeight {
            targetHeight = measuredCeilingHeight
            why += " " + L("Abaissée d'après les mesures : le GPU n'a pas tenu au-delà de %@p.", String(measuredCeilingHeight))
        }
        // Native only when the screen itself is within the target (otherwise the largest preset that is).
        let output: OutputResolution
        if targetHeight == .max || display.panelHeight <= targetHeight {
            output = .native
        } else if let preset = largestPreset(atMost: targetHeight, in: presets) {
            output = preset
        } else {
            output = presets.first ?? .p1080
        }
        return Recommendation(output: output, profile: profile, reason: why)
    }

    /// Output box (width, height) for the presenter: (0, 0) = the window's pixels.
    public static func box(for output: OutputResolution, recommended: OutputResolution) -> (Int, Int) {
        let resolved = output == .automatic ? recommended : output
        guard let size = resolved.size else { return (0, 0) }
        return size
    }

    /// The automatic output never goes below this after an overload: a smaller picture would throw away
    /// detail of a 1080p stream while saving almost no GPU time.
    public static let lowestMeasuredHeight = 1080

    /// The preset one step below `output` (for the Performance profile and the overload fallback).
    public static func stepDown(from output: OutputResolution, display: DisplayInfo) -> OutputResolution {
        let presets = availablePresets(displays: [display]).filter { !$0.isSixteenByTen }
        // Compare 16:9 picture heights: 2560×1600 shows a 1440-high picture, native the window's pixels.
        let height = output.pictureSize?.height ?? min(display.backingHeight, display.backingWidth * 9 / 16)
        return presets.last { ($0.size?.height ?? 0) < height } ?? .p720
    }
}

/// Lowers the automatic output resolution during a session when the GPU cannot keep up: GPU time of a whole
/// frame above 80 % of the refresh period while at least a tenth of the pictures are dropped, for 3 s in a row.
/// (A few are always dropped by the jitter buffer, mostly generated ones: they say nothing about the GPU.)
/// It never raises it mid-session (no oscillation); a lower result is remembered for a while
/// (`StoredPreferences.rememberOutputCeiling`).
public struct OutputResolutionGovernor: Sendable {
    public private(set) var overloadedTime: Double = 0
    private var lastDropped = -1

    public init() {}

    /// Returns true when the resolution should step down now.
    public mutating func update(processedGPUMs: Double, refreshPeriodMs: Double, droppedFrames: Int, interval: Double) -> Bool {
        let newDrops = lastDropped < 0 ? 0 : max(0, droppedFrames - lastDropped)
        lastDropped = droppedFrames
        let heavy = refreshPeriodMs > 0 && processedGPUMs > refreshPeriodMs * 0.8
        let refreshes = refreshPeriodMs > 0 ? interval * 1000 / refreshPeriodMs : 0
        if heavy && newDrops > 0 && Double(newDrops) >= refreshes * 0.1 {
            overloadedTime += interval
        } else {
            overloadedTime = 0
        }
        if overloadedTime >= 3 {
            overloadedTime = 0
            return true
        }
        return false
    }

    public mutating func reset() {
        overloadedTime = 0
        lastDropped = -1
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
        /// Core Audio UID of the microphone sent to the console ("" = the macOS default input).
        public var microphoneDeviceUID: String = ""
        /// Gain applied to the microphone before encoding (1 = unchanged).
        public var microphoneGain: Float = 1.0
        /// Headphone crossfeed: a little of each channel, low-passed, mixed into the other (stereo only).
        public var headphoneCrossfeed: Bool = false
        /// Display-only accessibility filters (final Metal draw).
        public var colorVisionFilter: ColorVisionFilter = .off
        public var highContrastDisplay: Bool = false
        /// Quick connection test (≈ 2 s, console round trips) before each local game, with a suggestion.
        public var testConnectionBeforePlay: Bool = false
        /// Networks already tested before a game (hashes from `NetworkFingerprint`, newest first): the test
        /// runs by itself, and asks before changing anything, only on a network not in this list.
        public var testedNetworks: [String] = []
        /// Load the control profile linked to the game reported by the console.
        public var autoSwitchControlProfileByGame: Bool = true
        /// Show DualStream and the game being played on the user's Discord profile (needs the Discord app).
        public var discordPresenceEnabled: Bool = true
        /// Game → control profile links made by the user.
        public var gameControlProfileLinks: [GameControlProfileLink] = []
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
        /// Names the user gave their consoles, by `ConsoleCardModel.nameKey` (MAC, or address without one).
        public var consoleNames: [String: String] = [:]
        /// Account ID typed in "Autre compte PSN" when pairing a console that is not on the user's account,
        /// by console MAC (hex), so it can be corrected later.
        public var pairingAccountIDs: [String: String] = [:]
        /// Keep the stats bar visible instead of auto-hiding the HUD.
        public var keepHUDVisible: Bool = false
        /// Folder for screenshots; nil means ~/Pictures/DualStream.
        public var screenshotFolderPath: String? = nil
        /// Keyboard shortcut that takes a screenshot during a stream.
        public var screenshotShortcut: CaptureShortcut = .default
        /// Controller icon in the menu bar; with it, closing the windows leaves the Dock.
        public var showMenuBarIcon: Bool = true
        /// Takes the echo, the fan and the keyboard out of the microphone.
        public var cleansVoice: Bool = true
        /// What is done when the headphones go away during a game.
        public var headphoneLoss: HeadphoneLoss = .nothing
        /// Lightens the picture while the Mac is unplugged with 20 % of charge or less.
        public var batterySaver: Bool = true
        /// Lightens the picture while the Mac is hot.
        public var heatSaver: Bool = true
        /// Buttons of the panel over the game, and where it opens.
        public var streamBar = StreamBar()
        /// Keeps the last 30 seconds of the game in memory, ready to be saved.
        public var keepReplay: Bool = false
        /// Adds the microphone to the videos, while it is on in the game.
        public var recordVoice: Bool = false
        /// Known games (GTA VI, Call of Duty, Les Sims 4) bring their own picture settings.
        public var autoPictureByGame: Bool = true
        /// Takes the game up again after a network cut.
        public var autoReconnect: Bool = true
        var pictureBeforeGame: PictureBeforeGame? = nil
        /// PlayStation account ids of the friends whose games are announced. Never in a saved configuration or a backup.
        var friendAlertIDs: Set<String> = []

        /// FPS requested from the console (the stream itself).
        public var streamFrameRate: DSFrameRatePreset = .fps60
        /// Image enhancement applied on the Mac.
        public var upscaler: VideoUpscaler = .off
        public var frameGeneration: FrameGenerationMode = .off
        /// DualStream Motion Predict (beta): how far the motion is extended.
        public var framePredictionLevel: FramePredictionLevel = .adaptive
        /// FPS shown on screen (0 = maximum of the screen). Above the stream FPS, frame generation fills the gap.
        public var targetDisplayFPS: Int = 0
        public var upscalerSharpness: Float = 0.8
        public var upscalerDetail: Float = 0.5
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
        public var selectedAppIcon: Int = AppIconStyle.defaultStyle.rawValue

        /// Image-quality profile (new installs: the one recommended for this Mac; existing installs keep their own settings).
        public var videoQualityProfile: VideoQualityProfile = .automatic
        public var fsrLevel: FSRQualityLevel = .automatic
        public var artifactReduction: ArtifactReductionLevel = .off
        public var denoise: DenoiseLevel = .off
        public var temporalDenoise: Bool = false
        /// Local render resolution (never the stream's: the console encodes 1080p at most).
        public var outputResolution: OutputResolution = .automatic
        /// Highest output height the GPU sustained when the automatic resolution had to step down (0 = never).
        public private(set) var measuredOutputCeiling: Int = 0
        /// When that limit was found, and how many times one was: it is tried again after a delay that doubles.
        public private(set) var measuredOutputCeilingDate: Date?
        public private(set) var measuredOutputCeilingCount: Int = 0

        /// When the automatic resolution will be tried again above the limit (nil = no limit).
        public var outputCeilingRetryDate: Date? {
            guard measuredOutputCeiling > 0, let date = measuredOutputCeilingDate else { return nil }
            let days = min(30, 1 << min(5, max(0, measuredOutputCeilingCount - 1)))
            return date.addingTimeInterval(Double(days) * 86_400)
        }

        /// The GPU could not keep up above `height`. A second step down in the same spell is not a new failure.
        /// `lasting` false (battery nearly empty): only for this stream. Without a date, the next one lifts it.
        public mutating func rememberOutputCeiling(_ height: Int, now: Date = Date(), lasting: Bool = true) {
            guard lasting else {
                measuredOutputCeiling = height
                measuredOutputCeilingDate = nil
                return
            }
            if measuredOutputCeiling == 0 { measuredOutputCeilingCount += 1 }
            measuredOutputCeiling = height
            measuredOutputCeilingDate = now
        }

        /// Before a stream: lifts a limit whose time has come. The GPU was perhaps busy with something else.
        /// Returns true when it did. A date in the future (clock set back) does not keep the limit for ever.
        @discardableResult
        public mutating func liftExpiredOutputCeiling(now: Date = Date()) -> Bool {
            guard measuredOutputCeiling > 0 else { return false }
            if let date = measuredOutputCeilingDate, let retry = outputCeilingRetryDate, date <= now, now < retry { return false }
            measuredOutputCeiling = 0
            measuredOutputCeilingDate = nil
            return true
        }

        /// "Oublier cette mesure".
        public mutating func forgetOutputCeiling() {
            measuredOutputCeiling = 0
            measuredOutputCeilingDate = nil
            measuredOutputCeilingCount = 0
        }
        /// Custom output height of older versions (read once to migrate to the closest preset).
        public var customOutputHeight: Int = 1440
        /// Automatic quality asks the PS5 for HDR10 when the screen can show HDR (EDR).
        public var autoHDR: Bool = false
        /// Detailed video diagnostics overlay during the stream.
        public var showVideoDiagnostics: Bool = false
        /// The automatic output resolution may be lowered during a session when the GPU cannot keep up.
        public var allowOutputStepDown: Bool = true
        /// With "Latence minimale": use it on Ethernet only; on Wi-Fi, keep the stronger jitter buffer
        /// (measured in simulation: ~40 % fewer repeated frames for ~9 ms more delay).
        public var pacingFollowsNetwork: Bool = true
        /// Bitrate asked of the console, in kbps (0 = automatic, from the connection and the quality profile).
        public var ps5BitrateKbps: Int = 0
        public var ps4BitrateKbps: Int = 0
        nonisolated public static let ps5BitrateChoices = [6_000, 8_000, 10_000, 12_000, 15_000, 18_000, 20_000, 22_000, 25_000, 30_000, 35_000, 40_000, 45_000, 50_000]
        nonisolated public static let ps4BitrateChoices = [4_000, 6_000, 8_000, 10_000, 12_000, 15_000, 18_000, 20_000, 22_000, 25_000, 30_000]
        /// Connection type, kept current by AppState (read when the presenter settings are built).
        nonisolated(unsafe) public static var networkIsWired = false
        /// Settings window shows the technical options.
        public var advancedSettings: Bool = false
        /// Configurations saved by the user (values only: no consoles, account or tokens).
        public var savedConfigurations: [SavedConfiguration] = []
        /// The configuration before the last one-click change, for "Revenir à la configuration précédente".
        public var previousConfiguration: Data? = nil
        /// Hand-made video settings, kept when a card of "Image et fluidité" replaces them.
        public var customPicture: Data? = nil
        /// Game last picked in "Image et fluidité" (PictureGame.id), nil after picking a card.
        public var pictureGameID: String? = nil

        /// Options actually applied: from the profile, or the custom fields.
        public var resolvedQuality: ResolvedVideoQuality {
            // Profiles follow the offline measurements (VIDEO_QUALITY.fr.md): FSR 1 gave the most faithful
            // enlargement; MetalFX spatial comes close behind (it stays a manual choice); the spatial denoise showed no
            // gain on our test clip, so it stays manual too.
            switch activeQualityProfile {
            case .automatic, .custom:
                return ResolvedVideoQuality(upscaler: upscaler, fsrLevel: fsrLevel, sharpness: upscalerSharpness, detail: upscaler == .off ? 0 : upscalerDetail,
                                            artifactReduction: artifactReduction, denoise: denoise,
                                            temporalDenoise: temporalDenoise, highBitrate: false)
            case .performance:
                return ResolvedVideoQuality(upscaler: .off, fsrLevel: .automatic, sharpness: 0.3, detail: 0,
                                            artifactReduction: .off, denoise: .off, temporalDenoise: false, highBitrate: false)
            case .balanced:
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .automatic, sharpness: 0.3, detail: 0.3,
                                            artifactReduction: .off, denoise: .off, temporalDenoise: false, highBitrate: false)
            case .highQuality:
                // No artifact reduction: +1.05 ms per 1080p frame on an M3 for no measured gain (December 2026).
                return ResolvedVideoQuality(upscaler: .fsr1, fsrLevel: .automatic, sharpness: 0.5, detail: 0.5,
                                            artifactReduction: .off, denoise: .off, temporalDenoise: false, highBitrate: false)
            case .maximumQuality:
                // The network costs about 30 ms of delay (measured on screen, M3): only where quality was asked for. The artifact reduction
                // serves when MetalFX replaces it (frame generation, older macOS).
                return ResolvedVideoQuality(upscaler: .appleNeural, fsrLevel: .automatic, sharpness: 0.2, detail: 0.2,
                                            artifactReduction: .low, denoise: .off, temporalDenoise: false, highBitrate: true)
            }
        }

        /// The profile whose values apply: "Automatique" resolves to the recommended profile.
        public var activeQualityProfile: VideoQualityProfile {
            videoQualityProfile == .automatic ? recommendation.profile : videoQualityProfile
        }

        /// Recommendation for this Mac and the current screen.
        public var recommendation: VideoQualityAdvisor.Recommendation {
            VideoQualityAdvisor.recommendation(for: .current, display: DisplayInfo.primary, measuredCeilingHeight: measuredOutputCeiling)
        }

        /// Output resolution actually used: the automatic choice resolved (Performance: one step lower).
        public var effectiveOutputResolution: OutputResolution {
            guard outputResolution == .automatic else { return outputResolution }
            let rec = recommendation.output
            if activeQualityProfile == .performance {
                // One step below what this Mac is expected to hold. A measured limit was already reached by
                // this profile: lowering it once more at every launch would never stop.
                let expected = VideoQualityAdvisor.recommendation(for: .current, display: DisplayInfo.primary).output
                let lower = VideoQualityAdvisor.stepDown(from: expected, display: DisplayInfo.primary)
                let lowerHeight = lower.pictureSize?.height ?? .max
                // Never below the 1080p stream either (Mac recommended for 1080p): 720p would only lose detail.
                if lowerHeight < VideoQualityAdvisor.lowestMeasuredHeight { return rec }
                return measuredOutputCeiling > 0 && measuredOutputCeiling < lowerHeight ? rec : lower
            }
            return rec
        }

        /// Output box (width, height) in pixels; (0, 0) = the window's pixels.
        public var outputBox: (Int, Int) {
            VideoQualityAdvisor.box(for: effectiveOutputResolution, recommended: effectiveOutputResolution)
        }

        /// "Latence minimale" as actually applied: on Wi-Fi it gives way to the stronger jitter buffer
        /// when the pacing follows the network.
        public var usesLowLatencyPacing: Bool {
            lowLatencyMode && (!pacingFollowsNetwork || Self.networkIsWired)
        }

        public var frameEnhancement: FrameEnhancementSettings {
            let q = resolvedQuality
            var settings = FrameEnhancementSettings(upscaler: q.upscaler, frameGeneration: frameGeneration, targetDisplayFPS: targetDisplayFPS, sharpness: q.sharpness, strongPacing: strongFramePacing)
            settings.fsrLevel = q.fsrLevel
            settings.detail = q.detail
            // Every enlargement: a staircase gets larger with the picture.
            settings.edges = q.upscaler == .off ? 0 : 1
            settings.supersamples = outputResolution.size != nil
            settings.predictionLevel = framePredictionLevel
            settings.artifactReduction = q.artifactReduction
            settings.denoise = q.denoise
            settings.temporalDenoise = q.temporalDenoise
            settings.accessibility = DisplayAccessibility(colorFilter: colorVisionFilter, highContrast: highContrastDisplay)
            let box = outputBox
            settings.outputWidth = box.0
            settings.outputHeight = box.1
            if usesLowLatencyPacing {
                // Frame generation stays available (useful on 120 Hz screens); only the jitter
                // buffer is kept small.
                settings.strongPacing = false
                settings.lowLatency = true
            }
            return settings
        }

        public var psnCredentials: DSPSNCredentials? = nil
        /// Online ID and avatar of the signed-in account (display only, refreshed from Sony).
        public var psnProfile: DSPSNProfile? = nil
        public var manualPSNAccountIDBase64: String = ""

        public var keyMap: [UInt16: String] = SettingsStore.defaultKeyMap
        /// Controller remapping: physical button action → PlayStation action. Missing entries keep their own action.
        public var controllerMap: [String: String] = [:]
        /// Keyboard / mouse profiles (bindings, mouse and stick settings). Built-ins always present.
        public var controlProfiles: [ControlProfile] = ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap)
        public var activeControlProfileID: UUID = ControlProfile.standard(from: [:]).id

        public var activeControlProfile: ControlProfile {
            get { controlProfiles.first { $0.id == activeControlProfileID } ?? controlProfiles.first ?? ControlProfile.standard(from: keyMap) }
            set {
                if let i = controlProfiles.firstIndex(where: { $0.id == newValue.id }) {
                    controlProfiles[i] = newValue
                } else {
                    controlProfiles.append(newValue)
                }
                activeControlProfileID = newValue.id
            }
        }

        /// Adds any built-in profile missing from `profiles` (e.g. "GTA 6" for users of an older version).
        static func ensuringBuiltIns(_ profiles: [ControlProfile], keyMap: [UInt16: String]) -> [ControlProfile] {
            var out = profiles
            for builtIn in ControlProfile.builtIns(standardKeyMap: keyMap) where !out.contains(where: { $0.kind == builtIn.kind && $0.kind != .user }) {
                out.append(builtIn)
            }
            let order: [ControlProfileKind] = [.standard, .keyboardMouse, .fps, .gta6, .custom, .user]
            return out.enumerated().sorted {
                let a = order.firstIndex(of: $0.element.kind) ?? 9, b = order.firstIndex(of: $1.element.kind) ?? 9
                return a == b ? $0.offset < $1.offset : a < b
            }.map(\.element)
        }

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
            self.discordPresenceEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .discordPresenceEnabled)) ?? true
            self.autoDowngradeBitrate = (try? c.decodeIfPresent(Bool.self, forKey: .autoDowngradeBitrate)) ?? false
            self.requestIDROnFECFailure = (try? c.decodeIfPresent(Bool.self, forKey: .requestIDROnFECFailure)) ?? true
            self.verboseLogging = (try? c.decodeIfPresent(Bool.self, forKey: .verboseLogging)) ?? false
            self.useAutomaticQuality = (try? c.decodeIfPresent(Bool.self, forKey: .useAutomaticQuality)) ?? true
            self.lastConsoleMAC = try? c.decodeIfPresent(Data.self, forKey: .lastConsoleMAC)
            self.consoleNames = (try? c.decodeIfPresent([String: String].self, forKey: .consoleNames)) ?? [:]
            self.pairingAccountIDs = (try? c.decodeIfPresent([String: String].self, forKey: .pairingAccountIDs)) ?? [:]
            self.keepHUDVisible = (try? c.decodeIfPresent(Bool.self, forKey: .keepHUDVisible)) ?? false
            self.screenshotFolderPath = try? c.decodeIfPresent(String.self, forKey: .screenshotFolderPath)
            self.screenshotShortcut = (try? c.decodeIfPresent(CaptureShortcut.self, forKey: .screenshotShortcut)) ?? .default
            self.showMenuBarIcon = (try? c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon)) ?? true
            self.cleansVoice = (try? c.decodeIfPresent(Bool.self, forKey: .cleansVoice)) ?? true
            self.headphoneLoss = (try? c.decodeIfPresent(HeadphoneLoss.self, forKey: .headphoneLoss)) ?? .nothing
            self.batterySaver = (try? c.decodeIfPresent(Bool.self, forKey: .batterySaver)) ?? true
            self.heatSaver = (try? c.decodeIfPresent(Bool.self, forKey: .heatSaver)) ?? true
            self.streamBar = (try? c.decodeIfPresent(StreamBar.self, forKey: .streamBar)) ?? StreamBar()
            self.recordVoice = (try? c.decodeIfPresent(Bool.self, forKey: .recordVoice)) ?? false
            self.autoReconnect = (try? c.decodeIfPresent(Bool.self, forKey: .autoReconnect)) ?? true
            self.autoPictureByGame = (try? c.decodeIfPresent(Bool.self, forKey: .autoPictureByGame)) ?? true
            self.pictureBeforeGame = try? c.decodeIfPresent(PictureBeforeGame.self, forKey: .pictureBeforeGame)
            self.friendAlertIDs = (try? c.decodeIfPresent(Set<String>.self, forKey: .friendAlertIDs)) ?? []
            self.keepReplay = (try? c.decodeIfPresent(Bool.self, forKey: .keepReplay)) ?? false
            self.streamFrameRate = (try? c.decodeIfPresent(DSFrameRatePreset.self, forKey: .streamFrameRate)) ?? .fps60
            self.upscaler = (try? c.decodeIfPresent(VideoUpscaler.self, forKey: .upscaler)) ?? .off
            self.frameGeneration = (try? c.decodeIfPresent(FrameGenerationMode.self, forKey: .frameGeneration)) ?? .off
            self.framePredictionLevel = (try? c.decodeIfPresent(FramePredictionLevel.self, forKey: .framePredictionLevel)) ?? .adaptive
            self.targetDisplayFPS = (try? c.decodeIfPresent(Int.self, forKey: .targetDisplayFPS)) ?? 0
            self.upscalerSharpness = (try? c.decodeIfPresent(Float.self, forKey: .upscalerSharpness)) ?? 0.8
            self.upscalerDetail = (try? c.decodeIfPresent(Float.self, forKey: .upscalerDetail)) ?? 0.5
            self.strongFramePacing = (try? c.decodeIfPresent(Bool.self, forKey: .strongFramePacing)) ?? true
            self.openHomeOnConnect = (try? c.decodeIfPresent(Bool.self, forKey: .openHomeOnConnect)) ?? true
            self.psnCredentials = try? c.decodeIfPresent(DSPSNCredentials.self, forKey: .psnCredentials)
            self.psnProfile = try? c.decodeIfPresent(DSPSNProfile.self, forKey: .psnProfile)
            self.manualPSNAccountIDBase64 = (try? c.decodeIfPresent(String.self, forKey: .manualPSNAccountIDBase64)) ?? ""
            self.keyMap = (try? c.decodeIfPresent([UInt16: String].self, forKey: .keyMap)) ?? SettingsStore.defaultKeyMap
            self.controllerMap = (try? c.decodeIfPresent([String: String].self, forKey: .controllerMap)) ?? [:]
            // Older versions: the user's own keys become the "Par défaut" and "Personnalisé" profiles.
            let storedProfiles = (try? c.decodeIfPresent([ControlProfile].self, forKey: .controlProfiles)) ?? []
            self.controlProfiles = Self.ensuringBuiltIns(storedProfiles, keyMap: keyMap)
            let activeID = try? c.decodeIfPresent(UUID.self, forKey: .activeControlProfileID)
            self.activeControlProfileID = activeID.flatMap { id in controlProfiles.contains { $0.id == id } ? id : nil }
                ?? ControlProfile.standard(from: [:]).id
            self.lowLatencyMode = (try? c.decodeIfPresent(Bool.self, forKey: .lowLatencyMode)) ?? true
            self.autoSuppressAWDL = (try? c.decodeIfPresent(Bool.self, forKey: .autoSuppressAWDL)) ?? true
            self.freeboxAppToken = try? c.decodeIfPresent(String.self, forKey: .freeboxAppToken)
            self.customLightBarColor = try? c.decodeIfPresent(LightBarColor.self, forKey: .customLightBarColor)
            // The old "Violet" preset now uses the macOS purple, like the Xbox preview.
            if customLightBarColor == LightBarColor(r: 150, g: 0, b: 255) {
                customLightBarColor = LightBarColor(r: 165, g: 80, b: 167)
            }
            self.selectedAppIcon = AppIconStyle.resolved((try? c.decodeIfPresent(Int.self, forKey: .selectedAppIcon)) ?? 0).rawValue
            // Missing key = settings saved by an older version: keep the user's own choices.
            self.videoQualityProfile = (try? c.decodeIfPresent(VideoQualityProfile.self, forKey: .videoQualityProfile)) ?? .custom
            self.fsrLevel = (try? c.decodeIfPresent(FSRQualityLevel.self, forKey: .fsrLevel)) ?? .automatic
            self.artifactReduction = (try? c.decodeIfPresent(ArtifactReductionLevel.self, forKey: .artifactReduction)) ?? .off
            self.denoise = (try? c.decodeIfPresent(DenoiseLevel.self, forKey: .denoise)) ?? .off
            self.temporalDenoise = (try? c.decodeIfPresent(Bool.self, forKey: .temporalDenoise)) ?? false
            // Older versions could go down to 720p, below the stream itself: such a limit is forgotten.
            let ceiling = (try? c.decodeIfPresent(Int.self, forKey: .measuredOutputCeiling)) ?? 0
            // A limit without a date comes from a version that kept it for ever and could find it by mistake
            // (display stall, pictures dropped for another reason): forgotten too.
            if ceiling >= VideoQualityAdvisor.lowestMeasuredHeight,
               let date = try? c.decodeIfPresent(Date.self, forKey: .measuredOutputCeilingDate) {
                self.measuredOutputCeiling = ceiling
                self.measuredOutputCeilingDate = date
            }
            self.measuredOutputCeilingCount = max(0, (try? c.decodeIfPresent(Int.self, forKey: .measuredOutputCeilingCount)) ?? 0)
            // Older versions: "custom" height → the closest preset not above it.
            let rawOutput = (try? c.decodeIfPresent(String.self, forKey: .outputResolution)) ?? "native"
            if let res = OutputResolution(rawValue: rawOutput) {
                self.outputResolution = res
            } else {
                let height = (try? c.decodeIfPresent(Int.self, forKey: .customOutputHeight)) ?? 1440
                self.outputResolution = OutputResolution.presets.filter { !$0.isSixteenByTen && ($0.size?.height ?? 0) <= height }.last ?? .p720
            }
            self.autoHDR = (try? c.decodeIfPresent(Bool.self, forKey: .autoHDR)) ?? false
            self.showVideoDiagnostics = (try? c.decodeIfPresent(Bool.self, forKey: .showVideoDiagnostics)) ?? false
            self.allowOutputStepDown = (try? c.decodeIfPresent(Bool.self, forKey: .allowOutputStepDown)) ?? true
            self.pacingFollowsNetwork = (try? c.decodeIfPresent(Bool.self, forKey: .pacingFollowsNetwork)) ?? true
            // Older versions kept the bitrate in the manual stream profiles: keep it for manual users.
            self.ps5BitrateKbps = (try? c.decodeIfPresent(Int.self, forKey: .ps5BitrateKbps))
                ?? (useAutomaticQuality ? 0 : Int(localPS5Profile.bitrateKbps))
            self.ps4BitrateKbps = (try? c.decodeIfPresent(Int.self, forKey: .ps4BitrateKbps))
                ?? (useAutomaticQuality ? 0 : Int(localPS4Profile.bitrateKbps))
            self.advancedSettings = (try? c.decodeIfPresent(Bool.self, forKey: .advancedSettings)) ?? false
            self.savedConfigurations = (try? c.decodeIfPresent([SavedConfiguration].self, forKey: .savedConfigurations)) ?? []
            self.previousConfiguration = try? c.decodeIfPresent(Data.self, forKey: .previousConfiguration)
            self.customPicture = try? c.decodeIfPresent(Data.self, forKey: .customPicture)
            self.pictureGameID = try? c.decodeIfPresent(String.self, forKey: .pictureGameID)
            self.microphoneDeviceUID = (try? c.decodeIfPresent(String.self, forKey: .microphoneDeviceUID)) ?? ""
            self.microphoneGain = max(0, min(4, (try? c.decodeIfPresent(Float.self, forKey: .microphoneGain)) ?? 1.0))
            self.headphoneCrossfeed = (try? c.decodeIfPresent(Bool.self, forKey: .headphoneCrossfeed)) ?? false
            self.colorVisionFilter = (try? c.decodeIfPresent(ColorVisionFilter.self, forKey: .colorVisionFilter)) ?? .off
            self.highContrastDisplay = (try? c.decodeIfPresent(Bool.self, forKey: .highContrastDisplay)) ?? false
            self.testConnectionBeforePlay = (try? c.decodeIfPresent(Bool.self, forKey: .testConnectionBeforePlay)) ?? false
            self.testedNetworks = (try? c.decodeIfPresent([String].self, forKey: .testedNetworks)) ?? []
            self.autoSwitchControlProfileByGame = (try? c.decodeIfPresent(Bool.self, forKey: .autoSwitchControlProfileByGame)) ?? true
            self.gameControlProfileLinks = (try? c.decodeIfPresent([GameControlProfileLink].self, forKey: .gameControlProfileLinks)) ?? []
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
    /// Folder of every DualStream settings file (owner-only).
    let directory: URL
    private let consolesVaultURL: URL
    private let consolesBackupURL: URL
    private let preferencesFileURL: URL
    private var pendingPersistWorkItem: DispatchWorkItem?
    private let useUserDefaults: Bool
    /// Disk writes run here, in order, off the main thread.
    private let ioQueue = DispatchQueue(label: "com.nadhir.dualstream.settings-io", qos: .utility)
    /// Last bytes handed to the disk: an unchanged file is not written again.
    /// DualStream had already been used before this launch.
    let hadSettings: Bool
    private var lastWrittenPrefs: Data?
    private var lastWrittenVault: Data?
    private nonisolated static let log = Logger(subsystem: "com.nadhir.dualstream", category: "settings")

    /// `directory` and `useUserDefaults: false` are for tests: settings stay in a scratch folder.
    public init(directory: URL? = nil, useUserDefaults: Bool = true) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = directory ?? appSupport.appendingPathComponent("DualStream", isDirectory: true)
        self.useUserDefaults = useUserDefaults
        self.supportDirectoryURL = dir
        self.directory = dir
        self.consolesVaultURL = dir.appendingPathComponent("consoles.json")
        self.consolesBackupURL = dir.appendingPathComponent("consoles.bak.json")
        self.preferencesFileURL = dir.appendingPathComponent("preferences.json")

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The files hold the PSN tokens and the consoles' pairing keys: owner-only, like freebox.token.
        Self.restrictToOwner(dir, directory: true)
        for url in [consolesVaultURL, consolesBackupURL, preferencesFileURL] { Self.restrictToOwner(url) }

        // 1. Load general preferences (Application Support first, UserDefaults fallback)
        var loaded: StoredPreferences
        if let fileData = try? Data(contentsOf: preferencesFileURL),
           let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: fileData) {
            loaded = decoded
        } else if useUserDefaults, let raw = UserDefaults.standard.data(forKey: storageKey),
                  let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: raw) {
            loaded = decoded
        } else {
            loaded = StoredPreferences()
        }
        hadSettings = FileManager.default.fileExists(atPath: preferencesFileURL.path) || (useUserDefaults && UserDefaults.standard.data(forKey: storageKey) != nil)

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
        // Loading writes the merged settings back: make sure that is on disk before anything reads it.
        ioQueue.sync {}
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

    /// Immediately writes any pending preference and console vault changes to disk (returns once written).
    public func flushPendingPersistence() {
        if let pending = pendingPersistWorkItem {
            pending.cancel()
            pendingPersistWorkItem = nil
        }
        persist()
        ioQueue.sync {}
    }

    /// Read/write for the user only (0600; 0700 for the folder). Atomic writes create a new file with the
    /// default 0644, so this runs after each write. Missing files are ignored.
    private nonisolated static func restrictToOwner(_ url: URL, directory: Bool = false) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.posixPermissions: directory ? 0o700 : 0o600], ofItemAtPath: url.path)
    }

    /// Encodes the settings on the main thread (a consistent snapshot) and writes whatever changed
    /// on `ioQueue`. Write failures are logged instead of being dropped silently.
    private func persist() {
        pendingPersistWorkItem = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        // 1. Preferences: Application Support file + UserDefaults mirror.
        do {
            let encodedPrefs = try encoder.encode(preferences)
            if encodedPrefs != lastWrittenPrefs {
                lastWrittenPrefs = encodedPrefs
                if useUserDefaults { UserDefaults.standard.set(encodedPrefs, forKey: storageKey) }
                let url = preferencesFileURL
                ioQueue.async {
                    do {
                        try encodedPrefs.write(to: url, options: .atomic)
                        Self.restrictToOwner(url)
                    } catch {
                        Self.log.error("preferences not saved: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        } catch {
            Self.log.error("preferences not encoded: \(error.localizedDescription, privacy: .public)")
        }

        // 2. Dedicated ConsolesVault with verified backup rotation (never poison backup with corrupt JSON).
        //    Only touched when the consoles or the account change, not on every preference change.
        let vault = ConsolesVault(
            pairedConsoles: preferences.pairedConsoles,
            manualEntries: preferences.manualEntries,
            psnCredentials: preferences.psnCredentials,
            manualPSNAccountIDBase64: preferences.manualPSNAccountIDBase64
        )
        do {
            let encodedVault = try encoder.encode(vault)
            guard encodedVault != lastWrittenVault else { return }
            lastWrittenVault = encodedVault
            let vaultURL = consolesVaultURL, backupURL = consolesBackupURL
            ioQueue.async {
                if let previous = try? Data(contentsOf: vaultURL),
                   !previous.isEmpty, previous != encodedVault,
                   (try? JSONDecoder().decode(ConsolesVault.self, from: previous)) != nil {
                    do {
                        try previous.write(to: backupURL, options: .atomic)
                        Self.restrictToOwner(backupURL)
                    } catch {
                        Self.log.error("consoles backup not saved: \(error.localizedDescription, privacy: .public)")
                    }
                }
                do {
                    try encodedVault.write(to: vaultURL, options: .atomic)
                    Self.restrictToOwner(vaultURL)
                } catch {
                    Self.log.error("consoles not saved: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            Self.log.error("consoles not encoded: \(error.localizedDescription, privacy: .public)")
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
            profile.bitrateKbps = Self.automaticProfile(isPS5: isPS5, wiredNetwork: wiredNetwork,
                                                        highBitrate: preferences.resolvedQuality.highBitrate).bitrateKbps
        }
        // Bitrate chosen by the user (Réseau › Débit), in automatic and manual stream modes alike.
        let chosen = isPS5 ? preferences.ps5BitrateKbps : preferences.ps4BitrateKbps
        if chosen > 0 { profile.bitrateKbps = UInt32(chosen) }
        profile.frameRate = preferences.lowLatencyMode ? .fps60 : preferences.streamFrameRate
        return profile
    }

    /// Height of the 16:9 picture on the main screen (or the chosen output resolution), in pixels.
    public func outputHeightForStream() -> Int {
        if let picture = preferences.effectiveOutputResolution.pictureSize { return picture.height }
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

    // MARK: - Configurations (recommendation, saved configurations, undo, resets)

    /// Copies the settings of `categories` from `source` into `target`. Consoles, PSN account, tokens and
    /// measurements are never copied.
    nonisolated public static func copySettings(_ categories: Set<SettingsCategory>, from source: StoredPreferences, into target: inout StoredPreferences) {
        for category in categories {
            switch category {
            case .general:
                target.startInFullscreen = source.startInFullscreen
                target.openHomeOnConnect = source.openHomeOnConnect
                target.preventMacSleepDuringStream = source.preventMacSleepDuringStream
                target.discordPresenceEnabled = source.discordPresenceEnabled
                target.showHUDStats = source.showHUDStats
                target.keepHUDVisible = source.keepHUDVisible
                target.selectedAppIcon = source.selectedAppIcon
                target.showMenuBarIcon = source.showMenuBarIcon
                target.screenshotFolderPath = source.screenshotFolderPath
                target.screenshotShortcut = source.screenshotShortcut
                target.batterySaver = source.batterySaver
                target.heatSaver = source.heatSaver
                target.streamBar = source.streamBar
                target.keepReplay = source.keepReplay
                target.recordVoice = source.recordVoice
                target.autoPictureByGame = source.autoPictureByGame
            case .video:
                target.useAutomaticQuality = source.useAutomaticQuality
                target.localPS5Profile = source.localPS5Profile
                target.localPS4Profile = source.localPS4Profile
                target.videoQualityProfile = source.videoQualityProfile
                target.outputResolution = source.outputResolution
                target.upscaler = source.upscaler
                target.fsrLevel = source.fsrLevel
                target.upscalerSharpness = source.upscalerSharpness
                target.upscalerDetail = source.upscalerDetail
                target.artifactReduction = source.artifactReduction
                target.denoise = source.denoise
                target.temporalDenoise = source.temporalDenoise
                target.autoHDR = source.autoHDR
                target.displayMode = source.displayMode
                target.colorVisionFilter = source.colorVisionFilter
                target.highContrastDisplay = source.highContrastDisplay
            case .performance:
                target.lowLatencyMode = source.lowLatencyMode
                target.strongFramePacing = source.strongFramePacing
                target.streamFrameRate = source.streamFrameRate
                target.targetDisplayFPS = source.targetDisplayFPS
                target.frameGeneration = source.frameGeneration
                target.framePredictionLevel = source.framePredictionLevel
                target.allowOutputStepDown = source.allowOutputStepDown
                target.pacingFollowsNetwork = source.pacingFollowsNetwork
            case .audio:
                target.audioVolume = source.audioVolume
                target.audioBufferFrames = source.audioBufferFrames
                target.enableMicrophone = source.enableMicrophone
                target.microphoneDeviceUID = source.microphoneDeviceUID
                target.microphoneGain = source.microphoneGain
                target.headphoneCrossfeed = source.headphoneCrossfeed
                target.headphoneLoss = source.headphoneLoss
                target.cleansVoice = source.cleansVoice
            case .network:
                target.autoSuppressAWDL = source.autoSuppressAWDL
                target.requestIDROnFECFailure = source.requestIDROnFECFailure
                target.autoReconnect = source.autoReconnect
                target.autoDowngradeBitrate = source.autoDowngradeBitrate
                target.ps5BitrateKbps = source.ps5BitrateKbps
                target.ps4BitrateKbps = source.ps4BitrateKbps
                target.testConnectionBeforePlay = source.testConnectionBeforePlay
            case .controller:
                target.enableDualSenseFeatures = source.enableDualSenseFeatures
                target.rumbleIntensity = source.rumbleIntensity
                target.customLightBarColor = source.customLightBarColor
                target.enableRemoteKeyboard = source.enableRemoteKeyboard
                target.keyMap = source.keyMap
                target.controllerMap = source.controllerMap
                target.controlProfiles = source.controlProfiles
                target.activeControlProfileID = source.activeControlProfileID
                target.autoSwitchControlProfileByGame = source.autoSwitchControlProfileByGame
                target.gameControlProfileLinks = source.gameControlProfileLinks
            case .advanced:
                target.verboseLogging = source.verboseLogging
                target.showVideoDiagnostics = source.showVideoDiagnostics
            }
        }
    }

    /// Setting values only, without anything personal (consoles, account, tokens, last console).
    nonisolated static func scrubbed(_ p: StoredPreferences) -> StoredPreferences {
        var values = StoredPreferences()
        copySettings(Set(SettingsCategory.allCases), from: p, into: &values)
        values.savedConfigurations = []
        values.previousConfiguration = nil
        values.customPicture = nil
        return values
    }

    private func encodeValues(_ p: StoredPreferences) -> Data? {
        try? JSONEncoder().encode(Self.scrubbed(p))
    }

    private func decodeValues(_ data: Data) -> StoredPreferences? {
        try? JSONDecoder().decode(StoredPreferences.self, from: data)
    }

    /// Applies a one-click change, keeping the current values for "Revenir à la configuration précédente".
    public func applyConfigurationChange(_ change: (inout StoredPreferences) -> Void) {
        var p = preferences
        let before = encodeValues(p)
        change(&p)
        p.previousConfiguration = before
        preferences = p
    }

    public var canRestorePreviousConfiguration: Bool { preferences.previousConfiguration != nil }

    /// Swaps back to the configuration before the last one-click change (and makes the current one the "previous").
    public func restorePreviousConfiguration() {
        guard let data = preferences.previousConfiguration, let old = decodeValues(data) else { return }
        applyConfigurationChange { p in
            Self.copySettings(Set(SettingsCategory.allCases), from: old, into: &p)
        }
    }

    /// Applies a connection-test suggestion (undoable with "Revenir à la configuration précédente").
    /// The bitrate always applies; a lower resolution switches the stream to manual for that console type;
    /// 30 FPS turns off "Latence minimale", which forces 60.
    /// Remembers that the network `fingerprint` was tested (kept for the 64 most recent networks).
    public func markNetworkTested(_ fingerprint: String) {
        var list = preferences.testedNetworks.filter { $0 != fingerprint }
        list.insert(fingerprint, at: 0)
        if list.count > 64 { list.removeLast(list.count - 64) }
        guard list != preferences.testedNetworks else { return }
        preferences.testedNetworks = list
    }

    public func applyStreamRecommendation(_ rec: StreamRecommendation, isPS5: Bool, wiredNetwork: Bool) {
        let current = effectiveVideoProfile(isPS5: isPS5, wiredNetwork: wiredNetwork)
        applyConfigurationChange { p in
            if isPS5 { p.ps5BitrateKbps = rec.bitrateKbps } else { p.ps4BitrateKbps = rec.bitrateKbps }
            if rec.resolution.rawValue < current.resolution.rawValue {
                if p.useAutomaticQuality {
                    // Manual mode starts from what automatic mode was asking for.
                    p.localPS5Profile.codec = Self.automaticProfile(isPS5: true, wiredNetwork: wiredNetwork).codec
                    p.localPS4Profile.codec = Self.automaticProfile(isPS5: false, wiredNetwork: wiredNetwork).codec
                    p.useAutomaticQuality = false
                }
                if isPS5 { p.localPS5Profile.resolution = rec.resolution } else { p.localPS4Profile.resolution = rec.resolution }
            }
            if rec.frameRate == .fps30 {
                p.lowLatencyMode = false
                p.streamFrameRate = .fps30
            }
        }
    }

    /// Recommended configuration for this Mac: automatic quality, automatic profile and output, automatic performance.
    public func applyRecommendedConfiguration() {
        applyConfigurationChange { Self.applyRecommended(to: &$0) }
    }

    nonisolated static func applyRecommended(to p: inout StoredPreferences) {
        p.useAutomaticQuality = true
        p.videoQualityProfile = .automatic
        p.outputResolution = .automatic
        PerformancePriority.automatic.apply(to: &p)
        p.targetDisplayFPS = 0
        p.frameGeneration = .off
    }

    public var pictureChoice: PictureChoice? { PictureChoice.matching(preferences) }

    /// Hand-made settings are kept aside, so "Personnalisé" can bring them back.
    public func choosePicture(_ choice: PictureChoice, game: PictureGame? = nil) {
        let custom = pictureChoice == nil ? encodeValues(preferences) : preferences.customPicture
        applyConfigurationChange { p in
            choice.apply(to: &p)
            p.customPicture = custom
            p.pictureGameID = game?.id
            p.pictureBeforeGame = nil // chosen by hand: nothing to go back to
        }
    }

    /// The picked game, as long as the settings are still the ones it chose.
    public var pictureGame: PictureGame? {
        let choice = pictureChoice
        // Without a card of its own, this choice always shows on its game.
        if choice == .thirtyFPS { return PictureGame.all.first { $0.choice == .thirtyFPS } }
        return PictureGame.all.first { $0.id == preferences.pictureGameID && $0.choice == choice }
    }

    public var hasCustomPicture: Bool { pictureChoice == nil || preferences.customPicture != nil }

    public func restoreCustomPicture() {
        guard pictureChoice != nil, let data = preferences.customPicture, let old = decodeValues(data) else { return }
        applyConfigurationChange { p in
            p.pictureBeforeGame = nil
            let colors = p.colorVisionFilter, contrast = p.highContrastDisplay
            Self.copySettings([.video, .performance], from: old, into: &p)
            // Accessibility is set on the same page, apart from the cards.
            p.colorVisionFilter = colors
            p.highContrastDisplay = contrast
        }
    }

    /// True when the settings already match the recommended configuration.
    public var isRecommendedConfiguration: Bool {
        let p = preferences
        return p.useAutomaticQuality && p.videoQualityProfile == .automatic && p.outputResolution == .automatic
            && PerformancePriority.matching(p) == .automatic && p.targetDisplayFPS == 0 && p.frameGeneration == .off
    }

    /// Default values for `categories` (everything else, consoles and account included, is kept).
    public func restoreDefaults(_ categories: Set<SettingsCategory>) {
        applyConfigurationChange { p in
            Self.copySettings(categories, from: StoredPreferences(), into: &p)
        }
    }

    public func setPerformancePriority(_ priority: PerformancePriority) {
        var p = preferences
        priority.apply(to: &p)
        preferences = p
    }

    /// One answer of the advanced page "Image et fluidité", saved in a single change.
    public func answerPictureQuestion(_ change: (inout StoredPreferences) -> Void) {
        var p = preferences
        change(&p)
        preferences = p
    }

    public var performancePriority: PerformancePriority? { PerformancePriority.matching(preferences) }

    public var activeGameProfile: GameProfile? { GameProfile.active(in: preferences) }

    public func applyGameProfile(_ profile: GameProfile) {
        applyConfigurationChange { profile.apply(to: &$0) }
    }

    /// Back to the automatic performance settings, without frame generation.
    public func disableGameProfile() {
        let resetsQuality = activeGameProfile?.setsImageQuality == true
        applyConfigurationChange { p in
            PerformancePriority.automatic.apply(to: &p)
            p.frameGeneration = .off
            p.targetDisplayFPS = 0
            if resetsQuality { p.videoQualityProfile = .automatic }
        }
    }

    public func saveConfiguration(named name: String) {
        guard let values = encodeValues(preferences) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? L("Configuration %ld", preferences.savedConfigurations.count + 1) : trimmed
        if let i = preferences.savedConfigurations.firstIndex(where: { $0.name == finalName }) {
            preferences.savedConfigurations[i].values = values
            preferences.savedConfigurations[i].date = Date()
        } else {
            preferences.savedConfigurations.append(SavedConfiguration(name: finalName, values: values))
        }
    }

    public func applySavedConfiguration(_ configuration: SavedConfiguration) {
        guard let saved = decodeValues(configuration.values) else { return }
        applyConfigurationChange { p in
            Self.copySettings(Set(SettingsCategory.allCases), from: saved, into: &p)
        }
    }

    public func deleteSavedConfiguration(_ configuration: SavedConfiguration) {
        preferences.savedConfigurations.removeAll { $0.id == configuration.id }
    }

    /// Switches to the custom profile, starting from the options currently applied, then applies `change`.
    public func customizeQuality(_ change: (inout StoredPreferences) -> Void) {
        var p = preferences
        if p.videoQualityProfile != .custom {
            let q = p.resolvedQuality
            p.upscaler = q.upscaler
            p.fsrLevel = q.fsrLevel
            p.upscalerSharpness = q.sharpness
            if q.upscaler != .off { p.upscalerDetail = q.detail }
            p.artifactReduction = q.artifactReduction
            p.denoise = q.denoise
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

    /// Remembers which account a console was paired with (nil = the signed-in PSN account).
    public func rememberPairingAccount(mac: Data, typedID: String?) {
        let key = mac.map { String(format: "%02x", $0) }.joined()
        let clean = typedID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let value: String? = clean.isEmpty ? nil : clean
        guard preferences.pairingAccountIDs[key] != value else { return }
        preferences.pairingAccountIDs[key] = value
        flushPendingPersistence()
    }

    public func pairingAccountID(mac: Data) -> String? {
        preferences.pairingAccountIDs[mac.map { String(format: "%02x", $0) }.joined()]
    }

    /// Gives a console its own name; an empty name goes back to the console's name.
    public func renameConsole(key: String, to name: String) {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if clean.isEmpty {
            preferences.consoleNames[key] = nil
        } else {
            preferences.consoleNames[key] = clean
        }
        flushPendingPersistence()
    }

    public func removeManualEndpoint(id: UUID) {
        preferences.manualEntries.removeAll { $0.id == id }
        flushPendingPersistence()
    }

    /// Stream presets: codec, resolution and bitrate only (they no longer change audio, sleep or network options).
    public func applyPerformancePreset(_ preset: MacPerformancePreset) {
        let v = Self.presetValues(preset)
        var p = preferences
        p.useAutomaticQuality = false
        p.localPS5Profile.resolution = .p1080
        p.localPS5Profile.codec = v.codec
        p.localPS4Profile.resolution = v.ps4Resolution
        p.localPS4Profile.codec = .avc
        p.ps5BitrateKbps = v.ps5Kbps
        p.ps4BitrateKbps = v.ps4Kbps
        preferences = p
    }

    nonisolated static func presetValues(_ preset: MacPerformancePreset) -> (codec: DSVideoCodec, ps4Resolution: DSResolutionPreset, ps5Kbps: Int, ps4Kbps: Int) {
        switch preset {
        case .appleSiliconUltraLowLatency: return (.hevc, .p1080, 22_000, 15_000)
        case .maximumQuality: return (.hevc, .p1080, 30_000, 20_000)
        case .hdrCinema: return (.hevcHDR10, .p1080, 28_000, 20_000)
        case .unstableWiFi: return (.hevc, .p720, 12_000, 10_000)
        }
    }

    /// Preset whose values match the current manual settings (for highlighting), if any.
    public var matchingPreset: MacPerformancePreset? {
        let p = preferences
        guard !p.useAutomaticQuality, p.localPS5Profile.resolution == .p1080 else { return nil }
        return MacPerformancePreset.allCases.first { preset in
            let v = Self.presetValues(preset)
            return p.localPS5Profile.codec == v.codec && p.localPS4Profile.resolution == v.ps4Resolution
                && p.ps5BitrateKbps == v.ps5Kbps && p.ps4BitrateKbps == v.ps4Kbps
        }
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


/// A key with at least one of ⌘ ⌃ ⌥, used as a menu key equivalent (so it wins over the keys sent to the console).
public struct CaptureShortcut: Codable, Equatable, Sendable {
    /// The key as typed without modifiers, lowercased ("s", "p", "1"…).
    public var key: String
    public var command: Bool
    public var shift: Bool
    public var option: Bool
    public var control: Bool

    public static let `default` = CaptureShortcut(key: "s", command: true, shift: true, option: false, control: false)

    public init(key: String, command: Bool, shift: Bool, option: Bool, control: Bool) {
        self.key = key
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    /// A shortcut needs one of ⌘ ⌃ ⌥ and a single printable key: shift alone would steal a game key.
    public var isValid: Bool {
        key.count == 1 && key.trimmingCharacters(in: .whitespacesAndNewlines).count == 1 && (command || option || control)
    }

    /// The key as stored: typed without modifiers except shift, lowercased.
    public static func key(of event: NSEvent) -> String {
        (event.charactersIgnoringModifiers ?? "").lowercased()
    }

    public init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        self.init(key: Self.key(of: event), command: flags.contains(.command), shift: flags.contains(.shift),
                  option: flags.contains(.option), control: flags.contains(.control))
        guard isValid else { return nil }
    }

    public func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return isValid && Self.key(of: event) == key
            && flags.contains(.command) == command && flags.contains(.shift) == shift
            && flags.contains(.option) == option && flags.contains(.control) == control
    }

    /// "⌃⌥⇧⌘S", in the order macOS shows modifiers.
    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key.uppercased()
    }
}

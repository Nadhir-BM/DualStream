import Foundation
import AppKit
import Combine
import os
import Network
import IOKit
import DualStreamKit
import DualStreamCrypto

@MainActor
public final class AppState: ObservableObject {
    /// DS_SETTINGS_DIR (development only): read and write the settings in that folder instead of the user's own.
    public var settings: SettingsStore = {
        if let dir = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !dir.isEmpty {
            return SettingsStore(directory: URL(fileURLWithPath: dir, isDirectory: true), useUserDefaults: false)
        }
        return SettingsStore()
    }()
    public let updateManager = UpdateManager.shared
    public let videoRenderer: VideoToolboxRenderer
    public let audioEngine = AudioOutputEngine()
    public let micEngine = MicrophoneCaptureEngine()
    public let controllerManager = GameControllerManager()
    public let keyboardMapper = KeyboardMouseMapper(profile: ControlProfile.standard(from: SettingsStore.defaultKeyMap))
    /// True while the cursor is locked in the game window (mouse drives a stick).
    @Published public private(set) var isMouseCaptured = false
    public let powerManager = MacPowerManager()
    let awdlSuppressor = AWDLSuppressor()
    public let telemetryLogger = DSTelemetryLogger()
    /// PlayStation friends and chats (off until the user signs in to them).
    lazy var social = SocialStore(directory: settings.directory) { [telemetryLogger] in telemetryLogger.info($0, subsystem: "Social") }

    @Published public var discoveredBeacons: [DSDiscoveredBeacon] = []
    @Published public var cloudConsoles: [DSCloudConsoleEntry] = []
    @Published public var isRefreshingCloudConsoles: Bool = false
    @Published public var cloudSyncError: String? = nil
    @Published public var consoleCards: [ConsoleCardModel] = []
    @Published public var activeConsoleName: String = ""

    @Published public var isConnecting: Bool = false
    @Published public var isStreaming: Bool = false
    @Published public var statusMessage: String = L("Prêt")
    @Published public var lastError: String? = nil

    @Published public var videoStats = VideoStreamStats()
    /// Last decoder measurements, kept even while nothing on screen shows them (see `showsStreamStats`).
    private var latestVideoStats = VideoStreamStats()
    @Published public var fecRecoveredFrames: UInt64 = 0
    @Published public var framesLostTotal: UInt64 = 0
    @Published public var isAWDLRunning: Bool = false
    /// True once the user chose to keep AirDrop / AWDL off while DualStream runs.
    @Published public var isAWDLSuppressed: Bool = false
    /// Measured incoming media bitrate (Mbps) and real packet loss (%), refreshed twice a second.
    @Published public var streamBitrateMbps: Double = 0
    @Published public var packetLossPercent: Double = 0
    /// True while frames are shown through the Metal presenter (FSR / MetalFX / frame generation).
    @Published public var usesEnhancedPresentation: Bool = false
    /// FPS actually displayed on screen when frame generation is active.
    @Published public var displayedFPS: Int = 0
    /// Interpolated frames shown per second (frame generation). Kept apart from the game frame rate.
    @Published public var generatedFPS: Int = 0
    /// Metal path measurements (GPU time, latency, render / output size), refreshed twice a second.
    @Published public var presenterDiagnostics = PresenterDiagnostics()
    /// Time game frames spend in each stage, over the last ten seconds (see `LatencyProbe`).
    @Published public var latencyReport = LatencyReport()
    /// Regularity of the pictures on screen (Metal path only: macOS does not tell for HDR10).
    @Published public var frameTimeReport = FrameTimeReport()
    /// Audio and network figures shown in the settings and in the performance dashboard.
    @Published public var audioDiagnostics = AudioDiagnostics()
    @Published public var roundTrip = DSRTTEstimator()
    /// RTT and jitter once at least one Takion acknowledgement was measured.
    public var roundTripIfMeasured: DSRTTEstimator? { roundTrip.samples > 0 ? roundTrip : nil }
    /// Physical memory footprint of the app, in MB.
    @Published public var memoryFootprintMB: Double = 0
    /// Whole-system GPU utilisation reported by the GPU driver (nil when unavailable).
    @Published public var gpuUtilizationPercent: Int?
    /// CPU time used by DualStream over the last interval, in % of one core (can exceed 100 on several cores).
    @Published public var cpuPercent: Int?
    private var cpuSampler = ProcessCPUSampler()
    /// Size and codec of the last stream received (shown in Réglages › Vidéo once the session is over).
    @Published public var lastStreamSource: (width: Int, height: Int, codec: String)?
    /// Last automatic step-down of the output resolution (GPU overload), for the diagnostics.
    @Published public var outputStepDownNote: String?
    private var outputGovernor = OutputResolutionGovernor()
    private var enhancedPresenter: MetalVideoPresenter?
    /// True when the Mac reaches the network over a cable (used by automatic quality).
    @Published public var isWiredNetwork: Bool = false
    /// True when the Mac is on a metered / cellular / mobile hotspot connection.
    @Published public var isExpensiveNetwork: Bool = false
    /// Card id of the console currently being woken up by "Jouer" (nil when idle).
    @Published public var wakingConsoleID: String? = nil

    @Published public var logs: [DSLogRecord] = []
    @Published public var isAudioMuted: Bool = false
    @Published public var isMicEnabled: Bool = false
    @Published public var isMicMuted: Bool = true
    /// Short message shown over the stream (e.g. microphone on/off), hidden after a couple of seconds.
    @Published public private(set) var streamNotice: StreamNotice?
    private var streamNoticeTask: Task<Void, Never>?
    /// The DualSense microphone button toggles the microphone during a stream.
    private lazy var dualSenseMuteButton = DualSenseMuteButtonMonitor { [weak self] in
        guard let self, self.isStreaming else { return }
        self.toggleMicrophone()
    }
    /// Microphone peak level over the last half second (0...1), for the meter.
    @Published public var micInputLevel: Float = 0
    /// The chosen microphone is missing: the macOS default input is used instead.
    @Published public var micUsesFallbackDevice: Bool = false
    /// Last connection test (Réglages › Réseau) and its progress.
    @Published public var connectionTestReport: ConnectionTestReport?
    @Published public var connectionTestProgress: String?
    /// Suggestion from the test run before a game, waiting for the user's answer.
    @Published public var pendingConnectionAdvice: PendingConnectionAdvice?
    public struct PendingConnectionAdvice: Identifiable {
        public let id = UUID()
        public let card: ConsoleCardModel
        public let recommendation: StreamRecommendation
        public let current: DSVideoEncodingProfile
    }
    private var connectionTestTask: Task<Void, Never>?
    /// Game reported by the console being played on (local network only; nil when unknown).
    @Published public var currentGame: RunningGame?
    /// No DualStream window is open: the app lives in the menu bar only (AirDrop is left on).
    public internal(set) var isInBackground = false
    /// Bumped when a window should open; the first view able to open it takes `pendingWindowRequest`.
    @Published public internal(set) var windowRequestTick = 0
    var pendingWindowRequest: WindowRequest?
    /// Page asked for by a widget; the main window takes it.
    @Published var pageLink: AppLink?
    /// Bumped after a screenshot is saved: the stream window draws its white outline.
    @Published public internal(set) var screenshotFlashTick = 0
    /// The Touches page is open (it reads the controller): PS there must not start a game.
    public var isMappingControls = false
    var screenshotInFlight = false
    /// Counts the screenshots, so that the time limit of one never ends the next.
    var screenshotNumber = 0
    /// Unplugged with 20 % of charge or less: the picture is lightened (Réglages › Général).
    @Published var isSavingBattery = false
    /// What the heat has taken off the picture, until the Mac has cooled down.
    @Published var heatStep = HeatStep.none
    var isCooling: Bool { heatStep != .none }
    let heatMonitor = HeatMonitor()
    /// The advice to unplug a hot Mac was given in this game.
    var unplugAdviceGiven = false
    let batteryMonitor = BatteryMonitor()
    var headphoneWatch: HeadphoneWatch?
    /// Read by the watch, on its queue.
    let mutesWithoutHeadphones = OSAllocatedUnfairLock(initialState: false)
    /// The sound was cut because the headphones went away: never saved in the settings.
    var isMutedForHeadphones = false
    /// The game is in the small window that stays above the others.
    @Published var isMiniWindow = false
    /// Videos of the game (see PlayExtras.swift).
    let recorder = GameRecorder()
    @Published var recordingStartedAt: Date?
    var isClosingVideo = false
    var isSavingReplay = false
    /// First press on Create, waiting to know whether a second one follows.
    var pendingCreatePress: Task<Bool, Never>?
    var controllerBattery = ControllerBatteryWatch()
    var nextControllerCheck = Date.distantPast
    var pictureSwitcher = PictureGameSwitcher()
    /// Console of the current stream, and whether it is reached by its own address.
    var streamCard: (card: ConsoleCardModel, isDirect: Bool)?
    var reconnection: Reconnection?
    var isReconnectionStep = false
    private(set) var isOnline = true
    /// Session opened only to put the console in rest mode (Raccourcis).
    private(set) var standbySessionRunning = false
    private(set) var standbySessionSucceeded = false
    private var appliedShowMenuBarIcon: Bool?
    /// Discord Rich Presence ("Playing DualStream", game and artwork).
    private let discordPresence = DiscordPresenceController()
    /// Console of the session being started or played, for the Discord status.
    @Published private var presenceConsoleIsPS5 = true
    public var isDiscordPresenceAvailable: Bool { discordPresence.isAvailable }
    /// Name of the control profile loaded automatically for `currentGame` (nil = none loaded).
    @Published public var autoLoadedProfileName: String?
    /// Console being streamed on the local network (host ID, or address when it has none).
    private var streamingLANConsoleKey: (hostID: String, address: String)?
    private var gameProfileSwitcher = GameProfileSwitcher()
    @Published public var isRemoteKeyboardOpen: Bool = false
    @Published public var remoteKeyboardText: String = ""
    @Published public var showPasscodePrompt: Bool = false
    @Published public var passcodeError: Bool = false
    @Published public var showVideoContentProtected: Bool = false

    private var beaconScanner: DSConsoleBeaconScanner?
    private(set) var activeSession: DSRemotePlaySession?
    /// Read on the network thread for every audio packet, written on main: must be thread-safe.
    private let activeAudioChannels = OSAllocatedUnfairLock(initialState: 2)
    private let activeAudioRate = OSAllocatedUnfairLock(initialState: 48_000.0)
    /// Log lines are buffered and flushed to SwiftUI at most 4×/s instead of re-rendering per line.
    private let pendingLogs = OSAllocatedUnfairLock(initialState: [DSLogRecord]())
    private var logFlushScheduled = OSAllocatedUnfairLock(initialState: false)
    private var telemetryTimer: Timer?
    private let bitrateMemory = BitrateMemory()
    /// Set while the running stream uses the automatic bitrate on a recognised network.
    private var automaticBitrateContext: (id: String, isPS5: Bool, start: Int, route: StreamRoute)?
    private let pathMonitor = NWPathMonitor()
    private var wakeAndPlayTask: Task<Void, Never>?
    private var internetWakeTask: Task<Void, Never>?
    /// PS4 reached through PSN that also has a public address (port forwarding): if PSN cannot
    /// reach it (not the account's main PS4, unsupported NAT…), try that address once.
    private var directFallbackCardID: String?
    /// Card whose session currently targets its public address (port forwarding), so a failure can explain the router setup.
    private var directPublicAttemptCardID: String?
    /// Why PSN could not reach the PS4 before the public-address fallback, shown if that fallback fails too.
    private var psnFailureDetail: String?
    private var lastNetworkSignature: String?
    private var lastAppliedIconID: Int = -1
    private var cancellables = Set<AnyCancellable>()

    public init() {
        let initialCodec = settings.preferences.localPS5Profile.codec
        self.videoRenderer = VideoToolboxRenderer(codec: initialCodec)
        self.isAudioMuted = settings.preferences.isAudioMuted
        self.isMicMuted = settings.preferences.isMicMuted
        self.isAWDLRunning = ds_is_awdl_interface_running()
        self.appliedAutoSuppressAWDL = settings.preferences.autoSuppressAWDL
        keyboardMapper.captureShortcut = settings.preferences.screenshotShortcut
        setUpControllerShortcuts()
        // Opening the app: AirDrop off while DualStream is open on Wi-Fi. A moment later, so the window is
        // up before the one-time password dialog, and the network type is known.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.setUpAWDLService()
        }

        telemetryLogger.severityMask = settings.effectiveLogMask
        let pendingLogs = self.pendingLogs
        let logFlushScheduled = self.logFlushScheduled
        telemetryLogger.setSink { [weak self] record in
            pendingLogs.withLock { $0.append(record) }
            let needsSchedule = logFlushScheduled.withLock { scheduled -> Bool in
                if scheduled { return false }
                scheduled = true
                return true
            }
            guard needsSchedule else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushPendingLogs()
                }
            }
        }

        DisplayInfo.refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                DisplayInfo.refresh()
                // A new screen can change the automatic output resolution: re-apply it live.
                guard let self, self.usesEnhancedPresentation, let presenter = self.enhancedPresenter else { return }
                presenter.configure(self.appliedEnhancement(self.settings.preferences))
                presenter.setNeedsRedraw()
            }
        }

        keyboardMapper.setProfile(settings.preferences.activeControlProfile)
        controllerManager.router.setStickTuning(settings.preferences.activeControlProfile.sticks)
        audioEngine.setVolume(settings.preferences.audioVolume)
        audioEngine.setMuted(settings.preferences.isAudioMuted)

        // The app stopped in the middle of a game: its settings do not stay.
        settings.restorePictureBeforeGame()
        let recorder = self.recorder
        videoRenderer.setFrameTap { recorder.appendVideo($0, receivedAt: $1, slots: $2, isHDR: $3) }
        recorder.onFailure = { [weak self] error in
            Task { @MainActor in self?.recordingFailed(error) }
        }
        batteryMonitor.onChange = { [weak self] _ in
            guard let self else { return }
            self.updateBatterySaving(self.settings.preferences)
            self.adviseUnplugging(after: 0.5)
        }
        batteryMonitor.start()
        heatMonitor.onChange = { [weak self] in
            guard let self else { return }
            self.updateCooling(self.settings.preferences)
            self.adviseUnplugging(after: Self.heatNoticeSeconds - 0.2)   // takes the place of the first notice
        }
        heatMonitor.start()
        startHeadphoneWatch()

        videoRenderer.onStatsUpdated = { [weak self] stats in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestVideoStats = stats
                if self.showsStreamStats, self.videoStats != stats { self.videoStats = stats }
            }
        }
        videoRenderer.onRequestIDR = { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeSession?.requestIDRKeyframe()
            }
        }

        // Input callbacks already arrive on the main thread: forward them immediately instead of
        // queueing a Task (which waited behind any pending SwiftUI work and added input lag).
        // Controllers feed the router from their own high-priority queue (no main-thread hop);
        // the keyboard joins it from the main thread.
        controllerManager.router.setControllerMap(settings.preferences.controllerMap)
        controllerManager.lightBarOverride = settings.preferences.customLightBarColor
        Self.syncPortMap(from: settings.preferences.manualEntries)
        keyboardMapper.onStateChanged = { [weak self] in
            Self.runOnMainNow { self?.pushCombinedGamepadState() }
        }
        keyboardMapper.onCaptureChanged = { [weak self] captured in
            Self.runOnMainNow { self?.isMouseCaptured = captured }
        }
        // The key monitor sees the shortcut before the menu does, and keeps it from the console.
        keyboardMapper.onCaptureShortcut = { [weak self] in
            Self.runOnMainNow { self?.takeScreenshot() }
        }
        keyboardMapper.onEscapePressed = {
            Self.runOnMainNow {
                if let fsWindow = NSApp.windows.first(where: { $0.styleMask.contains(.fullScreen) }) {
                    fsWindow.toggleFullScreen(nil)
                }
            }
        }

        powerManager.onSystemWillSleep = { [weak self] in
            // Runs on the main queue: close the session before the Mac goes to sleep, not after it
            // wakes up (a queued Task could run too late and leave a dead session on screen).
            guard let self, self.isStreaming || self.isConnecting else { return }
            self.disconnect(enterStandby: false, waitUntilClosed: true)
        }
        powerManager.onSystemDidWake = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAWDLRunning = ds_is_awdl_interface_running()
                self.beaconScanner?.setManualEndpoints(self.probedAddresses)
                if self.settings.preferences.psnCredentials != nil {
                    self.cloudSyncRetries = 0
                    self.refreshPSNCloudConsoles()
                }
            }
        }
        updateManager.onBeforeTerminateForUpdate = { [weak self] in
            self?.shutdownForTermination()
        }

        settings.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        let presenceLogger = telemetryLogger
        discordPresence.setLogger { presenceLogger.info($0, subsystem: "Discord") }
        Publishers.CombineLatest4($isStreaming, $isConnecting, $currentGame,
                                  settings.$preferences.map(\.discordPresenceEnabled).removeDuplicates())
            .combineLatest($presenceConsoleIsPS5)
            .sink { [weak self] values, isPS5 in
                let (streaming, connecting, game, enabled) = values
                self?.discordPresence.update(.init(enabled: enabled, isStreaming: streaming, isConnecting: connecting,
                                                   consoleIsPS5: isPS5, game: game))
            }
            .store(in: &cancellables)

        settings.$preferences
            .sink { [weak self] prefs in
                guard let self else { return }
                // Note: `@Published` emits on `willSet`, so always read directly from `prefs` rather than `self.settings.preferences`.
                // Only what changed is re-applied: a volume slider or an in-game measurement must not rebuild the
                // console list, re-send a discovery burst on the network or force a GPU redraw.
                let old = self.lastAppliedPreferences
                self.lastAppliedPreferences = prefs
                self.applyPreferenceChanges(PreferenceChanges(old: old, new: prefs), prefs: prefs)
            }
            .store(in: &cancellables)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wired = path.usesInterfaceType(.wiredEthernet)
            let expensive = path.isExpensive || path.usesInterfaceType(.cellular)
            let online = path.status == .satisfied
            let signature = path.availableInterfaces.map(\.name).joined(separator: ",")
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isWiredNetwork != wired {
                    self.isWiredNetwork = wired
                    // Wi-Fi ⇄ Ethernet: AirDrop is only kept off on Wi-Fi.
                    self.setUpAWDLService()
                }
                if SettingsStore.StoredPreferences.networkIsWired != wired {
                    // Wi-Fi ⇄ Ethernet: the jitter buffer follows the connection (Performances › Automatique).
                    SettingsStore.StoredPreferences.networkIsWired = wired
                    self.updateLayerPacing(self.appliedEnhancement(self.settings.preferences))
                    if self.usesEnhancedPresentation, let presenter = self.enhancedPresenter {
                        presenter.configure(self.appliedEnhancement(self.settings.preferences))
                    }
                }
                self.isOnline = online
                if self.isExpensiveNetwork != expensive { self.isExpensiveNetwork = expensive }
                if online { self.beaconScanner?.restartSweep() }
                // New network (other place, hotspot…): refresh the PSN console list.
                if online, signature != self.lastNetworkSignature {
                    let first = self.lastNetworkSignature == nil
                    self.lastNetworkSignature = signature
                    if !first, self.settings.preferences.psnCredentials != nil {
                        self.cloudSyncRetries = 0
                        self.refreshPSNCloudConsoles()
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.nadhir.dualstream.netpath", qos: .utility))

        applySelectedAppIcon(settings.preferences.selectedAppIcon)
        rebuildConsoleCards()
        startDiscovery()
        if settings.preferences.psnCredentials != nil {
            refreshPSNCloudConsoles()
        }
    }

    /// Last preferences applied by the `settings.$preferences` observer (nil before the first one).
    private var lastAppliedPreferences: SettingsStore.StoredPreferences?
    /// Microphone choice last handed to the capture engine.
    private var appliedMicrophoneUID: String?

    private func applyPreferenceChanges(_ changes: PreferenceChanges, prefs: SettingsStore.StoredPreferences) {
        if keyboardMapper.captureShortcut != prefs.screenshotShortcut {
            keyboardMapper.captureShortcut = prefs.screenshotShortcut
        }
        if appliedShowMenuBarIcon != prefs.showMenuBarIcon {
            appliedShowMenuBarIcon = prefs.showMenuBarIcon
            Task { @MainActor in DockPresence.shared.update() }
        }
        if appliedAutoSuppressAWDL != nil, appliedAutoSuppressAWDL != prefs.autoSuppressAWDL {
            let on = prefs.autoSuppressAWDL
            // After this change is stored: the password dialog must not run inside the settings update.
            Task { @MainActor [weak self] in self?.applyAutoSuppressAWDL(on) }
        }
        if changes.logging {
            telemetryLogger.severityMask = prefs.verboseLogging ? DSTelemetryLogger.verboseMask : DSTelemetryLogger.standardMask
        }
        if changes.audio {
            audioEngine.setCrossfeed(prefs.headphoneCrossfeed)
            micEngine.setGain(prefs.microphoneGain)
            micEngine.setCleaning(prefs.cleansVoice, reference: audioEngine.echoReference)
            if appliedMicrophoneUID != prefs.microphoneDeviceUID {
                appliedMicrophoneUID = prefs.microphoneDeviceUID
                micEngine.setPreferredDevice(uid: prefs.microphoneDeviceUID)
                if isMicEnabled {
                    if !micEngine.restartIfCapturing() {
                        lastError = L("Aucun micro utilisable sur ce Mac.")
                    }
                    micUsesFallbackDevice = micEngine.isUsingFallbackDevice
                }
            }
            audioEngine.setVolume(prefs.audioVolume)
            mutesWithoutHeadphones.withLock { $0 = prefs.headphoneLoss != .nothing }
            let isMuted = prefs.isAudioMuted || isMutedForHeadphones
            audioEngine.setMuted(isMuted)
            if isAudioMuted != isMuted { isAudioMuted = isMuted }
        }
        if changes.input {
            keyboardMapper.setProfile(prefs.activeControlProfile)
            controllerManager.router.setStickTuning(prefs.activeControlProfile.sticks)
            controllerManager.router.setControllerMap(prefs.controllerMap)
            controllerManager.lightBarOverride = prefs.customLightBarColor
            controllerManager.setHapticStrength(prefs.rumbleIntensity)
        }
        if changes.consoles {
            Self.syncPortMap(from: prefs.manualEntries)
            beaconScanner?.setManualEndpoints(prefs.manualEntries.map(\.hostAddress) + Array(knownLocalHosts.values))
            rebuildConsoleCards(using: prefs)
        }
        if changes.appIcon {
            applySelectedAppIcon(prefs.selectedAppIcon)
        }
        if changes.sleep, isStreaming || isConnecting {
            powerManager.setPreventDisplaySleep(prefs.preventMacSleepDuringStream)
        }
        // Image options apply live: no reconnection needed (stream resolution / bitrate excepted).
        if changes.presentation { applyPicture(prefs) }
        updateBatterySaving(prefs)
        updateCooling(prefs)
        recorder.setRecordsVoice(prefs.recordVoice)
        if appliedKeepReplay != prefs.keepReplay {
            appliedKeepReplay = prefs.keepReplay
            updateReplay(prefs)
        }
    }

    private var appliedKeepReplay: Bool?

    func applyPicture(_ prefs: SettingsStore.StoredPreferences) {
        let enhancement = appliedEnhancement(prefs)
        updateLayerPacing(enhancement)
        guard usesEnhancedPresentation, let presenter = enhancedPresenter else { return }
        presenter.displayMode = prefs.displayMode
        presenter.configure(enhancement)
        presenter.setNeedsRedraw()
    }

    /// HDR10 frames do not go through the Metal presenter: their jitter buffer is set on the renderer.
    private func updateLayerPacing(_ enhancement: FrameEnhancementSettings) {
        videoRenderer.updateLayerPacing(lowLatency: enhancement.lowLatency, strongPacing: enhancement.strongPacing)
    }

    private static func syncPortMap(from entries: [ManualConsoleEntry]) {
        let shifted = Set(entries.filter { $0.portsShifted == true }.map(\.hostAddress))
        DSRemotePortMap.setShiftedHosts(shifted)
        for entry in entries {
            if entry.portsShifted == true {
                DSRemotePortMap.setHostOffset(entry.portOffset ?? DSRemotePortMap.defaultOffset, for: entry.hostAddress)
            } else {
                DSRemotePortMap.setHostOffset(nil, for: entry.hostAddress)
            }
        }
    }

    public func applySelectedAppIcon(_ iconID: Int) {
        let style = AppIconStyle.resolved(iconID)
        AppIconStyle.applied = style
        let clamped = style.rawValue
        guard clamped != lastAppliedIconID else { return }
        guard let url = Bundle.main.url(forResource: style.resourceName, withExtension: "png"),
              let img = NSImage(contentsOf: url) else {
            return
        }
        lastAppliedIconID = clamped
        // The PNG is 1024 pixels, which AppKit reads as 1024 points: it then keeps a 2048-pixel copy (32 MB).
        // The Dock draws icons at 512 points at most, i.e. the file's own 1024 pixels on a Retina screen.
        if let pixels = img.representations.map(\.pixelsWide).max(), pixels > 0 {
            img.size = NSSize(width: pixels / 2, height: pixels / 2)
        }
        NSApplication.shared.applicationIconImage = img
    }

    /// Graceful synchronous teardown invoked when the application is quitting or installing an update.
    public func shutdownForTermination() {
        settings.flushPendingPersistence()
        discordPresence.shutdown()
        disconnect(enterStandby: false, waitUntilClosed: true)
        settings.flushPendingPersistence()
        beaconScanner?.stop()
        beaconScanner = nil
        pathMonitor.cancel()
    }

    nonisolated private static func runOnMainNow(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            Task { @MainActor in body() }
        }
    }

    private func flushPendingLogs() {
        logFlushScheduled.withLock { $0 = false }
        let batch = pendingLogs.withLock { pending -> [DSLogRecord] in
            let b = pending
            pending.removeAll(keepingCapacity: true)
            return b
        }
        guard !batch.isEmpty else { return }
        var merged = logs
        merged.append(contentsOf: batch.suffix(500))
        if merged.count > 500 {
            merged.removeFirst(merged.count - 500)
        }
        logs = merged
    }

    // MARK: - PSN Cloud Console Sync

    private var cloudSyncRetries = 0
    /// PS4s whose remote access (UPnP + public address) was set up during this launch.
    private var remoteAccessPrepared = Set<Data>()
    /// A PS4 on this network whose ports the box would not open automatically.
    @Published public var ps4NeedingRemoteSetup: ConsoleCardModel?
    /// Progress / result of the "open remote access" flow (shown in a banner).
    @Published public var remoteSetupMessage: String?
    @Published public var isSettingUpRemoteAccess = false
    /// What the Freebox already has in place for the PS4 of this network (nil: no Freebox, or not checked yet).
    @Published var freeboxAudit: FreeboxClient.Audit?
    @Published var isAuditingFreebox = false

    /// PSN sometimes answers empty or fails right after launch / a network change: retry a few times.
    private func scheduleCloudSyncRetry() {
        guard cloudSyncRetries < 4 else { return }
        cloudSyncRetries += 1
        let delay = UInt64(cloudSyncRetries * 5) * 1_000_000_000
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            self?.refreshPSNCloudConsoles()
        }
    }

    /// Online ID and avatar for the account card (Compte PSN). Refreshed once a day; failures keep the cache.
    func refreshPSNProfileIfNeeded(accessToken: String, userID: String) async {
        // A cached profile without picture is retried at each sync; a complete one once a day.
        // Profiles cached before the profile picture was read (build 38 and older) hold the avatar: fetch again.
        if let cached = settings.preferences.psnProfile, cached.avatarURL != nil, cached.checksProfilePicture == true,
           Date().timeIntervalSince(cached.fetchedAt) < 86_400 { return }
        guard let profile = await DSPSNCloudService.fetchProfile(accessToken: accessToken, userIDDecimal: userID) else {
            telemetryLogger.info("Impossible de récupérer votre pseudo et votre photo PSN", subsystem: "PSN")
            return
        }
        // The account may have been removed or changed while the request was running.
        guard settings.preferences.psnCredentials?.userIDDecimal == userID else { return }
        settings.preferences.psnProfile = profile
        telemetryLogger.info("Profil PSN récupéré\(profile.avatarURL == nil ? " (sans photo)" : "")", subsystem: "PSN")
    }

    public func refreshPSNCloudConsoles() {
        guard let creds = settings.preferences.psnCredentials else {
            cloudConsoles = []
            cloudSyncError = nil
            rebuildConsoleCards()
            return
        }
        guard !isRefreshingCloudConsoles else { return }

        isRefreshingCloudConsoles = true
        cloudSyncError = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                var activeCreds = creds
                if activeCreds.isExpired {
                    activeCreds = try await DSPSNCloudService.refreshCredentials(activeCreds)
                    await MainActor.run {
                        self.settings.preferences.psnCredentials = activeCreds
                        self.settings.flushPendingPersistence()
                    }
                }

                let fetched: [DSCloudConsoleEntry]
                do {
                    fetched = try await DSPSNCloudService.fetchCloudConsoles(accessToken: activeCreds.accessToken)
                } catch DualStreamError.authenticationFailed {
                    // Server revoked accessToken before local expiry: refresh once via refreshToken.
                    activeCreds = try await DSPSNCloudService.refreshCredentials(activeCreds)
                    await MainActor.run {
                        self.settings.preferences.psnCredentials = activeCreds
                        self.settings.flushPendingPersistence()
                    }
                    fetched = try await DSPSNCloudService.fetchCloudConsoles(accessToken: activeCreds.accessToken)
                }
                await MainActor.run {
                    if fetched.isEmpty, !self.cloudConsoles.isEmpty {
                        // Transient empty answer: keep what we knew and try again shortly.
                        self.isRefreshingCloudConsoles = false
                        self.scheduleCloudSyncRetry()
                        return
                    }
                    if fetched.isEmpty { self.scheduleCloudSyncRetry() } else { self.cloudSyncRetries = 0 }
                    self.cloudConsoles = fetched
                    self.isRefreshingCloudConsoles = false
                    self.cloudSyncError = nil
                    self.telemetryLogger.info("Compte PSN synchronisé : \(fetched.count) console(s) détectée(s)", subsystem: "PSN")
                    self.rebuildConsoleCards()
                }
                await self.refreshPSNProfileIfNeeded(accessToken: activeCreds.accessToken, userID: activeCreds.userIDDecimal)
            } catch {
                await MainActor.run {
                    self.isRefreshingCloudConsoles = false
                    self.cloudSyncError = error.localizedDescription
                    self.telemetryLogger.warning("Synchronisation PSN Cloud : \(error.localizedDescription)", subsystem: "PSN")
                    self.scheduleCloudSyncRetry()
                    self.rebuildConsoleCards()
                }
            }
        }
    }

    // MARK: - LAN Console Discovery & Wake

    public func startDiscovery() {
        guard beaconScanner == nil else { return }
        let scanner = DSConsoleBeaconScanner()
        scanner.setManualEndpoints(probedAddresses)
        scanner.onBeaconsUpdated = { [weak self] beacons in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Each reply refreshes the console's "last seen" time only: publishing that would redraw every
                // window about once a second. Publish real changes; the scanner keeps the times itself.
                if !DSDiscoveredBeacon.sameContent(self.discoveredBeacons, beacons) { self.discoveredBeacons = beacons }
                self.rebuildConsoleCards()
                self.rememberLocalAddresses()
                self.handleRunningGameReport()
            }
        }
        scanner.start()
        beaconScanner = scanner
        telemetryLogger.info("Recherche réseau LAN démarrée (UDP 987 / 9302)", subsystem: "Discovery")
    }

    /// Wakes the console the right way for where it is: Wake-on-LAN style UDP signal on the local
    /// network, PSN "remotePlay" command when it is only reachable over the Internet.
    public func wakeConsole(_ card: ConsoleCardModel) {
        // A PS4 with a saved public address is woken there first, then through PSN.
        let viaPublicAddress = !card.isPS5 && card.isPaired && hasPublicHost(card)
        if usesInternetRoute(card), !viaPublicAddress {
            wakeConsoleOverInternet(card)
            return
        }
        guard let paired = card.pairedConsole else {
            lastError = L("Associez d'abord cette console, puis réveillez-la.")
            return
        }
        guard card.hasReachableHost else {
            lastError = L("Adresse de %@ inconnue : impossible de la réveiller.", card.title)
            return
        }
        internetWakeTask?.cancel()
        let cardID = card.id
        wakingConsoleID = cardID
        lastError = nil
        statusMessage = L("Réveil de %@…", card.title)
        internetWakeTask = Task { @MainActor [weak self] in
            guard let (outcome, _, wasAwake) = await self?.wakeAndWait(card, paired: paired), let self, !Task.isCancelled else { return }
            if outcome == .silent, viaPublicAddress, self.usesInternetRoute(card) {
                self.wakeConsoleOverInternet(card)
                return
            }
            if self.wakingConsoleID == cardID { self.wakingConsoleID = nil }
            if outcome == .awake {
                self.statusMessage = wasAwake ? L("%@ est déjà allumée", card.title) : L("%@ est réveillée", card.title)
            } else {
                self.statusMessage = L("Réveil impossible")
                self.lastError = Self.wakeFailureMessage(outcome, name: card.title, isPS5: card.isPS5)
            }
        }
    }

    enum WakeOutcome: Equatable, Sendable {
        case awake
        /// The console answers that it is in rest mode, but does not turn on: its wake option is off.
        case ignored
        /// The console is on but does not accept Remote Play.
        case refusing
        /// The console no longer answers at all: off, unplugged, or unreachable.
        case silent
        case failed(String)
    }

    /// Addresses this console can be reached at from here, best first: local, then the box's public address.
    /// Some Wi-Fi networks keep the Mac and the console from seeing each other while the box reaches both.
    private func reachableAddresses(of card: ConsoleCardModel, paired: DSPairedConsole) async -> (hosts: [String], atHome: Bool) {
        let mac = paired.serverMAC
        var hosts: [String] = [], atHome = false
        if let local = consoleCards.first(where: {
            $0.pairedConsole?.serverMAC == mac && $0.isAvailableOnLAN && Self.isPrivateIPv4($0.hostAddress)
        }) {
            hosts.append(local.hostAddress)
            atHome = true
        } else if let sighting = lastLocalSighting[mac] {
            let network = await Task.detached(priority: .userInitiated) { NetworkFingerprint.current(toward: sighting.host) }.value
            if sighting.isCurrent(network: network) {
                hosts.append(sighting.host)
                atHome = true
            }
        }
        if card.hasReachableHost { hosts.append(card.hostAddress) }
        if !card.isPS5 {
            hosts += settings.preferences.manualEntries.filter { $0.registeredMAC == mac }.map(\.hostAddress)
        }
        var unique: [String] = []
        for host in hosts where !unique.contains(host) { unique.append(host) }
        return (unique, atHome)
    }

    struct HostAnswer: Equatable, Sendable {
        var host: String
        var state: DSConsolePowerState?
    }

    /// Asks every address at once. A PS4 is "ready" only where it accepts Remote Play connections, and "unknown"
    /// when it is on but does not accept them.
    nonisolated static func probe(_ hosts: [String], isPS5: Bool) async -> [HostAnswer] {
        await withTaskGroup(of: (Int, HostAnswer).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask(priority: .userInitiated) {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .userInitiated).async {
                            let accepts = !isPS5 && DSConsoleBeaconScanner.acceptsConnections(hostAddress: host)
                            var state: DSConsolePowerState? = accepts ? .ready
                                : DSConsoleBeaconScanner.queryState(hostAddress: host, isPS5: isPS5, timeout: 1)
                            // On, but this address does not let Remote Play through (yet).
                            if !isPS5, !accepts, state == .ready { state = .unknown }
                            continuation.resume(returning: (index, HostAnswer(host: host, state: state)))
                        }
                    }
                }
            }
            var answers: [(Int, HostAnswer)] = []
            for await answer in group { answers.append(answer) }
            return answers.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Where to connect right away: the first address, local ones first, at which the console is on.
    nonisolated static func awakeHost(in answers: [HostAnswer]) -> String? {
        answers.first { $0.state == .ready }?.host
    }

    /// Consoles (by MAC) seen on at their public address, and how many checks in a row they missed.
    private var remotelyOn: Set<Data> = []
    private var remoteMisses: [Data: Int] = [:]

    /// Paired PS4s away from this network, with the public address saved for them. A PS4 does not tell its
    /// state from outside, but its Remote Play port is open only while it is on.
    static func remoteChecks(cards: [ConsoleCardModel], entries: [ManualConsoleEntry]) -> [(mac: Data, host: String)] {
        cards.compactMap { card in
            guard !card.isPS5, !card.isAvailableOnLAN, let mac = card.pairedConsole?.serverMAC,
                  let host = entries.first(where: { $0.registeredMAC == mac && !$0.hostAddress.isEmpty && !isPrivateIPv4($0.hostAddress) })?.hostAddress
            else { return nil }
            return (mac, host)
        }
    }

    /// Called by the home page every 30 s while it is on screen. Never during a game.
    func checkRemoteConsoles() async {
        guard !isStreaming, !isConnecting, wakingConsoleID == nil else { return }
        for (mac, host) in Self.remoteChecks(cards: consoleCards, entries: settings.preferences.manualEntries) {
            let on = await Task.detached(priority: .utility) { DSConsoleBeaconScanner.acceptsConnections(hostAddress: host, timeout: 3) }.value
            guard !Task.isCancelled else { return }
            // One lost check is not a console switched off.
            remoteMisses[mac] = on ? 0 : (remoteMisses[mac] ?? 0) + 1
            if on { remotelyOn.insert(mac) } else if remoteMisses[mac, default: 0] >= 2 { remotelyOn.remove(mac) }
        }
        rebuildConsoleCards()
    }

    /// Looks at the console first: one that is already on never gets a wake signal. Otherwise sends the signal
    /// every 3 s, to every address it has, until it is ready. Returns the address to connect to.
    private func wakeAndWait(_ card: ConsoleCardModel, paired: DSPairedConsole) async
        -> (outcome: WakeOutcome, host: String?, wasAwake: Bool) {
        let isPS5 = card.isPS5, registKey = paired.registKey
        let start = Date()
        var lastSent = Date.distantPast
        var lastState: DSConsolePowerState?
        var sawAnswer = false, sawStandby = false, starting = false, signals = 0
        while true {
            if Task.isCancelled { return (.failed(""), nil, false) }
            let (hosts, _) = await reachableAddresses(of: card, paired: paired)
            let answers = await Self.probe(hosts, isPS5: isPS5)
            if Task.isCancelled { return (.failed(""), nil, false) }
            let elapsed = Int(Date().timeIntervalSince(start))
            if let host = Self.awakeHost(in: answers) {
                let route = Self.isPrivateIPv4(host) ? "réseau local" : "adresse publique"
                telemetryLogger.info(signals == 0 ? "\(card.title) déjà allumée (\(route))" : "\(card.title) réveillée en \(elapsed) s (\(route))", subsystem: "Discovery")
                return (.awake, host, signals == 0)
            }
            let state = answers.compactMap(\.state).first
            if state != nil { sawAnswer = true }
            if state == .standby { sawStandby = true }
            // In rest mode, then silent: the console is starting up.
            if sawStandby, state == nil, lastState == nil, !starting {
                starting = true
                telemetryLogger.info("\(card.title) a quitté le mode repos après \(elapsed) s : démarrage en cours", subsystem: "Discovery")
                if wakingConsoleID == card.id { statusMessage = L("%@ démarre, encore un instant…", card.title) }
            }
            lastState = state
            let blind = !sawAnswer && hosts.contains { !Self.isPrivateIPv4($0) }
            guard Date().timeIntervalSince(start) < Self.wakeTimeout(starting: starting, blind: blind) else { break }

            if state != .unknown, Date().timeIntervalSince(lastSent) >= 3 {
                lastSent = Date()
                if signals == 0 {
                    telemetryLogger.info("Réveil de \(card.title) (\(isPS5 ? "PS5" : "PS4"), \(state == .standby ? "en mode repos" : "pas de réponse"))", subsystem: "Discovery")
                    if wakingConsoleID == card.id { statusMessage = L("Réveil de %@…", card.title) }
                }
                signals += 1
                let sent = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                    // One address that cannot be used (a name that no longer resolves…) must not stop the others.
                    var failure: Error?, reached = false
                    for host in hosts {
                        do {
                            try DSConsoleBeaconScanner.sendWakeupSignal(hostAddress: host, registKey: registKey, isPS5: isPS5)
                            reached = true
                        } catch { failure = error }
                    }
                    if !reached, let failure { return .failure(failure) }
                    return .success(())
                }.value
                if case .failure(let error) = sent { return (.failed(error.localizedDescription), nil, false) }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let outcome: WakeOutcome = lastState == .standby ? .ignored : (lastState == .unknown ? .refusing : .silent)
        let detail: String
        switch outcome {
        case .ignored: detail = "répond en mode repos mais ignore le signal de réveil"
        case .refusing: detail = "allumée, mais n'accepte pas la lecture à distance"
        default: detail = "ne répond plus"
        }
        telemetryLogger.warning("\(card.title) : \(detail)", subsystem: "Discovery")
        return (outcome, nil, false)
    }

    /// A PS4 stops answering while it starts, and can take more than a minute to be ready. `blind`: only its
    /// public address is left, where rest mode and starting look the same.
    nonisolated static func wakeTimeout(starting: Bool, blind: Bool = false) -> TimeInterval { starting ? 120 : (blind ? 90 : 45) }

    static func wakeFailureMessage(_ outcome: WakeOutcome, name: String, isPS5: Bool) -> String? {
        switch outcome {
        case .awake: return nil
        case .failed(let detail): return detail.isEmpty ? nil : L("La console ne s'est pas réveillée : %@", detail)
        case .ignored:
            return isPS5
                ? L("%@ répond, mais refuse de s'allumer. Allumez-la à la main, puis : Paramètres › Système › Économie d'énergie › Fonctions disponibles en mode repos › activez « Rester connecté à Internet » et « Activer l'allumage de la PS5 depuis le réseau ». Si c'est déjà fait, associez-la de nouveau à DualStream.", name)
                : L("%@ répond, mais refuse de s'allumer. Allumez-la à la main, puis : Paramètres › Paramètres d'économie d'énergie › Définir les fonctions disponibles en mode repos › cochez « Rester connecté à Internet » et « Activer l'allumage de la PS4 depuis le réseau ». Si c'est déjà fait, associez-la de nouveau à DualStream.", name)
        case .refusing:
            return L("%@ est allumée, mais n'accepte pas la lecture à distance. Vérifiez qu'elle est activée dans les paramètres de la console, et qu'aucun autre appareil n'est connecté.", name)
        case .silent:
            return L("%@ ne répond pas. Vérifiez qu'elle est en mode repos (voyant orange), pas éteinte, avec « Rester connecté à Internet » activé.", name)
        }
    }

    /// Off the local network a UDP wake packet cannot reach the console: ask PSN to wake it instead.
    private func wakeConsoleOverInternet(_ card: ConsoleCardModel) {
        internetWakeTask?.cancel()
        let cardID = card.id
        let isPS5 = card.isPS5
        wakingConsoleID = cardID
        lastError = nil
        statusMessage = L("Réveil de %@ via Internet…", card.title)
        telemetryLogger.info("Réveil via Internet (PSN) : la console n'est pas sur le réseau local", subsystem: "Discovery")

        internetWakeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let target = await self.resolveInternetTarget(for: card) { !Task.isCancelled }
            guard !Task.isCancelled else { return }
            guard let target else {
                if self.wakingConsoleID == cardID { self.wakingConsoleID = nil }
                self.statusMessage = L("Réveil impossible")
                return
            }
            let logger = self.telemetryLogger
            let result = await Task.detached(priority: .userInitiated) {
                Result { try DSPSNConsoleWaker.wake(target: target, isPS5: isPS5, logger: logger) }
            }.value
            guard !Task.isCancelled else { return }
            if self.wakingConsoleID == cardID { self.wakingConsoleID = nil }
            switch result {
            case .success:
                self.statusMessage = L("%@ est réveillée", card.title)
                self.refreshPSNCloudConsoles()
            case .failure(let error):
                self.lastError = L("La console ne s'est pas réveillée : %@", error.localizedDescription)
                self.statusMessage = L("Réveil impossible")
            }
        }
    }

    private func rebuildConsoleCards(using explicitPrefs: SettingsStore.StoredPreferences? = nil) {
        let prefs = explicitPrefs ?? settings.preferences
        var cards: [ConsoleCardModel] = []
        var matchedManualIDs = Set<UUID>()
        var matchedPairedMACs = Set<Data>()
        var matchedCloudIDs = Set<String>()

        func findPaired(mac: Data?, nickname: String?) -> DSPairedConsole? {
            if let mac, let hit = prefs.pairedConsoles.first(where: { $0.serverMAC == mac }) {
                return hit
            }
            if let nickname, !nickname.isEmpty,
               let hit = prefs.pairedConsoles.first(where: { $0.serverNickname.caseInsensitiveCompare(nickname) == .orderedSame }) {
                return hit
            }
            return nil
        }

        // 1. Consoles discovered on LAN (enriched with paired + manual + PSN Cloud metadata)
        for beacon in discoveredBeacons {
            let mac = beacon.macAddressBytes
            let paired = findPaired(mac: mac, nickname: beacon.hostName)
            let effectiveMAC = mac ?? paired?.serverMAC
            let manualMatch = prefs.manualEntries.first {
                $0.hostAddress.caseInsensitiveCompare(beacon.hostAddress) == .orderedSame
                    || (effectiveMAC != nil && $0.registeredMAC == effectiveMAC)
            }
            let cloudMatch = cloudConsoles.first { cloud in
                if let cMac = cloud.macAddressBytes, let eMac = effectiveMAC, cMac == eMac {
                    return true
                }
                return !beacon.hostName.isEmpty && cloud.name.caseInsensitiveCompare(beacon.hostName) == .orderedSame
            }

            if let manualMatch { matchedManualIDs.insert(manualMatch.id) }
            if let paired { matchedPairedMACs.insert(paired.serverMAC) }
            if let cloudMatch { matchedCloudIDs.insert(cloudMatch.id) }

            let displayName = manualMatch?.displayName
                ?? paired?.serverNickname
                ?? (beacon.hostName.isEmpty ? (cloudMatch?.name ?? beacon.hostAddress) : beacon.hostName)

            cards.append(ConsoleCardModel(
                id: "beacon-\(beacon.id)",
                hostAddress: beacon.hostAddress,
                name: displayName,
                isPS5: beacon.isPS5,
                platform: beacon.platform,
                state: beacon.state,
                runningAppTitle: beacon.runningAppName.isEmpty ? nil : beacon.runningAppName,
                runningAppTitleID: beacon.runningAppTitleID.isEmpty ? nil : beacon.runningAppTitleID,
                hostID: beacon.hostID.isEmpty ? nil : beacon.hostID,
                macAddress: effectiveMAC,
                pairedConsole: paired,
                isManual: manualMatch != nil,
                manualEntryID: manualMatch?.id,
                isAvailableOnLAN: true,
                isCloudLinked: cloudMatch != nil
            ))
        }

        // 2. Consoles linked to the signed-in PSN account (visible even off-LAN)
        for cloud in cloudConsoles where !matchedCloudIDs.contains(cloud.id) {
            let cloudMAC = cloud.macAddressBytes
            let paired = findPaired(mac: cloudMAC, nickname: cloud.name)
            let effectiveMAC = cloudMAC ?? paired?.serverMAC
            let manualMatch = prefs.manualEntries.first {
                effectiveMAC != nil && $0.registeredMAC == effectiveMAC
            }

            if let manualMatch { matchedManualIDs.insert(manualMatch.id) }
            if let paired { matchedPairedMACs.insert(paired.serverMAC) }

            let platform: DSConsolePlatform = paired?.platform ?? (cloud.isPS5 ? .ps5 : .ps4Modern)
            cards.append(ConsoleCardModel(
                id: "psn-\(cloud.id)",
                hostAddress: manualMatch?.hostAddress ?? "",
                name: manualMatch?.displayName ?? paired?.serverNickname ?? cloud.name,
                isPS5: cloud.isPS5,
                platform: platform,
                state: cloud.powerState,
                runningAppTitle: nil,
                hostID: effectiveMAC?.hexLower,
                macAddress: effectiveMAC,
                pairedConsole: paired,
                isManual: manualMatch != nil,
                manualEntryID: manualMatch?.id,
                isAvailableOnLAN: false,
                isCloudLinked: true
            ))
        }

        // 3. Manual endpoints not yet matched
        for entry in prefs.manualEntries where !matchedManualIDs.contains(entry.id) {
            let paired = findPaired(mac: entry.registeredMAC, nickname: nil)
            if let paired { matchedPairedMACs.insert(paired.serverMAC) }
            // Only a PS4 gets an endpoint with forwarded ports.
            let platform = paired?.platform ?? (entry.portsShifted != nil ? .ps4Modern : .ps5)
            cards.append(ConsoleCardModel(
                id: "manual-\(entry.id.uuidString)",
                hostAddress: entry.hostAddress,
                name: entry.displayName ?? paired?.serverNickname ?? entry.hostAddress,
                isPS5: platform.isPS5,
                platform: platform,
                state: .unknown,
                runningAppTitle: nil,
                hostID: entry.registeredMAC?.hexLower,
                macAddress: entry.registeredMAC,
                pairedConsole: paired,
                isManual: true,
                manualEntryID: entry.id,
                isAvailableOnLAN: false,
                isCloudLinked: false
            ))
        }

        // 4. Saved paired consoles (always preserved & visible even when offline or off-LAN)
        for paired in prefs.pairedConsoles where !matchedPairedMACs.contains(paired.serverMAC) {
            cards.append(ConsoleCardModel(
                id: "paired-\(paired.macAddressHex)",
                hostAddress: "",
                name: paired.serverNickname,
                isPS5: paired.platform.isPS5,
                platform: paired.platform,
                state: .unknown,
                runningAppTitle: nil,
                hostID: paired.macAddressHex,
                macAddress: paired.serverMAC,
                pairedConsole: paired,
                isManual: false,
                manualEntryID: nil,
                isAvailableOnLAN: false,
                isCloudLinked: false
            ))
        }

        for i in cards.indices {
            cards[i].customName = prefs.consoleNames[cards[i].nameKey]
            cards[i].isOnRemotely = !cards[i].isAvailableOnLAN && cards[i].pairedConsole.map { remotelyOn.contains($0.serverMAC) } ?? false
        }

        // Last played console first, then consoles ready to play.
        let lastMAC = prefs.lastConsoleMAC
        cards = cards.enumerated().sorted { lhs, rhs in
            let lLast = lastMAC != nil && lhs.element.pairedConsole?.serverMAC == lastMAC
            let rLast = lastMAC != nil && rhs.element.pairedConsole?.serverMAC == lastMAC
            if lLast != rLast { return lLast }
            return lhs.offset < rhs.offset
        }.map(\.element)
        if consoleCards != cards {
            consoleCards = cards
        }
        prepareRemoteAccessForLocalPS4s(cards)
    }

    /// Off the LAN a PS4 is reached through PSN when it is the account's main PS4. As a fallback (other
    /// PS4s, networks where hole punching fails), while it is on the same network, open the Remote
    /// Play ports on the box (UPnP) and remember the public address as the PS4's remote endpoint.
    private func prepareRemoteAccessForLocalPS4s(_ cards: [ConsoleCardModel]) {
        for card in cards where card.isAvailableOnLAN && !card.isPS5 && !card.isCloudLinked {
            guard let paired = card.pairedConsole, !remoteAccessPrepared.contains(paired.serverMAC),
                  Self.isPrivateIPv4(card.hostAddress) else { continue }
            remoteAccessPrepared.insert(paired.serverMAC)
            let host = card.hostAddress, name = paired.serverNickname, mac = paired.serverMAC
            let cardSnapshot = card
            Task.detached(priority: .utility) { [weak self] in
                // Freebox: look at what is in place; the user decides to set up the rest with one button.
                if await FreeboxClient.apiBase() != nil {
                    await self?.auditFreebox(cardSnapshot)
                    return
                }
                let result = await RemoteAccessHelper.setUp(consoleAddress: host, label: name)
                let reachable = await Self.probeRemote(result.publicAddress, shifted: result.portsShifted, portOffset: result.portOffset)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.applyRemoteAccessResult(result, name: name, mac: mac)
                    if !reachable, result.forwardedPorts.isEmpty { self.ps4NeedingRemoteSetup = cardSnapshot }
                }
            }
        }
    }

    /// True when the PS4 control port answers at the box's public address (works from inside
    /// the network on boxes that loop back, like the Freebox).
    nonisolated static func probeRemote(_ publicAddress: String?, shifted: Bool = false, portOffset: UInt16 = 0) async -> Bool {
        guard let ip = publicAddress, !RemoteAccessHelper.isPrivateOrCGNAT(ip) else { return false }
        let effectiveOffset: UInt16 = shifted ? (portOffset > 0 ? portOffset : DSRemotePortMap.defaultOffset) : 0
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard fd >= 0 else { cont.resume(returning: false); return }
                defer { close(fd) }
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = in_port_t(effectiveOffset > 0 ? DSRemotePortMap.shifted(9295, offset: effectiveOffset) : 9295).bigEndian
                guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
                    cont.resume(returning: false)
                    return
                }
                let flags = fcntl(fd, F_GETFL)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&pfd, 1, 3000) > 0 else { cont.resume(returning: false); return }
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                cont.resume(returning: err == 0)
            }
        }
    }

    /// Freebox app token: in the preferences, or in a side file (kept across app versions).
    private var freeboxToken: String? {
        if let token = settings.preferences.freeboxAppToken, !token.isEmpty { return token }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DualStream/freebox.token")
        return (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The PS4 of this network the remote access settings are about.
    var localPairedPS4: ConsoleCardModel? {
        consoleCards.first { !$0.isPS5 && $0.isPaired && $0.isAvailableOnLAN && Self.isPrivateIPv4($0.hostAddress) }
    }

    /// Checks, without changing anything, what the Freebox already has in place for this PS4. When only a
    /// detail moved since a previous setup (the PS4 changed address…), it is repaired silently.
    func auditFreebox(_ card: ConsoleCardModel, repair: Bool = true) async {
        guard let paired = card.pairedConsole, !isAuditingFreebox else { return }
        isAuditingFreebox = true
        let audit = await FreeboxClient.audit(lanIP: card.hostAddress, mac: paired.serverMAC, appToken: freeboxToken)
        isAuditingFreebox = false
        freeboxAudit = audit
        guard let audit else { return }
        telemetryLogger.info("Freebox : accès \(audit.access), ports manquants : \(audit.missingPorts.isEmpty ? "aucun" : audit.missingPorts.joined(separator: ", ")), adresse fixe : \(audit.hasFixedAddress ? "oui" : "non")", subsystem: "Réseau")
        if audit.isComplete {
            ps4NeedingRemoteSetup = nil
            // Keep the saved public address current (it can change).
            var result = RemoteAccessHelper.Result(publicAddress: audit.publicAddress, routerName: L("la Freebox"))
            result.forwardedPorts = RemoteAccessHelper.ps4Ports.map { "\($0.proto) \(FreeboxClient.wanPort($0.port, offset: audit.portOffset))" }
            result.portsShifted = audit.portOffset > 0
            result.portOffset = audit.portOffset
            applyRemoteAccessResult(result, name: paired.serverNickname, mac: paired.serverMAC)
            return
        }
        let wasSetUp = settings.preferences.manualEntries.contains { $0.registeredMAC == paired.serverMAC && $0.portsShifted == true }
        if repair, wasSetUp, audit.access == .granted {
            setUpPS4RemoteAccess(card, quiet: true)
        } else {
            ps4NeedingRemoteSetup = card
        }
    }

    /// "Tout configurer automatiquement": the Freebox OS API on a Freebox (approval on the box screen the first
    /// time), UPnP on the other boxes.
    public func setUpPS4RemoteAccess(_ card: ConsoleCardModel, quiet: Bool = false) {
        guard let paired = card.pairedConsole, card.isAvailableOnLAN, !isSettingUpRemoteAccess else { return }
        isSettingUpRemoteAccess = true
        if !quiet { remoteSetupMessage = L("Ouverture de l'accès à distance pour %@…", paired.serverNickname) }
        let host = card.hostAddress, name = paired.serverNickname, mac = paired.serverMAC
        let storedToken = freeboxToken
        Task { [weak self] in
            var result = RemoteAccessHelper.Result()
            var failure: String?
            let isFreebox = await FreeboxClient.apiBase() != nil
            if !isFreebox { result = await RemoteAccessHelper.setUp(consoleAddress: host, label: name) }
            if isFreebox {
                do {
                    let session = try await FreeboxClient.openSession(
                        appToken: storedToken,
                        onProgress: { message in Task { @MainActor in self?.remoteSetupMessage = message } },
                        onNewToken: { token in Task { @MainActor in self?.settings.preferences.freeboxAppToken = token } })
                    let forwarded = try await FreeboxClient.forwardPS4Ports(lanIP: host, mac: mac, label: name, session: session)
                    result.forwardedPorts = forwarded.ports
                    result.portsShifted = forwarded.shifted
                    result.portOffset = forwarded.portOffset
                    result.publicAddress = forwarded.publicAddress
                    result.routerName = L("la Freebox")
                } catch {
                    failure = error.localizedDescription
                }
            } else if result.forwardedPorts.isEmpty {
                failure = L("La box n'accepte pas l'ouverture automatique des ports (%@). Dans l'interface de la box, redirigez TCP 9295 et UDP 9295, 9296, 9297 et 987 vers %@.", L(result.failure ?? "UPnP refusé"), host)
            }
            let reachable = await Self.probeRemote(result.publicAddress, shifted: result.portsShifted, portOffset: result.portOffset)
            guard let self else { return }
            self.applyRemoteAccessResult(result, name: name, mac: mac)
            self.isSettingUpRemoteAccess = false
            if isFreebox { await self.auditFreebox(card, repair: false) }
            if quiet {
                if let failure {
                    self.ps4NeedingRemoteSetup = card
                    self.telemetryLogger.info("Accès à distance \(name) : \(failure)", subsystem: "Réseau")
                } else {
                    self.ps4NeedingRemoteSetup = nil
                }
                return
            }
            if let failure {
                self.remoteSetupMessage = failure
            } else if reachable {
                self.ps4NeedingRemoteSetup = nil
                self.remoteSetupMessage = L("%@ est accessible à distance. Depuis un autre réseau, cliquez sur Jouer.", name)
            } else if !result.forwardedPorts.isEmpty {
                self.ps4NeedingRemoteSetup = nil
                self.remoteSetupMessage = L("Accès à distance prêt pour %@ (ports ouverts sur %@). Hors de chez vous, cliquez sur Jouer. Gardez la PS4 en mode repos avec « Rester connecté à Internet » et « Activer l'allumage de la PS4 depuis le réseau ».", name, result.routerName ?? L("la box"))
            } else {
                self.remoteSetupMessage = L("Impossible de vérifier l'accès à distance.")
            }
        }
    }

    private func applyRemoteAccessResult(_ result: RemoteAccessHelper.Result, name: String, mac: Data) {
        if result.forwardedPorts.isEmpty {
            telemetryLogger.info("Accès à distance \(name) : ports non ouverts automatiquement (\(result.failure ?? "UPnP indisponible")). Redirigez TCP 9295 et UDP 9295-9297 + 987 vers la PS4 dans la box pour jouer à distance.", subsystem: "Réseau")
        } else {
            telemetryLogger.info("Accès à distance \(name) : ports ouverts sur \(result.routerName ?? "la box") (\(result.forwardedPorts.joined(separator: ", "))).", subsystem: "Réseau")
        }
        guard let ip = result.publicAddress, !RemoteAccessHelper.isPrivateOrCGNAT(ip) else {
            telemetryLogger.info("Accès à distance \(name) : adresse publique introuvable (box en CGNAT ?).", subsystem: "Réseau")
            return
        }
        // One remote endpoint per PS4: replace an older public address (it can change).
        var entries = settings.preferences.manualEntries
        entries.removeAll { $0.registeredMAC == mac && $0.hostAddress != ip && !Self.isPrivateIPv4($0.hostAddress) }
        if entries != settings.preferences.manualEntries { settings.preferences.manualEntries = entries }
        settings.addManualEndpoint(address: ip, name: name, mac: mac)
        if let idx = settings.preferences.manualEntries.firstIndex(where: { $0.hostAddress.caseInsensitiveCompare(ip) == .orderedSame }) {
            let offsetVal: UInt16? = result.portsShifted ? (result.portOffset > 0 ? result.portOffset : DSRemotePortMap.defaultOffset) : nil
            if settings.preferences.manualEntries[idx].portsShifted != result.portsShifted
                || settings.preferences.manualEntries[idx].portOffset != offsetVal {
                settings.preferences.manualEntries[idx].portsShifted = result.portsShifted
                settings.preferences.manualEntries[idx].portOffset = offsetVal
                settings.flushPendingPersistence()
            }
        }
        telemetryLogger.info("Accès à distance \(name) : adresse publique enregistrée pour jouer hors de chez vous.", subsystem: "Réseau")
    }

    public func isLastPlayedConsole(_ card: ConsoleCardModel) -> Bool {
        guard let mac = settings.preferences.lastConsoleMAC else { return false }
        return card.pairedConsole?.serverMAC == mac
    }

    // MARK: - One-click Play (wake if needed, then connect)

    /// Single entry point for the "Jouer" button: wakes the console if it is asleep, waits until it
    /// reports ready on the network, then connects. The caller opens the stream window right away.
    public func play(_ card: ConsoleCardModel) {
        cancelReconnection()
        standbySessionRunning = false
        wakeAndPlayTask?.cancel()
        wakeAndPlayTask = nil
        connectionTestTask?.cancel()
        connectionTestTask = nil
        connectionTestProgress = nil
        pendingConnectionAdvice = nil

        // Connection test before the game: by itself on a network not tested yet (local network: console round
        // trips and link, ≈ 2 s; Internet: the Mac's Internet capacity, ≈ 8 s), or before every local game when
        // the user asked for it. Only a suggestion: nothing changes unless the user applies it.
        let overInternet = usesInternetRoute(card) || !card.isAvailableOnLAN || hasPublicHost(card)
        let canProbe = !overInternet && !card.hostAddress.isEmpty
        let everyGame = settings.preferences.testConnectionBeforePlay && canProbe
        let host = card.hostAddress, isPS5 = card.isPS5
        // The stream window opens right away and closes itself when nothing is connecting: show the connection
        // as started now, not after the network check below (which runs in the background and may finish
        // after the window appeared).
        presenceConsoleIsPS5 = card.isPS5
        isConnecting = true
        activeConsoleName = card.title
        statusMessage = L("Connexion à %@…", card.title)
        preplayTestRunning = true
        connectionTestTask = Task { @MainActor [weak self] in
            let fingerprint = await Task.detached(priority: .userInitiated) {
                NetworkFingerprint.current(toward: canProbe ? host : nil)
            }.value
            guard let self, !Task.isCancelled else { return }
            let newNetwork = fingerprint.map { !self.settings.preferences.testedNetworks.contains($0) } ?? false
            guard everyGame || newNetwork else {
                self.endPreplayTest()
                self.continuePlay(card)
                return
            }
            self.isConnecting = true
            self.activeConsoleName = card.title
            self.statusMessage = newNetwork ? L("Nouveau réseau : test de la connexion…") : L("Test de la connexion…")
            let (link, probe) = await Task.detached(priority: .userInitiated) {
                (ConnectionQualityTester.linkInfo(toward: canProbe ? host : nil),
                 canProbe ? ConnectionQualityTester.probeConsole(host: host, isPS5: isPS5, count: 15) : nil)
            }.value
            guard !Task.isCancelled, self.isConnecting else { return }
            var internet: InternetQualityResult?
            if overInternet {
                self.statusMessage = L("Nouveau réseau : mesure du débit Internet (≈ 8 s)…")
                internet = await ConnectionQualityTester.measureInternet()
                guard !Task.isCancelled, self.isConnecting else { return }
            }
            self.endPreplayTest()
            let current = self.settings.effectiveVideoProfile(isPS5: isPS5, wiredNetwork: self.isWiredNetwork)
            let rec = StreamRecommender.recommend(isPS5: isPS5, overInternet: overInternet, link: link, console: probe, internet: internet)
            // A network counts as tested once the measurements were reliable (the question is asked once).
            if let fingerprint, rec != nil { self.settings.markNetworkTested(fingerprint) }
            self.telemetryLogger.info("Test avant la partie (\(newNetwork ? "nouveau réseau" : "chaque partie")) : \(rec?.summary ?? "mesures insuffisantes")", subsystem: "Network")
            if let rec, newNetwork ? rec.differs(from: current) : rec.isBelow(current) {
                self.statusMessage = rec.summary
                self.pendingConnectionAdvice = PendingConnectionAdvice(card: card, recommendation: rec, current: current)
            } else {
                self.continuePlay(card)
            }
        }
    }

    /// True while the test that precedes a game runs (a disconnect cancels it, not a test from the settings).
    private var preplayTestRunning = false

    private func endPreplayTest() {
        preplayTestRunning = false
        connectionTestTask = nil
    }

    /// Answer to the suggestion shown before a game.
    public func resolveConnectionAdvice(apply: Bool) {
        guard let advice = pendingConnectionAdvice else { return }
        pendingConnectionAdvice = nil
        if apply {
            settings.applyStreamRecommendation(advice.recommendation, isPS5: advice.card.isPS5, wiredNetwork: isWiredNetwork)
        }
        guard isConnecting else { return }
        continuePlay(consoleCards.first { $0.id == advice.card.id } ?? advice.card)
    }

    /// Runs the connection test of Réglages › Réseau. Never during a game: it would disturb it.
    public func runConnectionTest(card: ConsoleCardModel, includeInternet: Bool) {
        guard !isStreaming, !isConnecting, connectionTestTask == nil else { return }
        let overInternet = usesInternetRoute(card) || !card.isAvailableOnLAN || hasPublicHost(card)
        let host = card.hostAddress, isPS5 = card.isPS5, name = card.title
        connectionTestProgress = overInternet ? L("Mesure du lien…") : L("Mesure de la latence vers la console…")
        connectionTestTask = Task { @MainActor [weak self] in
            let canProbe = !overInternet && !host.isEmpty
            let (link, probe) = await Task.detached(priority: .userInitiated) {
                (ConnectionQualityTester.linkInfo(toward: canProbe ? host : nil),
                 canProbe ? ConnectionQualityTester.probeConsole(host: host, isPS5: isPS5) : nil)
            }.value
            guard let self, !Task.isCancelled else { return }
            var internet: InternetQualityResult?
            if includeInternet || overInternet {
                self.connectionTestProgress = L("Mesure du débit Internet (≈ 8 s)…")
                internet = await ConnectionQualityTester.measureInternet()
                guard !Task.isCancelled else { return }
            }
            let rec = StreamRecommender.recommend(isPS5: isPS5, overInternet: overInternet, link: link, console: probe, internet: internet)
            self.connectionTestReport = ConnectionTestReport(consoleName: name, isPS5: isPS5, overInternet: overInternet,
                                                             link: link, console: probe, internet: internet, recommendation: rec)
            self.connectionTestProgress = nil
            self.connectionTestTask = nil
            self.telemetryLogger.info("Test de connexion \(name) : \(rec?.summary ?? "mesures insuffisantes")", subsystem: "Network")
        }
    }

    public var isTestingConnection: Bool { connectionTestProgress != nil }

    /// Where each console was last seen on a local network, and on which network.
    private lazy var lastLocalSighting: [Data: LocalSighting] = {
        let networks = (UserDefaults.standard.dictionary(forKey: "consoleLocalNetworks") as? [String: String]) ?? [:]
        var known: [Data: LocalSighting] = [:]
        for console in settings.preferences.pairedConsoles {
            let key = console.serverMAC.hexLower
            if let host = knownLocalHosts[key], let network = networks[key] {
                known[console.serverMAC] = LocalSighting(host: host, network: network)
            }
        }
        return known
    }()

    struct LocalSighting: Equatable, Sendable {
        var host: String
        var network: String?

        /// The Mac is still on that network: a console that stopped answering is asleep or going to sleep,
        /// not away from home.
        func isCurrent(network now: String?) -> Bool { network != nil && network == now }
    }

    /// Last local address of each console (by MAC, hex), kept between launches. Consoles are also asked there
    /// directly: on some Wi-Fi networks they do not always hear the broadcast search.
    private var knownLocalHosts = (UserDefaults.standard.dictionary(forKey: "consoleLocalHosts") as? [String: String]) ?? [:]

    private var probedAddresses: [String] {
        settings.preferences.manualEntries.map(\.hostAddress) + Array(knownLocalHosts.values)
    }

    /// Address to pair this console at. Pairing happens next to the console: the address saved for remote play
    /// leads outside, to the box. "" = search the local network.
    func pairingAddress(for card: ConsoleCardModel) -> String {
        guard let mac = card.macAddress ?? card.pairedConsole?.serverMAC, hasPublicHost(card) else { return card.hostAddress }
        return knownLocalHosts[mac.hexLower] ?? ""
    }

    private func rememberLocalAddresses() {
        for card in consoleCards where card.isAvailableOnLAN && Self.isPrivateIPv4(card.hostAddress) {
            if let mac = card.macAddress ?? card.pairedConsole?.serverMAC, knownLocalHosts[mac.hexLower] != card.hostAddress {
                knownLocalHosts[mac.hexLower] = card.hostAddress
                UserDefaults.standard.set(knownLocalHosts, forKey: "consoleLocalHosts")
                beaconScanner?.setManualEndpoints(probedAddresses)
            }
            guard let mac = card.pairedConsole?.serverMAC, lastLocalSighting[mac]?.host != card.hostAddress else { continue }
            let host = card.hostAddress
            lastLocalSighting[mac] = LocalSighting(host: host, network: nil)
            Task { [weak self] in
                let network = await Task.detached(priority: .utility) { NetworkFingerprint.current(toward: host) }.value
                self?.lastLocalSighting[mac] = LocalSighting(host: host, network: network)
                var networks = (UserDefaults.standard.dictionary(forKey: "consoleLocalNetworks") as? [String: String]) ?? [:]
                networks[mac.hexLower] = network
                UserDefaults.standard.set(networks, forKey: "consoleLocalNetworks")
            }
        }
        updateNetworkSweep()
    }

    /// Looks for the paired consoles host by host until all of them were found; never during a game.
    private func updateNetworkSweep() {
        let missing = settings.preferences.pairedConsoles.isEmpty || settings.preferences.pairedConsoles.contains { paired in
            !consoleCards.contains { $0.pairedConsole?.serverMAC == paired.serverMAC && $0.isAvailableOnLAN && Self.isPrivateIPv4($0.hostAddress) }
        }
        beaconScanner?.setSweeping(missing && !isStreaming)
    }

    /// PS4: finds where it answers, at home or through the box, and connects there at once when it is on. It is
    /// only woken otherwise. PSN comes last, away from home: it only knows the account's main PS4.
    private func playPS4(_ card: ConsoleCardModel, paired: DSPairedConsole) {
        disconnect(enterStandby: false)
        beginSearching(card)
        // Perhaps on this network without having been found yet.
        if !card.isAvailableOnLAN { beaconScanner?.sweepNow() }
        wakeAndPlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let (hosts, atHome) = await self.reachableAddresses(of: card, paired: paired)
            let answers = await Self.probe(hosts, isPS5: false)
            guard !Task.isCancelled, self.isConnecting else { return }
            let answered = answers.contains { $0.state != nil }
            if Self.awakeHost(in: answers) == nil, !atHome, !answered, self.usesInternetRoute(card) {
                let registKey = paired.registKey
                await Task.detached(priority: .userInitiated) {
                    for host in hosts { try? DSConsoleBeaconScanner.sendWakeupSignal(hostAddress: host, registKey: registKey, isPS5: false) }
                }.value
                guard !Task.isCancelled, self.isConnecting else { return }
                self.connect(to: card)
                return
            }
            await self.wakeThenConnect(card, paired: paired)
        }
    }

    private func continuePlay(_ card: ConsoleCardModel) {
        // `play` marked the connection as started. The paths below set it again in this same turn when they
        // go on; one that stops (console not paired, no address…) leaves it off, so the stream window closes
        // and the reason shows in the main window, as before the pre-play check existed.
        isConnecting = false

        if !card.isPS5, let paired = card.pairedConsole {
            playPS4(card, paired: paired)
            return
        }
        // Over the Internet PSN wakes the console itself when the session starts.
        guard card.state == .standby, !usesInternetRoute(card), let paired = card.pairedConsole else {
            connect(to: card)
            return
        }

        disconnect(enterStandby: false)
        beginSearching(card)
        wakeAndPlayTask = Task { @MainActor [weak self] in
            await self?.wakeThenConnect(card, paired: paired)
        }
    }

    /// Shows "Connexion à…"; it only becomes "Réveil de…" once a wake signal is really sent.
    private func beginSearching(_ card: ConsoleCardModel) {
        wakingConsoleID = card.id
        activeConsoleName = card.title
        lastError = nil
        isConnecting = true
        statusMessage = L("Connexion à %@…", card.title)
    }

    private func wakeThenConnect(_ card: ConsoleCardModel, paired: DSPairedConsole) async {
        let (outcome, host, wasAwake) = await wakeAndWait(card, paired: paired)
        guard !Task.isCancelled, wakingConsoleID == card.id else { return } // cancelled by the user
        if outcome == .awake, let host {
            if !wasAwake {
                statusMessage = L("%@ est prête, connexion…", card.title)
                // Give the console a moment to open its Remote Play service after waking.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, isConnecting else { return }
            }
            wakingConsoleID = nil
            var target = consoleCards.first { $0.pairedConsole?.serverMAC == paired.serverMAC } ?? card
            target.hostAddress = host
            connectDirectly(to: target, paired: paired)
            return
        }
        let psnReason = psnFailureDetail
        psnFailureDetail = nil
        wakingConsoleID = nil
        isConnecting = false
        lastError = Self.wakeFailureMessage(outcome, name: card.title, isPS5: card.isPS5).map { message in
            guard let psnReason, !psnReason.isEmpty else { return message }
            return message + "\n" + L("Via PSN : %@", psnReason)
        }
        statusMessage = L("Réveil impossible")
    }

    // MARK: - Pairing & Manual Endpoints

    public func pairConsole(
        hostAddress: String,
        platform: DSConsolePlatform,
        pinCodeString: String,
        consolePasscode: String?,
        accountIDOverride: Data? = nil
    ) async throws -> DSPairedConsole {
        guard let accountIDBytes = accountIDOverride ?? settings.activeAccountIDBytes else {
            throw DualStreamError.pairingFailed(L("Connectez d'abord votre compte PSN dans la barre latérale."))
        }
        let digits = pinCodeString.filter(\.isNumber)
        guard digits.count == 8, let pinCode = UInt32(digits) else {
            throw DualStreamError.pairingFailed(L("Le code PIN doit contenir exactement 8 chiffres."))
        }

        let cleanHost = SettingsStore.sanitizeHostInput(hostAddress)
        let cleanPasscode = consolePasscode?.filter(\.isNumber)
        let paired = try await DSConsolePairingClient.pairConsole(
            hostAddress: cleanHost,
            broadcast: cleanHost.isEmpty,
            platform: platform,
            accountIDBytes: accountIDBytes,
            pinCode: pinCode,
            consolePasscode: (cleanPasscode?.isEmpty == false) ? cleanPasscode : nil
        )

        settings.upsertPairedConsole(paired)
        telemetryLogger.info("Console associée : \(paired.serverNickname) (\(paired.macAddressHex))", subsystem: "Pairing")
        rebuildConsoleCards()
        return paired
    }

    public func addManualEndpoint(address: String, name: String?, mac: Data? = nil) {
        settings.addManualEndpoint(address: address, name: name, mac: mac)
        rebuildConsoleCards()
    }

    public func renameConsole(_ card: ConsoleCardModel, to name: String) {
        settings.renameConsole(key: card.nameKey, to: name)
        rebuildConsoleCards()
    }

    public func removeManualEndpoint(id: UUID) {
        settings.removeManualEndpoint(id: id)
        rebuildConsoleCards()
    }

    public func removePairedConsole(mac: Data) {
        settings.removePairedConsole(mac: mac)
        // Its remote address goes with it, and is set up again once the console is paired again.
        settings.preferences.manualEntries.removeAll { $0.registeredMAC == mac && $0.portsShifted != nil }
        settings.flushPendingPersistence()
        remoteAccessPrepared.remove(mac)
        lastLocalSighting[mac] = nil
        ps4NeedingRemoteSetup = nil
        freeboxAudit = nil
        rebuildConsoleCards()
    }

    // MARK: - Remote Play Session Lifecycle

    /// True when the console is linked to the PSN account but not on this network: it is then
    /// reached over the Internet through PSN (hole punching), like the official app.
    public func usesInternetRoute(_ card: ConsoleCardModel) -> Bool {
        guard card.isCloudLinked || card.isPaired, !card.isAvailableOnLAN,
              settings.preferences.psnCredentials != nil else { return false }
        // PS4: PSN does not list PS4 consoles, but it still reaches the account's main PS4 (the
        // official app's path). It is tried first; a public address stays as a fallback.
        if !card.isPS5 { return true }
        // PS5: a manual public address (port forwarding) keeps priority; a local one is useless off-LAN.
        let host = card.hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty || Self.isPrivateIPv4(host)
    }

    /// A public (non-RFC 1918) address saved for this console, usable with port forwarding.
    /// Explains a failed connection to a console's public address: the router is not forwarding
    /// Remote Play ports, or the console is off. Includes why PSN failed first, when it was tried.
    static func publicAddressFailureMessage(directError: String, psnReason: String?) -> String {
        var lines: [String] = []
        if let psnReason, !psnReason.isEmpty {
            lines.append(L("Via PSN : %@", psnReason))
        }
        lines.append(L("Via l'adresse publique : %@", directError))
        lines.append(L("La box de la PS4 ne laisse pas passer Remote Play, ou la PS4 est éteinte. Depuis le réseau de la PS4, cliquez sur « Tout configurer automatiquement » (ou redirigez TCP 9295, UDP 9295-9297 et 987 vers la PS4), et laissez-la en mode repos avec « Rester connecté à Internet » activé."))
        return lines.joined(separator: "\n")
    }

    private func hasPublicHost(_ card: ConsoleCardModel) -> Bool {
        let host = card.hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return !host.isEmpty && !Self.isPrivateIPv4(host)
    }

    /// Whether the "Jouer" button can start a session for this card.
    public func canPlay(_ card: ConsoleCardModel) -> Bool {
        usesInternetRoute(card) || (card.isPaired && card.hasReachableHost)
            || (card.isPaired && !card.isPS5 && !card.isAvailableOnLAN) // explains how to reach it
    }

    private func cloudDUID(for card: ConsoleCardModel, in consoles: [DSCloudConsoleEntry]? = nil) -> String? {
        let list = consoles ?? cloudConsoles
        if let hit = list.first(where: { "psn-\($0.id)" == card.id }) { return hit.duid }
        if let mac = card.macAddress, let hit = list.first(where: { $0.macAddressBytes == mac }) { return hit.duid }
        if let hit = list.first(where: { $0.name.caseInsensitiveCompare(card.name) == .orderedSame }) { return hit.duid }
        // A single console of that kind on the account: it is this one.
        let sameKind = list.filter { $0.isPS5 == card.isPS5 }
        return sameKind.count == 1 ? sameKind[0].duid : nil
    }

    static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1])) || parts[0] == 127
            || (parts[0] == 169 && parts[1] == 254)
    }

    public func connect(to card: ConsoleCardModel) {
        if usesInternetRoute(card) {
            prepareWiFiForStreaming()
            connectOverInternet(card)
            return
        }
        guard let paired = card.pairedConsole else {
            lastError = L("Cette console n'est pas encore associée. Cliquez sur « Associer » avec le code PIN à 8 chiffres.")
            return
        }
        guard card.hasReachableHost else {
            if !card.isPS5 {
                lastError = L("PS4 hors de votre réseau : connectez votre compte PSN pour joindre votre PS4 principale via Internet, ou, depuis le réseau de la PS4, cliquez sur « Tout configurer automatiquement » pour la joindre par son adresse publique.")
                return
            }
            lastError = L("DualStream ne trouve pas %@ sur ce réseau. Connectez votre compte PSN pour jouer à distance, ou ajoutez l'adresse IP de la console.", card.title)
            return
        }

        connectDirectly(to: card, paired: paired)
    }

    /// Session through the console's own address, local or public (forwarded ports).
    func connectDirectly(to card: ConsoleCardModel, paired: DSPairedConsole) {
        prepareWiFiForStreaming()
        disconnect(enterStandby: false)
        directFallbackCardID = nil
        psnFailureDetail = nil
        directPublicAttemptCardID = hasPublicHost(card) ? card.id : nil
        startSession(card: card, paired: paired, internetTarget: nil)
    }

    /// Internet play through PSN: refreshes the PSN token if needed, then starts the session.
    /// Starting the PSN session also wakes the console from rest mode, over the Internet.
    func connectOverInternet(_ card: ConsoleCardModel) {
        guard settings.preferences.psnCredentials != nil else {
            lastError = L("Connectez votre compte PSN pour jouer à distance.")
            return
        }
        disconnect(enterStandby: false)
        directFallbackCardID = (!card.isPS5 && card.isPaired && hasPublicHost(card)) ? card.id : nil
        directPublicAttemptCardID = nil
        psnFailureDetail = nil
        activeConsoleName = card.title
        lastError = nil
        isConnecting = true
        statusMessage = card.state == .standby
            ? L("Réveil de %@ via Internet…", card.title)
            : L("Connexion à %@ via Internet…", card.title)

        let cardID = card.id
        wakeAndPlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let target = await self.resolveInternetTarget(for: card) { [weak self] in
                !Task.isCancelled && (self?.isConnecting ?? false)
            }
            guard !Task.isCancelled, self.isConnecting else { return }
            guard let target else {
                self.isConnecting = false
                self.statusMessage = L("Connexion impossible")
                return
            }
            let fresh = self.consoleCards.first { $0.id == cardID } ?? card
            self.telemetryLogger.info("Connexion à distance via PSN (hors réseau local)", subsystem: "Session")
            self.startSession(card: fresh, paired: fresh.pairedConsole, internetTarget: target)
        }
    }

    /// PSN token (refreshed if needed) and the console's PSN id, for Internet play or wake.
    /// Sets `lastError` and returns nil when the console cannot be reached through PSN.
    private func resolveInternetTarget(
        for card: ConsoleCardModel,
        stillWanted: @escaping () -> Bool
    ) async -> DSInternetTarget? {
        guard var active = settings.preferences.psnCredentials else {
            lastError = L("Connectez votre compte PSN pour jouer à distance.")
            return nil
        }
        if active.isExpired {
            do {
                active = try await DSPSNCloudService.refreshCredentials(active)
                settings.preferences.psnCredentials = active
            } catch {
                guard stillWanted() else { return nil }
                lastError = L("Session PSN expirée : reconnectez votre compte PSN (%@).", error.localizedDescription)
                return nil
            }
        }
        guard stillWanted() else { return nil }
        if !card.isPS5 {
            // PSN does not list PS4 consoles: it reaches the main PS4 of the account, whose id is
            // learned when it joins the session.
            guard let accountID = active.accountIDBytes ?? settings.activeAccountIDBytes else {
                lastError = L("Identifiant de compte PSN introuvable. Reconnectez votre compte PSN.")
                return nil
            }
            return DSInternetTarget(accessToken: active.accessToken, accountIDBytes: accountID, consoleDUIDHex: "")
        }
        var duid = cloudDUID(for: card)
        if duid == nil {
            // PSN list not loaded yet (or the sync failed): fetch it now.
            var fetched: [DSCloudConsoleEntry]?
            do {
                fetched = try await DSPSNCloudService.fetchCloudConsoles(accessToken: active.accessToken)
            } catch DualStreamError.authenticationFailed {
                do {
                    active = try await DSPSNCloudService.refreshCredentials(active)
                    settings.preferences.psnCredentials = active
                    settings.flushPendingPersistence()
                    fetched = try await DSPSNCloudService.fetchCloudConsoles(accessToken: active.accessToken)
                } catch {
                    telemetryLogger.warning("Rafraîchissement PSN échoué : \(error.localizedDescription)", subsystem: "PSN")
                }
            } catch {
                telemetryLogger.warning("Liste des consoles PSN : \(error.localizedDescription)", subsystem: "PSN")
            }
            guard stillWanted() else { return nil }
            if let fetched, !fetched.isEmpty {
                cloudConsoles = fetched
                cloudSyncError = nil
                duid = cloudDUID(for: card, in: fetched)
                rebuildConsoleCards()
            }
        }
        guard let duid else {
            lastError = L("%@ n'apparaît pas sur votre compte PSN. Sur la PS5 : Paramètres › Système › Lecture à distance, activez-la, et vérifiez que c'est le même compte PSN.", card.title)
            return nil
        }
        guard let accountID = active.accountIDBytes ?? settings.activeAccountIDBytes else {
            lastError = L("Identifiant de compte PSN introuvable. Reconnectez votre compte PSN.")
            return nil
        }
        return DSInternetTarget(accessToken: active.accessToken, accountIDBytes: accountID, consoleDUIDHex: duid)
    }

    private func startSession(card: ConsoleCardModel, paired: DSPairedConsole?, internetTarget: DSInternetTarget?) {
        presenceConsoleIsPS5 = card.isPS5
        streamCard = (card, internetTarget == nil)
        applyGamePictureBeforeConnecting(card)
        resetControllerBatteryWatch()
        // A PS4 reached through its public address is an Internet stream too.
        let overInternet = internetTarget != nil || !Self.isPrivateIPv4(card.hostAddress)
        var profile = settings.effectiveVideoProfile(isPS5: card.isPS5, wiredNetwork: isWiredNetwork && !overInternet)
        let bitrateSource = resolveBitrate(of: &profile, isPS5: card.isPS5, overInternet: overInternet)
        // The running game is only reported on the local network (discovery reply).
        streamingLANConsoleKey = internetTarget == nil ? (card.hostID ?? "", card.hostAddress) : nil
        gameProfileSwitcher.reset()
        currentGame = nil
        autoLoadedProfileName = nil
        if let mac = paired?.serverMAC ?? card.macAddress, settings.preferences.lastConsoleMAC != mac {
            settings.preferences.lastConsoleMAC = mac
        }
        telemetryLogger.info(
            "Qualité \(settings.preferences.useAutomaticQuality ? "automatique" : "manuelle") (\(isWiredNetwork ? "Ethernet" : "Wi-Fi")) : \(profile.resolution.displayName) \(profile.frameRate.displayName) \(profile.bitrateKbps / 1000) Mbps (\(bitrateSource)) \(profile.codec.displayName)",
            subsystem: "Session"
        )

        let config = DSSessionConfiguration(
            platform: card.platform,
            hostAddress: internetTarget == nil ? card.hostAddress : "psn",
            registKey: paired?.registKey ?? Data(count: 16),
            morningKey: paired?.morningKey ?? Data(count: 16),
            videoProfile: profile,
            autoDowngradeProfile: settings.preferences.autoDowngradeBitrate,
            enableKeyboard: settings.preferences.enableRemoteKeyboard,
            enableDualSenseFeatures: settings.preferences.enableDualSenseFeatures,
            requestIDROnFECFailure: settings.preferences.requestIDROnFECFailure,
            maxReportedPacketLoss: 0.015, // FEC absorbs small loss: don't let the console cut bitrate for it
            loginPasscode: paired?.consolePasscode,
            internetTarget: internetTarget
        )

        activeConsoleName = card.title
        lastError = nil
        isConnecting = true
        isStreaming = false
        showPasscodePrompt = false
        passcodeError = false
        showVideoContentProtected = false
        fecRecoveredFrames = 0
        framesLostTotal = 0
        streamBitrateMbps = 0
        packetLossPercent = 0
        latestCounters = (0, 0, 0, 0)
        isAWDLRunning = ds_is_awdl_interface_running()
        statusMessage = internetTarget == nil ? L("Connexion à %@…", card.title) : L("Connexion à %@ via Internet…", card.title)

        videoRenderer.updateCodec(profile.codec)
        videoRenderer.reset()
        latencyReport = LatencyReport()
        frameTimeReport = FrameTimeReport()
        configureEnhancedPresentation(profile: profile)
        recorder.prepare(streamFPS: profile.frameRate.rawValue,
                         keepsReplay: settings.preferences.keepReplay && !isSavingBattery && !standbySessionRunning)

        let session = DSRemotePlaySession(configuration: config, logger: telemetryLogger)

        session.onVideoParameterSets = { [weak self] headerData, _, _ in
            guard let self else { return }
            headerData.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                _ = self.videoRenderer.pushAnnexBFrame(
                    buffer: ptr,
                    size: headerData.count,
                    framesLost: 0
                )
            }
        }

        session.onVideoFrame = { [weak self] frameSlice, meta in
            guard let self, let base = frameSlice.baseAddress else { return true }
            return self.videoRenderer.pushAnnexBFrame(
                buffer: base,
                size: frameSlice.count,
                framesLost: Int32(meta.missingFramesBefore),
                firstPacketNs: meta.firstPacketNs
            )
        }

        session.onAudioConfigured = { [weak self, weak session] channels, sampleRate in
            guard let self else { return }
            let ch = max(1, Int(channels))
            self.activeAudioChannels.withLock { $0 = ch }
            self.activeAudioRate.withLock { $0 = Double(sampleRate) }
            Task { @MainActor [weak self, weak session] in
                // Stopped (or replaced) meanwhile: don't restart the audio engine after the disconnect.
                guard let self, let session, session === self.activeSession else { return }
                self.audioEngine.configure(
                    channels: channels,
                    sampleRate: sampleRate,
                    bufferFrames: self.settings.preferences.audioBufferFrames
                )
                self.audioEngine.setVolume(self.settings.preferences.audioVolume)
                self.audioEngine.setMuted(self.isAudioMuted)
            }
        }

        session.onAudioPCM = { [weak self] pcmPtr, frameCount in
            guard let self else { return }
            let channels = self.activeAudioChannels.withLock { $0 }
            self.audioEngine.enqueuePCM(samples: pcmPtr, sampleCount: frameCount * channels)
            self.recorder.appendAudio(pcmPtr, frames: frameCount, channels: channels, sampleRate: self.activeAudioRate.withLock { $0 },
                                      receivedAt: CACurrentMediaTime())
        }

        session.onEvent = { [weak self, weak session] event in
            Task { @MainActor [weak self, weak session] in
                guard let self else { return }
                // Events reach the main thread later: one from a session that was stopped or replaced
                // meanwhile ("connected", "terminated"…) must not act on the next one. A pairing the
                // console confirmed is still saved.
                if case .autoPaired = event {
                    self.handleSessionEvent(event)
                    return
                }
                guard let session, session === self.activeSession else { return }
                self.handleSessionEvent(event)
            }
        }

        activeSession = session
        controllerManager.router.setSession(session)
        // Without the DualSense functions the console sends plain rumble, which macOS plays by itself.
        if settings.preferences.enableDualSenseFeatures {
            session.onHapticAudio = controllerManager.beginFeedback(
                intensity: settings.preferences.rumbleIntensity, logger: telemetryLogger)
        }
        dualSenseMuteButton.start()
        if settings.preferences.preventMacSleepDuringStream {
            powerManager.setPreventDisplaySleep(true)
        }

        startTelemetryPolling()
        session.start()
    }

    /// Bitrate of the next stream: the user's choice as it is, or the automatic one for this network.
    private func resolveBitrate(of profile: inout DSVideoEncodingProfile, isPS5: Bool, overInternet: Bool) -> String {
        automaticBitrateContext = nil
        let chosen = isPS5 ? settings.preferences.ps5BitrateKbps : settings.preferences.ps4BitrateKbps
        guard chosen <= 0 else { return "débit choisi" }
        let route = StreamRoute(wired: isWiredNetwork, overInternet: overInternet, metered: isExpensiveNetwork)
        let start = AutomaticBitrate.start(base: Int(profile.bitrateKbps), isPS5: isPS5, route: route)
        profile.bitrateKbps = UInt32(start)
        guard let network = NetworkFingerprint.current() else { return "débit automatique" }
        let id = BitrateMemory.id(network: network, isPS5: isPS5, route: route)
        automaticBitrateContext = (id, isPS5, start, route)
        guard let learned = bitrateMemory[id] else { return "débit automatique, réseau nouveau" }
        profile.bitrateKbps = UInt32(min(learned.kbps, AutomaticBitrate.ceiling(isPS5: isPS5, start: start, route: route)))
        return "débit automatique, appris sur ce réseau"
    }

    /// The probe of the path the current stream takes.
    private var latencyProbe: LatencyProbe? {
        usesEnhancedPresentation ? enhancedPresenter?.latencyProbe : videoRenderer.layerProbe
    }

    /// Writes the latency of the whole session, stage by stage, in the log.
    private func recordLatency() {
        guard let report = latencyProbe?.sessionReport(), report.frames > 0 else { return }
        let stages = LatencyStage.allCases.compactMap { stage in
            report[stage].map { String(format: "%@ %.1f / %.1f / %.1f", stage.logName, $0.mean, $0.p95, $0.p99) }
        }
        let end = usesEnhancedPresentation ? "" : ", HDR10 : jusqu'à l'heure d'affichage prévue"
        let counts = usesEnhancedPresentation ? enhancedPresenter?.diagnostics : nil
        telemetryLogger.info("Bilan de latence (\(report.frames) images, ms, moyenne / p95 / p99\(end)) : "
                                + stages.joined(separator: " • ")
                                + (counts.map { " • décodées \($0.decodedFrames), jetées par le tampon (générées comprises) \($0.droppedFrames)" } ?? ""),
                              subsystem: "Session")
        if let counts { telemetryLogger.info(counts.losses.logLine, subsystem: "Session") }
    }

    /// Read directly by the dashboard's graph, at every refresh (nil for HDR10: macOS does not tell).
    var frameTimeLog: FrameTimeLog? { usesEnhancedPresentation ? enhancedPresenter?.frameTimeLog : nil }

    private func publishLatency() {
        let report = latencyProbe?.recentReport() ?? LatencyReport()
        if report != latencyReport { latencyReport = report }
        let times = usesEnhancedPresentation ? enhancedPresenter?.frameTimeLog.report() ?? FrameTimeReport() : FrameTimeReport()
        if times != frameTimeReport { frameTimeReport = times }
    }

    /// End of a stream: writes what really arrived to the log and adjusts the automatic bitrate.
    private func recordStreamQuality(of session: DSRemotePlaySession) {
        let q = session.streamQualitySummary()
        guard q.seconds >= 1 else { return }
        let target = q.consoleTargetKbps > 0 ? ", visé par la console \(q.consoleTargetKbps / 1000) Mbps" : ""
        telemetryLogger.info(String(format: "Bilan du flux : %.0f s en %dp %d FPS, débit demandé %.0f Mbps, reçu %.1f Mbps en moyenne et %.1f Mbps au plus, paquets perdus %.2f %%, images perdues %llu, images réparées %llu",
                                    q.seconds, q.requestedHeight, q.requestedFPS, Double(q.requestedKbps) / 1000, q.averageMbps,
                                    q.sustainedPeakMbps, q.lossRatio * 100, q.lostFrames, q.repairedFrames) + target,
                             subsystem: "Session")
        guard let context = automaticBitrateContext else { return }
        automaticBitrateContext = nil
        guard let learned = AutomaticBitrate.learn(from: q, previous: bitrateMemory[context.id], isPS5: context.isPS5,
                                                   start: context.start, route: context.route) else { return }
        bitrateMemory[context.id] = learned
        if learned.kbps != Int(q.requestedKbps) {
            telemetryLogger.info("Débit automatique : \(learned.kbps / 1000) Mbps à la prochaine partie sur ce réseau", subsystem: "Session")
        }
    }

    /// `waitUntilClosed`: the app is quitting or the Mac is going to sleep. The console (and PSN) must be told
    /// before that: otherwise they keep the session open and refuse the next ones for a while.
    public func disconnect(enterStandby: Bool = false, waitUntilClosed: Bool = false) {
        if !isReconnectionStep { cancelReconnection() }
        wakeAndPlayTask?.cancel()
        wakeAndPlayTask = nil
        internetWakeTask?.cancel()
        internetWakeTask = nil
        wakingConsoleID = nil
        if pendingConnectionAdvice != nil || preplayTestRunning {
            connectionTestTask?.cancel()
            connectionTestTask = nil
            preplayTestRunning = false
        }
        pendingConnectionAdvice = nil
        telemetryTimer?.invalidate()
        telemetryTimer = nil

        controllerManager.router.setSession(nil)
        dualSenseMuteButton.stop()
        if let session = activeSession {
            activeSession = nil
            if isStreaming {
                recordStreamQuality(of: session)
                recordLatency()
            }
            session.stop(enterConsoleStandby: enterStandby, synchronous: waitUntilClosed)
            finishRecordings(wait: waitUntilClosed)
        }
        if reconnection == nil { MiniWindow.shared.leave(appState: self); forgetHeadphoneLoss() }

        micEngine.stop()
        audioEngine.stop()
        videoRenderer.metalPresenter = nil
        enhancedPresenter?.stopDisplayLink()
        enhancedPresenter?.reset()
        // Idle in the menus: give back the GPU memory of the last stream (upscaled textures can
        // weigh 100+ MB at 4K). Compiled shaders are kept for the next session.
        enhancedPresenter?.releaseGPUResources()
        usesEnhancedPresentation = false
        displayedFPS = 0
        generatedFPS = 0
        videoRenderer.reset()
        powerManager.setPreventDisplaySleep(false)
        controllerManager.resetAllFeedback(wait: waitUntilClosed)
        keyboardMapper.stopMonitoring()

        isConnecting = false
        isStreaming = false
        updateNetworkSweep()
        isMicEnabled = false
        micInputLevel = 0
        streamingLANConsoleKey = nil
        gameProfileSwitcher.reset()
        currentGame = nil
        autoLoadedProfileName = nil
        isRemoteKeyboardOpen = false
        showPasscodePrompt = false
        passcodeError = false
        showVideoContentProtected = false
        settings.restorePictureBeforeGame()
        statusMessage = L("Déconnecté")
    }

    /// The stream bar (with its stats) or the diagnostics overlay is on screen: the only places showing
    /// the per-second stream counters.
    private var showsStreamStats: Bool {
        (settings.preferences.showHUDStats && isStreamHUDVisible) || settings.preferences.showVideoDiagnostics
    }

    /// Whether the bar at the top of the stream window is shown (set by the stream window).
    private var isStreamHUDVisible = true
    private var latestCounters: (fec: UInt64, lost: UInt64, mbps: Double, loss: Double) = (0, 0, 0, 0)

    public func setStreamHUDVisible(_ visible: Bool) {
        guard visible != isStreamHUDVisible else { return }
        isStreamHUDVisible = visible
        // Shown again: bring its figures up to date at once, as if they had been updated all along.
        if visible && showsStreamStats {
            if let session = activeSession {
                let snap = session.telemetrySnapshot(), net = session.networkSnapshot()
                latestCounters = (snap.fecRecovered, snap.framesLost, net.bitrateMbps, net.packetLossRatio)
            }
            publishStreamCounters()
            publishPresenterRates()
        }
    }

    private func publishStreamCounters() {
        let c = latestCounters
        if fecRecoveredFrames != c.fec { fecRecoveredFrames = c.fec }
        if framesLostTotal != c.lost { framesLostTotal = c.lost }
        let mbps = (c.mbps * 10).rounded() / 10
        if abs(streamBitrateMbps - mbps) >= 0.1 { streamBitrateMbps = mbps }
        let loss = (c.loss * 1000).rounded() / 10
        if abs(packetLossPercent - loss) >= 0.1 { packetLossPercent = loss }
        if videoStats != latestVideoStats { videoStats = latestVideoStats }
    }

    private func publishPresenterRates() {
        guard usesEnhancedPresentation, let presenter = enhancedPresenter else { return }
        let shown = Int(presenter.presentedFPS.rounded())
        if displayedFPS != shown { displayedFPS = shown }
        let generated = Int(presenter.generatedFPS.rounded())
        if generatedFPS != generated { generatedFPS = generated }
    }

    /// Settings sections showing the live audio / network measurements currently on screen.
    private var liveStatsViewers = 0

    /// Counted: while the pages change, a new controls page can appear before the previous one is gone.
    private var mappingScreens = 0
    func mappingScreenAppeared() {
        mappingScreens += 1
        isMappingControls = true
    }
    func mappingScreenDisappeared() {
        mappingScreens = max(0, mappingScreens - 1)
        isMappingControls = mappingScreens > 0
    }

    public func liveStatsViewerAppeared() {
        liveStatsViewers += 1
        publishLiveStats()
    }

    public func liveStatsViewerDisappeared() {
        liveStatsViewers = max(0, liveStatsViewers - 1)
    }

    private func publishLiveStats() {
        let audio = audioEngine.diagnostics()
        if audio != audioDiagnostics { audioDiagnostics = audio }
        if let rtt = activeSession?.roundTripStats(), rtt != roundTrip { roundTrip = rtt }
    }

    private func startTelemetryPolling() {
        telemetryTimer?.invalidate()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let session = self.activeSession else { return }
                let snap = session.telemetrySnapshot()
                let net = session.networkSnapshot()
                // Only publish real changes, and only while the HUD stats or the diagnostics overlay can
                // show them: every @Published write re-renders every window.
                self.latestCounters = (snap.fecRecovered, snap.framesLost, net.bitrateMbps, net.packetLossRatio)
                self.checkSilence(of: session)
                guard session === self.activeSession else { return }
                self.checkRecordingSpace()
                self.checkControllerBattery()
                let showsStats = self.showsStreamStats
                if showsStats { self.publishStreamCounters() }
                if self.isMicEnabled {
                    let level = self.micEngine.takePeakLevel()
                    if abs(level - self.micInputLevel) > 0.01 { self.micInputLevel = level }
                    let fallback = self.micEngine.isUsingFallbackDevice
                    if fallback != self.micUsesFallbackDevice { self.micUsesFallbackDevice = fallback }
                }
                // A/V sync: audio is played with the same delay after arrival as the picture.
                if self.usesEnhancedPresentation, let presenter = self.enhancedPresenter {
                    self.audioEngine.setVideoLatency(presenter.measuredLatencyMs / 1000)
                } else {
                    self.audioEngine.setVideoLatency(0)
                }
                if self.usesEnhancedPresentation, let presenter = self.enhancedPresenter {
                    let shown = Int(presenter.presentedFPS.rounded())
                    if showsStats { self.publishPresenterRates() }
                    if shown > 0 && self.showVideoContentProtected {
                        self.showVideoContentProtected = false
                    }
                    let diag = presenter.diagnostics
                    if self.settings.preferences.showVideoDiagnostics {
                        self.presenterDiagnostics = diag
                    }
                    self.governOutputResolution(diag)
                }
                if self.latestVideoStats.width > 0 {
                    let src = (width: self.latestVideoStats.width, height: self.latestVideoStats.height, codec: self.latestVideoStats.codecName)
                    if self.lastStreamSource.map({ $0 != src }) ?? true { self.lastStreamSource = src }
                }
                // A/V sync state and RTT are only shown in the diagnostics overlay and in Settings › Audio /
                // Réseau: published only while one of them is on screen (each write re-renders every window).
                if self.settings.preferences.showVideoDiagnostics || self.liveStatsViewers > 0 {
                    self.publishLiveStats()
                }
                if self.settings.preferences.showVideoDiagnostics {
                    self.publishLatency()
                    let cpu = self.cpuSampler.sample()
                    if cpu != self.cpuPercent { self.cpuPercent = cpu }
                    let mb = Self.physicalFootprintMB()
                    if abs(self.memoryFootprintMB - mb) >= 1 { self.memoryFootprintMB = mb }
                    let gpu = Self.gpuUtilization()
                    if gpu != self.gpuUtilizationPercent { self.gpuUtilizationPercent = gpu }
                }
            }
        }
    }

    /// Routes decoded SDR frames through the Metal presenter: its jitter buffer paces every frame on the
    /// display refresh (smooth even without enhancements), and it adds upscaling / frame generation.
    /// HDR10 keeps the native AVSampleBufferDisplayLayer path (EDR tone mapping).
    private func configureEnhancedPresentation(profile: DSVideoEncodingProfile) {
        var preferences = settings.preferences
        if preferences.liftExpiredOutputCeiling() {
            settings.preferences = preferences
            telemetryLogger.info("Sortie automatique : nouvel essai au-dessus de la limite mesurée", subsystem: "Video")
        }
        let enhancement = appliedEnhancement(settings.preferences)
        videoRenderer.configureLayerPacing(streamFPS: profile.frameRate.rawValue, lowLatency: enhancement.lowLatency,
                                           strongPacing: enhancement.strongPacing)
        guard profile.codec != .hevcHDR10 else {
            videoRenderer.metalPresenter = nil
            usesEnhancedPresentation = false
            return
        }
        if enhancedPresenter == nil {
            enhancedPresenter = MetalVideoPresenter()
        }
        guard let presenter = enhancedPresenter else {
            telemetryLogger.info("Rendu Metal indisponible : affichage standard.", subsystem: "Video")
            videoRenderer.metalPresenter = nil
            usesEnhancedPresentation = false
            return
        }
        presenter.reset()
        outputGovernor.reset()
        outputStepDownNote = nil
        DisplayInfo.refresh()
        presenter.streamFPS = profile.frameRate.rawValue
        presenter.screenMaxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        presenter.displayMode = settings.preferences.displayMode
        presenter.configure(enhancement)
        videoRenderer.metalPresenter = presenter
        usesEnhancedPresentation = true
        displayedFPS = 0
        let multiplier = enhancement.frameMultiplier(streamFPS: presenter.streamFPS, screenMaxFPS: presenter.screenMaxFPS)
        telemetryLogger.info("Rendu amélioré : \(enhancement.upscaler.label) (\(enhancement.fsrLevel.rawValue)), sortie \(settings.preferences.effectiveOutputResolution.rawValue), artefacts \(enhancement.artifactReduction.rawValue), débruitage \(enhancement.denoise.rawValue), temporel \(enhancement.temporalDenoise), \(enhancement.frameGeneration.label), ×\(multiplier)", subsystem: "Video")
    }

    /// Automatic output resolution only: when the GPU cannot keep up (see `OutputResolutionGovernor`), steps the
    /// resolution down one preset and remembers it for the next recommendation. Smoothness before sharpness.
    private func governOutputResolution(_ d: PresenterDiagnostics) {
        let prefs = settings.preferences
        // A lightened picture says nothing about what the Mac can hold.
        guard prefs.outputResolution == .automatic, prefs.allowOutputStepDown, !isSavingBattery, !isCooling, !isMiniWindow else { outputGovernor.reset(); return }
        guard outputGovernor.update(processedGPUMs: d.processedGPUMs, refreshPeriodMs: d.refreshPeriodMs,
                                    droppedFrames: d.droppedFrames, interval: 0.5) else { return }
        let current = prefs.effectiveOutputResolution
        let lower = VideoQualityAdvisor.stepDown(from: current, display: DisplayInfo.primary)
        guard let h = lower.size?.height, h >= VideoQualityAdvisor.lowestMeasuredHeight, h < (current.size?.height ?? DisplayInfo.primary.panelHeight) else { return }
        outputStepDownNote = L("Résolution abaissée à %@ : GPU %.1f ms par image pour %.1f ms disponibles, images abandonnées.",
                               lower.label, d.processedGPUMs, d.refreshPeriodMs)
        telemetryLogger.info("Sortie automatique abaissée à \(lower.label) (GPU \(String(format: "%.1f", d.processedGPUMs)) ms / \(String(format: "%.1f", d.refreshPeriodMs)) ms)", subsystem: "Video")
        settings.preferences.rememberOutputCeiling(h, lasting: !batteryMonitor.status.isLow)
    }

    /// Process CPU usage from getrusage deltas (user + system time over wall time).
    struct ProcessCPUSampler {
        private var lastCPU: Double?
        private var lastWall: Double = 0

        static func cpuSeconds() -> Double {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
            func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
            return secs(usage.ru_utime) + secs(usage.ru_stime)
        }

        /// nil on the first call (no interval yet).
        mutating func sample(cpu: Double = cpuSeconds(), wall: Double = CFAbsoluteTimeGetCurrent()) -> Int? {
            defer { lastCPU = cpu; lastWall = wall }
            guard let lastCPU, wall > lastWall else { return nil }
            return Int(((cpu - lastCPU) / (wall - lastWall) * 100).rounded())
        }
    }

    /// "Device Utilization %" of the GPU driver's performance statistics (whole system, not only DualStream).
    nonisolated static func gpuUtilization() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
              let value = stats["Device Utilization %"] as? NSNumber else { return nil }
        return value.intValue
    }

    /// phys_footprint of this process (what Activity Monitor shows as "Memory"), in MB.
    nonisolated static func physicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    public var enhancedPresenterForView: MetalVideoPresenter? {
        usesEnhancedPresentation ? enhancedPresenter : nil
    }

    private func handleSessionEvent(_ event: DSSessionEvent) {
        switch event {
        case .streamConnected where standbySessionRunning:
            let session = activeSession
            Task { @MainActor [weak self] in
                // The same moment as for the PS button: the console finishes opening the session.
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard let self, self.standbySessionRunning, let session, session === self.activeSession else { return }
                self.disconnect(enterStandby: true)
                self.standbySessionSucceeded = true
                self.standbySessionRunning = false
            }

        case .streamConnected:
            directFallbackCardID = nil
            let resumed = reconnection
            if resumed == nil { forgetHeadphoneLoss() }
            cancelReconnection()
            isConnecting = false
            isStreaming = true
            beaconScanner?.setSweeping(false)
            showVideoContentProtected = false
            statusMessage = L("Connecté • %@", activeConsoleName)
            telemetryLogger.info("Flux vidéo/audio actif sur \(activeConsoleName)", subsystem: "Session")
            keyboardMapper.startMonitoring()
            if resumed?.microphoneWasOn ?? settings.preferences.enableMicrophone {
                startMicrophoneIfAllowed()
            }
            if resumed != nil { showStreamNotice(L("Partie reprise"), systemImage: "wifi", seconds: 3) }
            // The Mac may be hot already, from the game before.
            if resumed == nil { unplugAdviceGiven = false }
            adviseUnplugging(after: 4)
            if settings.preferences.openHomeOnConnect, resumed == nil {
                // Leave the console a moment to finish switching to the stream, then show
                // the PlayStation home screen (same as pressing the PS button).
                let session = activeSession
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard let self, self.isStreaming, let session, session === self.activeSession else { return }
                    session.sendHomeButtonCommand()
                    self.telemetryLogger.info("Écran d'accueil PlayStation ouvert", subsystem: "Session")
                }
            }

        case .loginPasscodeRequested(let previousIncorrect):
            showPasscodePrompt = true
            passcodeError = previousIncorrect
            statusMessage = previousIncorrect
                ? L("Code d'accès PlayStation incorrect")
                : L("Code d'accès PlayStation requis")

        case .autoPaired(let updated):
            settings.upsertPairedConsole(updated)

        case .consoleNicknameResolved(let name):
            // A name the user gave the console stays in place of the console's own one.
            if !name.isEmpty, !settings.preferences.consoleNames.values.contains(activeConsoleName) {
                activeConsoleName = name
            }

        case .remoteKeyboardOpened(let initialText):
            remoteKeyboardText = initialText
            isRemoteKeyboardOpen = true

        case .remoteKeyboardTextChanged(let updatedText):
            remoteKeyboardText = updatedText

        case .remoteKeyboardClosed:
            isRemoteKeyboardOpen = false

        case .rumbleChanged(let left, let right):
            controllerManager.applyRumble(left: left, right: right, multiplier: settings.preferences.rumbleIntensity)

        case .adaptiveTriggersUpdated(let leftMode, let leftParams, let rightMode, let rightParams):
            controllerManager.applyTriggerEffects(
                typeLeft: leftMode,
                left: leftParams,
                typeRight: rightMode,
                right: rightParams
            )

        case .lightbarUpdated(let red, let green, let blue):
            controllerManager.applyLEDColor(r: red, g: green, b: blue)

        case .effectIntensityChanged(let haptics, let triggers):
            telemetryLogger.info("Réglages PS5 : vibrations \(haptics), gâchettes \(triggers)", subsystem: "Manette")
            controllerManager.applyIntensity(haptics: haptics, triggers: triggers)

        case .videoContentProtected(let protected):
            showVideoContentProtected = protected

        case .terminated(let reason, let rawDetail):
            // Fixed messages from DualStreamKit are translated here; built ones already are.
            let detail = rawDetail.map { L($0) }
            if reconnection != nil, !Reconnection.isFinal(reason) {
                return reconnectionAttemptFailed(detail ?? reason.localizedSummary)
            }
            if startReconnection(after: reason, detail: detail) { return }
            if let fallbackID = directFallbackCardID, !isStreaming, reason.isUnexpectedError,
               let card = consoleCards.first(where: { $0.id == fallbackID }), let paired = card.pairedConsole {
                // PSN could not reach this PS4: try its public address (port forwarding) once.
                directFallbackCardID = nil
                let psnReason = (detail?.isEmpty == false) ? detail! : reason.localizedSummary
                telemetryLogger.warning("PS4 via PSN impossible (\(psnReason)) : essai par l'adresse publique", subsystem: "Session")
                disconnect(enterStandby: false)
                psnFailureDetail = psnReason
                beginSearching(card)
                statusMessage = L("PSN n'a pas pu joindre la PS4, essai par son adresse publique…")
                // It may still be starting after the wake signal: wait for it instead of failing at once.
                wakeAndPlayTask = Task { @MainActor [weak self] in
                    await self?.wakeThenConnect(card, paired: paired)
                }
                return
            }
            directFallbackCardID = nil
            let publicAttemptFailed = directPublicAttemptCardID != nil && !isStreaming && reason.isUnexpectedError
            let psnReason = psnFailureDetail
            directPublicAttemptCardID = nil
            psnFailureDetail = nil
            var msg: String
            switch reason {
            case .remotePlayAlreadyInUse, .remotePlayCrashedOnConsole, .pairingFailed, .protocolVersionMismatch:
                msg = (detail?.isEmpty == false) ? detail! : reason.localizedSummary
            default:
                msg = detail?.isEmpty == false ? "\(reason.localizedSummary) (\(detail!))" : reason.localizedSummary
            }
            if publicAttemptFailed {
                msg = Self.publicAddressFailureMessage(directError: msg, psnReason: psnReason)
            }
            if reason.isUnexpectedError {
                lastError = msg
            }
            disconnect(enterStandby: false)
            statusMessage = msg
            standbySessionRunning = false
        }
    }

    // MARK: - Rest mode without a game (Raccourcis)

    func startStandbySession(_ card: ConsoleCardModel) {
        guard let paired = card.pairedConsole else { return }
        standbySessionSucceeded = false
        standbySessionRunning = true
        connectDirectly(to: card, paired: paired)
    }

    func cancelStandbySession() {
        standbySessionRunning = false
        disconnect(enterStandby: false)
    }

    // MARK: - Stream Interactive Controls

    public func requestIDRKeyframe() {
        activeSession?.requestIDRKeyframe()
    }

    public func submitLoginPasscode(_ passcode: String) {
        showPasscodePrompt = false
        passcodeError = false
        activeSession?.submitLoginPasscode(passcode)
    }

    public func toggleAudioMute() {
        isMutedForHeadphones = false
        isAudioMuted.toggle()
        settings.preferences.isAudioMuted = isAudioMuted
        audioEngine.setMuted(isAudioMuted)
    }

    /// Whole picture, filled (edges cut), stretched, then whole again. Applied live and remembered.
    public func cycleDisplayMode() {
        let mode = settings.preferences.displayMode.next
        settings.preferences.displayMode = mode
        showStreamNotice(mode.notice, systemImage: mode.systemImage)
    }

    public func toggleMicrophone() {
        if !isMicEnabled {
            startMicrophoneIfAllowed()
        } else {
            isMicMuted.toggle()
            settings.preferences.isMicMuted = isMicMuted
            micEngine.setMuted(isMicMuted)
            activeSession?.setMicrophoneMuted(isMicMuted)
            showMicrophoneNotice()
        }
    }

    private func showMicrophoneNotice() {
        showStreamNotice(isMicMuted ? L("Micro coupé") : L("Micro activé"),
                         systemImage: isMicMuted ? "mic.slash.fill" : "mic.fill")
    }

    /// Shows `text` over the stream for a moment (a newer message replaces it).
    public func showStreamNotice(_ text: String, systemImage: String, seconds: Double = 2) {
        streamNoticeTask?.cancel()
        streamNotice = StreamNotice(text: text, systemImage: systemImage)
        streamNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.streamNotice = nil
        }
    }

    private func startMicrophoneIfAllowed() {
        guard let currentSession = activeSession else { return }
        micEngine.setPreferredDevice(uid: settings.preferences.microphoneDeviceUID)
        micEngine.setGain(settings.preferences.microphoneGain)
        micEngine.setCleaning(settings.preferences.cleansVoice, reference: audioEngine.echoReference)
        micEngine.setMuted(false)
        Task { [weak self, weak currentSession] in
            guard let self else { return }
            let outcome = await self.micEngine.requestPermissionAndStart { [weak currentSession, recorder] pcmPtr in
                guard let session = currentSession else { return }
                let buffer = UnsafeBufferPointer(start: pcmPtr, count: MicrophoneCaptureEngine.samplesPerFrame)
                session.submitMicrophonePCM(buffer)
                recorder.appendMicrophone(buffer)
            }
            await MainActor.run {
                // If the session disconnected while macOS was prompting for microphone permission, tear down immediately.
                guard let currentSession, self.activeSession === currentSession, self.isStreaming else {
                    self.micEngine.stop()
                    self.isMicEnabled = false
                    return
                }
                switch outcome {
                case .started:
                    self.micUsesFallbackDevice = self.micEngine.isUsingFallbackDevice
                    self.isMicEnabled = true
                    self.isMicMuted = false
                    self.settings.preferences.isMicMuted = false
                    self.activeSession?.setMicrophoneMuted(false)
                    self.showMicrophoneNotice()
                case .permissionDenied:
                    self.isMicEnabled = false
                    self.lastError = L("macOS n'a pas autorisé l'accès au micro.")
                    self.showStreamNotice(L("Micro indisponible : macOS n'a pas donné l'autorisation"), systemImage: "mic.slash.fill")
                case .hardwareUnavailable:
                    self.isMicEnabled = false
                    self.lastError = L("Aucun micro utilisable sur ce Mac.")
                    self.showStreamNotice(L("Micro indisponible"), systemImage: "mic.slash.fill")
                }
            }
        }
    }

    // MARK: - Control profile per game

    /// Game shown in the profiles page to link: the one being played, or the one running on a console
    /// of the local network.
    public var detectedGame: RunningGame? {
        if let currentGame { return currentGame }
        return discoveredBeacons.lazy
            .filter { !$0.runningAppName.isEmpty }
            .map { RunningGame(name: $0.runningAppName, titleID: $0.runningAppTitleID) }
            .first
    }

    /// Called on every discovery reply batch (every ~2.5 s): follows the game on the console being played
    /// and loads its linked profile once it has been reported twice in a row.
    private func handleRunningGameReport() {
        guard isStreaming || isConnecting, let key = streamingLANConsoleKey else { return }
        let beacon = discoveredBeacons.first { b in
            (!key.hostID.isEmpty && b.hostID == key.hostID.lowercased()) || b.hostAddress == key.address
        }
        // No reply this round: keep what we know (a missed UDP reply is not a change of game).
        guard let beacon else { return }
        let game = beacon.runningAppName.isEmpty ? nil : RunningGame(name: beacon.runningAppName, titleID: beacon.runningAppTitleID)
        if currentGame != game { currentGame = game }
        followGamePicture(game)
        let prefs = settings.preferences
        guard let profileID = gameProfileSwitcher.observe(game, links: prefs.gameControlProfileLinks,
                                                          profiles: prefs.controlProfiles,
                                                          activeProfileID: prefs.activeControlProfileID,
                                                          enabled: prefs.autoSwitchControlProfileByGame),
              let profile = prefs.controlProfiles.first(where: { $0.id == profileID }) else { return }
        // Only the active profile changes: no profile is ever edited or replaced.
        settings.preferences.activeControlProfileID = profileID
        let name = profile.kind == .user ? profile.name : L(profile.name)
        autoLoadedProfileName = name
        telemetryLogger.info("Profil de commandes « \(name) » chargé pour \(game?.name ?? "?")", subsystem: "Input")
    }

    /// Links `game` to `profileID` (replacing that game's previous link only).
    public func linkGame(_ game: RunningGame, to profileID: UUID) {
        var links = settings.preferences.gameControlProfileLinks
        if let existing = GameProfileMatcher.link(for: game, in: links, profiles: settings.preferences.controlProfiles)
            ?? links.first(where: { GameProfileMatcher.normalize($0.gameName) == GameProfileMatcher.normalize(game.name) }),
           let i = links.firstIndex(where: { $0.id == existing.id }) {
            links[i].profileID = profileID
            if links[i].titleID == nil { links[i].titleID = game.titleID }
        } else {
            links.append(GameControlProfileLink(gameName: game.name, titleID: game.titleID, profileID: profileID))
        }
        settings.preferences.gameControlProfileLinks = links
        // The game being played now: apply at once.
        if currentGame?.key == game.key, settings.preferences.autoSwitchControlProfileByGame {
            settings.preferences.activeControlProfileID = profileID
        }
    }

    /// The service was declined this launch: do not ask again before the next launch.
    private var awdlPromptDeclined = false
    /// Setting value last applied to the AirDrop service.
    private var appliedAutoSuppressAWDL: Bool?

    /// On Wi-Fi, AirDrop / Handoff (AWDL) pulls the radio off the router's channel for ~100 ms
    /// about twice a second: the main cause of stutter. A system service, installed once, keeps it off
    /// while DualStream is open on Wi-Fi (see `AWDLSuppressor`). Called when the app opens, on network
    /// changes and before streaming.
    func setUpAWDLService() {
        // Only in the menu bar (no window, no stream): AirDrop stays on.
        if isInBackground {
            awdlSuppressor.pause()
            refreshAWDLState()
            return
        }
        guard settings.preferences.autoSuppressAWDL else {
            // Off: the flag keeps AirDrop on without a password, even if the service is still installed.
            awdlSuppressor.pause()
            refreshAWDLState()
            return
        }
        awdlSuppressor.resume()
        if !awdlSuppressor.isInstalled, !isWiredNetwork, !awdlPromptDeclined {
            if let error = awdlSuppressor.install() {
                awdlPromptDeclined = true
                if error != L("Opération annulée.") { lastError = error }
            } else {
                telemetryLogger.info("Service AirDrop / AWDL installé : coupé tant que DualStream est ouvert en Wi-Fi", subsystem: "Réseau")
            }
        }
        refreshAWDLState()
    }

    /// Whether AirDrop is kept off now, and (shortly after, when the service had time to act) whether it runs.
    func refreshAWDLState() {
        let active = settings.preferences.autoSuppressAWDL && awdlSuppressor.isInstalled && !awdlSuppressor.isPaused && !isWiredNetwork
        if isAWDLSuppressed != active { isAWDLSuppressed = active }
        isAWDLRunning = ds_is_awdl_interface_running()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self else { return }
            let running = ds_is_awdl_interface_running()
            if self.isAWDLRunning != running { self.isAWDLRunning = running }
        }
    }

    private func prepareWiFiForStreaming() {
        setUpAWDLService()
    }

    /// "Couper" button: installs the service if needed (asks again even if it was declined).
    public func suppressAWDL() {
        awdlPromptDeclined = false
        setUpAWDLService()
        if isAWDLSuppressed { telemetryLogger.info("AirDrop / AWDL coupé tant que DualStream est ouvert", subsystem: "Réseau") }
    }

    /// "Réactiver" button: AirDrop back on until the next launch of DualStream.
    public func restoreAWDL() {
        awdlSuppressor.pause()
        refreshAWDLState()
        telemetryLogger.info("AirDrop / AWDL réactivé", subsystem: "Réseau")
    }

    /// The setting was turned on or off: start the service, or remove it.
    private func applyAutoSuppressAWDL(_ on: Bool) {
        defer { appliedAutoSuppressAWDL = on }
        guard let previous = appliedAutoSuppressAWDL, previous != on else { return }
        if on {
            awdlPromptDeclined = false
            setUpAWDLService()
        } else {
            awdlSuppressor.pause()
            refreshAWDLState()
            if awdlSuppressor.isInstalled || FileManager.default.fileExists(atPath: AWDLSuppressor.scriptPath) {
                // Cancelled: the service stays, but the flag keeps AirDrop on.
                if awdlSuppressor.uninstall() == nil {
                    telemetryLogger.info("Service AirDrop / AWDL retiré", subsystem: "Réseau")
                }
                refreshAWDLState()
            }
        }
    }

    public func sendPSButton() {
        activeSession?.sendHomeButtonCommand()
    }

    public func submitRemoteKeyboard(_ text: String) {
        activeSession?.submitRemoteKeyboardText(text)
    }

    public func closeRemoteKeyboard(accepted: Bool) {
        activeSession?.closeRemoteKeyboard(accepted: accepted)
        isRemoteKeyboardOpen = false
    }

    public func clearLogs() {
        pendingLogs.withLock { $0.removeAll() }
        logs.removeAll()
    }

    // MARK: - Input Forwarding

    public func handleMouseDown(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming, viewSize.width > 0, viewSize.height > 0 else { return }
        // First click on the picture locks the cursor (mouse → stick); it presses nothing.
        if keyboardMapper.wantsCursorCapture {
            keyboardMapper.captureCursor(in: event.window)
            return
        }
        if keyboardMapper.handleMouseButton(event.buttonNumber, down: true, window: event.window) { return }
        guard keyboardMapper.profile.mouse.moveTarget == .touchpad, event.buttonNumber <= 1 else { return }
        let pt = event.locationInWindow
        let nx = max(0, min(1, pt.x / viewSize.width))
        let ny = max(0, min(1, 1.0 - (pt.y / viewSize.height)))
        keyboardMapper.handleTouchpadMouseDown(normalizedX: nx, normalizedY: ny, clickButton: event.type == .rightMouseDown)
    }

    public func handleMouseUp(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming else { return }
        if keyboardMapper.handleMouseButton(event.buttonNumber, down: false, window: event.window) { return }
        keyboardMapper.handleTouchpadMouseUp()
    }

    public func handleScroll(_ event: NSEvent) {
        guard isStreaming else { return }
        keyboardMapper.handleScroll(deltaY: event.scrollingDeltaY)
    }

    public func handleMouseDragged(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming, viewSize.width > 0, viewSize.height > 0,
              keyboardMapper.profile.mouse.moveTarget == .touchpad, event.buttonNumber <= 1 else { return }
        let pt = event.locationInWindow
        let nx = max(0, min(1, pt.x / viewSize.width))
        let ny = max(0, min(1, 1.0 - (pt.y / viewSize.height)))
        keyboardMapper.handleTouchpadMouseMoved(normalizedX: nx, normalizedY: ny)
    }

    private func pushCombinedGamepadState() {
        controllerManager.router.keyboardChanged(keyboardMapper.currentState())
    }
}


/// A short message shown over the stream.
public struct StreamNotice: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let text: String
    public let systemImage: String
}

import Foundation
import SwiftUI
import AppKit
import Combine
import DualStreamKit
import DualStreamCrypto

@MainActor
public final class AppState: ObservableObject {
    public var settings = SettingsStore()
    public let updateManager = UpdateManager.shared
    public let videoRenderer: VideoToolboxRenderer
    public let audioEngine = AudioOutputEngine()
    public let micEngine = MicrophoneCaptureEngine()
    public let controllerManager = GameControllerManager()
    public let keyboardMapper = KeyboardMouseMapper(keyMap: SettingsStore.defaultKeyMap)
    public let powerManager = MacPowerManager()
    public let telemetryLogger = DSTelemetryLogger()

    @Published public var discoveredBeacons: [DSDiscoveredBeacon] = []
    @Published public var cloudConsoles: [DSCloudConsoleEntry] = []
    @Published public var isRefreshingCloudConsoles: Bool = false
    @Published public var cloudSyncError: String? = nil
    @Published public var consoleCards: [ConsoleCardModel] = []
    @Published public var activeConsoleName: String = ""
    @Published public var activeHostAddress: String = ""

    @Published public var isConnecting: Bool = false
    @Published public var isStreaming: Bool = false
    @Published public var statusMessage: String = "Prêt"
    @Published public var lastError: String? = nil

    @Published public var videoStats = VideoStreamStats()
    @Published public var fecRecoveredFrames: UInt64 = 0
    @Published public var framesLostTotal: UInt64 = 0
    @Published public var isWaitingForIDR: Bool = false
    @Published public var isAWDLRunning: Bool = false

    @Published public var logs: [DSLogRecord] = []
    @Published public var isAudioMuted: Bool = false
    @Published public var isMicEnabled: Bool = false
    @Published public var isMicMuted: Bool = true
    @Published public var isRemoteKeyboardOpen: Bool = false
    @Published public var remoteKeyboardText: String = ""
    @Published public var showPasscodePrompt: Bool = false
    @Published public var passcodeError: Bool = false
    @Published public var showVideoContentProtected: Bool = false

    private var beaconScanner: DSConsoleBeaconScanner?
    private var activeSession: DSRemotePlaySession?
    private var activeAudioChannels: Int = 2
    private var activeConsoleMAC: Data?
    private var telemetryTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    private var lastControllerState = DSGamepadState()
    private var lastKeyboardState = DSGamepadState()

    public init() {
        let initialCodec = settings.preferences.localPS5Profile.codec
        self.videoRenderer = VideoToolboxRenderer(codec: initialCodec)
        self.isAudioMuted = settings.preferences.isAudioMuted
        self.isMicMuted = settings.preferences.isMicMuted
        self.isAWDLRunning = ds_is_awdl_interface_running()

        telemetryLogger.severityMask = settings.effectiveLogMask
        telemetryLogger.setSink { [weak self] record in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logs.append(record)
                if self.logs.count > 500 {
                    self.logs.removeFirst(self.logs.count - 500)
                }
            }
        }

        keyboardMapper.keyMap = settings.preferences.keyMap
        audioEngine.setVolume(settings.preferences.audioVolume)
        audioEngine.setMuted(settings.preferences.isAudioMuted)

        videoRenderer.onStatsUpdated = { [weak self] stats in
            Task { @MainActor [weak self] in
                self?.videoStats = stats
            }
        }
        videoRenderer.onRequestIDR = { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeSession?.requestIDRKeyframe()
            }
        }

        controllerManager.onStateChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.pushCombinedGamepadState()
            }
        }

        keyboardMapper.onStateChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.pushCombinedGamepadState()
            }
        }

        powerManager.onSystemWillSleep = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming || self.isConnecting else { return }
                self.disconnect(enterStandby: false)
            }
        }

        settings.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        settings.$preferences
            .sink { [weak self] prefs in
                guard let self else { return }
                self.telemetryLogger.severityMask = self.settings.effectiveLogMask
                self.audioEngine.setVolume(prefs.audioVolume)
                self.audioEngine.setMuted(prefs.isAudioMuted)
                self.isAudioMuted = prefs.isAudioMuted
                self.keyboardMapper.keyMap = prefs.keyMap
                self.beaconScanner?.setManualEndpoints(prefs.manualEntries.map(\.hostAddress))
                self.rebuildConsoleCards()
            }
            .store(in: &cancellables)

        rebuildConsoleCards()
        startDiscovery()
        if settings.preferences.psnCredentials != nil {
            refreshPSNCloudConsoles()
        }
    }

    // MARK: - PSN Cloud Console Sync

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
                    }
                }

                let fetched = try await DSPSNCloudService.fetchCloudConsoles(accessToken: activeCreds.accessToken)
                await MainActor.run {
                    self.cloudConsoles = fetched
                    self.isRefreshingCloudConsoles = false
                    self.cloudSyncError = nil
                    self.telemetryLogger.info("Compte PSN synchronisé : \(fetched.count) console(s) détectée(s)", subsystem: "PSN")
                    self.rebuildConsoleCards()
                }
            } catch {
                await MainActor.run {
                    self.isRefreshingCloudConsoles = false
                    self.cloudSyncError = error.localizedDescription
                    self.telemetryLogger.warning("Synchronisation PSN Cloud : \(error.localizedDescription)", subsystem: "PSN")
                    self.rebuildConsoleCards()
                }
            }
        }
    }

    // MARK: - LAN Console Discovery & Wake

    public func startDiscovery() {
        guard beaconScanner == nil else { return }
        let scanner = DSConsoleBeaconScanner()
        scanner.setManualEndpoints(settings.preferences.manualEntries.map(\.hostAddress))
        scanner.onBeaconsUpdated = { [weak self] beacons in
            Task { @MainActor [weak self] in
                self?.discoveredBeacons = beacons
                self?.rebuildConsoleCards()
            }
        }
        scanner.start()
        beaconScanner = scanner
        telemetryLogger.info("Recherche réseau LAN démarrée (UDP 987 / 9302)", subsystem: "Discovery")
    }

    public func stopDiscovery() {
        beaconScanner?.stop()
        beaconScanner = nil
    }

    public func wakeConsole(_ card: ConsoleCardModel) {
        guard let paired = card.pairedConsole else {
            lastError = "Veuillez d'abord associer cette console avant de la réveiller."
            return
        }
        let host = card.hostAddress
        let isPS5 = card.isPS5
        let registKey = paired.registKey
        statusMessage = "Envoi du signal de réveil à \(card.name)…"
        telemetryLogger.info("Envoi Wake-on-LAN vers \(host) (PS5=\(isPS5))", subsystem: "Discovery")

        Task.detached(priority: .userInitiated) {
            do {
                try DSConsoleBeaconScanner.sendWakeupSignal(
                    hostAddress: host,
                    registKey: registKey,
                    isPS5: isPS5
                )
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastError = "Échec du réveil : \(error.localizedDescription)"
                }
            }
        }
    }

    private func rebuildConsoleCards() {
        var cards: [ConsoleCardModel] = []
        var matchedManualIDs = Set<UUID>()
        var matchedPairedMACs = Set<Data>()
        var matchedCloudIDs = Set<String>()

        // 1. Consoles discovered on LAN (enriched with paired + manual + PSN Cloud metadata)
        for beacon in discoveredBeacons {
            let mac = beacon.macAddressBytes
            let paired = settings.pairedConsole(forMAC: mac)
                ?? settings.pairedConsole(forNickname: beacon.hostName)
            let effectiveMAC = mac ?? paired?.serverMAC
            let manualMatch = settings.preferences.manualEntries.first {
                $0.hostAddress == beacon.hostAddress || (effectiveMAC != nil && $0.registeredMAC == effectiveMAC)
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
                hostID: beacon.hostID.isEmpty ? nil : beacon.hostID,
                macAddress: effectiveMAC,
                pairedConsole: paired,
                isManual: manualMatch != nil,
                manualEntryID: manualMatch?.id,
                isAvailableOnLAN: true,
                isCloudLinked: cloudMatch != nil,
                cloudStatus: cloudMatch?.status
            ))
        }

        // 2. Consoles linked to the signed-in PSN account (visible even off-LAN)
        for cloud in cloudConsoles where !matchedCloudIDs.contains(cloud.id) {
            let cloudMAC = cloud.macAddressBytes
            let paired = settings.pairedConsole(forMAC: cloudMAC)
                ?? settings.pairedConsole(forNickname: cloud.name)
            let effectiveMAC = cloudMAC ?? paired?.serverMAC
            let manualMatch = settings.preferences.manualEntries.first {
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
                isCloudLinked: true,
                cloudStatus: cloud.status
            ))
        }

        // 3. Manual endpoints not yet matched
        for entry in settings.preferences.manualEntries where !matchedManualIDs.contains(entry.id) {
            let paired = settings.pairedConsole(forMAC: entry.registeredMAC)
            if let paired { matchedPairedMACs.insert(paired.serverMAC) }
            let platform = paired?.platform ?? .ps5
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
        for paired in settings.preferences.pairedConsoles where !matchedPairedMACs.contains(paired.serverMAC) {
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

        consoleCards = cards
    }

    // MARK: - Pairing & Manual Endpoints

    public func pairConsole(
        hostAddress: String,
        platform: DSConsolePlatform,
        pinCodeString: String,
        consolePasscode: String?
    ) async throws -> DSPairedConsole {
        guard let accountIDBytes = settings.activeAccountIDBytes else {
            throw DualStreamError.pairingFailed("Compte PSN non configuré. Connectez votre compte PSN dans la barre latérale.")
        }
        let digits = pinCodeString.filter(\.isNumber)
        guard digits.count == 8, let pinCode = UInt32(digits) else {
            throw DualStreamError.pairingFailed("Le code PIN doit contenir exactement 8 chiffres.")
        }

        let paired = try await DSConsolePairingClient.pairConsole(
            hostAddress: hostAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            broadcast: hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            platform: platform,
            accountIDBytes: accountIDBytes,
            pinCode: pinCode,
            consolePasscode: consolePasscode?.isEmpty == true ? nil : consolePasscode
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

    public func removeManualEndpoint(id: UUID) {
        settings.removeManualEndpoint(id: id)
        rebuildConsoleCards()
    }

    public func removePairedConsole(mac: Data) {
        settings.removePairedConsole(mac: mac)
        rebuildConsoleCards()
    }

    // MARK: - Remote Play Session Lifecycle

    public func connect(to card: ConsoleCardModel) {
        guard let paired = card.pairedConsole else {
            lastError = "Cette console n'est pas encore associée. Cliquez sur « Associer » avec le code PIN à 8 chiffres."
            return
        }
        guard card.hasReachableHost else {
            lastError = "Adresse IP non détectée pour \(card.name) (hors réseau local). Ajoutez son IP manuelle ou connectez-vous au même réseau."
            return
        }

        disconnect(enterStandby: false)

        let profile = settings.videoProfile(isPS5: card.isPS5)
        var muteFlags: DSMediaMuteFlags = []
        if settings.preferences.isAudioMuted {
            muteFlags.insert(.audioMuted)
        }

        let config = DSSessionConfiguration(
            platform: card.platform,
            hostAddress: card.hostAddress,
            registKey: paired.registKey,
            morningKey: paired.morningKey,
            videoProfile: profile,
            autoDowngradeProfile: settings.preferences.autoDowngradeBitrate,
            mediaMuteFlags: muteFlags,
            enableKeyboard: settings.preferences.enableRemoteKeyboard,
            enableDualSenseFeatures: settings.preferences.enableDualSenseFeatures,
            requestIDROnFECFailure: settings.preferences.requestIDROnFECFailure,
            maxReportedPacketLoss: 0.015,
            loginPasscode: paired.consolePasscode
        )

        activeConsoleName = card.name
        activeHostAddress = card.hostAddress
        activeConsoleMAC = paired.serverMAC
        lastError = nil
        isConnecting = true
        isStreaming = false
        showPasscodePrompt = false
        passcodeError = false
        showVideoContentProtected = false
        fecRecoveredFrames = 0
        framesLostTotal = 0
        isWaitingForIDR = false
        isAWDLRunning = ds_is_awdl_interface_running()
        statusMessage = "Connexion sécurisée à \(card.name) (\(card.hostAddress))…"

        videoRenderer.updateCodec(profile.codec)
        videoRenderer.reset()

        let session = DSRemotePlaySession(configuration: config, logger: telemetryLogger)

        session.onVideoParameterSets = { [weak self] headerData, _, _ in
            guard let self else { return }
            headerData.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                _ = self.videoRenderer.pushAnnexBFrame(
                    buffer: ptr,
                    size: headerData.count,
                    framesLost: 0,
                    frameRecovered: false
                )
            }
        }

        session.onVideoFrame = { [weak self] frameSlice, meta in
            guard let self, let base = frameSlice.baseAddress else { return true }
            return self.videoRenderer.pushAnnexBFrame(
                buffer: base,
                size: frameSlice.count,
                framesLost: Int32(meta.missingFramesBefore),
                frameRecovered: meta.recoveredViaFEC
            )
        }

        session.onAudioConfigured = { [weak self] channels, sampleRate in
            guard let self else { return }
            let ch = max(1, Int(channels))
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeAudioChannels = ch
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
            self.audioEngine.enqueuePCM(samples: pcmPtr, sampleCount: frameCount * self.activeAudioChannels)
        }

        session.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleSessionEvent(event)
            }
        }

        activeSession = session
        if settings.preferences.preventMacSleepDuringStream {
            powerManager.setPreventDisplaySleep(true)
        }

        startTelemetryPolling()
        session.start()
    }

    public func disconnect(enterStandby: Bool = false) {
        telemetryTimer?.invalidate()
        telemetryTimer = nil

        if let session = activeSession {
            activeSession = nil
            session.stop(enterConsoleStandby: enterStandby)
        }

        micEngine.stop()
        audioEngine.stop()
        videoRenderer.reset()
        powerManager.setPreventDisplaySleep(false)
        controllerManager.resetAllFeedback()
        keyboardMapper.stopMonitoring()

        isConnecting = false
        isStreaming = false
        isMicEnabled = false
        isRemoteKeyboardOpen = false
        showPasscodePrompt = false
        passcodeError = false
        showVideoContentProtected = false
        statusMessage = "Déconnecté"
    }

    private func startTelemetryPolling() {
        telemetryTimer?.invalidate()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let session = self.activeSession else { return }
                let snap = session.telemetrySnapshot()
                self.fecRecoveredFrames = snap.fecRecovered
                self.framesLostTotal = snap.framesLost
                self.isWaitingForIDR = snap.waitingForIDR
            }
        }
    }

    private func handleSessionEvent(_ event: DSSessionEvent) {
        switch event {
        case .streamConnected:
            isConnecting = false
            isStreaming = true
            statusMessage = "Connecté • \(activeConsoleName)"
            telemetryLogger.info("Flux vidéo/audio actif sur \(activeConsoleName)", subsystem: "Session")
            keyboardMapper.startMonitoring()
            if settings.preferences.enableMicrophone {
                startMicrophoneIfAllowed()
            }

        case .loginPasscodeRequested(let previousIncorrect):
            showPasscodePrompt = true
            passcodeError = previousIncorrect
            statusMessage = previousIncorrect
                ? "Code d'accès PlayStation incorrect"
                : "Code d'accès PlayStation requis"

        case .autoPaired(let updated):
            settings.upsertPairedConsole(updated)

        case .consoleNicknameResolved(let name):
            if !name.isEmpty {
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

        case .videoContentProtected(let protected):
            showVideoContentProtected = protected

        case .fecUnrecoverableFrame:
            videoRenderer.recordFECFailure()

        case .terminated(let reason, let detail):
            let msg = detail?.isEmpty == false ? "\(reason.localizedSummary) (\(detail!))" : reason.localizedSummary
            if reason.isUnexpectedError {
                lastError = msg
            }
            disconnect(enterStandby: false)
            statusMessage = msg

        default:
            break
        }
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
        isAudioMuted.toggle()
        settings.preferences.isAudioMuted = isAudioMuted
        audioEngine.setMuted(isAudioMuted)
    }

    public func toggleMicrophone() {
        if !isMicEnabled {
            startMicrophoneIfAllowed()
        } else {
            isMicMuted.toggle()
            settings.preferences.isMicMuted = isMicMuted
            activeSession?.setMicrophoneMuted(isMicMuted)
        }
    }

    private func startMicrophoneIfAllowed() {
        let currentSession = activeSession
        Task { [weak self, weak currentSession] in
            guard let self else { return }
            let started = await self.micEngine.requestPermissionAndStart { [weak currentSession] pcmPtr in
                guard let session = currentSession else { return }
                let buffer = UnsafeBufferPointer(start: pcmPtr, count: MicrophoneCaptureEngine.samplesPerFrame)
                session.submitMicrophonePCM(buffer)
            }
            await MainActor.run {
                self.isMicEnabled = started
                if started {
                    self.isMicMuted = false
                    self.settings.preferences.isMicMuted = false
                    self.activeSession?.setMicrophoneMuted(false)
                } else {
                    self.lastError = "Autorisation microphone refusée par macOS."
                }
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
        logs.removeAll()
    }

    // MARK: - Input Forwarding

    public func handleMouseDown(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming, viewSize.width > 0, viewSize.height > 0 else { return }
        let pt = event.locationInWindow
        let nx = max(0, min(1, pt.x / viewSize.width))
        let ny = max(0, min(1, 1.0 - (pt.y / viewSize.height)))
        keyboardMapper.handleTouchpadMouseDown(normalizedX: nx, normalizedY: ny, clickButton: event.type == .rightMouseDown)
    }

    public func handleMouseUp(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming else { return }
        keyboardMapper.handleTouchpadMouseUp()
    }

    public func handleMouseDragged(_ event: NSEvent, viewSize: CGSize) {
        guard isStreaming, viewSize.width > 0, viewSize.height > 0 else { return }
        let pt = event.locationInWindow
        let nx = max(0, min(1, pt.x / viewSize.width))
        let ny = max(0, min(1, 1.0 - (pt.y / viewSize.height)))
        keyboardMapper.handleTouchpadMouseMoved(normalizedX: nx, normalizedY: ny)
    }

    private func pushCombinedGamepadState() {
        guard let session = activeSession else { return }
        let combined = DSGamepadState.merged(
            controllerManager.combinedControllerState(),
            keyboardMapper.currentState()
        )
        session.updateGamepadState(combined)
    }
}

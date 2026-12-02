import Foundation
import SwiftUI
import ChiakiCore
import CChiaki

@MainActor
public final class AppState: ObservableObject {
    public let settingsStore = SettingsStore()
    public let logger: ChiakiLogger
    public let discoveryManager: ChiakiDiscoveryManager
    public let registrationService = ChiakiRegistrationService()
    public let psnAuthService = PSNAuthService()
    public let gameControllerManager = GameControllerManager()
    public let keyboardMouseMapper = KeyboardMouseMapper()
    public let powerManager = MacPowerManager()

    public let videoRenderer: VideoToolboxRenderer
    public let audioEngine = AudioOutputEngine()
    public let micEngine = MicrophoneCaptureEngine()

    @Published public private(set) var discoveredHosts: [ChiakiDiscoveredHost] = []
    @Published public private(set) var psnConsoles: [PSNRemoteConsole] = []
    @Published public private(set) var logEntries: [ChiakiLogEntry] = []

    @Published public var isStreaming = false
    @Published public var isConnecting = false
    @Published public var isConnected = false
    @Published public var streamStatusMessage = ""
    @Published public var activeConsoleName = ""
    @Published public var streamErrorTitle: String?
    @Published public var streamErrorMessage: String?

    @Published public var loginPinRequested = false
    @Published public var loginPinIncorrect = false
    @Published public var cantDisplay = false
    @Published public var isMicMuted = true
    @Published public var streamMenuOpen = false
    @Published public var showDisconnectPrompt = false

    @Published public var videoStats = VideoStreamStats()
    @Published public var measuredBitrateMbps: Double = 0

    @Published public var keyboardDialogOpen = false
    @Published public var keyboardPromptText = ""

    private var activeSession: ChiakiSessionController?
    private var statsTimer: Timer?
    private var rumbleMultiplier: Float = 1.0
    private var ps5RumbleDisabled = false
    private var ps5TriggersDisabled = false

    public init() {
        let log = ChiakiLogger(levelMask: settingsStore.logLevelMask)
        self.logger = log
        self.discoveryManager = ChiakiDiscoveryManager(logger: log)
        self.videoRenderer = VideoToolboxRenderer(codec: .h265)

        log.onLog = { [weak self] entry in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logEntries.append(entry)
                if self.logEntries.count > 1000 {
                    self.logEntries.removeFirst(self.logEntries.count - 1000)
                }
            }
        }

        discoveryManager.onHostsUpdated = { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.discoveredHosts = hosts
            }
        }

        gameControllerManager.onStateChanged = { [weak self] in
            self?.sendCombinedControllerState()
        }

        keyboardMouseMapper.onStateChanged = { [weak self] in
            self?.sendCombinedControllerState()
        }

        keyboardMouseMapper.onToggleStreamMenu = { [weak self] in
            self?.streamMenuOpen.toggle()
        }

        videoRenderer.onStatsUpdated = { [weak self] stats in
            Task { @MainActor [weak self] in
                self?.videoStats = stats
            }
        }

        videoRenderer.onRequestIDR = { [weak self] in
            self?.activeSession?.requestIDR()
        }

        powerManager.onSystemWillSleep = { [weak self] in
            guard let self, self.isStreaming else { return }
            let sleepConsole = (self.settingsStore.data.macSleepAction == .sleepConsole)
            self.stopStream(sleepConsole: sleepConsole)
        }

        _ = try? ChiakiLibrary.initialize()
        syncDiscoveryManualHosts()
        discoveryManager.start()
        refreshPSNConsolesIfLoggedIn()
    }

    public var consoleItems: [ConsoleDisplayItem] {
        var items: [ConsoleDisplayItem] = []
        var seenAddresses = Set<String>()
        var seenNames = Set<String>()

        for host in discoveredHosts {
            let mac = host.macData
            if settingsStore.isHidden(mac: mac) { continue }
            let reg = settingsStore.registeredConsole(forMAC: mac)
            seenAddresses.insert(host.hostAddr)
            if !host.hostName.isEmpty { seenNames.insert(host.hostName) }
            items.append(ConsoleDisplayItem(
                id: "lan_\(host.id)",
                source: .discoveredLAN,
                name: host.hostName.isEmpty ? (reg?.serverNickname ?? host.hostAddr) : host.hostName,
                hostAddress: host.hostAddr,
                isPS5: host.isPS5,
                target: host.target,
                state: host.state,
                runningAppName: host.runningAppName,
                runningAppTitleID: host.runningAppTitleID,
                systemVersion: host.systemVersion,
                macAddressHex: host.hostID,
                registeredConsole: reg,
                manualHost: nil,
                psnConsole: nil
            ))
        }

        for manual in settingsStore.data.manualHosts where !seenAddresses.contains(manual.host) {
            let reg = settingsStore.registeredConsole(forMAC: manual.registeredMAC)
            if settingsStore.isHidden(mac: manual.registeredMAC) { continue }
            items.append(ConsoleDisplayItem(
                id: "manual_\(manual.id.uuidString)",
                source: .manual,
                name: reg?.serverNickname ?? manual.host,
                hostAddress: manual.host,
                isPS5: reg?.target.isPS5 ?? true,
                target: reg?.target ?? .ps5_1,
                state: .unknown,
                runningAppName: "",
                runningAppTitleID: "",
                systemVersion: "",
                macAddressHex: reg?.serverMACString ?? "",
                registeredConsole: reg,
                manualHost: manual,
                psnConsole: nil
            ))
        }

        for psn in psnConsoles where !seenNames.contains(psn.name) {
            let reg = settingsStore.registeredConsole(forNickname: psn.name)
            items.append(ConsoleDisplayItem(
                id: "psn_\(psn.duid)",
                source: .psnRemote,
                name: psn.name,
                hostAddress: "PSN Internet",
                isPS5: psn.isPS5,
                target: psn.target,
                state: psn.remotePlayEnabled ? .ready : .unknown,
                runningAppName: "",
                runningAppTitleID: "",
                systemVersion: "",
                macAddressHex: reg?.serverMACString ?? "",
                registeredConsole: reg,
                manualHost: nil,
                psnConsole: psn
            ))
        }

        return items
    }

    public func syncDiscoveryManualHosts() {
        let addresses = settingsStore.data.manualHosts.map(\.host)
        discoveryManager.setManualHosts(addresses)
    }

    public func refreshPSNConsolesIfLoggedIn() {
        guard let tokens = settingsStore.data.psnTokens else {
            psnConsoles = []
            return
        }
        Task {
            do {
                var activeTokens = tokens
                if activeTokens.needsRefresh {
                    activeTokens = try await psnAuthService.refreshTokens(
                        refreshToken: activeTokens.refreshToken,
                        existingAccountID: activeTokens.accountIDBase64
                    )
                    settingsStore.data.psnTokens = activeTokens
                }
                let consoles = await psnAuthService.listRemoteConsoles(
                    accessToken: activeTokens.accessToken,
                    logger: logger
                )
                self.psnConsoles = consoles
            } catch {
                logger.logError("Impossible de rafraîchir les consoles PSN: \(error.localizedDescription)")
            }
        }
    }

    public func wakeUp(item: ConsoleDisplayItem) {
        guard let reg = item.registeredConsole, item.source != .psnRemote else { return }
        do {
            try discoveryManager.sendWakeup(host: item.hostAddress, registKey: reg.rpRegistKey, isPS5: item.isPS5)
            logger.logInfo("Paquet Wake-on-LAN envoyé à \(item.name) (\(item.hostAddress))")
        } catch {
            streamErrorTitle = "Échec du réveil"
            streamErrorMessage = error.localizedDescription
        }
    }

    public func connect(to item: ConsoleDisplayItem) {
        guard !isStreaming else { return }
        let isRemote = (item.source == .psnRemote)
        let profile = settingsStore.videoProfile(isPS5: item.isPS5, isRemote: isRemote)
        let effectiveCodec: ChiakiVideoCodec = item.isPS5 ? profile.codec : .h264

        var disabledFlags: ChiakiAudioVideoDisableOption = []
        if settingsStore.data.disableAudio { disabledFlags.insert(.audio) }
        if settingsStore.data.disableVideo { disabledFlags.insert(.video) }

        streamErrorTitle = nil
        streamErrorMessage = nil
        loginPinRequested = false
        loginPinIncorrect = false
        cantDisplay = false
        streamMenuOpen = false
        isMicMuted = true
        activeConsoleName = item.name
        isStreaming = true
        isConnecting = true
        isConnected = false
        streamStatusMessage = isRemote ? "Connexion PSN Holepunch en cours..." : "Connexion à \(item.hostAddress)..."

        videoRenderer.updateCodec(effectiveCodec)
        videoRenderer.reset()
        audioEngine.setVolume(Float(settingsStore.data.audioVolume))
        keyboardMouseMapper.configure(
            isPS5: item.isPS5,
            keyboardEnabled: settingsStore.data.keyboardControllerEnabled,
            mouseTouchEnabled: settingsStore.data.mouseTouchEnabled,
            keyMappings: settingsStore.data.keyMappings
        )
        keyboardMouseMapper.startMonitoringKeys()
        powerManager.setPreventDisplaySleep(true)

        Task {
            do {
                if item.state == .standby, let reg = item.registeredConsole, !isRemote {
                    streamStatusMessage = "Réveil de la console en veille..."
                    try? discoveryManager.sendWakeup(host: item.hostAddress, registKey: reg.rpRegistKey, isPS5: item.isPS5)
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }

                var psnToken: String? = nil
                var psnAccountID: String? = nil
                var duid: String? = nil
                if isRemote, let psn = item.psnConsole {
                    duid = psn.duid
                    if var tokens = settingsStore.data.psnTokens {
                        if tokens.needsRefresh {
                            tokens = try await psnAuthService.refreshTokens(
                                refreshToken: tokens.refreshToken,
                                existingAccountID: tokens.accountIDBase64
                            )
                            settingsStore.data.psnTokens = tokens
                        }
                        psnToken = tokens.accessToken
                        psnAccountID = tokens.accountIDBase64
                    }
                }

                let reg = item.registeredConsole
                let registKey = reg?.rpRegistKey ?? Data(repeating: 0, count: 16)
                let morning = reg?.rpKey ?? Data(repeating: 0, count: 16)
                let autoRegist = (reg == nil && isRemote)

                let options = ChiakiStreamOptions(
                    target: item.target,
                    host: isRemote ? "" : item.hostAddress,
                    registKey: registKey,
                    morning: morning,
                    videoProfile: profile,
                    videoProfileAutoDowngrade: settingsStore.data.videoProfileAutoDowngrade,
                    disableAudioVideo: disabledFlags,
                    enableKeyboard: true,
                    enableDualSense: settingsStore.data.enableDualSense,
                    autoRegist: autoRegist,
                    enableIDROnFECFailure: settingsStore.data.enableIDROnFECFailure,
                    packetLossMax: settingsStore.data.packetLossMax,
                    psnDUID: duid,
                    psnAccessToken: psnToken,
                    psnAccountIDBase64: psnAccountID,
                    portGuessingEnabled: settingsStore.data.portGuessingEnabled,
                    portGuessCount: settingsStore.data.portGuessCount,
                    portGuessSocketCount: settingsStore.data.portGuessSocketCount
                )

                let session = try ChiakiSessionController(options: options, logger: logger)
                session.delegate = self
                self.activeSession = session

                if isRemote {
                    try await Task.detached(priority: .userInitiated) {
                        try session.connectPSNHolepunch()
                    }.value
                }

                try session.start()
                self.startStatsTimer()

                if let pin = reg?.consolePin, !pin.isEmpty {
                    session.setLoginPIN(pin)
                }
            } catch {
                self.handleFatalStreamError(title: "Erreur de connexion", message: error.localizedDescription)
            }
        }
    }

    public func stopStream(sleepConsole: Bool) {
        statsTimer?.invalidate()
        statsTimer = nil
        keyboardMouseMapper.stopMonitoringKeys()
        keyboardMouseMapper.reset()
        gameControllerManager.resetAllFeedback()
        powerManager.setPreventDisplaySleep(false)
        micEngine.stop()
        audioEngine.stop()

        let sessionToClose = activeSession
        activeSession = nil

        if let sessionToClose {
            if sleepConsole {
                sessionToClose.gotoBed()
            }
            sessionToClose.cancelPSNHolepunch(stopThread: true)
            DispatchQueue.global(qos: .userInitiated).async {
                sessionToClose.shutdownAndJoin()
            }
        }

        isStreaming = false
        isConnecting = false
        isConnected = false
        loginPinRequested = false
        keyboardDialogOpen = false
        streamMenuOpen = false
        showDisconnectPrompt = false
        discoveryManager.start()
    }

    public func requestDisconnect() {
        if !isConnected {
            stopStream(sleepConsole: false)
            return
        }
        switch settingsStore.data.disconnectAction {
        case .ask:
            showDisconnectPrompt = true
        case .nothing:
            stopStream(sleepConsole: false)
        case .sleepConsole:
            stopStream(sleepConsole: true)
        }
    }

    public func sendPSHome() {
        activeSession?.goHome()
    }

    public func requestIDR() {
        activeSession?.requestIDR()
    }

    public func submitLoginPIN(_ pin: String) {
        loginPinRequested = false
        activeSession?.setLoginPIN(pin)
    }

    public func toggleMicrophone() {
        guard let session = activeSession else { return }
        if isMicMuted {
            Task { [weak session] in
                guard let session else { return }
                let ok = await micEngine.requestPermissionAndStart { pcmPtr in
                    session.sendMicrophonePCMFrame(pcmPtr)
                }
                if ok {
                    isMicMuted = false
                    session.toggleMicrophone(muted: false)
                } else {
                    logger.logError("Accès microphone refusé ou périphérique indisponible.")
                }
            }
        } else {
            micEngine.stop()
            isMicMuted = true
            session.toggleMicrophone(muted: true)
        }
    }

    public func sendKeyboardText(_ text: String, accept: Bool) {
        activeSession?.setKeyboardText(text)
        if accept {
            activeSession?.acceptKeyboard()
        } else {
            activeSession?.rejectKeyboard()
        }
        keyboardDialogOpen = false
    }

    private func sendCombinedControllerState() {
        guard let session = activeSession, isConnected else { return }
        var gpState = gameControllerManager.combinedControllerState()
        var kbState = keyboardMouseMapper.currentState()
        var combined = ChiakiControllerState()
        chiaki_controller_state_set_idle(&combined)
        chiaki_controller_state_or(&combined, &gpState, &kbState)
        session.sendControllerState(&combined)
    }

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let session = self.activeSession else { return }
                self.measuredBitrateMbps = session.measuredBitrateMbps
            }
        }
    }

    private func handleFatalStreamError(title: String, message: String) {
        streamErrorTitle = title
        streamErrorMessage = message
        isConnecting = false
        isConnected = false
        statsTimer?.invalidate()
        statsTimer = nil
        keyboardMouseMapper.stopMonitoringKeys()
        powerManager.setPreventDisplaySleep(false)
        micEngine.stop()
        audioEngine.stop()
        if let s = activeSession {
            activeSession = nil
            DispatchQueue.global(qos: .userInitiated).async {
                s.shutdownAndJoin()
            }
        }
    }
}

extension AppState: ChiakiSessionDelegate {
    nonisolated public func chiakiSessionDidReceiveVideoSample(
        _ session: ChiakiSessionController,
        buffer: UnsafePointer<UInt8>,
        size: Int,
        framesLost: Int32,
        frameRecovered: Bool
    ) -> Bool {
        videoRenderer.pushAnnexBFrame(
            buffer: buffer,
            size: size,
            framesLost: framesLost,
            frameRecovered: frameRecovered
        )
    }

    nonisolated public func chiakiSessionDidConfigureAudio(
        _ session: ChiakiSessionController,
        channels: UInt32,
        sampleRate: UInt32
    ) {
        Task { @MainActor in
            self.audioEngine.configure(
                channels: channels,
                sampleRate: sampleRate,
                bufferFrames: self.settingsStore.data.audioBufferFrames
            )
            self.audioEngine.setVolume(Float(self.settingsStore.data.audioVolume))
        }
    }

    nonisolated public func chiakiSessionDidReceiveAudioPCM(
        _ session: ChiakiSessionController,
        samples: UnsafePointer<Int16>,
        sampleCount: Int
    ) {
        audioEngine.enqueuePCM(samples: samples, sampleCount: sampleCount)
    }

    nonisolated public func chiakiSessionDidReceiveHaptics(
        _ session: ChiakiSessionController,
        buffer: UnsafePointer<UInt8>,
        size: Int
    ) {
        // Optional audio-to-rumble fallback when no DualSense USB audio haptics device is used
        let sampleCount = size / (2 * MemoryLayout<Int16>.size)
        guard sampleCount > 0 else { return }
        var sumL: UInt32 = 0
        var sumR: UInt32 = 0
        buffer.withMemoryRebound(to: Int16.self, capacity: sampleCount * 2) { ptr in
            for i in 0..<sampleCount {
                sumL += UInt32(abs(Int32(ptr[i * 2])))
                sumR += UInt32(abs(Int32(ptr[i * 2 + 1])))
            }
        }
        let avgL = UInt8(min(255, (sumL / UInt32(sampleCount)) / 128))
        let avgR = UInt8(min(255, (sumR / UInt32(sampleCount)) / 128))
        if avgL > 4 || avgR > 4 {
            Task { @MainActor in
                guard !self.ps5RumbleDisabled else { return }
                let mult = self.settingsStore.data.rumbleIntensity.multiplier * self.rumbleMultiplier
                self.gameControllerManager.applyRumble(left: avgL, right: avgR, multiplier: mult)
            }
        }
    }

    nonisolated public func chiakiSessionDidUpdateCantDisplay(
        _ session: ChiakiSessionController,
        cantDisplay: Bool
    ) {
        Task { @MainActor in
            self.cantDisplay = cantDisplay
        }
    }

    nonisolated public func chiakiSessionDidReceiveEvent(
        _ session: ChiakiSessionController,
        event: ChiakiSessionEvent
    ) {
        Task { @MainActor in
            switch event {
            case .connected:
                self.isConnecting = false
                self.isConnected = true
                self.streamStatusMessage = "Connecté"
                self.discoveryManager.stop()
                if self.settingsStore.data.startMicUnmuted && self.isMicMuted {
                    self.toggleMicrophone()
                }
            case .loginPinRequest(let incorrect):
                self.loginPinIncorrect = incorrect
                self.loginPinRequested = true
            case .holepunch(let finished):
                self.streamStatusMessage = finished ? "Tunnel PSN établi..." : "Négociation NAT (Holepunch)..."
            case .regist(let console):
                self.settingsStore.upsertRegisteredConsole(console)
                self.logger.logInfo("Enregistrement automatique réussi pour \(console.serverNickname)")
            case .nicknameReceived(let name):
                if !name.isEmpty { self.activeConsoleName = name }
            case .keyboardOpen(let text), .keyboardTextChange(let text):
                self.keyboardPromptText = text
                self.keyboardDialogOpen = true
            case .keyboardRemoteClose:
                self.keyboardDialogOpen = false
            case .rumble(let left, let right):
                guard !self.ps5RumbleDisabled else { return }
                let mult = self.settingsStore.data.rumbleIntensity.multiplier * self.rumbleMultiplier
                self.gameControllerManager.applyRumble(left: left, right: right, multiplier: mult)
            case .triggerEffects(let tl, let l, let tr, let r):
                guard !self.ps5TriggersDisabled else { return }
                self.gameControllerManager.applyTriggerEffects(typeLeft: tl, left: l, typeRight: tr, right: r)
            case .ledColor(let r, let g, let b):
                self.gameControllerManager.applyLEDColor(r: r, g: g, b: b)
            case .hapticIntensity(let intensity):
                switch intensity {
                case .off: self.ps5RumbleDisabled = true; self.rumbleMultiplier = 0
                case .weak: self.ps5RumbleDisabled = false; self.rumbleMultiplier = 0.33
                case .medium: self.ps5RumbleDisabled = false; self.rumbleMultiplier = 0.5
                case .strong: self.ps5RumbleDisabled = false; self.rumbleMultiplier = 1.0
                }
            case .triggerIntensity(let intensity):
                self.ps5TriggersDisabled = (intensity == .off)
            case .videoFecFailure:
                break
            case .quit(let reason, let detail):
                if reason.isError {
                    let msg = detail ?? reason.localizedDescription
                    self.handleFatalStreamError(title: "Session interrompue", message: msg)
                } else {
                    self.stopStream(sleepConsole: false)
                }
            case .motionReset, .playerIndex:
                break
            }
        }
    }
}

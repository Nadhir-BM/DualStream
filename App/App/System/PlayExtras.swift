import AppKit
import SwiftUI
import DualStreamKit

// MARK: - Low battery

extension AppState {
    /// Picture settings really applied: the user's own, lightened on a nearly empty battery, on a hot Mac and in the
    /// mini window, where nobody could see the difference.
    func appliedEnhancement(_ prefs: SettingsStore.StoredPreferences) -> FrameEnhancementSettings {
        isSavingBattery || isMiniWindow ? prefs.frameEnhancement.lightened : prefs.frameEnhancement.cooled(heatStep)
    }

    /// Why no frame is generated although the setting asks for it (nil: nothing prevents it).
    var generationStop: String? {
        if isSavingBattery { return L("Génération d'images coupée : il reste %ld %% de batterie ou moins. Branchez le Mac pour la retrouver.", PowerStatus.lowCharge) }
        if isCooling, batteryMonitor.status.shouldUnplugWhenHot { return L("Génération d'images coupée : le Mac est trop chaud, et la recharge le fait chauffer aussi. Débranchez-le si vous pouvez.") }
        if isCooling { return L("Génération d'images coupée : le Mac est trop chaud. Elle reviendra quand il aura refroidi.") }
        if isMiniWindow { return L("Pas de génération d'images dans la mini-fenêtre.") }
        if presenterDiagnostics.generationPaused { return L("Génération d'images en pause : le Mac n'arrive pas à suivre. DualStream réessaiera dans un instant.") }
        return nil
    }

    /// Called when the charge, the power source or the setting changes. The user's settings are never written.
    func updateBatterySaving(_ prefs: SettingsStore.StoredPreferences) {
        let saves = prefs.batterySaver && batteryMonitor.status.needsSaving
        guard saves != isSavingBattery else { return }
        isSavingBattery = saves
        applyPicture(prefs)
        updateReplay(prefs)
        telemetryLogger.info(saves ? "Batterie faible : image allégée" : "Fin de l'économie de batterie : image normale", subsystem: "Video")
        guard isStreaming else { return }
        showStreamNotice(saves ? L("Batterie faible : image allégée") : L("Retour à l'image normale"),
                         systemImage: saves ? "battery.25" : "bolt.fill")
    }
}

// MARK: - Heat

extension AppState {
    /// Called when the Mac gets hot, has cooled down, or when the setting changes. The user's settings are never written.
    func updateCooling(_ prefs: SettingsStore.StoredPreferences) {
        let step = prefs.heatSaver ? heatMonitor.guardian.step : .none
        guard step != heatStep else { return }
        let before = prefs.frameEnhancement.cooled(heatStep), after = prefs.frameEnhancement.cooled(step)
        heatStep = step
        applyPicture(prefs)
        telemetryLogger.info(["Mac refroidi : image normale", "Mac chaud : images ajoutées coupées", "Mac chaud : image allégée"][step.rawValue], subsystem: "Video")
        // Nothing changes on screen when the effects are off, or already off for the battery.
        guard isStreaming, usesEnhancedPresentation, !isSavingBattery, !isMiniWindow, before != after else { return }
        let text: String
        switch step {
        case .none: text = L("Retour à l'image normale")
        case .noAddedFrames: text = L("Le Mac chauffe : images ajoutées coupées")
        case .plainPicture: text = L("Le Mac chauffe : image allégée")
        }
        showStreamNotice(text, systemImage: step == .none ? "sparkles" : "thermometer.medium", seconds: Self.heatNoticeSeconds)
    }

    static let heatNoticeSeconds = 3.0

    private var shouldUnplugNow: Bool {
        isStreaming && !isMiniWindow && heatMonitor.guardian.isCooling && batteryMonitor.status.shouldUnplugWhenHot
    }

    /// The Mac is hot while its battery charges: unplugging it cools it down and costs nothing to the picture.
    /// Said once per game, even when the effects stay on a hot Mac. `delay`: after another notice.
    func adviseUnplugging(after delay: Double) {
        guard !unplugAdviceGiven, shouldUnplugNow else { return }
        unplugAdviceGiven = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            // Unplugged meanwhile, or another game: it may be said again later.
            guard self.shouldUnplugNow else { self.unplugAdviceGiven = false; return }
            self.telemetryLogger.info("Mac chaud pendant la recharge : conseil de le débrancher", subsystem: "Video")
            self.showStreamNotice(L("La recharge fait chauffer le Mac : débranchez-le si vous pouvez"), systemImage: "powerplug.fill", seconds: 6)
        }
    }
}

// MARK: - Headphones

/// What is done when the headphones go away during a game.
public enum HeadphoneLoss: String, Codable, CaseIterable, Sendable {
    case nothing, mute, pause
    var title: String {
        switch self {
        case .nothing: return L("Ne rien faire")
        case .mute: return L("Couper le son")
        case .pause: return L("Couper le son et appuyer sur Options")
        }
    }
}

extension AppState {
    func startHeadphoneWatch() {
        let isOn = settings.preferences.headphoneLoss != .nothing
        mutesWithoutHeadphones.withLock { $0 = isOn }
        let engine = audioEngine, mutes = mutesWithoutHeadphones
        headphoneWatch = HeadphoneWatch { [weak self] isLost in
            // At once: the main thread could come after the first sounds in the speakers.
            if isLost, mutes.withLock({ $0 }) { engine.setMuted(true) }
            Task { @MainActor in self?.headphonesChanged(isLost: isLost) }
        }
    }

    func headphonesChanged(isLost: Bool) {
        let choice = settings.preferences.headphoneLoss
        guard isLost else {
            guard isMutedForHeadphones else { return }
            forgetHeadphoneLoss()
            return showStreamNotice(L("Casque reconnecté : le son est revenu"), systemImage: "headphones")
        }
        guard isStreaming, choice != .nothing, !isAudioMuted else { return audioEngine.setMuted(isAudioMuted) }
        isMutedForHeadphones = true
        isAudioMuted = true
        audioEngine.setMuted(true)
        telemetryLogger.info("Casque déconnecté : son coupé", subsystem: "Audio")
        showStreamNotice(choice == .pause ? L("Casque déconnecté : son coupé, touche Options envoyée") : L("Casque déconnecté : son coupé"), systemImage: "speaker.slash.fill", seconds: 4)
        guard choice == .pause else { return }
        let session = activeSession
        Task { @MainActor [weak self] in
            // Headphones that come back at once were only changing mode: the game goes on.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, self.isMutedForHeadphones, self.isStreaming, session === self.activeSession else { return }
            self.controllerManager.router.press(.options)
        }
    }

    /// Back to the player's own choice.
    func forgetHeadphoneLoss() {
        guard isMutedForHeadphones else { return }
        isMutedForHeadphones = false
        isAudioMuted = settings.preferences.isAudioMuted
        audioEngine.setMuted(isAudioMuted)
    }
}

// MARK: - Videos

extension AppState {
    /// Below this, a video does not start; it stops at half of it.
    static let videoFreeSpace: Int64 = 2_000_000_000

    static func freeSpace(at folder: URL) -> Int64? {
        // The folder may not exist yet: its closest parent is on the same disk.
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    private func videoURL(_ kind: ScreenshotWriter.Kind) -> URL {
        let folder = ScreenshotWriter.folder(for: kind, in: screenshotFolder, console: activeConsoleName)
        let name = (ScreenshotWriter.fileName(console: activeConsoleName, date: Date(), isHDR: false) as NSString).deletingPathExtension
        return ScreenshotWriter.uniqueURL(in: folder, name: name + ".mp4")
    }

    func updateReplay(_ prefs: SettingsStore.StoredPreferences) {
        recorder.setKeepsReplay((isStreaming || isConnecting) && prefs.keepReplay && !isSavingBattery)
    }

    public func toggleRecording() {
        guard isStreaming else { return }
        if recordingStartedAt != nil { return stopRecording() }
        guard !isClosingVideo else { return }
        if let free = Self.freeSpace(at: screenshotFolder), free < Self.videoFreeSpace {
            return showStreamNotice(L("Impossible de filmer : moins de 2 Go libres sur le disque"), systemImage: "externaldrive.badge.exclamationmark")
        }
        recorder.start(to: videoURL(.video))
        recordingStartedAt = Date()
        showStreamNotice(L("Vidéo en cours"), systemImage: "record.circle")
    }

    func stopRecording(because reason: String? = nil) {
        guard recordingStartedAt != nil else { return }
        recordingStartedAt = nil
        isClosingVideo = true
        recorder.stop { [weak self] result in
            Task { @MainActor in
                self?.isClosingVideo = false
                self?.videoSaved(result, message: reason ?? L("Vidéo enregistrée"))
            }
        }
    }

    /// Create pressed briefly: a picture, or the last 30 seconds when it is pressed twice. The picture is taken
    /// at the first press and only written once no second one has come.
    func createButtonPressed() {
        if let pending = pendingCreatePress {
            pendingCreatePress = nil
            pending.cancel()
            return saveReplay()
        }
        let press = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return false }
            self?.pendingCreatePress = nil
            return true
        }
        pendingCreatePress = press
        takeScreenshot(ifConfirmed: press)
    }

    /// The last 30 seconds. The first press turns the option on: nothing was kept until then.
    public func saveReplay() {
        guard isStreaming, !isSavingReplay else { return }
        guard settings.preferences.keepReplay else {
            settings.preferences.keepReplay = true
            return showStreamNotice(L("DualStream garde maintenant les 30 dernières secondes"), systemImage: "gobackward.30")
        }
        guard !isSavingBattery else {
            return showStreamNotice(L("En pause : batterie faible"), systemImage: "battery.25")
        }
        isSavingReplay = true
        recorder.saveReplay(to: videoURL(.clip)) { [weak self] result in
            Task { @MainActor in
                self?.isSavingReplay = false
                self?.videoSaved(result, message: L("30 dernières secondes enregistrées"))
            }
        }
    }

    private func videoSaved(_ result: Result<URL, Error>, message: String) {
        switch result {
        case .success(let url):
            telemetryLogger.info("Vidéo enregistrée : \(url.path)", subsystem: "Capture")
            showStreamNotice(message, systemImage: "checkmark.circle.fill")
            NotificationCenter.default.post(name: .captureSaved, object: nil)
        case .failure(let error):
            telemetryLogger.warning("Vidéo non enregistrée : \(error.localizedDescription)", subsystem: "Capture")
            showStreamNotice(L("Impossible de filmer : %@", error.localizedDescription), systemImage: "exclamationmark.triangle.fill")
        }
    }

    /// The recorder gave up by itself.
    func recordingFailed(_ error: Error) {
        recordingStartedAt = nil
        videoSaved(.failure(error), message: "")
    }

    /// Every few seconds during a video: stops before the disk is full, while the file can still be closed.
    func checkRecordingSpace() {
        guard let start = recordingStartedAt, Int(Date().timeIntervalSince(start) * 2) % 10 == 0,
              let free = Self.freeSpace(at: screenshotFolder), free < Self.videoFreeSpace / 2 else { return }
        stopRecording(because: L("Disque presque plein : vidéo arrêtée et enregistrée"))
    }

    /// End of the stream: the video is closed. When the app quits or the Mac goes to sleep, waits for it.
    func finishRecordings(wait: Bool) {
        let wasRecording = recordingStartedAt != nil || isClosingVideo || isSavingReplay
        recordingStartedAt = nil
        let logger = telemetryLogger
        let done = DispatchSemaphore(value: 0)
        recorder.finish { result in
            if case .success(let url) = result {
                logger.info("Vidéo enregistrée : \(url.path)", subsystem: "Capture")
                DispatchQueue.main.async { NotificationCenter.default.post(name: .captureSaved, object: nil) }
            }
            done.signal()
        }
        guard wait && wasRecording else { return }
        let deadline = DispatchTime.now() + 6
        _ = done.wait(timeout: deadline)
        recorder.waitForFiles(until: deadline)
    }
}

/// Red dot and time over the game while a video is recorded.
struct RecordingBadge: View {
    let start: Date

    static func text(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(verbatim: Self.text(context.date.timeIntervalSince(start)))
            }
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color.black.opacity(0.55), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Vidéo en cours"))
    }
}

// MARK: - Shortcuts

/// Console asked for from Raccourcis or Siri.
enum ConsoleRequest: Sendable { case last, ps5, ps4 }

enum StandbyOutcome: Equatable, Sendable { case done, alreadyAsleep, unreachable, busy, failed(String) }

extension AppState {
    /// The last one played among those that fit, else the first that can be reached.
    static func console(for request: ConsoleRequest, in cards: [ConsoleCardModel], lastMAC: Data?, canPlay: (ConsoleCardModel) -> Bool) -> ConsoleCardModel? {
        let fitting = cards.filter { card in
            switch request {
            case .last: return canPlay(card)
            case .ps5: return card.isPS5 && canPlay(card)
            case .ps4: return !card.isPS5 && canPlay(card)
            }
        }
        return fitting.first { HomeLogic.isLastPlayed($0, lastMAC: lastMAC) }
            ?? fitting.first { $0.state == .ready } ?? fitting.first { $0.isAvailableOnLAN } ?? fitting.first
    }

    /// The app may have just been opened by the shortcut: consoles take a few seconds to be found.
    func findConsole(_ request: ConsoleRequest) async -> ConsoleCardModel? {
        var found: ConsoleCardModel?
        for _ in 0..<12 {
            found = Self.console(for: request, in: consoleCards, lastMAC: settings.preferences.lastConsoleMAC) { canPlay($0) }
            if let found, found.isAvailableOnLAN { return found }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return found
    }

    static func standbyRefusal(_ card: ConsoleCardModel, inSession: Bool, isActive: Bool, isStreaming: Bool) -> StandbyOutcome? {
        if inSession { return isActive && isStreaming ? nil : .busy }
        if card.state == .standby { return .alreadyAsleep }
        // Not seen switched on here: connecting to it could wake it up.
        return card.state == .ready && card.isAvailableOnLAN && card.isPaired ? nil : .unreachable
    }

    /// The console only accepts this order inside a session: without a game running, a short one is opened for it.
    func putInStandby(_ card: ConsoleCardModel) async -> StandbyOutcome {
        let inSession = isStreaming || isConnecting
        if let refusal = Self.standbyRefusal(card, inSession: inSession, isActive: activeConsoleName == card.title, isStreaming: isStreaming) { return refusal }
        if inSession {
            disconnect(enterStandby: true)
            return .done
        }
        startStandbySession(card)
        for _ in 0..<100 where standbySessionRunning {
            if showPasscodePrompt {
                cancelStandbySession()
                return .failed(L("La console demande son code d'accès."))
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if standbySessionRunning {
            cancelStandbySession()
            return .failed(L("La console n'a pas répondu."))
        }
        return standbySessionSucceeded ? .done : .failed(lastError ?? L("La console n'a pas répondu."))
    }
}

import AppKit
import SwiftUI
import ServiceManagement
import DualStreamKit

/// A DualStream window to bring up from outside the views (menu bar, controller PS button).
public enum WindowRequest: Equatable, Sendable {
    case studio
    case stream
}

// MARK: - Open at login

/// "Ouvrir DualStream à la connexion": the app is a login item (SMAppService, macOS 13+) and starts
/// in the menu bar without a window.
@MainActor
enum LoginItem {
    private static let defaultAppliedKey = "DSLoginItemDefaultApplied"

    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns an error message, or nil.
    @discardableResult
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            UserDefaults.standard.set(true, forKey: defaultAppliedKey)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// On by default, applied once. Only for the copy installed in an Applications folder: a copy
    /// opened from Downloads or a build folder must not become a login item.
    static func applyDefaultOnce() {
        guard !UserDefaults.standard.bool(forKey: defaultAppliedKey), isInstalledInApplications else { return }
        if SMAppService.mainApp.status != .enabled { _ = set(true) }
        UserDefaults.standard.set(true, forKey: defaultAppliedKey)
    }

    static var isInstalledInApplications: Bool {
        let path = Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path
        return path == "/Applications" || path.hasSuffix("/Applications")
    }

    /// True when macOS opened the app at login (the open event carries "launched as login item").
    static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication,
              let prop = event.paramDescriptor(forKeyword: keyAEPropData) else { return false }
        return prop.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

// MARK: - Dock icon

/// In the Dock while a window is open; only in the menu bar otherwise (when the icon is shown there).
@MainActor
final class DockPresence {
    static let shared = DockPresence()
    weak var appState: AppState?
    private var observers: [NSObjectProtocol] = []

    func start(appState: AppState) {
        self.appState = appState
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
            NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                // A closing window is still visible during its notification: look once it is gone.
                DispatchQueue.main.async { MainActor.assumeIsolated { DockPresence.shared.update() } }
            })
        }
    }

    /// DualStream's own windows: titled and on screen or in the Dock. Menus and the status item are not.
    static var hasOpenWindow: Bool {
        NSApp.windows.contains { w in
            w.styleMask.contains(.titled) && (w.isVisible || w.isMiniaturized) && !(w is NSPanel)
        }
    }

    func update() {
        guard let appState else { return }
        let showIcon = appState.settings.preferences.showMenuBarIcon
        let background = !Self.hasOpenWindow && !appState.isStreaming && !appState.isConnecting
        let policy: NSApplication.ActivationPolicy = (background && showIcon) ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
        if appState.isInBackground != background {
            appState.isInBackground = background
            appState.setUpAWDLService()
        }
    }

    /// Before a window opens from the menu bar or the controller.
    func comeForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Login launch: close the window SwiftUI opens by itself and stay in the menu bar.
    func startHidden() {
        guard appState?.settings.preferences.showMenuBarIcon == true else { return }
        NSApp.setActivationPolicy(.accessory)
        for delay in [0.0, 0.2, 0.6, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    for w in NSApp.windows where w.styleMask.contains(.titled) && w.isVisible && !(w is NSPanel) {
                        w.close()
                    }
                    DockPresence.shared.update()
                }
            }
        }
    }
}

// MARK: - AppState: windows, controller PS button, screenshots

extension AppState {
    /// Opens a window from outside the views. The first view able to open windows takes the
    /// request; with none alive (no window, menu bar icon hidden), macOS reopens the app.
    func requestWindow(_ request: WindowRequest) {
        DockPresence.shared.comeForward()
        pendingWindowRequest = request
        windowRequestTick &+= 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, self.pendingWindowRequest == request else { return }
            // Nobody took it (no window and no menu bar icon): a reopen makes SwiftUI create the
            // main window, which then takes the request.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in }
        }
    }

    /// Hands the pending request to one view only.
    func takeWindowRequest() -> WindowRequest? {
        defer { pendingWindowRequest = nil }
        return pendingWindowRequest
    }

    func setUpControllerShortcuts() {
        let router = controllerManager.router
        router.onShortSharePress = { [weak self] in
            Task { @MainActor in self?.createButtonPressed() }
        }
        router.onIdleHomePress = { [weak self] in
            Task { @MainActor in self?.playFromController() }
        }
    }

    /// The console the controller's PS button starts: the last one played, else the only one available.
    var controllerPlayTarget: ConsoleCardModel? {
        if let last = consoleCards.first(where: { isLastPlayedConsole($0) }), canPlay(last) { return last }
        let playable = consoleCards.filter { canPlay($0) }
        return playable.count == 1 ? playable[0] : nil
    }

    /// PS on a controller while no stream runs: wake the console if needed, then stream.
    func playFromController() {
        guard !isStreaming, !isConnecting, !isMappingControls, pendingConnectionAdvice == nil else { return }
        guard let card = controllerPlayTarget else {
            telemetryLogger.info("Bouton PS de la manette : aucune console à lancer (jouez une fois depuis DualStream)", subsystem: "Manette")
            requestWindow(.studio)
            return
        }
        telemetryLogger.info("Bouton PS de la manette : lancement de \(card.title)", subsystem: "Manette")
        play(card)
        requestWindow(.stream)
    }

    /// Menu bar "Jouer".
    func playFromMenuBar(_ card: ConsoleCardModel) {
        guard !isStreaming, !isConnecting else {
            requestWindow(.stream)
            return
        }
        play(card)
        requestWindow(.stream)
    }

    var screenshotFolder: URL {
        if let path = settings.preferences.screenshotFolderPath, !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return ScreenshotWriter.defaultFolder
    }

    /// Saves the next frame the console sends, as it was sent, then flashes a white outline.
    public func takeScreenshot() { takeScreenshot(ifConfirmed: nil) }

    func takeScreenshot(ifConfirmed confirmation: Task<Bool, Never>?) {
        guard isStreaming, !screenshotInFlight else { return }
        screenshotInFlight = true
        screenshotNumber += 1
        let number = screenshotNumber
        let console = activeConsoleName
        let folder = screenshotFolder
        let renderer = videoRenderer
        renderer.captureNextFrame { [weak self] buffer, isHDR in
            guard let confirmation else {
                let result = Result { try ScreenshotWriter.write(buffer, isHDR: isHDR, console: console, folder: folder) }
                Task { @MainActor in self?.finishScreenshot(result) }
                return
            }
            let frame = CapturedFrame(buffer: buffer)
            Task.detached(priority: .userInitiated) {
                guard await confirmation.value else {
                    await MainActor.run { self?.screenshotInFlight = false }
                    return
                }
                let result = Result { try ScreenshotWriter.write(frame.buffer, isHDR: isHDR, console: console, folder: folder) }
                await MainActor.run { self?.finishScreenshot(result) }
            }
        }
        // A stream sends many frames a second; none in 1.5 s means the picture is frozen.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.screenshotInFlight, self.screenshotNumber == number else { return }
            renderer.cancelFrameCapture()
            self.screenshotInFlight = false
            self.showStreamNotice(L("Capture impossible : aucune image reçue de la console"), systemImage: "camera.badge.exclamationmark")
        }
    }

    private func finishScreenshot(_ result: Result<URL, Error>) {
        screenshotInFlight = false
        switch result {
        case .success(let url):
            screenshotFlashTick &+= 1
            NotificationCenter.default.post(name: .captureSaved, object: nil)
            if !isAudioMuted { Self.playShutterSound() }
            telemetryLogger.info("Capture enregistrée : \(url.path)", subsystem: "Capture")
        case .failure(let error):
            showStreamNotice(L("Capture impossible : %@", error.localizedDescription), systemImage: "camera.badge.exclamationmark")
        }
    }

    /// The buffer is only read.
    private struct CapturedFrame: @unchecked Sendable { let buffer: CVPixelBuffer }

    private static let shutterSound: NSSound? = {
        let paths = [
            "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif",
            "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Grab.aif"
        ]
        for path in paths where FileManager.default.fileExists(atPath: path) {
            if let sound = NSSound(contentsOfFile: path, byReference: true) { return sound }
        }
        return NSSound(named: "Tink")
    }()

    static func playShutterSound() {
        guard let sound = shutterSound else { return }
        sound.stop()
        sound.play()
    }
}

// MARK: - Views

/// Lets a view open the window asked for by `AppState.requestWindow`.
struct WindowRequestHandler: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onReceive(appState.$windowRequestTick.dropFirst()) { _ in
            // @Published fires before the value is stored: read the request on the next turn.
            DispatchQueue.main.async { handle() }
        }
        .onAppear { DispatchQueue.main.async { handle() } }
    }

    private func handle() {
        guard let request = appState.takeWindowRequest() else { return }
        switch request {
        case .stream:
            openWindow(id: "stream")
        case .studio:
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("studio") == true }) {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: "studio")
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension View {
    func handlesWindowRequests() -> some View { modifier(WindowRequestHandler()) }
}

/// The menu bar icon (always alive while it is shown, so it also opens windows for the controller).
struct MenuBarLabel: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Image(systemName: appState.isStreaming ? "gamecontroller.fill" : "gamecontroller")
            .handlesWindowRequests()
    }
}

struct MenuBarContent: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if appState.consoleCards.isEmpty {
            Text("Aucune console")
        }
        ForEach(appState.consoleCards) { card in
            Section(card.title + " — " + stateLabel(card)) {
                if streams(card) {
                    Button("Afficher le jeu") { appState.requestWindow(.stream) }
                    Button("Mettre en repos et quitter") { appState.disconnect(enterStandby: true) }
                } else {
                    Button(card.state == .standby ? "Allumer et jouer" : "Jouer") { appState.playFromMenuBar(card) }
                        .disabled(!appState.canPlay(card) || appState.isStreaming || appState.isConnecting)
                }
            }
        }
        Divider()
        Button("Ouvrir DualStream") { appState.requestWindow(.studio) }
        Button("Quitter DualStream") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func streams(_ card: ConsoleCardModel) -> Bool {
        (appState.isStreaming || appState.isConnecting) && appState.activeConsoleName == card.title
    }

    private func stateLabel(_ card: ConsoleCardModel) -> String {
        if streams(card) { return appState.isStreaming ? L("en jeu") : L("connexion…") }
        if card.isOnRemotely { return L("allumée") }
        if !card.isAvailableOnLAN && !card.isCloudLinked { return L("introuvable") }
        switch card.state {
        case .ready: return L("allumée")
        case .standby: return L("en repos")
        case .unknown: return card.isAvailableOnLAN ? L("allumée") : L("à distance")
        }
    }
}

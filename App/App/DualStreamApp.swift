import SwiftUI
import AppKit

/// The one AppState, shared by the scenes and the app delegate (which needs it before any window
/// exists: a login launch opens none).
@MainActor
enum SharedAppState {
    static let instance = AppState()
}

@MainActor
final class DualStreamAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    /// Read here and not by SwiftUI, which would open one more window for each address.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(openAddress(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func openAddress(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue.flatMap(URL.init(string:)) else { return }
        AppLink.open(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let state = SharedAppState.instance
        appState = state
        SingleInstance.listenForHandOver()
        TerminalLink.listen()
        DockPresence.shared.start(appState: state)
        WidgetFeed.shared.start(state)
        FriendAlerts.shared.start(state)
        let atLogin = LoginItem.launchedAtLogin
        LoginItem.applyDefaultOnce()
        if atLogin || CommandLine.arguments.contains(TerminalLink.hiddenFlag) { DockPresence.shared.startHidden() }
        // Once the window is up: nothing waits for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MetalVideoPresenter.prepareShaders() }
    }

    /// Dock click or a second `open`: DualStream handles it itself. Left to SwiftUI, a reopen with
    /// a menu bar scene present left the app deaf to later Apple events (Quit from a script hung).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let state = SharedAppState.instance
        // Without the icon there is no view left to open a window when none is open: SwiftUI's own
        // reopen creates the main window then.
        guard state.settings.preferences.showMenuBarIcon || flag else { return true }
        state.requestWindow(state.isStreaming || state.isConnecting ? .stream : .studio)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        WidgetFeed.shared.stop()
        appState?.shutdownForTermination()
    }
}

/// Keeps a single DualStream running. Two copies would fight over the controller, the
/// console session and the AWDL service, so a second launch hands over to the first one.
enum SingleInstance {
    struct Candidate: Equatable {
        let pid: pid_t
        let launchDate: Date?
    }

    /// The copy that should stay: the one launched first (lowest pid on a tie), so two
    /// copies started together never both quit.
    static func keeper(among candidates: [Candidate]) -> Candidate? {
        candidates.min { a, b in
            switch (a.launchDate, b.launchDate) {
            case let (x?, y?) where x != y: return x < y
            default: return a.pid < b.pid
            }
        }
    }

    static let bringToFrontNotification = Notification.Name("com.nadhir.dualstream.bringToFront")

    /// The running copy comes forward when a second launch asks for it. A background app may
    /// still activate itself on request, which a second copy cannot do for it.
    @MainActor
    static func listenForHandOver() {
        DistributedNotificationCenter.default().addObserver(
            forName: bringToFrontNotification, object: nil, queue: .main
        ) { note in
            guard (note.object as? String) != String(ProcessInfo.processInfo.processIdentifier) else { return }
            MainActor.assumeIsolated {
                NSApp.unhide(nil)
                let state = SharedAppState.instance
                // Streaming: show the game; otherwise the main window (reopened if it was closed).
                state.requestWindow(state.isStreaming || state.isConnecting ? .stream : .studio)
            }
        }
    }

    /// Called before anything else starts. If an older copy is running, brings it to the
    /// front and quits this one. A copy that is still closing (quit just before relaunch)
    /// is given 1.5 s to go away instead of swallowing the new launch.
    @MainActor
    static func handOverIfAlreadyRunning() {
        let me = NSRunningApplication.current
        guard let bundleID = Bundle.main.bundleIdentifier ?? me.bundleIdentifier else { return }

        func olderCopies() -> [NSRunningApplication] {
            let all = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated }
            let candidates = all.map { Candidate(pid: $0.processIdentifier, launchDate: $0.launchDate) }
            guard let keep = keeper(among: candidates + [Candidate(pid: me.processIdentifier, launchDate: me.launchDate)]),
                  keep.pid != me.processIdentifier else { return [] }
            return all.filter { $0.processIdentifier != me.processIdentifier }
        }

        var others = olderCopies()
        guard !others.isEmpty else { return }
        // A copy that is not frontmost cannot bring another app forward (macOS 14+),
        // so the running copy is asked to come forward itself.
        DistributedNotificationCenter.default().postNotificationName(
            bringToFrontNotification, object: String(me.processIdentifier),
            userInfo: nil, deliverImmediately: true
        )

        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            others = olderCopies()
            if others.isEmpty { return }
        }
        exit(0)
    }
}

@main
enum Program {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        // The Terminal command: nothing of the app is started, not even its Dock icon.
        if arguments.dropFirst().first == TerminalCommand.flag { TerminalLink.runCommand(Array(arguments.dropFirst(2))) }
        DualStreamApp.main()
    }
}

struct DualStreamApp: App {
    @NSApplicationDelegateAdaptor(DualStreamAppDelegate.self) private var appDelegate
    @StateObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared

    /// SwiftUI writes this binding back while it updates the scenes. Every write to the preferences
    /// republishes them and updates the scenes again: only a real change may be stored, or the
    /// updates recurse until the stack overflows.
    private var menuBarIconShown: Binding<Bool> {
        let settings = appState.settings
        return Binding(
            get: { settings.preferences.showMenuBarIcon },
            set: { shown in
                if settings.preferences.showMenuBarIcon != shown {
                    settings.preferences.showMenuBarIcon = shown
                }
            }
        )
    }

    init() {
        SingleInstance.handOverIfAlreadyRunning()
        _appState = StateObject(wrappedValue: SharedAppState.instance)
    }

    var body: some Scene {
        WindowGroup("DualStream", id: "studio") {
            StudioWorkspaceView()
                .appAccent(AppIconStyle.resolved(appState.settings.preferences.selectedAppIcon))
                .handlesWindowRequests()
                .environmentObject(appState)
                .frame(minWidth: 920, minHeight: 620)
                .environment(\.locale, languageManager.locale)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button(L("Rechercher des mises à jour…")) {
                    appState.updateManager.checkForUpdates(manual: true)
                }
            }
            CommandMenu("Streaming") {
                Button(L("Demander une image complète à la console")) {
                    appState.requestIDRKeyframe()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                Button(appState.isAudioMuted ? L("Activer le son") : L("Couper le son")) {
                    appState.toggleAudioMute()
                }
                .keyboardShortcut("m", modifiers: [.command])
                .disabled(!appState.isStreaming)

                Button(L("Bouton PlayStation (Accueil)")) {
                    appState.sendPSButton()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                // The shortcut itself is read while streaming (it may use keys the console gets).
                Button(L("Capture d'écran (%@)", appState.settings.preferences.screenshotShortcut.display)) {
                    appState.takeScreenshot()
                }
                .disabled(!appState.isStreaming)

                Button(appState.recordingStartedAt == nil ? L("Enregistrer la partie en vidéo") : L("Arrêter la vidéo")) {
                    appState.toggleRecording()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                Button(L("Garder les 30 dernières secondes")) {
                    appState.saveReplay()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                Divider()

                Picker(L("Correction des couleurs"), selection: $appState.settings.preferences.colorVisionFilter) {
                    ForEach(ColorVisionFilter.allCases) { filter in
                        Text(filter.label).tag(filter)
                    }
                }
                Toggle(L("Contraste élevé"), isOn: $appState.settings.preferences.highContrastDisplay)

                Divider()

                Button(L("Déconnecter la session")) {
                    appState.disconnect(enterStandby: false)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming && !appState.isConnecting)
            }
        }

        Window(L("DualStream — Flux"), id: "stream") {
            StreamStageView()
                .appAccent(AppIconStyle.resolved(appState.settings.preferences.selectedAppIcon))
                .handlesWindowRequests()
                .environmentObject(appState)
                .frame(minWidth: appState.isMiniWindow ? MiniWindow.smallest.width : 960,
                       minHeight: appState.isMiniWindow ? MiniWindow.smallest.height : 540)
                .environment(\.locale, languageManager.locale)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)

        MenuBarExtra(isInserted: menuBarIconShown) {
            MenuBarContent()
                .appAccent(AppIconStyle.resolved(appState.settings.preferences.selectedAppIcon))
                .environmentObject(appState)
                .environment(\.locale, languageManager.locale)
        } label: {
            MenuBarLabel()
                .environmentObject(appState)
        }
    }
}

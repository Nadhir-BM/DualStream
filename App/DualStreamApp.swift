import SwiftUI
import AppKit

@MainActor
final class DualStreamAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationWillTerminate(_ notification: Notification) {
        appState?.shutdownForTermination()
    }
}

@main
struct DualStreamApp: App {
    @NSApplicationDelegateAdaptor(DualStreamAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()
    @ObservedObject private var languageManager = LanguageManager.shared

    var body: some Scene {
        WindowGroup("DualStream", id: "studio") {
            StudioWorkspaceView()
                .environmentObject(appState)
                .frame(minWidth: 920, minHeight: 620)
                .environment(\.locale, languageManager.locale)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1080, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button(L("Rechercher des mises à jour…")) {
                    appState.updateManager.checkForUpdates(manual: true)
                }
            }
            CommandMenu("Streaming") {
                Button(L("Rafraîchir l'image (Image clé IDR)")) {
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
                .environmentObject(appState)
                .frame(minWidth: 960, minHeight: 540)
                .environment(\.locale, languageManager.locale)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)
    }
}

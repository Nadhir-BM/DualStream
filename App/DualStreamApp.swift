import SwiftUI
import AppKit

@main
struct DualStreamApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("DualStream", id: "studio") {
            StudioWorkspaceView()
                .environmentObject(appState)
                .frame(minWidth: 920, minHeight: 620)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1080, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Rechercher des mises à jour…") {
                    appState.updateManager.checkForUpdates(manual: true)
                }
            }
            CommandMenu("Streaming") {
                Button("Rafraîchir l'image (Image clé IDR)") {
                    appState.requestIDRKeyframe()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                Button(appState.isAudioMuted ? "Activer le son" : "Couper le son") {
                    appState.toggleAudioMute()
                }
                .keyboardShortcut("m", modifiers: [.command])
                .disabled(!appState.isStreaming)

                Button("Bouton PlayStation (Accueil)") {
                    appState.sendPSButton()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming)

                Divider()

                Button("Déconnecter la session") {
                    appState.disconnect(enterStandby: false)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!appState.isStreaming && !appState.isConnecting)
            }
        }

        WindowGroup("DualStream — Flux", id: "stream") {
            StreamStageView()
                .environmentObject(appState)
                .frame(minWidth: 960, minHeight: 540)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)
    }
}

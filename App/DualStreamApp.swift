import SwiftUI

@main
struct DualStreamApp: App {
    @StateObject private var appState = AppState()
    @ObservedObject private var updateManager = UpdateManager.shared

    var body: some Scene {
        WindowGroup {
            Group {
                if appState.isStreaming {
                    StreamWindowView()
                } else {
                    MainView()
                }
            }
            .environmentObject(appState)
            .environmentObject(appState.settingsStore)
            .frame(minWidth: 780, minHeight: 520)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Rechercher des mises à jour…") {
                    updateManager.checkForUpdates(manual: true)
                }
            }

            CommandMenu("Stream") {
                Button("Bouton PS (Home)") {
                    appState.sendPSHome()
                }
                .disabled(!appState.isConnected)

                Button(appState.isMicMuted ? "Activer le micro" : "Couper le micro") {
                    appState.toggleMicrophone()
                }
                .disabled(!appState.isConnected)

                Button("Rafraîchir l'image (IDR)") {
                    appState.requestIDR()
                }
                .disabled(!appState.isConnected)

                Divider()

                Button("Menu du stream") {
                    appState.streamMenuOpen.toggle()
                }
                .keyboardShortcut("o", modifiers: [.control])
                .disabled(!appState.isStreaming)

                Button("Déconnecter") {
                    appState.requestDisconnect()
                }
                .disabled(!appState.isStreaming)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(appState)
                .environmentObject(appState.settingsStore)
        }
    }
}

import SwiftUI
import AppKit
import ChiakiCore

public struct StreamWindowView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settingsStore: SettingsStore
    @State private var loginPinInput = ""
    @State private var keyboardInput = ""

    public init() {}

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !appState.settingsStore.data.disableVideo {
                VideoRendererView(
                    renderer: appState.videoRenderer,
                    aspectMode: appState.settingsStore.data.aspectMode,
                    onMouseDown: { event, _ in
                        appState.keyboardMouseMapper.handleMouseDown(event: event)
                    },
                    onMouseUp: { event, _ in
                        appState.keyboardMouseMapper.handleMouseUp(event: event)
                    },
                    onMouseDragged: { event, size in
                        appState.keyboardMouseMapper.handleMouseDragged(event: event, viewSize: size)
                    }
                )
                .ignoresSafeArea()
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("Vidéo désactivée dans les paramètres")
                        .foregroundStyle(.secondary)
                }
            }

            if appState.cantDisplay {
                VStack(spacing: 8) {
                    Image(systemName: "lock.display")
                        .font(.system(size: 40))
                        .foregroundStyle(.yellow)
                    Text("Cet écran est protégé sur la console et ne peut pas être diffusé en Lecture à distance.")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if appState.isConnecting && appState.streamErrorTitle == nil {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(appState.activeConsoleName)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                    Text(appState.streamStatusMessage)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.8))
                    Text("Ctrl+O pour ouvrir le menu du stream")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(28)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
            }

            if let errTitle = appState.streamErrorTitle {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.red)
                    Text(errTitle)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    if let msg = appState.streamErrorMessage {
                        Text(msg)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(maxWidth: 420)
                    }
                    Button("Retour aux consoles") {
                        appState.stopStream(sleepConsole: false)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(28)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }

            if appState.settingsStore.data.showStreamStats && appState.isConnected && !appState.streamMenuOpen {
                VStack {
                    HStack {
                        StreamStatsHUD(
                            consoleName: appState.activeConsoleName,
                            stats: appState.videoStats,
                            bitrateMbps: appState.measuredBitrateMbps,
                            isMicMuted: appState.isMicMuted
                        )
                        Spacer()
                    }
                    Spacer()
                }
                .padding(14)
                .allowsHitTesting(false)
            }

            // Floating quick button in top-right corner
            VStack {
                HStack {
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            appState.streamMenuOpen.toggle()
                        }
                    } label: {
                        Image(systemName: appState.streamMenuOpen ? "xmark.circle.fill" : "slider.horizontal.3")
                            .font(.title3)
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Menu du stream (Ctrl+O)")
                }
                Spacer()
            }
            .padding(14)

            if appState.streamMenuOpen {
                VStack {
                    Spacer()
                    streamMenuBar
                }
                .padding(20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(minWidth: 800, minHeight: 450)
        .sheet(isPresented: $appState.loginPinRequested) {
            VStack(spacing: 14) {
                Text("Code PIN de connexion console")
                    .font(.headline)
                if appState.loginPinIncorrect {
                    Text("PIN incorrect, veuillez réessayer.")
                        .foregroundStyle(.red)
                        .font(.caption)
                }
                SecureField("PIN à 4 chiffres", text: $loginPinInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                HStack {
                    Button("Annuler") {
                        appState.stopStream(sleepConsole: false)
                    }
                    Button("Valider") {
                        let pin = loginPinInput
                        loginPinInput = ""
                        appState.submitLoginPIN(pin)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(loginPinInput.count != 4)
                }
            }
            .padding(24)
        }
        .sheet(isPresented: $appState.keyboardDialogOpen) {
            VStack(spacing: 14) {
                Text("Clavier console")
                    .font(.headline)
                TextField("Texte à envoyer", text: $keyboardInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 340)
                HStack {
                    Button("Annuler") {
                        appState.sendKeyboardText("", accept: false)
                    }
                    Button("Envoyer") {
                        appState.sendKeyboardText(keyboardInput, accept: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .onAppear { keyboardInput = appState.keyboardPromptText }
        }
        .confirmationDialog("Déconnecter la session", isPresented: $appState.showDisconnectPrompt) {
            Button("Déconnecter uniquement") {
                appState.stopStream(sleepConsole: false)
            }
            Button("Mettre la console en veille & Déconnecter") {
                appState.stopStream(sleepConsole: true)
            }
            Button("Annuler", role: .cancel) {}
        }
    }

    private var streamMenuBar: some View {
        HStack(spacing: 12) {
            Button {
                appState.sendPSHome()
            } label: {
                Label("Bouton PS", systemImage: "house.fill")
            }

            Button {
                appState.toggleMicrophone()
            } label: {
                Label(
                    appState.isMicMuted ? "Micro coupé" : "Micro actif",
                    systemImage: appState.isMicMuted ? "mic.slash.fill" : "mic.fill"
                )
            }
            .tint(appState.isMicMuted ? .secondary : .green)

            Button {
                appState.requestIDR()
            } label: {
                Label("Rafraîchir image", systemImage: "arrow.triangle.2.circlepath")
            }

            Menu {
                ForEach(StreamAspectMode.allCases) { mode in
                    Button {
                        settingsStore.data.aspectMode = mode
                    } label: {
                        HStack {
                            Text(mode.displayName)
                            if settingsStore.data.aspectMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Affichage", systemImage: "aspectratio")
            }

            Button {
                NSApp.keyWindow?.toggleFullScreen(nil)
            } label: {
                Label("Plein écran", systemImage: "arrow.up.left.and.arrow.down.right")
            }

            Divider()
                .frame(height: 22)

            Button(role: .destructive) {
                appState.stopStream(sleepConsole: true)
            } label: {
                Label("Veille", systemImage: "moon.fill")
            }

            Button(role: .destructive) {
                appState.requestDisconnect()
            } label: {
                Label("Quitter", systemImage: "xmark.circle.fill")
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(.white.opacity(0.15), lineWidth: 1)
        )
    }
}

private struct StreamStatsHUD: View {
    let consoleName: String
    let stats: VideoStreamStats
    let bitrateMbps: Double
    let isMicMuted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(consoleName)
                .fontWeight(.semibold)
            if stats.width > 0 && stats.height > 0 {
                Text("\(stats.width)×\(stats.height)")
            }
            Text(String(format: "%.1f FPS", stats.fps))
            Text(String(format: "%.2f Mbps", bitrateMbps))
            if stats.framesLost > 0 {
                Text("Perte: \(stats.framesLost)")
                    .foregroundStyle(.orange)
            }
            Image(systemName: isMicMuted ? "mic.slash" : "mic.fill")
                .foregroundStyle(isMicMuted ? Color.secondary : Color.green)
        }
        .font(.system(.caption, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
    }
}

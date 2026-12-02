import SwiftUI
import UniformTypeIdentifiers
import ChiakiCore

public struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var settingsStore: SettingsStore
    @ObservedObject private var updateManager = UpdateManager.shared
    @State private var importExportMessage: String?

    public init() {}

    public var body: some View {
        TabView {
            generalTab
                .tabItem { Label("Général", systemImage: "gearshape") }

            videoTab
                .tabItem { Label("Vidéo & Stream", systemImage: "tv") }

            audioTab
                .tabItem { Label("Audio & Micro", systemImage: "speaker.wave.2") }

            controllerTab
                .tabItem { Label("Manette & Clavier", systemImage: "gamecontroller") }

            psnRemoteTab
                .tabItem { Label("PSN & Réseau", systemImage: "network") }

            consolesTab
                .tabItem { Label("Consoles", systemImage: "tray.full") }

            updatesTab
                .tabItem { Label("Mise à jour", systemImage: "arrow.triangle.2.circlepath") }
        }
        .padding(20)
        .frame(width: 680, height: 520)
    }

    private var generalTab: some View {
        Form {
            Picker("Action lors de la déconnexion :", selection: $settingsStore.data.disconnectAction) {
                ForEach(DisconnectAction.allCases) { action in
                    Text(action.displayName).tag(action)
                }
            }

            Picker("Mise en veille du Mac pendant un stream :", selection: $settingsStore.data.macSleepAction) {
                ForEach(MacSleepAction.allCases) { action in
                    Text(action.displayName).tag(action)
                }
            }

            Toggle("Mode Streamer (masque les adresses IP)", isOn: $settingsStore.data.streamerMode)
            Toggle("Logs verbeux (CHIAKI_LOG_VERBOSE)", isOn: $settingsStore.data.verboseLogging)
                .onChange(of: settingsStore.data.verboseLogging) { _, _ in
                    appState.logger.setLevelMask(settingsStore.logLevelMask)
                }
        }
        .formStyle(.grouped)
    }

    private var videoTab: some View {
        Form {
            Section("Affichage") {
                Picker("Format d'image :", selection: $settingsStore.data.aspectMode) {
                    ForEach(StreamAspectMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Toggle("Afficher les statistiques en direct", isOn: $settingsStore.data.showStreamStats)
                Toggle("Ajustement automatique du profil vidéo", isOn: $settingsStore.data.videoProfileAutoDowngrade)
                Toggle("Demander une image clé (IDR) sur erreur FEC", isOn: $settingsStore.data.enableIDROnFECFailure)
                Toggle("Désactiver la vidéo (audio uniquement)", isOn: $settingsStore.data.disableVideo)
            }

            Section("PS5 (Réseau local)") {
                VideoProfileEditor(profile: $settingsStore.data.localPS5Profile, isPS5: true)
            }

            Section("PS4 (Réseau local)") {
                VideoProfileEditor(profile: $settingsStore.data.localPS4Profile, isPS5: false)
            }

            Section("PS5 (PSN Internet)") {
                VideoProfileEditor(profile: $settingsStore.data.remotePS5Profile, isPS5: true)
            }

            Section("PS4 (PSN Internet)") {
                VideoProfileEditor(profile: $settingsStore.data.remotePS4Profile, isPS5: false)
            }
        }
        .formStyle(.grouped)
    }

    private var audioTab: some View {
        Form {
            HStack {
                Text("Volume")
                Slider(value: $settingsStore.data.audioVolume, in: 0...1.5, step: 0.05)
                    .onChange(of: settingsStore.data.audioVolume) { _, newVal in
                        appState.audioEngine.setVolume(Float(newVal))
                    }
                Text("\(Int(settingsStore.data.audioVolume * 100))%")
                    .frame(width: 48, alignment: .trailing)
            }

            Stepper("Buffer audio : \(settingsStore.data.audioBufferFrames) frames", value: $settingsStore.data.audioBufferFrames, in: 480...9600, step: 480)
            Toggle("Activer le microphone au démarrage du stream", isOn: $settingsStore.data.startMicUnmuted)
            Toggle("Désactiver l'audio", isOn: $settingsStore.data.disableAudio)
        }
        .formStyle(.grouped)
    }

    private var controllerTab: some View {
        Form {
            Section("Manette DualSense / GameController") {
                Toggle("Activer les fonctionnalités DualSense (Gâchettes, LED, Touchpad)", isOn: $settingsStore.data.enableDualSense)
                Picker("Intensité des vibrations :", selection: $settingsStore.data.rumbleIntensity) {
                    ForEach(RumbleHapticsIntensitySetting.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
            }

            Section("Clavier & Souris") {
                Toggle("Contrôle au clavier (ZQSD/WASD + Flèches + Entrée/Retour)", isOn: $settingsStore.data.keyboardControllerEnabled)
                Toggle("Souris utilisée comme pavé tactile (cliquer-glisser)", isOn: $settingsStore.data.mouseTouchEnabled)
                Button("Réinitialiser les touches par défaut") {
                    settingsStore.data.keyMappings = SettingsStore.defaultKeyMappings()
                }
            }

            Section("Manettes détectées") {
                if appState.gameControllerManager.connectedGamepads.isEmpty {
                    Text("Aucune manette détectée (connectez une DualSense, DualShock 4 ou Xbox en USB/Bluetooth).")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.gameControllerManager.connectedGamepads) { gp in
                        HStack {
                            Image(systemName: "gamecontroller.fill")
                                .foregroundStyle(.green)
                            Text(gp.name)
                            Spacer()
                            if gp.isDualSense {
                                Text("DualSense").font(.caption).foregroundStyle(.blue)
                            } else if gp.isDualShock {
                                Text("DualShock 4").font(.caption).foregroundStyle(.indigo)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var psnRemoteTab: some View {
        Form {
            Section("Compte PlayStation Network") {
                if let tokens = settingsStore.data.psnTokens {
                    LabeledContent("Account-ID", value: tokens.accountIDBase64 ?? "Inconnu")
                    LabeledContent("Expiration jeton", value: tokens.expiresAt.formatted(date: .abbreviated, time: .shortened))
                    Button("Supprimer les jetons PSN", role: .destructive) {
                        settingsStore.data.psnTokens = nil
                        appState.refreshPSNConsolesIfLoggedIn()
                    }
                } else {
                    Text("Non connecté à PSN. Utilisez le bouton « Connexion PSN » de la fenêtre principale.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("NAT Traversal / Port Guessing (Remote Play Internet)") {
                Toggle("Forcer le Port Guessing (utile sur partage 4G/5G ou NAT strict)", isOn: $settingsStore.data.portGuessingEnabled)
                Stepper("Nombre de ports devinés : \(settingsStore.data.portGuessCount)", value: $settingsStore.data.portGuessCount, in: 10...500, step: 5)
                Stepper("Nombre de sockets ouverts : \(settingsStore.data.portGuessSocketCount)", value: $settingsStore.data.portGuessSocketCount, in: 10...500, step: 10)
            }
        }
        .formStyle(.grouped)
    }

    private var consolesTab: some View {
        Form {
            Section("Consoles enregistrées") {
                if settingsStore.data.registeredConsoles.isEmpty {
                    Text("Aucune console enregistrée.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settingsStore.data.registeredConsoles) { console in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(console.serverNickname)
                                Text("\(console.target.displayName) • MAC \(console.serverMACString)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Supprimer", role: .destructive) {
                                settingsStore.removeRegisteredConsole(mac: console.serverMAC)
                            }
                        }
                    }
                }
            }

            Section("Consoles masquées") {
                if settingsStore.data.hiddenHosts.isEmpty {
                    Text("Aucune console masquée.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settingsStore.data.hiddenHosts) { hidden in
                        HStack {
                            Text(hidden.serverNickname)
                            Spacer()
                            Button("Réafficher") {
                                settingsStore.unhideHost(mac: hidden.serverMAC)
                            }
                        }
                    }
                }
            }

            Section("Sauvegarde") {
                HStack {
                    Button("Exporter les paramètres (JSON)...") {
                        exportJSON()
                    }
                    Button("Importer les paramètres (JSON)...") {
                        importJSON()
                    }
                }
                if let msg = importExportMessage {
                    Text(msg).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var updatesTab: some View {
        Form {
            Section("Version") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("DualStream v\(updateManager.currentAppVersion)")
                            .font(.headline)
                        Text("Build \(updateManager.currentBuildNumber) • GitHub Releases (\(UpdateManager.repoOwner)/\(UpdateManager.repoName))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Vérifier maintenant") {
                        updateManager.checkForUpdates(manual: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isUpdateBusy)
                }

                Toggle("Vérifier automatiquement au démarrage et toutes les 12 heures", isOn: $updateManager.autoCheckEnabled)

                if let lastChecked = updateManager.lastChecked {
                    HStack {
                        Text("Dernière vérification")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(lastChecked, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }

            Section("État de la mise à jour") {
                updateStatusView
            }
        }
        .formStyle(.grouped)
    }

    private var isUpdateBusy: Bool {
        switch updateManager.state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updateManager.state {
        case .idle:
            Label("Aucune vérification récente en cours.", systemImage: "info.circle")
                .foregroundStyle(.secondary)

        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Recherche d'une nouvelle version sur GitHub…")
                    .foregroundStyle(.secondary)
            }

        case .upToDate(let version):
            Label("DualStream v\(version) est à jour.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)

        case .updateAvailable(let version, let notes, _):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Nouvelle version disponible : v\(version)", systemImage: "arrow.down.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.blue)
                    Spacer()
                    Button("Télécharger et installer") {
                        updateManager.downloadAndInstall()
                    }
                    .buttonStyle(.borderedProminent)
                }

                if !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView {
                        Text(notes)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Téléchargement de la mise à jour…")
                    Spacer()
                    Text("\(Int(progress * 100)) %")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress)
                HStack {
                    Spacer()
                    Button("Annuler") {
                        updateManager.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                }
            }

        case .installing:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Extraction et préparation de la mise à jour…")
            }

        case .readyToRestart(let version):
            HStack {
                Label("DualStream v\(version) prêt à être installé", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("Redémarrer et installer") {
                    updateManager.applyUpdateAndRelaunch()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }

        case .error(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
                Button("Réessayer") {
                    updateManager.checkForUpdates(manual: true)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func exportJSON() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "dualstream-settings.json"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try appState.settingsStore.exportSettings(to: url)
                importExportMessage = "Export réussi vers \(url.lastPathComponent)"
            } catch {
                importExportMessage = "Erreur export : \(error.localizedDescription)"
            }
        }
    }

    private func importJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try appState.settingsStore.importSettings(from: url)
                appState.syncDiscoveryManualHosts()
                appState.refreshPSNConsolesIfLoggedIn()
                importExportMessage = "Import réussi depuis \(url.lastPathComponent)"
            } catch {
                importExportMessage = "Erreur import : \(error.localizedDescription)"
            }
        }
    }
}

private struct VideoProfileEditor: View {
    @Binding var profile: ChiakiVideoProfileConfig
    let isPS5: Bool

    var body: some View {
        Picker("Résolution", selection: $profile.resolution) {
            ForEach(ChiakiResolutionPreset.allCases) { res in
                Text(res.displayName).tag(res)
            }
        }
        Picker("FPS", selection: $profile.fps) {
            ForEach(ChiakiFPSPreset.allCases) { fps in
                Text(fps.displayName).tag(fps)
            }
        }
        if isPS5 {
            Picker("Codec", selection: $profile.codec) {
                ForEach(ChiakiVideoCodec.allCases) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
        }
        HStack {
            Text("Bitrate (kbps)")
            TextField("Bitrate", value: $profile.bitrateKbps, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 110)
        }
    }
}

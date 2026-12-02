import SwiftUI
import ChiakiCore

public struct MainView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var updateManager = UpdateManager.shared
    @State private var showManualHostSheet = false
    @State private var showPSNLoginSheet = false
    @State private var showLogSheet = false
    @State private var registPrefill: RegistPrefill?
    @State private var consolePinTarget: ConsoleDisplayItem?
    @State private var consolePinText = ""

    public struct RegistPrefill: Identifiable {
        public let id = UUID()
        public let host: String
        public let target: ChiakiConsoleTarget
    }

    public init() {}

    private let columns = [
        GridItem(.adaptive(minimum: 300, maximum: 380), spacing: 16)
    ]

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                updateBanner

                Group {
                    if appState.consoleItems.isEmpty {
                        emptyStateView
                    } else {
                        ScrollView {
                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(appState.consoleItems) { item in
                                    ConsoleCardView(
                                        item: item,
                                        streamerMode: appState.settingsStore.data.streamerMode,
                                        onConnect: {
                                            if item.isRegistered || item.source == .psnRemote {
                                                appState.connect(to: item)
                                            } else {
                                                registPrefill = RegistPrefill(host: item.hostAddress, target: item.target)
                                            }
                                        },
                                        onRegister: {
                                            registPrefill = RegistPrefill(host: item.hostAddress, target: item.target)
                                        },
                                        onWakeUp: {
                                            appState.wakeUp(item: item)
                                        },
                                        onSetConsolePin: {
                                            consolePinText = item.registeredConsole?.consolePin ?? ""
                                            consolePinTarget = item
                                        },
                                        onHide: {
                                            if let mac = item.registeredConsole?.serverMAC ?? macData(fromHex: item.macAddressHex) {
                                                appState.settingsStore.hideHost(mac: mac, nickname: item.name)
                                            }
                                        },
                                        onDeleteManual: {
                                            if let manual = item.manualHost {
                                                appState.settingsStore.removeManualHost(id: manual.id)
                                                appState.syncDiscoveryManualHosts()
                                            }
                                        }
                                    )
                                }
                            }
                            .padding(20)
                        }
                    }
                }
            }
            .navigationTitle("DualStream")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if case .updateAvailable(let version, _, _) = updateManager.state {
                        Button {
                            updateManager.downloadAndInstall()
                        } label: {
                            Label("MAJ v\(version)", systemImage: "arrow.down.circle.fill")
                                .foregroundStyle(.blue)
                        }
                        .help("Télécharger et installer DualStream v\(version)")
                    } else if case .readyToRestart(let version) = updateManager.state {
                        Button {
                            updateManager.applyUpdateAndRelaunch()
                        } label: {
                            Label("Redémarrer v\(version)", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                                .foregroundStyle(.green)
                        }
                        .help("Redémarrer DualStream pour installer la v\(version)")
                    }

                    gamepadBadge

                    Button {
                        showPSNLoginSheet = true
                    } label: {
                        Label(
                            appState.settingsStore.data.psnTokens == nil ? "Connexion PSN" : "PSN Connecté",
                            systemImage: appState.settingsStore.data.psnTokens == nil ? "person.crop.circle.badge.plus" : "person.crop.circle.badge.checkmark"
                        )
                    }
                    .help("Configurer la connexion PSN (Remote Play Internet & Account-ID)")

                    if appState.settingsStore.data.psnTokens != nil {
                        Button {
                            appState.refreshPSNConsolesIfLoggedIn()
                        } label: {
                            Label("Actualiser PSN", systemImage: "arrow.clockwise")
                        }
                    }

                    Button {
                        showManualHostSheet = true
                    } label: {
                        Label("Hôte manuel", systemImage: "plus.circle")
                    }

                    Button {
                        registPrefill = RegistPrefill(host: "", target: .ps5_1)
                    } label: {
                        Label("Enregistrer", systemImage: "key.fill")
                    }

                    Button {
                        showLogSheet = true
                    } label: {
                        Label("Logs", systemImage: "terminal")
                    }

                    SettingsLink {
                        Label("Paramètres", systemImage: "gearshape")
                    }
                }
            }
        }
        .sheet(isPresented: $showManualHostSheet) {
            AddManualHostSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showPSNLoginSheet) {
            PSNLoginSheet()
                .environmentObject(appState)
        }
        .sheet(item: $registPrefill) { prefill in
            RegisterConsoleSheet(initialHost: prefill.host, initialTarget: prefill.target)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showLogSheet) {
            LogViewerView()
                .environmentObject(appState)
        }
        .alert("PIN de connexion console", isPresented: Binding(
            get: { consolePinTarget != nil },
            set: { if !$0 { consolePinTarget = nil } }
        )) {
            TextField("PIN à 4 chiffres (vide pour effacer)", text: $consolePinText)
            Button("Enregistrer") {
                if var reg = consolePinTarget?.registeredConsole {
                    reg.consolePin = consolePinText.trimmingCharacters(in: .whitespacesAndNewlines)
                    appState.settingsStore.upsertRegisteredConsole(reg)
                }
                consolePinTarget = nil
            }
            Button("Annuler", role: .cancel) { consolePinTarget = nil }
        }
        .alert(appState.streamErrorTitle ?? "Erreur", isPresented: Binding(
            get: { appState.streamErrorTitle != nil && !appState.isStreaming },
            set: { if !$0 { appState.streamErrorTitle = nil; appState.streamErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                appState.streamErrorTitle = nil
                appState.streamErrorMessage = nil
            }
        } message: {
            Text(appState.streamErrorMessage ?? "")
        }
    }

    @ViewBuilder
    private var updateBanner: some View {
        switch updateManager.state {
        case .updateAvailable(let version, _, _):
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mise à jour disponible : DualStream v\(version)")
                        .font(.subheadline.weight(.semibold))
                    Text("Vous utilisez actuellement la version \(updateManager.currentAppVersion).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Installer la v\(version)") {
                    updateManager.downloadAndInstall()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    updateManager.dismissCurrentState()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.blue.opacity(0.10))
            .overlay(alignment: .bottom) { Divider() }

        case .downloading(let progress):
            HStack(spacing: 12) {
                ProgressView(value: progress)
                    .frame(width: 140)
                Text("Téléchargement de la mise à jour… \(Int(progress * 100)) %")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Annuler") {
                    updateManager.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .overlay(alignment: .bottom) { Divider() }

        case .installing:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Préparation de la mise à jour…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .overlay(alignment: .bottom) { Divider() }

        case .readyToRestart(let version):
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                Text("DualStream v\(version) est prêt à être installé.")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Redémarrer et installer") {
                    updateManager.applyUpdateAndRelaunch()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.green.opacity(0.12))
            .overlay(alignment: .bottom) { Divider() }

        default:
            EmptyView()
        }
    }

    private var gamepadBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: appState.gameControllerManager.connectedGamepads.isEmpty ? "gamecontroller" : "gamecontroller.fill")
                .foregroundStyle(appState.gameControllerManager.connectedGamepads.isEmpty ? Color.secondary : Color.green)
            Text(appState.gameControllerManager.connectedGamepads.isEmpty ? "Clavier/Souris" : "\(appState.gameControllerManager.connectedGamepads.count) manette(s)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.5), in: Capsule())
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "playstation.logo")
                .font(.system(size: 56))
                .foregroundStyle(.blue.gradient)
            Text("Recherche de consoles PS4 / PS5 sur le réseau...")
                .font(.title2.weight(.semibold))
            Text("Assurez-vous que la Lecture à distance (Remote Play) est activée sur votre console et qu'elle est sur le même réseau local, ou connectez votre compte PSN.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 480)
            HStack(spacing: 12) {
                Button("Ajouter une IP manuellement") {
                    showManualHostSheet = true
                }
                .buttonStyle(.bordered)
                Button("Connexion PSN") {
                    showPSNLoginSheet = true
                }
                .buttonStyle(.borderedProminent)
            }
            ProgressView()
                .controlSize(.small)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func macData(fromHex hex: String) -> Data? {
        guard hex.count == 12 else { return nil }
        var bytes = [UInt8]()
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }
}

public struct ConsoleCardView: View {
    public let item: ConsoleDisplayItem
    public let streamerMode: Bool
    public let onConnect: () -> Void
    public let onRegister: () -> Void
    public let onWakeUp: () -> Void
    public let onSetConsolePin: () -> Void
    public let onHide: () -> Void
    public let onDeleteManual: () -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(item.isPS5 ? Color.blue.opacity(0.15) : Color.indigo.opacity(0.15))
                        .frame(width: 48, height: 48)
                    Image(systemName: "gamecontroller.fill")
                        .font(.title2)
                        .foregroundStyle(item.isPS5 ? .blue : .indigo)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(item.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(item.isPS5 ? "PS5" : "PS4")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(item.isPS5 ? Color.blue.opacity(0.2) : Color.indigo.opacity(0.2), in: Capsule())
                    }

                    Text(streamerMode ? "•••.•••.•••.•••" : item.hostAddress)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                stateBadge
            }

            if !item.runningAppName.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "play.circle.fill")
                        .foregroundStyle(.green)
                    Text(item.runningAppName)
                        .font(.caption)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                if item.isRegistered {
                    Label("Enregistrée", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Label("Non enregistrée", systemImage: "key")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if !item.systemVersion.isEmpty {
                    Text("• FW \(item.systemVersion)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 8) {
                Button(action: onConnect) {
                    Label(
                        item.isRegistered || item.source == .psnRemote ? "Jouer" : "Enregistrer",
                        systemImage: item.isRegistered || item.source == .psnRemote ? "play.fill" : "key.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(item.isRegistered ? .blue : .orange)

                if item.canWakeUp {
                    Button(action: onWakeUp) {
                        Image(systemName: "power")
                    }
                    .buttonStyle(.bordered)
                    .help("Réveiller la console (Wake-on-LAN)")
                }

                Menu {
                    Button("Enregistrer à nouveau...", action: onRegister)
                    if item.isRegistered {
                        Button("Définir le PIN console...", action: onSetConsolePin)
                    }
                    if item.source == .discoveredLAN || item.isRegistered {
                        Button("Masquer cette console", action: onHide)
                    }
                    if item.manualHost != nil {
                        Divider()
                        Button("Supprimer l'hôte manuel", role: .destructive, action: onDeleteManual)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 28)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(.quaternary, lineWidth: 1)
        )
    }

    private var stateBadge: some View {
        let color: Color
        switch item.state {
        case .ready: color = .green
        case .standby: color = .orange
        case .unknown: color = .gray
        }
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(item.state.displayName)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.4), in: Capsule())
    }
}

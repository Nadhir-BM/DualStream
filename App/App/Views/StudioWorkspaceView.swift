import SwiftUI
import Translation
import AppKit
import DualStreamKit

public enum StudioSection: String, CaseIterable, Identifiable {
    case consoles = "Consoles"
    case social = "Amis et chats"
    case psnAccount = "Compte PSN"
    case general = "Général"
    case video = "Vidéo"
    case performance = "Performances"
    case audio = "Audio"
    case network = "Réseau"
    case controller = "Manette"
    case controls = "Touches"
    case captures = "Captures"
    case advanced = "Avancé"
    case appearance = "Langue et style"
    case updates = "Mises à jour"
    case diagnostics = "Diagnostic"

    public var id: String { rawValue }

    /// Name shown in the sidebar, in the chosen language.
    public var title: String { L(rawValue) }

    public var iconName: String {
        switch self {
        case .consoles: return "gamecontroller.fill"
        case .social: return "bubble.left.and.bubble.right.fill"
        case .psnAccount: return "person.crop.circle.badge.checkmark"
        case .general: return "gearshape.fill"
        case .video: return "sparkles.tv.fill"
        case .performance: return "speedometer"
        case .audio: return "speaker.wave.2.fill"
        case .network: return "wifi"
        case .controller: return "gamecontroller"
        case .controls: return "keyboard"
        case .captures: return "camera.fill"
        case .advanced: return "slider.horizontal.3"
        case .appearance: return "app.badge.fill"
        case .updates: return "arrow.down.circle.fill"
        case .diagnostics: return "waveform.path.ecg.rectangle"
        }
    }

    /// Settings category reset by this section's "Réinitialiser" button.
    public var category: SettingsCategory? {
        switch self {
        case .general: return .general
        case .video: return .video
        case .performance: return .performance
        case .audio: return .audio
        case .network: return .network
        case .controller: return .controller
        case .advanced: return .advanced
        default: return nil
        }
    }

    static let playGroup: [StudioSection] = [.consoles, .psnAccount]
    static let settingsGroup: [StudioSection] = [.general, .video, .performance, .audio, .network, .controller, .captures, .advanced]
    static let appGroup: [StudioSection] = [.appearance, .updates, .diagnostics]

    /// Consoles, or the section named by DS_INITIAL_SECTION (development only, e.g. "controls"):
    /// used with DS_SETTINGS_DIR to capture the README screenshots.
    static var initial: StudioSection? {
        guard let name = ProcessInfo.processInfo.environment["DS_INITIAL_SECTION"],
              let section = allCases.first(where: { "\($0)" == name }) else { return nil }
        return section
    }
}

public struct StudioWorkspaceView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var updateManager = UpdateManager.shared
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.openWindow) private var openWindow

    /// Groups left open on the advanced page "Image et fluidité" (all folded when the app opens).
    @State private var openPictureDetails: Set<String> = []
    @State private var selectedSection: StudioSection = .initial ?? .consoles
    /// A capture is open in the gallery.
    @State private var isViewingCapture = false
    @State private var tab: MainTab = Self.tab(for: .initial)
    /// Console clicked on the home page; nil = the last one played.
    @State private var homeSelection: String?
    @State private var chatShowsFriends = false
    @State private var chatOpen = StudioSection.initial == .social
    @State private var loginItemOn = LoginItem.isEnabled
    @State private var loginItemError: String?
    /// The sheets get their values with the request: separate state variables reached them one opening late.
    private struct PairingRequest: Identifiable {
        let id = UUID()
        var host: String, platform: DSConsolePlatform, accountID: String, changesAccount: Bool
    }
    private struct ManualRequest: Identifiable {
        let id = UUID()
        var name = "", mac: Data?
    }
    @State private var pairingRequest: PairingRequest?
    /// Console whose name is being edited on its card, and the name being typed.
    @State private var renamingCardID: String?
    @State private var renameDraft = ""
    @State private var hoveredCardID: String?
    @FocusState private var renameFieldFocused: Bool
    @State private var manualRequest: ManualRequest?
    @State private var showPSNSheet = false
    @State private var logSearchText = ""
    @State private var newConfigurationName = ""
    @State private var confirmRestoreAll = false
    /// Console whose connection is being tested from the home page.
    @State private var testedCard: ConsoleCardModel?
    @State private var backupMessage: String?

    public init() {}

    /// Launch-time update prompt: once per launch, never over a game session.
    @State private var updatePromptDismissed = false
    /// Presentation of the new version: once after an update, or from the settings.
    @State private var showsWhatsNew = false
    private static var whatsNewChecked = false
    private var isPresenting: Bool { showsWhatsNew && !showsUpdatePrompt && !appState.isStreaming && !appState.isConnecting }
    /// Account ID and user ID stay hidden until the avatar is clicked.
    @State private var showPSNAccountDetails = false
    @State private var microphones: [AudioInputDevice] = []
    @State private var audioOutput: AudioOutputDeviceInfo?
    @State private var commandInstalled = TerminalInstaller.isInstalled
    @State private var commandMessage: String?
    @State private var connectionTestConsoleID: String?
    @State private var connectionTestIncludesInternet = false

    private var showsUpdatePrompt: Bool {
        guard !updatePromptDismissed, !appState.isStreaming, !appState.isConnecting else { return false }
        switch updateManager.state {
        case .updateAvailable, .downloading, .readyToRestart, .installing: return true
        default: return false
        }
    }

    public var body: some View {
        ZStack {
            HomeBackdrop(style: AppIconStyle.resolved(appState.settings.preferences.selectedAppIcon),
                         strength: tab == .consoles ? 1 : 0.35, moves: !appState.isStreaming && !appState.isConnecting && !isPresenting)
                // Settings are full of text: darker, over the whole window so no edge shows under the menu.
                .overlay(Color.black.opacity(tab == .settings ? 0.25 : 0).animation(.easeInOut(duration: 0.4), value: tab))
                .contentShape(Rectangle())
                .onTapGesture { chatOpen = false }
            VStack(spacing: 0) {
                MainHeader(tab: $tab, chatOpen: $chatOpen, social: appState.social, hasUpdate: updateManager.state.hasUpdateAvailable)
                PageSwitcher(tab: tab) { page($0) }
                    .task(id: appState.screenshotFolder) { await GalleryView.warm(appState.screenshotFolder, recordingSince: appState.recordingStartedAt) }
                    .overlay {
                        // A click anywhere else closes the chat, and does nothing more.
                        if chatOpen {
                            Color.clear.contentShape(Rectangle()).onTapGesture { chatOpen = false }.accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if chatOpen {
                            SocialView(social: appState.social, showsFriends: $chatShowsFriends, watchedFriends: appState.settings.preferences.friendAlertIDs,
                                       onWatchFriend: { appState.toggleFriendAlert($0) }) { chatOpen = false }
                                .padding(.trailing, 20)
                                .padding(.bottom, 40) // halfway up the window, not of the area under the menu
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .animation(.easeOut(duration: 0.22), value: chatOpen)
            }
        }
        .ignoresSafeArea()
        .background {
            // Escape goes back to the first page. The chat, an update card and a console being
            // renamed use the key first, to close.
            Button("") { goHomeWithEscape() }
                .keyboardShortcut(.cancelAction)
                .disabled(tab == .consoles || isViewingCapture || chatOpen || showsUpdatePrompt || isPresenting || renamingCardID != nil)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .task(id: appState.pageLink) { await followLink() }
        .preferredColorScheme(.dark)
        .overlay {
            if showsUpdatePrompt {
                UpdatePromptOverlay(updateManager: updateManager) {
                    withAnimation(.easeOut(duration: 0.2)) { updatePromptDismissed = true }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: showsUpdatePrompt)
        .overlay {
            if isPresenting {
                WhatsNewView {
                    WhatsNew.markPresented()
                    showsWhatsNew = false
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: isPresenting)
        .onAppear {
            guard !Self.whatsNewChecked else { return }
            Self.whatsNewChecked = true
            showsWhatsNew = WhatsNew.isDue(appState.settings)
        }
        .background {
            // Translates the waiting update's notes ahead of time (only if the language is already
            // installed), so the card shows them translated at once.
            if !showsUpdatePrompt, updateManager.state.hasUpdateAvailable, !updateManager.latestReleaseNotes.isEmpty {
                ReleaseNotesView(notes: updateManager.latestReleaseNotes, installedBuild: updateManager.currentAppBuild, prefetchOnly: true)
                    .frame(width: 1, height: 1)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .sheet(item: $pairingRequest) { request in
            ConsolePairingModal(
                initialHost: request.host,
                initialPlatform: request.platform,
                initialAccountID: request.accountID,
                changingAccount: request.changesAccount
            )
            .environmentObject(appState)
        }
        .sheet(item: $manualRequest) { request in
            ManualEndpointModal(
                initialName: request.name,
                initialPairedMAC: request.mac
            )
            .environmentObject(appState)
        }
        .sheet(item: $testedCard) { ConnectionVerdictView(card: $0).environmentObject(appState) }
        .sheet(isPresented: $showPSNSheet) {
            PSNAuthModal()
                .environmentObject(appState)
        }
    }

    // MARK: - Pages

    private static func tab(for section: StudioSection?) -> MainTab {
        switch section {
        case nil, .social: return .consoles
        case .controls: return .controller
        default: return .settings
        }
    }

    /// Page asked for by a desktop widget.
    private func followLink() async {
        guard let link = appState.pageLink else { return }
        switch link {
        case .capture: // the gallery takes it itself
            chatOpen = false
            tab = .gallery
            return
        case .chat(let friend):
            chatOpen = true
            // Just started: the chats take a few seconds to come.
            for _ in 0..<20 where appState.social.isSignedIn && appState.social.directChat(with: friend) == nil {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
                if !appState.social.chats.isEmpty { break }
            }
            chatShowsFriends = !appState.social.openDirectChat(with: friend)
        default:
            chatOpen = false
            tab = .consoles
        }
        appState.pageLink = nil
    }

    private func goHomeWithEscape() {
        // While typing, Escape only leaves the text field.
        if let window = NSApp.keyWindow, window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        } else {
            tab = .consoles
        }
    }

    private func go(_ section: StudioSection) {
        tab = Self.tab(for: section)
        if tab == .settings { selectedSection = section }
    }

    @ViewBuilder private func page(_ tab: MainTab) -> some View {
        switch tab {
        case .consoles, .chat: home
        case .gallery: GalleryView(folder: appState.screenshotFolder, recordingSince: appState.recordingStartedAt, isViewing: $isViewingCapture, link: $appState.pageLink)
        case .controller: ControlsMappingView()
        case .settings:
            HStack(spacing: 0) {
                sidebar.frame(width: 215)
                Divider()
                    // Fades in, so it does not stop dead under the menu.
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12)], startPoint: .top, endPoint: .bottom))
                detailContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private var home: some View {
        let prefs = appState.settings.preferences
        let target = HomeLogic.target(in: appState.consoleCards, selectedID: homeSelection, lastMAC: prefs.lastConsoleMAC) { appState.canPlay($0) }
        let inSession = appState.isStreaming || appState.isConnecting
        let playable = target.map { appState.canPlay($0) } ?? false
        return HomeView(
            consoles: appState.consoleCards,
            targetID: target?.id,
            specs: homeSpecs(isPS5: target?.isPS5 ?? true),
            playTitle: inSession ? L("Reprendre") : (target == nil || playable ? L("Jouer") : L("Associer")),
            playDisabled: !inSession && (target == nil || appState.wakingConsoleID != nil),
            notice: appState.lastError ?? appState.remoteSetupMessage,
            social: appState.social,
            onPlay: {
                if inSession { openWindow(id: "stream") }
                else if let target, playable { play(target) }
                else if let target { openPairing(host: appState.pairingAddress(for: target), platform: target.platform) }
            },
            onSelect: { homeSelection = $0.id },
            onFriend: { friend in
                chatShowsFriends = !appState.social.openDirectChat(with: friend.id)
                chatOpen = true
            },
            onSignIn: { chatOpen = true },
            onDismissNotice: {
                if appState.lastError != nil { appState.lastError = nil } else { appState.remoteSetupMessage = nil }
            },
            consoleMenu: { AnyView(consoleMenu($0)) },
            addMenu: AnyView(addConsoleMenu)
        )
        .task {
            while !Task.isCancelled {
                // Nobody looks at the page behind other windows or in a closed one: nothing is asked.
                if NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain && $0.occlusionState.contains(.visible) }) {
                    await appState.checkRemoteConsoles()
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    /// Stream quality that will really be used on this Mac.
    private func homeSpecs(isPS5: Bool) -> String {
        let settings = appState.settings
        let profile = settings.effectiveVideoProfile(isPS5: isPS5, wiredNetwork: appState.isWiredNetwork)
        var parts = ["\(profile.height)p \(profile.maxFPS) FPS"]
        let upscaler = settings.preferences.resolvedQuality.upscaler
        if upscaler != .off { parts.append(upscaler.shortName(generating: settings.preferences.frameGeneration != .off)) }
        if profile.codec == .hevcHDR10 { parts.append("HDR") }
        parts.append(L("Écran %d Hz", screenMaxFPS))
        return parts.joined(separator: " • ")
    }

    private func play(_ card: ConsoleCardModel) {
        // It becomes the last console played: the home page follows it again.
        homeSelection = nil
        appState.play(card)
        openWindow(id: "stream")
    }

    @ViewBuilder private var addConsoleMenu: some View {
        Button("Associer (PIN)") { openPairing(host: "", platform: .ps5) }
        Button("Ajouter par IP") {
            manualRequest = ManualRequest()
        }
        if appState.settings.preferences.psnCredentials != nil {
            Button("Actualiser PSN") { appState.refreshPSNCloudConsoles() }
        } else {
            Button("Configurer mon compte PSN") { showPSNSheet = true }
        }
        Divider()
        Button("Gérer les consoles…") { go(.consoles) }
    }

    /// The name is edited on the console's card in Réglages › Consoles.
    private func renameFromAnyPage(_ card: ConsoleCardModel) {
        guard tab != .settings || selectedSection != .consoles else { return startRename(card) }
        go(.consoles)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { startRename(card) }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selectedSection) {
            Section {
                ForEach(StudioSection.playGroup) { sidebarRow($0) }
            }
            Section("Réglages") {
                ForEach(StudioSection.settingsGroup.filter { $0 != .performance && (isAdvanced || $0 != .advanced) }) { sidebarRow($0) }
            }
            Section("Application") {
                ForEach(StudioSection.appGroup) { sidebarRow($0) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                HStack(spacing: 8) {
                    Circle()
                        .fill(appState.isStreaming ? Color.green : (appState.isConnecting ? Color.orange : Color.secondary.opacity(0.4)))
                        .frame(width: 8, height: 8)
                    Text(appState.isStreaming ? L("En cours • %@", appState.activeConsoleName) : appState.statusMessage)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private func sidebarRow(_ section: StudioSection) -> some View {
        HStack(spacing: 10) {
            Image(systemName: section.iconName)
                .frame(width: 18)
            Text(sectionTitle(section))
            Spacer()
            if section == .consoles && !appState.consoleCards.isEmpty {
                Text("\(appState.consoleCards.count)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            if section == .updates && updateManager.state.hasUpdateAvailable {
                Circle()
                    .fill(Color.appAccent)
                    .frame(width: 8, height: 8)
            }
        }
        .tag(section)
        .padding(.vertical, 2)
    }

    // MARK: - Detail Switcher

    /// The title stays above the page: a page scrolls under nothing, so its text never crosses the title.
    private var detailContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text(sectionTitle(selectedSection)).font(.title2.weight(.bold))
                Spacer()
                if StudioSection.settingsGroup.contains(selectedSection) && selectedSection != .captures {
                    Picker("Niveau de détail", selection: advancedModeBinding) {
                        Text("Simple").tag(false)
                        Text("Avancé").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help(L("Simple : les réglages essentiels. Avancé : tous les réglages techniques."))
                }
            }
            .padding(.horizontal, 24)
            .frame(height: 44)
            Group {
                switch selectedSection {
                case .consoles:
                    consolesView
                case .social:
                    EmptyView() // opens as a panel over the page
                case .psnAccount:
                    psnAccountView
                case .general:
                    generalSettingsView
                case .video, .performance:
                    if isAdvanced { advancedPictureView } else { pictureSettingsView }
                case .audio:
                    audioSettingsView
                        .onAppear { appState.liveStatsViewerAppeared() }
                        .onDisappear { appState.liveStatsViewerDisappeared() }
                case .network:
                    networkSettingsView
                        .onAppear { appState.liveStatsViewerAppeared() }
                        .onDisappear { appState.liveStatsViewerDisappeared() }
                case .controller:
                    controllerSettingsView
                case .controls:
                    ControlsMappingView()
                case .captures:
                    CapturesSettingsView()
                case .advanced:
                    advancedSettingsView
                case .appearance:
                    appearanceSettingsView
                case .updates:
                    updatesView
                case .diagnostics:
                    diagnosticsView
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
    }

    private var advancedModeBinding: Binding<Bool> {
        Binding(
            get: { appState.settings.preferences.advancedSettings },
            set: { on in
                appState.settings.preferences.advancedSettings = on
                if !on && selectedSection == .advanced { selectedSection = .general }
            }
        )
    }

    /// One page for the picture and the smoothness: cards in simple mode, three questions in advanced mode.
    private func sectionTitle(_ section: StudioSection) -> String {
        section == .video || section == .performance ? L("Image et fluidité") : section.title
    }

    private var isAdvanced: Bool { appState.settings.preferences.advancedSettings }

    /// Read from macOS each time: the user can also change it in Réglages Système › Ouverture.
    private var loginItemBinding: Binding<Bool> {
        Binding(
            get: { loginItemOn },
            set: { on in
                loginItemError = LoginItem.set(on).map { L("Impossible de modifier l'ouverture à la connexion : %@", $0) }
                loginItemOn = LoginItem.isEnabled
            }
        )
    }

    /// "Réinitialiser cette catégorie" (undoable with "Revenir à la configuration précédente", in Général).
    @ViewBuilder
    private func resetSection(_ section: StudioSection) -> some View {
        if let category = section.category {
            Section {
                HStack {
                    Text("Remet les réglages de cette page par défaut. Pour revenir en arrière : Général › Revenir à la configuration précédente.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Réinitialiser « %@ »", section.title)) {
                        appState.settings.restoreDefaults([category])
                    }
                }
            }
        }
    }

    /// Caption under a setting.
    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 1. Consoles Dashboard

    private var consolesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Choisissez une console et appuyez sur Jouer.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        if appState.settings.preferences.psnCredentials != nil {
                            Button {
                                appState.refreshPSNCloudConsoles()
                            } label: {
                                if appState.isRefreshingCloudConsoles {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("Actualiser PSN", systemImage: "arrow.triangle.2.circlepath")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(appState.isRefreshingCloudConsoles)
                        }

                        Button {
                            manualRequest = ManualRequest()
                        } label: {
                            Label("Ajouter par IP", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            openPairing(host: "", platform: .ps5)
                        } label: {
                            Label("Associer (PIN)", systemImage: "link.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if case .updateAvailable(let label, _, _) = updateManager.state {
                    let version = UpdateManager.withoutBuild(label)
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(version == updateManager.currentAppVersion ? L("Une nouvelle version de DualStream est disponible") : L("DualStream v%@ est disponible", version))
                                .font(.headline)
                            Text("DualStream peut la télécharger et l'installer.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Voir la mise à jour") {
                            selectedSection = .updates
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(14)
                    .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }

                if let error = appState.lastError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.callout)
                        Spacer()
                        Button {
                            appState.lastError = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }

                if appState.isAWDLSuppressed {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi")
                            .foregroundStyle(.green)
                        Text("AirDrop est coupé tant que DualStream est ouvert, pour éviter les petites coupures du Wi-Fi. Il revient quand vous quittez DualStream.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Réactiver") { appState.restoreAWDL() }
                            .controlSize(.small)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                } else if appState.isAWDLRunning {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text("AirDrop et Handoff interrompent le Wi-Fi environ 100 ms, deux fois par seconde. Le jeu prend du retard et saccade. Coupez-les tant que DualStream est ouvert, ou branchez un câble Ethernet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Couper") { appState.suppressAWDL() }
                            .controlSize(.small)
                            .help("DualStream installe une seule fois un petit service, avec votre mot de passe administrateur. AirDrop revient quand vous quittez l'app.")
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                remoteAccessBanner

                if appState.consoleCards.isEmpty {
                    emptyConsolesPlaceholder
                } else {
                    CenteredCardsLayout(minWidth: 310, maxWidth: 460, spacing: 16) {
                        ForEach(appState.consoleCards) { card in
                            consoleCardView(card)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                    }
                    .animation(.spring(response: 0.45, dampingFraction: 0.86), value: appState.consoleCards.map(\.id))
                }
            }
            .padding(24)
        }
    }

    private var emptyConsolesPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Recherche de consoles PlayStation sur le réseau local…")
                .font(.headline)
            Text("Vérifiez que votre PS5 ou PS4 est allumée ou en mode repos, sur le même réseau que ce Mac. Vous pouvez aussi ajouter son adresse IP.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button("Ajouter une adresse IP") {
                    manualRequest = ManualRequest()
                }
                .buttonStyle(.bordered)
                Button("Configurer mon compte PSN") {
                    showPSNSheet = true
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 52)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
    }

    private func openPairing(host: String, platform: DSConsolePlatform, accountID: String = "", changingAccount: Bool = false) {
        pairingRequest = PairingRequest(host: host, platform: platform, accountID: accountID, changesAccount: changingAccount)
    }

    private func startRename(_ card: ConsoleCardModel) {
        renameDraft = card.customName ?? card.name
        renamingCardID = card.id
        DispatchQueue.main.async { renameFieldFocused = true }
    }

    private func commitRename(_ card: ConsoleCardModel) {
        guard renamingCardID == card.id else { return }
        renamingCardID = nil
        let typed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typing the console's own name back (or nothing) removes the custom name.
        appState.renameConsole(card, to: typed == card.name ? "" : typed)
    }

    /// Consoles that are not on the signed-in PSN account, or that were paired with another account's ID.
    private func canChangeAccountID(_ card: ConsoleCardModel) -> Bool {
        guard let mac = card.pairedConsole?.serverMAC else { return false }
        return !card.isCloudLinked || appState.settings.pairingAccountID(mac: mac) != nil
    }

    private func changeAccountID(_ card: ConsoleCardModel) {
        let stored = card.pairedConsole.flatMap { appState.settings.pairingAccountID(mac: $0.serverMAC) } ?? ""
        openPairing(host: appState.pairingAddress(for: card), platform: card.platform, accountID: stored, changingAccount: true)
    }

    private func consoleCardView(_ card: ConsoleCardModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(card.isPS5 ? Color.blue.opacity(0.15) : Color.indigo.opacity(0.15))
                        .frame(width: 46, height: 46)
                    ConsoleGlyph(isPS5: card.isPS5, color: card.isPS5 ? .blue : .indigo)
                        .frame(width: 30, height: 34)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if renamingCardID == card.id {
                            TextField(card.name, text: $renameDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.headline)
                                .frame(maxWidth: 200)
                                .focused($renameFieldFocused)
                                .onSubmit { commitRename(card) }
                                .onExitCommand { renamingCardID = nil }
                                .onValueChange(of: renameFieldFocused) { focused in
                                    if !focused, renamingCardID == card.id { commitRename(card) }
                                }
                        } else {
                            Text(card.title)
                                .font(.headline)
                                .lineLimit(1)
                                .help(card.customName != nil ? L("Nom de la console : %@", card.name) : L("Double-cliquez pour renommer"))
                                .onTapGesture(count: 2) { startRename(card) }
                        }
                        Text(card.isPS5 ? "PS5" : "PS4")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.15), in: Capsule())
                        if card.isCloudLinked {
                            Text("PSN")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.18), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                        if card.isAvailableOnLAN {
                            Text("LAN")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(.green)
                        }
                    }
                    Text(card.hasReachableHost ? card.hostAddress : (card.pairedConsole?.formattedMAC ?? card.hostID ?? L("Compte PSN")))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(stateColor(card.isOnRemotely && card.state == .unknown ? .ready : card.state))
                            .frame(width: 7, height: 7)
                        Text(card.statusLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if renamingCardID != card.id && hoveredCardID == card.id {
                    Button {
                        startRename(card)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Renommer")
                    .transition(.opacity)
                }

                if card.isPaired {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .help("Console associée")
                }
            }

            Divider()

            HStack(spacing: 8) {
                if appState.canPlay(card) {
                    Button {
                        appState.play(card)
                        openWindow(id: "stream")
                    } label: {
                        if appState.wakingConsoleID == card.id {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Réveil…")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Label(
                                appState.isLastPlayedConsole(card) ? L("Reprendre") : L("Jouer"),
                                systemImage: "play.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(appState.isConnecting || appState.wakingConsoleID == card.id)
                    .help(appState.usesInternetRoute(card)
                          ? L("Jouer à distance via Internet (compte PSN)")
                          : (card.state == .standby ? L("Réveille la console puis lance la partie") : L("Lancer la partie")))

                    if appState.usesInternetRoute(card) ? card.state != .ready : card.state == .unknown {
                        Button {
                            appState.wakeConsole(card)
                        } label: {
                            Image(systemName: "power")
                        }
                        .buttonStyle(.bordered)
                        .disabled(appState.wakingConsoleID == card.id || appState.isConnecting)
                        .help(appState.usesInternetRoute(card)
                              ? L("Réveiller la console via Internet (compte PSN)")
                              : L("Réveiller la console sur le réseau local"))
                    }
                } else if card.isPaired && !card.hasReachableHost {
                    Button {
                        manualRequest = ManualRequest(name: card.name, mac: card.pairedConsole?.serverMAC ?? card.macAddress)
                    } label: {
                        Label("Ajouter IP distante", systemImage: "network")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        openPairing(host: appState.pairingAddress(for: card), platform: card.platform)
                    } label: {
                        Label("Associer avec PIN", systemImage: "key.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                // On the local network, the saved address is the remote one set up with the box: deleting it
                // would break remote play. It stays available in the context menu.
                if let manualID = card.manualEntryID, !card.isAvailableOnLAN {
                    Button(role: .destructive) {
                        appState.removeManualEndpoint(id: manualID)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .help("Supprimer l'adresse IP")
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.15)) {
                if inside { hoveredCardID = card.id } else if hoveredCardID == card.id { hoveredCardID = nil }
            }
        }
        .contextMenu { consoleMenu(card) }
    }

    /// Right-click menu of a console, on the home page and in Réglages › Consoles.
    @ViewBuilder
    private func consoleMenu(_ card: ConsoleCardModel) -> some View {
        Button("Renommer…") { renameFromAnyPage(card) }
        if card.customName != nil {
            Button(L("Reprendre le nom « %@ »", card.name)) { appState.renameConsole(card, to: "") }
        }
        if canChangeAccountID(card) {
            Button("Modifier l'ID PlayStation…") { changeAccountID(card) }
        }
        Divider()
        if appState.canPlay(card) {
            Button("Jouer") {
                appState.play(card)
                openWindow(id: "stream")
            }
            Button(appState.usesInternetRoute(card)
                   ? L("Réveiller la console via Internet")
                   : L("Réveiller la console")) {
                appState.wakeConsole(card)
            }
            Button("Tester la connexion…") {
                testedCard = card
                appState.runConnectionTest(card: card, includeInternet: false)
            }
            .disabled(appState.isStreaming || appState.isConnecting || appState.isTestingConnection)
        }
        if card.isCloudLinked && !card.isAvailableOnLAN {
            Button("Ajouter une IP distante…") {
                manualRequest = ManualRequest(name: card.name, mac: card.pairedConsole?.serverMAC ?? card.macAddress)
            }
        }
        if !card.isPS5 && card.isPaired && card.isAvailableOnLAN {
            Button("Ouvrir l'accès à distance (box)…") {
                appState.setUpPS4RemoteAccess(card)
            }
        }
        if let mac = card.pairedConsole?.serverMAC {
            Divider()
            Button("Oublier cette console", role: .destructive) {
                appState.removePairedConsole(mac: mac)
            }
        }
        if let manualID = card.manualEntryID {
            Button("Supprimer l'adresse IP", role: .destructive) {
                appState.removeManualEndpoint(id: manualID)
            }
        }
    }

    @ViewBuilder
    private var remoteAccessBanner: some View {
        if let message = appState.remoteSetupMessage {
            HStack(spacing: 10) {
                if appState.isSettingUpRemoteAccess {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "globe").foregroundStyle(.blue)
                }
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
                Spacer()
                if !appState.isSettingUpRemoteAccess {
                    if let card = appState.ps4NeedingRemoteSetup {
                        Button("Réessayer") { appState.setUpPS4RemoteAccess(card) }
                            .controlSize(.small)
                    }
                    Button {
                        appState.remoteSetupMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        } else if let card = appState.ps4NeedingRemoteSetup {
            HStack(spacing: 10) {
                Image(systemName: "globe").foregroundStyle(.blue)
                Text(appState.freeboxAudit != nil
                     ? L("Freebox détectée : l'accès à distance de %@ n'est pas complet. DualStream peut tout configurer (ports, adresse fixe). La première fois, validez sur l'écran de la Freebox Server.", card.title)
                     : L("Hors de chez vous, DualStream passe par PSN pour joindre %@ si c'est la PS4 principale de votre compte. Sinon, ou si votre réseau bloque PSN, il faut ouvrir l'accès sur la box.", card.title))
                    .font(.callout)
                Spacer()
                Button("Tout configurer automatiquement") { appState.setUpPS4RemoteAccess(card) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func stateColor(_ state: DSConsolePowerState) -> Color {
        switch state {
        case .ready: return .green
        case .standby: return .orange
        case .unknown: return .gray
        }
    }

    // MARK: - 2. Video & Codec Settings

    // MARK: - 2. Général (recommendation, behaviour, saved configurations, resets)

    private var generalSettingsView: some View {
        let prefs = appState.settings.preferences
        let caps = MacVideoCapabilities.current
        let display = DisplayInfo.primary
        let rec = prefs.recommendation
        return Form {
            Section {
                LabeledContent("Mac détecté", value: caps.summary)
                LabeledContent("Écran", value: L("%@ • %ld Hz (bureau rendu en %@)", pixelSize(display.panelWidth, display.panelHeight),
                                                  display.maxFPS, pixelSize(display.backingWidth, display.backingHeight)))
                LabeledContent("Recommandé", value: L("Sortie %@ • profil %@ • performances automatiques", Self.outputName(rec.output, display: display), rec.profile.label))
                if isAdvanced {
                    caption(rec.reason + " " + L("C'est un point de départ. Si le Mac n'arrive pas à suivre en jeu, DualStream baisse la résolution automatique et s'en souvient."))
                }
                HStack {
                    if appState.settings.isRecommendedConfiguration {
                        Label("Configuration recommandée active", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Appliquer la configuration recommandée") {
                            appState.settings.applyRecommendedConfiguration()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    Button("Revenir à la configuration précédente") {
                        appState.settings.restorePreviousConfiguration()
                    }
                    .disabled(!appState.settings.canRestorePreviousConfiguration)
                }
                caption(isAdvanced
                        ? L("Appliquer la recommandation règle la qualité vidéo, la résolution de sortie et les performances sur « Automatique ». Vous pouvez ensuite tout personnaliser.")
                        : L("Commencez par appliquer la recommandation, puis choisissez une carte dans « Image et fluidité » si besoin."))
            } header: {
                Text("Recommandation pour ce Mac")
            }

            Section("Pendant le jeu") {
                Toggle("Ouvrir le jeu en plein écran", isOn: $appState.settings.preferences.startInFullscreen)
                Toggle("Afficher les statistiques (FPS, débit, pertes) pendant le jeu", isOn: $appState.settings.preferences.showHUDStats)
                if appState.batteryMonitor.status.percent != nil {
                    Toggle("Alléger l'image quand la batterie est faible", isOn: $appState.settings.preferences.batterySaver)
                    caption(L("Mac débranché et batterie à 20 % ou moins : le Mac arrête d'agrandir et de retoucher l'image, et de créer des images en plus. Tout redevient normal une fois le Mac branché. Vos réglages ne changent pas."))
                }
                Toggle("Alléger l'image quand le Mac chauffe", isOn: $appState.settings.preferences.heatSaver)
                caption(L("Quand le Mac chauffe trop, il ralentit et le jeu saccade. DualStream retire d'abord les images ajoutées, qui chauffent le plus, puis les autres effets si ça ne suffit pas. Tout revient quand le Mac a refroidi depuis au moins une minute. Vos réglages ne changent pas."))
                if appState.batteryMonitor.status.percent != nil {
                    caption(L("Recharger la batterie fait aussi chauffer le Mac. Si vous pouvez, rechargez-le avant de jouer, puis débranchez-le."))
                }
                if isAdvanced {
                    Toggle("Garder la barre de statistiques toujours visible", isOn: $appState.settings.preferences.keepHUDVisible)
                        .disabled(!prefs.showHUDStats)
                    Toggle("Ouvrir l'accueil PlayStation au lancement", isOn: $appState.settings.preferences.openHomeOnConnect)
                    Toggle("Empêcher la mise en veille du Mac pendant le jeu", isOn: $appState.settings.preferences.preventMacSleepDuringStream)
                }
            }

            Section {
                StreamBarEditor(bar: $appState.settings.preferences.streamBar)
            } header: {
                Text("Barre de jeu")
            } footer: {
                Text("Faites glisser un bouton pour le déplacer. Cliquez dessus pour le retirer ou le remettre ; seul Quitter reste toujours là. Vous pouvez aussi faire glisser la barre vers un autre bord. Pendant le jeu, elle s'ouvre quand vous amenez la souris sur ce bord.")
            }

            Section {
                Toggle("Afficher DualStream dans la barre des menus", isOn: $appState.settings.preferences.showMenuBarIcon)
                Toggle("Ouvrir DualStream à la connexion", isOn: loginItemBinding)
                    .disabled(!LoginItem.isInstalledInApplications && !loginItemOn)
                if let loginItemError {
                    caption(loginItemError)
                }
            } header: {
                Text("Barre des menus")
            } footer: {
                Text(prefs.showMenuBarIcon
                     ? L("Quand vous fermez la fenêtre, DualStream quitte le Dock et reste dans la barre des menus. Le bouton PS de la manette peut alors lancer le jeu. À la connexion, DualStream s'ouvre sans fenêtre.")
                     : L("Sans l'icône, DualStream reste dans le Dock quand la fenêtre est fermée."))
                + Text(LoginItem.isInstalledInApplications ? "" : " " + L("L'ouverture à la connexion demande que DualStream soit dans le dossier Applications."))
            }

            if appState.isDiscordPresenceAvailable {
                Section {
                    Toggle("Afficher mon activité sur Discord", isOn: $appState.settings.preferences.discordPresenceEnabled)
                } header: {
                    Text("Discord")
                } footer: {
                    Text("Vos amis Discord voient « Joue à DualStream », avec le jeu en cours et son image quand la console l'indique (réseau local). L'app Discord doit être ouverte sur ce Mac ; sans elle, rien n'est envoyé.")
                }
            }

            Section {
                HStack {
                    Button(commandInstalled ? "Retirer la commande" : "Installer la commande") {
                        commandMessage = commandInstalled ? TerminalInstaller.remove() : TerminalInstaller.install()
                        commandInstalled = TerminalInstaller.isInstalled
                    }
                    if commandInstalled { Text(verbatim: "dualstream play ps5").font(.body.monospaced()).textSelection(.enabled).foregroundStyle(.secondary) }
                }
                if let commandMessage { caption(commandMessage) }
            } header: {
                Text("Terminal")
            } footer: {
                Text("Pour vos scripts : « dualstream play ps5 » lance le jeu, « dualstream standby » met la console en mode repos. macOS demande votre mot de passe pour installer la commande.")
            }

            Section {
                HStack {
                    Button("Sauvegarder dans un fichier…") { backupMessage = SettingsBackupPanels.save(appState.settings) }
                    Button("Reprendre une sauvegarde…") { backupMessage = SettingsBackupPanels.open(appState.settings) }
                }
                if let backupMessage { caption(backupMessage) }
            } header: {
                Text("Sauvegarde et transfert")
            } footer: {
                Text("Pour retrouver vos réglages sur un autre Mac. Le fichier ne contient ni vos consoles ni votre compte PSN : il faudra associer la console sur l'autre Mac.")
            }

            if isAdvanced {

            Section {
                HStack {
                    TextField("Nom de la configuration", text: $newConfigurationName)
                        .textFieldStyle(.roundedBorder)
                    Button("Enregistrer la configuration actuelle") {
                        appState.settings.saveConfiguration(named: newConfigurationName)
                        newConfigurationName = ""
                    }
                }
                if prefs.savedConfigurations.isEmpty {
                    caption(L("Aucune configuration enregistrée. Une configuration garde tous vos réglages (vidéo, performances, audio, réseau, manette), sans vos consoles ni votre compte PSN."))
                } else {
                    ForEach(prefs.savedConfigurations) { config in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(config.name)
                                Text(config.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Appliquer") { appState.settings.applySavedConfiguration(config) }
                            Button(role: .destructive) {
                                appState.settings.deleteSavedConfiguration(config)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .help(L("Supprimer"))
                        }
                    }
                }
            } header: {
                Text("Mes configurations")
            }

            Section {
                HStack {
                    caption(L("Remet tous les réglages par défaut. Vous gardez vos consoles, votre compte PSN et la langue. Pour revenir en arrière, cliquez sur « Revenir à la configuration précédente »."))
                    Spacer()
                    Button("Restaurer tous les réglages…", role: .destructive) {
                        confirmRestoreAll = true
                    }
                }
            }
            .confirmationDialog("Restaurer tous les réglages par défaut ?", isPresented: $confirmRestoreAll) {
                Button("Restaurer", role: .destructive) {
                    appState.settings.restoreDefaults(Set(SettingsCategory.allCases))
                }
            } message: {
                Text("Vous gardez vos consoles, votre compte PSN et la langue.")
            }
            }

            resetSection(.general)
        }
        .formStyle(.grouped)
        .navigationTitle(L("Général"))
    }

    // MARK: - 2b. Image et fluidité (simple mode)

    private var pictureSettingsView: some View {
        let settings = appState.settings
        let current = settings.pictureChoice
        // Read here, not inside ForEach: the closure must change with it, or SwiftUI keeps the old covers.
        let currentGame = settings.pictureGame
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("À quoi jouez-vous ?").font(.title3.weight(.semibold))
                EqualCardsLayout(minimumWidth: 270, spacing: 14) {
                    ForEach(PictureChoice.cards) { choice in
                        PictureCard(title: choice.label, summary: choice.summary, icon: choice.iconName,
                                    badge: choice == .automatic ? L("Recommandé") : nil, isSelected: current == choice) {
                            settings.choosePicture(choice)
                        }
                    }
                    if settings.hasCustomPicture {
                        PictureCard(title: L("Personnalisé"), summary: L("Vos réglages faits à la main. Ils sont gardés si vous essayez une autre carte."),
                                    icon: "slider.horizontal.3", badge: nil, isSelected: current == nil) {
                            settings.restoreCustomPicture()
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Résultat").font(.headline)
                        Spacer()
                        Text(pictureResultText).foregroundStyle(.secondary)
                    }
                    if appState.isStreaming {
                        caption(L("Vous êtes en train de jouer : certains changements attendront la prochaine connexion."))
                    }
                }
                .modifier(PicturePanel())

                VStack(alignment: .leading, spacing: 12) {
                    Text("Accessibilité").font(.headline)
                    HStack {
                        Text("Correction des couleurs")
                        Spacer()
                        Picker("Correction des couleurs", selection: $appState.settings.preferences.colorVisionFilter) {
                            ForEach(ColorVisionFilter.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Toggle(isOn: $appState.settings.preferences.highContrastDisplay) {
                        Text("Contraste élevé").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                }
                .modifier(PicturePanel())

                VStack(spacing: 4) {
                    Text("Ou choisissez votre jeu").font(.title3.weight(.semibold))
                    caption(L("DualStream se règle tout seul pour ce jeu."))
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
                EqualCardsLayout(minimumWidth: 170, maximumWidth: 230, spacing: 14) {
                    ForEach(PictureGame.all) { game in
                        GameCoverCard(game: game, isSelected: currentGame == game) {
                            settings.choosePicture(game.choice, game: game)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $appState.settings.preferences.autoPictureByGame) {
                        Text("Choisir automatiquement selon le jeu lancé").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    caption(L("Quand la console lance un de ces jeux, DualStream prend ses réglages, puis remet les vôtres à la fin. Des réglages « Personnalisé » ne sont jamais remplacés. Le jeu n'est reconnu que sur le même réseau que la console."))
                }
                .modifier(PicturePanel())

                caption(L("Pour plus de détails, passez en mode Avancé, en haut à droite."))
            }
            .padding(24)
        }
    }

    /// What the console sends and what the screen shows, in one short line.
    private var pictureResultText: String {
        let prefs = appState.settings.preferences
        let profile = appState.settings.effectiveVideoProfile(isPS5: true, wiredNetwork: appState.isWiredNetwork)
        let received = Int(profile.maxFPS)
        let shown = generationActive
            ? received * prefs.frameEnhancement.frameMultiplier(streamFPS: received, screenMaxFPS: screenMaxFPS)
            : min(received, prefs.targetDisplayFPS > 0 ? prefs.targetDisplayFPS : screenMaxFPS)
        return shown > received
            ? L("%@p • %ld FPS reçus, %ld affichés", String(profile.height), received, shown)
            : L("%@p • %ld FPS", String(profile.height), shown)
    }

    // MARK: - 2c. Image et fluidité (advanced mode)

    /// Folded groups of the advanced page: every technical setting, sorted by what it changes.
    private enum PictureDetail: String, CaseIterable, Identifiable {
        case smoothness, picture, stream, games, accessibility
        var id: String { rawValue }

        var title: String {
            switch self {
            case .smoothness: return L("Fluidité et réactivité")
            case .picture: return L("Qualité de l'image")
            case .stream: return L("Flux et Mac")
            case .games: return L("Profils de jeu")
            case .accessibility: return L("Accessibilité")
            }
        }

        var summary: String {
            switch self {
            case .smoothness: return L("Latence, FPS, génération d'images, anti-saccades")
            case .picture: return L("Résolution de sortie, agrandissement, netteté, débruitage")
            case .stream: return L("Codec, résolution demandée, HDR, adaptation automatique")
            case .games: return L("GTA VI, Call of Duty, Les Sims")
            case .accessibility: return L("Couleurs et contraste")
            }
        }

        var iconName: String {
            switch self {
            case .smoothness: return "speedometer"
            case .picture: return "photo"
            case .stream: return "antenna.radiowaves.left.and.right"
            case .games: return "gamecontroller"
            case .accessibility: return "accessibility"
            }
        }
    }

    private var advancedPictureView: some View {
        Form {
            pictureQuestionsSection
            Section {
                EmptyView()
            } header: {
                Text("Réglages détaillés")
            }
            ForEach(PictureDetail.allCases) { detail in
                pictureDetailRow(detail)
                if openPictureDetails.contains(detail.rawValue) { pictureDetailContent(detail) }
            }
            Section {
                HStack {
                    Text("Remet les réglages de cette page par défaut. Pour revenir en arrière : Général › Revenir à la configuration précédente.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Réinitialiser « %@ »", L("Image et fluidité"))) {
                        appState.settings.restoreDefaults([.video, .performance])
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(L("Image et fluidité"))
    }

    private var pictureQuestionsSection: some View {
        let prefs = appState.settings.preferences
        let maxFPS = screenMaxFPS
        let smoothness = SmoothnessAnswer.current(in: prefs, screenMaxFPS: maxFPS)
        let gameAt30 = !prefs.lowLatencyMode && prefs.streamFrameRate == .fps30 && prefs.frameGeneration != .off
        // On a 60 Hz screen, the maximum is already the 60 FPS answer.
        let rates = SmoothnessAnswer.allCases.filter { $0 != .screenMaximum || maxFPS > 60 }
        return Section {
            question(L("Fluidité"), L("Nombre d'images affichées par seconde"), current: smoothness, choices: rates, label: {
                switch $0 {
                case .thirty: return "30 FPS"
                case .sixty: return "60 FPS"
                case .screenMaximum: return L("Maximum (%ld)", maxFPS)
                }
            }, choose: { answer in
                appState.settings.answerPictureQuestion { answer.apply(to: &$0, gameAt30: gameAt30) }
            })
            if smoothness != .thirty {
                Toggle(isOn: Binding(get: { gameAt30 }, set: { on in
                    appState.settings.answerPictureQuestion { (smoothness ?? .sixty).apply(to: &$0, gameAt30: on) }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Mon jeu tourne à 30 FPS")
                        caption(L("DualStream ajoute des images entre celles du jeu. Si votre jeu a un mode 60 FPS, utilisez-le et laissez cette option éteinte : l'image sera plus propre."))
                    }
                }
                .toggleStyle(.switch)
            }
            question(L("Qualité de l'image"), L("Netteté et nettoyage de l'image reçue"), current: QualityAnswer.current(in: prefs),
                     choices: QualityAnswer.allCases, label: {
                switch $0 {
                case .automatic: return L("Automatique")
                case .light: return L("Légère")
                case .balanced: return L("Équilibrée")
                case .maximum: return L("Maximale")
                }
            }, choose: { answer in
                appState.settings.answerPictureQuestion { $0.videoQualityProfile = answer.profile }
            })
            question(L("Réactivité"), L("Délai entre la manette et l'écran"), current: ResponseAnswer.current(in: prefs),
                     choices: ResponseAnswer.choices(for: prefs), label: {
                switch $0 {
                case .fast: return L("Rapide")
                case .normal: return L("Normale")
                case .steady: return L("Très stable")
                }
            }, choose: { answer in
                appState.settings.answerPictureQuestion { answer.apply(to: &$0) }
            })
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Résultat", value: pictureResultText)
                if appState.isStreaming {
                    caption(L("Vous êtes en train de jouer : certains changements attendront la prochaine connexion."))
                }
            }
        }
    }

    /// One question: its name, what it changes, and its answers side by side. No answer is lit when the detailed
    /// settings were changed by hand.
    private func question<Answer: Identifiable & Hashable>(_ title: String, _ help: String, current: Answer?, choices: [Answer],
                                                           label: @escaping (Answer) -> String, choose: @escaping (Answer) -> Void) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                caption(current == nil ? L("Personnalisé dans les réglages détaillés") : help)
            }
            Spacer(minLength: 0)
            Picker(title, selection: Binding(get: { current }, set: { if let answer = $0 { choose(answer) } })) {
                ForEach(choices) { Text(label($0)).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.vertical, 4)
    }

    private func pictureDetailRow(_ detail: PictureDetail) -> some View {
        let isOpen = openPictureDetails.contains(detail.rawValue)
        return Section {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isOpen { openPictureDetails.remove(detail.rawValue) } else { openPictureDetails.insert(detail.rawValue) }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: detail.iconName).frame(width: 20).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(detail.title)
                        caption(detail.summary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? L("Ouvert") : L("Replié"))
        }
    }

    @ViewBuilder
    private func pictureDetailContent(_ detail: PictureDetail) -> some View {
        switch detail {
        case .smoothness:
            prioritySection
            smoothnessSection
        case .picture:
            videoQualitySection
            pictureChainSection
            imageProcessingSection
        case .stream:
            streamRequestSection
            adaptationSections
        case .games:
            gameProfilesSection
        case .accessibility:
            accessibilitySection
        }
    }

    private var accessibilitySection: some View {
        Section {
            Picker("Correction des couleurs", selection: $appState.settings.preferences.colorVisionFilter) {
                ForEach(ColorVisionFilter.allCases) { filter in
                    Text(filter.label).tag(filter)
                }
            }
            Toggle("Contraste élevé", isOn: $appState.settings.preferences.highContrastDisplay)
            caption(L("Ces réglages changent seulement l'affichage sur votre Mac. La console envoie toujours la même image, et vous la retrouvez dès que vous coupez l'option. Ils sont aussi en jeu, dans le menu Streaming. Ils n'ont pas d'effet en HDR10, que macOS affiche directement."))
        }
    }

    // MARK: - 2d. Detailed settings of the advanced page

    private var prioritySection: some View {
        let current = appState.settings.performancePriority
        return Section {
            Picker("Priorité", selection: Binding(
                get: { current },
                set: { if let p = $0 { appState.settings.setPerformancePriority(p) } }
            )) {
                ForEach(PerformancePriority.allCases) { p in
                    Text(p == .automatic ? L("%@ (recommandé)", p.label) : p.label).tag(Optional(p))
                }
                if current == nil {
                    Text(appState.settings.activeGameProfile.map { L("Profil de jeu : %@", $0.label) } ?? L("Personnalisé")).tag(PerformancePriority?.none)
                }
            }
            .pickerStyle(.radioGroup)
            caption(current?.summary ?? L("Réglages modifiés à la main en mode Avancé."))
            LabeledContent("Résultat", value: fpsResultText)
            Toggle("Tableau de bord des performances pendant le jeu", isOn: $appState.settings.preferences.showVideoDiagnostics)
            caption(L("Affiche en haut à droite, dans la couleur de l'interface, les FPS du jeu et de l'écran, le GPU, le processeur, la mémoire, le décodage, la latence, le débit et les pertes. « 1 % » et « 0,1 % » sont les FPS pendant les moments les plus lents."))
        } footer: {
            Text("Aucune de ces options ne baisse la résolution ou le débit du flux envoyé par la console.")
        }
    }

    @ViewBuilder
    private var adaptationSections: some View {
        let prefs = appState.settings.preferences
        Section {
            Toggle("Baisser la résolution de sortie automatique si le GPU n'arrive plus à suivre", isOn: $appState.settings.preferences.allowOutputStepDown)
            caption(L("Seulement avec la résolution de sortie « Automatique ». Si le GPU dépasse 80 % du temps d'un rafraîchissement et qu'au moins une image sur dix est abandonnée pendant 3 s, la sortie baisse d'un cran. L'app réessaie plus tard. Le flux de la console n'est jamais touché."))
            if prefs.measuredOutputCeiling > 0 {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        caption(L("Mesuré : le GPU n'a pas tenu au-delà de %@p en automatique.", String(prefs.measuredOutputCeiling)))
                        if let retry = prefs.outputCeilingRetryDate {
                            caption(L("Nouvel essai à la première partie après le %@.", retry.formatted(date: .abbreviated, time: .shortened)))
                        }
                    }
                    Spacer()
                    Button("Oublier cette mesure") {
                        appState.settings.preferences.forgetOutputCeiling()
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("Adaptation automatique")
        }
        Section {
            let caps = MacVideoCapabilities.current
            LabeledContent("Décodage", value: L("Matériel (VideoToolbox), zéro copie vers Metal"))
            caption(L("Le Mac décode la vidéo avec sa puce. Un décodage logiciel serait plus lent et consommerait plus sur Apple Silicon, sans améliorer l'image."))
            LabeledContent("GPU", value: caps.summary)
            LabeledContent("MetalFX spatial", value: caps.metalFXSpatial ? L("disponible") : L("indisponible (FSR 1 utilisé)"))
            LabeledContent("Image affichée", value: L("10 bits par couleur (bgr10a2), espace sRGB, 3 images en file au plus"))
            LabeledContent("Passes GPU par image", value: "\(MetalImagePipeline.passCount(prefs.frameEnhancement, upscaling: true))")
        } header: {
            Text("Traitement")
        }
    }

    private var gameProfilesSection: some View {
        let active = appState.settings.activeGameProfile
        return Section {
            ForEach(GameProfile.allCases) { profile in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(profile.label, systemImage: "sparkles")
                            .font(.headline)
                        Spacer()
                        if active == profile {
                            Label("Actif", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Button("Désactiver") { appState.settings.disableGameProfile() }
                        } else {
                            Button("Activer") { appState.settings.applyGameProfile(profile) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    caption(profile.summary)
                }
                .padding(.vertical, 2)
            }
        } footer: {
            Text("Le nombre d'images reçues change à la connexion suivante ; la génération d'images s'applique tout de suite. « Revenir à la configuration précédente » (Général) annule le changement.")
        }
    }

    /// True when frame generation will actually add frames with the current stream and screen.
    private var generationActive: Bool {
        let prefs = appState.settings.preferences
        let streamFPS = (prefs.lowLatencyMode ? DSFrameRatePreset.fps60 : prefs.streamFrameRate).rawValue
        return prefs.frameGeneration != .off
            && prefs.frameEnhancement.frameMultiplier(streamFPS: streamFPS, screenMaxFPS: screenMaxFPS) > 1
    }

    private var fpsResultText: String {
        let prefs = appState.settings.preferences
        let streamFPS = (prefs.lowLatencyMode ? DSFrameRatePreset.fps60 : prefs.streamFrameRate).rawValue
        let maxHz = screenMaxFPS
        let multiplier = prefs.frameEnhancement.frameMultiplier(streamFPS: streamFPS, screenMaxFPS: maxHz)
        return prefs.frameGeneration != .off && multiplier > 1
            ? L("%ld FPS reçus → %ld FPS affichés (×%ld)", streamFPS, streamFPS * multiplier, multiplier)
            : L("%ld FPS reçus → %ld FPS affichés", streamFPS, min(streamFPS, prefs.targetDisplayFPS > 0 ? prefs.targetDisplayFPS : maxHz))
    }

    // MARK: - 3. Audio

    private var audioSettingsView: some View {
        let prefs = appState.settings.preferences
        let a = appState.audioDiagnostics
        return Form {
            Section("Son") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Volume de sortie")
                        Spacer()
                        Text("\(Int(prefs.audioVolume * 100))%")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.settings.preferences.audioVolume, in: 0...1.5, step: 0.05)
                    caption(L("Au-delà de 100 %, le son est amplifié par le Mac."))
                }
                if let out = audioOutput {
                    LabeledContent("Sortie macOS", value: out.isBluetooth
                                   ? L("%@ (Bluetooth, ~%.0f ms)", out.name, out.reportedLatencyMs)
                                   : out.name)
                }
                Picker("Si le casque se déconnecte en jeu", selection: $appState.settings.preferences.headphoneLoss) {
                    ForEach(HeadphoneLoss.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                caption(L("Fonctionne aussi quand vous retirez vos AirPods, si macOS fait alors passer le son ailleurs. Le son revient dès que vous remettez le casque. Options ne met pas tous les jeux en pause, et peut relancer un jeu déjà en pause."))
                Toggle("Spatialisation pour casque (crossfeed)", isOn: $appState.settings.preferences.headphoneCrossfeed)
                caption(L("Chaque oreille entend aussi un peu de l'autre côté, comme avec des enceintes. Le son ne semble plus « dans la tête », et aucun retard n'est ajouté. Le Remote Play n'envoie que de la stéréo. Pour l'audio spatial avec suivi de la tête sur AirPods, activez « Spatialiser la stéréo » dans le Centre de contrôle de macOS. DualStream ne peut pas le faire à votre place."))
            }

            Section {
                Toggle("Activer le microphone au démarrage de la session", isOn: $appState.settings.preferences.enableMicrophone)
                Picker("Microphone", selection: $appState.settings.preferences.microphoneDeviceUID) {
                    Text("Entrée par défaut de macOS").tag("")
                    ForEach(microphones) { mic in
                        Text(mic.isBluetooth ? L("%@ (Bluetooth)", mic.name) : mic.name).tag(mic.uid)
                    }
                    let saved = prefs.microphoneDeviceUID
                    if !saved.isEmpty, !microphones.contains(where: { $0.uid == saved }) {
                        Text("Microphone déconnecté").tag(saved)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Volume d'entrée")
                        Spacer()
                        Text("\(Int((prefs.microphoneGain * 100).rounded()))%")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.settings.preferences.microphoneGain, in: 0...3, step: 0.05)
                }
                Toggle("Réduire le bruit et l'écho", isOn: $appState.settings.preferences.cleansVoice)
                caption(L("Atténue le bruit du ventilateur et du clavier, et le son du jeu que le micro reprend quand vous jouez sur haut-parleurs. Fonctionne dans le chat vocal et dans vos vidéos. Votre voix arrive environ 0,06 seconde plus tard, et l'écho met quelques secondes à disparaître."))
                if appState.isMicEnabled {
                    LabeledContent("Niveau") {
                        ProgressView(value: Double(min(1, appState.micInputLevel)))
                            .frame(width: 160)
                    }
                    LabeledContent("État", value: appState.isMicMuted ? L("coupé : rien n'est envoyé à la console") : L("envoyé à la console"))
                }
                if appState.micUsesFallbackDevice {
                    caption(L("Le micro choisi est introuvable. DualStream utilise celui de macOS par défaut."))
                }
                caption(L("Votre voix est envoyée à la console pour le chat vocal du jeu et des groupes. Le bouton micro de la barre de jeu l'active ou la coupe. Avec des AirPods, macOS passe en mode téléphone tant que leur micro est utilisé, et le son du jeu est moins bon."))
            } header: {
                Text("Microphone")
            }

            if isAdvanced {
            Section {
                LabeledContent("Synchronisation audio/vidéo", value: L("Automatique"))
                caption(L("DualStream aligne en continu le son sur le retard mesuré de l'image, en changeant très légèrement sa vitesse (±0,6 % au plus). Aucun retard fixe n'est ajouté."))
                if appState.isStreaming {
                    if let drift = a.avDriftMs {
                        LabeledContent("État", value: L("son %+.0f ms par rapport à l'image (estimé) • vitesse %+.2f %%", drift, (a.playbackRate - 1) * 100))
                    } else {
                        LabeledContent("État", value: L("inactive (latence image non mesurée, par exemple en HDR10)"))
                    }
                    LabeledContent("Sortie macOS", value: String(format: "%.0f ms", a.deviceLatencyMs))
                }
            } header: {
                Text("Synchronisation")
            }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Tampon audio minimal")
                            Spacer()
                            Text(L("%ld éch. (%ld ms)", prefs.audioBufferFrames, prefs.audioBufferFrames / 48))
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(appState.settings.preferences.audioBufferFrames) },
                                set: { appState.settings.preferences.audioBufferFrames = Int($0) }
                            ),
                            in: 240...2400,
                            step: 240
                        )
                        caption(L("DualStream mesure les retards du réseau et agrandit ce tampon tout seul quand il le faut (Wi-Fi, AirDrop), puis le réduit dès que la connexion redevient stable. Un tampon plus petit réduit le retard, mais augmente le risque de coupures."))
                    }
                } header: {
                    Text("Tampon et latence")
                }
            }
            resetSection(.audio)
        }
        .formStyle(.grouped)
        .navigationTitle(L("Audio"))
        .onAppear {
            microphones = MicrophoneCaptureEngine.availableInputDevices()
            audioOutput = AudioOutputDeviceInfo.current()
        }
        .onReceive(NotificationCenter.default.publisher(for: .defaultAudioOutputChanged).receive(on: DispatchQueue.main)) { _ in
            audioOutput = AudioOutputDeviceInfo.current()
            microphones = MicrophoneCaptureEngine.availableInputDevices()
        }
    }

    // MARK: - 3b. Réseau

    private var networkSettingsView: some View {
        let ps5 = appState.settings.effectiveVideoProfile(isPS5: true, wiredNetwork: appState.isWiredNetwork)
        return Form {
            Section {
                LabeledContent("Connexion détectée", value: appState.isWiredNetwork ? L("Câble Ethernet") : "Wi-Fi")
                if isAdvanced {
                    LabeledContent("Flux demandé", value: L("PS5 : %ld Mbps • PS4 : %ld Mbps", Int(ps5.bitrateKbps / 1000),
                        Int(appState.settings.effectiveVideoProfile(isPS5: false, wiredNetwork: appState.isWiredNetwork).bitrateKbps / 1000)))
                    caption(L("Le débit automatique dépend de la connexion : plus élevé en Ethernet, avec de la marge en Wi-Fi pour la correction d'erreurs. Les paquets perdus sont reconstruits quand c'est possible (FEC)."))
                }
                Toggle(isOn: $appState.settings.preferences.autoSuppressAWDL) {
                    Text("Couper AirDrop / Handoff en Wi-Fi tant que DualStream est ouvert")
                }
                caption(isAdvanced
                        ? L("Avec AirDrop et Handoff, le Wi-Fi quitte le canal de votre box environ 100 ms, deux fois par seconde. C'est la première cause de saccades. DualStream installe une seule fois un petit service, avec votre mot de passe administrateur. En Wi-Fi, il les coupe quand vous ouvrez DualStream et les réactive quand vous le quittez. Il est retiré si vous désactivez cette option.")
                        : L("Recommandé en Wi-Fi : évite la première cause de saccades."))
                Toggle("Reprendre la partie après une coupure du réseau", isOn: $appState.settings.preferences.autoReconnect)
                caption(L("Si la console ne répond plus pendant 5 secondes, DualStream essaie de reprendre la partie pendant une minute. Une vidéo en cours est arrêtée et enregistrée. Une console mise en veille n'est pas rallumée."))
                if isAdvanced, appState.isStreaming, let rtt = appState.roundTripIfMeasured {
                    LabeledContent("Latence réseau", value: L("%.1f ms • gigue %.1f ms", rtt.smoothedMs, rtt.variationMs))
                }
            } header: {
                Text("Connexion")
            }

            connectionTestSection

            remoteAccessSection

            Section {
                bitratePicker(L("Débit PS5"), isPS5: true, selection: $appState.settings.preferences.ps5BitrateKbps,
                              choices: SettingsStore.StoredPreferences.ps5BitrateChoices)
                bitratePicker(L("Débit PS4"), isPS5: false, selection: $appState.settings.preferences.ps4BitrateKbps,
                              choices: SettingsStore.StoredPreferences.ps4BitrateChoices)
                caption(isAdvanced
                        ? L("Un débit plus élevé donne une image plus propre, tant que le réseau suit. Sinon, des paquets se perdent et l'image saccade (le tableau de bord des performances affiche les pertes). En Wi-Fi, montez par paliers. S'applique à la connexion suivante.") + " " + L("En « Automatique », DualStream retient le débit qui passe sans perte sur chaque réseau et l'ajuste d'une partie à l'autre. Si vous choisissez un débit ici, il est demandé tel quel, même par Internet.")
                        : L("« Automatique » convient presque toujours. Un débit plus élevé donne une image plus propre, si le réseau suit."))
            } header: {
                Text("Débit")
            }

            if isAdvanced {
                Section {
                    Toggle("Redemander une image complète si le décodage échoue", isOn: $appState.settings.preferences.requestIDROnFECFailure)
                    caption(L("Quand une image ne peut pas être reconstruite, la console en renvoie une complète. L'image se répare en une fraction de seconde au lieu de rester abîmée jusqu'à la prochaine image complète."))
                    Toggle("Adapter le flux à la PS4 détectée", isOn: $appState.settings.preferences.autoDowngradeBitrate)
                    caption(L("PS4 uniquement : force le H.264 et, sur une PS4 standard (pas Pro), demande 720p, sa limite en Remote Play."))
                } header: {
                    Text("Stabilité")
                }
            }
            resetSection(.network)
        }
        .formStyle(.grouped)
        .navigationTitle(L("Réseau"))
    }

    /// PS4 remote access: what the Freebox already has, and one button that sets up the rest.
    @ViewBuilder
    private var remoteAccessSection: some View {
        if let card = appState.localPairedPS4 {
            Section {
                if let audit = appState.freeboxAudit {
                    let known = audit.access == .granted
                    LabeledContent("Box détectée", value: audit.boxName)
                    remoteCheckRow(L("DualStream autorisé sur la Freebox"), ok: known)
                    remoteCheckRow(L("Ports ouverts vers la PS4"), ok: known ? audit.missingPorts.isEmpty : nil,
                                   detail: audit.missingPorts.isEmpty ? nil : L("Fermés : %@", audit.missingPorts.joined(separator: ", ")))
                    remoteCheckRow(L("Adresse fixe pour la PS4"), ok: known ? audit.hasFixedAddress : nil)
                    if case .failed(let reason) = audit.access { caption(reason) }
                }
                HStack {
                    if appState.freeboxAudit?.isComplete != true {
                        Button("Tout configurer automatiquement") { appState.setUpPS4RemoteAccess(card) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Vérifier") { Task { await appState.auditFreebox(card, repair: false) } }
                    if appState.isSettingUpRemoteAccess || appState.isAuditingFreebox { ProgressView().controlSize(.small) }
                }
                .disabled(appState.isSettingUpRemoteAccess || appState.isAuditingFreebox)
                if let message = appState.remoteSetupMessage { caption(message) }
            } header: {
                Text(L("Jouer à distance sur %@", card.title))
            } footer: {
                Text("Sur la PS4, une seule fois, à la main : Paramètres › Paramètres d'économie d'énergie › Définir les fonctions disponibles en mode repos › cochez « Rester connecté à Internet » et « Activer l'allumage de la PS4 depuis le réseau ». Sans cela, aucune application ne peut la réveiller.")
            }
        }
    }

    private func remoteCheckRow(_ title: String, ok: Bool?, detail: String? = nil) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                if let detail { Text(detail).foregroundStyle(.secondary) }
                Image(systemName: ok == nil ? "questionmark.circle" : (ok! ? "checkmark.circle.fill" : "xmark.circle.fill"))
                    .foregroundStyle(ok == nil ? Color.secondary : (ok! ? .green : .orange))
                    .accessibilityLabel(ok == nil ? L("Inconnu") : (ok! ? L("Fait") : L("À faire")))
            }
        } label: { Text(title) }
    }

    private var connectionTestCard: ConsoleCardModel? {
        let cards = appState.consoleCards
        if let id = connectionTestConsoleID, let card = cards.first(where: { $0.id == id }) { return card }
        if let mac = appState.settings.preferences.lastConsoleMAC, let card = cards.first(where: { $0.macAddress == mac }) { return card }
        return cards.first { $0.isAvailableOnLAN } ?? cards.first
    }

    private var connectionTestSection: some View {
        let card = connectionTestCard
        let report = appState.connectionTestReport
        return Section {
            if appState.consoleCards.count > 1 {
                Picker("Console", selection: Binding(get: { card?.id ?? "" }, set: { connectionTestConsoleID = $0 })) {
                    ForEach(appState.consoleCards) { c in
                        Text(c.title).tag(c.id)
                    }
                }
            }
            Toggle("Mesurer aussi le débit Internet (≈ 8 s)", isOn: $connectionTestIncludesInternet)
            caption(L("Utile pour jouer hors de chez vous. La mesure utilise l'outil networkQuality de macOS et charge la connexion pendant quelques secondes. Elle est toujours faite pour une console jointe par Internet."))
            HStack {
                Button(appState.isTestingConnection ? L("Test en cours…") : L("Tester la connexion")) {
                    if let card { appState.runConnectionTest(card: card, includeInternet: connectionTestIncludesInternet) }
                }
                .disabled(card == nil || appState.isTestingConnection || appState.isStreaming || appState.isConnecting)
                if let progress = appState.connectionTestProgress {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                }
            }
            if appState.isStreaming {
                caption(L("Indisponible pendant une partie : le test perturberait le flux."))
            }
            if let report {
                connectionTestResults(report)
            }
            Toggle("Tester avant chaque partie sur le réseau local", isOn: $appState.settings.preferences.testConnectionBeforePlay)
            caption(L("Ajoute environ 2 secondes au lancement. Si la connexion semble trop juste pour vos réglages, DualStream vous en propose d'autres. Rien ne change sans votre accord."))
        } header: {
            Text("Test de connexion")
        }
    }

    @ViewBuilder
    private func connectionTestResults(_ r: ConnectionTestReport) -> some View {
        if let link = r.link {
            switch link.kind {
            case .wifi:
                LabeledContent("Lien Wi-Fi du Mac", value: [
                    link.linkRateMbps.map { L("%.0f Mb/s négociés", $0) },
                    link.rssiDBm.map { L("signal %ld dBm", $0) },
                    link.band
                ].compactMap { $0 }.joined(separator: " • "))
            case .ethernet:
                LabeledContent("Lien Ethernet du Mac", value: link.linkRateMbps.map { L("%.0f Mb/s négociés", $0) } ?? L("vitesse inconnue"))
            case .other:
                LabeledContent("Interface", value: link.interfaceName)
            }
        }
        if let c = r.console {
            if c.isReliable, let median = c.medianMs, let jitter = c.jitterMs {
                LabeledContent(L("Vers %@", r.consoleName), value: L("latence %.1f ms (95 %% sous %.1f ms) • gigue %.1f ms • pertes %.0f %%",
                                                                  median, c.p95Ms ?? median, jitter, c.lossRatio * 100))
            } else {
                LabeledContent(L("Vers %@", r.consoleName), value: L("%ld réponses sur %ld : trop peu pour conclure", c.received, c.sent))
            }
        } else if !r.overInternet {
            LabeledContent(L("Vers %@", r.consoleName), value: L("adresse locale inconnue"))
        }
        if let i = r.internet {
            LabeledContent("Internet (ce Mac)", value: L("↓ %.0f Mb/s • ↑ %.0f Mb/s • latence %@", i.downloadMbps, i.uploadMbps,
                                                         i.baseRTTMs.map { String(format: "%.0f ms", $0) } ?? "—"))
        } else if r.overInternet {
            LabeledContent("Internet (ce Mac)", value: L("mesure impossible"))
        }
        if let rec = r.recommendation {
            VStack(alignment: .leading, spacing: 4) {
                Text(rec.headline).font(.headline)
                Text(rec.summary)
                ForEach(rec.reasons, id: \.self) { reason in
                    Text("• " + reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(L("Appliquer ces réglages")) {
                    appState.settings.applyStreamRecommendation(rec, isPS5: r.isPS5, wiredNetwork: appState.isWiredNetwork && !r.overInternet)
                }
                Spacer()
            }
            caption(L("Pour annuler : Général › Revenir à la configuration précédente. Le débit Internet ne dit rien du lien entre le Mac et la console. Sur le réseau local, DualStream mesure seulement le lien du Mac et la latence vers la console."))
        } else {
            caption(L("Pas assez de mesures pour vous conseiller. Vérifiez que la console est allumée ou en mode repos, sur le même réseau."))
        }
    }

    // MARK: - 3c. Manette

    private var controllerSettingsView: some View {
        Form {
            Section("Manette DualSense ou DualShock, et clavier") {
                HStack {
                    Label("Manettes détectées", systemImage: "gamecontroller")
                    Spacer()
                    Text(appState.controllerManager.connectedGamepads.isEmpty
                         ? L("Aucune (Clavier/Souris actif)")
                         : appState.controllerManager.connectedGamepads.map(\.name).joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }
                Toggle("Activer les fonctions DualSense (vibrations et barre lumineuse)", isOn: $appState.settings.preferences.enableDualSenseFeatures)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Intensité des vibrations")
                        Spacer()
                        Text("\(Int(appState.settings.preferences.rumbleIntensity * 100))%")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.settings.preferences.rumbleIntensity, in: 0...1.0, step: 0.1)
                }
                if isAdvanced {
                    Toggle("Activer le clavier distant PlayStation", isOn: $appState.settings.preferences.enableRemoteKeyboard)
                    caption(L("Quand un jeu demande du texte, vous pouvez le taper avec le clavier du Mac."))
                }
                Button {
                    go(.controls)
                } label: {
                    Label("Personnaliser les touches…", systemImage: "keyboard")
                }
            }

            if isAdvanced {
                // Xbox controllers have no settable light: offer it only when a PlayStation pad may be used.
                let models = appState.controllerManager.connectedGamepads.compactMap(\.model)
                if models.isEmpty || models.contains(where: \.hasColorableLight) {
                    lightBarSection
                }
            }

            resetSection(.controller)
        }
        .formStyle(.grouped)
        .navigationTitle(L("Manette"))
    }

    // MARK: - 3d. Avancé

    private var advancedSettingsView: some View {
        Form {
            Section {
                Toggle("Journal détaillé (mode verbeux)", isOn: $appState.settings.preferences.verboseLogging)
                caption(L("Ajoute des détails techniques au journal (Application › Diagnostic). Utile pour signaler un problème, mais demande un peu plus de travail au Mac."))
                Button {
                    selectedSection = .diagnostics
                } label: {
                    Label("Ouvrir le journal…", systemImage: "list.bullet.rectangle")
                }
            } header: {
                Text("Diagnostic")
            }
            resetSection(.advanced)
        }
        .formStyle(.grouped)
        .navigationTitle(L("Avancé"))
    }

    // MARK: - Video quality (profiles, output resolution, upscaling, artifact reduction)

    /// Binding to an image option: editing it switches the profile to "Personnalisé", starting from the
    /// values the current profile applies.
    private func qualityBinding<T>(_ get: @escaping (ResolvedVideoQuality) -> T, _ set: @escaping (inout SettingsStore.StoredPreferences, T) -> Void) -> Binding<T> {
        Binding(
            get: { get(appState.settings.preferences.resolvedQuality) },
            set: { value in appState.settings.customizeQuality { set(&$0, value) } }
        )
    }

    @ViewBuilder
    private var videoQualitySection: some View {
        let prefs = appState.settings.preferences
        let display = DisplayInfo.primary
        let rec = prefs.recommendation
        let effective = prefs.effectiveOutputResolution
        let presets = VideoQualityAdvisor.selectablePresets(displays: DisplayInfo.connected, upscales: prefs.resolvedQuality.upscaler != .off)
        let profiles: [VideoQualityProfile] = VideoQualityProfile.allCases.filter { $0 != .custom || prefs.videoQualityProfile == .custom || isAdvanced }

        Section {
            Picker("Qualité vidéo", selection: $appState.settings.preferences.videoQualityProfile) {
                ForEach(profiles) { profile in
                    Text(profile == .automatic ? L("Automatique (recommandé : %@)", rec.profile.label) : profile.label).tag(profile)
                }
            }
            caption(prefs.videoQualityProfile.summary)

            Picker("Résolution de sortie", selection: $appState.settings.preferences.outputResolution) {
                Text(L("Automatique (%@)", Self.outputName(prefs.outputResolution == .automatic ? effective : rec.output, display: display)))
                    .tag(OutputResolution.automatic)
                Text(L("Native de l'écran (%@)", pixelSize(display.backingWidth, display.backingHeight))).tag(OutputResolution.native)
                ForEach(presets) { res in
                    Text(res == rec.output ? L("%@ (recommandée)", res.label) : res.label).tag(res)
                }
                // A preset chosen on a larger screen stays selectable (and is clamped to the window).
                if let size = prefs.outputResolution.size, !presets.contains(prefs.outputResolution) {
                    Text(L("%@ (plus grande que cet écran)", prefs.outputResolution.label)).tag(prefs.outputResolution)
                        .help("\(size.width)×\(size.height)")
                }
            }
            caption(L("Taille de l'image calculée sur le Mac. Elle ne change pas la résolution envoyée par la console."))
            if prefs.resolvedQuality.upscaler == .off {
                caption(L("Choisissez une qualité avec agrandissement pour aller jusqu'à la 4K."))
            } else if let size = prefs.outputResolution.size, size.height > display.panelHeight {
                caption(L("Cet écran a moins de pixels : l'image est calculée en %@ puis réduite, ce qui affine les contours. Sur un écran 4K, tous les pixels sont affichés.", pixelSize(size.width, size.height)))
            }
            if isAdvanced {
                if let picture = effective.pictureSize, let size = effective.size, picture != size {
                    caption(L("Image 16:9 rendue en %@ dans la sortie %@ (bandes noires en haut et en bas).", pixelSize(picture.width, picture.height), pixelSize(size.width, size.height)))
                }

                Picker("Remplissage de la fenêtre", selection: $appState.settings.preferences.displayMode) {
                    ForEach(VideoDisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                caption(L("« Ajuster » garde toute l'image ; « Remplir » coupe les bords ; « Étirer » déforme l'image."))
            }
        } header: {
            Text("Qualité")
        }
    }

    /// Received / decoded / rendered / shown resolutions and FPS, kept apart on purpose.
    @ViewBuilder
    private var pictureChainSection: some View {
        let prefs = appState.settings.preferences
        let q = prefs.resolvedQuality
        let display = DisplayInfo.primary
        let effective = prefs.effectiveOutputResolution
        let outputH = appState.settings.outputHeightForStream()
        let streamPreview = appState.settings.effectiveVideoProfile(isPS5: true, wiredNetwork: appState.isWiredNetwork)
        let streamH = Int(streamPreview.height)
        let renderH = Self.renderHeight(stream: streamH, output: outputH, quality: q)

        Section {
            LabeledContent("Reçu de la console", value: Self.sourceText(appState: appState, prefs: prefs, preview: streamPreview))
            LabeledContent("Décodé", value: L("à la résolution reçue, par le décodeur matériel du Mac"))
            LabeledContent("Rendu sur le Mac", value: q.upscaler == .off
                ? L("%@p → %@p, agrandissement bicubique", String(streamH), String(outputH))
                : L("%@p → %@p (×%@), %@", String(streamH), String(renderH), Self.ratioText(stream: streamH, output: renderH),
                    q.upscaler.shortName(generating: prefs.frameGeneration != .off)))
            LabeledContent("Affiché", value: L("sortie %@ • %@", Self.outputName(effective, display: display), fpsResultText))
            let d = appState.presenterDiagnostics
            if d.processedGPUMs > 0 {
                LabeledContent("Dernière mesure en jeu", value: L("GPU %.2f ms par image • %@ → %@ (%@)", d.processedGPUMs,
                                                                   pixelSize(d.sourceWidth, d.sourceHeight), pixelSize(d.renderWidth, d.renderHeight), d.upscalerName))
            }
        } header: {
            Text("Ce que vous voyez")
        } footer: {
            Text("Le Remote Play limite le flux de la console à 1080p. Au-delà, le GPU du Mac agrandit l'image. Elle paraît plus nette, mais les détails absents du flux ne reviennent pas. La génération d'images n'augmente pas non plus le nombre d'images calculées par le jeu.")
        }
    }

    @ViewBuilder
    private var imageProcessingSection: some View {
        let prefs = appState.settings.preferences
        let q = prefs.resolvedQuality
        Section {
            Picker("Mise à l'échelle (upscaling spatial)", selection: qualityBinding({ $0.upscaler }, { $0.upscaler = $1 })) {
                ForEach(VideoUpscaler.allCases) { up in
                    Text(up.label).tag(up)
                        .selectionDisabledIfSupported(!up.isAvailableOnThisMac)
                }
            }
            caption(q.upscaler.summary)
            if q.upscaler == .fsr1 {
                Picker("Niveau FSR", selection: qualityBinding({ $0.fsrLevel }, { $0.fsrLevel = $1 })) {
                    ForEach(FSRQualityLevel.allCases) { level in
                        Text(level.label).tag(level)
                    }
                }
            }
            if q.upscaler != .off {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Détails (textures et relief)")
                        Spacer()
                        Text("\(Int((q.detail * 100).rounded())) %")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: qualityBinding({ Double($0.detail) }, { $0.upscalerDetail = Float($1) }), in: 0...1, step: 0.05)
                        .accessibilityLabel(L("Détails (textures et relief)"))
                }
                caption(L("C'est le réglage qui se voit le plus. Il fait ressortir les feuillages, les visages, les façades et les routes, sans contour blanc ni bruit en plus."))
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(q.upscaler == .metalFXSpatial ? L("Netteté (en plus de celle de MetalFX)") : L("Netteté (RCAS adaptative, sans halo)"))
                    Spacer()
                    Text("\(Int((q.sharpness * 100).rounded())) %")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: qualityBinding({ Double($0.sharpness) }, { $0.upscalerSharpness = Float($1) }), in: 0...1, step: 0.05)
            }
            Picker("Réduction des artefacts de compression", selection: qualityBinding({ $0.artifactReduction }, { $0.artifactReduction = $1 })) {
                ForEach(ArtifactReductionLevel.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            caption(L("Adoucit les blocs et l'effet d'escalier dans les zones compressées, sans toucher aux contours nets."))
            Picker("Débruitage des zones unies", selection: qualityBinding({ $0.denoise }, { $0.denoise = $1 })) {
                ForEach(DenoiseLevel.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            Toggle("Débruitage temporel (anti-scintillement)", isOn: qualityBinding({ $0.temporalDenoise }, { $0.temporalDenoise = $1 }))
            caption(L("Si vous changez une de ces options, le profil passe en « Personnalisé ». Vous pouvez toutes les désactiver. Elles sont calculées dans les passes GPU existantes."))
        } header: {
            Text("Traitement de l'image")
        } footer: {
            Text("MetalFX temporel et FSR 2/3 ont besoin de la profondeur et des vecteurs de mouvement du jeu, qu'un flux vidéo ne contient pas. L'IA d'Apple, MetalFX spatial et FSR 1 travaillent sur l'image seule. Ces traitements sont ignorés en HDR10.")
        }
    }

    @ViewBuilder
    private var streamRequestSection: some View {
        let prefs = appState.settings.preferences
        Section {
            Toggle(isOn: $appState.settings.preferences.useAutomaticQuality) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Flux automatique (recommandé)")
                    caption(L("Résolution, débit et codec choisis selon la connexion pour éviter les saccades."))
                }
            }
            .toggleStyle(.switch)
            if prefs.useAutomaticQuality {
                let ps5 = appState.settings.effectiveVideoProfile(isPS5: true, wiredNetwork: appState.isWiredNetwork)
                let ps4 = appState.settings.effectiveVideoProfile(isPS5: false, wiredNetwork: appState.isWiredNetwork)
                LabeledContent("PS5", value: "\(ps5.resolution.displayName) • \(ps5.frameRate.displayName) • \(ps5.bitrateKbps / 1000) Mbps • \(ps5.codec.shortBadge)")
                LabeledContent("PS4", value: "\(ps4.resolution.displayName) • \(ps4.frameRate.displayName) • \(ps4.bitrateKbps / 1000) Mbps • \(ps4.codec.shortBadge)")
                Toggle("HDR automatique (PS5, écran HDR détecté)", isOn: $appState.settings.preferences.autoHDR)
            } else {
                ForEach(MacPerformancePreset.allCases) { preset in
                    let isActive = appState.settings.matchingPreset == preset
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preset.title)
                            caption(preset.summary)
                        }
                        Spacer()
                        if isActive {
                            Label("Actif", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Button("Choisir") {
                                appState.settings.applyPerformancePreset(preset)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                Picker("Codec vidéo PS5", selection: $appState.settings.preferences.localPS5Profile.codec) {
                    ForEach(DSVideoCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }
                Picker("Résolution PS5", selection: $appState.settings.preferences.localPS5Profile.resolution) {
                    ForEach(DSResolutionPreset.allCases) { res in
                        Text(res.displayName).tag(res)
                    }
                }
                Picker("Résolution PS4", selection: $appState.settings.preferences.localPS4Profile.resolution) {
                    ForEach(DSResolutionPreset.allCases) { res in
                        Text(res.displayName).tag(res)
                    }
                }
                caption(L("Le débit se règle dans Réseau › Débit."))
            }
        } header: {
            Text("Flux demandé à la console")
        } footer: {
            Text("DualStream demande ces valeurs à la console à la connexion suivante, et la console peut les limiter. Le protocole n'en permet pas d'autres (360p à 1080p, 30 ou 60 FPS). Le débit, automatique ou manuel, se règle dans Réseau › Débit.")
        }
    }

    private func bitratePicker(_ title: String, isPS5: Bool, selection: Binding<Int>, choices: [Int]) -> some View {
        let prefs = appState.settings.preferences
        let auto = SettingsStore.automaticProfile(isPS5: isPS5, wiredNetwork: appState.isWiredNetwork,
                                                  highBitrate: prefs.resolvedQuality.highBitrate).bitrateKbps
        var values = choices
        if selection.wrappedValue > 0 && !values.contains(selection.wrappedValue) {
            values.append(selection.wrappedValue)
            values.sort()
        }
        return Picker(title, selection: selection) {
            Text(L("Automatique (%ld Mbps selon la connexion)", Int(auto / 1000))).tag(0)
            ForEach(values, id: \.self) { kbps in
                Text("\(kbps / 1000) Mbps").tag(kbps)
            }
        }
    }


    private static func outputName(_ output: OutputResolution, display: DisplayInfo) -> String {
        output == .native ? L("native %@", pixelSize(display.backingWidth, display.backingHeight)) : output.label
    }

    private static func sourceText(appState: AppState, prefs: SettingsStore.StoredPreferences, preview: DSVideoEncodingProfile) -> String {
        if let src = appState.lastStreamSource {
            return L("%@ %@ (%@)", pixelSize(src.width, src.height), src.codec, appState.isStreaming ? L("en cours") : L("dernière session"))
        }
        return L("pas encore de session (demandé : %@p)", String(preview.height))
    }

    private static func renderHeight(stream: Int, output: Int, quality: ResolvedVideoQuality) -> Int {
        guard let f = quality.fsrLevel.factor, quality.upscaler == .fsr1 else { return output }
        return min(output, Int((Double(stream) * f).rounded()))
    }

    private static func ratioText(stream: Int, output: Int) -> String {
        String(format: "%.2f", Double(output) / Double(max(stream, 1)))
    }

    // MARK: - Smoothness (frame generation / pacing)

    private var screenMaxFPS: Int {
        NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
    }

    private var displayFPSChoices: [Int] {
        let maxHz = screenMaxFPS
        var values = [0, 30, 60, 90, 120, 144, 165, 240].filter { $0 == 0 || $0 <= maxHz }
        if !values.contains(appState.settings.preferences.targetDisplayFPS) {
            values.append(appState.settings.preferences.targetDisplayFPS)
        }
        return values
    }

    @ViewBuilder
    private var smoothnessSection: some View {
        let prefs = appState.settings.preferences
        let maxHz = screenMaxFPS
        let generationAvailable = prefs.frameGeneration.isAvailableOnThisMac

        Section {
            Toggle(isOn: $appState.settings.preferences.lowLatencyMode) {
                Label("Latence minimale", systemImage: "bolt.fill")
            }
            caption(prefs.lowLatencyMode
                    ? L("La manette répond le plus vite possible, avec 60 FPS reçus et un tampon anti-saccades réduit. Le réglage « FPS reçus » est alors ignoré.")
                    : L("Désactivé : les réglages ci-dessous s'appliquent et ajoutent 20 à 60 ms de retard."))
            if prefs.lowLatencyMode {
                Toggle("Seulement en Ethernet (en Wi-Fi : anti-saccades renforcé)", isOn: $appState.settings.preferences.pacingFollowsNetwork)
                caption(prefs.usesLowLatencyPacing
                        ? L("Actif maintenant : tampon anti-saccades réduit.")
                        : L("Actif maintenant : anti-saccades renforcé, car vous êtes en Wi-Fi. En simulation, environ 40 % de saccades en moins pour environ 9 ms de retard en plus."))
            }
            Picker("FPS reçus de la console", selection: $appState.settings.preferences.streamFrameRate) {
                ForEach(DSFrameRatePreset.allCases) { fps in
                    Text(fps == .fps30 ? L("30 FPS (jeux à 30 FPS : plus de détail par image)") : L("60 FPS (recommandé)")).tag(fps)
                }
            }
            .disabled(prefs.lowLatencyMode)

            Picker("FPS affichés sur le Mac", selection: $appState.settings.preferences.targetDisplayFPS) {
                ForEach(displayFPSChoices, id: \.self) { value in
                    Text(value == 0 ? L("Automatique (recommandé)") : "\(value) FPS").tag(value)
                }
            }
            caption(L("Automatique : s'accorde aux FPS reçus. Avec la génération d'images, monte jusqu'au maximum de l'écran (%ld Hz).", maxHz))

            Picker("Génération d'images", selection: $appState.settings.preferences.frameGeneration) {
                ForEach(FrameGenerationMode.allCases) { mode in
                    Text(mode == FrameGenerationMode.recommended(receiving: prefs.streamFrameRate == .fps30 && !prefs.lowLatencyMode ? 30 : 60)
                         ? L("%@ (recommandée)", mode.label) : mode.label).tag(mode)
                        .selectionDisabledIfSupported(!mode.isAvailableOnThisMac)
                }
            }
            Text(generationAvailable
                 ? prefs.frameGeneration.summary
                 : L("« Meilleure image (Apple) » nécessite macOS 26 sur un Mac Apple Silicon. Choisissez « Tous les Mac (DualStream) »."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if prefs.frameGeneration == .motionPredict {
                Picker("Niveau de prédiction (bêta)", selection: $appState.settings.preferences.framePredictionLevel) {
                    ForEach(FramePredictionLevel.allCases) { level in
                        Text(level.label).tag(level)
                    }
                }
                caption(L("Règle la part du mouvement prolongée dans les images prédites. Le choix « Adaptative » suit la justesse mesurée des prédictions. À 0 %, l'interpolation classique attend l'image suivante (plus de latence). À tous les niveaux, la prédiction est réduite ou coupée quand elle se trompe."))
            }
            if prefs.frameGeneration != .off && !generationActive {
                Label(L("Aucune image à générer avec ces réglages : le flux reçu atteint déjà les FPS affichés. Passez à 30 FPS reçus (jeux à 30 FPS) ou utilisez un écran plus rapide."),
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Toggle("Anti-saccades renforcé", isOn: $appState.settings.preferences.strongFramePacing)
                .disabled(prefs.usesLowLatencyPacing)
            Text(prefs.strongFramePacing
                 ? L("Garde un peu d'avance pour absorber les variations du Wi-Fi et de la génération d'images. L'image reste régulière, avec environ 10 à 20 ms de latence en plus.")
                 : L("Désactivé : il y a moins de retard, mais quelques images peuvent rester affichées un peu plus longtemps quand le Wi-Fi varie. À choisir pour les jeux compétitifs."))
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent("Résultat", value: fpsResultText)
        } header: {
            Text("Fluidité (détails)")
        } footer: {
            Text(L("La génération d'images ajoute environ une image de latence, sauf avec « Moins de retard ». Votre écran est limité à %ld Hz : au-delà, les images ne se voient pas. FSR 3 d'AMD ne marche pas ici, car il a besoin des données internes du jeu. Ces options sont ignorées en HDR10.", maxHz))
        }
    }

    private static let lightBarPresets = LightBarColor.presets

    private var lightBarBinding: Binding<Color> {
        Binding(
            get: {
                let c = appState.settings.preferences.customLightBarColor ?? LightBarColor(r: 0, g: 60, b: 255)
                return Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
            },
            set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                func byte(_ v: CGFloat) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }
                appState.settings.preferences.customLightBarColor = LightBarColor(
                    r: byte(rgb.redComponent), g: byte(rgb.greenComponent), b: byte(rgb.blueComponent))
            }
        )
    }

    private var lightBarSection: some View {
        let custom = appState.settings.preferences.customLightBarColor
        return Section {
            Toggle("Choisir la couleur moi-même", isOn: Binding(
                get: { custom != nil },
                set: { on in
                    appState.settings.preferences.customLightBarColor = on ? (custom ?? Self.lightBarPresets[0].1) : nil
                }
            ))
            if custom != nil {
                HStack(spacing: 10) {
                    ForEach(Self.lightBarPresets, id: \.0) { name, color in
                        Button {
                            appState.settings.preferences.customLightBarColor = color
                        } label: {
                            Circle()
                                .fill(Color(red: Double(color.r) / 255, green: Double(color.g) / 255, blue: Double(color.b) / 255))
                                .frame(width: 24, height: 24)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(custom == color ? 0.9 : 0.2), lineWidth: custom == color ? 2.5 : 1))
                        }
                        .buttonStyle(.plain)
                        .help(L(name))
                    }
                    Spacer()
                    ColorPicker("Autre", selection: lightBarBinding, supportsOpacity: false)
                }
                Text("La manette prend cette couleur tout de suite et la garde, même quand un jeu en demande une autre.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Désactivé : la barre lumineuse suit la couleur choisie par le jeu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Barre lumineuse de la manette")
        }
    }

    // MARK: - 4. PSN Account & Paired Consoles

    private var psnAccountView: some View {
        Form {
            Section {
                if !appState.settings.activeAccountIDBase64.isEmpty {
                  if showPSNAccountDetails || appState.settings.preferences.psnCredentials == nil {
                    HStack {
                        Label("Account ID PSN (Base64)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Text(appState.settings.activeAccountIDBase64)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                    if let userID = appState.settings.preferences.psnCredentials?.userIDDecimal, !userID.isEmpty {
                        HStack {
                            Text("User ID numérique")
                            Spacer()
                            Text(userID)
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                  }
                    if let syncError = appState.cloudSyncError, !syncError.isEmpty {
                        Label(syncError, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Button("Reconnecter PSN…") {
                            showPSNSheet = true
                        }
                        Spacer()
                        Button("Effacer le compte PSN", role: .destructive) {
                            appState.settings.preferences.psnCredentials = nil
                            appState.settings.preferences.psnProfile = nil
                            appState.settings.preferences.manualPSNAccountIDBase64 = ""
                            appState.refreshPSNCloudConsoles()
                        }
                    }
                } else {
                    Text("Aucun compte PSN connecté. Connectez-vous pour associer vos consoles PS5 et PS4 avec un code PIN.")
                        .foregroundStyle(.secondary)
                    Button("Connecter mon compte PSN…") {
                        showPSNSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } header: {
                if let creds = appState.settings.preferences.psnCredentials {
                    PSNProfileCard(profile: appState.settings.preferences.psnProfile, userID: creds.userIDDecimal,
                                   showsDetails: $showPSNAccountDetails)
                        .textCase(nil)
                        .padding(.bottom, 8)
                } else {
                    Text("Identifiant PlayStation Network")
                }
            }

            Section(L("Consoles associées (%ld)", appState.settings.preferences.pairedConsoles.count)) {
                if appState.settings.preferences.pairedConsoles.isEmpty {
                    Text("Aucune console associée pour le moment.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.settings.preferences.pairedConsoles) { console in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(console.serverNickname).font(.headline)
                                Text("\(console.platform.isPS5 ? "PlayStation 5" : "PlayStation 4") • MAC \(console.macAddressHex)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                appState.removePairedConsole(mac: console.serverMAC)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(L("Compte PSN"))
    }

    // MARK: - 5. Native GitHub Releases Updater

    @AppStorage("DualStreamShowReleaseNotes") private var showReleaseNotes = true

    /// Notes of the installed version (when the latest GitHub release is the one installed). The notes of a
    /// newer version are shown only in the update card.
    @ViewBuilder private var installedNotesSection: some View {
        let notes = updateManager.latestReleaseNotes
        if !notes.isEmpty, !updateManager.state.hasUpdateAvailable,
           updateManager.latestReleaseLabel == updateManager.installedVersionLabel {
            Section {
                Toggle("Afficher les notes de version", isOn: $showReleaseNotes.animation(.easeInOut(duration: 0.2)))
                if showReleaseNotes {
                    ReleaseNotesView(notes: notes, installedBuild: nil)
                        .padding(.vertical, 4)
                }
            } header: {
                Text(L("Notes de version v%@", updateManager.installedVersionLabel))
            }
        }
    }

    private var updatesView: some View {
        Form {
            Section("Version installée") {
                HStack {
                    Text("DualStream")
                    Spacer()
                    Text("v\(updateManager.installedVersionLabel)")
                        .font(.body.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button("Revoir la présentation des nouveautés") { showsWhatsNew = true }
                Toggle("Vérifier automatiquement les mises à jour au lancement", isOn: $updateManager.autoCheckEnabled)
            }

            Section("État des mises à jour") {
                switch updateManager.state {
                case .idle:
                    if let last = updateManager.lastChecked {
                        Label(L("DualStream v%@ • vérifié %@", updateManager.installedVersionLabel,
                                last.formatted(.relative(presentation: .named))), systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L("DualStream v%@ • pas encore vérifié", updateManager.installedVersionLabel))
                            .foregroundStyle(.secondary)
                    }
                case .checking:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Recherche d'une nouvelle version…")
                    }
                case .upToDate(let version):
                    Label(L("DualStream v%@ est à jour.", version), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .updateAvailable(let version, _, _):
                    VStack(alignment: .leading, spacing: 10) {
                        Label(L("Nouvelle version disponible : v%@", version), systemImage: "sparkles")
                            .font(.headline)
                            .foregroundStyle(.tint)
                        Text(L("Vous avez v%@.", updateManager.installedVersionLabel))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button(L("Télécharger et installer v%@", version)) {
                                updateManager.downloadAndInstall()
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Voir les nouveautés") {
                                withAnimation(.easeOut(duration: 0.2)) { updatePromptDismissed = false }
                            }
                        }
                    }
                case .downloading(let progress):
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L("Téléchargement de la mise à jour : %ld%%", Int(progress * 100)))
                            Spacer()
                            Button("Annuler") {
                                updateManager.cancelDownload()
                            }
                            .controlSize(.small)
                        }
                        ProgressView(value: progress)
                    }
                case .readyToRestart(let version):
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L("v%@ prête à être installée.", version), systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Button("Installer et redémarrer maintenant") {
                            updateManager.applyUpdateAndRelaunch()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .installing:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Installation en cours…")
                    }
                case .error(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }

                Button("Télécharger depuis GitHub") {
                    NSWorkspace.shared.open(UpdateManager.releasesPageURL)
                }
                .buttonStyle(.link)

                Button("Rechercher des mises à jour") {
                    updateManager.checkForUpdates(manual: true)
                }
            }

            installedNotesSection
        }
        .formStyle(.grouped)
        .navigationTitle(L("Mises à jour"))
        .onAppear {
            // Opening this panel always looks for a newer version or a newer build of this version.
            switch updateManager.state {
            case .idle, .upToDate, .error:
                updateManager.checkForUpdates(manual: true)
            default:
                break
            }
        }
    }

    // MARK: - 5b. App Icon & Appearance

    private var appearanceSettingsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                languageSection

                VStack(alignment: .leading, spacing: 4) {
                    Text("Icône de l'application")
                        .font(.title2.weight(.bold))
                    Text("Choisissez la couleur de l'icône affichée dans le Dock macOS et le sélecteur d'applications.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 260), spacing: 16)], spacing: 16) {
                    ForEach(AppIconStyle.allCases) { style in
                        let isSelected = appState.settings.preferences.selectedAppIcon == style.rawValue
                        Button {
                            appState.settings.preferences.selectedAppIcon = style.rawValue
                            appState.applySelectedAppIcon(style.rawValue)
                        } label: {
                            VStack(spacing: 12) {
                                ZStack(alignment: .topTrailing) {
                                    if let nsImg = AppIconStyle.picture(style) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .interpolation(.high)
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: 112, height: 112)
                                    } else {
                                        RoundedRectangle(cornerRadius: 24)
                                            .fill(Color.appAccent.opacity(0.18))
                                            .frame(width: 112, height: 112)
                                            .overlay {
                                                Image(systemName: "gamecontroller.fill")
                                                    .font(.largeTitle)
                                            }
                                    }

                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(.white, Color.appAccent)
                                            .offset(x: 6, y: -4)
                                    }
                                }

                                VStack(spacing: 3) {
                                    Text(style.title)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.center)
                                    Text(style.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(16)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(isSelected ? Color.appAccent.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .strokeBorder(isSelected ? Color.appAccent : Color.primary.opacity(0.08), lineWidth: isSelected ? 2 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack {
                    Spacer()
                    Button("Réinitialiser (Violet)") {
                        appState.settings.preferences.selectedAppIcon = AppIconStyle.defaultStyle.rawValue
                        appState.applySelectedAppIcon(AppIconStyle.defaultStyle.rawValue)
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.settings.preferences.selectedAppIcon == AppIconStyle.defaultStyle.rawValue)
                }
            }
            .padding(24)
        }
        .navigationTitle(L("Langue et style"))
    }

    // MARK: - 5c. Language

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Langue")
                    .font(.title2.weight(.bold))
                Text("Choisissez la langue de DualStream. Le changement est immédiat, sans redémarrer.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                ForEach(AppLanguage.allCases) { language in
                    let isSelected = languageManager.language == language
                    Button {
                        languageManager.language = language
                    } label: {
                        HStack(spacing: 10) {
                            Text(flag(for: language))
                                .font(.title2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(language.label)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                if language == .system {
                                    Text(AppLanguage(rawValue: AppLanguage.system.resolvedCode)?.label ?? "")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.white, Color.appAccent)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(isSelected ? Color.appAccent.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(isSelected ? Color.appAccent : Color.primary.opacity(0.08), lineWidth: isSelected ? 2 : 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Les menus système de macOS (Fichier, Édition…) changent de langue au prochain lancement de l'app.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func flag(for language: AppLanguage) -> String {
        switch language {
        case .system: return "🌐"
        case .french: return "🇫🇷"
        case .english: return "🇬🇧"
        }
    }

    // MARK: - 6. Telemetry & Diagnostics

    private var diagnosticsView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Filtrer les journaux…", text: $logSearchText)
                    .textFieldStyle(.roundedBorder)
                Toggle("Mode verbeux", isOn: $appState.settings.preferences.verboseLogging)
                    .toggleStyle(.checkbox)
                Button("Copier") {
                    let allText = filteredLogs.map { "[\($0.severity.badge)] [\($0.subsystem)] \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(allText, forType: .string)
                }
                Button("Effacer") {
                    appState.clearLogs()
                }
            }
            .padding(14)

            Divider()

            List(filteredLogs) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(entry.severity.badge)
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(severityColor(entry.severity))
                        .frame(width: 52, alignment: .leading)
                    Text(entry.subsystem)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)
                    Text(entry.message)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .listStyle(.inset)
        }
    }

    private var filteredLogs: [DSLogRecord] {
        guard !logSearchText.isEmpty else { return appState.logs }
        return appState.logs.filter {
            $0.message.localizedCaseInsensitiveContains(logSearchText)
            || $0.subsystem.localizedCaseInsensitiveContains(logSearchText)
        }
    }

    private func severityColor(_ severity: DSLogSeverity) -> Color {
        switch severity {
        case .error: return .red
        case .warning: return .orange
        case .info: return .blue
        case .debug: return .secondary
        }
    }
}

/// Centered update card over a blurred window, shown when the launch check finds a new version or build.
struct UpdatePromptOverlay: View {
    @ObservedObject var updateManager: UpdateManager
    let dismiss: () -> Void

    var body: some View {
        UpdatePromptView(state: updateManager.state, installed: updateManager.installedVersionLabel, installedBuild: updateManager.currentAppBuild,
                         update: { updateManager.downloadAndInstall() }, cancel: { updateManager.cancelDownload() },
                         restart: { updateManager.applyUpdateAndRelaunch() }, dismiss: dismiss)
    }
}

/// Same drawing as the presentation of a new version.
struct UpdatePromptView: View {
    let state: UpdateState
    let installed: String
    let installedBuild: Int
    var update: () -> Void = {}
    var cancel: () -> Void = {}
    var restart: () -> Void = {}
    var dismiss: () -> Void = {}
    @State var showsNotes = false
    @State private var picture: CGImage?

    private var notes: String {
        if case .updateAvailable(_, let notes, _) = state { return notes }
        return ""
    }

    var body: some View {
        NewsStage { titleSize in
            VStack(alignment: .leading, spacing: 0) { content(titleSize) }
        } picture: { _ in
            ZStack {
                Color(red: 0.05, green: 0.06, blue: 0.1)
                    .overlay { if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill().transition(.opacity) } }
                if showsNotes, !notes.isEmpty {
                    ScrollView {
                        ReleaseNotesView(notes: notes, installedBuild: installedBuild)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                    }
                    .padding(.trailing, 40)
                    .background(Color(red: 0.05, green: 0.06, blue: 0.1).opacity(0.94))
                    .transition(.opacity)
                }
            }
        }
        .task {
            let image = await WhatsNew.picture("News-road")
            withAnimation(.easeOut(duration: 0.3)) { picture = image }
        }
    }

    private func title(_ text: String, _ size: CGFloat) -> some View {
        Text(verbatim: text).font(.system(size: size, weight: .bold)).tracking(-0.6)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private func detail(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 15)).lineSpacing(3).foregroundStyle(.white.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
    }

    @ViewBuilder private func content(_ size: CGFloat) -> some View {
        switch state {
        case .updateAvailable(let version, _, _):
            title(L("Mise à jour disponible"), size)
            let new = UpdateManager.withoutBuild(version), mine = UpdateManager.withoutBuild(installed)
            // A new build of the same version: its number would only be confusing.
            detail(new == mine ? L("Une nouvelle version de DualStream est prête à être téléchargée.") : L("DualStream v%@ est prête à être téléchargée. Vous avez v%@.", new, mine))
            if !notes.isEmpty {
                Button { withAnimation(.easeInOut(duration: 0.25)) { showsNotes.toggle() } } label: {
                    Text(verbatim: showsNotes ? L("Masquer les nouveautés") : L("Voir les nouveautés")).font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 32).background(Color.white.opacity(0.13), in: Capsule()).contentShape(Capsule())
                }
                .buttonStyle(PressableStyle()).padding(.top, 14)
            }
            HStack(spacing: 22) {
                NewsButton(title: L("Mettre à jour"), action: update)
                NewsQuietButton(title: L("Plus tard"), action: dismiss).keyboardShortcut(.cancelAction)
            }
            .padding(.top, 26)
        case .downloading(let progress):
            title(L("Téléchargement…"), size)
            ProgressView(value: progress).tint(.white).padding(.top, 18)
            Text(L("%ld %%", Int(progress * 100))).foregroundStyle(.white.opacity(0.8)).monospacedDigit().padding(.top, 6)
            HStack(spacing: 22) {
                NewsQuietButton(title: L("Annuler"), action: cancel)
                NewsQuietButton(title: L("Masquer"), action: dismiss)
            }
            .padding(.top, 10)
        case .readyToRestart(let version):
            title(L("Prête à installer"), size)
            detail(L("DualStream v%@ est téléchargée. L'app redémarre pour l'installer.", UpdateManager.withoutBuild(version)))
            HStack(spacing: 22) {
                NewsButton(title: L("Installer et redémarrer"), action: restart)
                NewsQuietButton(title: L("Plus tard"), action: dismiss).keyboardShortcut(.cancelAction)
            }
            .padding(.top, 26)
        default:
            title(L("Installation…"), size)
            ProgressView().controlSize(.small).padding(.top, 18)
        }
    }
}

// MARK: - Image et fluidité

private struct PicturePanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Cover of a game, read from the PlayStation Store when the page opens (nothing is stored in the app).
struct GameCoverCard: View {
    let game: PictureGame
    let isSelected: Bool
    let action: () -> Void
    @State private var cover: URL?

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Color.white.opacity(0.06)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        AsyncImage(url: cover, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                Image(systemName: "gamecontroller.fill").font(.system(size: 34)).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .clipped()
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(game.label).font(.headline).lineLimit(1)
                        Text(game.choice.label).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.appAccent)
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(isSelected ? Color.appAccent.opacity(0.14) : Color.white.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(isSelected ? Color.appAccent : Color.white.opacity(0.08), lineWidth: isSelected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(PressableStyle())
        .help(game.choice.summary)
        .accessibilityLabel(Text(verbatim: "\(game.label), \(game.choice.label)"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task {
            guard cover == nil else { return }
            var url: String?
            if let product = game.coverProductID { url = await PlayStationArtworkLookup.shared.artworkURL(productID: product) }
            if url == nil { url = await PlayStationArtworkLookup.shared.artworkURL(titleID: game.id) }
            cover = url.flatMap { PlayStationArtworkLookup.thumbnail($0) }
        }
    }
}

/// As many columns as fit, centred; every card is as tall as the tallest one, on every row.
struct EqualCardsLayout: Layout {
    var minimumWidth: CGFloat
    var maximumWidth: CGFloat = .infinity
    var spacing: CGFloat

    private func cells(_ width: CGFloat, _ subviews: Subviews) -> (columns: Int, size: CGSize) {
        let columns = min(max(1, Int((width + spacing) / (minimumWidth + spacing))), max(1, subviews.count))
        let cellWidth = min(maximumWidth, max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)))
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: cellWidth, height: nil)).height }.max() ?? 0
        return (columns, CGSize(width: cellWidth, height: height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? minimumWidth
        let width = proposed.isFinite ? proposed : (minimumWidth + spacing) * CGFloat(subviews.count) - spacing
        guard !subviews.isEmpty else { return CGSize(width: width, height: 0) }
        let (columns, size) = cells(width, subviews)
        let rows = CGFloat((subviews.count + columns - 1) / columns)
        return CGSize(width: width, height: rows * size.height + (rows - 1) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (columns, size) = cells(bounds.width, subviews)
        let used = CGFloat(columns) * (size.width + spacing) - spacing
        let left = bounds.minX + max(0, (bounds.width - used) / 2)
        for (i, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: left + CGFloat(i % columns) * (size.width + spacing),
                                   y: bounds.minY + CGFloat(i / columns) * (size.height + spacing)),
                       proposal: ProposedViewSize(size))
        }
    }
}

struct PictureCard: View {
    let title: String
    let summary: String
    let icon: String
    let badge: String?
    let isSelected: Bool
    let action: () -> Void

    private var titleText: some View { Text(title).font(.headline).lineLimit(1).fixedSize() }

    @ViewBuilder private var badgeView: some View {
        if let badge {
            Text(badge).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.white.opacity(0.09), in: Capsule())
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .frame(width: 44, height: 44)
                    .background(isSelected ? Color.appAccent : Color.white.opacity(0.07), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 8) {
                        // The badge goes under the title when there is no room beside it.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { titleText; badgeView }
                            VStack(alignment: .leading, spacing: 4) { titleText; badgeView }
                        }
                        Spacer(minLength: 0)
                        // Always takes its place, so selecting a card moves nothing.
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.appAccent)
                            .opacity(isSelected ? 1 : 0)
                    }
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 98, maxHeight: .infinity, alignment: .topLeading)
            .background(isSelected ? Color.appAccent.opacity(0.14) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(isSelected ? Color.appAccent : Color.white.opacity(0.08), lineWidth: isSelected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(PressableStyle())
        .animation(.easeOut(duration: 0.18), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - PSN profile card

/// Signed-in account: PlayStation avatar, online ID and an animated badge, lit by a soft halo in the
/// system accent color. Clicking the avatar shows or hides the account identifiers.
struct PSNProfileCard: View {
    let profile: DSPSNProfile?
    let userID: String
    @Binding var showsDetails: Bool

    var body: some View {
        VStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showsDetails.toggle() }
            } label: {
                avatar
                    .frame(width: 92, height: 92)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 3))
                    .shadow(color: Color.appAccent.opacity(0.45), radius: 18)
            }
            .buttonStyle(.plain)
            .help(showsDetails ? L("Masquer les identifiants du compte") : L("Afficher les identifiants du compte"))
            .accessibilityLabel(Text(showsDetails ? L("Masquer les identifiants du compte") : L("Afficher les identifiants du compte")))

            HStack(spacing: 8) {
                Text(profile?.onlineID ?? L("Compte PSN"))
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                AnimatedVerifiedBadge()
                    .frame(width: 26, height: 26)
                    .help(L("Compte PlayStation Network connecté"))
            }

            Text("Compte PlayStation Network connecté")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(showsDetails
                 ? L("Cliquez sur la photo pour masquer les identifiants.")
                 : L("Cliquez sur la photo pour afficher les identifiants du compte."))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background {
            // Halo only: it fades to fully transparent well inside the card's own bounds, so the list
            // around it can never cut it into a visible edge.
            GeometryReader { geo in
                let radius = min(geo.size.height * 0.46, 140)
                RadialGradient(stops: [
                    .init(color: Color.appAccent.opacity(0.30), location: 0),
                    .init(color: Color.appAccent.opacity(0.14), location: 0.45),
                    .init(color: Color.appAccent.opacity(0.0), location: 1),
                ], center: .center, startRadius: 0, endRadius: radius)
                .scaleEffect(x: min(2.4, geo.size.width / max(radius * 2, 1)), y: 1)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var avatar: some View {
        if let raw = profile?.avatarURL, let url = URL(string: raw) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Color.appAccent
            LinearGradient(colors: [.white.opacity(0.22), .black.opacity(0.25)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let first = profile?.onlineID.first {
                Text(String(first).uppercased())
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
    }
}

/// Seal with a check mark in the system accent color: the seal turns slowly and its glow breathes
/// (still when "Reduce motion" is on).
struct AnimatedVerifiedBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false
    @State private var glow = false

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            ZStack {
                Image(systemName: "seal.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(Color.appAccent)
                    .overlay(
                        LinearGradient(colors: [.white.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom)
                            .mask(Image(systemName: "seal.fill").resizable().scaledToFit())
                    )
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .shadow(color: Color.appAccent.opacity(glow ? 0.9 : 0.35), radius: glow ? size * 0.35 : size * 0.12)
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.42, weight: .heavy))
                    .foregroundStyle(.white)
                    .scaleEffect(glow ? 1.0 : 0.92)
            }
            .frame(width: size, height: size)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel(Text("Compte vérifié"))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 9).repeatForever(autoreverses: false)) { spin = true }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { glow = true }
        }
    }
}

// MARK: - Release notes

/// Translated release-note sentences, kept between launches: notes already seen appear translated at once.
@MainActor
final class NotesTranslationCache: ObservableObject {
    static let shared = NotesTranslationCache()
    @Published private(set) var entries: [String: String]
    private static let defaultsKey = "DualStreamNotesTranslations"

    private init() {
        entries = (UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String]) ?? [:]
    }

    private static func key(_ text: String, _ language: String) -> String { language + "|" + text }

    func translation(of text: String, to language: String) -> String? { entries[Self.key(text, language)] }

    func store(_ translated: String, for text: String, language: String) {
        entries[Self.key(text, language)] = translated
    }

    func save() {
        if entries.count > 800 { entries = [:] }   // old builds' sentences; rebuilt on demand
        UserDefaults.standard.set(entries, forKey: Self.defaultsKey)
    }
}

/// Release notes laid out as headings and bullets, translated into the app language by macOS (Translation
/// framework, macOS 15+). Sentences are translated as they arrive and cached for next time.
struct ReleaseNotesView: View {
    let notes: String
    /// Show only what is newer than this build, without naming the builds (update window); nil shows every build of the release.
    let installedBuild: Int?
    /// Invisible copy that only fills the translation cache.
    var prefetchOnly = false
    @ObservedObject private var languages = LanguageManager.shared
    @ObservedObject private var cache = NotesTranslationCache.shared
    @State private var requested = false
    /// Notes open in English; they are translated only when the Translate button is clicked.
    @State private var showOriginal = true
    @State private var state: TranslationState = .idle

    enum TranslationState: Equatable { case idle, available, translating, unavailable }

    private var parsed: ReleaseNotes {
        let all = ReleaseNotes.parse(notes, newerThanBuild: installedBuild)
        return installedBuild == nil ? all : all.withoutBuilds
    }
    private var targetCode: String { languages.language.resolvedCode }
    private var needsTranslation: Bool { !targetCode.hasPrefix("en") }

    private var sentences: [String] {
        var seen = Set<String>()
        return parsed.blocks.flatMap { [$0.lead, $0.text].compactMap { $0 } }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private var missing: [String] { sentences.filter { cache.translation(of: $0, to: targetCode) == nil } }
    private var fullyTranslated: Bool { needsTranslation && missing.isEmpty && !sentences.isEmpty }

    private func shown(_ text: String) -> String {
        guard needsTranslation, !showOriginal else { return text }
        return cache.translation(of: text, to: targetCode) ?? text
    }

    var body: some View {
        content
            .modifier(ReleaseNotesTranslation(missing: missing, target: targetCode, requested: requested,
                                              automaticOnly: prefetchOnly, state: $state))
    }

    @ViewBuilder private var content: some View {
        if prefetchOnly {
            Color.clear
        } else {
            VStack(alignment: .leading, spacing: 8) {
                translationBar
                ForEach(parsed.blocks) { block in
                    let lead = block.lead.map(shown)
                    // Headings are "Build 43": machine translation turns "Build" into a verb.
                    let text = block.kind == .heading ? block.text : shown(block.text)
                    switch block.kind {
                    case .heading:
                        Text(text)
                            .font(.headline)
                            .padding(.top, block.id == 0 ? 0 : 6)
                    case .bullet:
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(Color.appAccent).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
                            (lead.map { Text($0 + (text.isEmpty ? "" : " — ")).bold() } ?? Text(""))
                                + Text(text).foregroundColor(.secondary)
                        }
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    case .paragraph:
                        Text(text)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var targetLanguageName: String {
        Locale(identifier: targetCode).localizedString(forLanguageCode: targetCode) ?? targetCode
    }

    /// Translate / show original, always offered when the app language is not English.
    @ViewBuilder private var translationBar: some View {
        if needsTranslation {
            HStack(spacing: 8) {
                if !showOriginal && fullyTranslated {
                    Image(systemName: "character.bubble").foregroundStyle(.tint)
                    Text("Traduit par macOS").foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Afficher l'original")) {
                        withAnimation(.easeInOut(duration: 0.15)) { showOriginal = true }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if !showOriginal && state == .translating {
                    ProgressView().controlSize(.mini)
                    Text("Traduction…").foregroundStyle(.secondary)
                } else if state == .unavailable {
                    Image(systemName: "character.bubble").foregroundStyle(.secondary)
                    Text("Traduction indisponible pour cette langue sur ce Mac.").foregroundStyle(.secondary)
                } else if #available(macOS 15.0, *) {
                    Image(systemName: "character.bubble").foregroundStyle(.tint)
                    Text("Notes rédigées en anglais").foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Traduire en %@", targetLanguageName)) {
                        withAnimation(.easeInOut(duration: 0.15)) { showOriginal = false }
                        if !missing.isEmpty { requested.toggle() }   // each click asks again
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Image(systemName: "character.bubble").foregroundStyle(.secondary)
                    Text("La traduction des notes nécessite macOS 15 ou plus récent.").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .padding(.bottom, 2)
        }
    }
}

/// Runs the translation after a click on Translate (macOS asks to download the language if needed).
/// Only the invisible prefetch copy translates on its own, to have the text ready for that click.
struct ReleaseNotesTranslation: ViewModifier {
    let missing: [String]
    let target: String
    let requested: Bool
    let automaticOnly: Bool
    @Binding var state: ReleaseNotesView.TranslationState

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.modifier(ReleaseNotesTranslator(missing: missing, target: target, requested: requested,
                                                    automaticOnly: automaticOnly, state: $state))
        } else {
            content
        }
    }
}

@available(macOS 15.0, *)
private struct ReleaseNotesTranslator: ViewModifier {
    let missing: [String]
    let target: String
    let requested: Bool
    let automaticOnly: Bool
    @Binding var state: ReleaseNotesView.TranslationState
    @State private var configuration: TranslationSession.Configuration?

    private static let source = Locale.Language(identifier: "en")

    func body(content: Content) -> some View {
        content
            .task(id: "\(target)|\(missing.count)") { await prepare() }
            .onValueChange(of: requested) { _ in if !automaticOnly { start() } }
            .translationTask(configuration) { session in
                let wanted = missing
                guard !wanted.isEmpty else { await MainActor.run { state = .idle }; return }
                let requests = wanted.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: "\($0)") }
                do {
                    // Sentences are shown as soon as each one is translated, not after the whole batch.
                    for try await response in session.translate(batch: requests) {
                        await MainActor.run {
                            NotesTranslationCache.shared.store(response.targetText, for: response.sourceText, language: target)
                        }
                    }
                    await MainActor.run {
                        NotesTranslationCache.shared.save()
                        state = .idle
                    }
                } catch {
                    await MainActor.run {
                        NotesTranslationCache.shared.save()
                        state = .unavailable
                    }
                }
            }
    }

    private func prepare() async {
        guard !target.hasPrefix("en"), !missing.isEmpty, state != .translating else { return }
        let status = await LanguageAvailability().status(from: Self.source, to: Locale.Language(identifier: target))
        switch status {
        case .installed: if automaticOnly { start() } else if state == .idle { state = .available }
        case .supported: if state == .idle { state = .available }
        default: state = .unavailable
        }
    }

    private func start() {
        state = .translating
        let target = Locale.Language(identifier: target)
        if configuration?.target == target {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: Self.source, target: target)
        }
    }
}

/// Console cards in rows of equal width, each row centred: one or two consoles sit in the middle
/// of the page, and a new one joins the row (or starts a new centred row).
struct CenteredCardsLayout: Layout {
    var minWidth: CGFloat
    var maxWidth: CGFloat
    var spacing: CGFloat

    private func columns(for width: CGFloat) -> (count: Int, cardWidth: CGFloat) {
        let fit = (max(0, width) + spacing) / (minWidth + spacing)
        let count = fit.isFinite ? max(1, min(64, Int(fit))) : 1
        let cardWidth = min(maxWidth, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        return (count, max(0, cardWidth))
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> (rows: [[Int]], cardWidth: CGFloat, heights: [CGFloat]) {
        let (count, cardWidth) = columns(for: width)
        let indices = Array(subviews.indices)
        let rows = stride(from: 0, to: indices.count, by: count).map { Array(indices[$0..<min($0 + count, indices.count)]) }
        let heights = rows.map { row in
            row.map { subviews[$0].sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height }.max() ?? 0
        }
        return (rows, cardWidth, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Unspecified or unbounded width (ideal-size queries): lay out as two full-width cards per row.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (maxWidth * 2 + spacing)
        let layout = rows(subviews, width: width)
        let height = layout.heights.reduce(0, +) + CGFloat(max(0, layout.heights.count - 1)) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = rows(subviews, width: bounds.width)
        var y = bounds.minY
        for (row, height) in zip(layout.rows, layout.heights) {
            let rowWidth = CGFloat(row.count) * layout.cardWidth + CGFloat(row.count - 1) * spacing
            var x = bounds.minX + (bounds.width - rowWidth) / 2
            for index in row {
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: layout.cardWidth, height: height))
                x += layout.cardWidth + spacing
            }
            y += height + spacing
        }
    }
}

extension AppIconStyle {
    /// Pictures on screen right now. A new `NSImage` at every redraw of the settings made macOS unpack the five
    /// 1024-pixel files again each time; nothing is kept once the section is left.
    @MainActor private static let shown = NSMapTable<NSString, NSImage>.strongToWeakObjects()

    @MainActor static func picture(_ style: AppIconStyle) -> NSImage? {
        if let known = shown.object(forKey: style.resourceName as NSString) { return known }
        guard let url = Bundle.main.url(forResource: style.resourceName, withExtension: "png"), let image = NSImage(contentsOf: url) else { return nil }
        shown.setObject(image, forKey: style.resourceName as NSString)
        return image
    }
}

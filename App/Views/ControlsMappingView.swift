import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import Carbon.HIToolbox
import DualStreamKit

/// Round/pill badge showing a PlayStation button.
struct PSButtonBadge: View {
    let action: PSAction
    var highlighted: Bool = false
    @Environment(\.controlsAccent) private var accent

    var body: some View {
        let tint: Color = action.tint.map { Color(red: $0.r, green: $0.g, blue: $0.b) } ?? .primary
        Text(action.glyph)
            .font(.system(size: action.glyph.count > 1 ? 12 : 16, weight: .bold, design: .rounded))
            .foregroundStyle(highlighted ? Color.white : tint)
            .frame(width: 38, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(highlighted ? accent : Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(highlighted ? accent : Color.primary.opacity(0.15), lineWidth: 1)
            )
            .animation(.easeOut(duration: 0.08), value: highlighted)
    }
}

enum KeyNames {
    /// Name of a key on the current keyboard layout (AZERTY shows A/Z/Q…, not the QWERTY letters).
    static func name(for keyCode: UInt16) -> String {
        switch Int(keyCode) {
        case kVK_Return: return L("Entrée")
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Tab: return "Tab"
        case kVK_Space: return L("Espace")
        case kVK_Escape: return L("Échap")
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_Shift: return L("⇧ gauche")
        case kVK_RightShift: return L("⇧ droit")
        case kVK_Control: return L("ctrl gauche")
        case kVK_RightControl: return L("ctrl droit")
        case kVK_Option: return L("⌥ gauche")
        case kVK_RightOption: return L("⌥ droit")
        case kVK_CapsLock: return "⇪"
        case kVK_Home: return L("Début")
        case kVK_End: return L("Fin")
        case kVK_PageUp: return "Pg ↑"
        case kVK_PageDown: return "Pg ↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: break
        }
        if let ch = layoutCharacter(for: keyCode), !ch.trimmingCharacters(in: .whitespaces).isEmpty {
            return ch.uppercased()
        }
        return L("Touche %ld", Int(keyCode))
    }

    private static func layoutCharacter(for keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf -> String? in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeys: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeys, chars.count, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: chars, count: length)
        }
    }
}

// MARK: - Trigger names

extension InputTrigger {
    var displayName: String {
        switch kind {
        case .key(let code): return KeyNames.name(for: code)
        case .mouse(0): return L("Clic gauche")
        case .mouse(1): return L("Clic droit")
        case .mouse(2): return L("Clic molette")
        case .mouse(let n): return L("Souris %ld", n + 1)
        case .scrollUp: return L("Molette ↑")
        case .scrollDown: return L("Molette ↓")
        }
    }

    /// Short form for the small chips of the D-pad and stick callouts.
    var compactName: String {
        switch kind {
        case .key(let code):
            return KeyNames.name(for: code)
                .replacingOccurrences(of: " " + L("gauche"), with: "")
                .replacingOccurrences(of: " " + L("droit"), with: "")
        case .mouse(0): return L("Clic G")
        case .mouse(1): return L("Clic D")
        case .mouse(2): return L("Clic M")
        case .mouse(let n): return "M\(n + 1)"
        case .scrollUp: return L("Mol. ↑")
        case .scrollDown: return L("Mol. ↓")
        }
    }
}

// MARK: - Callouts

/// One labelled callout around the controller: a button, or a group (D-pad, a stick).
struct BindingSpot: Identifiable, Equatable {
    let id: String
    let actions: [PSAction]
    let left: Bool

    var isGroup: Bool { actions.count > 1 }

    static func spots(for model: ControllerModel) -> [BindingSpot] {
        func one(_ a: PSAction, _ left: Bool) -> BindingSpot { BindingSpot(id: a.rawValue, actions: [a], left: left) }
        let dpad = BindingSpot(id: "dpad", actions: [.dpadUp, .dpadLeft, .dpadDown, .dpadRight], left: true)
        let ls = BindingSpot(id: "lstick", actions: [.leftStickUp, .leftStickLeft, .leftStickDown, .leftStickRight, .l3], left: true)
        let rs = BindingSpot(id: "rstick", actions: [.rightStickUp, .rightStickLeft, .rightStickDown, .rightStickRight, .r3], left: false)
        switch model {
        case .dualSense, .dualShock4:
            return [one(.l2, true), one(.l1, true), one(.share, true), dpad, ls, one(.touchpad, true),
                    one(.r2, false), one(.r1, false), one(.options, false), one(.triangle, false), one(.square, false),
                    one(.circle, false), one(.cross, false), rs, one(.ps, false)]
        case .xbox:
            // No touchpad on Xbox: no callout for it.
            return [one(.l2, true), one(.l1, true), ls, one(.share, true), dpad,
                    one(.r2, false), one(.r1, false), one(.ps, false), one(.options, false), one(.triangle, false),
                    one(.square, false), one(.circle, false), one(.cross, false), rs]
        }
    }

    func anchor(in g: ControllerGeometry) -> CGPoint? {
        switch id {
        case "dpad": return g.dpad
        case "lstick": return g.leftStick
        case "rstick": return g.rightStick
        default: return g.position(of: actions[0])
        }
    }

    func title(for model: ControllerModel) -> String {
        switch id {
        case "dpad": return L("Croix directionnelle")
        case "lstick": return L("Stick gauche")
        case "rstick": return L("Stick droit")
        default:
            let a = actions[0]
            switch a {
            case .touchpad: return L("Pavé tactile")
            case .ps: return model == .xbox ? "Xbox" : "PS"
            default: return model.buttonName(a)
            }
        }
    }

    func subtitle(for model: ControllerModel) -> String? {
        guard !isGroup else { return nil }
        let a = actions[0]
        if model == .xbox {
            switch a {
            case .cross, .circle, .square, .triangle: return "\(a.glyph) \(a.label)"
            case .l1: return "L1"
            case .r1: return "R1"
            case .l2: return "L2"
            case .r2: return "R2"
            case .share: return "Create / Share"
            case .options: return "Options"
            case .ps: return L("Bouton PS")
            case .touchpad: return L("Absent sur Xbox")
            default: return nil
            }
        }
        switch a {
        case .cross, .circle, .square, .triangle: return a.label
        case .l2: return L("Gâchette gauche")
        case .r2: return L("Gâchette droite")
        case .l1: return L("Bouton gauche")
        case .r1: return L("Bouton droit")
        case .ps: return L("Bouton PS")
        case .touchpad: return L("Clic")
        default: return nil
        }
    }

    /// Short label of one action inside a group chip.
    static func groupGlyph(_ a: PSAction, model: ControllerModel) -> String {
        switch a {
        case .dpadUp, .leftStickUp, .rightStickUp: return "↑"
        case .dpadDown, .leftStickDown, .rightStickDown: return "↓"
        case .dpadLeft, .leftStickLeft, .rightStickLeft: return "←"
        case .dpadRight, .leftStickRight, .rightStickRight: return "→"
        case .l3, .r3: return model.buttonName(a)
        default: return a.glyph
        }
    }
}

// MARK: - Board (controller + callouts)

struct ListenTarget: Equatable {
    let action: PSAction
    let slot: Int
}

// MARK: - Mouse capture zone

/// Receives any mouse button or wheel notch while a binding is being recorded.
struct MouseCaptureZone: NSViewRepresentable {
    let onButton: (Int) -> Void
    let onScroll: (Bool) -> Void

    final class ZoneView: NSView {
        var onButton: ((Int) -> Void)?
        var onScroll: ((Bool) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { onButton?(0) }
        override func rightMouseDown(with event: NSEvent) { onButton?(1) }
        override func otherMouseDown(with event: NSEvent) { onButton?(event.buttonNumber) }
        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty, abs(event.scrollingDeltaY) > 0.5 else { return }
            onScroll?(event.scrollingDeltaY > 0)
        }
    }

    func makeNSView(context: Context) -> ZoneView {
        let v = ZoneView()
        v.onButton = onButton
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ nsView: ZoneView, context: Context) {
        nsView.onButton = onButton
        nsView.onScroll = onScroll
    }
}

// MARK: - Screen

/// "Touches" screen: keyboard / mouse profiles drawn on the detected controller, plus the advanced
/// mouse, stick and physical-controller settings.
struct ControlsMappingView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ControlsMappingScreen(controllers: appState.controllerManager)
    }
}

private struct PendingConflict: Equatable {
    let trigger: InputTrigger
    let target: ListenTarget
    let owner: PSAction
}

private struct ControlsMappingScreen: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @ObservedObject var controllers: GameControllerManager

    @State private var selectedSpotID: String?
    @State private var listening: ListenTarget?
    @State private var conflict: PendingConflict?
    @State private var undoStack: [ControlProfile] = []
    @State private var modelOverride: ControllerModel?
    @State private var selectedPadID: ObjectIdentifier?
    @State private var pressed: Set<PSAction> = []
    @State private var keyMonitor: Any?
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var confirmRestoreAll = false
    @State private var message: String?
    @State private var newGameName = ""


    private var prefs: SettingsStore.StoredPreferences { appState.settings.preferences }
    private var profile: ControlProfile { prefs.activeControlProfile }
    /// Touches has no Simple / Avancé switch: every section is shown.
    private var isAdvanced: Bool { true }

    private var selectedPad: GameControllerManager.ConnectedGamepad? {
        controllers.connectedGamepads.first { $0.id == selectedPadID } ?? controllers.connectedGamepads.first
    }

    private var detectedModel: ControllerModel? {
        selectedPad?.model ?? controllers.connectedGamepads.compactMap(\.model).first
    }

    private var model: ControllerModel { modelOverride ?? detectedModel ?? controllers.lastSeenModel ?? .dualSense }
    /// Xbox green when the Xbox controller is shown, the system colour otherwise.
    private var accent: Color { model.controlsAccent }

    var body: some View {
        ZStack {
            SpatialBackdrop(tint: stageTint)
                .animation(.easeInOut(duration: 0.5), value: stageTint)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
                ZStack {
                    switch tab {
                    case .commands: commandsTab.transition(.opacity)
                    case .sticks: sticksTab.transition(.opacity)
                    case .profiles: profilesTab.transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.3), value: tab)
            }
        }
        // Every accent of the page (badges, sliders, switches…) turns green with the Xbox controller.
        .environment(\.controlsAccent, accent)
        .tint(accent)
        .navigationTitle(L("Touches"))
        // The page's grey runs up under the title bar: no dividing line between the title and the page.
        .toolbarBackground(.hidden, for: .windowToolbar)
        // Live button state, 30 times a second, only while a controller is connected: no wake-ups
        // otherwise, and one loop for the life of the screen (not a timer rebuilt with the view).
        .task(id: controllers.connectedGamepads.isEmpty) {
            refreshLiveState()
            while !controllers.connectedGamepads.isEmpty, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                refreshLiveState()
            }
        }
        // PS pressed to test it here must not start a game.
        .onAppear { appState.isMappingControls = true }
        .onDisappear {
            stopListening()
            appState.isMappingControls = false
        }
        .onValueChange(of: prefs.activeControlProfileID) { _ in
            undoStack.removeAll()
            stopListening()
            conflict = nil
        }
        .alert(L("Renommer le profil"), isPresented: $renaming) {
            TextField(L("Nom"), text: $renameText)
            Button(L("Renommer")) { rename() }
            Button(L("Annuler"), role: .cancel) {}
        }
        .confirmationDialog(L("Supprimer le profil « %@ » ?", profile.name), isPresented: $confirmDelete) {
            Button(L("Supprimer"), role: .destructive) { deleteProfile() }
        } message: {
            Text("Ses touches et réglages seront perdus.")
        }
        .confirmationDialog(L("Restaurer tous les profils par défaut ?"), isPresented: $confirmRestoreAll) {
            Button(L("Restaurer"), role: .destructive) { restoreAll() }
        } message: {
            Text("Les profils intégrés retrouvent leurs touches d'origine. Vos propres profils sont conservés.")
        }
    }

    // MARK: Top bar: controller status, tabs, profile

    @State private var tab: ControlsTab = .commands

    /// Halo colour: the light colour on PlayStation (grey when switched off), Xbox green on Xbox.
    private var stageTint: ArtRGB {
        model.hasColorableLight ? (lightColor.isOff ? .neutral : lightColor) : .xboxGreen
    }

    private var topBar: some View {
        ZStack {
            HStack(spacing: 10) {
                Label {
                    Text(controllerStatus).lineLimit(1)
                } icon: {
                    Image(systemName: detectedModel == nil ? "gamecontroller" : "gamecontroller.fill")
                        .foregroundStyle(detectedModel == nil ? Color.secondary : accent)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 260, alignment: .leading)
                Spacer(minLength: 330)
                profileMenu
            }
            SpatialTabBar(tab: $tab, tint: stageTint, accent: accent)
        }
    }

    private func profileName(_ p: ControlProfile) -> String { p.kind == .user ? p.name : L(p.name) }

    private var profileMenu: some View {
        Menu {
            Picker(L("Profil"), selection: profileSelection) {
                ForEach(prefs.controlProfiles) { p in
                    Text(profileName(p)).tag(p.id)
                }
            }
            .pickerStyle(.inline)
            Divider()
            profileActions
        } label: {
            Text(L("Profil : %@", profileName(profile))).lineLimit(1)
        }
        .menuStyle(.button)
        .fixedSize()
        .help(L("Créer, dupliquer, renommer, importer ou exporter un profil"))
    }

    @ViewBuilder
    private var profileActions: some View {
        Button(L("Nouveau profil")) { newProfile() }
        Button(L("Dupliquer")) { duplicateProfile() }
        Button(L("Renommer…")) { renameText = profile.name; renaming = true }
            .disabled(!(profile.kind == .user || profile.kind == .custom))
        Divider()
        Button(L("Importer…")) { importProfile() }
        Button(L("Exporter…")) { exportProfile() }
        Divider()
        Button(L("Supprimer…"), role: .destructive) { confirmDelete = true }
            .disabled(profile.kind != .user)
    }

    private var controllerStatus: String {
        let count = controllers.connectedGamepads.count
        if let m = detectedModel {
            return count > 1 ? L("%ld manettes branchées • %@ affichée", count, model.displayName) : L("%@ détectée", m.displayName)
        }
        if count > 0 { return L("Manette branchée non reconnue • %@ affichée", model.displayName) }
        if let last = controllers.lastSeenModel { return L("Aucune manette branchée • dernière utilisée : %@", last.displayName) }
        return L("Aucune manette branchée • clavier et souris")
    }

    private var profileSelection: Binding<UUID> {
        Binding(get: { prefs.activeControlProfileID }, set: { appState.settings.preferences.activeControlProfileID = $0 })
    }

    private var padSelection: Binding<ObjectIdentifier?> {
        Binding(get: { selectedPad?.id }, set: { selectedPadID = $0; modelOverride = nil })
    }

    // MARK: Commandes

    private var commandsTab: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(spacing: 10) {
                    if profile.kind == .gta6 && profile.bindings.isEmpty {
                        Label(L("Profil GTA 6 vierge : aucune touche n'est attribuée. Cliquez sur une commande pour choisir la vôtre."), systemImage: "sparkles")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .frame(height: 30)
                            .glassSurface(cornerRadius: 8)
                    }
                    SpatialBoard(model: model, profile: profile, selectedSpotID: selectedSpotID, listening: listening,
                                 pressed: pressed, light: lightColor, tint: stageTint,
                                 onSelect: { spot in
                                     stopListening()
                                     conflict = nil
                                     selectedSpotID = spot.id
                                 },
                                 onListen: { target in
                                     selectedSpotID = BindingSpot.spots(for: model).first { $0.actions.contains(target.action) }?.id
                                     startListening(target)
                                 },
                                 onUnbind: { action in apply { $0.unbind(action) } })
                        // Switching controller cross-fades the whole stage: nothing slides.
                        .id(model)
                        .transition(.opacity)
                        .frame(height: max(540, geo.size.height - 80))
                        .animation(.easeInOut(duration: 0.4), value: model)
                    bottomBar
                        .padding(.bottom, 16)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
        }
        .overlay(alignment: .bottom) { capturePanel.padding(.bottom, 52) }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if controllers.connectedGamepads.count > 1 {
                Picker(L("Manette"), selection: padSelection) {
                    ForEach(controllers.connectedGamepads) { pad in
                        Text(pad.model?.displayName ?? pad.name).tag(Optional(pad.id))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            AccentSegmented(items: [(ControllerModel?.none, "Auto")]
                                + ControllerModel.allCases.map { m in (Optional(m), m == .xbox ? "Xbox" : m == .dualSense ? "PS5" : "PS4") },
                            selection: $modelOverride, accent: accent, compact: true)
            .help(L("Manette dessinée : Auto suit la manette branchée"))

            Divider().frame(height: 16)

            // Colours (PlayStation) or the no-light icon (Xbox): the bar resizes smoothly while
            // one fades out and the other fades in, the part leaving is cut at the bar's edge.
            ZStack(alignment: .leading) {
                if model.hasColorableLight {
                    lightPicker
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.92, anchor: .leading))
                                .animation(.easeOut(duration: 0.3).delay(0.08)),
                            removal: .opacity.animation(.easeIn(duration: 0.16))))
                } else {
                    Image(systemName: "lightbulb.slash")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                        .help(L("Les manettes Xbox n'ont pas de lumière réglable : elles gardent leur apparence d'origine."))
                        .transition(.asymmetric(
                            insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.1)),
                            removal: .opacity.animation(.easeIn(duration: 0.14))))
                }
            }
            .clipped()

            Divider().frame(height: 16)

            Button {
                undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(undoStack.isEmpty ? Color.secondary.opacity(0.5) : .primary)
            .disabled(undoStack.isEmpty)
            .keyboardShortcut("z", modifiers: .command)
            .help(L("Annuler la modification"))

            Button {
                resetProfile()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .disabled(profile.factoryReset(standardKeyMap: SettingsStore.defaultKeyMap) == nil)
            .help(L("Réinitialiser par défaut"))

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.green)
                .help(L("Enregistré automatiquement"))
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .glassSurface(cornerRadius: 10)
        .fixedSize()
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: model)
    }

    private func resetProfile() {
        guard let fresh = profile.factoryReset(standardKeyMap: SettingsStore.defaultKeyMap) else { return }
        apply { $0 = fresh }
        message = L("« %@ » a retrouvé ses réglages d'origine.", profile.name)
    }

    // MARK: Sticks and Profils tabs

    /// Settings form shown on frosted glass inside the stage.
    private func glassForm<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
    }

    private var sticksTab: some View {
        glassForm {
            mouseSection
            if isAdvanced {
                mouseAdvancedSection
            }
            sticksSection
        }
        .overlay(alignment: .bottom) { capturePanel }
    }

    private var profilesTab: some View {
        glassForm {
            profilesSection
            gameLinksSection
            if isAdvanced {
                detailedListSection
                physicalRemapSection
            }
            resetSection
        }
        .overlay(alignment: .bottom) { capturePanel }
    }

    private var profilesSection: some View {
        Section {
            ForEach(prefs.controlProfiles) { p in
                let active = p.id == prefs.activeControlProfileID
                HStack(spacing: 10) {
                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(active ? accent : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profileName(p)).fontWeight(active ? .semibold : .regular)
                        Text(p.kind == .user ? L("Profil personnel") : L("Profil intégré"))
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Text(L("%ld touches", p.bindings.values.reduce(0) { $0 + $1.count }))
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { appState.settings.preferences.activeControlProfileID = p.id }
            }
            HStack {
                Button(L("Nouveau profil")) { newProfile() }
                Button(L("Dupliquer")) { duplicateProfile() }
                Button(L("Renommer…")) { renameText = profile.name; renaming = true }
                    .disabled(!(profile.kind == .user || profile.kind == .custom))
                Spacer()
                Button(L("Importer…")) { importProfile() }
                Button(L("Exporter…")) { exportProfile() }
                Button(L("Supprimer…"), role: .destructive) { confirmDelete = true }
                    .disabled(profile.kind != .user)
            }
        } header: {
            Text("Profils de commandes")
        } footer: {
            Text("Le profil choisi s'applique tout de suite, même en pleine partie. Les touches sont liées aux fonctions PlayStation : elles restent valables quelle que soit la manette affichée.")
        }
    }

    private var gameLinksSection: some View {
        Section {
            Toggle(L("Charger automatiquement le profil du jeu lancé"), isOn: $appState.settings.preferences.autoSwitchControlProfileByGame)
            if let game = appState.detectedGame {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(game.name)
                        Text(appState.currentGame != nil ? L("Jeu en cours") : L("Jeu détecté sur une console du réseau"))
                            .font(.caption).foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Button(L("Associer au profil « %@ »", profileName(profile))) {
                        appState.linkGame(game, to: profile.id)
                    }
                }
            }
            if let loaded = appState.autoLoadedProfileName {
                Text(L("Profil « %@ » chargé automatiquement pour ce jeu.", loaded))
                    .font(.caption).foregroundStyle(Color.secondary)
            }
            ForEach(prefs.gameControlProfileLinks) { link in
                HStack {
                    Text(link.gameName)
                    Spacer()
                    Picker("", selection: linkProfileBinding(link.id)) {
                        ForEach(prefs.controlProfiles) { p in
                            Text(profileName(p)).tag(p.id)
                        }
                        if !prefs.controlProfiles.contains(where: { $0.id == link.profileID }) {
                            Text(L("Profil supprimé")).tag(link.profileID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    Button {
                        appState.settings.preferences.gameControlProfileLinks.removeAll { $0.id == link.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(L("Retirer l'association (le profil est conservé)"))
                }
            }
            HStack {
                TextField(L("Nom du jeu (tel qu'affiché par la console)"), text: $newGameName)
                Button(L("Associer au profil actif")) {
                    let name = newGameName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    appState.linkGame(RunningGame(name: name), to: profile.id)
                    newGameName = ""
                }
                .disabled(newGameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Profils par jeu")
        } footer: {
            Text("Le jeu est celui que la console indique sur le réseau local (pas en jeu à distance par Internet). Il doit être signalé deux fois de suite (≈ 5 s) avant le changement, une seule fois par jeu : un profil choisi à la main pendant la partie est respecté. Sans association, ou sur l'écran d'accueil, le profil actuel est gardé. Les profils ne sont jamais modifiés ni supprimés.")
        }
    }

    private func linkProfileBinding(_ linkID: UUID) -> Binding<UUID> {
        Binding(
            get: { prefs.gameControlProfileLinks.first { $0.id == linkID }?.profileID ?? profile.id },
            set: { newValue in
                if let i = appState.settings.preferences.gameControlProfileLinks.firstIndex(where: { $0.id == linkID }) {
                    appState.settings.preferences.gameControlProfileLinks[i].profileID = newValue
                }
            })
    }

    /// The light bar colour chosen in DualStream, or the system colour when the game picks it.
    private var lightColor: ArtRGB {
        prefs.customLightBarColor.map(ArtRGB.init) ?? .systemAccent
    }

    /// Light colour quick picker (PlayStation only: Xbox controllers have no settable light).
    private var lightPicker: some View {
        HStack(spacing: 6) {
            Button {
                appState.settings.preferences.customLightBarColor = nil
            } label: {
                Text("Auto")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .foregroundStyle(prefs.customLightBarColor == nil ? Color.white : Color.primary)
                    .background(Capsule().fill(prefs.customLightBarColor == nil ? accent : Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help(L("La manette suit la couleur du jeu ; l'aperçu prend la couleur du système"))
            ForEach(LightBarColor.presets, id: \.0) { name, color in
                let on = prefs.customLightBarColor == color
                Button {
                    appState.settings.preferences.customLightBarColor = color
                } label: {
                    Circle()
                        .fill(ArtRGB(color).color)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                        .padding(2)
                        .overlay(Circle().strokeBorder(on ? accent : .clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .help(L(name))
            }
        }
        .help(L("Lumière de la manette"))
    }

    private func actionRow(_ action: PSAction) -> some View {
        let triggers = profile.triggers(for: action)
        return HStack(spacing: 8) {
            PSButtonBadge(action: action, highlighted: pressed.contains(action))
            Text(action.label).frame(minWidth: 170, alignment: .leading)
            Spacer()
            ForEach(0..<ControlProfile.maxTriggersPerAction, id: \.self) { slot in
                let t = slot < triggers.count ? triggers[slot] : nil
                Button {
                    startListening(ListenTarget(action: action, slot: min(slot, triggers.count)))
                } label: {
                    Text(listening == ListenTarget(action: action, slot: slot) ? L("Appuyez…") : (t?.displayName ?? "—"))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .frame(minWidth: 70)
                }
                .help(slot == 0 ? L("Touche principale") : L("Seconde touche"))
            }
            Button {
                apply { $0.unbind(action) }
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
            .disabled(triggers.isEmpty)
            .help(L("Retirer les touches"))
            Button {
                resetAction(action)
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
            }
            .buttonStyle(.borderless)
            .help(L("Revenir à la touche d'origine de ce profil"))
        }
    }

    // MARK: Capture panel (recording, conflicts)

    @ViewBuilder
    private var capturePanel: some View {
        if let target = listening {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    VStack(spacing: 2) {
                        Image(systemName: "computermouse")
                        Text("Cliquez ici").font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    MouseCaptureZone(onButton: { capture(.mouse($0)) },
                                     onScroll: { capture($0 ? .scrollUp : .scrollDown) })
                }
                .frame(width: 96, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("Appuyez sur une touche ou un bouton de souris"))
                        .font(.headline)
                    Text(L("Pour %@ • clic, molette ou boutons latéraux dans le cadre • ⌘ Échap pour annuler", target.action.label))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(L("Annuler")) { stopListening() }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let c = conflict {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(L("« %@ » est déjà utilisée par %@.", c.trigger.displayName, c.owner.label))
                Button(L("Remplacer")) { resolveConflict(.replace) }
                    .keyboardShortcut(.defaultAction)
                if c.target.slot < profile.triggers(for: c.target.action).count {
                    Button(L("Échanger")) { resolveConflict(.swap) }
                }
                Button(L("Annuler")) { conflict = nil }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let message {
            Text(message)
                .padding(12)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 18)
                .task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    self.message = nil
                }
        }
    }

    private func startListening(_ target: ListenTarget) {
        stopListening()
        conflict = nil
        listening = target
        KeyboardMouseMapper.isCapturingKeyRebind = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            guard listening != nil else { return event }
            if event.type == .flagsChanged {
                if let flag = KeyboardMouseMapper.modifierFlag(for: event.keyCode),
                   event.modifierFlags.contains(flag), !event.modifierFlags.contains(.command) {
                    capture(.key(event.keyCode))
                }
                return event
            }
            if event.modifierFlags.contains(.command) {
                if event.keyCode == UInt16(kVK_Escape) { stopListening(); return nil }
                return event   // ⌘ shortcuts stay with macOS and can't be bound
            }
            capture(.key(event.keyCode))
            return nil
        }
    }

    private func stopListening() {
        KeyboardMouseMapper.isCapturingKeyRebind = false
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        listening = nil
    }

    private func capture(_ trigger: InputTrigger) {
        guard let target = listening else { return }
        stopListening()
        if let owner = profile.action(for: trigger), owner != target.action {
            conflict = PendingConflict(trigger: trigger, target: target, owner: owner)
            return
        }
        apply { $0.bind(trigger, to: target.action, slot: target.slot) }
    }

    private func resolveConflict(_ resolution: ControlProfile.ConflictResolution) {
        guard let c = conflict else { return }
        conflict = nil
        apply { $0.bind(c.trigger, to: c.target.action, slot: c.target.slot, resolution: resolution) }
    }

    // MARK: Mouse

    private func mouseBinding<T>(_ keyPath: WritableKeyPath<MouseSettings, T>) -> Binding<T> {
        Binding(get: { profile.mouse[keyPath: keyPath] },
                set: { v in apply(undoable: false) { $0.mouse[keyPath: keyPath] = v } })
    }

    private func stickBinding<T>(_ keyPath: WritableKeyPath<StickTuning, T>) -> Binding<T> {
        Binding(get: { profile.sticks[keyPath: keyPath] },
                set: { v in apply(undoable: false) { $0.sticks[keyPath: keyPath] = v } })
    }

    private var mouseSection: some View {
        Section {
            Picker(L("Mouvement de la souris"), selection: mouseBinding(\.moveTarget)) {
                Text("Caméra (stick droit)").tag(MouseMoveTarget.rightStick)
                Text("Déplacement (stick gauche)").tag(MouseMoveTarget.leftStick)
                Text("Pavé tactile (glisser sur l'image)").tag(MouseMoveTarget.touchpad)
                Text("Aucun").tag(MouseMoveTarget.none)
            }
            if profile.mouse.moveTarget == .leftStick || profile.mouse.moveTarget == .rightStick {
                Toggle(L("Verrouiller le curseur dans le jeu"), isOn: mouseBinding(\.captureCursor))
                Text(profile.mouse.captureCursor
                     ? L("Un clic sur l'image cache et verrouille le curseur. Appuyez sur ⌘ pour le libérer.")
                     : L("La souris pilote le stick quand elle passe sur l'image, sans cacher le curseur."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Souris")
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double, format: (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded())) %" }
    private static func factor(_ v: Double) -> String { String(format: "× %.2f", v) }

    private var mouseAdvancedSection: some View {
        Section {
            slider(L("Sensibilité"), mouseBinding(\.sensitivity), 0.1...5, step: 0.05, format: Self.factor)
            slider(L("Zone morte compensée"), mouseBinding(\.deadZone), 0...0.4, step: 0.01, format: Self.percent)
            slider(L("Accélération"), mouseBinding(\.acceleration), 1...3, step: 0.05, format: Self.factor)
            slider(L("Lissage"), mouseBinding(\.smoothing), 0...0.9, step: 0.05, format: Self.percent)
            Toggle(L("Inverser l'axe horizontal"), isOn: mouseBinding(\.invertX))
            Toggle(L("Inverser l'axe vertical"), isOn: mouseBinding(\.invertY))
        } header: {
            Text("Souris — réglages avancés")
        } footer: {
            Text("La zone morte compensée envoie tout de suite un petit mouvement du stick, pour franchir la zone morte du jeu. L'accélération rend les gestes rapides plus amples ; le lissage adoucit la caméra au prix d'un léger délai.")
        }
    }

    private var sticksSection: some View {
        Section {
            slider(L("Sensibilité du stick gauche"), stickBinding(\.leftSensitivity), 0.3...2, step: 0.05, format: Self.factor)
            slider(L("Sensibilité du stick droit"), stickBinding(\.rightSensitivity), 0.3...2, step: 0.05, format: Self.factor)
            slider(L("Zone morte du stick gauche"), stickBinding(\.leftDeadZone), 0...0.4, step: 0.01, format: Self.percent)
            slider(L("Zone morte du stick droit"), stickBinding(\.rightDeadZone), 0...0.4, step: 0.01, format: Self.percent)
            Picker(L("Courbe de réponse"), selection: stickBinding(\.curve)) {
                Text("Linéaire").tag(ResponseCurve.linear)
                Text("Douce (précision au centre)").tag(ResponseCurve.smooth)
                Text("Vive (réaction rapide)").tag(ResponseCurve.aggressive)
            }
            Toggle(L("Inverser l'axe vertical du stick gauche"), isOn: stickBinding(\.invertLeftY))
            Toggle(L("Inverser l'axe vertical du stick droit"), isOn: stickBinding(\.invertRightY))
            Toggle(L("Inverser l'axe horizontal du stick droit"), isOn: stickBinding(\.invertRightX))
            slider(L("Seuil d'activation des gâchettes"), stickBinding(\.triggerThreshold), 0...0.9, step: 0.05, format: Self.percent)
            slider(L("Pression de L2 / R2 au clavier"), stickBinding(\.keyTriggerPressure), 0.1...1, step: 0.05, format: Self.percent)
            slider(L("Amplitude des sticks au clavier"), stickBinding(\.keyStickAmount), 0.1...1, step: 0.05, format: Self.percent)
        } header: {
            Text("Sticks et gâchettes")
        } footer: {
            Text("Sensibilité, zones mortes, courbe, inversions et seuil s'appliquent aux manettes physiques et gardent leurs valeurs analogiques. Pression et amplitude règlent les touches du clavier (par exemple 50 % pour marcher).")
        }
    }

    private var detailedListSection: some View {
        Section {
            ForEach(PSAction.allCases) { action in
                actionRow(action)
            }
        } header: {
            Text("Toutes les associations")
        } footer: {
            Text("Chaque fonction accepte deux touches. Une touche ne pilote qu'une seule fonction : en cas de conflit, DualStream propose de remplacer ou d'échanger.")
        }
    }

    // MARK: Physical controller remap (unchanged behaviour)

    private var physicalRemapSection: some View {
        Section {
            ForEach(PSAction.remappableButtons) { physical in
                HStack(spacing: 12) {
                    PSButtonBadge(action: physical, highlighted: isPhysicallyPressed(physical))
                    Text(model == .xbox ? "\(model.buttonName(physical)) • \(physical.label)" : physical.label)
                        .frame(width: 210, alignment: .leading)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Picker("", selection: controllerBinding(for: physical)) {
                        Text("Désactivé").tag(PSActionDisabledID)
                        Divider()
                        ForEach(PSAction.allCases) { target in
                            Text("\(target.glyph)  \(target.label)").tag(target.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    if appState.settings.preferences.controllerMap[physical.rawValue] != nil {
                        Button {
                            appState.settings.preferences.controllerMap.removeValue(forKey: physical.rawValue)
                        } label: {
                            Image(systemName: "arrow.uturn.backward.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remettre ce bouton par défaut")
                    }
                }
            }
            HStack {
                Spacer()
                Button("Échanger ✕ et ○") {
                    var map = appState.settings.preferences.controllerMap
                    map["cross"] = "circle"
                    map["circle"] = "cross"
                    appState.settings.preferences.controllerMap = map
                }
                Button("Tout réinitialiser") {
                    appState.settings.preferences.controllerMap = [:]
                }
                .disabled(appState.settings.preferences.controllerMap.isEmpty)
            }
        } header: {
            Text("Boutons de la manette physique")
        } footer: {
            Text("Choisissez l'action envoyée à la PlayStation par chaque bouton de votre manette (PS5, PS4 ou Xbox). Le clavier et la manette fonctionnent en même temps.")
        }
    }

    private func controllerBinding(for physical: PSAction) -> Binding<String> {
        Binding(
            get: { appState.settings.preferences.controllerMap[physical.rawValue] ?? physical.rawValue },
            set: { newValue in
                if newValue == physical.rawValue {
                    appState.settings.preferences.controllerMap.removeValue(forKey: physical.rawValue)
                } else {
                    appState.settings.preferences.controllerMap[physical.rawValue] = newValue
                }
            }
        )
    }

    private func isPhysicallyPressed(_ action: PSAction) -> Bool { pressed.contains(action) }

    private var resetSection: some View {
        Section {
            HStack {
                Button(L("Réinitialiser ce profil")) { resetProfile() }
                Spacer()
                Button(L("Restaurer tous les profils…")) { confirmRestoreAll = true }
            }
        }
    }

    // MARK: Live state

    private func refreshLiveState() {
        // Nothing to read without a controller: skip the work (and keep the screen idle).
        guard !controllers.connectedGamepads.isEmpty else {
            if !pressed.isEmpty { pressed = [] }
            return
        }
        let state = appState.controllerManager.router.physicalSnapshot()
        var set = Set<PSAction>()
        for a in PSAction.allCases {
            if let b = a.button, state.buttons.contains(b) { set.insert(a) }
        }
        if state.l2Analog > 40 { set.insert(.l2) }
        if state.r2Analog > 40 { set.insert(.r2) }
        let t: Int16 = 16_000
        if state.leftStickX < -t { set.insert(.leftStickLeft) }
        if state.leftStickX > t { set.insert(.leftStickRight) }
        if state.leftStickY < -t { set.insert(.leftStickUp) }
        if state.leftStickY > t { set.insert(.leftStickDown) }
        if state.rightStickX < -t { set.insert(.rightStickLeft) }
        if state.rightStickX > t { set.insert(.rightStickRight) }
        if state.rightStickY < -t { set.insert(.rightStickUp) }
        if state.rightStickY > t { set.insert(.rightStickDown) }
        if set != pressed { pressed = set }
    }

    // MARK: Editing

    private func apply(undoable: Bool = true, _ change: (inout ControlProfile) -> Void) {
        var p = profile
        let before = p
        change(&p)
        guard p != before else { return }
        if undoable {
            undoStack.append(before)
            if undoStack.count > 50 { undoStack.removeFirst() }
        }
        appState.settings.preferences.activeControlProfile = p
    }

    private func undo() {
        guard let previous = undoStack.popLast() else { return }
        appState.settings.preferences.activeControlProfile = previous
    }

    private func resetAction(_ action: PSAction) {
        let original = profile.factoryReset(standardKeyMap: SettingsStore.defaultKeyMap)?.triggers(for: action) ?? []
        apply { p in
            p.unbind(action)
            for (slot, t) in original.enumerated() { p.bind(t, to: action, slot: slot) }
        }
    }

    private func newProfile() {
        let p = ControlProfile(name: uniqueName(L("Nouveau profil")), kind: .user)
        appState.settings.preferences.activeControlProfile = p
        renameText = p.name
        renaming = true
    }

    private func duplicateProfile() {
        var p = profile
        p.id = UUID()
        p.kind = .user
        p.name = uniqueName(L("%@ (copie)", profile.name))
        appState.settings.preferences.activeControlProfile = p
    }

    private func uniqueName(_ base: String) -> String {
        let names = Set(prefs.controlProfiles.map(\.name))
        guard names.contains(base) else { return base }
        var i = 2
        while names.contains("\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    private func rename() {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        apply(undoable: false) { $0.name = name }
    }

    private func deleteProfile() {
        guard profile.kind == .user else { return }
        let id = profile.id
        appState.settings.preferences.controlProfiles.removeAll { $0.id == id }
        appState.settings.preferences.activeControlProfileID = ControlProfile.standard(from: [:]).id
    }

    private func restoreAll() {
        let builtIns = ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap)
        var list = prefs.controlProfiles
        for b in builtIns {
            if let i = list.firstIndex(where: { $0.kind == b.kind }) { list[i] = b } else { list.append(b) }
        }
        appState.settings.preferences.controlProfiles = list
        undoStack.removeAll()
        message = L("Profils intégrés restaurés.")
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            var p = try ControlProfile.importing(Data(contentsOf: url))
            p.name = uniqueName(p.name)
            appState.settings.preferences.activeControlProfile = p
            message = L("Profil « %@ » importé.", p.name)
        } catch {
            message = L("Ce fichier n'est pas un profil DualStream.")
        }
    }

    private func exportProfile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(profile.name).dualstream-profile.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try profile.exportData().write(to: url, options: .atomic)
            message = L("Profil exporté.")
        } catch {
            message = L("Export impossible : %@", error.localizedDescription)
        }
    }
}

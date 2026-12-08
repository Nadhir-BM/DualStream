import SwiftUI
import AppKit
import Combine
import Carbon.HIToolbox
import DualStreamKit

/// Round/pill badge showing a PlayStation button.
struct PSButtonBadge: View {
    let action: PSAction
    var highlighted: Bool = false

    var body: some View {
        let tint: Color = action.tint.map { Color(red: $0.r, green: $0.g, blue: $0.b) } ?? .primary
        Text(action.glyph)
            .font(.system(size: action.glyph.count > 1 ? 12 : 16, weight: .bold, design: .rounded))
            .foregroundStyle(highlighted ? Color.white : tint)
            .frame(width: 38, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(highlighted ? Color.accentColor : Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(highlighted ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1)
            )
            .animation(.easeOut(duration: 0.08), value: highlighted)
    }
}

/// Key cap showing a keyboard key.
struct KeyCap: View {
    let text: String
    var listening: Bool = false

    var body: some View {
        Text(listening ? L("Appuyez sur une touche…") : text)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(minWidth: 54, minHeight: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(listening ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(listening ? Color.accentColor : Color.primary.opacity(0.2), lineWidth: 1)
            )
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
        case kVK_Control: return "ctrl"
        case kVK_Option: return "⌥"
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

/// "Touches" screen: remap the controller buttons and the keyboard keys, with live feedback.
struct ControlsMappingView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @State private var pressed: DSGamepadButtons = []
    @State private var l2Pressed = false
    @State private var r2Pressed = false
    @State private var listeningAction: PSAction?
    @State private var keyMonitor: Any?

    private let liveTimer = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            controllerSection
            keyboardSection
        }
        .formStyle(.grouped)
        .navigationTitle(L("Touches"))
        .onReceive(liveTimer) { _ in refreshLiveState() }
        .onDisappear { stopListening() }
    }

    // MARK: Controller

    private var controllerSection: some View {
        Section {
            if appState.controllerManager.connectedGamepads.isEmpty {
                Label("Branchez ou appairez une manette DualSense / DualShock pour tester les boutons.", systemImage: "gamecontroller")
                    .foregroundStyle(.secondary)
            } else {
                Label("Appuyez sur un bouton de la manette : il s'allume ici.", systemImage: "hand.tap")
                    .foregroundStyle(.secondary)
            }

            ForEach(PSAction.remappableButtons) { physical in
                HStack(spacing: 12) {
                    PSButtonBadge(action: physical, highlighted: isPhysicallyPressed(physical))
                    Text(physical.label)
                        .frame(width: 190, alignment: .leading)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.tertiary)
                    Picker("", selection: controllerBinding(for: physical)) {
                        Text("Désactivé").tag(PSActionDisabledID)
                        Divider()
                        ForEach(PSAction.allCases) { target in
                            Text("\(target.glyph)  \(target.label)").tag(target.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    if isRemapped(physical) {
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
            Text("Manette")
        } footer: {
            Text("Choisissez, pour chaque bouton de votre manette, l'action envoyée à la PlayStation. Les changements s'appliquent tout de suite, même en pleine partie.")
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

    private func isRemapped(_ physical: PSAction) -> Bool {
        appState.settings.preferences.controllerMap[physical.rawValue] != nil
    }

    private func isPhysicallyPressed(_ action: PSAction) -> Bool {
        switch action {
        case .l2: return l2Pressed
        case .r2: return r2Pressed
        default: return action.button.map { pressed.contains($0) } ?? false
        }
    }

    private func refreshLiveState() {
        let state = appState.controllerManager.router.physicalSnapshot()
        if state.buttons != pressed { pressed = state.buttons }
        let l2 = state.l2Analog > 40, r2 = state.r2Analog > 40
        if l2 != l2Pressed { l2Pressed = l2 }
        if r2 != r2Pressed { r2Pressed = r2 }
    }

    // MARK: Keyboard

    private var keyboardSection: some View {
        Section {
            ForEach(PSAction.allCases) { action in
                HStack(spacing: 12) {
                    PSButtonBadge(action: action)
                    Text(action.label)
                    Spacer()
                    Button {
                        if listeningAction == action { stopListening() } else { startListening(for: action) }
                    } label: {
                        KeyCap(text: keysLabel(for: action), listening: listeningAction == action)
                    }
                    .buttonStyle(.plain)
                    .help("Cliquez puis appuyez sur la touche à utiliser")
                    if !keys(for: action).isEmpty {
                        Button {
                            for code in keys(for: action) { appState.settings.preferences.keyMap.removeValue(forKey: code) }
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Retirer la touche")
                    }
                }
            }
            HStack {
                if listeningAction != nil {
                    Text("Appuyez sur une touche (⌘ + Échap pour annuler).")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Réinitialiser le clavier") {
                    stopListening()
                    appState.settings.preferences.keyMap = SettingsStore.defaultKeyMap
                }
            }
        } header: {
            Text("Clavier")
        } footer: {
            Text("Cliquez sur une touche affichée puis appuyez sur la nouvelle touche. ⌘ + Échap reste réservé pour quitter le plein écran du jeu.")
        }
    }

    private func keys(for action: PSAction) -> [UInt16] {
        appState.settings.preferences.keyMap
            .filter { $0.value == action.rawValue }
            .map(\.key)
            .sorted()
    }

    private func keysLabel(for action: PSAction) -> String {
        let names = keys(for: action).map(KeyNames.name(for:))
        return names.isEmpty ? "—" : names.joined(separator: " / ")
    }

    private func startListening(for action: PSAction) {
        stopListening()
        listeningAction = action
        KeyboardMouseMapper.isCapturingKeyRebind = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let target = listeningAction else { return event }
            if event.keyCode == UInt16(kVK_Escape) && event.modifierFlags.contains(.command) {
                stopListening()
                return nil
            }
            // Do not intercept system shortcuts such as ⌘Q / ⌘W / ⌘H.
            if event.modifierFlags.contains(.command) {
                return event
            }
            var map = appState.settings.preferences.keyMap
            // One key per action, and a key drives only one action.
            for (code, value) in map where value == target.rawValue { map.removeValue(forKey: code) }
            map[event.keyCode] = target.rawValue
            appState.settings.preferences.keyMap = map
            stopListening()
            return nil
        }
    }

    private func stopListening() {
        KeyboardMouseMapper.isCapturingKeyRebind = false
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        listeningAction = nil
    }
}

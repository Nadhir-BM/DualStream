import SwiftUI
import DualStreamKit

public struct ConsolePairingModal: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var hostAddress: String
    @State private var platform: DSConsolePlatform
    @State private var pinCode: String = ""
    @State private var consolePasscode: String = ""
    @State private var otherAccountID: String = ""
    @State private var showOtherAccount: Bool = false
    @State private var isPairing: Bool = false
    @State private var errorMessage: String? = nil
    @State private var pairedConsole: DSPairedConsole? = nil
    /// Opened from "Modifier l'ID PlayStation" on an already paired console.
    private let changingAccount: Bool

    public init(initialHost: String = "", initialPlatform: DSConsolePlatform = .ps5,
                initialAccountID: String = "", changingAccount: Bool = false) {
        _hostAddress = State(initialValue: initialHost)
        _platform = State(initialValue: initialPlatform)
        _otherAccountID = State(initialValue: initialAccountID)
        _showOtherAccount = State(initialValue: changingAccount || !initialAccountID.isEmpty)
        self.changingAccount = changingAccount
    }

    public var body: some View {
        if let paired = pairedConsole {
            pairingSuccessView(paired)
        } else {
            pairingFormView
        }
    }

    private func pairingSuccessView(_ paired: DSPairedConsole) -> some View {
        let card = appState.consoleCards.first {
            $0.pairedConsole?.serverMAC == paired.serverMAC && $0.hasReachableHost
        }
        return VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text(L("%@ est associée !", paired.serverNickname))
                .font(.title3.weight(.semibold))
            Text("Vous n'aurez plus besoin du code PIN pour cette console.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Button("Plus tard") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let card {
                    Button {
                        appState.play(card)
                        openWindow(id: "stream")
                        dismiss()
                    } label: {
                        Label("Jouer maintenant", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private var pairingFormView: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(changingAccount ? L("Modifier l'ID PlayStation") : L("Associer une console PlayStation"))
                        .font(.title3.weight(.semibold))
                    Text("Sur votre console : Paramètres → Système → Lecture à distance → Associer un périphérique.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if changingAccount {
                Label("L'ID est enregistré dans l'association elle-même : corrigez-le ci-dessous puis entrez un nouveau code PIN affiché par la console, sur le profil de ce compte. L'ancienne association est remplacée.",
                      systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Form {
                TextField("Adresse IP de la console", text: $hostAddress, prompt: Text("ex. 192.168.1.42 (vide : tout le réseau local)"))
                Picker("Modèle de console", selection: $platform) {
                    Text("PlayStation 5").tag(DSConsolePlatform.ps5)
                    Text("PlayStation 4").tag(DSConsolePlatform.ps4Modern)
                    Text("PlayStation 4 (ancien système 7.x)").tag(DSConsolePlatform.ps4Legacy9)
                }
                TextField("Code PIN à 8 chiffres", text: $pinCode, prompt: Text("12345678"))
                    .font(.system(.body, design: .monospaced))
                SecureField("Code d'accès profil (optionnel)", text: $consolePasscode, prompt: Text("4 chiffres si activé sur le profil"))
                Section {
                    DisclosureGroup("Autre compte PSN", isExpanded: $showOtherAccount) {
                        TextField("Account ID du profil de la console", text: $otherAccountID,
                                  prompt: Text("User ID numérique ou Account ID Base64"))
                            .font(.system(.body, design: .monospaced))
                        Text("À remplir seulement si le profil qui affiche le code PIN sur la console n'est pas votre compte PSN connecté dans DualStream.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            if appState.settings.activeAccountIDBytes == nil && otherAccountIDBytes == nil {
                Label("DualStream n'a pas encore votre Account ID PSN. Connectez d'abord votre compte dans l'onglet « Compte PSN ».", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack {
                Button("Annuler") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    startPairing()
                } label: {
                    if isPairing {
                        ProgressView().controlSize(.small).padding(.horizontal, 12)
                    } else {
                        Text("Associer la console")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isPairing || pinCode.filter(\.isNumber).count != 8
                          || (appState.settings.activeAccountIDBytes == nil && otherAccountIDBytes == nil)
                          || (!otherAccountIDTrimmed.isEmpty && otherAccountIDBytes == nil))
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private var otherAccountIDTrimmed: String {
        otherAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Account ID typed in "Autre compte PSN": numeric user ID or 8-byte Base64.
    private var otherAccountIDBytes: Data? {
        let trimmed = otherAccountIDTrimmed
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isNumber),
           let b64 = DSPSNCloudService.encodeAccountIDBase64(fromDecimalUserID: trimmed),
           let data = Data(base64Encoded: b64), data.count == 8 {
            return data
        }
        if let data = Data(base64Encoded: trimmed), data.count == 8 { return data }
        return nil
    }

    private func startPairing() {
        isPairing = true
        errorMessage = nil
        Task {
            do {
                let paired = try await appState.pairConsole(
                    hostAddress: hostAddress,
                    platform: platform,
                    pinCodeString: pinCode,
                    consolePasscode: consolePasscode,
                    accountIDOverride: otherAccountIDBytes
                )
                await MainActor.run {
                    appState.settings.rememberPairingAccount(mac: paired.serverMAC,
                                                             typedID: otherAccountIDBytes == nil ? nil : otherAccountIDTrimmed)
                    isPairing = false
                    pairedConsole = paired
                }
            } catch {
                await MainActor.run {
                    isPairing = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

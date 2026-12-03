import SwiftUI
import DualStreamKit

public struct ConsolePairingModal: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var hostAddress: String
    @State private var platform: DSConsolePlatform
    @State private var pinCode: String = ""
    @State private var consolePasscode: String = ""
    @State private var isPairing: Bool = false
    @State private var errorMessage: String? = nil

    public init(initialHost: String = "", initialPlatform: DSConsolePlatform = .ps5) {
        _hostAddress = State(initialValue: initialHost)
        _platform = State(initialValue: initialPlatform)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Associer une console PlayStation")
                        .font(.title3.weight(.semibold))
                    Text("Sur votre console : Paramètres → Système → Lecture à distance → Associer un périphérique.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Form {
                TextField("Adresse IP de la console", text: $hostAddress, prompt: Text("ex. 192.168.1.42 (vide = broadcast LAN)"))
                Picker("Modèle de console", selection: $platform) {
                    Text("PlayStation 5").tag(DSConsolePlatform.ps5)
                    Text("PlayStation 4 (Firmware 8.0+)").tag(DSConsolePlatform.ps4Modern)
                    Text("PlayStation 4 (Firmware 7.0)").tag(DSConsolePlatform.ps4Legacy9)
                }
                TextField("Code PIN à 8 chiffres", text: $pinCode, prompt: Text("12345678"))
                    .font(.system(.body, design: .monospaced))
                SecureField("Code d'accès profil (optionnel)", text: $consolePasscode, prompt: Text("4 chiffres si activé sur le profil"))
            }
            .formStyle(.grouped)

            if appState.settings.activeAccountIDBytes == nil {
                Label("Aucun Account ID PSN détecté. Connectez d'abord votre compte PSN dans l'onglet « Compte PSN ».", systemImage: "exclamationmark.triangle.fill")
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
                .disabled(isPairing || pinCode.filter(\.isNumber).count != 8 || appState.settings.activeAccountIDBytes == nil)
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private func startPairing() {
        isPairing = true
        errorMessage = nil
        Task {
            do {
                _ = try await appState.pairConsole(
                    hostAddress: hostAddress,
                    platform: platform,
                    pinCodeString: pinCode,
                    consolePasscode: consolePasscode
                )
                await MainActor.run {
                    isPairing = false
                    dismiss()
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

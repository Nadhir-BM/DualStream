import SwiftUI
import AppKit
import DualStreamKit

public struct PSNAuthModal: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var redirectInput: String = ""
    @State private var manualDecimalID: String = ""
    @State private var isExchanging: Bool = false
    @State private var errorMessage: String? = nil

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connexion PlayStation Network")
                        .font(.title3.weight(.semibold))
                    Text("Permet d'obtenir automatiquement votre identifiant PSN (8 octets) pour l'association PIN.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox("Méthode 1 — Connexion OAuth2 officielle (Recommandé)") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("1. Cliquez sur le bouton ci-dessous pour ouvrir la page de connexion Sony dans votre navigateur.\n2. Après connexion, copiez l'URL de la page blanche « redirect » (contenant ?code=...) et collez-la ci-dessous.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    Button {
                        NSWorkspace.shared.open(DSPSNCloudService.buildLoginURL())
                    } label: {
                        Label("Ouvrir la connexion PSN dans Safari", systemImage: "safari.fill")
                    }
                    .buttonStyle(.bordered)

                    TextField("Collez l'URL de redirection ou le code ici", text: $redirectInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    HStack {
                        Spacer()
                        Button {
                            exchangeCode()
                        } label: {
                            if isExchanging {
                                ProgressView().controlSize(.small).padding(.horizontal, 12)
                            } else {
                                Text("Valider le code PSN")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isExchanging || redirectInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(8)
            }

            GroupBox("Méthode 2 — Identifiant numérique PSN direct") {
                HStack(spacing: 10) {
                    TextField("User ID numérique (ou Base64 8 octets)", text: $manualDecimalID)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Button("Enregistrer") {
                        applyManualID()
                    }
                    .disabled(manualDecimalID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(8)
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Fermer") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private func exchangeCode() {
        guard let code = DSPSNCloudService.extractAuthorizationCode(from: redirectInput) else {
            errorMessage = "Impossible d'extraire le paramètre « code » de cette URL."
            return
        }
        isExchanging = true
        errorMessage = nil

        Task {
            do {
                let creds = try await DSPSNCloudService.exchangeAuthorizationCode(code)
                await MainActor.run {
                    appState.settings.preferences.psnCredentials = creds
                    appState.telemetryLogger.info("Compte PSN connecté (Account ID prêt)", subsystem: "PSN")
                    appState.refreshPSNCloudConsoles()
                    isExchanging = false
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isExchanging = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func applyManualID() {
        let trimmed = manualDecimalID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let decoded = Data(base64Encoded: trimmed), decoded.count == 8 {
            appState.settings.preferences.manualPSNAccountIDBase64 = trimmed
            dismiss()
            return
        }
        if let b64 = DSPSNCloudService.encodeAccountIDBase64(fromDecimalUserID: trimmed) {
            appState.settings.preferences.manualPSNAccountIDBase64 = b64
            dismiss()
            return
        }
        errorMessage = "Format invalide. Entrez un User ID numérique 64 bits ou un Account ID Base64 de 8 octets."
    }
}

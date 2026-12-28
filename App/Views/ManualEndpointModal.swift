import SwiftUI
import DualStreamKit

public struct ManualEndpointModal: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var hostAddress: String = ""
    @State private var displayName: String
    @State private var selectedPairedMAC: Data?

    public init(initialName: String = "", initialPairedMAC: Data? = nil) {
        _displayName = State(initialValue: initialName)
        _selectedPairedMAC = State(initialValue: initialPairedMAC)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ajouter une console par son adresse")
                        .font(.title3.weight(.semibold))
                    Text("Pour une console qui est sur un autre réseau, derrière un VPN, ou qui a une adresse IP fixe.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Form {
                TextField("Adresse IP ou nom d'hôte", text: $hostAddress, prompt: Text("192.168.1.50"))
                TextField("Nom affiché (optionnel)", text: $displayName, prompt: Text("PS5 Salon"))

                if !appState.settings.preferences.pairedConsoles.isEmpty {
                    Picker("Console associée", selection: $selectedPairedMAC) {
                        Text("Aucune pour le moment").tag(Data?.none)
                        ForEach(appState.settings.preferences.pairedConsoles) { console in
                            Text("\(console.serverNickname) (\(console.macAddressHex))")
                                .tag(Data?.some(console.serverMAC))
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Annuler") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Ajouter") {
                    let cleanHost = SettingsStore.sanitizeHostInput(hostAddress)
                    let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    appState.addManualEndpoint(
                        address: cleanHost,
                        name: cleanName.isEmpty ? nil : cleanName,
                        mac: selectedPairedMAC
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(SettingsStore.sanitizeHostInput(hostAddress).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}

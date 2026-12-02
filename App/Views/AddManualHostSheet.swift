import SwiftUI
import ChiakiCore

public struct AddManualHostSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var hostAddress = ""
    @State private var selectedConsoleID: String = ""

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Ajouter un hôte manuel")
                .font(.title2.bold())

            Form {
                TextField("Adresse IP ou nom d'hôte", text: $hostAddress)
                Picker("Console enregistrée associée :", selection: $selectedConsoleID) {
                    Text("Aucune (Enregistrer plus tard)").tag("")
                    ForEach(appState.settingsStore.data.registeredConsoles) { console in
                        Text("\(console.serverNickname) (\(console.target.displayName))")
                            .tag(console.serverMACString)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Annuler") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Ajouter") {
                    let mac = appState.settingsStore.data.registeredConsoles
                        .first(where: { $0.serverMACString == selectedConsoleID })?.serverMAC
                    appState.settingsStore.addManualHost(hostAddress, registeredMAC: mac)
                    appState.syncDiscoveryManualHosts()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

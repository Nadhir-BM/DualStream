import SwiftUI
import ChiakiCore

public struct RegisterConsoleSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var host: String
    @State private var target: ChiakiConsoleTarget
    @State private var psnID: String = ""
    @State private var pin: String = ""
    @State private var consolePin: String = ""
    @State private var isRegistering = false
    @State private var logs: [String] = []
    @State private var resultMessage: String?
    @State private var succeeded = false
    @State private var showPSNLogin = false

    public init(initialHost: String = "", initialTarget: ChiakiConsoleTarget = .ps5_1) {
        _host = State(initialValue: initialHost)
        _target = State(initialValue: initialTarget)
    }

    private var isLegacyPS4: Bool {
        target == .ps4_8
    }

    private var canSubmit: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !psnID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        pin.count == 8 && pin.allSatisfy(\.isNumber) &&
        (consolePin.isEmpty || (consolePin.count == 4 && consolePin.allSatisfy(\.isNumber))) &&
        !isRegistering
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Enregistrer une console")
                .font(.title2.bold())

            Form {
                TextField("Adresse IP (ou 255.255.255.255)", text: $host)

                Picker("Console :", selection: $target) {
                    Text("PS5").tag(ChiakiConsoleTarget.ps5_1)
                    Text("PS4 (>= 8.0)").tag(ChiakiConsoleTarget.ps4_10)
                    Text("PS4 (7.0 – 7.99)").tag(ChiakiConsoleTarget.ps4_9)
                    Text("PS4 (< 7.0)").tag(ChiakiConsoleTarget.ps4_8)
                }

                if isLegacyPS4 {
                    TextField("PSN Online-ID (sensible à la casse)", text: $psnID)
                } else {
                    HStack {
                        TextField("PSN Account-ID (Base64, 8 octets)", text: $psnID)
                        Button("PSN Login") {
                            showPSNLogin = true
                        }
                    }
                }

                TextField("Code PIN Remote Play (8 chiffres)", text: $pin)
                TextField("Code PIN de session console (4 chiffres, optionnel)", text: $consolePin)
            }
            .formStyle(.grouped)

            if !logs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Journal d'enregistrement")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(height: 140)
                    .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if let resultMessage {
                Label(resultMessage, systemImage: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(succeeded ? .green : .red)
                    .font(.callout)
            }

            HStack {
                Button("Fermer") {
                    if isRegistering {
                        appState.registrationService.cancel()
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if isRegistering {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 8)
                }

                Button("Enregistrer") {
                    startRegistration()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear {
            if psnID.isEmpty, let savedID = appState.settingsStore.data.psnTokens?.accountIDBase64 {
                psnID = savedID
            }
        }
        .sheet(isPresented: $showPSNLogin) {
            PSNLoginSheet { accountID in
                psnID = accountID
            }
            .environmentObject(appState)
        }
    }

    private func startRegistration() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinVal = UInt32(pin) ?? 0
        let cpinVal = UInt32(consolePin) ?? 0
        logs.removeAll()
        resultMessage = nil
        succeeded = false
        isRegistering = true

        let req = ChiakiRegistrationService.Request(
            host: trimmedHost,
            target: target,
            broadcast: trimmedHost == "255.255.255.255",
            psnID: psnID.trimmingCharacters(in: .whitespacesAndNewlines),
            pin: pinVal,
            consolePin: cpinVal
        )

        appState.registrationService.register(
            request: req,
            logMask: appState.settingsStore.logLevelMask,
            onLog: { level, msg in
                Task { @MainActor in
                    logs.append("[\(level.symbol)] \(msg)")
                }
            },
            completion: { result in
                Task { @MainActor in
                    isRegistering = false
                    switch result {
                    case .success(let console):
                        appState.settingsStore.upsertRegisteredConsole(console)
                        if !trimmedHost.isEmpty && trimmedHost != "255.255.255.255" {
                            appState.settingsStore.addManualHost(trimmedHost, registeredMAC: console.serverMAC)
                            appState.syncDiscoveryManualHosts()
                        }
                        succeeded = true
                        resultMessage = "Console « \(console.serverNickname) » enregistrée avec succès !"
                    case .failure(let error):
                        succeeded = false
                        resultMessage = error.localizedDescription
                    }
                }
            }
        )
    }
}

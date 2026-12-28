import SwiftUI
import AppKit
import WebKit
import DualStreamKit

/// Embedded Sony sign-in page. Intercepts the OAuth redirect so the user never has to copy/paste a URL.
struct PSNLoginWebView: NSViewRepresentable {
    enum Service { case remotePlay, social }
    var service: Service = .remotePlay
    let onCode: (String) -> Void
    /// Sony sent the user back without a sign-in code.
    var onRefused: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator(redirect: service == .social ? DSPSNSocialService.redirectURI : DSPSNCloudService.redirectURI,
                    onCode: onCode, onRefused: onRefused)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        var request = URLRequest(url: PSNLoginWebView.loginURL(for: service))
        request.setValue(LocalizationTable.code == "fr" ? "fr-FR,fr;q=0.9" : "en-US,en;q=0.9",
                         forHTTPHeaderField: "Accept-Language")
        view.load(request)
        return view
    }

    /// Sony's sign-in page in the language chosen in DualStream.
    static func loginURL(for service: Service = .remotePlay) -> URL {
        let locale = LocalizationTable.code == "fr" ? "fr_FR" : "en_US"
        return service == .social ? DSPSNSocialService.buildLoginURL(locale: locale) : DSPSNCloudService.buildLoginURL(locale: locale)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let redirect: String
        let onCode: (String) -> Void
        let onRefused: () -> Void
        private var delivered = false

        init(redirect: String, onCode: @escaping (String) -> Void, onRefused: @escaping () -> Void) {
            self.redirect = redirect
            self.onCode = onCode
            self.onRefused = onRefused
        }

        private func captureIfRedirect(_ url: URL?) -> Bool {
            guard !delivered, let url,
                  url.absoluteString.hasPrefix(redirect) else { return false }
            guard let code = DSPSNCloudService.extractAuthorizationCode(from: url.absoluteString) else {
                // The mobile app's address opens nothing on a Mac: stop there and say so.
                guard redirect == DSPSNSocialService.redirectURI else { return false }
                delivered = true
                DispatchQueue.main.async { self.onRefused() }
                return true
            }
            delivered = true
            DispatchQueue.main.async { self.onCode(code) }
            return true
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(captureIfRedirect(navigationAction.request.url) ? .cancel : .allow)
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            if captureIfRedirect(webView.url) { webView.stopLoading() }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            _ = captureIfRedirect(webView.url)
        }
    }
}

public struct PSNAuthModal: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var redirectInput: String = ""
    @State private var manualDecimalID: String = ""
    @State private var isExchanging: Bool = false
    @State private var errorMessage: String? = nil
    @State private var showEmbeddedLogin: Bool = false
    @State private var showOtherMethods: Bool = false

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
                    Text("À faire une seule fois, pour associer vos consoles.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if showEmbeddedLogin {
                ZStack {
                    PSNLoginWebView { code in
                        showEmbeddedLogin = false
                        exchange(code: code)
                    }
                    .frame(height: 520)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            } else if isExchanging {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Connexion à votre compte…")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                Button {
                    errorMessage = nil
                    showEmbeddedLogin = true
                } label: {
                    Label("Se connecter avec PlayStation", systemImage: "person.crop.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            DisclosureGroup("Autres méthodes de connexion", isExpanded: $showOtherMethods) {
            VStack(alignment: .leading, spacing: 12) {
            GroupBox("Via le navigateur (copier-coller)") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("1. Ouvrez la page de connexion Sony dans votre navigateur.\n2. Après connexion, copiez l'adresse de la page « redirect » (contenant ?code=...) et collez-la ci-dessous.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    Button {
                        NSWorkspace.shared.open(PSNLoginWebView.loginURL())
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

            GroupBox("Identifiant PSN numérique") {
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
            }
            .padding(.top, 6)
            }
            .font(.callout)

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
        .frame(width: 560)
    }

    private func exchangeCode() {
        guard let code = DSPSNCloudService.extractAuthorizationCode(from: redirectInput) else {
            errorMessage = L("Il manque le « code » dans cette adresse. Copiez l'adresse complète de la page « redirect ».")
            return
        }
        exchange(code: code)
    }

    private func exchange(code: String) {
        isExchanging = true
        errorMessage = nil

        Task {
            do {
                let creds = try await DSPSNCloudService.exchangeAuthorizationCode(code)
                await MainActor.run {
                    appState.settings.preferences.psnCredentials = creds
                    appState.settings.preferences.psnProfile = nil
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
        errorMessage = L("Cet identifiant n'est pas valide. Entrez un User ID numérique (64 bits) ou un Account ID en Base64 (8 octets).")
    }
}

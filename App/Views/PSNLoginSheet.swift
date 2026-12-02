import SwiftUI
import WebKit
import AppKit
import ChiakiCore

public struct PSNLoginSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public var onAccountIDResolved: ((String) -> Void)?

    @State private var loginURL: URL?
    @State private var pastedRedirectURL = ""
    @State private var isExchanging = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var useManualFallback = false

    public init(onAccountIDResolved: ((String) -> Void)? = nil) {
        self.onAccountIDResolved = onAccountIDResolved
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Connexion PlayStation Network")
                    .font(.title2.bold())
                Spacer()
                Picker("", selection: $useManualFallback) {
                    Text("Navigateur intégré").tag(false)
                    Text("Navigateur externe").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }

            if useManualFallback {
                VStack(alignment: .leading, spacing: 12) {
                    Text("1. Ouvrez la page de connexion PSN dans Safari, connectez-vous jusqu'à voir « redirect » dans la barre d'adresse.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Ouvrir dans le navigateur") {
                            if let url = loginURL {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Copier le lien") {
                            if let url = loginURL {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("2. Collez l'URL complète de redirection obtenue ci-dessous :")
                        .foregroundStyle(.secondary)
                    TextField("https://remoteplay.dl.playstation.net/remoteplay/redirect?code=...", text: $pastedRedirectURL)
                        .textFieldStyle(.roundedBorder)

                    Button("Valider la redirection") {
                        handleRedirectURL(pastedRedirectURL)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pastedRedirectURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isExchanging)
                }
                .padding(.vertical, 8)
            } else if let url = loginURL {
                PSNWebView(url: url) { redirectedURL in
                    handleRedirectURL(redirectedURL.absoluteString)
                }
                .frame(height: 520)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))
            }

            if isExchanging {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Échange du jeton OAuth2 PSN en cours...")
                }
            }

            if let statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }

            HStack {
                if appState.settingsStore.data.psnTokens != nil {
                    Button("Déconnecter PSN", role: .destructive) {
                        appState.settingsStore.data.psnTokens = nil
                        appState.refreshPSNConsolesIfLoggedIn()
                    }
                }
                Spacer()
                Button("Fermer") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear {
            loginURL = appState.psnAuthService.buildLoginURL()
        }
    }

    private func handleRedirectURL(_ rawURL: String) {
        guard !isExchanging else { return }
        guard let code = appState.psnAuthService.extractRedirectCode(from: rawURL) else {
            errorMessage = "URL de redirection invalide. Elle doit commencer par \(PSNAuthService.redirectURLString)."
            return
        }

        errorMessage = nil
        statusMessage = nil
        isExchanging = true

        Task {
            do {
                let tokens = try await appState.psnAuthService.exchangeAuthorizationCode(code)
                appState.settingsStore.data.psnTokens = tokens
                appState.refreshPSNConsolesIfLoggedIn()
                if let accountID = tokens.accountIDBase64 {
                    onAccountIDResolved?(accountID)
                }
                statusMessage = "Connecté à PSN ! Account-ID : \(tokens.accountIDBase64 ?? "OK")"
                isExchanging = false
            } catch {
                errorMessage = error.localizedDescription
                isExchanging = false
            }
        }
    }
}

private struct PSNWebView: NSViewRepresentable {
    let url: URL
    let onRedirect: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onRedirect: onRedirect)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onRedirect: (URL) -> Void
        private var handled = false

        init(onRedirect: @escaping (URL) -> Void) {
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if !handled, let targetURL = navigationAction.request.url,
               targetURL.absoluteString.hasPrefix(PSNAuthService.redirectURLString) {
                handled = true
                decisionHandler(.cancel)
                onRedirect(targetURL)
                return
            }
            decisionHandler(.allow)
        }
    }
}

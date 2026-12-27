import Foundation
import DualStreamKit

/// A game that stopped because of the network, being taken up again.
struct Reconnection {
    static let silence: TimeInterval = 5
    static let limit: TimeInterval = 60

    /// The console as it was reached: a cut network must not change the way to it.
    var card: ConsoleCardModel
    var isDirect: Bool
    var microphoneWasOn: Bool
    var attemptFailed = false
    var task: Task<Void, Never>?

    /// After a game that was running. What the console decided itself (rest mode, stream closed, another player) is
    /// respected. Through PSN a closed control channel is such a decision too, and connecting again would wake the console.
    static func follows(_ reason: DSSessionTerminationReason, isDirect: Bool) -> Bool {
        switch reason {
        case .streamTransportDisconnected, .networkFailure: return true
        case .controlChannelFailed: return isDirect
        default: return false
        }
    }

    /// Trying again cannot help.
    static func isFinal(_ reason: DSSessionTerminationReason) -> Bool {
        switch reason {
        case .pairingFailed, .protocolVersionMismatch, .consoleEnteredSleep, .userStopped: return true
        default: return false
        }
    }
}

extension AppState {
    /// Twice a second during a game. Nothing says that the network is gone: the console just goes silent.
    func checkSilence(of session: DSRemotePlaySession) {
        guard isStreaming, settings.preferences.autoReconnect, let silence = session.secondsWithoutData, silence >= Reconnection.silence else { return }
        startReconnection(after: .streamTransportDisconnected, detail: "aucune donnée depuis \(Int(silence)) s")
    }

    /// False when this end of the game has to stay one.
    @discardableResult
    func startReconnection(after reason: DSSessionTerminationReason, detail: String?) -> Bool {
        guard isStreaming, reconnection == nil, !standbySessionRunning, settings.preferences.autoReconnect,
              var card = streamCard?.card, let isDirect = streamCard?.isDirect, Reconnection.follows(reason, isDirect: isDirect) else { return false }
        telemetryLogger.warning("Connexion perdue (\(detail ?? reason.localizedSummary)) : reconnexion", subsystem: "Session")
        // The game's picture settings are applied again from this.
        card.runningAppTitle = currentGame?.name
        card.runningAppTitleID = currentGame?.titleID
        reconnection = Reconnection(card: card, isDirect: isDirect, microphoneWasOn: isMicEnabled)
        stepOfReconnection { disconnect(enterStandby: false) }
        showReconnecting()
        reconnection?.task = Task { [weak self] in await self?.reconnect(card, isDirect: isDirect) }
        return true
    }

    /// `disconnect` from anywhere else is the user's wish and ends the reconnection.
    private func stepOfReconnection(_ step: () -> Void) {
        isReconnectionStep = true
        step()
        isReconnectionStep = false
    }

    private func showReconnecting() {
        isConnecting = true // keeps the game window open
        statusMessage = L("Connexion perdue. Reconnexion à %@…", activeConsoleName)
    }

    func cancelReconnection() {
        reconnection?.task?.cancel()
        reconnection = nil
    }

    /// An attempt has ended: the console may still hold the previous session, or the network is not back.
    func reconnectionAttemptFailed(_ text: String) {
        telemetryLogger.info("Reconnexion : essai manqué (\(text))", subsystem: "Session")
        stepOfReconnection { disconnect(enterStandby: false) }
        showReconnecting()
        reconnection?.attemptFailed = true
    }

    private func giveUpReconnection(_ message: String) {
        cancelReconnection()
        disconnect(enterStandby: false)
        lastError = message
        statusMessage = message
    }

    private func reconnect(_ card: ConsoleCardModel, isDirect: Bool) async {
        let deadline = Date().addingTimeInterval(Reconnection.limit)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            guard isOnline else { continue }
            if isDirect, Self.isPrivateIPv4(card.hostAddress) {
                // Asked first: a console that went to sleep meanwhile is left alone.
                let state = await Self.probe([card.hostAddress], isPS5: card.isPS5).first?.state
                guard !Task.isCancelled else { return }
                if state == .standby { return giveUpReconnection(L("La console s'est mise en mode repos")) }
                guard state == .ready else { continue }
            }
            reconnection?.attemptFailed = false
            stepOfReconnection {
                if isDirect, let paired = card.pairedConsole { connectDirectly(to: card, paired: paired) } else { connectOverInternet(card) }
            }
            // The console refused at once (no account, no address): the reason is already shown.
            guard isConnecting else { return cancelReconnection() }
            showReconnecting()
            var waited = 0.0
            while waited < 25, reconnection?.attemptFailed == false {
                try? await Task.sleep(nanoseconds: 200_000_000)
                // Ended by the stream being back, or by the user.
                guard !Task.isCancelled else { return }
                guard isConnecting else { return cancelReconnection() }
                if !showPasscodePrompt { waited += 0.2 }
            }
            if reconnection?.attemptFailed == false { reconnectionAttemptFailed("sans réponse") }
        }
        giveUpReconnection(L("Connexion perdue : %@ ne répond plus. Vérifiez le réseau, puis relancez la partie.", card.title))
    }
}

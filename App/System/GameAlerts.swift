import Foundation
@preconcurrency import GameController
import UserNotifications
import DualStreamKit

// MARK: - Controller battery

/// Says once that a controller is nearly empty, and again only after it has been charged.
struct ControllerBatteryWatch {
    static let low = 20
    private var warned = Set<ObjectIdentifier>()

    /// Charge to announce, nil when there is nothing new to say.
    mutating func observe(_ pads: [(id: ObjectIdentifier, percent: Int, isCharging: Bool)]) -> Int? {
        for pad in pads where pad.isCharging || pad.percent > Self.low + 10 { warned.remove(pad.id) }
        let new = pads.filter { !$0.isCharging && $0.percent <= Self.low && !warned.contains($0.id) }
        new.forEach { warned.insert($0.id) }
        return new.map(\.percent).min()
    }
}

extension AppState {
    func resetControllerBatteryWatch() {
        controllerBattery = ControllerBatteryWatch()
        nextControllerCheck = Date(timeIntervalSinceNow: 6) // after the first messages of the stream
    }

    /// Every half minute during a game.
    func checkControllerBattery(now: Date = Date()) {
        guard isStreaming, now >= nextControllerCheck else { return }
        nextControllerCheck = now.addingTimeInterval(30)
        let pads = controllerManager.connectedGamepads.compactMap { pad -> (id: ObjectIdentifier, percent: Int, isCharging: Bool)? in
            // Without a known state, the level reads 0 and means nothing.
            guard let battery = pad.controller.battery, battery.batteryState != .unknown else { return nil }
            return (pad.id, Int((battery.batteryLevel * 100).rounded()), battery.batteryState != .discharging)
        }
        guard let percent = controllerBattery.observe(pads) else { return }
        showStreamNotice(L("Manette bientôt déchargée : %ld %%", percent), systemImage: "battery.25", seconds: 5)
    }
}

// MARK: - Friends who start playing

/// Finds the chosen friends who have just started a game.
struct FriendGameWatch {
    /// The same friend back in the same game this soon (console restarted, unstable network) is not news.
    static let quiet: TimeInterval = 600
    private var playing: [String: String?] = [:]
    private var announced: [String: (game: String, at: Date)] = [:]
    private var readAt: Date?

    mutating func observe(_ friends: [DSPSNFriend], now: Date = Date()) -> [DSPSNFriend] {
        // First reading, or the Mac was asleep: what was already going on is not announced.
        let isFresh = readAt.map { now.timeIntervalSince($0) < 300 } ?? false
        readAt = now
        let before = isFresh ? playing : [:]
        playing = [:]
        return friends.filter { friend in
            let game = friend.isOnline ? friend.game.flatMap { $0.isEmpty ? nil : $0 } : nil
            playing[friend.id] = .some(game)
            guard let game, let last = before[friend.id], last == nil else { return false }
            if let old = announced[friend.id], old.game == game, now.timeIntervalSince(old.at) < Self.quiet { return false }
            announced[friend.id] = (game, now)
            return true
        }
    }
}

/// Reads the chosen friends once a minute while the app is open, even without its window.
@MainActor
final class FriendAlerts {
    static let shared = FriendAlerts()
    static let notificationPrefix = "dualstream.friend."
    private var loop: Task<Void, Never>?
    private var watch = FriendGameWatch()

    func start(_ app: AppState) {
        guard loop == nil else { return }
        loop = Task { [weak app] in
            while !Task.isCancelled {
                guard let app else { return }
                await self.check(app)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func check(_ app: AppState) async {
        let ids = app.settings.preferences.friendAlertIDs
        guard !ids.isEmpty, app.social.isSignedIn, let friends = await app.social.presences(ofFriends: ids) else { return }
        for friend in watch.observe(friends) { announce(friend, in: app) }
    }

    private func announce(_ friend: DSPSNFriend, in app: AppState) {
        let text = L("%@ joue à %@", friend.onlineID, friend.game ?? "")
        if app.isStreaming { return app.showStreamNotice(text, systemImage: "gamecontroller.fill", seconds: 5) }
        // Outside an app (tests), macOS refuses notifications with an exception.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = text
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notificationPrefix + friend.id, content: content, trigger: nil))
    }
}

extension AppState {
    func isWatchingFriend(_ id: String) -> Bool { settings.preferences.friendAlertIDs.contains(id) }

    func toggleFriendAlert(_ id: String) {
        if isWatchingFriend(id) { settings.preferences.friendAlertIDs.remove(id); return }
        settings.preferences.friendAlertIDs.insert(id)
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            guard !granted else { return }
            Task { @MainActor in
                self?.lastError = L("macOS bloque les notifications de DualStream. Autorisez-les dans Réglages Système › Notifications.")
            }
        }
    }
}

// MARK: - Picture settings of the running game

/// The user's own choice, kept while a game has its settings.
struct PictureBeforeGame: Codable, Equatable, Sendable {
    var choice: String
    var gameID: String?
    /// Choice made for the game: if the settings no longer match it, the user has changed them.
    var applied: String
}

extension PictureGame {
    /// The game the console reports, in any language and edition.
    static func matching(_ game: RunningGame) -> PictureGame? {
        if let id = game.titleID?.uppercased(), let known = all.first(where: { id.hasPrefix($0.id) }) { return known }
        let name = " " + GameProfileMatcher.normalize(game.name) + " "
        let names: [(String, String)] = [("PPSA01547", "grand theft auto vi"), ("PPSA01547", "gta vi"), ("PPSA01649", "call of duty"), ("CUSA09209", "sims 4")]
        return names.first { name.contains(" \($0.1) ") }.flatMap { match in all.first { $0.id == match.0 } }
    }
}

extension SettingsStore {
    /// Applies the settings of a known game. Settings made by hand are never replaced. True if something changed.
    @discardableResult
    func applyGamePicture(_ game: PictureGame) -> Bool {
        guard preferences.autoPictureByGame, let current = pictureChoice else { return false }
        guard current != game.choice || preferences.pictureGameID != game.id else { return false }
        var p = preferences
        let mine = p.pictureBeforeGame ?? PictureBeforeGame(choice: current.rawValue, gameID: p.pictureGameID, applied: "")
        game.choice.apply(to: &p)
        p.pictureGameID = game.id
        p.pictureBeforeGame = PictureBeforeGame(choice: mine.choice, gameID: mine.gameID, applied: game.choice.rawValue)
        preferences = p
        return current != game.choice
    }

    /// The game is over: back to the user's own choice, unless they changed the settings meanwhile.
    @discardableResult
    func restorePictureBeforeGame() -> Bool {
        guard let mine = preferences.pictureBeforeGame else { return false }
        var p = preferences
        p.pictureBeforeGame = nil
        let isUntouched = pictureChoice?.rawValue == mine.applied
        if isUntouched, let choice = PictureChoice(rawValue: mine.choice) {
            choice.apply(to: &p)
            p.pictureGameID = mine.gameID
        }
        preferences = p
        return isUntouched
    }
}

/// Follows the game reported by the console: two reports in a row, one change per game.
struct PictureGameSwitcher {
    enum Step: Equatable { case nothing, apply(PictureGame), restore }
    private var candidate: (key: String, count: Int)?
    private var settled: String?

    mutating func settle(_ game: RunningGame) { settled = game.key }

    /// The console's home screen (no game) changes nothing: the player usually comes back.
    mutating func observe(_ game: RunningGame?) -> Step {
        guard let game else { candidate = nil; return .nothing }
        candidate = (game.key, candidate?.key == game.key ? candidate!.count + 1 : 1)
        guard candidate!.count >= GameProfileSwitcher.confirmationsNeeded, settled != game.key else { return .nothing }
        settled = game.key
        return PictureGame.matching(game).map { .apply($0) } ?? .restore
    }
}

extension AppState {
    /// Before connecting, when the console already says which game runs: the stream then opens with the right FPS.
    func applyGamePictureBeforeConnecting(_ card: ConsoleCardModel) {
        pictureSwitcher = PictureGameSwitcher()
        guard !standbySessionRunning, let name = card.runningAppTitle, !name.isEmpty else { return }
        let running = RunningGame(name: name, titleID: card.runningAppTitleID)
        guard let game = PictureGame.matching(running) else { return }
        pictureSwitcher.settle(running)
        if settings.applyGamePicture(game) {
            telemetryLogger.info("Réglages d'image « \(game.name) » appliqués avant la connexion", subsystem: "Video")
        }
    }

    func followGamePicture(_ running: RunningGame?) {
        let fps = settings.preferences.streamFrameRate
        switch pictureSwitcher.observe(running) {
        case .nothing: return
        case .restore: settings.restorePictureBeforeGame()
        case .apply(let game):
            guard settings.applyGamePicture(game) else { return }
            // The console keeps the FPS asked for at the connection.
            let waits = settings.preferences.streamFrameRate != fps
            showStreamNotice(waits ? L("Réglages %@ : le reste s'appliquera à la prochaine connexion", game.label) : L("Réglages %@ appliqués", game.label),
                             systemImage: "wand.and.stars", seconds: 4)
        }
    }
}

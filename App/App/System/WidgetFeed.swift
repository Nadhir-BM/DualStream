import AppKit
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WidgetKit
import DualStreamKit

/// Keeps the desktop widget's file up to date while the app runs. Nothing is written while no widget is
/// placed: friends' names otherwise only stay in memory.
@MainActor
final class WidgetFeed {
    static let shared = WidgetFeed()
    private var watch: AnyCancellable?
    private var written: WidgetSnapshot?
    private var isPlaced = false
    private let game = LastGameFeed()
    private let boards = WidgetBoardFeed()

    func start(_ app: AppState) {
        // A copy started for a test has its own settings, but the widget's files are the user's.
        guard watch == nil, ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"] == nil else { return }
        let social = app.social
        watch = Publishers.MergeMany(
            app.$consoleCards.map { _ in () }.eraseToAnyPublisher(),
            app.$currentGame.map { _ in () }.eraseToAnyPublisher(),
            app.$isStreaming.map { _ in () }.eraseToAnyPublisher(),
            social.$friends.map { _ in () }.eraseToAnyPublisher(),
            social.$isSignedIn.map { _ in () }.eraseToAnyPublisher(),
            social.$myGame.map { _ in () }.eraseToAnyPublisher(),
            app.controllerManager.$connectedGamepads.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .captureSaved).map { _ in () }.eraseToAnyPublisher(),
            LanguageManager.shared.$language.map { _ in () }.eraseToAnyPublisher(),
            // A widget placed while nothing changes gets its content within half a minute.
            Timer.publish(every: 30, tolerance: 10, on: .main, in: .common).autoconnect().map { _ in () }.eraseToAnyPublisher()
        )
        // Several changes at once make one update.
        .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
        .sink { [weak self, weak app] in
            guard let app else { return }
            WidgetCenter.shared.getCurrentConfigurations { result in
                let kinds = Set(((try? result.get()) ?? []).map(\.kind))
                Task { @MainActor in
                    self?.update(app, placed: kinds.contains(WidgetSnapshot.widgetKind))
                    self?.game.update(app, placed: kinds.contains(LastGameSnapshot.widgetKind))
                    self?.boards.update(app, kinds: kinds)
                }
            }
        }
    }

    private func update(_ app: AppState, placed: Bool) {
        isPlaced = placed
        guard placed else {
            if written != nil || FileManager.default.fileExists(atPath: WidgetSnapshot.fileURL?.path ?? "") {
                written = nil
                if let url = WidgetSnapshot.fileURL { try? FileManager.default.removeItem(at: url) }
            }
            return
        }
        let playing = (app.isStreaming ? app.currentGame : nil).map { (app.activeConsoleName, $0.name) }
        write(Self.snapshot(consoles: app.consoleCards, playing: playing, accountGame: app.social.myGame,
                            friends: app.social.isSignedIn ? app.social.friends : nil))
    }

    /// The app quits: the widget says so instead of showing old states as if they were current.
    func stop() {
        watch = nil
        game.stop()
        boards.stop()
        guard isPlaced, var last = written else { return }
        last.closedText = L("App fermée")
        last.friends = []
        last.friendsTitle = nil
        write(last)
    }

    private func write(_ snapshot: WidgetSnapshot) {
        guard !snapshot.shows(written), let url = WidgetSnapshot.fileURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { return }
        written = snapshot
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
    }

    /// `playing`: console streamed now and its game. `friends`: nil when the friends are not turned on.
    nonisolated static func snapshot(consoles: [ConsoleCardModel], playing: (console: String, game: String)?, accountGame: DSPSNCurrentGame?,
                                     friends: [DSPSNFriend]?, now: Date = Date()) -> WidgetSnapshot {
        var out = WidgetSnapshot(emptyText: L("Aucune console"), updatedAt: now)
        out.consoles = HomeLogic.gamesFirst(HomeLogic.cards(consoles, playing: accountGame)).map { card in
            let isOn = card.state == .ready || card.isOnRemotely
            let game = HomeLogic.runningGame(on: card)?.name ?? (playing?.console == card.title ? playing?.game : nil)
            return .init(name: card.title, status: HomeLogic.status(of: card),
                         power: isOn ? .on : (card.state == .standby ? .standby : .away), game: game)
        }
        if let friends {
            let online = friends.filter(\.isOnline)
            out.friends = online.prefix(6).map { .init(name: $0.onlineID, game: $0.game.flatMap { $0.isEmpty ? nil : $0 }) }
            out.friendsTitle = online.isEmpty ? L("Aucun ami connecté.") : (online.count == 1 ? L("1 ami en ligne") : L("%ld amis en ligne", online.count))
        }
        return out
    }
}

/// Same for the "last game" widget. PlayStation is asked only while that widget is placed, every ten minutes and
/// when the game changes.
@MainActor
final class LastGameFeed {
    private var isPlaced = false
    private var isReading = false
    private var readAt = Date.distantPast
    private var readFor: String?
    private var last: DSPSNLastGame?
    private var hasNoGame = false
    private var cover: String?
    private var written: LastGameSnapshot?

    func update(_ app: AppState, placed: Bool) {
        isPlaced = placed
        guard placed else { return remove() }
        guard app.social.isSignedIn else {
            // Nothing of the account stays once it is signed out.
            forget()
            return write(LastGameSnapshot(message: L("Connectez votre compte PlayStation dans DualStream, page Chat."), language: LocalizationTable.code))
        }
        let current = app.social.myGame?.titleID ?? ""
        if !isReading, Date().timeIntervalSince(readAt) > 600 || (readFor != nil && readFor != current) {
            isReading = true
            Task { [weak self] in
                await self?.read(app)
                self?.isReading = false
                if let self, self.isPlaced { self.show(app) }
            }
        }
        show(app)
    }

    private func read(_ app: AppState) async {
        let answer = await app.social.lastGame()
        readFor = app.social.myGame?.titleID ?? ""
        switch answer {
        case .unread: readAt = Date(timeIntervalSinceNow: -480) // again in two minutes
        case .none: (last, hasNoGame, readAt) = (nil, true, Date())
        case .game(let game):
            if let url = game.imageURL, url.absoluteString != cover || !Self.hasCover { cover = await Self.saveCover(url) ? url.absoluteString : nil }
            (last, hasNoGame, readAt) = (game, false, Date())
        }
    }

    private func show(_ app: AppState) {
        guard app.social.isSignedIn else { return }
        guard last != nil || hasNoGame else {
            // Not read yet since the app opened: the last known game stays.
            if written == nil { written = LastGameSnapshot.read() }
            if let url = written?.cover, cover == nil, Self.hasCover { cover = url }
            guard var known = written, known.name != nil else { return }
            Self.fill(&known, app: app)
            return write(known)
        }
        var out = LastGameSnapshot(name: last?.name, isPlaying: last?.isCurrent ?? false, lastPlayed: last?.lastPlayed,
                                   playTime: last?.playTime.map(GameConsoleCard.duration), message: hasNoGame ? L("Aucun jeu récent sur ce compte PlayStation.") : nil,
                                   cover: last?.imageURL?.absoluteString == cover ? cover : nil)
        Self.fill(&out, app: app)
        write(out)
    }

    private static func fill(_ s: inout LastGameSnapshot, app: AppState) {
        s.playText = L("Jouer")
        s.nowText = L("En ce moment")
        s.language = LocalizationTable.code
        let card = AppState.console(for: .last, in: app.consoleCards, lastMAC: app.settings.preferences.lastConsoleMAC) { app.canPlay($0) }
        (s.console, s.power) = card.map(state) ?? (nil, .away)
    }

    nonisolated static func state(of card: ConsoleCardModel) -> (String?, WidgetSnapshot.Power) {
        let power: WidgetSnapshot.Power = card.state == .ready || card.isOnRemotely ? .on : (card.state == .standby ? .standby : .away)
        let text = power == .on ? L("Allumée") : (power == .standby ? L("En veille") : L("Hors du réseau"))
        return ("\(card.title) • \(text)", power)
    }

    /// The app quits: what the console does is no longer known. The game stays, with its date.
    func stop() {
        guard isPlaced, var s = written else { return }
        if s.isPlaying { (s.isPlaying, s.lastPlayed) = (false, Date()) }
        s.console = nil
        write(s)
    }

    private func forget() {
        (last, hasNoGame, cover, readFor, readAt) = (nil, false, nil, nil, .distantPast)
        if let url = LastGameSnapshot.coverURL { try? FileManager.default.removeItem(at: url) }
    }

    private func remove() {
        guard let url = LastGameSnapshot.fileURL, written != nil || FileManager.default.fileExists(atPath: url.path) || Self.hasCover else { return }
        written = nil
        forget()
        try? FileManager.default.removeItem(at: url)
    }

    private func write(_ s: LastGameSnapshot) {
        guard s != written, let url = LastGameSnapshot.fileURL, let data = try? JSONEncoder().encode(s) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { return }
        written = s
        WidgetCenter.shared.reloadTimelines(ofKind: LastGameSnapshot.widgetKind)
    }

    private static var hasCover: Bool { LastGameSnapshot.coverURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    private static func saveCover(_ url: URL) async -> Bool {
        guard let file = LastGameSnapshot.coverURL, let (data, response) = try? await URLSession.shared.data(from: GameConsoleCard.sized(url)),
              (response as? HTTPURLResponse)?.statusCode == 200, let small = jpeg(data) else { return false }
        do {
            try small.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    /// A widget has little memory: never more than it can show.
    nonisolated static func jpeg(_ data: Data, side: Int = 720) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        return CGImageDestinationFinalize(target) ? out as Data : nil
    }
}

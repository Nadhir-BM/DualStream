import AppKit
import GameController
import QuickLookThumbnailing
import WidgetKit
import DualStreamKit

/// Fills the six widgets of `WidgetBoard`. For each one, nothing is read or written unless it is placed, and its
/// files go away with it.
@MainActor
final class WidgetBoardFeed {
    private enum Source { case web(URL), file(URL) }
    private var placed: Set<WidgetBoard.Kind> = []
    private var busy: Set<WidgetBoard.Kind> = [], again: Set<WidgetBoard.Kind> = []
    private var written: [WidgetBoard.Kind: WidgetBoard] = [:]
    private var games: [DSPSNLastGame]?, trophies: (game: String, stats: DSPSNGameStats)?
    private var readAt: [WidgetBoard.Kind: (date: Date, game: String)] = [:]
    /// Pictures that could not be had, not asked again at once.
    private var failed: [String: Date] = [:]
    private var isStopped = false

    func update(_ app: AppState, kinds: Set<String>) {
        guard !isStopped else { return }
        placed = Set(WidgetBoard.Kind.allCases.filter { kinds.contains($0.widgetKind) })
        for kind in WidgetBoard.Kind.allCases {
            guard placed.contains(kind) else { remove(kind); continue }
            guard busy.insert(kind).inserted else { again.insert(kind); continue }
            Task {
                repeat {
                    again.remove(kind)
                    await fill(kind, app)
                } while again.contains(kind) && !isStopped
                busy.remove(kind)
            }
        }
    }

    /// The app quits: what goes on changing is no longer known. Games, trophies and captures stay.
    func stop() {
        isStopped = true
        for kind in [WidgetBoard.Kind.friends, .consoles, .pad] where placed.contains(kind) {
            guard var b = written[kind], b.message == nil else { continue }
            if kind == .consoles {
                b.items = b.items.map { var c = $0; c.detail = L("App fermée"); c.power = .away; (c.secondLink, c.secondAction) = (nil, nil); return c }
            } else {
                b = WidgetBoard(kind: kind, title: kind == .friends ? L("Amis") : L("Manette"), message: L("App fermée"), language: LocalizationTable.code)
            }
            write(b)
        }
    }

    // MARK: Content

    private func fill(_ kind: WidgetBoard.Kind, _ app: AppState) async {
        guard !kind.needsAccount || app.social.isSignedIn else {
            (games, trophies, readAt) = (nil, nil, [:])
            return write(WidgetBoard(kind: kind, title: Self.title(kind), message: L("Connectez votre compte PlayStation dans DualStream, page Chat."), language: LocalizationTable.code))
        }
        var sources: [Int: Source] = [:], board: WidgetBoard
        switch kind {
        case .games:
            if isDue(kind, app), let new = await app.social.recentGames(4) { (games, readAt[kind]) = (new, (Date(), app.social.myGame?.titleID ?? "")) }
            guard let games else { return } // what was there stays
            board = Self.games(games)
            for (i, g) in games.enumerated() { if let url = g.imageURL { sources[i] = .web(Self.sized(url, 300)) } }
        case .trophies:
            if isDue(kind, app), let new = await app.social.lastTrophies() { (trophies, readAt[kind]) = (new, (Date(), app.social.myGame?.titleID ?? "")) }
            guard let trophies else { return }
            board = Self.trophies(trophies.game, trophies.stats)
        case .friends:
            await app.social.refreshIfOld(90)
            guard app.social.friendsError == nil || !app.social.friends.isEmpty else { return }
            board = Self.friends(app.social.friends)
            for (i, f) in Self.online(app.social.friends).prefix(board.items.count).enumerated() {
                if let url = f.avatarURL, url.scheme == "https" { sources[i] = .web(url) }
            }
        case .captures:
            let folder = app.screenshotFolder, since = app.recordingStartedAt
            let found = Array(await Task.detached(priority: .utility) { CaptureLibrary.scan(folder, recordingSince: since) }.value.prefix(4))
            board = Self.captures(found)
            for (i, c) in found.enumerated() { sources[i] = .file(c.url) }
        case .consoles:
            board = Self.consoles(HomeLogic.gamesFirst(HomeLogic.cards(app.consoleCards, playing: app.social.myGame)), key: AppLink.key) { app.canPlay($0) }
        case .pad:
            board = Self.pad(app.controllerManager.connectedGamepads.map { pad in
                let battery = pad.controller.battery.flatMap { $0.batteryState == .unknown ? nil : $0 }
                return (pad.name, battery.map { Int(($0.batteryLevel * 100).rounded()) }, battery.map { $0.batteryState != .discharging } ?? false)
            })
        }
        for (i, source) in sources { board.items[i].image = await picture(source, for: kind) }
        // Removed or signed out while the pictures were coming.
        guard placed.contains(kind), !isStopped, !kind.needsAccount || app.social.isSignedIn else { return }
        write(board)
    }

    /// Every ten minutes and when the game changes; two minutes after a failure.
    private func isDue(_ kind: WidgetBoard.Kind, _ app: AppState) -> Bool {
        let game = app.social.myGame?.titleID ?? ""
        if let last = readAt[kind], last.game == game, Date().timeIntervalSince(last.date) < 600 { return false }
        readAt[kind] = (Date(timeIntervalSinceNow: -480), game)
        return true
    }

    nonisolated static func title(_ kind: WidgetBoard.Kind) -> String {
        switch kind {
        case .games: return L("Jeux récents")
        case .trophies: return L("Trophées")
        case .friends: return L("Amis en ligne")
        case .captures: return L("Dernières captures")
        case .consoles: return L("Mes consoles")
        case .pad: return L("Batterie de la manette")
        }
    }

    nonisolated static func games(_ list: [DSPSNLastGame]) -> WidgetBoard {
        WidgetBoard(kind: .games, title: title(.games), items: list.map {
            .init(text: $0.name, detail: $0.isCurrent ? L("En ce moment") : nil, date: $0.lastPlayed, link: AppLink.play(console: nil).url)
        }, message: list.isEmpty ? L("Aucun jeu récent sur ce compte PlayStation.") : nil, language: LocalizationTable.code)
    }

    nonisolated static func trophies(_ game: String, _ stats: DSPSNGameStats) -> WidgetBoard {
        WidgetBoard(kind: .trophies, title: title(.trophies), items: [.init(text: game, detail: stats.lastTrophyName, link: AppLink.home.url)], percent: stats.progress,
                    trophies: [.platinum, .gold, .silver, .bronze].map { stats.earned[$0] ?? 0 }, caption: L("Dernier trophée"),
                    message: stats.progress == nil ? L("Pas de trophées trouvés pour %@.", game) : nil, language: LocalizationTable.code)
    }

    nonisolated static func online(_ friends: [DSPSNFriend]) -> [DSPSNFriend] { friends.filter(\.isOnline) }

    nonisolated static func friends(_ friends: [DSPSNFriend]) -> WidgetBoard {
        let online = online(friends)
        return WidgetBoard(kind: .friends, title: online.count == 1 ? L("1 ami en ligne") : online.isEmpty ? L("Amis") : L("%ld amis en ligne", online.count),
                           items: online.prefix(8).map { f in
                               .init(text: f.onlineID, detail: f.game.flatMap { $0.isEmpty ? nil : $0 } ?? L("En ligne"), link: AppLink.chat(friend: f.id).url)
                           }, message: online.isEmpty ? L("Aucun ami connecté.") : nil, language: LocalizationTable.code)
    }

    nonisolated static func captures(_ list: [CaptureItem]) -> WidgetBoard {
        WidgetBoard(kind: .captures, title: title(.captures), items: list.map {
            .init(text: $0.console, date: $0.date, isVideo: $0.isVideo, link: AppLink.capture(console: $0.console, name: $0.url.lastPathComponent).url)
        }, message: list.isEmpty ? L("Aucune capture pour l'instant") : nil, language: LocalizationTable.code)
    }

    nonisolated static func consoles(_ cards: [ConsoleCardModel], key: String, canPlay: (ConsoleCardModel) -> Bool) -> WidgetBoard {
        WidgetBoard(kind: .consoles, title: title(.consoles), items: cards.prefix(6).map { card in
            let isOn = card.state == .ready || card.isOnRemotely, id = AppLink.id(of: card), plays = canPlay(card)
            // The console only takes this order on this network.
            let sleeps = card.state == .ready && card.isAvailableOnLAN && card.isPaired
            return .init(text: card.title, detail: HomeLogic.runningGame(on: card)?.name ?? (isOn ? L("Allumée") : card.state == .standby ? L("En veille") : L("Hors du réseau")),
                         power: isOn ? .on : card.state == .standby ? .standby : .away,
                         link: plays ? AppLink.play(console: id).url : nil, action: plays ? L("Jouer") : nil,
                         secondLink: sleeps ? AppLink.standby(console: id, key: key).url : nil, secondAction: sleeps ? L("Veille") : nil)
        }, message: cards.isEmpty ? L("Aucune console") : nil, language: LocalizationTable.code)
    }

    /// With several controllers, the one that will stop first.
    nonisolated static func pad(_ pads: [(name: String, percent: Int?, isCharging: Bool)]) -> WidgetBoard {
        let known = pads.filter { $0.percent != nil }.min { ($0.isCharging ? 1 : 0, $0.percent ?? 0) < ($1.isCharging ? 1 : 0, $1.percent ?? 0) }
        guard let known else {
            return WidgetBoard(kind: .pad, title: L("Manette"), message: pads.isEmpty ? L("Aucune manette reliée à ce Mac.") : L("Cette manette n'indique pas sa batterie."), language: LocalizationTable.code)
        }
        return WidgetBoard(kind: .pad, title: title(.pad), items: [.init(text: known.name, detail: known.isCharging ? L("En charge") : nil, link: AppLink.home.url)],
                           percent: known.percent, isCharging: known.isCharging, language: LocalizationTable.code)
    }

    // MARK: Files

    private nonisolated static func sized(_ url: URL, _ width: Int) -> URL {
        guard url.host == "image.api.playstation.com", url.query == nil else { return url }
        return URL(string: url.absoluteString + "?w=\(width)") ?? url
    }

    /// Name of the small copy, made if it is not there yet.
    private func picture(_ source: Source, for kind: WidgetBoard.Kind) async -> String? {
        guard let folder = WidgetBoard.folder else { return nil }
        let address: String
        switch source {
        case .web(let url): address = url.absoluteString
        case .file(let url): address = url.path
        }
        let name = "\(kind.rawValue)-\(AppLink.shortHash(Data(address.utf8))).jpg", file = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return name }
        if let last = failed[name], Date().timeIntervalSince(last) < 600 { return nil }
        guard let data = await Self.small(source), save(data, to: file) else { failed[name] = Date(); return nil }
        return name
    }

    private static func small(_ source: Source) async -> Data? {
        switch source {
        case .web(let url):
            guard let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return LastGameFeed.jpeg(data, side: 300)
        case .file(let url):
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 640, height: 360), scale: 1, representationTypes: .thumbnail)
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage.tiffRepresentation else { return nil }
            return LastGameFeed.jpeg(image, side: 640)
        }
    }

    private func save(_ data: Data, to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    private func write(_ board: WidgetBoard) {
        guard board != written[board.kind], let file = WidgetBoard.fileURL(board.kind), let data = try? JSONEncoder().encode(board), save(data, to: file) else { return }
        written[board.kind] = board
        clean(board.kind, keeping: Set(board.items.compactMap(\.image) + [file.lastPathComponent]))
        WidgetCenter.shared.reloadTimelines(ofKind: board.kind.widgetKind)
    }

    private func remove(_ kind: WidgetBoard.Kind) {
        written[kind] = nil
        readAt[kind] = nil
        clean(kind, keeping: [])
    }

    /// Only this widget's own files.
    private func clean(_ kind: WidgetBoard.Kind, keeping: Set<String>) {
        guard let folder = WidgetBoard.folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where (name == "\(kind.rawValue).json" || name.hasPrefix("\(kind.rawValue)-")) && !keeping.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

import Foundation

/// What the desktop widget shows. Written by the app in its own folder, read by the widget, which is a
/// separate program: this file is compiled into both. Texts are ready to show, in the app's language.
struct WidgetSnapshot: Codable, Equatable {
    enum Power: String, Codable { case on, standby, away }

    struct Console: Codable, Equatable {
        var name: String
        var status: String
        var power: Power
        var game: String?
    }

    struct Friend: Codable, Equatable {
        var name: String
        var game: String?
    }

    var consoles: [Console] = []
    var friends: [Friend] = []
    /// "3 amis en ligne", "Aucun ami connecté."; nil when the friends are not turned on in the app.
    var friendsTitle: String?
    /// "Aucune console".
    var emptyText = ""
    /// "App fermée"; nil while the app runs.
    var closedText: String?
    var updatedAt = Date()

    static let fileName = "widget.json"
    static let widgetKind = "com.nadhir.dualstream.status"

    /// The widget runs in a sandbox, where the usual functions give another home folder.
    static var fileURL: URL? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/DualStream", isDirectory: true).appendingPathComponent(fileName)
    }

    static func read(from url: URL? = fileURL) -> WidgetSnapshot? {
        url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }

    /// The same content, whatever the time.
    func shows(_ other: WidgetSnapshot?) -> Bool {
        guard var other else { return false }
        other.updatedAt = updatedAt
        return self == other
    }

    /// The console worth showing alone: in a game, else switched on, else the first.
    var main: Console? { consoles.first { $0.game != nil } ?? consoles.first { $0.power == .on } ?? consoles.first }
}

/// What the "last game" widget shows. Its cover is a picture next to it, `coverURL`.
struct LastGameSnapshot: Codable, Equatable {
    var name: String?
    var isPlaying = false
    var lastPlayed: Date?
    /// "128 h 40 min".
    var playTime: String?
    /// "PS5 du salon • En veille"; nil while the app is closed: nobody knows then.
    var console: String?
    var power = WidgetSnapshot.Power.away
    /// "Jouer", "En ce moment".
    var playText = ""
    var nowText = ""
    /// Instead of a game: what to do to get one.
    var message: String?
    /// For the date, which the widget writes itself: it goes on changing while the app is closed.
    var language = "fr"
    /// Address the cover came from; nil without a cover.
    var cover: String?

    static let fileName = "widget-game.json"
    static let widgetKind = "com.nadhir.dualstream.lastgame"
    static var fileURL: URL? { WidgetSnapshot.fileURL?.deletingLastPathComponent().appendingPathComponent(fileName) }
    static var coverURL: URL? { WidgetSnapshot.fileURL?.deletingLastPathComponent().appendingPathComponent("widget-game.jpg") }
    static let playLink = URL(string: "dualstream://play")!

    static func read(from url: URL? = fileURL) -> LastGameSnapshot? {
        url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(LastGameSnapshot.self, from: $0) }
    }

    func when(now: Date = Date()) -> String? {
        if isPlaying { return nowText }
        guard let lastPlayed else { return nil }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: language)
        // The console's clock can be slightly ahead of the Mac's.
        return f.localizedString(for: min(lastPlayed, now.addingTimeInterval(-1)), relativeTo: now)
    }
}

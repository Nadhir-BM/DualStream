import SwiftUI
import WidgetKit

struct BoardEntry: TimelineEntry {
    var date: Date
    var board: WidgetBoard?
    var pictures: [String: CGImage] = [:]
}

struct BoardProvider: TimelineProvider {
    let kind: WidgetBoard.Kind

    private var saved: BoardEntry {
        let board = WidgetBoard.read(kind)
        return BoardEntry(date: Date(), board: board, pictures: board?.pictures() ?? [:])
    }

    func placeholder(in context: Context) -> BoardEntry { BoardEntry(date: Date(), board: .example(kind)) }

    func getSnapshot(in context: Context, completion: @escaping (BoardEntry) -> Void) {
        let entry = saved
        completion(entry.board == nil && context.isPreview ? placeholder(in: context) : entry)
    }

    /// The app asks for a refresh when something changes; every hour, only the dates are written again.
    func getTimeline(in context: Context, completion: @escaping (Timeline<BoardEntry>) -> Void) {
        completion(Timeline(entries: [saved], policy: .after(Date(timeIntervalSinceNow: 3600))))
    }
}

extension WidgetBoard {
    /// Shown while choosing a widget, before it has any content.
    static func example(_ kind: Kind) -> WidgetBoard {
        let language = Locale.current.identifier, day = Date(timeIntervalSinceNow: -86_400), play = String(localized: "Jouer")
        func list(_ names: [String]) -> [Item] { names.enumerated().map { .init(text: $1, date: day.addingTimeInterval(Double(-$0) * 172_800)) } }
        switch kind {
        case .games: return WidgetBoard(kind: kind, title: String(localized: "Jeux récents"), items: list(["Orbite", "Virage", "Brume", "Comète"]), language: language)
        case .trophies: return WidgetBoard(kind: kind, items: [.init(text: "Orbite")], percent: 62, trophies: [0, 2, 7, 19], language: language)
        case .friends:
            return WidgetBoard(kind: kind, title: String(localized: "Amis en ligne"), items: [.init(text: "Kaori_77", detail: "Orbite"), .init(text: "MaxLeRenard", detail: "Virage")], language: language)
        case .captures: return WidgetBoard(kind: kind, items: list(["PS5", "PS5", "PS4", "PS5"]), language: language)
        case .consoles:
            return WidgetBoard(kind: kind, items: [.init(text: "PS5", detail: String(localized: "Allumée"), power: .on, link: LastGameSnapshot.playLink, action: play),
                                                   .init(text: "PS4", detail: String(localized: "En veille"), power: .standby, link: LastGameSnapshot.playLink, action: play)], language: language)
        case .pad: return WidgetBoard(kind: kind, items: [.init(text: "DualSense")], percent: 75, language: language)
        }
    }
}

private func board(_ kind: WidgetBoard.Kind) -> StaticConfiguration<some View> {
    StaticConfiguration(kind: kind.widgetKind, provider: BoardProvider(kind: kind)) { entry in
        WidgetBoardView(board: entry.board, pictures: entry.pictures, now: entry.date).widgetBackground(margin: 0)
    }
}

struct GamesWidget: Widget {
    var body: some WidgetConfiguration {
        board(.games).configurationDisplayName("Jeux récents").description("Vos quatre derniers jeux. Un clic lance la console.")
            .supportedFamilies([.systemMedium]).contentMarginsDisabled()
    }
}

struct TrophiesWidget: Widget {
    var body: some WidgetConfiguration {
        board(.trophies).configurationDisplayName("Trophées").description("Votre progression dans le dernier jeu et le dernier trophée gagné.")
            .supportedFamilies([.systemSmall, .systemMedium]).contentMarginsDisabled()
    }
}

struct FriendsWidget: Widget {
    var body: some WidgetConfiguration {
        board(.friends).configurationDisplayName("Amis en ligne").description("Qui est connecté, et à quel jeu. Un clic ouvre le chat.")
            .supportedFamilies([.systemMedium, .systemLarge]).contentMarginsDisabled()
    }
}

struct CapturesWidget: Widget {
    var body: some WidgetConfiguration {
        board(.captures).configurationDisplayName("Dernières captures").description("Vos dernières photos et vidéos. Un clic ouvre la galerie.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge]).contentMarginsDisabled()
    }
}

struct ConsolesWidget: Widget {
    var body: some WidgetConfiguration {
        board(.consoles).configurationDisplayName("Mes consoles").description("Lancez une console ou mettez-la en veille.")
            .supportedFamilies([.systemMedium, .systemLarge]).contentMarginsDisabled()
    }
}

struct PadWidget: Widget {
    var body: some WidgetConfiguration {
        board(.pad).configurationDisplayName("Batterie de la manette").description("La charge de la manette reliée à ce Mac.")
            .supportedFamilies([.systemSmall]).contentMarginsDisabled()
    }
}

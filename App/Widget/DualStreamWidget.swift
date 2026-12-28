import ImageIO
import SwiftUI
import WidgetKit

@main
struct DualStreamWidgets: WidgetBundle {
    var body: some Widget {
        LastGameWidget()
        GamesWidget()
        TrophiesWidget()
        FriendsWidget()
        CapturesWidget()
        ConsolesWidget()
        PadWidget()
        StatusWidget()
    }
}

struct StatusEntry: TimelineEntry {
    var date: Date
    var snapshot: WidgetSnapshot?
}

/// The app asks for a refresh when something changes: nothing is read in between.
struct StatusProvider: TimelineProvider {
    static let example = WidgetSnapshot(consoles: [.init(name: "PS5", status: "LAN", power: .on, game: nil)], friends: [], friendsTitle: nil)

    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: Date(), snapshot: Self.example) }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: Date(), snapshot: WidgetSnapshot.read() ?? (context.isPreview ? Self.example : nil)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        completion(Timeline(entries: [StatusEntry(date: Date(), snapshot: WidgetSnapshot.read())], policy: .never))
    }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.widgetKind, provider: StatusProvider()) { entry in
            StatusView(snapshot: entry.snapshot).widgetBackground()
        }
        .configurationDisplayName("Consoles et amis")
        .description("L'état de vos consoles, le jeu en cours et vos amis en ligne.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct LastGameEntry: TimelineEntry {
    var date: Date
    var snapshot: LastGameSnapshot?
    var cover: CGImage?
}

struct LastGameProvider: TimelineProvider {
    private var saved: LastGameEntry {
        let snapshot = LastGameSnapshot.read()
        let cover = snapshot?.cover == nil ? nil : LastGameSnapshot.coverURL.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        return LastGameEntry(date: Date(), snapshot: snapshot, cover: cover)
    }

    private var example: LastGameEntry {
        LastGameEntry(date: Date(), snapshot: LastGameSnapshot(name: "PlayStation", lastPlayed: Date(timeIntervalSinceNow: -86_400), playTime: "12 h 30 min",
                                                               playText: String(localized: "Jouer"), language: Locale.current.identifier))
    }

    func placeholder(in context: Context) -> LastGameEntry { example }

    func getSnapshot(in context: Context, completion: @escaping (LastGameEntry) -> Void) {
        let entry = saved
        completion(entry.snapshot == nil && context.isPreview ? example : entry)
    }

    /// The app asks for a refresh when something changes; every hour, only the date is written again.
    func getTimeline(in context: Context, completion: @escaping (Timeline<LastGameEntry>) -> Void) {
        completion(Timeline(entries: [saved], policy: .after(Date(timeIntervalSinceNow: 3600))))
    }
}

struct LastGameWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: LastGameSnapshot.widgetKind, provider: LastGameProvider()) { entry in
            LastGameView(snapshot: entry.snapshot, cover: entry.cover, now: entry.date).widgetBackground(margin: 0)
        }
        .configurationDisplayName("Dernier jeu")
        .description("Votre dernier jeu, votre temps de jeu et un bouton pour lancer la console.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

extension View {
    /// `margin`: only for macOS 13, which leaves none by itself.
    @ViewBuilder func widgetBackground(margin: CGFloat = 14) -> some View {
        let colors = LinearGradient(colors: [Color(red: 0.10, green: 0.10, blue: 0.17), Color(red: 0.03, green: 0.04, blue: 0.08)],
                                    startPoint: .topTrailing, endPoint: .bottomLeading)
        if #available(macOS 14.0, *) {
            containerBackground(for: .widget) { colors }
        } else {
            padding(margin).frame(maxWidth: .infinity, maxHeight: .infinity).background(colors)
        }
    }
}

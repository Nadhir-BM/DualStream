import Foundation
import ImageIO

/// What one of the desktop widgets shows: recent games, trophies, friends, captures, consoles or controller.
/// Written by the app, read by the widget: compiled into both. Texts are ready to show, in the app's language.
struct WidgetBoard: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case games, trophies, friends, captures, consoles, pad
        var widgetKind: String { "com.nadhir.dualstream.\(rawValue)" }
        /// Read from the PlayStation account.
        var needsAccount: Bool { self == .games || self == .trophies || self == .friends }
    }

    struct Item: Codable, Equatable {
        var text: String
        var detail: String?
        /// Written by the widget as "5 days ago", so that it goes on changing while the app is closed.
        var date: Date?
        /// File name in `folder`.
        var image: String?
        var isVideo = false
        var power: WidgetSnapshot.Power?
        var link: URL?
        /// Words of the button that opens `link`.
        var action: String?
        var secondLink: URL?
        var secondAction: String?
    }

    var kind: Kind
    var title = ""
    var items: [Item] = []
    /// 0 to 100: trophies of the game, or battery.
    var percent: Int?
    var isCharging = false
    /// Platinum, gold, silver, bronze.
    var trophies: [Int] = []
    var caption: String?
    /// Instead of the content.
    var message: String?
    var language = "fr"

    static var folder: URL? { WidgetSnapshot.fileURL?.deletingLastPathComponent().appendingPathComponent("widgets", isDirectory: true) }
    static func fileURL(_ kind: Kind) -> URL? { folder?.appendingPathComponent("\(kind.rawValue).json") }

    static func read(_ kind: Kind) -> WidgetBoard? {
        fileURL(kind).flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(WidgetBoard.self, from: $0) }
    }

    func pictures() -> [String: CGImage] {
        guard let folder = Self.folder else { return [:] }
        return Dictionary(items.compactMap(\.image).filter { !$0.contains("/") }.compactMap { name in
            CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }.map { (name, $0) }
        }, uniquingKeysWith: { a, _ in a })
    }

    func when(_ date: Date, now: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: language)
        // The console's clock can be slightly ahead of the Mac's.
        return f.localizedString(for: min(date, now.addingTimeInterval(-1)), relativeTo: now)
    }
}

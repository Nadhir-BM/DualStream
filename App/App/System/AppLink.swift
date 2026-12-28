import AppKit
import CryptoKit
import DualStreamKit

/// Addresses opened by the widgets' buttons. A web page could open them too: they only do what a click in the app
/// does, and putting a console to sleep also needs a key that only the widget's file holds.
enum AppLink: Equatable {
    /// Nil: the last console played.
    case play(console: String?)
    case standby(console: String, key: String)
    case chat(friend: String)
    case capture(console: String, name: String)
    case home

    /// Changes at each launch.
    static let key = UUID().uuidString

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "dualstream", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        func value(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        switch url.host?.lowercased() {
        case "play": self = .play(console: value("console"))
        case "standby":
            guard let console = value("console"), let key = value("key") else { return nil }
            self = .standby(console: console, key: key)
        case "chat":
            guard let friend = value("friend") else { return nil }
            self = .chat(friend: friend)
        case "capture":
            guard let console = value("console"), let name = value("name") else { return nil }
            self = .capture(console: console, name: name)
        case "home": self = .home
        default: return nil
        }
    }

    var url: URL? {
        var parts = URLComponents()
        parts.scheme = "dualstream"
        func set(_ host: String, _ items: [(String, String?)]) {
            parts.host = host
            let filled = items.compactMap { item in item.1.map { URLQueryItem(name: item.0, value: $0) } }
            if !filled.isEmpty { parts.queryItems = filled }
        }
        switch self {
        case .play(let console): set("play", [("console", console)])
        case .standby(let console, let key): set("standby", [("console", console), ("key", key)])
        case .chat(let friend): set("chat", [("friend", friend)])
        case .capture(let console, let name): set("capture", [("console", console), ("name", name)])
        case .home: set("home", [])
        }
        return parts.url
    }

    static func shortHash(_ data: Data) -> String { SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined() }

    /// Names a console without its network address.
    static func id(of card: ConsoleCardModel) -> String { shortHash(card.macAddress ?? Data(card.id.utf8)) }

    @MainActor
    static func open(_ url: URL) {
        let app = SharedAppState.instance
        NSApp.activate(ignoringOtherApps: true)
        guard let link = AppLink(url) else { return app.requestWindow(app.isStreaming || app.isConnecting ? .stream : .studio) }
        switch link {
        case .play(let console):
            Task {
                guard let card = await console == nil ? app.findConsole(.last) : app.findConsole(id: console ?? ""), app.canPlay(card) else { return app.requestWindow(.studio) }
                app.playFromMenuBar(card)
            }
        case .standby(let console, let key):
            app.requestWindow(.studio)
            // An old widget after a restart, or something else than the widget: only the window opens.
            guard key == Self.key else { return }
            Task {
                guard let card = await app.findConsole(id: console) else { return }
                switch await app.putInStandby(card) {
                case .done, .alreadyAsleep: break
                case .unreachable: app.lastError = L("Console introuvable sur ce réseau. Vérifiez qu'elle est allumée.")
                case .busy: app.lastError = L("DualStream est déjà connecté à une console.")
                case .failed(let text): app.lastError = text
                }
            }
        case .chat, .capture, .home:
            app.pageLink = link
            app.requestWindow(.studio)
        }
    }
}

extension AppState {
    /// The app may have just been opened by the widget: consoles take a few seconds to be found.
    func findConsole(id: String) async -> ConsoleCardModel? {
        var found: ConsoleCardModel?
        for _ in 0..<12 {
            found = consoleCards.first { AppLink.id(of: $0) == id }
            if let found, found.isAvailableOnLAN { return found }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return found
    }
}

import Foundation

/// A game linked by the user to one of their control profiles.
///
/// The console reports the running game in its local-network discovery reply (`running-app-name`, and
/// `running-app-titleid` when it sends one). Links match on the title ID first (stable across languages),
/// then on the normalised name.
public struct GameControlProfileLink: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// Name as reported by the console (or typed by the user).
    public var gameName: String
    /// PlayStation title ID (e.g. "PPSA01234"), when the console reported one.
    public var titleID: String?
    public var profileID: UUID

    public init(id: UUID = UUID(), gameName: String, titleID: String? = nil, profileID: UUID) {
        self.id = id
        self.gameName = gameName
        self.titleID = titleID?.isEmpty == true ? nil : titleID
        self.profileID = profileID
    }
}

/// Game currently reported by the console.
public struct RunningGame: Equatable, Sendable {
    public var name: String
    public var titleID: String?

    public init(name: String, titleID: String? = nil) {
        self.name = name
        self.titleID = titleID?.isEmpty == true ? nil : titleID
    }

    /// Identity used to detect a change of game (title ID when known, otherwise the normalised name).
    public var key: String { titleID.map { "id:" + $0.uppercased() } ?? "name:" + GameProfileMatcher.normalize(name) }
}

public enum GameProfileMatcher {
    /// Lower case, no accents, no ™ ® ©, punctuation turned into spaces, single spaces.
    public static func normalize(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var out = ""
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace, !"™®©".unicodeScalars.contains(scalar) {
                out.append(" ")
                lastWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The link for `game`, ignoring links to profiles that no longer exist.
    public static func link(for game: RunningGame, in links: [GameControlProfileLink], profiles: [ControlProfile]) -> GameControlProfileLink? {
        let existing = links.filter { link in profiles.contains { $0.id == link.profileID } }
        if let id = game.titleID?.uppercased(),
           let byID = existing.first(where: { $0.titleID?.uppercased() == id }) {
            return byID
        }
        let name = normalize(game.name)
        guard !name.isEmpty else { return nil }
        return existing.first { normalize($0.gameName) == name }
    }
}

/// Decides when the detected game is trusted enough to switch profiles: the same game must be reported
/// in two consecutive console replies (the console is asked every 2.5 s), each game switches at most
/// once, and a profile chosen by hand during that game is never overridden.
public struct GameProfileSwitcher: Sendable {
    public static let confirmationsNeeded = 2

    private var candidateKey: String?
    private var candidateCount = 0
    /// Game whose link was last applied (or deliberately skipped).
    public private(set) var settledKey: String?

    public init() {}

    public mutating func reset() {
        candidateKey = nil
        candidateCount = 0
        settledKey = nil
    }

    /// Feeds one console report. Returns the profile to activate, or nil to leave the current one alone.
    /// No game (home screen, unknown title) never changes the profile.
    public mutating func observe(_ game: RunningGame?, links: [GameControlProfileLink], profiles: [ControlProfile],
                                 activeProfileID: UUID, enabled: Bool) -> UUID? {
        guard let game, !GameProfileMatcher.normalize(game.name).isEmpty || game.titleID != nil else {
            candidateKey = nil
            candidateCount = 0
            return nil
        }
        let key = game.key
        if key == candidateKey {
            candidateCount += 1
        } else {
            candidateKey = key
            candidateCount = 1
        }
        guard enabled, candidateCount >= Self.confirmationsNeeded, key != settledKey else { return nil }
        settledKey = key
        guard let link = GameProfileMatcher.link(for: game, in: links, profiles: profiles),
              link.profileID != activeProfileID else { return nil }
        return link.profileID
    }
}

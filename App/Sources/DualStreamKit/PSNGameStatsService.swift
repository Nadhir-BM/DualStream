import Foundation

// The user's own current game, play time and trophies, read with the same sign-in as friends and chats.
// Not official either: every part can be missing, and nothing else depends on it.

/// Game the signed-in account is playing. A PS5 does not name its game on the local network.
public struct DSPSNCurrentGame: Equatable, Sendable {
    public var name: String
    public var titleID: String
    public var isPS5: Bool
    public var imageURL: URL?

    public init(name: String, titleID: String, isPS5: Bool, imageURL: URL? = nil) {
        self.name = name
        self.titleID = titleID
        self.isPS5 = isPS5
        self.imageURL = imageURL
    }
}

public enum DSPSNTrophyGrade: String, CaseIterable, Equatable, Sendable { case bronze, silver, gold, platinum }

public struct DSPSNGameStats: Equatable, Sendable {
    public var titleID: String?
    public var imageURL: URL?
    public var lastPlayed: Date?
    /// Seconds.
    public var playTime: Double?
    /// Trophy progress, 0 to 100.
    public var progress: Int?
    public var earned: [DSPSNTrophyGrade: Int] = [:]
    public var lastTrophyName: String?
    public var lastTrophyGrade: DSPSNTrophyGrade?

    public init() {}
    public var isEmpty: Bool { self == DSPSNGameStats() }
}

/// What the "last game" widget shows.
public struct DSPSNLastGame: Equatable, Sendable {
    public var name: String
    public var titleID: String?
    public var imageURL: URL?
    public var lastPlayed: Date?
    /// Seconds.
    public var playTime: Double?
    /// Being played now.
    public var isCurrent: Bool

    public init(name: String, titleID: String? = nil, imageURL: URL? = nil, lastPlayed: Date? = nil, playTime: Double? = nil, isCurrent: Bool = false) {
        self.name = name
        self.titleID = titleID
        self.imageURL = imageURL
        self.lastPlayed = lastPlayed
        self.playTime = playTime
        self.isCurrent = isCurrent
    }
}

extension DSPSNSocialService {
    private static let trophies = "https://m.np.playstation.com/api/trophy/v1"

    /// Nil when the account is offline, on the home screen, or playing on something else than a PS4 or PS5.
    public static func currentGame(accountID: String, accessToken: String) async throws -> DSPSNCurrentGame? {
        parseCurrentGame(try await get("\(users)/v1/internal/users/\(pathSafe(accountID))/basicPresences", ["type": "primary"], accessToken))
    }

    /// Play time and trophies of one game. Throws only when the played games cannot be read; missing trophies are left out.
    public static func gameStats(name: String, titleID: String?, language: String, accessToken: String) async throws -> DSPSNGameStats {
        let played = try await get("https://m.np.playstation.com/api/gamelist/v2/users/me/titles",
                                   ["categories": "ps4_game,ps5_native_game", "limit": "200", "offset": "0"], accessToken)
        var stats = parsePlayed(played, name: name, titleID: titleID) ?? DSPSNGameStats()
        guard let id = titleID.flatMap(fullTitleID) ?? stats.titleID,
              let summary = try? await get("\(trophies)/users/me/titles/trophyTitles", ["npTitleIds": id], accessToken),
              let set = applyTrophySummary(summary, to: &stats) else { return stats }
        let list = "npCommunicationIds/\(pathSafe(set.id))/trophyGroups/all/trophies"
        guard let earned = try? await get("\(trophies)/users/me/\(list)", ["npServiceName": set.service], accessToken),
              let last = lastEarned(earned) else { return stats }
        stats.lastTrophyGrade = last.grade
        if let all = try? await get("\(trophies)/\(list)", ["npServiceName": set.service], accessToken, language: language) {
            stats.lastTrophyName = trophyName(last.id, in: all)
        }
        return stats
    }

    /// The game played last on a PS4 or PS5; the current one when there is one. Nil when the account has never played.
    public static func lastGame(current: DSPSNCurrentGame?, accessToken: String) async throws -> DSPSNLastGame? {
        let played = try await get("https://m.np.playstation.com/api/gamelist/v2/users/me/titles",
                                   ["categories": "ps4_game,ps5_native_game", "limit": "200", "offset": "0"], accessToken)
        return parseLastGame(played, current: current)
    }

    public static func recentGames(current: DSPSNCurrentGame?, limit: Int, accessToken: String) async throws -> [DSPSNLastGame] {
        let played = try await get("https://m.np.playstation.com/api/gamelist/v2/users/me/titles",
                                   ["categories": "ps4_game,ps5_native_game", "limit": "200", "offset": "0"], accessToken)
        return parseRecentGames(played, current: current, limit: limit)
    }

    // MARK: Parsing

    static func parseLastGame(_ json: [String: Any], current: DSPSNCurrentGame?) -> DSPSNLastGame? {
        parseRecentGames(json, current: current, limit: 1).first
    }

    /// Newest first; the current one, when there is one, before the others.
    static func parseRecentGames(_ json: [String: Any], current: DSPSNCurrentGame?, limit: Int) -> [DSPSNLastGame] {
        var list = (json["titles"] as? [[String: Any]] ?? []).compactMap { t -> DSPSNLastGame? in
            guard let name = (t["localizedName"] as? String) ?? (t["name"] as? String), !name.isEmpty,
                  let date = (t["lastPlayedDateTime"] as? String).flatMap(isoDate) else { return nil }
            return DSPSNLastGame(name: name, titleID: t["titleId"] as? String, imageURL: secureURL(t["localizedImageUrl"]) ?? secureURL(t["imageUrl"]), lastPlayed: date,
                                 playTime: (t["playDuration"] as? String).flatMap(seconds), isCurrent: false)
        }.sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
        if let current {
            let stats = parsePlayed(json, name: current.name, titleID: current.titleID)
            list.removeAll { ($0.titleID != nil && $0.titleID == stats?.titleID) || plain($0.name) == plain(current.name) }
            list.insert(DSPSNLastGame(name: current.name, titleID: stats?.titleID ?? (current.titleID.isEmpty ? nil : current.titleID), imageURL: stats?.imageURL ?? current.imageURL,
                                      lastPlayed: stats?.lastPlayed, playTime: stats?.playTime, isCurrent: true), at: 0)
        }
        return Array(list.prefix(limit))
    }

    static func parseCurrentGame(_ json: [String: Any]) -> DSPSNCurrentGame? {
        guard let presence = json["basicPresence"] as? [String: Any],
              let platform = presence["primaryPlatformInfo"] as? [String: Any],
              platform["onlineStatus"] as? String == "online",
              let generation = (platform["platform"] as? String)?.uppercased(), ["PS4", "PS5"].contains(generation),
              let game = (presence["gameTitleInfoList"] as? [[String: Any]])?.first,
              let name = game["titleName"] as? String, !name.isEmpty else { return nil }
        return DSPSNCurrentGame(name: name, titleID: game["npTitleId"] as? String ?? "", isPS5: generation == "PS5",
                                imageURL: secureURL(game["conceptIconUrl"]) ?? secureURL(game["npTitleIconUrl"]))
    }

    /// The exact version first, then another version of the same game, then the same name.
    static func parsePlayed(_ json: [String: Any], name: String, titleID: String?) -> DSPSNGameStats? {
        let titles = json["titles"] as? [[String: Any]] ?? []
        let id = titleID.flatMap(fullTitleID), wanted = plain(name)
        func names(_ t: [String: Any]) -> [String] { ["name", "localizedName"].compactMap { (t[$0] as? String).map(plain) } }
        let match = titles.first { id != nil && $0["titleId"] as? String == id }
            ?? titles.first { t in id.map { ((t["concept"] as? [String: Any])?["titleIds"] as? [String] ?? []).contains($0) } ?? false }
            ?? titles.first { !wanted.isEmpty && names($0).contains(wanted) }
        guard let match else { return nil }
        var stats = DSPSNGameStats()
        stats.titleID = match["titleId"] as? String
        stats.imageURL = secureURL(match["localizedImageUrl"]) ?? secureURL(match["imageUrl"])
        stats.lastPlayed = (match["lastPlayedDateTime"] as? String).flatMap(isoDate)
        stats.playTime = (match["playDuration"] as? String).flatMap(seconds)
        return stats
    }

    static func applyTrophySummary(_ json: [String: Any], to stats: inout DSPSNGameStats) -> (id: String, service: String)? {
        guard let set = ((json["titles"] as? [[String: Any]])?.first?["trophyTitles"] as? [[String: Any]])?.first else { return nil }
        stats.progress = (set["progress"] as? NSNumber)?.intValue
        let earned = set["earnedTrophies"] as? [String: Any] ?? [:]
        for grade in DSPSNTrophyGrade.allCases { stats.earned[grade] = (earned[grade.rawValue] as? NSNumber)?.intValue }
        guard let id = set["npCommunicationId"] as? String else { return nil }
        return (id, set["npServiceName"] as? String ?? "trophy")
    }

    static func lastEarned(_ json: [String: Any]) -> (id: Int, grade: DSPSNTrophyGrade?)? {
        (json["trophies"] as? [[String: Any]] ?? []).compactMap { t -> (date: Date, id: Int, grade: DSPSNTrophyGrade?)? in
            guard t["earned"] as? Bool == true, let id = (t["trophyId"] as? NSNumber)?.intValue,
                  let date = (t["earnedDateTime"] as? String).flatMap(isoDate) else { return nil }
            return (date, id, (t["trophyType"] as? String).flatMap(DSPSNTrophyGrade.init))
        }.max { $0.date < $1.date }.map { ($0.id, $0.grade) }
    }

    static func trophyName(_ id: Int, in json: [String: Any]) -> String? {
        (json["trophies"] as? [[String: Any]])?.first { ($0["trophyId"] as? NSNumber)?.intValue == id }?["trophyName"] as? String
    }

    /// "CUSA01433" (console) or "CUSA01433_00" (account) → "CUSA01433_00".
    static func fullTitleID(_ raw: String) -> String? {
        let id = raw.uppercased()
        guard id.range(of: #"^[A-Z]{4}\d{5}(_\d{2})?$"#, options: .regularExpression) != nil else { return nil }
        return id.contains("_") ? id : id + "_00"
    }

    /// "PT228H56M33S" → seconds.
    static func seconds(_ duration: String) -> Double? {
        guard duration.hasPrefix("P") else { return nil }
        var total = 0.0, number = "", inTime = false
        for c in duration.dropFirst() {
            if c == "T" { inTime = true; continue }
            if c.isNumber || c == "." { number.append(c); continue }
            guard let value = Double(number) else { return nil }
            switch c {
            case "D" where !inTime: total += value * 86_400
            case "H": total += value * 3600
            case "M" where inTime: total += value * 60
            case "S": total += value
            default: return nil
            }
            number = ""
        }
        return total
    }

    private static func plain(_ name: String) -> String {
        String(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    private static func secureURL(_ raw: Any?) -> URL? {
        (raw as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
    }
}

import Foundation

// Friends and chats of the PlayStation mobile app. This access is not official: Sony can change or
// close it at any time, so nothing else in DualStream depends on it. The only thing sent is a text
// message the user has just written; nothing is edited or marked as read.

public struct DSPSNSocialToken: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool { Date().addingTimeInterval(60) >= expiresAt }
}

public struct DSPSNFriend: Identifiable, Equatable, Sendable {
    public let id: String
    public var onlineID: String
    public var avatarURL: URL?
    public var isOnline = false
    public var platform: String?
    public var game: String?
    public var lastOnline: Date?

    public init(id: String, onlineID: String, avatarURL: URL? = nil) {
        self.id = id
        self.onlineID = onlineID
        self.avatarURL = avatarURL
    }
}

public struct DSPSNMessage: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case text, image, video, audio, sticker, other }
    public let id: String
    public var kind: Kind
    public var body: String
    public var date: Date
    public var senderID: String
    public var senderName: String

    public init(id: String, kind: Kind, body: String, date: Date, senderID: String, senderName: String) {
        self.id = id
        self.kind = kind
        self.body = body
        self.date = date
        self.senderID = senderID
        self.senderName = senderName
    }
}

public struct DSPSNChat: Identifiable, Equatable, Sendable {
    public struct Member: Identifiable, Equatable, Sendable {
        public let id: String
        public var onlineID: String
        public init(id: String, onlineID: String) { self.id = id; self.onlineID = onlineID }
    }
    public let id: String
    public var threadID: String
    /// Name given to the group, empty when it has none.
    public var name: String
    public var members: [Member]
    public var lastMessage: DSPSNMessage?
    public var modified: Date
    public var hasUnread: Bool

    public init(id: String, threadID: String, name: String, members: [Member],
                lastMessage: DSPSNMessage?, modified: Date, hasUnread: Bool) {
        self.id = id
        self.threadID = threadID
        self.name = name
        self.members = members
        self.lastMessage = lastMessage
        self.modified = modified
        self.hasUnread = hasUnread
    }

    /// The group's name, else everyone but the user.
    public func title(myID: String) -> String {
        if !name.isEmpty { return name }
        let others = members.filter { $0.id != myID }
        return (others.isEmpty ? members : others).map(\.onlineID).joined(separator: ", ")
    }

    public func isDirect(myID: String) -> Bool { members.filter { $0.id != myID }.count == 1 }
}

public enum DSPSNSocialService {
    public static let redirectURI = "com.scee.psxandroid.scecompcall://redirect"
    private static let clientID = "09515159-7237-4370-9b40-3806e67c0891"
    private static let basicAuthorization = "Basic MDk1MTUxNTktNzIzNy00MzcwLTliNDAtMzgwNmU2N2MwODkxOnVjUGprYTV0bnRCMktxc1A="
    private static let scopes = "psn:mobile.v2.core psn:clientapp"
    private static let authBase = "https://ca.account.sony.com/api/authz/v3/oauth"
    static let users = "https://m.np.playstation.com/api/userProfile"
    private static let groups = "https://m.np.playstation.com/api/gamingLoungeGroups/v1/members/me/groups"
    private static let allGroups = "https://m.np.playstation.com/api/gamingLoungeGroups/v1/groups"
    private static let timeout: TimeInterval = 15

    /// No cookies and no cache: friends and messages never reach the disk.
    /// An ephemeral session still keeps answers in memory: a repeated question could get the previous
    /// game back until the app was opened again.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: configuration)
    }()

    // MARK: Sign-in

    public static func buildLoginURL(locale: String) -> URL {
        url("\(authBase)/authorize", [
            "access_type": "offline", "client_id": clientID, "redirect_uri": redirectURI,
            "response_type": "code", "scope": scopes, "service_entity": "urn:service-entity:psn",
            "service_logo": "ps", "smcid": "psapp:signin", "ui": "pr", "PlatformPrivacyWs1": "minimal",
            "request_locale": locale,
        ])
    }

    public static func exchange(code: String) async throws -> DSPSNSocialToken {
        try await token(["grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI], previous: nil)
    }

    public static func refresh(_ old: DSPSNSocialToken) async throws -> DSPSNSocialToken {
        try await token(["grant_type": "refresh_token", "refresh_token": old.refreshToken], previous: old)
    }

    private static func token(_ fields: [String: String], previous: DSPSNSocialToken?) async throws -> DSPSNSocialToken {
        var request = URLRequest(url: url("\(authBase)/token", [:]), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(basicAuthorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(encode(fields.merging(["scope": scopes, "token_format": "jwt"]) { a, _ in a }).utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if [400, 401, 403].contains(status) {
            throw DualStreamError.authenticationFailed("Session PSN expirée, veuillez vous reconnecter")
        }
        guard status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String,
              let refresh = (json["refresh_token"] as? String) ?? previous?.refreshToken else {
            throw DualStreamError.networkFailure(DSLf("Connexion aux chats PlayStation impossible (HTTP %@)", "\(status)"))
        }
        let lifetime = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return DSPSNSocialToken(accessToken: access, refreshToken: refresh, expiresAt: Date().addingTimeInterval(lifetime))
    }

    // MARK: Reading

    public static func myAccountID(accessToken: String) async throws -> String {
        let json = try await get("https://dms.api.playstation.com/api/v1/devices/accounts/me", [:], accessToken)
        guard let id = json["accountId"] as? String else {
            throw DualStreamError.protocolError("Réponse PlayStation illisible")
        }
        return id
    }

    public static func friendIDs(accessToken: String) async throws -> [String] {
        let json = try await get("\(users)/v1/internal/users/me/friends", ["limit": "1000"], accessToken)
        return json["friends"] as? [String] ?? []
    }

    /// Names and avatars. A profile Sony does not return is simply missing.
    public static func profiles(ids: [String], accessToken: String) async throws -> [DSPSNFriend] {
        var found: [DSPSNFriend] = []
        for batch in batches(ids) {
            let json = try await get("\(users)/v1/internal/users/profiles", ["accountIds": batch.joined(separator: ",")], accessToken)
            found += parseProfiles(json, ids: batch)
        }
        return found
    }

    public static func presences(of friends: [DSPSNFriend], accessToken: String) async throws -> [DSPSNFriend] {
        var updated = friends
        for batch in batches(friends.map(\.id)) {
            let json = try await get("\(users)/v2/internal/users/basicPresences", [
                "type": "primary", "accountIds": batch.joined(separator: ","),
                "platforms": "PS4,PS5,MOBILE_APP,PSPC", "withOwnGameTitleInfo": "true",
            ], accessToken)
            updated = applyPresences(json, to: updated)
        }
        return updated
    }

    public static func chats(accessToken: String) async throws -> [DSPSNChat] {
        parseChats(try await get(groups, [
            "includeFields": "groupName,groupIcon,members,mainThread,joinedTimestamp,modifiedTimestamp,isFavorite,existsNewArrival,notificationSetting",
            "limit": "100", "offset": "0",
        ], accessToken))
    }

    public static func messages(in chat: DSPSNChat, accessToken: String) async throws -> [DSPSNMessage] {
        let json = try await get("\(groups)/\(pathSafe(chat.id))/threads/\(pathSafe(chat.threadID))/messages", ["limit": "50"], accessToken)
        return parseMessages(json)
    }

    /// Sends a text message to a chat that already exists. Never repeated by itself: the message could go out twice.
    public static func send(_ text: String, to chat: DSPSNChat, accessToken: String) async throws -> (id: String?, date: Date) {
        parseSent(try await perform(try sendRequest(text, to: chat, accessToken: accessToken)))
    }

    static func sendRequest(_ text: String, to chat: DSPSNChat, accessToken: String) throws -> URLRequest {
        var request = URLRequest(url: url("\(allGroups)/\(pathSafe(chat.id))/threads/\(pathSafe(chat.threadID))/messages", [:]), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["messageType": 1, "body": text] as [String: Any])
        return request
    }

    static func parseSent(_ json: [String: Any]) -> (id: String?, date: Date) {
        (json["messageUid"] as? String, milliseconds(json["createdTimestamp"]) ?? Date())
    }

    static func get(_ address: String, _ query: [String: String], _ accessToken: String, language: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url(address, query), timeoutInterval: timeout)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let language { request.setValue(language, forHTTPHeaderField: "Accept-Language") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await perform(request)
    }

    private static func perform(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200...299: break
        case 401: throw DualStreamError.authenticationFailed("Session PSN expirée, veuillez vous reconnecter")
        case 403: throw DualStreamError.networkFailure("PlayStation refuse l'accès à ces données (HTTP 403)")
        case 429: throw DualStreamError.networkFailure("Trop de demandes à PlayStation, réessayez dans quelques minutes")
        default: throw DualStreamError.networkFailure(DSLf("PlayStation ne répond pas correctement (HTTP %@)", "\(status)"))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DualStreamError.protocolError("Réponse PlayStation illisible")
        }
        return json
    }

    // MARK: Parsing

    static func parseProfiles(_ json: [String: Any], ids: [String]) -> [DSPSNFriend] {
        // The answer keeps the order asked for, and does not always repeat the account ID.
        let entries = json["profiles"] as? [[String: Any]] ?? []
        return entries.enumerated().compactMap { i, entry in
            let id = entry["accountId"] as? String ?? (entries.count == ids.count ? ids[i] : nil)
            guard let id, let name = entry["onlineId"] as? String, !name.isEmpty else { return nil }
            return DSPSNFriend(id: id, onlineID: name, avatarURL: DSPSNCloudService.profileAvatarURL(from: entry))
        }
    }

    static func applyPresences(_ json: [String: Any], to friends: [DSPSNFriend]) -> [DSPSNFriend] {
        var byID: [String: [String: Any]] = [:]
        for p in json["basicPresences"] as? [[String: Any]] ?? [] {
            if let id = p["accountId"] as? String { byID[id] = p }
        }
        return friends.map { friend in
            guard let p = byID[friend.id] else { return friend }
            var f = friend
            let platform = p["primaryPlatformInfo"] as? [String: Any]
            f.isOnline = platform?["onlineStatus"] as? String == "online"
            f.platform = platform?["platform"] as? String
            f.game = f.isOnline ? (p["gameTitleInfoList"] as? [[String: Any]])?.first?["titleName"] as? String : nil
            f.lastOnline = ((platform?["lastOnlineDate"] ?? p["lastAvailableDate"]) as? String).flatMap(isoDate)
            return f
        }
    }

    static func parseChats(_ json: [String: Any]) -> [DSPSNChat] {
        (json["groups"] as? [[String: Any]] ?? []).compactMap { g -> DSPSNChat? in
            guard let id = g["groupId"] as? String else { return nil }
            let thread = g["mainThread"] as? [String: Any]
            let members = (g["members"] as? [[String: Any]] ?? []).compactMap { m -> DSPSNChat.Member? in
                guard let id = m["accountId"] as? String else { return nil }
                return .init(id: id, onlineID: m["onlineId"] as? String ?? "")
            }
            let last = (thread?["latestMessage"] as? [String: Any]).flatMap(parseMessage)
            return DSPSNChat(id: id, threadID: thread?["threadId"] as? String ?? id,
                             name: (g["groupName"] as? [String: Any])?["value"] as? String ?? "",
                             members: members, lastMessage: last,
                             modified: last?.date ?? milliseconds(g["modifiedTimestamp"]) ?? .distantPast,
                             hasUnread: g["existsNewArrival"] as? Bool ?? false)
        }.sorted { $0.modified > $1.modified }
    }

    /// Oldest first, as a conversation reads.
    static func parseMessages(_ json: [String: Any]) -> [DSPSNMessage] {
        (json["messages"] as? [[String: Any]] ?? []).compactMap(parseMessage).sorted { $0.date < $1.date }
    }

    private static func parseMessage(_ m: [String: Any]) -> DSPSNMessage? {
        guard let id = m["messageUid"] as? String, let date = milliseconds(m["createdTimestamp"]) else { return nil }
        let kind: DSPSNMessage.Kind
        switch (m["messageType"] as? NSNumber)?.intValue {
        case 1: kind = .text
        case 3: kind = .image
        case 210: kind = .video
        case 1011: kind = .audio
        case 1013: kind = .sticker
        default: kind = .other
        }
        let sender = m["sender"] as? [String: Any]
        return DSPSNMessage(id: id, kind: kind, body: m["body"] as? String ?? "", date: date,
                            senderID: sender?["accountId"] as? String ?? "", senderName: sender?["onlineId"] as? String ?? "")
    }

    private static func milliseconds(_ raw: Any?) -> Date? {
        let value = (raw as? String).flatMap(Double.init) ?? (raw as? NSNumber)?.doubleValue
        return value.map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    /// With or without fractions of a second: Sony sends both.
    static func isoDate(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = f.date(from: text) { return date }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }

    // MARK: Addresses

    private static func batches(_ ids: [String]) -> [[String]] {
        stride(from: 0, to: ids.count, by: 100).map { Array(ids[$0..<min($0 + 100, ids.count)]) }
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func pathSafe(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static func encode(_ fields: [String: String]) -> String {
        fields.sorted { $0.key < $1.key }.map { "\($0.key)=\(pathSafe($0.value))" }.joined(separator: "&")
    }

    private static func url(_ address: String, _ query: [String: String]) -> URL {
        URL(string: query.isEmpty ? address : address + "?" + encode(query)) ?? URL(fileURLWithPath: "/")
    }
}

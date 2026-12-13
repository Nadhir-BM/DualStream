import Foundation
import Security

// MARK: - PlayStation Network OAuth2 & Cloud Console Service

public struct DSPSNCredentials: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var accountIDBase64: String
    public var userIDDecimal: String

    public init(
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        accountIDBase64: String,
        userIDDecimal: String
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountIDBase64 = accountIDBase64
        self.userIDDecimal = userIDDecimal
    }

    public var isExpired: Bool {
        Date().addingTimeInterval(60) >= expiresAt
    }

    public var accountIDBytes: Data? {
        guard let decoded = Data(base64Encoded: accountIDBase64), decoded.count == 8 else {
            return nil
        }
        return decoded
    }
}

/// Display information of the signed-in PSN account.
public struct DSPSNProfile: Codable, Equatable, Sendable {
    public var onlineID: String
    public var avatarURL: String?
    public var fetchedAt: Date
    /// True once the profile picture was looked for (nil in profiles saved by older builds).
    public var checksProfilePicture: Bool?

    public init(onlineID: String, avatarURL: String?, fetchedAt: Date, checksProfilePicture: Bool? = true) {
        self.onlineID = onlineID
        self.avatarURL = avatarURL
        self.fetchedAt = fetchedAt
        self.checksProfilePicture = checksProfilePicture
    }
}

public struct DSCloudConsoleEntry: Identifiable, Hashable, Sendable {
    public var id: String { duid }
    public var duid: String
    public var name: String
    public var status: String
    public var macAddressHex: String
    public var isPS5: Bool

    public init(duid: String, name: String, status: String, macAddressHex: String, isPS5: Bool = true) {
        self.duid = duid
        self.name = name
        self.status = status
        self.macAddressHex = macAddressHex
        self.isPS5 = isPS5
    }

    public var macAddressBytes: Data? {
        guard !macAddressHex.isEmpty else { return nil }
        return Data(hexEncoded: macAddressHex)
    }

    public var powerState: DSConsolePowerState {
        let upper = status.uppercased()
        if upper.contains("ONLINE") || upper.contains("ACTIVE") || upper.contains("READY") || upper == "ON" {
            return .ready
        }
        if upper.contains("STANDBY") || upper.contains("REST") || upper.contains("SLEEP") {
            return .standby
        }
        return .unknown
    }
}

public enum DSPSNCloudService {
    private static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    private static let clientSecret = "mvaiZkRsAsI1IBkY"
    public static let redirectURI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    private static let tokenEndpoint = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"
    private static let scopes = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"
    private static let requestTimeout: TimeInterval = 15

    private static var basicAuthorizationHeader: String {
        let raw = "\(clientID):\(clientSecret)"
        return "Basic \(Data(raw.utf8).base64EncodedString())"
    }

    /// Generates an official Remote Play OAuth2 login URL with unique client DUID.
    public static func buildLoginURL() -> URL {
        var rand = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, rand.count, &rand) != errSecSuccess {
            for i in 0..<rand.count { rand[i] = UInt8.random(in: 0...255) }
        }
        let duid = "0000000700410080" + rand.map { String(format: "%02x", $0) }.joined()

        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "auth.api.sonyentertainmentnetwork.com"
        comps.path = "/2.0/oauth/authorize"
        comps.queryItems = [
            URLQueryItem(name: "service_entity", value: "urn:service-entity:psn"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "duid", value: duid),
            URLQueryItem(name: "request_locale", value: signInLocale()),
            URLQueryItem(name: "ui", value: "pr"),
            URLQueryItem(name: "service_logo", value: "ps"),
            URLQueryItem(name: "layout_type", value: "popup"),
            URLQueryItem(name: "smcid", value: "remoteplay"),
            URLQueryItem(name: "prompt", value: "always"),
            URLQueryItem(name: "PlatformPrivacyWs1", value: "minimal")
        ]
        return comps.url ?? URL(fileURLWithPath: "/")
    }

    /// Language of the Sony sign-in page, from the Mac's first preferred language: "ru-RU" → "ru_RU".
    /// A language without a region takes the Mac's region; "en_US" when nothing usable is set.
    static func signInLocale(preferredLanguages: [String] = Locale.preferredLanguages,
                             systemRegion: String? = Locale.current.region?.identifier) -> String {
        func isTwoLetters(_ code: String) -> Bool {
            code.count == 2 && code.allSatisfy { $0.isASCII && $0.isLetter }
        }
        guard let first = preferredLanguages.first else { return "en_US" }
        let locale = Locale(identifier: first)
        guard let language = locale.language.languageCode?.identifier.lowercased(), isTwoLetters(language) else {
            return "en_US"
        }
        let region = [locale.region?.identifier, systemRegion].compactMap { $0 }.first(where: isTwoLetters) ?? "US"
        return "\(language)_\(region.uppercased())"
    }

    /// Extracts OAuth2 `code` parameter from the redirected URL (with or without scheme) or raw pasted code string.
    public static func extractAuthorizationCode(from urlOrString: String) -> String? {
        let trimmed = urlOrString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidates = trimmed.contains("://") ? [trimmed] : ["https://\(trimmed)", trimmed]
        for candidate in candidates {
            if (candidate.contains("?") || candidate.contains("code=")),
               let url = URL(string: candidate),
               let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
               !code.isEmpty {
                return code
            }
        }

        if !trimmed.contains("://")
            && !trimmed.contains(" ")
            && !trimmed.contains("/")
            && !trimmed.contains("?")
            && !trimmed.contains("&")
            && !trimmed.contains("=")
            && trimmed.count >= 4 {
            return trimmed
        }
        return nil
    }

    /// Converts a numeric 64-bit PSN User ID string into the 8-byte little-endian Base64 Account ID.
    public static func encodeAccountIDBase64(fromDecimalUserID decimalString: String) -> String? {
        let cleaned = decimalString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt64(cleaned) else { return nil }
        var le = value.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Data($0) }
        return bytes.base64EncodedString()
    }

    private static func parseExpiresIn(_ raw: Any?) -> TimeInterval {
        if let i = raw as? Int, i > 0 { return TimeInterval(i) }
        if let n = raw as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
        if let s = raw as? String, let d = Double(s), d > 0 { return d }
        return 3600
    }

    private static func parseDecimalString(_ raw: Any?) -> String? {
        if let s = raw as? String, !s.isEmpty { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    /// Exchanges an authorization `code` for access/refresh tokens and resolves the 8-byte PSN Account ID.
    public static func exchangeAuthorizationCode(_ code: String) async throws -> DSPSNCredentials {
        guard let url = URL(string: tokenEndpoint) else {
            throw DualStreamError.invalidState("Endpoint OAuth PSN invalide")
        }

        var req = URLRequest(url: url, timeoutInterval: requestTimeout)
        req.httpMethod = "POST"
        req.setValue(basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "redirect_uri", value: redirectURI)
        ]
        req.httpBody = Data((form.percentEncodedQuery ?? "").utf8)

        let (tokenData, tokenResp) = try await URLSession.shared.data(for: req)
        guard let http = tokenResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw DualStreamError.authenticationFailed("Échec d'authentification OAuth PSN")
        }

        guard let json = try JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              let refreshToken = json["refresh_token"] as? String else {
            throw DualStreamError.authenticationFailed("Jetons OAuth PSN absents de la réponse")
        }
        let expiresAt = Date().addingTimeInterval(parseExpiresIn(json["expires_in"]))

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encodedToken = accessToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? accessToken
        guard let infoURL = URL(string: "\(tokenEndpoint)/\(encodedToken)") else {
            throw DualStreamError.authenticationFailed("URL de vérification du jeton PSN invalide")
        }
        var infoReq = URLRequest(url: infoURL, timeoutInterval: requestTimeout)
        infoReq.httpMethod = "GET"
        infoReq.setValue(basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        infoReq.setValue("application/json", forHTTPHeaderField: "Accept")

        let (infoData, infoResp) = try await URLSession.shared.data(for: infoReq)
        guard let infoHTTP = infoResp as? HTTPURLResponse, (200...299).contains(infoHTTP.statusCode),
              let infoJSON = try JSONSerialization.jsonObject(with: infoData) as? [String: Any],
              let userIDStr = parseDecimalString(infoJSON["user_id"]),
              let accountIDB64 = encodeAccountIDBase64(fromDecimalUserID: userIDStr) else {
            throw DualStreamError.authenticationFailed("Impossible d'extraire l'identifiant PSN (Account ID)")
        }

        return DSPSNCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            accountIDBase64: accountIDB64,
            userIDDecimal: userIDStr
        )
    }

    /// Refreshes an expired PSN OAuth2 access token using its `refreshToken`.
    public static func refreshCredentials(_ existing: DSPSNCredentials) async throws -> DSPSNCredentials {
        guard let url = URL(string: tokenEndpoint) else {
            throw DualStreamError.invalidState("Endpoint OAuth PSN invalide")
        }

        var req = URLRequest(url: url, timeoutInterval: requestTimeout)
        req.httpMethod = "POST"
        req.setValue(basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: existing.refreshToken),
            URLQueryItem(name: "scope", value: scopes)
        ]
        req.httpBody = Data((form.percentEncodedQuery ?? "").utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw DualStreamError.networkFailure("Réponse réseau invalide lors du renouvellement PSN")
        }
        if http.statusCode == 400 || http.statusCode == 401 || http.statusCode == 403 {
            throw DualStreamError.authenticationFailed("Session PSN expirée, veuillez vous reconnecter")
        }
        guard (200...299).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String else {
            throw DualStreamError.networkFailure("Échec temporaire du renouvellement du jeton PSN (HTTP \(http.statusCode))")
        }

        let newRefresh = (json["refresh_token"] as? String) ?? existing.refreshToken

        return DSPSNCredentials(
            accessToken: accessToken,
            refreshToken: newRefresh,
            expiresAt: Date().addingTimeInterval(parseExpiresIn(json["expires_in"])),
            accountIDBase64: existing.accountIDBase64,
            userIDDecimal: existing.userIDDecimal
        )
    }

    /// Public profile of the signed-in account (online ID and avatar), for display only. Never throws:
    /// missing fields just leave the card with initials.
    /// The Remote Play token is accepted by the community profile service (`profile2`), not by the newer
    /// `m.np` userProfile API (403), so `profile2` comes first.
    public static func fetchProfile(accessToken: String, userIDDecimal: String) async -> DSPSNProfile? {
        var onlineID: String?
        var avatar: URL?
        let candidates = [
            "https://us-prof.np.community.playstation.net/userProfile/v1/users/me/profile2?fields=onlineId,avatarUrls,personalDetail(@default,profilePictureUrls)&avatarSizes=m,xl&profilePictureSizes=m,xl",
        ] + (userIDDecimal.allSatisfy(\.isNumber) && !userIDDecimal.isEmpty
             ? ["https://m.np.playstation.com/api/userProfile/v1/internal/users/\(userIDDecimal)/profiles"] : [])
        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            var req = URLRequest(url: url, timeoutInterval: requestTimeout)
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let profile = (json["profile"] as? [String: Any]) ?? json
            onlineID = onlineID ?? (profile["onlineId"] as? String)
            // The profile picture (a photo the user set) comes first; the PSN avatar is the fallback.
            // Only the picture URL is kept from personalDetail: names are never read or stored.
            avatar = avatar ?? profilePictureURL(from: profile) ?? profileAvatarURL(from: profile)
            if onlineID != nil && avatar != nil { break }
        }
        if onlineID == nil {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "/")
            if let encoded = accessToken.addingPercentEncoding(withAllowedCharacters: allowed),
               let url = URL(string: "\(tokenEndpoint)/\(encoded)") {
                var req = URLRequest(url: url, timeoutInterval: requestTimeout)
                req.setValue(basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    onlineID = (json["online_id"] as? String) ?? (json["onlineId"] as? String)
                }
            }
        }
        guard let onlineID, !onlineID.isEmpty else { return nil }
        return DSPSNProfile(onlineID: onlineID, avatarURL: avatar?.absoluteString, fetchedAt: Date())
    }

    /// Largest profile picture (`personalDetail.profilePictureUrls: [{size, profilePictureUrl}]`), as HTTPS.
    static func profilePictureURL(from profile: [String: Any]) -> URL? {
        guard let entries = (profile["personalDetail"] as? [String: Any])?["profilePictureUrls"] as? [[String: Any]] else { return nil }
        return profileAvatarURL(from: ["avatarUrls": entries.map { e -> [String: Any] in
            ["size": e["size"] ?? "", "avatarUrl": e["profilePictureUrl"] ?? ""]
        }])
    }

    /// Largest avatar of a profile answer, as HTTPS. Accepts `avatarUrls: [{size, avatarUrl}]` (profile2,
    /// served as http:// but also available over https) and `avatars: [{size, url}]` (userProfile v1).
    static func profileAvatarURL(from json: [String: Any]) -> URL? {
        let order = ["xl": 4, "l": 3, "m": 2, "s": 1]
        let entries = ((json["avatarUrls"] as? [[String: Any]]) ?? []) + ((json["avatars"] as? [[String: Any]]) ?? [])
        let best = entries
            .compactMap { a -> (Int, URL)? in
                guard let raw = (a["avatarUrl"] as? String) ?? (a["url"] as? String),
                      var comps = URLComponents(string: raw), let host = comps.host,
                      host.hasSuffix("playstation.net") || host.hasSuffix("playstation.com") || comps.scheme == "https"
                else { return nil }
                if comps.scheme == "http" { comps.scheme = "https" }
                guard comps.scheme == "https", let url = comps.url else { return nil }
                return (order[(a["size"] as? String ?? "").lowercased()] ?? 0, url)
            }
            .max { $0.0 < $1.0 }
        return best?.1
    }

    /// Lists PlayStation 5 & PlayStation 4 consoles registered to the signed-in PSN account via Sony Cloud Navigation API.
    public static func fetchCloudConsoles(accessToken: String) async throws -> [DSCloudConsoleEntry] {
        async let ps5Result = Result(catchingAsync: { try await fetchCloudConsoles(accessToken: accessToken, platformQuery: "PS5", isPS5: true) })
        async let ps4Result = Result(catchingAsync: { try await fetchCloudConsoles(accessToken: accessToken, platformQuery: "PS4", isPS5: false) })
        let (ps5, ps4) = await (ps5Result, ps4Result)

        var combined: [DSCloudConsoleEntry] = []
        var authError: Error?
        var firstError: Error?
        for result in [ps5, ps4] {
            switch result {
            case .success(let entries):
                combined += entries
            case .failure(let error):
                if case DualStreamError.authenticationFailed = error {
                    authError = error
                }
                firstError = firstError ?? error
            }
        }
        if let authError, combined.isEmpty { throw authError }
        if case .failure = ps5, case .failure = ps4, let firstError { throw firstError }

        var seen = Set<String>()
        var deduped: [DSCloudConsoleEntry] = []
        for entry in combined {
            let key = entry.macAddressHex.isEmpty ? entry.duid : entry.macAddressHex
            if seen.insert(key).inserted {
                deduped.append(entry)
            }
        }
        return deduped
    }

    private static func fetchCloudConsoles(
        accessToken: String,
        platformQuery: String,
        isPS5: Bool
    ) async throws -> [DSCloudConsoleEntry] {
        let urlStr = "https://web.np.playstation.com/api/cloudAssistedNavigation/v2/users/me/clients?platform=\(platformQuery)&includeFields=device&limit=10&offset=0"
        guard let url = URL(string: urlStr) else { return [] }

        var req = URLRequest(url: url, timeoutInterval: requestTimeout)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { return [] }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw DualStreamError.authenticationFailed("Session PSN expirée (HTTP \(http.statusCode))")
        }
        guard (200...299).contains(http.statusCode) else {
            throw DualStreamError.networkFailure("Liste des consoles PSN indisponible (HTTP \(http.statusCode))")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clients = root["clients"] as? [[String: Any]] else {
            return []
        }

        var entries: [DSCloudConsoleEntry] = []
        for item in clients {
            let device = item["device"] as? [String: Any]
            let rawMac = (item["macAddress"] as? String)
                ?? (device?["macAddress"] as? String)
                ?? ""
            let mac = rawMac
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
                .lowercased()
            let rawDuid = ((item["duid"] as? String) ?? (device?["duid"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Never invent a random UUID: holepunch requires a real DUID; cards need deterministic identity.
            guard !rawDuid.isEmpty || !mac.isEmpty else { continue }
            let duid = rawDuid.isEmpty ? "mac-\(mac)" : rawDuid

            let rawName = (item["name"] as? String)
                ?? (device?["name"] as? String)
                ?? (device?["modelName"] as? String)
                ?? (isPS5 ? "PlayStation 5" : "PlayStation 4")
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (isPS5 ? "PlayStation 5" : "PlayStation 4")
                : rawName
            let status = (item["status"] as? String)
                ?? (device?["status"] as? String)
                ?? (item["onlineStatus"] as? String)
                ?? "unknown"

            entries.append(DSCloudConsoleEntry(
                duid: duid,
                name: name,
                status: status,
                macAddressHex: mac,
                isPS5: isPS5
            ))
        }
        return entries
    }
}

fileprivate extension Result where Failure == Error {
    init(catchingAsync body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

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

public struct DSCloudConsoleEntry: Identifiable, Hashable, Sendable {
    public var id: String { duid }
    public var duid: String
    public var name: String
    public var status: String
    public var macAddressHex: String

    public init(duid: String, name: String, status: String, macAddressHex: String) {
        self.duid = duid
        self.name = name
        self.status = status
        self.macAddressHex = macAddressHex
    }
}

public enum DSPSNCloudService {
    private static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    private static let clientSecret = "mvaiZkRsAsI1IBkY"
    public static let redirectURI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    private static let tokenEndpoint = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"
    private static let scopes = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"

    private static var basicAuthorizationHeader: String {
        let raw = "\(clientID):\(clientSecret)"
        return "Basic \(Data(raw.utf8).base64EncodedString())"
    }

    /// Generates an official Remote Play OAuth2 login URL with unique client DUID.
    public static func buildLoginURL() -> URL {
        var rand = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, rand.count, &rand)
        let duid = "0000000700410080" + rand.map { String(format: "%02x", $0) }.joined()

        var comps = URLComponents(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "service_entity", value: "urn:service-entity:psn"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "duid", value: duid),
            URLQueryItem(name: "request_locale", value: "fr_FR"),
            URLQueryItem(name: "ui", value: "pr"),
            URLQueryItem(name: "service_logo", value: "ps"),
            URLQueryItem(name: "layout_type", value: "popup"),
            URLQueryItem(name: "smcid", value: "remoteplay"),
            URLQueryItem(name: "prompt", value: "always"),
            URLQueryItem(name: "PlatformPrivacyWs1", value: "minimal")
        ]
        return comps.url!
    }

    /// Extracts OAuth2 `code` parameter from the redirected URL or raw pasted code string.
    public static func extractAuthorizationCode(from urlOrString: String) -> String? {
        let trimmed = urlOrString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed),
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
           !code.isEmpty {
            return code
        }

        if !trimmed.contains("://") && !trimmed.contains(" ") && trimmed.count >= 4 {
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

    /// Exchanges an authorization `code` for access/refresh tokens and resolves the 8-byte PSN Account ID.
    public static func exchangeAuthorizationCode(_ code: String) async throws -> DSPSNCredentials {
        guard let url = URL(string: tokenEndpoint) else {
            throw DualStreamError.invalidState("Endpoint OAuth PSN invalide")
        }

        var req = URLRequest(url: url)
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
            throw DualStreamError.pairingFailed("Échec d'authentification OAuth PSN")
        }

        guard let json = try JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              let refreshToken = json["refresh_token"] as? String else {
            throw DualStreamError.pairingFailed("Jetons OAuth PSN absents de la réponse")
        }
        let expiresIn = (json["expires_in"] as? Int) ?? 3600
        let expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))

        // Query token info endpoint to retrieve numeric `user_id`
        guard let infoURL = URL(string: "\(tokenEndpoint)/\(accessToken)") else {
            throw DualStreamError.pairingFailed("URL de vérification du jeton PSN invalide")
        }
        var infoReq = URLRequest(url: infoURL)
        infoReq.httpMethod = "GET"
        infoReq.setValue(basicAuthorizationHeader, forHTTPHeaderField: "Authorization")
        infoReq.setValue("application/json", forHTTPHeaderField: "Accept")

        let (infoData, infoResp) = try await URLSession.shared.data(for: infoReq)
        guard let infoHTTP = infoResp as? HTTPURLResponse, (200...299).contains(infoHTTP.statusCode),
              let infoJSON = try JSONSerialization.jsonObject(with: infoData) as? [String: Any],
              let userIDStr = infoJSON["user_id"] as? String,
              let accountIDB64 = encodeAccountIDBase64(fromDecimalUserID: userIDStr) else {
            throw DualStreamError.pairingFailed("Impossible d'extraire l'identifiant PSN (Account ID)")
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

        var req = URLRequest(url: url)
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
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String else {
            throw DualStreamError.pairingFailed("Échec du renouvellement du jeton PSN")
        }

        let newRefresh = (json["refresh_token"] as? String) ?? existing.refreshToken
        let expiresIn = (json["expires_in"] as? Int) ?? 3600

        return DSPSNCredentials(
            accessToken: accessToken,
            refreshToken: newRefresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
            accountIDBase64: existing.accountIDBase64,
            userIDDecimal: existing.userIDDecimal
        )
    }

    /// Lists PlayStation 5 consoles registered to the signed-in PSN account via Sony Cloud Navigation API.
    public static func fetchCloudConsoles(accessToken: String) async throws -> [DSCloudConsoleEntry] {
        let urlStr = "https://web.np.playstation.com/api/cloudAssistedNavigation/v2/users/me/clients?platform=PS5&includeFields=device&limit=10&offset=0"
        guard let url = URL(string: urlStr) else { return [] }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clients = root["clients"] as? [[String: Any]] else {
            return []
        }

        var entries: [DSCloudConsoleEntry] = []
        for item in clients {
            let duid = (item["duid"] as? String) ?? UUID().uuidString
            let name = (item["name"] as? String) ?? "PlayStation 5"
            let status = (item["status"] as? String) ?? "unknown"
            let mac = ((item["macAddress"] as? String) ?? "").replacingOccurrences(of: ":", with: "").lowercased()
            entries.append(DSCloudConsoleEntry(duid: duid, name: name, status: status, macAddressHex: mac))
        }
        return entries
    }
}

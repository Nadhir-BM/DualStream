import Foundation
import CChiaki

public struct PSNAuthTokens: Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var accountIDBase64: String?

    public init(accessToken: String, refreshToken: String, expiresAt: Date, accountIDBase64: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountIDBase64 = accountIDBase64
    }

    public var needsRefresh: Bool {
        Date().addingTimeInterval(60) >= expiresAt
    }
}

public struct PSNRemoteConsole: Identifiable, Codable, Hashable, Sendable {
    public var id: String { duid }
    public var duid: String
    public var name: String
    public var isPS5: Bool
    public var remotePlayEnabled: Bool

    public var target: ChiakiConsoleTarget {
        isPS5 ? .ps5_1 : .ps4_10
    }
}

public final class PSNAuthService: Sendable {
    public static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    public static let clientSecret = "mvaiZkRsAsI1IBkY"
    public static let redirectURLString = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    public static let tokenURL = URL(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token")!

    private var basicAuthHeader: String {
        let creds = "\(Self.clientID):\(Self.clientSecret)"
        return "Basic " + Data(creds.utf8).base64EncodedString()
    }

    public init() {}

    public func buildLoginURL() -> URL {
        var duidBuffer = [CChar](repeating: 0, count: Int(CHIAKI_DUID_STR_SIZE))
        var duidSize = duidBuffer.count
        chiaki_holepunch_generate_client_device_uid(&duidBuffer, &duidSize)
        let duid = String(cString: duidBuffer)

        let raw = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize"
            + "?service_entity=urn:service-entity:psn"
            + "&response_type=code"
            + "&client_id=\(Self.clientID)"
            + "&redirect_uri=\(Self.redirectURLString)"
            + "&scope=psn:clientapp%20referenceDataService:countryConfig.read%20pushNotification:webSocket.desktop.connect%20sessionManager:remotePlaySession.system.update"
            + "&request_locale=en_US"
            + "&ui=pr"
            + "&service_logo=ps"
            + "&layout_type=popup"
            + "&smcid=remoteplay"
            + "&prompt=always"
            + "&PlatformPrivacyWs1=minimal"
            + "&duid=\(duid)&"
        return URL(string: raw)!
    }

    public func extractRedirectCode(from urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.redirectURLString),
              let components = URLComponents(string: trimmed),
              let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty else {
            return nil
        }
        return code
    }

    public func exchangeAuthorizationCode(_ code: String) async throws -> PSNAuthTokens {
        let scope = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"
        let body = "grant_type=authorization_code&code=\(urlEncode(code))&scope=\(urlEncode(scope))&redirect_uri=\(urlEncode(Self.redirectURLString))&"
        let tokenResponse = try await postTokenRequest(body: body)
        let accountID = try await fetchAccountIDBase64(accessToken: tokenResponse.accessToken)
        return PSNAuthTokens(
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn)),
            accountIDBase64: accountID
        )
    }

    public func refreshTokens(refreshToken: String, existingAccountID: String?) async throws -> PSNAuthTokens {
        let scope = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"
        let body = "grant_type=refresh_token&refresh_token=\(urlEncode(refreshToken))&scope=\(urlEncode(scope))&redirect_uri=\(urlEncode(Self.redirectURLString))&"
        let tokenResponse = try await postTokenRequest(body: body)
        return PSNAuthTokens(
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn)),
            accountIDBase64: existingAccountID
        )
    }

    public func listRemoteConsoles(accessToken: String, logger: ChiakiLogger) async -> [PSNRemoteConsole] {
        _ = try? ChiakiLibrary.initialize()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var results: [PSNRemoteConsole] = []
                for consoleType in [CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5, CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS4] {
                    var devicesPtr: UnsafeMutablePointer<ChiakiHolepunchDeviceInfo>? = nil
                    var count: Int = 0
                    let err = accessToken.withCString { tokenPtr in
                        logger.withCLog { logPtr in
                            chiaki_holepunch_list_devices(tokenPtr, consoleType, &devicesPtr, &count, logPtr)
                        }
                    }
                    if err == CHIAKI_ERR_SUCCESS, let devicesPtr, count > 0 {
                        for i in 0..<count {
                            var dev = devicesPtr[i]
                            let name = withUnsafePointer(to: &dev.device_name) {
                                $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) }
                            }
                            let duidBytes = withUnsafeBytes(of: &dev.device_uid) { Data($0) }
                            let duidHex = duidBytes.map { String(format: "%02x", $0) }.joined()
                            results.append(PSNRemoteConsole(
                                duid: duidHex,
                                name: name,
                                isPS5: dev.type == CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5,
                                remotePlayEnabled: dev.remoteplay_enabled
                            ))
                        }
                    }
                    if devicesPtr != nil {
                        chiaki_holepunch_free_device_list(&devicesPtr)
                    }
                }
                continuation.resume(returning: results)
            }
        }
    }

    private struct TokenJSON: Decodable {
        let access_token: String
        let refresh_token: String
        let expires_in: Int

        var accessToken: String { access_token }
        var refreshToken: String { refresh_token }
        var expiresIn: Int { expires_in }
    }

    private struct TokenInfoJSON: Decodable {
        let user_id: String
    }

    private func postTokenRequest(body: String) async throws -> TokenJSON {
        var req = URLRequest(url: Self.tokenURL)
        req.httpMethod = "POST"
        req.setValue(basicAuthHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "Erreur HTTP PSN"
            throw ChiakiCoreError.invalidInput("Échec OAuth2 PSN: \(text)")
        }
        return try JSONDecoder().decode(TokenJSON.self, from: data)
    }

    private func fetchAccountIDBase64(accessToken: String) async throws -> String {
        let url = Self.tokenURL.appendingPathComponent(accessToken)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(basicAuthHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "Erreur HTTP PSN"
            throw ChiakiCoreError.invalidInput("Impossible de récupérer l'Account-ID PSN: \(text)")
        }
        let info = try JSONDecoder().decode(TokenInfoJSON.self, from: data)
        guard let userIDInt = UInt64(info.user_id) else {
            throw ChiakiCoreError.invalidInput("user_id PSN invalide: \(info.user_id)")
        }
        var le = userIDInt.littleEndian
        return withUnsafeBytes(of: &le) { Data($0).base64EncodedString() }
    }

    private func urlEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

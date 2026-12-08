import Foundation
import CryptoKit
import DualStreamKit

/// Opens the PS4 Remote Play ports on a Freebox through the official Freebox OS API.
///
/// The Freebox refuses UPnP requests made on behalf of another device (error 606), so the Mac
/// cannot open ports for the PS4 that way. The Freebox API can, once the user approves
/// DualStream on the Freebox Server screen (one time; the app token is then kept).
enum FreeboxClient {
    static let appID = "com.nadhir.dualstream"
    private static let host = URL(string: "http://mafreebox.freebox.fr")!

    enum Failure: LocalizedError {
        case notFreebox
        case denied
        case timeout
        case missingSettingsPermission
        case api(code: String?, message: String)

        var errorDescription: String? {
            switch self {
            case .notFreebox: return L("Aucune Freebox détectée sur ce réseau.")
            case .denied: return L("Autorisation refusée sur l'écran de la Freebox.")
            case .timeout: return L("Pas de réponse sur l'écran de la Freebox (délai dépassé).")
            case .missingSettingsPermission:
                return L("La Freebox n'autorise pas encore DualStream à modifier ses réglages. Sur mafreebox.freebox.fr : Paramètres de la Freebox → Gestion des accès → onglet Applications → DualStream → cochez « Modification des réglages de la Freebox », puis réessayez.")
            case .api(_, let message): return "Freebox : \(message)"
            }
        }
    }

    private struct Envelope<T: Decodable>: Decodable {
        let success: Bool
        let result: T?
        let msg: String?
        let error_code: String?
    }

    private struct Empty: Decodable {}

    // MARK: Discovery

    static func apiBase() async -> URL? {
        var req = URLRequest(url: host.appendingPathComponent("api_version"), timeoutInterval: 3)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["api_version"] as? String,
              let major = version.split(separator: ".").first,
              let base = json["api_base_url"] as? String else { return nil }
        return URL(string: "\(base)v\(major)/", relativeTo: host)?.absoluteURL
    }

    // MARK: Requests

    private static func call<T: Decodable>(_ base: URL, _ path: String, method: String = "GET",
                                           body: [String: Any]? = nil, session: String? = nil) async throws -> T {
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 8)
        req.httpMethod = method
        if let session { req.setValue(session, forHTTPHeaderField: "X-Fbx-App-Auth") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await URLSession.shared.data(for: req)
        let env = try JSONDecoder().decode(Envelope<T>.self, from: data)
        if env.success, let result = env.result { return result }
        if env.success, let empty = Empty() as? T { return empty }
        if env.error_code == "insufficient_rights" { throw Failure.missingSettingsPermission }
        throw Failure.api(code: env.error_code, message: env.msg ?? env.error_code ?? L("erreur inconnue"))
    }

    // MARK: Authorization

    /// Returns a valid session token. Asks for approval on the Freebox screen if no app token is stored.
    static func openSession(appToken storedToken: String?, onProgress: @escaping @Sendable (String) -> Void,
                            onNewToken: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let base = await apiBase() else { throw Failure.notFreebox }
        let normalizedStored = storedToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadStoredToken = (normalizedStored != nil && !normalizedStored!.isEmpty)
        var token: String? = hadStoredToken ? normalizedStored : nil
        if token == nil {
            struct Auth: Decodable { let app_token: String; let track_id: Int }
            let device = Host.current().localizedName ?? "Mac"
            let auth: Auth = try await call(base, "login/authorize/", method: "POST", body: [
                "app_id": appID, "app_name": "DualStream", "app_version": "1", "device_name": device
            ])
            onProgress(L("Sur l'écran de la Freebox Server, appuyez sur la flèche › pour autoriser DualStream…"))
            struct Track: Decodable { let status: String }
            let deadline = Date().addingTimeInterval(120)
            while true {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let track: Track = try await call(base, "login/authorize/\(auth.track_id)")
                switch track.status {
                case "granted":
                    token = auth.app_token
                    onNewToken(auth.app_token)
                case "denied": throw Failure.denied
                case "timeout": throw Failure.timeout
                default:
                    if Date() > deadline { throw Failure.timeout }
                    continue
                }
                break
            }
        }
        guard let activeToken = token, !activeToken.isEmpty else {
            throw Failure.api(code: "invalid_token", message: L("Jeton Freebox manquant."))
        }
        struct Challenge: Decodable { let challenge: String }
        let challenge: Challenge = try await call(base, "login/")
        let key = SymmetricKey(data: Data(activeToken.utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(challenge.challenge.utf8), using: key)
        let password = mac.map { String(format: "%02x", $0) }.joined()
        struct Session: Decodable { let session_token: String; let permissions: [String: Bool]? }
        let session: Session
        do {
            session = try await call(base, "login/session/", method: "POST", body: ["app_id": appID, "password": password])
        } catch Failure.api(let code, let message) where hadStoredToken && (
            code == "invalid_token" || code == "auth_required" || code == "unknown_app"
            || message.lowercased().contains("token") || message.lowercased().contains("invalid")
        ) {
            // Stored token revoked in Freebox OS: ask again once.
            return try await openSession(appToken: nil, onProgress: onProgress, onNewToken: onNewToken)
        }
        if session.permissions?["settings"] != true { throw Failure.missingSettingsPermission }
        return session.session_token
    }

    // MARK: Port forwarding

    /// Forwards the PS4 Remote Play ports to `lanIP` and keeps the PS4's address fixed (static DHCP lease).
    static func forwardPS4Ports(lanIP: String, mac: Data, label: String, session: String) async throws -> (ports: [String], shifted: Bool, portOffset: UInt16) {
        guard let base = await apiBase() else { throw Failure.notFreebox }
        // Shared IPv4 (Free's default on fibre): external ports are split into one of 4 slices
        // (1-16383, 16384-32767, 32768-49151, or 49152-65535). Compute an offset that fits the slice!
        struct Connection: Decodable { let ipv4_port_range: [Int]? }
        let connection: Connection? = try? await call(base, "connection/", session: session)
        let range = connection?.ipv4_port_range ?? [1, 65535]
        let minPort = range.count == 2 ? range[0] : 1
        let maxPort = range.count == 2 ? range[1] : 65535
        let portOffset = DSRemotePortMap.recommendedOffset(minExternalPort: minPort, maxExternalPort: maxPort) ?? DSRemotePortMap.defaultOffset
        let shifted = portOffset > 0
        struct Redir: Decodable { let id: Int; let lan_ip: String?; let wan_port_start: Int?; let ip_proto: String? }
        let existing: [Redir] = (try? await call(base, "fw/redir/", session: session)) ?? []
        var done: [String] = []
        for item in RemoteAccessHelper.ps4Ports {
            let proto = item.proto.lowercased()
            let port = Int(item.port)
            let wan = shifted ? Int(DSRemotePortMap.shifted(item.port, offset: portOffset)) : port
            let portLabel = shifted ? "\(item.proto) \(wan)→\(port)" : "\(item.proto) \(port)"
            if let old = existing.first(where: { $0.wan_port_start == wan && $0.ip_proto == proto }) {
                if old.lan_ip == lanIP { done.append(portLabel); continue }
                let _: Empty = try await call(base, "fw/redir/\(old.id)", method: "DELETE", session: session)
            }
            let _: Redir = try await call(base, "fw/redir/", method: "POST", body: [
                "enabled": true, "comment": "DualStream", "lan_port": port,
                "wan_port_start": wan, "wan_port_end": wan, "lan_ip": lanIP,
                "ip_proto": proto, "src_ip": "0.0.0.0"
            ], session: session)
            done.append(portLabel)
        }
        // Keep the PS4 on the same address so the forwarding stays valid (best effort).
        let macText = mac.map { String(format: "%02X", $0) }.joined(separator: ":")
        _ = try? await call(base, "dhcp/static_lease/", method: "POST", body: [
            "mac": macText, "ip": lanIP, "comment": "DualStream \(label)"
        ], session: session) as Empty
        return (done, shifted, portOffset)
    }
}

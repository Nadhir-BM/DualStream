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
        /// DualStream was never approved on this Freebox (or its approval was removed).
        case notAuthorized
        /// None of the ports this line may open fits (shared address with an unusual range).
        case noUsablePorts
        case api(code: String?, message: String)

        var errorDescription: String? {
            switch self {
            case .notFreebox: return L("Aucune Freebox détectée sur ce réseau.")
            case .denied: return L("Autorisation refusée sur l'écran de la Freebox.")
            case .timeout: return L("Pas de réponse sur l'écran de la Freebox (délai dépassé).")
            case .missingSettingsPermission:
                return L("La Freebox n'autorise pas encore DualStream à modifier ses réglages. Sur mafreebox.freebox.fr : Paramètres de la Freebox → Gestion des accès → onglet Applications → DualStream → cochez « Modification des réglages de la Freebox », puis réessayez.")
            case .notAuthorized: return L("DualStream n'est pas encore autorisé sur la Freebox.")
            case .noUsablePorts: return L("La plage de ports de votre ligne Free ne convient pas. Dans votre espace abonné Free, demandez une adresse IP fixe V4 full-stack (gratuit), redémarrez la Freebox, puis réessayez.")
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
        if env.success { throw Failure.api(code: nil, message: L("réponse vide")) }
        if env.error_code == "insufficient_rights" { throw Failure.missingSettingsPermission }
        throw Failure.api(code: env.error_code ?? "unknown", message: env.msg ?? env.error_code ?? L("erreur inconnue"))
    }

    // MARK: Authorization

    /// Returns a valid session token. Asks for approval on the Freebox screen if no app token is stored, unless
    /// `allowPrompt` is false (silent check): it then throws `notAuthorized`.
    static func openSession(appToken storedToken: String?, allowPrompt: Bool = true, onProgress: @escaping @Sendable (String) -> Void,
                            onNewToken: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let base = await apiBase() else { throw Failure.notFreebox }
        let normalizedStored = storedToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadStoredToken = (normalizedStored != nil && !normalizedStored!.isEmpty)
        var token: String? = hadStoredToken ? normalizedStored : nil
        if token == nil {
            guard allowPrompt else { throw Failure.notAuthorized }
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
            return try await openSession(appToken: nil, allowPrompt: allowPrompt, onProgress: onProgress, onNewToken: onNewToken)
        }
        if session.permissions?["settings"] != true { throw Failure.missingSettingsPermission }
        return session.session_token
    }

    // MARK: Port forwarding

    /// A port forwarding rule of the Freebox.
    struct Redirection: Decodable, Equatable, Sendable {
        let id: Int
        var lan_ip: String?
        var lan_port: Int?
        var wan_port_start: Int?
        var ip_proto: String?
        var enabled: Bool?
    }

    struct Lease: Decodable, Equatable, Sendable {
        let id: String
        var mac: String?
        var ip: String?
        var comment: String?
    }

    private struct Connection: Decodable {
        let ipv4: String?
        let ipv4_port_range: [Int]?
    }

    private struct LANHost: Decodable {
        struct Link: Decodable { let id: String?; let type: String? }
        struct Address: Decodable { let addr: String?; let af: String? }
        let l2ident: Link?
        let l3connectivities: [Address]?
    }

    /// What is already configured on the Freebox for one console. Reading it changes nothing.
    struct Audit: Equatable, Sendable {
        enum Access: Equatable, Sendable { case granted, notAuthorized, missingPermission, failed(String) }
        var boxName: String
        var access: Access
        /// Ports still closed, e.g. "TCP 49295". Empty when unknown (no access).
        var missingPorts: [String] = []
        var hasFixedAddress = false
        var publicAddress: String?
        var portOffset: UInt16 = 0
        var isComplete: Bool { access == .granted && missingPorts.isEmpty && hasFixedAddress }
    }

    /// Offset added to the ports on the Internet side. With a shared IPv4 (Free's default on fibre), a line
    /// only owns one slice: 1-16383, 16384-32767, 32768-49151 or 49152-65535.
    static func portOffset(range: [Int]?) -> UInt16? {
        guard let range, range.count == 2 else { return DSRemotePortMap.defaultOffset }
        return DSRemotePortMap.recommendedOffset(minExternalPort: range[0], maxExternalPort: range[1])
    }

    static func wanPort(_ port: UInt16, offset: UInt16) -> Int {
        offset == 0 ? Int(port) : Int(DSRemotePortMap.shifted(port, offset: offset))
    }

    static func isInPlace(_ rule: Redirection, port: UInt16, lanIP: String) -> Bool {
        rule.lan_ip == lanIP && rule.lan_port == Int(port) && rule.enabled != false
    }

    static func missingPorts(in rules: [Redirection], lanIP: String, offset: UInt16) -> [String] {
        RemoteAccessHelper.ps4Ports.compactMap { item in
            let wan = wanPort(item.port, offset: offset), proto = item.proto.lowercased()
            let found = rules.contains { $0.wan_port_start == wan && $0.ip_proto == proto && isInPlace($0, port: item.port, lanIP: lanIP) }
            return found ? nil : "\(item.proto) \(wan)"
        }
    }

    /// MAC address the Freebox sees for `lanIP`. A PS4 on Wi-Fi announces its Ethernet MAC in discovery, so the
    /// announced one cannot be used to reserve its address.
    private static func networkMAC(of lanIP: String, base: URL, session: String) async -> String? {
        let hosts: [LANHost]? = try? await call(base, "lan/browser/pub/", session: session)
        let host = hosts?.first { $0.l3connectivities?.contains { $0.af == "ipv4" && $0.addr == lanIP } == true }
        guard host?.l2ident?.type == "mac_address", let mac = host?.l2ident?.id, !mac.isEmpty else { return nil }
        return mac.uppercased()
    }

    /// Looks at what is already set up for the console. Never prompts, never changes the box. nil = no Freebox here.
    static func audit(lanIP: String, mac: Data, appToken: String?) async -> Audit? {
        guard let base = await apiBase() else { return nil }
        var audit = Audit(boxName: "Freebox", access: .granted)
        do {
            let session = try await openSession(appToken: appToken, allowPrompt: false, onProgress: { _ in }, onNewToken: { _ in })
            let connection: Connection = try await call(base, "connection/", session: session)
            audit.publicAddress = connection.ipv4
            guard let offset = portOffset(range: connection.ipv4_port_range) else { throw Failure.noUsablePorts }
            audit.portOffset = offset
            let rules: [Redirection] = try await list(base, "fw/redir/", session: session)
            audit.missingPorts = missingPorts(in: rules, lanIP: lanIP, offset: offset)
            let leases: [Lease] = try await list(base, "dhcp/static_lease/", session: session)
            let realMAC = await networkMAC(of: lanIP, base: base, session: session) ?? macText(mac)
            audit.hasFixedAddress = leases.contains { $0.mac?.uppercased() == realMAC && $0.ip == lanIP }
        } catch Failure.notAuthorized {
            audit.access = .notAuthorized
        } catch Failure.missingSettingsPermission {
            audit.access = .missingPermission
        } catch {
            audit.access = .failed(error.localizedDescription)
        }
        return audit
    }

    private static func macText(_ mac: Data) -> String {
        mac.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// A list the Freebox leaves out of its answer when it is empty.
    private static func list<T: Decodable>(_ base: URL, _ path: String, session: String) async throws -> [T] {
        do {
            return try await call(base, path, session: session)
        } catch Failure.api(nil, _) {
            return []
        }
    }

    /// Forwards the PS4 Remote Play ports to `lanIP` and keeps the PS4's address fixed (static DHCP lease).
    static func forwardPS4Ports(lanIP: String, mac: Data, label: String, session: String) async throws
        -> (ports: [String], shifted: Bool, portOffset: UInt16, publicAddress: String?) {
        guard let base = await apiBase() else { throw Failure.notFreebox }
        let connection: Connection? = try? await call(base, "connection/", session: session)
        guard let offset = portOffset(range: connection?.ipv4_port_range) else { throw Failure.noUsablePorts }
        let existing: [Redirection] = try await list(base, "fw/redir/", session: session)
        var done: [String] = []
        for item in RemoteAccessHelper.ps4Ports {
            let proto = item.proto.lowercased()
            let wan = wanPort(item.port, offset: offset)
            let portLabel = offset > 0 ? "\(item.proto) \(wan)→\(item.port)" : "\(item.proto) \(item.port)"
            if let old = existing.first(where: { $0.wan_port_start == wan && $0.ip_proto == proto }) {
                if isInPlace(old, port: item.port, lanIP: lanIP) { done.append(portLabel); continue }
                let _: Empty = try await call(base, "fw/redir/\(old.id)", method: "DELETE", session: session)
            }
            let _: Redirection = try await call(base, "fw/redir/", method: "POST", body: [
                "enabled": true, "comment": "DualStream", "lan_port": Int(item.port),
                "wan_port_start": wan, "wan_port_end": wan, "lan_ip": lanIP,
                "ip_proto": proto, "src_ip": "0.0.0.0"
            ], session: session)
            done.append(portLabel)
        }
        await reserveAddress(lanIP: lanIP, mac: mac, label: label, base: base, session: session)
        return (done, offset > 0, offset, connection?.ipv4)
    }

    /// Keeps the PS4 on the same address so the forwarding stays valid (best effort).
    private static func reserveAddress(lanIP: String, mac: Data, label: String, base: URL, session: String) async {
        let realMAC = await networkMAC(of: lanIP, base: base, session: session) ?? macText(mac)
        let leases: [Lease] = (try? await list(base, "dhcp/static_lease/", session: session)) ?? []
        if leases.contains(where: { $0.mac?.uppercased() == realMAC && $0.ip == lanIP }) { return }
        // Only DualStream's own reservations are replaced: the one for this address made with the MAC announced
        // by the console (earlier versions), or this console's reservation for an address it no longer has.
        for old in leases where old.comment?.hasPrefix("DualStream") == true
            && (old.ip == lanIP || old.mac?.uppercased() == realMAC) {
            _ = try? await call(base, "dhcp/static_lease/\(old.id)", method: "DELETE", session: session) as Empty
        }
        _ = try? await call(base, "dhcp/static_lease/", method: "POST", body: [
            "mac": realMAC, "ip": lanIP, "comment": "DualStream \(label)"
        ], session: session) as Empty
    }
}

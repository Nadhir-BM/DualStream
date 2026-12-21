import Foundation
import Darwin
import Security

// MARK: - PSN "Remote Play over Internet" (UDP hole punching through PSN)

enum DSHolepunchPort: Sendable {
    case control
    case data
}

struct DSPSNCandidate: Sendable {
    enum Kind: String { case staticAddress = "STATIC", local = "LOCAL", stun = "STUN", derived = "DERIVED" }
    var kind: Kind
    var addr: String
    var mappedAddr: String
    var port: UInt16
    var mappedPort: UInt16
}

struct DSPSNConnectionRequest: Sendable {
    var sid: UInt32
    var peerSid: UInt32
    var skey: Data
    var natType: Int
    var candidates: [DSPSNCandidate]
    var localHashedID: Data
}

struct DSPSNSessionMessage: Sendable {
    var action: String
    var reqID: Int
    var connRequest: DSPSNConnectionRequest?
}

private struct DSPSNNotification {
    enum Kind: String {
        case sessionCreated = "psn:sessionManager:sys:remotePlaySession:created"
        case memberCreated = "psn:sessionManager:sys:rps:members:created"
        case customData1Updated = "psn:sessionManager:sys:rps:customData1:updated"
        case sessionMessageCreated = "psn:sessionManager:sys:rps:sessionMessage:created"
        case sessionDeleted = "psn:sessionManager:sys:remotePlaySession:deleted"
    }
    let kind: Kind
    let json: [String: Any]
}

final class DSPSNHolepunchSession: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private static let sessionTimeout: TimeInterval = 30
    private static let msgTypeRequest: UInt32 = 0x0600_0000
    private static let msgTypeResponse: UInt32 = 0x0700_0000
    private static let stunServers: [(String, UInt16)] = [
        ("stun.l.google.com", 19302), ("stun1.l.google.com", 19302), ("stun.moonlight-stream.org", 3478),
        ("stun2.l.google.com", 19302), ("stun3.l.google.com", 19302), ("stun4.l.google.com", 19302),
        ("stun.l.google.com", 19305), ("stun1.l.google.com", 19305)
    ]

    private let accessToken: String
    /// PS5: the DUID listed by PSN. PS4: PSN does not list PS4 consoles, so it is learned from the
    /// console joining the session (the "main PS4" of the account), as the official app does.
    private var _consoleDUIDHex: String
    private var consoleDUIDHex: String { stateLock.withLock { _consoleDUIDHex } }
    private let isPS5: Bool
    /// PSN online ID of the signed-in account (from the session-created notification): the PS4 wake
    /// endpoint is addressed by it.
    private var _onlineID = ""
    private let logger: DSTelemetryLogger?

    // Session identity
    private let pushContextID = UUID().uuidString.lowercased()
    private let sidLocal: UInt16 = UInt16.random(in: 1...UInt16.max)
    private var sidConsole: UInt16 = 0
    private let hashedIDLocal: Data = DSPSNHolepunchSession.randomBytes(20)
    private var hashedIDConsole = Data(count: 20)
    private var localReqID = 1

    private let stateLock = DSUnfairLock()
    private var _sessionID = ""
    private var _accountID: Int64 = 0
    private var _customData1 = Data(count: 16)
    private var _clientLocalIP = "10.0.2.15"
    private var _consoleAddress = ""
    private var _controlPort: UInt16 = 0
    private var _offerSocket: Int32 = -1
    private var _urlSession: URLSession?
    private var _webSocket: URLSessionWebSocketTask?
    private var _pingTimer: DispatchSourceTimer?
    private var _activeHTTPTask: URLSessionDataTask?
    private var _closed = false

    /// Regist material used by the PSN registration (`DSHandshakeCipher.psnRegistration`).
    let data1: Data = DSPSNHolepunchSession.randomBytes(16)
    let data2: Data = DSPSNHolepunchSession.randomBytes(16)
    var customData1: Data { stateLock.withLock { _customData1 } }
    var clientLocalIP: String { stateLock.withLock { _clientLocalIP } }
    var consoleAddress: String { stateLock.withLock { _consoleAddress } }
    var controlPort: UInt16 { stateLock.withLock { _controlPort } }

    // STUN state
    private var stunPortIncrement: Int?
    private var ourOffer: DSPSNSessionMessage?
    private var localCandidates: [DSPSNCandidate] = []

    // WebSocket / notifications
    private let notifCondition = NSCondition()
    private var notifications: [DSPSNNotification] = []
    private var webSocketOpen = false
    private var webSocketFailed: String?
    private var canceled = false
    private var autoAckOffers = false
    private var lastControlOfferSID: UInt32?

    init(accessToken: String, consoleDUIDHex: String, isPS5: Bool, logger: DSTelemetryLogger?) {
        self.accessToken = accessToken
        self._consoleDUIDHex = consoleDUIDHex.lowercased()
        self.isPS5 = isPS5
        self.logger = logger
        super.init()
    }

    deinit {
        close()
    }

    // MARK: Flow

    /// Opens the PSN push WebSocket and creates the remote play session.
    func createSession() throws {
        let fqdn = try fetchWebSocketFQDN()
        try openWebSocket(fqdn: fqdn)

        let bodyObj: [String: Any] = [
            "remotePlaySessions": [[
                "members": [[
                    "accountId": "me",
                    "deviceUniqueId": "me",
                    "platform": "me",
                    "pushContexts": [["pushContextId": pushContextID]]
                ]]
            ]]
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj, options: [.withoutEscapingSlashes])
        let body = String(data: bodyData, encoding: .utf8) ?? "{}"

        let (status, data) = try http(
            "POST",
            "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions",
            body: body,
            headers: ["Content-Type": "application/json; charset=utf-8"]
        )
        if status == 401 || status == 403 {
            throw DualStreamError.authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(status)"))
        }
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = json["remotePlaySessions"] as? [[String: Any]],
              let first = sessions.first,
              let sid = first["sessionId"] as? String, !sid.isEmpty else {
            throw DualStreamError.networkFailure(DSLf("PSN a refusé la création de la session distante (HTTP %@)", "\(status)"))
        }

        var parsedAccountID: Int64 = 0
        if let members = first["members"] as? [[String: Any]], let member = members.first {
            if let n = member["accountId"] as? NSNumber {
                parsedAccountID = n.int64Value
            } else if let s = member["accountId"] as? String, let v = Int64(s) {
                parsedAccountID = v
            }
        }
        guard parsedAccountID != 0 else {
            throw DualStreamError.networkFailure("Identifiant de compte PSN absent de la session")
        }
        stateLock.withLock {
            _sessionID = sid
            _accountID = parsedAccountID
        }

        var gotCreated = false, gotMember = false
        while !(gotCreated && gotMember) {
            let notif = try waitForNotification(
                [.sessionCreated, .memberCreated],
                timeout: Self.sessionTimeout,
                what: "la création de la session PSN"
            )
            if notif.kind == .sessionCreated {
                gotCreated = true
                if let online = Self.onlineID(fromSessionCreated: notif.json) {
                    stateLock.withLock { _onlineID = online }
                }
            } else {
                gotMember = true
            }
        }
        logger?.log(.info, category: "Internet", "Session PSN créée")
    }

    /// Asks PSN to wake the console's remote play service and waits for it to join the session.
    func startSession() throws {
        func askConsole() throws {
            if isPS5 { try sendPS5RemotePlayCommand() } else { try wakeMainPS4() }
        }
        try askConsole()

        // A console in rest mode can need about 30 s to start and join: ask once more before giving up.
        var asked = 1
        var consoleJoined = false, gotCustomData = false
        while !(consoleJoined && gotCustomData) {
            let notif: DSPSNNotification
            do {
                notif = try waitForNotification(
                    [.memberCreated, .customData1Updated],
                    timeout: Self.sessionTimeout,
                    what: "la réponse de la console"
                )
            } catch DualStreamError.timeout where asked < 2 {
                asked += 1
                logger?.log(.info, category: "Internet", "Pas encore de réponse de la console via PSN, nouvelle demande…")
                try askConsole()
                continue
            } catch DualStreamError.timeout {
                let label = isPS5 ? "PS5" : "PS4"
                throw DualStreamError.timeout(isPS5
                    ? DSLf("La %@ n'a pas répondu via PSN (60 s). Vérifiez qu'elle est allumée ou en mode repos avec « Rester connecté à Internet », et que la lecture à distance est activée.", label)
                    : DSLf("La %@ n'a pas répondu via PSN (60 s). Elle doit être la PS4 principale de ce compte PSN, allumée ou en mode repos avec « Rester connecté à Internet » et « Activer l'allumage de la PS4 depuis le réseau ».", label))
            }
            switch notif.kind {
            case .memberCreated:
                if isPS5 {
                    // Unchanged PS5 behaviour: the member must be the DUID we asked PSN to wake.
                    let duid = ((((notif.json["body"] as? [String: Any])?["data"] as? [String: Any])?["members"] as? [[String: Any]])?.first?["deviceUniqueId"] as? String) ?? ""
                    if duid.lowercased() == consoleDUIDHex { consoleJoined = true }
                } else {
                    guard let duid = Self.memberDUID(from: notif.json) else { break }
                    // PS4: whichever console PSN woke (the account's main PS4) is the one we talk to.
                    stateLock.withLock { _consoleDUIDHex = duid }
                    consoleJoined = true
                }
            case .customData1Updated:
                let raw = (((notif.json["body"] as? [String: Any])?["data"] as? [String: Any])?["customData1"] as? String) ?? ""
                guard let round1 = Data(base64Encoded: raw),
                      let round1String = String(data: round1, encoding: .ascii),
                      let round2 = Data(base64Encoded: round1String), round2.count >= 16 else {
                    throw DualStreamError.protocolError("customData1 PSN illisible")
                }
                let cd1 = Data(round2.prefix(16))
                stateLock.withLock { _customData1 = cd1 }
                gotCustomData = true
            default:
                break
            }
        }
        logger?.log(.info, category: "Internet", "La console a rejoint la session PSN")
    }

    /// PS5: "remotePlay" command addressed to the DUID listed by PSN.
    private func sendPS5RemotePlayCommand() throws {
        let (sid, accID) = stateLock.withLock { (_sessionID, _accountID) }
        let innerDict: [String: Any] = [
            "accountId": accID,
            "roomId": 0,
            "sessionId": sid,
            "clientType": "Windows",
            "data1": data1.base64EncodedString(),
            "data2": data2.base64EncodedString()
        ]
        let innerData = try JSONSerialization.data(withJSONObject: innerDict, options: [.withoutEscapingSlashes])
        let innerString = String(data: innerData, encoding: .utf8) ?? "{}"

        let outerDict: [String: Any] = [
            "commandDetail": [
                "commandType": "remotePlay",
                "duid": consoleDUIDHex,
                "messageDestination": "SQS",
                "parameters": ["initialParams": innerString],
                "platform": isPS5 ? "PS5" : "PS4"
            ]
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: outerDict, options: [.withoutEscapingSlashes])
        let body = String(data: bodyData, encoding: .utf8) ?? "{}"

        let (status, _) = try http(
            "POST",
            "https://web.np.playstation.com/api/cloudAssistedNavigation/v2/users/me/commands",
            body: body,
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "User-Agent": "RpNetHttpUtilImpl"
            ]
        )
        if status == 401 || status == 403 {
            throw DualStreamError.authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(status)"))
        }
        guard (200..<300).contains(status) else {
            throw DualStreamError.networkFailure(DSLf("PSN n'a pas pu contacter la PS5 (HTTP %@). Vérifiez qu'elle est en mode repos avec « Rester connecté à Internet » activé.", "\(status)"))
        }
    }

    /// PS4: PSN does not list PS4 consoles and ignores a DUID for them. The official app (and
    /// chiaki-ng) wakes "the main PS4 of the account" through the user-profile service:
    /// GET the profile base URL, then POST `<base>/v1/users/<onlineId>/remoteConsole/wakeUp?platform=PS4`.
    private func wakeMainPS4() throws {
        let (sid, online) = stateLock.withLock { (_sessionID, _onlineID) }
        guard !online.isEmpty else {
            throw DualStreamError.protocolError("Identifiant en ligne PSN absent de la session : impossible d'adresser la PS4")
        }
        let (profileStatus, profileData) = try http(
            "GET",
            "https://asm.np.community.playstation.net/asm/v1/apps/me/baseUrls/userProfile",
            body: nil,
            headers: [:],
            includeSessionHeader: false
        )
        if profileStatus == 401 || profileStatus == 403 {
            throw DualStreamError.authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(profileStatus)"))
        }
        guard (200..<300).contains(profileStatus),
              let json = try? JSONSerialization.jsonObject(with: profileData) as? [String: Any],
              let base = json["url"] as? String,
              let wakeURL = Self.ps4WakeURL(profileBaseURL: base, onlineID: online) else {
            throw DualStreamError.networkFailure(DSLf("Service PSN de réveil PS4 indisponible (HTTP %@)", "\(profileStatus)"))
        }
        let envelope = Self.ps4WakeEnvelope(data1: data1, data2: data2, sessionID: sid)
        let (status, responseData) = try http(
            "POST",
            wakeURL.absoluteString,
            body: envelope,
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "User-Agent": "RpNetHttpUtilImpl"
            ],
            includeSessionHeader: false
        )
        if status == 401 || status == 403 {
            throw DualStreamError.authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(status)"))
        }
        if let failure = Self.ps4WakeFailure(status: status, body: responseData) {
            throw failure
        }
        logger?.log(.info, category: "Internet", "Demande de réveil envoyée à la PS4 principale du compte")
    }

    // MARK: PS4 helpers (pure, unit-tested)

    /// Maps the wake endpoint's answer to an explicit error (nil = accepted).
    static func ps4WakeFailure(status: Int, body: Data) -> DualStreamError? {
        if (200..<300).contains(status) { return nil }
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let code = (error?["code"] as? NSNumber)?.intValue ?? 0
        let message = (error?["message"] as? String ?? "").lowercased()
        if status == 401 || status == 403 {
            return .authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(status)"))
        }
        if code == 2_108_419 || message.contains("not bound") {
            // Sony: "Failed to send wake-up packet (device not bound)".
            return .handshakeFailed("Aucune PS4 n'est liée à ce compte PSN comme PS4 principale (réponse PSN « device not bound »). Sur la PS4, connecté avec ce même compte : Paramètres › Gestion du compte › Activer comme PS4 principale › Activer.")
        }
        if status == 404 {
            return .handshakeFailed("PSN ne trouve aucune PS4 principale sur ce compte (HTTP 404). Sur la PS4 : Paramètres › Gestion du compte › Activer comme PS4 principale, puis mettez-la en mode repos avec « Rester connecté à Internet ».")
        }
        return .networkFailure(DSLf("PSN n'a pas pu réveiller la PS4 (HTTP %@)", "\(status)"))
    }

    /// `<profile base>/v1/users/<onlineId>/remoteConsole/wakeUp?platform=PS4`.
    static func ps4WakeURL(profileBaseURL: String, onlineID: String) -> URL? {
        let base = profileBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard base.hasPrefix("https://"), !onlineID.isEmpty,
              let encoded = onlineID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) else { return nil }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        return URL(string: "\(trimmed)/v1/users/\(encoded)/remoteConsole/wakeUp?platform=PS4")
    }

    /// Wake request body, byte for byte as the official app sends it.
    static func ps4WakeEnvelope(data1: Data, data2: Data, sessionID: String) -> String {
        "{\"data\":{\"clientType\":\"Windows\",\"data1\":\"\(data1.base64EncodedString())\",\"data2\":\"\(data2.base64EncodedString())\",\"roomId\": 0,\"protocolVer\":\"10.0\",\"sessionId\":\"\(escapeJSON(sessionID))\"},\"dataTypeSuffix\":\"remotePlay\"}"
    }

    /// `to.onlineId` of the session-created notification.
    static func onlineID(fromSessionCreated json: [String: Any]) -> String? {
        guard let id = (json["to"] as? [String: Any])?["onlineId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// 64-hex `deviceUniqueId` of the first member in a member-created notification (lowercased).
    static func memberDUID(from json: [String: Any]) -> String? {
        let members = ((json["body"] as? [String: Any])?["data"] as? [String: Any])?["members"] as? [[String: Any]]
        guard let duid = (members?.first?["deviceUniqueId"] as? String)?.lowercased(), duid.count == 64,
              duid.allSatisfy(\.isHexDigit) else { return nil }
        return duid
    }

    /// Punches a UDP hole to the console and returns the connected socket.
    @discardableResult
    func punchHole(_ port: DSHolepunchPort) throws -> Int32 {
        if port == .data {
            setAutoAck(false)
        }
        try createOffer()
        defer {
            ourOffer = nil
            localCandidates = []
        }

        // 1. Console OFFER (ACK it)
        let consoleOffer: DSPSNSessionMessage
        while true {
            let candidateOffer = try waitForSessionMessage(actions: ["OFFER"], timeout: Self.sessionTimeout)
            if port == .data, let prevSID = lastControlOfferSID, candidateOffer.connRequest?.sid == prevSID {
                try? sendSessionMessage(action: "RESULT", reqID: candidateOffer.reqID, connRequest: nil)
                continue
            }
            consoleOffer = candidateOffer
            break
        }
        guard let consoleReq = consoleOffer.connRequest else {
            throw DualStreamError.protocolError("Offre de connexion console vide")
        }
        if port == .control {
            lastControlOfferSID = consoleReq.sid
        }
        hashedIDConsole = Data(consoleReq.localHashedID)
        sidConsole = UInt16(truncatingIfNeeded: consoleReq.sid)
        try sendSessionMessage(action: "RESULT", reqID: consoleOffer.reqID, connRequest: nil)
        // Further duplicate OFFERs for this punch are acknowledged automatically AND dropped from the queue.
        setAutoAck(true)

        // 2. Our OFFER, wait for its ACK
        guard var offer = ourOffer else { throw DualStreamError.invalidState("Offre locale absente") }
        offer.reqID = localReqID
        localReqID += 1
        try sendSessionMessage(action: "OFFER", reqID: offer.reqID, connRequest: offer.connRequest)
        while true {
            let ack = try waitForSessionMessage(actions: ["RESULT"], timeout: Self.sessionTimeout)
            if ack.reqID == offer.reqID { break }
        }

        // 3. Find a reachable console candidate
        for c in consoleReq.candidates {
            logger?.log(.debug, category: "Internet", "Candidat console \(c.kind.rawValue) \(c.addr):\(c.port)")
        }
        let (sock, selected) = try checkCandidates(consoleReq.candidates)

        // 4. ACCEPT exchange
        do {
            let acceptReq = DSPSNConnectionRequest(
                sid: UInt32(sidLocal),
                peerSid: UInt32(sidConsole),
                skey: Data(count: 16),
                natType: 0,
                candidates: [selected],
                localHashedID: Data(count: 20)
            )
            try sendSessionMessage(action: "ACCEPT", reqID: localReqID, connRequest: acceptReq)
            localReqID += 1
            let accept = try waitForSessionMessage(actions: ["ACCEPT"], timeout: Self.sessionTimeout)
            try sendSessionMessage(action: "RESULT", reqID: accept.reqID, connRequest: nil)
        } catch {
            Darwin.close(sock)
            throw error
        }

        // 5. Answer the console's follow-up requests for a moment
        _ = receiveRequestsAndRespond(sock: sock, candidate: selected, timeoutMs: 1000)
        _ = fcntl(sock, F_SETFL, fcntl(sock, F_GETFL, 0) & ~O_NONBLOCK)

        if port == .control {
            stateLock.withLock {
                _consoleAddress = selected.addr
                _controlPort = selected.port
            }
            setAutoAck(false)
        } else {
            setAutoAck(true)
        }
        logger?.log(.info, category: "Internet", "Trou UDP percé (\(port == .control ? "contrôle" : "flux")) vers \(selected.addr):\(selected.port)")
        return sock
    }

    func cancel() {
        notifCondition.lock()
        canceled = true
        notifCondition.broadcast()
        notifCondition.unlock()
        stateLock.withLock { _activeHTTPTask }?.cancel()
    }

    /// Deletes the PSN session and closes the WebSocket. Sockets handed out stay open.
    func close() {
        cancel()
        let (wasClosed, sid, timer, ws, session, offerFD) = stateLock.withLock {
            () -> (Bool, String, DispatchSourceTimer?, URLSessionWebSocketTask?, URLSession?, Int32) in
            let prev = _closed
            _closed = true
            let s = _sessionID; _sessionID = ""
            let t = _pingTimer; _pingTimer = nil
            let w = _webSocket; _webSocket = nil
            let u = _urlSession; _urlSession = nil
            let fd = _offerSocket; _offerSocket = -1
            return (prev, s, t, w, u, fd)
        }
        if wasClosed { return }

        timer?.cancel()
        if offerFD >= 0 {
            Darwin.close(offerFD)
        }
        if !sid.isEmpty {
            _ = try? http(
                "DELETE",
                "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions/\(sid)/members/me",
                body: nil,
                headers: [:],
                timeout: 3,
                sessionHeader: sid,
                allowWhenCanceled: true
            )
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
    }

    // MARK: HTTP

    private func http(
        _ method: String,
        _ urlString: String,
        body: String?,
        headers: [String: String],
        timeout: TimeInterval = 10,
        sessionHeader: String? = nil,
        allowWhenCanceled: Bool = false,
        includeSessionHeader: Bool = true
    ) throws -> (Int, Data) {
        if !allowWhenCanceled && isCanceled() {
            throw DualStreamError.canceled
        }
        guard let url = URL(string: urlString) else {
            throw DualStreamError.invalidInput("URL PSN invalide")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let sid = includeSessionHeader ? (sessionHeader ?? stateLock.withLock { _sessionID }) : ""
        if !sid.isEmpty {
            req.setValue(sid, forHTTPHeaderField: "X-PSN-SESSION-MANAGER-SESSION-IDS")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body { req.httpBody = Data(body.utf8) }

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        var failure: Error?
        let task = URLSession.shared.dataTask(with: req) { data, response, error in
            if let error { failure = error }
            result = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data())
            sem.signal()
        }
        stateLock.withLock { _activeHTTPTask = task }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        stateLock.withLock {
            if _activeHTTPTask === task { _activeHTTPTask = nil }
        }

        if !allowWhenCanceled && isCanceled() {
            task.cancel()
            throw DualStreamError.canceled
        }
        if let failure {
            if (failure as NSError).code == NSURLErrorCancelled && !allowWhenCanceled {
                throw DualStreamError.canceled
            }
            throw DualStreamError.networkFailure(DSLf("Requête PSN échouée : %@", failure.localizedDescription))
        }
        guard let result else {
            task.cancel()
            throw DualStreamError.timeout("Délai dépassé lors d'une requête PSN")
        }
        return result
    }

    private func fetchWebSocketFQDN() throws -> String {
        let (status, data) = try http(
            "GET",
            "https://mobile-pushcl.np.communication.playstation.net/np/serveraddr?version=2.1&fields=keepAliveStatus&keepAliveStatusType=3",
            body: nil,
            headers: [:]
        )
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fqdn = json["fqdn"] as? String, !fqdn.isEmpty else {
            if status == 401 || status == 403 {
                throw DualStreamError.authenticationFailed("Session PSN expirée : reconnectez votre compte PSN")
            }
            throw DualStreamError.networkFailure(DSLf("Serveur de notifications PSN introuvable (HTTP %@)", "\(status)"))
        }
        return fqdn
    }

    // MARK: WebSocket

    private func openWebSocket(fqdn: String) throws {
        guard let url = URL(string: "wss://\(fqdn)/np/pushNotification") else {
            throw DualStreamError.invalidInput("Adresse WebSocket PSN invalide")
        }
        var req = URLRequest(url: url, timeoutInterval: Self.sessionTimeout)
        let headers = [
            "Authorization": "Bearer \(accessToken)",
            "Sec-WebSocket-Protocol": "np-pushpacket",
            "User-Agent": "WebSocket++/0.8.2",
            "X-PSN-APP-TYPE": "REMOTE_PLAY",
            "X-PSN-APP-VER": "RemotePlay/1.0",
            "X-PSN-KEEP-ALIVE-STATUS-TYPE": "3",
            "X-PSN-OS-VER": "Windows/10.0",
            "X-PSN-PROTOCOL-VERSION": "2.1",
            "X-PSN-RECONNECTION": "false"
        ]
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 1 << 20
        let alreadyClosed = stateLock.withLock { () -> Bool in
            if _closed { return true }
            _urlSession = session
            _webSocket = task
            return false
        }
        if alreadyClosed {
            session.invalidateAndCancel()
            throw DualStreamError.canceled
        }
        task.resume()
        receiveNext(task)

        notifCondition.lock()
        let deadline = Date().addingTimeInterval(Self.sessionTimeout)
        while !webSocketOpen && webSocketFailed == nil && !canceled {
            if !notifCondition.wait(until: deadline) { break }
        }
        let open = webSocketOpen
        let failed = webSocketFailed
        let wasCanceled = canceled
        notifCondition.unlock()
        if wasCanceled { throw DualStreamError.canceled }
        guard open else {
            throw DualStreamError.networkFailure(failed.map { DSLf("Connexion aux notifications PSN impossible : %@", $0) } ?? DSL("Connexion aux notifications PSN impossible"))
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            let ws = self?.stateLock.withLock { self?._webSocket }
            ws?.sendPing { _ in }
        }
        stateLock.withLock {
            if _closed {
                timer.cancel()
            } else {
                _pingTimer = timer
                timer.resume()
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        notifCondition.lock()
        webSocketOpen = true
        notifCondition.broadcast()
        notifCondition.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        notifCondition.lock()
        if webSocketFailed == nil {
            webSocketFailed = error?.localizedDescription ?? "Connexion WebSocket fermée"
        }
        notifCondition.broadcast()
        notifCondition.unlock()
    }

    private func receiveNext(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.notifCondition.lock()
                if self.webSocketFailed == nil {
                    self.webSocketFailed = error.localizedDescription
                }
                self.notifCondition.broadcast()
                self.notifCondition.unlock()
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                if let data { self.handleWebSocketPayload(data) }
                self.receiveNext(task)
            }
        }
    }

    private func handleWebSocketPayload(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let typeString = json["dataType"] as? String,
              let kind = DSPSNNotification.Kind(rawValue: typeString) else { return }

        if kind == .sessionMessageCreated {
            notifCondition.lock()
            let ack = autoAckOffers
            notifCondition.unlock()
            if ack, let msg = Self.parseSessionMessage(json), msg.action == "OFFER" {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    try? self?.sendSessionMessage(action: "RESULT", reqID: msg.reqID, connRequest: nil)
                }
                // Drop retransmitted control OFFERs so they don't poison the upcoming data punch!
                return
            }
        }
        if kind == .sessionDeleted {
            let currentSID = stateLock.withLock { _sessionID }
            let deletedID = ((json["body"] as? [String: Any])?["data"] as? [String: Any])?["sessionId"] as? String
            if let deletedID, !currentSID.isEmpty, deletedID != currentSID { return }
            logger?.log(.info, category: "Internet", "Session PSN supprimée par le serveur")
        }
        notifCondition.lock()
        notifications.append(DSPSNNotification(kind: kind, json: json))
        notifCondition.broadcast()
        notifCondition.unlock()
    }

    private func setAutoAck(_ enabled: Bool) {
        notifCondition.lock()
        autoAckOffers = enabled
        notifCondition.unlock()
    }

    private func waitForNotification(_ kinds: Set<DSPSNNotification.Kind>, timeout: TimeInterval, what: String) throws -> DSPSNNotification {
        let deadline = Date().addingTimeInterval(timeout)
        notifCondition.lock()
        defer { notifCondition.unlock() }
        while true {
            if canceled { throw DualStreamError.canceled }
            if let idx = notifications.firstIndex(where: { kinds.contains($0.kind) }) {
                return notifications.remove(at: idx)
            }
            if notifications.contains(where: { $0.kind == .sessionDeleted }) {
                throw DualStreamError.disconnected("La session PSN a été fermée par le serveur")
            }
            if let wsErr = webSocketFailed {
                throw DualStreamError.networkFailure("Notifications PSN interrompues : \(wsErr)")
            }
            if !notifCondition.wait(until: deadline) {
                throw DualStreamError.timeout(DSLf("Délai dépassé en attendant %@", DSL(what)))
            }
        }
    }

    private func waitForSessionMessage(actions: Set<String>, timeout: TimeInterval) throws -> DSPSNSessionMessage {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw DualStreamError.timeout("Délai dépassé pendant l'échange avec la console") }
            let notif = try waitForNotification([.sessionMessageCreated], timeout: remaining, what: "un message de la console")
            guard let msg = Self.parseSessionMessage(notif.json) else { continue }
            if msg.action == "TERMINATE" {
                throw DualStreamError.disconnected("La console a interrompu la connexion distante")
            }
            if actions.contains(msg.action) { return msg }
        }
    }

    // MARK: Session messages

    static func parseSessionMessage(_ json: [String: Any]) -> DSPSNSessionMessage? {
        guard let payload = (((json["body"] as? [String: Any])?["data"] as? [String: Any])?["sessionMessage"] as? [String: Any])?["payload"] as? String,
              let bodyRange = payload.range(of: "body=") else { return nil }
        var body = String(payload[bodyRange.upperBound...])
        body = body.replacingOccurrences(of: "\"localPeerAddr\":,", with: "\"localPeerAddr\":{},")
        body = body.replacingOccurrences(of: "\"localPeerAddr\":}", with: "\"localPeerAddr\":{}}")
        guard let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let action = obj["action"] as? String else { return nil }
        var msg = DSPSNSessionMessage(
            action: action,
            reqID: (obj["reqId"] as? NSNumber)?.intValue ?? 0,
            connRequest: nil
        )
        if let cr = obj["connRequest"] as? [String: Any], !cr.isEmpty {
            var candidates: [DSPSNCandidate] = []
            for c in (cr["candidate"] as? [[String: Any]]) ?? [] {
                let kind = DSPSNCandidate.Kind(rawValue: (c["type"] as? String) ?? "") ?? .staticAddress
                candidates.append(DSPSNCandidate(
                    kind: kind,
                    addr: (c["addr"] as? String) ?? "",
                    mappedAddr: (c["mappedAddr"] as? String) ?? "",
                    port: UInt16(truncatingIfNeeded: (c["port"] as? NSNumber)?.intValue ?? 0),
                    mappedPort: UInt16(truncatingIfNeeded: (c["mappedPort"] as? NSNumber)?.intValue ?? 0)
                ))
            }
            var hashed = Data(base64Encoded: (cr["localHashedId"] as? String) ?? "") ?? Data()
            if hashed.count < 20 { hashed.append(Data(count: 20 - hashed.count)) }
            msg.connRequest = DSPSNConnectionRequest(
                sid: UInt32(truncatingIfNeeded: (cr["sid"] as? NSNumber)?.intValue ?? 0),
                peerSid: UInt32(truncatingIfNeeded: (cr["peerSid"] as? NSNumber)?.intValue ?? 0),
                skey: Data(base64Encoded: (cr["skey"] as? String) ?? "") ?? Data(count: 16),
                natType: (cr["natType"] as? NSNumber)?.intValue ?? 0,
                candidates: candidates,
                localHashedID: Data(hashed.prefix(20))
            )
        }
        return msg
    }

    private static func escapeJSON(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Serializes a session message in the exact inner JSON format expected by PlayStation Remote Play.
    private func serializeSessionMessage(action: String, reqID: Int, accountID: Int64, connRequest: DSPSNConnectionRequest?) -> String {
        let connJSON: String
        if let cr = connRequest {
            let candidates = cr.candidates.map { c in
                "{\"type\":\"\(Self.escapeJSON(c.kind.rawValue))\",\"addr\":\"\(Self.escapeJSON(c.addr))\",\"mappedAddr\":\"\(Self.escapeJSON(c.mappedAddr))\",\"port\":\(c.port),\"mappedPort\":\(c.mappedPort)}"
            }.joined(separator: ",")
            let hashed = cr.localHashedID.allSatisfy { $0 == 0 } ? "" : cr.localHashedID.base64EncodedString()
            let peer = "{\"accountId\":\"\(accountID)\",\"platform\":\"REMOTE_PLAY\"}"
            connJSON = "{\"sid\":\(cr.sid),\"peerSid\":\(cr.peerSid),\"skey\":\"\(cr.skey.base64EncodedString())\",\"natType\":\(cr.natType),\"candidate\":[\(candidates)],\"defaultRouteMacAddr\":\"\",\"localPeerAddr\":\(peer),\"localHashedId\":\"\(hashed)\"}"
        } else {
            connJSON = "{}"
        }
        return "{\"action\":\"\(Self.escapeJSON(action))\",\"reqId\":\(reqID),\"error\":0,\"connRequest\":\(connJSON)}"
    }

    private func sendSessionMessage(action: String, reqID: Int, connRequest: DSPSNConnectionRequest?) throws {
        let (sid, accID) = stateLock.withLock { (_sessionID, _accountID) }
        guard !sid.isEmpty else {
            throw DualStreamError.invalidState("Session PSN fermée")
        }
        let body = serializeSessionMessage(action: action, reqID: reqID, accountID: accID, connRequest: connRequest)
        let envelopeObj: [String: Any] = [
            "channel": "remote_play:1",
            "payload": "ver=1.0, type=text, body=\(body)",
            "to": [[
                "accountId": "\(accID)",
                "deviceUniqueId": consoleDUIDHex,
                "platform": isPS5 ? "PS5" : "PS4"
            ]]
        ]
        let envelopeData = try JSONSerialization.data(withJSONObject: envelopeObj, options: [.withoutEscapingSlashes])
        let envelope = String(data: envelopeData, encoding: .utf8) ?? "{}"

        let (status, _) = try http(
            "POST",
            "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions/\(sid)/sessionMessage",
            body: envelope,
            headers: ["Content-Type": "application/json; charset=utf-8"]
        )
        if status == 401 || status == 403 {
            throw DualStreamError.authenticationFailed(DSLf("Session PSN expirée (HTTP %@)", "\(status)"))
        }
        guard (200..<300).contains(status) else {
            throw DualStreamError.networkFailure(DSLf("Message de session PSN refusé (HTTP %@)", "\(status)"))
        }
    }

    // MARK: Offer / STUN

    private static func makeDualStackAddress(from sa: UnsafePointer<sockaddr>, portOverride: UInt16? = nil) -> sockaddr_storage? {
        var storage = sockaddr_storage()
        if sa.pointee.sa_family == sa_family_t(AF_INET) {
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = portOverride?.bigEndian ?? sin.sin_port
            sin6.sin6_addr.__u6_addr.__u6_addr8.10 = 0xFF
            sin6.sin6_addr.__u6_addr.__u6_addr8.11 = 0xFF
            let ipBytes = withUnsafeBytes(of: sin.sin_addr.s_addr) { Array($0) }
            sin6.sin6_addr.__u6_addr.__u6_addr8.12 = ipBytes[0]
            sin6.sin6_addr.__u6_addr.__u6_addr8.13 = ipBytes[1]
            sin6.sin6_addr.__u6_addr.__u6_addr8.14 = ipBytes[2]
            sin6.sin6_addr.__u6_addr.__u6_addr8.15 = ipBytes[3]
            memcpy(&storage, &sin6, MemoryLayout<sockaddr_in6>.size)
            return storage
        } else if sa.pointee.sa_family == sa_family_t(AF_INET6) {
            var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            if let portOverride { sin6.sin6_port = portOverride.bigEndian }
            memcpy(&storage, &sin6, MemoryLayout<sockaddr_in6>.size)
            return storage
        }
        return nil
    }

    private static func resolveDualStackTargets(host: String, port: UInt16, socketIsV6: Bool) -> [sockaddr_storage] {
        var hints = addrinfo()
        hints.ai_family = socketIsV6 ? AF_UNSPEC : AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let head = res else { return [] }
        defer { freeaddrinfo(head) }

        var list: [sockaddr_storage] = []
        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let info = cur {
            if let addr = info.pointee.ai_addr {
                if socketIsV6 {
                    if let mapped = makeDualStackAddress(from: addr, portOverride: port) {
                        list.append(mapped)
                    }
                } else if addr.pointee.sa_family == sa_family_t(AF_INET) {
                    var storage = sockaddr_storage()
                    memcpy(&storage, addr, MemoryLayout<sockaddr_in>.size)
                    list.append(storage)
                }
            }
            cur = info.pointee.ai_next
        }
        return list
    }

    private static func addressLength(_ storage: sockaddr_storage) -> socklen_t {
        storage.ss_family == sa_family_t(AF_INET6)
            ? socklen_t(MemoryLayout<sockaddr_in6>.size)
            : socklen_t(MemoryLayout<sockaddr_in>.size)
    }

    private static func extractIPAndPort(from storage: inout sockaddr_storage) -> (String, UInt16) {
        if storage.ss_family == sa_family_t(AF_INET6) {
            return withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    let port = UInt16(bigEndian: sin6.pointee.sin6_port)
                    let bytes = withUnsafeBytes(of: &sin6.pointee.sin6_addr) { Array($0) }
                    let isV4Mapped = bytes.count == 16
                        && bytes[0..<10].allSatisfy { $0 == 0 }
                        && bytes[10] == 0xFF && bytes[11] == 0xFF
                    if isV4Mapped {
                        return ("\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])", port)
                    }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    inet_ntop(AF_INET6, &sin6.pointee.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN))
                    return (String(cString: buf), port)
                }
            }
        }
        return withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                let port = UInt16(bigEndian: sin.pointee.sin_port)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &sin.pointee.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                return (String(cString: buf), port)
            }
        }
    }

    private func createOffer() throws {
        let oldFD = stateLock.withLock { () -> Int32 in
            let prev = _offerSocket
            _offerSocket = -1
            return prev
        }
        if oldFD >= 0 { Darwin.close(oldFD) }

        // Use native AF_INET whenever IPv4 routing is available (matching official Remote Play / PS5 expectations);
        // only fall back to dual-stack AF_INET6 (IPV6_V6ONLY=0 + NAT64) on IPv6-only networks.
        let detectedIPv4 = Self.primaryLocalIPv4()
        var isV6Socket = (detectedIPv4 == nil)
        var fd: Int32 = -1
        if isV6Socket {
            fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            if fd >= 0 {
                var zero: Int32 = 0
                if setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size)) != 0 {
                    Darwin.close(fd)
                    fd = -1
                }
            }
        }
        if fd < 0 {
            isV6Socket = false
            fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        }
        guard fd >= 0 else { throw DualStreamError.networkFailure("Socket UDP indisponible") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let localPort: UInt16
        if isV6Socket {
            var addr6 = sockaddr_in6()
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            let bound = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
            guard bound == 0 else {
                Darwin.close(fd)
                throw DualStreamError.networkFailure("Impossible de réserver un port UDP local")
            }
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            localPort = UInt16(bigEndian: addr6.sin6_port)
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0 else {
                Darwin.close(fd)
                throw DualStreamError.networkFailure("Impossible de réserver un port UDP local")
            }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            localPort = UInt16(bigEndian: addr.sin_port)
        }

        let localIP = detectedIPv4 ?? "10.0.2.15"
        let alreadyClosed = stateLock.withLock { () -> Bool in
            if _closed { return true }
            _offerSocket = fd
            _clientLocalIP = localIP
            return false
        }
        if alreadyClosed {
            Darwin.close(fd)
            throw DualStreamError.canceled
        }

        let local = DSPSNCandidate(kind: .local, addr: localIP, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
        var candidates: [DSPSNCandidate] = []
        var stunCandidate: DSPSNCandidate?

        if let (extAddr, extPort) = stunExternalAddress(fd: fd, isV6Socket: isV6Socket) {
            let stun = DSPSNCandidate(kind: .stun, addr: extAddr, mappedAddr: "0.0.0.0", port: extPort, mappedPort: 0)
            let staticCand = DSPSNCandidate(kind: .staticAddress, addr: extAddr, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
            let increment = stunPortIncrement ?? 0
            if increment != 0 {
                var port = Int(extPort)
                for _ in 0..<8 {
                    candidates.append(DSPSNCandidate(kind: .stun, addr: extAddr, mappedAddr: "0.0.0.0", port: UInt16(clamping: port), mappedPort: 0))
                    port += increment
                    if port > Int(UInt16.max) { port = port - Int(UInt16.max) + 1024 }
                    if port < 1024 { port += Int(UInt16.max) - 1024 }
                }
                candidates.append(staticCand)
                candidates.append(local)
            } else if extPort == localPort {
                candidates = [staticCand, local]
            } else {
                candidates = [stun, staticCand, local]
            }
            stunCandidate = candidates[0]
            logger?.log(.info, category: "Internet", "Adresse publique \(extAddr):\(extPort) (port local \(localPort), incrément \(increment))")
        } else {
            let staticCand = DSPSNCandidate(kind: .staticAddress, addr: localIP, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
            candidates = [staticCand, local]
            logger?.log(.info, category: "Internet", "STUN indisponible : seule l'adresse locale sera proposée")
        }

        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        localCandidates = [local, stunCandidate ?? candidates[0]]
        let req = DSPSNConnectionRequest(
            sid: UInt32(sidLocal),
            peerSid: UInt32(sidConsole),
            skey: Data(count: 16),
            natType: 2,
            candidates: candidates,
            localHashedID: hashedIDLocal
        )
        ourOffer = DSPSNSessionMessage(action: "OFFER", reqID: localReqID, connRequest: req)
        localReqID += 1
    }

    private func stunExternalAddress(fd: Int32, isV6Socket: Bool) -> (String, UInt16)? {
        var results: [(String, UInt16)] = []
        let wanted = stunPortIncrement == nil ? 3 : 1
        for (host, port) in Self.stunServers {
            if isCanceled() { return nil }
            if let r = Self.stunRequest(fd: fd, host: host, port: port, timeoutMs: 1200, isV6Socket: isV6Socket) {
                results.append(r)
                if results.count >= wanted { break }
            }
        }
        guard let last = results.last else { return nil }
        if stunPortIncrement == nil {
            if results.count >= 2, results[0].0 == results[1].0 {
                let inc = Int(results[1].1) - Int(results[0].1)
                stunPortIncrement = abs(inc) > 64 ? 0 : inc
            } else {
                stunPortIncrement = 0
            }
            if let inc = stunPortIncrement, inc != 0 {
                return (last.0, UInt16(clamping: Int(last.1) + inc))
            }
        }
        return last
    }

    static func stunRequest(fd: Int32, host: String, port: UInt16, timeoutMs: Int32, isV6Socket: Bool = false) -> (String, UInt16)? {
        guard fd >= 0 else { return nil }
        let targets = resolveDualStackTargets(host: host, port: port, socketIsV6: isV6Socket)
        guard !targets.isEmpty else { return nil }

        var request = [UInt8](repeating: 0, count: 20)
        request[1] = 0x01
        request[4] = 0x21; request[5] = 0x12; request[6] = 0xA4; request[7] = 0x42
        let tid = randomBytes(12)
        for i in 0..<12 { request[8 + i] = tid[tid.startIndex + i] }

        var anySent = false
        for target in targets {
            let targetLen = addressLength(target)
            let sent = withUnsafePointer(to: target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, request, request.count, 0, $0, targetLen)
                }
            }
            if sent == request.count { anySent = true }
        }
        guard anySent else { return nil }

        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(1, timeoutMs)) * 1_000_000
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            let left = Int32((deadline - now) / 1_000_000)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, max(1, left)) > 0 else { continue }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            guard n >= 20, buf[0] == 0x01, buf[1] == 0x01, Array(buf[8..<20]) == Array(tid) else { continue }
            var pos = 20
            while pos + 4 <= n {
                let type = (UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1])
                let len = Int((UInt16(buf[pos + 2]) << 8) | UInt16(buf[pos + 3]))
                let v = pos + 4
                if (type == 0x0020 || type == 0x0001), len >= 8, v + 8 <= n, buf[v + 1] == 0x01 {
                    var p = (UInt16(buf[v + 2]) << 8) | UInt16(buf[v + 3])
                    var a = [buf[v + 4], buf[v + 5], buf[v + 6], buf[v + 7]]
                    if type == 0x0020 {
                        p ^= 0x2112
                        a[0] ^= 0x21; a[1] ^= 0x12; a[2] ^= 0xA4; a[3] ^= 0x42
                    }
                    return ("\(a[0]).\(a[1]).\(a[2]).\(a[3])", p)
                }
                pos = v + len + ((4 - len % 4) % 4)
            }
        }
        return nil
    }

    // MARK: Candidate checking (binary REQ/RESP exchange)

    private func makeRequest(id: Data) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 88)
        Self.putBE32(&buf, 0, Self.msgTypeRequest)
        for i in 0..<20 { buf[0x04 + i] = hashedIDLocal[hashedIDLocal.startIndex + i] }
        for i in 0..<20 { buf[0x24 + i] = hashedIDConsole[hashedIDConsole.startIndex + i] }
        Self.putBE16(&buf, 0x44, sidLocal)
        Self.putBE16(&buf, 0x46, sidConsole)
        for i in 0..<min(5, id.count) { buf[0x4B + i] = id[id.startIndex + i] }
        return buf
    }

    private func makeResponse(to request: [UInt8], candidate: DSPSNCandidate) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 88)
        Self.putBE32(&buf, 0, Self.msgTypeResponse)
        for i in 0..<20 { buf[0x04 + i] = hashedIDLocal[hashedIDLocal.startIndex + i] }
        for i in 0..<20 { buf[0x24 + i] = hashedIDConsole[hashedIDConsole.startIndex + i] }
        Self.putBE16(&buf, 0x44, sidLocal)
        Self.putBE16(&buf, 0x46, sidConsole)
        for i in 0..<5 { buf[0x4B + i] = request[0x4B + i] }
        Self.putBE16(&buf, 0x50, sidLocal)
        Self.putBE16(&buf, 0x52, sidConsole)
        Self.putBE16(&buf, 0x54, sidLocal)
        var inAddr = in_addr()
        if inet_pton(AF_INET, candidate.addr, &inAddr) == 1 {
            let a = withUnsafeBytes(of: &inAddr) { Array($0) }
            for i in 0..<4 { buf[0x50 + i] ^= a[i] }
        }
        buf[0x54] ^= UInt8(candidate.port >> 8)
        buf[0x55] ^= UInt8(candidate.port & 0xFF)
        return buf
    }

    private func checkCandidates(_ consoleCandidates: [DSPSNCandidate]) throws -> (Int32, DSPSNCandidate) {
        let fd = stateLock.withLock { _offerSocket }
        guard fd >= 0 else { throw DualStreamError.invalidState("Socket d'offre absent") }

        var localSock = sockaddr_storage()
        var localSockLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &localSock) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &localSockLen) }
        }
        let socketIsV6 = (localSock.ss_family == sa_family_t(AF_INET6))

        struct Target { var candidate: DSPSNCandidate; var addr: sockaddr_storage; var responses: Int }
        var targets: [Target] = []
        for c in consoleCandidates {
            for resolved in Self.resolveDualStackTargets(host: c.addr, port: c.port, socketIsV6: socketIsV6) {
                targets.append(Target(candidate: c, addr: resolved, responses: 0))
            }
        }
        guard !targets.isEmpty else { throw DualStreamError.protocolError("Aucun candidat joignable côté console") }

        let requestID = Self.randomBytes(5)
        let request = makeRequest(id: requestID)
        func send(_ bytes: [UInt8], to addr: sockaddr_storage) {
            let activeFD = stateLock.withLock { _offerSocket }
            guard activeFD >= 0 else { return }
            var a = addr
            let addrLen = Self.addressLength(a)
            _ = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(activeFD, bytes, bytes.count, 0, $0, addrLen)
                }
            }
        }
        for t in targets { send(request, to: t.addr) }

        var tries = 0
        var receivedResponse = false
        var respondedToConsole = false
        var buf = [UInt8](repeating: 0, count: 1500)
        let overallDeadline = Date().addingTimeInterval(20)
        while Date() < overallDeadline {
            if isCanceled() { throw DualStreamError.canceled }
            let activeFD = stateLock.withLock { _offerSocket }
            guard activeFD >= 0 else { throw DualStreamError.canceled }

            var pfd = pollfd(fd: activeFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 500)
            if rc == 0 {
                tries += 1
                if tries > 20 && !receivedResponse { break }
                for t in targets { send(request, to: t.addr) }
                continue
            }
            if rc < 0 { if errno == EINTR { continue }; break }

            var from = sockaddr_storage()
            var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.recvfrom(activeFD, &buf, buf.count, 0, $0, &fromLen) }
            }
            guard n == 88 else { continue }
            let (fromIP, fromPort) = Self.extractIPAndPort(from: &from)

            var index = targets.firstIndex { $0.candidate.addr == fromIP && $0.candidate.port == fromPort }
            if index == nil {
                targets.append(Target(
                    candidate: DSPSNCandidate(kind: .derived, addr: fromIP, mappedAddr: "0.0.0.0", port: fromPort, mappedPort: 0),
                    addr: from,
                    responses: 0
                ))
                index = targets.count - 1
            }
            guard let i = index else { continue }
            let msgType = (UInt32(buf[0]) << 24) | (UInt32(buf[1]) << 16) | (UInt32(buf[2]) << 8) | UInt32(buf[3])
            if msgType == Self.msgTypeRequest {
                respondedToConsole = true
                send(makeResponse(to: Array(buf[0..<88]), candidate: targets[i].candidate), to: targets[i].addr)
                if targets[i].responses == 0 { send(request, to: targets[i].addr) }
                continue
            }
            guard msgType == Self.msgTypeResponse, Array(buf[0x4B..<0x50]) == Array(requestID) else { continue }
            receivedResponse = true
            targets[i].responses += 1

            let handedOutFD: Int32 = try stateLock.withLock {
                guard !_closed, _offerSocket == activeFD else {
                    throw DualStreamError.canceled
                }
                var target = targets[i].addr
                let targetLen = Self.addressLength(target)
                let connected = withUnsafePointer(to: &target) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(activeFD, $0, targetLen)
                    }
                }
                guard connected == 0 else {
                    throw DualStreamError.networkFailure("Connexion UDP au candidat console impossible")
                }
                _offerSocket = -1
                return activeFD
            }

            var selected = targets[i].candidate
            if !receiveRequestsAndRespond(sock: handedOutFD, candidate: selected, timeoutMs: 1000) && !respondedToConsole {
                logger?.log(.debug, category: "Internet", "La console n'a pas renvoyé de requête de confirmation")
            }
            let localIP = clientLocalIP
            let parts = selected.addr.split(separator: ".")
            let isPrivate = selected.addr.hasPrefix("10.")
                || selected.addr.hasPrefix("192.168.")
                || (selected.addr.hasPrefix("172.") && parts.count >= 2 && (16...31).contains(Int(parts[1]) ?? 0))
            if selected.kind == .local || (selected.kind == .derived && isPrivate) {
                selected.mappedAddr = localCandidates.first?.addr ?? localIP
                selected.mappedPort = localCandidates.first?.port ?? 0
            } else {
                selected.mappedAddr = localCandidates.last?.addr ?? localIP
                selected.mappedPort = localCandidates.last?.port ?? 0
            }
            return (handedOutFD, selected)
        }
        throw DualStreamError.timeout("La console est injoignable depuis ce réseau (perçage NAT impossible)")
    }

    /// Answers console REQ packets on a connected socket until it stays quiet for `timeoutMs`.
    @discardableResult
    private func receiveRequestsAndRespond(sock: Int32, candidate: DSPSNCandidate, timeoutMs: Int32) -> Bool {
        var received = false
        var buf = [UInt8](repeating: 0, count: 1500)
        while !isCanceled() {
            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, timeoutMs) > 0 else { return received }
            let n = Darwin.recv(sock, &buf, buf.count, 0)
            guard n == 88 else { if n < 0 { return received }; continue }
            let msgType = (UInt32(buf[0]) << 24) | (UInt32(buf[1]) << 16) | (UInt32(buf[2]) << 8) | UInt32(buf[3])
            if msgType == Self.msgTypeResponse { continue }
            guard msgType == Self.msgTypeRequest else { return received }
            received = true
            let resp = makeResponse(to: Array(buf[0..<88]), candidate: candidate)
            _ = Darwin.send(sock, resp, resp.count, 0)
        }
        return received
    }

    private func isCanceled() -> Bool {
        notifCondition.lock()
        defer { notifCondition.unlock() }
        return canceled
    }

    // MARK: Helpers

    static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return Data(bytes)
    }

    private static func putBE32(_ buf: inout [UInt8], _ off: Int, _ v: UInt32) {
        buf[off] = UInt8(v >> 24); buf[off + 1] = UInt8((v >> 16) & 0xFF)
        buf[off + 2] = UInt8((v >> 8) & 0xFF); buf[off + 3] = UInt8(v & 0xFF)
    }

    private static func putBE16(_ buf: inout [UInt8], _ off: Int, _ v: UInt16) {
        buf[off] = UInt8(v >> 8); buf[off + 1] = UInt8(v & 0xFF)
    }

    /// IPv4 address of the interface carrying the default route.
    static func primaryLocalIPv4() -> String? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var dst = sockaddr_in()
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_port = UInt16(53).bigEndian
        inet_pton(AF_INET, "1.1.1.1", &dst.sin_addr)
        let ok = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: ipBuf)
    }

    /// Largest UDP payload that crosses the local uplink without fragmentation (ICMP probe with
    /// the Don't-Fragment bit). Returns `nil` when outbound ICMP is filtered so callers fall back
    /// to standard Internet MTU rather than unnecessarily throttling packets.
    static func probeUDPPayloadLimit(host: String = "1.1.1.1") -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &one, socklen_t(MemoryLayout<Int32>.size))
        var dst = sockaddr_in()
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        inet_pton(AF_INET, host, &dst.sin_addr)

        func probe(_ size: Int, seq: UInt16) -> Bool {
            var packet = [UInt8](repeating: 0x5A, count: 8 + size)
            packet[0] = 8; packet[1] = 0; packet[2] = 0; packet[3] = 0
            packet[4] = 0x44; packet[5] = 0x53
            packet[6] = UInt8(seq >> 8); packet[7] = UInt8(seq & 0xFF)
            var sum: UInt32 = 0
            var i = 0
            while i + 1 < packet.count { sum += UInt32(packet[i]) << 8 | UInt32(packet[i + 1]); i += 2 }
            if i < packet.count { sum += UInt32(packet[i]) << 8 }
            while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
            let ck = ~UInt16(sum)
            packet[2] = UInt8(ck >> 8); packet[3] = UInt8(ck & 0xFF)
            let sent = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard sent == packet.count else { return false }
            var buf = [UInt8](repeating: 0, count: 2048)
            let deadline = DispatchTime.now().uptimeNanoseconds &+ 350_000_000
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { break }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&pfd, 1, 150) > 0 else { continue }
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                guard n > 0 else { continue }
                let ihl = (buf[0] >> 4) == 4 ? Int(buf[0] & 0x0F) * 4 : 0
                if n >= ihl + 8, buf[ihl] == 0, buf[ihl + 6] == UInt8(seq >> 8), buf[ihl + 7] == UInt8(seq & 0xFF) {
                    return true
                }
            }
            return false
        }

        var low = 1200, high = 1472
        var seq: UInt16 = 1
        guard probe(low, seq: seq) else { return nil }
        while high - low > 4 {
            let mid = (low + high) / 2
            seq &+= 1
            if probe(mid, seq: seq) { low = mid } else { high = mid }
        }
        return low
    }
}

import Foundation
import Darwin
import Security

// MARK: - PSN "Remote Play over Internet" (UDP hole punching through PSN)
//
// Port of chiaki-ng lib/src/remote/holepunch.c. The console and the client are both behind NAT:
// PSN's session manager relays connection offers (candidate addresses) between them over a
// push-notification WebSocket, then both sides send small binary REQ/RESP packets to each other's
// candidates until one pair gets through ("hole punch"). Two holes are punched: one for the
// control connection (RUDP) and one for the Takion stream.

public enum DSHolepunchPort: Sendable {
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
    var error: Int
    var connRequest: DSPSNConnectionRequest?
}

private struct DSPSNNotification {
    enum Kind: String {
        case sessionCreated = "psn:sessionManager:sys:remotePlaySession:created"
        case memberCreated = "psn:sessionManager:sys:rps:members:created"
        case memberDeleted = "psn:sessionManager:sys:rps:members:deleted"
        case customData1Updated = "psn:sessionManager:sys:rps:customData1:updated"
        case sessionMessageCreated = "psn:sessionManager:sys:rps:sessionMessage:created"
        case sessionDeleted = "psn:sessionManager:sys:remotePlaySession:deleted"
    }
    let kind: Kind
    let json: [String: Any]
}

public final class DSPSNHolepunchSession: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private static let sessionTimeout: TimeInterval = 30
    private static let msgTypeRequest: UInt32 = 0x0600_0000
    private static let msgTypeResponse: UInt32 = 0x0700_0000
    private static let stunServers: [(String, UInt16)] = [
        ("stun.l.google.com", 19302), ("stun1.l.google.com", 19302), ("stun.moonlight-stream.org", 3478),
        ("stun2.l.google.com", 19302), ("stun3.l.google.com", 19302), ("stun4.l.google.com", 19302),
        ("stun.l.google.com", 19305), ("stun1.l.google.com", 19305)
    ]

    private let accessToken: String
    private let consoleDUIDHex: String
    private let isPS5: Bool
    private let logger: DSTelemetryLogger?

    // Session identity
    private let pushContextID = UUID().uuidString.lowercased()
    private let sidLocal: UInt16 = UInt16.random(in: 1...UInt16.max)
    private var sidConsole: UInt16 = 0
    private let hashedIDLocal: Data = DSPSNHolepunchSession.randomBytes(20)
    private var hashedIDConsole = Data(count: 20)
    private var localReqID = 1
    private var sessionID = ""
    private var accountID: Int64 = 0

    /// Regist material used by the PSN regist (`chiaki_rpcrypt_init_regist_psn`).
    public let data1: Data = DSPSNHolepunchSession.randomBytes(16)
    public let data2: Data = DSPSNHolepunchSession.randomBytes(16)
    public private(set) var customData1 = Data(count: 16)
    public private(set) var clientLocalIP = "10.0.2.15"

    /// Console address/port selected for the control connection (used in HTTP `Host:` headers).
    public private(set) var consoleAddress = ""
    public private(set) var controlPort: UInt16 = 0
    public private(set) var controlSocket: Int32 = -1
    public private(set) var dataSocket: Int32 = -1

    // STUN state
    private var stunPortIncrement: Int?
    private var offerSocket: Int32 = -1
    private var ourOffer: DSPSNSessionMessage?
    private var localCandidates: [DSPSNCandidate] = []

    // WebSocket / notifications
    private var urlSession: URLSession?
    private var webSocket: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private let notifCondition = NSCondition()
    private var notifications: [DSPSNNotification] = []
    private var webSocketOpen = false
    private var webSocketFailed: String?
    private var canceled = false
    private var autoAckOffers = false

    public init(accessToken: String, consoleDUIDHex: String, isPS5: Bool, logger: DSTelemetryLogger?) {
        self.accessToken = accessToken
        self.consoleDUIDHex = consoleDUIDHex.lowercased()
        self.isPS5 = isPS5
        self.logger = logger
        super.init()
    }

    deinit {
        close()
    }

    // MARK: Public flow

    /// Opens the PSN push WebSocket and creates the remote play session.
    public func createSession() throws {
        let fqdn = try fetchWebSocketFQDN()
        try openWebSocket(fqdn: fqdn)

        let body = "{\"remotePlaySessions\":[{\"members\":[{\"accountId\":\"me\",\"deviceUniqueId\":\"me\",\"platform\":\"me\",\"pushContexts\":[{\"pushContextId\":\"\(pushContextID)\"}]}]}]}"
        let (status, data) = try http("POST", "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions",
                                      body: body, headers: ["Content-Type": "application/json; charset=utf-8"])
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = json["remotePlaySessions"] as? [[String: Any]],
              let first = sessions.first,
              let sid = first["sessionId"] as? String else {
            throw DualStreamError.networkFailure("PSN a refusé la création de la session distante (HTTP \(status))")
        }
        sessionID = sid
        if let members = first["members"] as? [[String: Any]], let member = members.first {
            if let n = member["accountId"] as? NSNumber {
                accountID = n.int64Value
            } else if let s = member["accountId"] as? String, let v = Int64(s) {
                accountID = v
            }
        }
        guard accountID != 0 else {
            throw DualStreamError.networkFailure("Identifiant de compte PSN absent de la session")
        }

        var gotCreated = false, gotMember = false
        while !(gotCreated && gotMember) {
            let notif = try waitForNotification([.sessionCreated, .memberCreated], timeout: Self.sessionTimeout,
                                                what: "la création de la session PSN")
            if notif.kind == .sessionCreated { gotCreated = true } else { gotMember = true }
        }
        logger?.log(.info, category: "Internet", "Session PSN créée")
    }

    /// Asks PSN to wake the console's remote play service and waits for it to join the session.
    public func startSession() throws {
        let payload = "{\\\"accountId\\\":\(accountID),\\\"roomId\\\":0,\\\"sessionId\\\":\\\"\(sessionID)\\\",\\\"clientType\\\":\\\"Windows\\\",\\\"data1\\\":\\\"\(data1.base64EncodedString())\\\",\\\"data2\\\":\\\"\(data2.base64EncodedString())\\\"}"
        let body = "{\"commandDetail\":{\"commandType\":\"remotePlay\",\"duid\":\"\(consoleDUIDHex)\",\"messageDestination\":\"SQS\",\"parameters\":{\"initialParams\":\"\(payload)\"},\"platform\":\"\(isPS5 ? "PS5" : "PS4")\"}}"
        let (status, _) = try http("POST", "https://web.np.playstation.com/api/cloudAssistedNavigation/v2/users/me/commands",
                                   body: body, headers: ["Content-Type": "application/json; charset=utf-8",
                                                         "User-Agent": "RpNetHttpUtilImpl"])
        guard (200..<300).contains(status) else {
            throw DualStreamError.networkFailure("PSN n'a pas pu contacter la console (HTTP \(status)). Vérifiez que la PS5 est en mode repos avec « Rester connecté à Internet » activé.")
        }

        var consoleJoined = false, gotCustomData = false
        while !(consoleJoined && gotCustomData) {
            let notif = try waitForNotification([.memberCreated, .customData1Updated], timeout: Self.sessionTimeout,
                                                what: "la réponse de la console")
            switch notif.kind {
            case .memberCreated:
                let duid = ((((notif.json["body"] as? [String: Any])?["data"] as? [String: Any])?["members"] as? [[String: Any]])?.first?["deviceUniqueId"] as? String) ?? ""
                if duid.lowercased() == consoleDUIDHex { consoleJoined = true }
            case .customData1Updated:
                let raw = (((notif.json["body"] as? [String: Any])?["data"] as? [String: Any])?["customData1"] as? String) ?? ""
                guard let round1 = Data(base64Encoded: raw),
                      let round1String = String(data: round1, encoding: .ascii),
                      let round2 = Data(base64Encoded: round1String), round2.count >= 16 else {
                    throw DualStreamError.protocolError("customData1 PSN illisible")
                }
                customData1 = round2.prefix(16)
                gotCustomData = true
            default:
                break
            }
        }
        logger?.log(.info, category: "Internet", "La console a rejoint la session PSN")
    }

    /// Punches a UDP hole to the console and returns the connected socket.
    @discardableResult
    public func punchHole(_ port: DSHolepunchPort) throws -> Int32 {
        try createOffer()
        defer {
            ourOffer = nil
            localCandidates = []
        }
        if port == .data {
            setAutoAck(false)
        }

        // 1. Console OFFER (ACK it)
        let consoleOffer = try waitForSessionMessage(actions: ["OFFER"], timeout: Self.sessionTimeout)
        guard let consoleReq = consoleOffer.connRequest else {
            throw DualStreamError.protocolError("Offre de connexion console vide")
        }
        hashedIDConsole = consoleReq.localHashedID
        sidConsole = UInt16(truncatingIfNeeded: consoleReq.sid)
        try sendSessionMessage(action: "RESULT", reqID: consoleOffer.reqID, connRequest: nil)
        // Further OFFERs (repeats) are acknowledged automatically while this punch runs.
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
            let acceptReq = DSPSNConnectionRequest(sid: UInt32(sidLocal), peerSid: UInt32(sidConsole), skey: Data(count: 16),
                                                   natType: 0, candidates: [selected], localHashedID: Data(count: 20))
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
            consoleAddress = selected.addr
            controlPort = selected.port
            controlSocket = sock
            setAutoAck(false)
        } else {
            dataSocket = sock
            setAutoAck(true)
        }
        logger?.log(.info, category: "Internet", "Trou UDP percé (\(port == .control ? "contrôle" : "flux")) vers \(selected.addr):\(selected.port)")
        return sock
    }

    public func cancel() {
        notifCondition.lock()
        canceled = true
        notifCondition.broadcast()
        notifCondition.unlock()
    }

    /// Deletes the PSN session and closes the WebSocket. Sockets handed out stay open.
    public func close() {
        cancel()
        pingTimer?.cancel()
        pingTimer = nil
        if !sessionID.isEmpty {
            let sid = sessionID
            sessionID = ""
            _ = try? http("DELETE", "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions/\(sid)/members/me",
                          body: nil, headers: [:], timeout: 3, sessionHeader: sid)
        }
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        if offerSocket >= 0 {
            Darwin.close(offerSocket)
            offerSocket = -1
        }
    }

    // MARK: HTTP

    private func http(
        _ method: String, _ urlString: String, body: String?, headers: [String: String],
        timeout: TimeInterval = 10, sessionHeader: String? = nil
    ) throws -> (Int, Data) {
        guard let url = URL(string: urlString) else { throw DualStreamError.invalidInput("URL PSN invalide") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let sid = sessionHeader ?? sessionID
        if !sid.isEmpty {
            req.setValue(sid, forHTTPHeaderField: "X-PSN-SESSION-MANAGER-SESSION-IDS")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body { req.httpBody = Data(body.utf8) }

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        var failure: Error?
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error { failure = error }
            result = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data())
            sem.signal()
        }.resume()
        sem.wait()
        if let failure {
            throw DualStreamError.networkFailure("Requête PSN échouée : \(failure.localizedDescription)")
        }
        return result ?? (0, Data())
    }

    private func fetchWebSocketFQDN() throws -> String {
        let (status, data) = try http(
            "GET", "https://mobile-pushcl.np.communication.playstation.net/np/serveraddr?version=2.1&fields=keepAliveStatus&keepAliveStatusType=3",
            body: nil, headers: [:])
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fqdn = json["fqdn"] as? String, !fqdn.isEmpty else {
            if status == 401 || status == 403 {
                throw DualStreamError.authenticationFailed("Session PSN expirée : reconnectez votre compte PSN")
            }
            throw DualStreamError.networkFailure("Serveur de notifications PSN introuvable (HTTP \(status))")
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
        urlSession = session
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 1 << 20
        webSocket = task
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
            throw DualStreamError.networkFailure("Connexion aux notifications PSN impossible\(failed.map { " : \($0)" } ?? "")")
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.webSocket?.sendPing { _ in }
        }
        timer.resume()
        pingTimer = timer
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        notifCondition.lock()
        webSocketOpen = true
        notifCondition.broadcast()
        notifCondition.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        notifCondition.lock()
        if !webSocketOpen {
            webSocketFailed = error?.localizedDescription ?? "fermée"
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
                if !self.webSocketOpen { self.webSocketFailed = error.localizedDescription }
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
            }
        }
        if kind == .sessionDeleted {
            let deletedID = ((json["body"] as? [String: Any])?["data"] as? [String: Any])?["sessionId"] as? String
            if let deletedID, !sessionID.isEmpty, deletedID != sessionID { return }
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
            if !notifCondition.wait(until: deadline) {
                throw DualStreamError.timeout("Délai dépassé en attendant \(what)")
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
        // The console omits the value of "localPeerAddr" when empty, which is invalid JSON.
        body = body.replacingOccurrences(of: "\"localPeerAddr\":,", with: "\"localPeerAddr\":{},")
        body = body.replacingOccurrences(of: "\"localPeerAddr\":}", with: "\"localPeerAddr\":{}}")
        guard let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let action = obj["action"] as? String else { return nil }
        var msg = DSPSNSessionMessage(action: action, reqID: (obj["reqId"] as? NSNumber)?.intValue ?? 0,
                                      error: (obj["error"] as? NSNumber)?.intValue ?? 0, connRequest: nil)
        if let cr = obj["connRequest"] as? [String: Any], !cr.isEmpty {
            var candidates: [DSPSNCandidate] = []
            for c in (cr["candidate"] as? [[String: Any]]) ?? [] {
                let kind = DSPSNCandidate.Kind(rawValue: (c["type"] as? String) ?? "") ?? .staticAddress
                candidates.append(DSPSNCandidate(
                    kind: kind,
                    addr: (c["addr"] as? String) ?? "",
                    mappedAddr: (c["mappedAddr"] as? String) ?? "",
                    port: UInt16(truncatingIfNeeded: (c["port"] as? NSNumber)?.intValue ?? 0),
                    mappedPort: UInt16(truncatingIfNeeded: (c["mappedPort"] as? NSNumber)?.intValue ?? 0)))
            }
            var hashed = Data(base64Encoded: (cr["localHashedId"] as? String) ?? "") ?? Data()
            if hashed.count < 20 { hashed.append(Data(count: 20 - hashed.count)) }
            msg.connRequest = DSPSNConnectionRequest(
                sid: UInt32(truncatingIfNeeded: (cr["sid"] as? NSNumber)?.intValue ?? 0),
                peerSid: UInt32(truncatingIfNeeded: (cr["peerSid"] as? NSNumber)?.intValue ?? 0),
                skey: Data(base64Encoded: (cr["skey"] as? String) ?? "") ?? Data(count: 16),
                natType: (cr["natType"] as? NSNumber)?.intValue ?? 0,
                candidates: candidates,
                localHashedID: hashed.prefix(20))
        }
        return msg
    }

    /// Serializes a session message exactly like the official app (escaped JSON inside a string,
    /// including the deliberately odd `localPeerAddr` / empty MAC fields).
    private func serializeSessionMessage(action: String, reqID: Int, connRequest: DSPSNConnectionRequest?) -> String {
        let connJSON: String
        if let cr = connRequest {
            let candidates = cr.candidates.map { c in
                "{\\\"type\\\":\\\"\(c.kind.rawValue)\\\",\\\"addr\\\":\\\"\(c.addr)\\\",\\\"mappedAddr\\\":\\\"\(c.mappedAddr)\\\",\\\"port\\\":\(c.port),\\\"mappedPort\\\":\(c.mappedPort)}"
            }.joined(separator: ",")
            let hashed = cr.localHashedID.allSatisfy { $0 == 0 } ? "" : cr.localHashedID.base64EncodedString()
            let peer = "{\\\"accountId\\\":\\\"\(accountID)\\\",\\\"platform\\\":\\\"REMOTE_PLAY\\\"}"
            connJSON = "{\\\"sid\\\":\(cr.sid),\\\"peerSid\\\":\(cr.peerSid),\\\"skey\\\":\\\"\(cr.skey.base64EncodedString())\\\",\\\"natType\\\":\(cr.natType),\\\"candidate\\\":[\(candidates)],\\\"defaultRouteMacAddr\\\":\\\"\\\",\\\"localPeerAddr\\\":\(peer),\\\"localHashedId\\\":\\\"\(hashed)\\\"}"
        } else {
            connJSON = "{}"
        }
        return "{\\\"action\\\":\\\"\(action)\\\",\\\"reqId\\\":\(reqID),\\\"error\\\":0,\\\"connRequest\\\":\(connJSON)}"
    }

    private func sendSessionMessage(action: String, reqID: Int, connRequest: DSPSNConnectionRequest?) throws {
        let body = serializeSessionMessage(action: action, reqID: reqID, connRequest: connRequest)
        let envelope = "{\"channel\":\"remote_play:1\",\"payload\":\"ver=1.0, type=text, body=\(body)\",\"to\":[{\"accountId\":\"\(accountID)\",\"deviceUniqueId\":\"\(consoleDUIDHex)\",\"platform\":\"\(isPS5 ? "PS5" : "PS4")\"}]}"
        let (status, _) = try http("POST", "https://web.np.playstation.com/api/sessionManager/v1/remotePlaySessions/\(sessionID)/sessionMessage",
                                   body: envelope, headers: ["Content-Type": "application/json; charset=utf-8"])
        guard (200..<300).contains(status) else {
            throw DualStreamError.networkFailure("Message de session PSN refusé (HTTP \(status))")
        }
    }

    // MARK: Offer / STUN

    private func createOffer() throws {
        if offerSocket >= 0 {
            Darwin.close(offerSocket)
            offerSocket = -1
        }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DualStreamError.networkFailure("Socket UDP indisponible") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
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
        let localPort = UInt16(bigEndian: addr.sin_port)
        offerSocket = fd

        clientLocalIP = Self.primaryLocalIPv4() ?? "10.0.2.15"
        let local = DSPSNCandidate(kind: .local, addr: clientLocalIP, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
        var candidates: [DSPSNCandidate] = []
        var stunCandidate: DSPSNCandidate?

        if let (extAddr, extPort) = stunExternalAddress(fd: fd) {
            let stun = DSPSNCandidate(kind: .stun, addr: extAddr, mappedAddr: "0.0.0.0", port: extPort, mappedPort: 0)
            let staticCand = DSPSNCandidate(kind: .staticAddress, addr: extAddr, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
            let increment = stunPortIncrement ?? 0
            if increment != 0 {
                // Sequential port allocation: also advertise the next ports the NAT may hand out.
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
            let staticCand = DSPSNCandidate(kind: .staticAddress, addr: clientLocalIP, mappedAddr: "0.0.0.0", port: localPort, mappedPort: 0)
            candidates = [staticCand, local]
            logger?.log(.info, category: "Internet", "STUN indisponible : seule l'adresse locale sera proposée")
        }

        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        localCandidates = [local, stunCandidate ?? candidates[0]]
        let req = DSPSNConnectionRequest(sid: UInt32(sidLocal), peerSid: UInt32(sidConsole), skey: Data(count: 16),
                                         natType: 2, candidates: candidates, localHashedID: hashedIDLocal)
        ourOffer = DSPSNSessionMessage(action: "OFFER", reqID: localReqID, error: 0, connRequest: req)
        localReqID += 1
    }

    /// Returns the public address of `fd` as seen by STUN. The first call also measures how the
    /// NAT allocates ports (same port for every destination, or +N per new destination).
    private func stunExternalAddress(fd: Int32) -> (String, UInt16)? {
        var results: [(String, UInt16)] = []
        let wanted = stunPortIncrement == nil ? 3 : 1
        for (host, port) in Self.stunServers {
            if let r = Self.stunRequest(fd: fd, host: host, port: port, timeoutMs: 1500) {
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

    static func stunRequest(fd: Int32, host: String, port: UInt16, timeoutMs: Int32) -> (String, UInt16)? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else { return nil }
        defer { freeaddrinfo(res) }

        var request = [UInt8](repeating: 0, count: 20)
        request[1] = 0x01
        request[4] = 0x21; request[5] = 0x12; request[6] = 0xA4; request[7] = 0x42
        let tid = randomBytes(12)
        for i in 0..<12 { request[8 + i] = tid[i] }
        guard Darwin.sendto(fd, request, request.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen) == request.count else { return nil }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        var buf = [UInt8](repeating: 0, count: 1024)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let left = Int32((deadline - DispatchTime.now().uptimeNanoseconds) / 1_000_000)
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
        for i in 0..<20 { buf[0x04 + i] = hashedIDLocal[i] }
        for i in 0..<20 { buf[0x24 + i] = hashedIDConsole[hashedIDConsole.startIndex + i] }
        Self.putBE16(&buf, 0x44, sidLocal)
        Self.putBE16(&buf, 0x46, sidConsole)
        for i in 0..<5 { buf[0x4B + i] = id[i] }
        return buf
    }

    private func makeResponse(to request: [UInt8], candidate: DSPSNCandidate) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 88)
        Self.putBE32(&buf, 0, Self.msgTypeResponse)
        for i in 0..<20 { buf[0x04 + i] = hashedIDLocal[i] }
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
        let fd = offerSocket
        guard fd >= 0 else { throw DualStreamError.invalidState("Socket d'offre absent") }

        struct Target { var candidate: DSPSNCandidate; var addr: sockaddr_in; var responses: Int }
        var targets: [Target] = []
        for c in consoleCandidates {
            var sin = sockaddr_in()
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_port = c.port.bigEndian
            guard inet_pton(AF_INET, c.addr, &sin.sin_addr) == 1 else { continue }
            targets.append(Target(candidate: c, addr: sin, responses: 0))
        }
        guard !targets.isEmpty else { throw DualStreamError.protocolError("Aucun candidat IPv4 côté console") }

        let requestID = Self.randomBytes(5)
        let request = makeRequest(id: requestID)
        func send(_ bytes: [UInt8], to addr: sockaddr_in) {
            var a = addr
            _ = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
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
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 500)
            if rc == 0 {
                tries += 1
                if tries > 20 && !receivedResponse { break }
                for t in targets { send(request, to: t.addr) }
                continue
            }
            if rc < 0 { if errno == EINTR { continue }; break }

            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &fromLen) }
            }
            guard n == 88 else { continue }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let fromIP = String(cString: ipBuf)
            let fromPort = UInt16(bigEndian: from.sin_port)

            var index = targets.firstIndex { $0.candidate.addr == fromIP && $0.candidate.port == fromPort }
            if index == nil {
                // Peer reached us from an address it did not advertise (port-rewriting NAT).
                targets.append(Target(candidate: DSPSNCandidate(kind: .derived, addr: fromIP, mappedAddr: "0.0.0.0",
                                                                port: fromPort, mappedPort: 0), addr: from, responses: 0))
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

            // Selected: connect the socket to this console address.
            var target = targets[i].addr
            let connected = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { throw DualStreamError.networkFailure("Connexion UDP au candidat console impossible") }
            offerSocket = -1
            var selected = targets[i].candidate
            if !receiveRequestsAndRespond(sock: fd, candidate: selected, timeoutMs: 1000) && !respondedToConsole {
                logger?.log(.debug, category: "Internet", "La console n'a pas renvoyé de requête de confirmation")
            }
            let isPrivate = selected.addr.hasPrefix("10.") || selected.addr.hasPrefix("192.168.")
                || (selected.addr.hasPrefix("172.") && (16...31).contains(Int(selected.addr.split(separator: ".")[1]) ?? 0))
            if selected.kind == .local || (selected.kind == .derived && isPrivate) {
                selected.mappedAddr = localCandidates.first?.addr ?? clientLocalIP
                selected.mappedPort = localCandidates.first?.port ?? 0
            } else {
                selected.mappedAddr = localCandidates.last?.addr ?? clientLocalIP
                selected.mappedPort = localCandidates.last?.port ?? 0
            }
            return (fd, selected)
        }
        throw DualStreamError.timeout("La console est injoignable depuis ce réseau (perçage NAT impossible)")
    }

    /// Answers console REQ packets on a connected socket until it stays quiet for `timeoutMs`.
    @discardableResult
    private func receiveRequestsAndRespond(sock: Int32, candidate: DSPSNCandidate, timeoutMs: Int32) -> Bool {
        var received = false
        var buf = [UInt8](repeating: 0, count: 1500)
        while true {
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
    }

    private func isCanceled() -> Bool {
        notifCondition.lock()
        defer { notifCondition.unlock() }
        return canceled
    }

    // MARK: Helpers

    static func randomBytes(_ count: Int) -> Data {
        var d = Data(count: count)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return d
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
    /// the Don't-Fragment bit). Mobile hotspots often carry less than Ethernet's 1472 bytes.
    public static func probeUDPPayloadLimit(host: String = "1.1.1.1") -> Int? {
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
            let deadline = DispatchTime.now().uptimeNanoseconds + 700_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&pfd, 1, 200) > 0 else { continue }
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                guard n > 0 else { continue }
                // macOS ICMP datagram sockets deliver the IP header too.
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

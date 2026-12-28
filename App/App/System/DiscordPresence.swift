import Foundation

// MARK: - Activity

/// What DualStream shows on the user's Discord profile ("Playing DualStream").
struct DiscordActivity: Equatable, Sendable {
    var details: String?
    var state: String?
    var largeImageURL: String?
    var largeText: String?
    var smallImageURL: String?
    var smallText: String?
    var start: Date?

    /// `activity` object of a SET_ACTIVITY command. Images are HTTPS URLs, which Discord shows through its
    /// media proxy (no asset has to be uploaded to the Discord application).
    var payload: [String: Any] {
        var activity: [String: Any] = [:]
        if let details { activity["details"] = Self.clip(details) }
        if let state { activity["state"] = Self.clip(state) }
        var assets: [String: Any] = [:]
        if let largeImageURL { assets["large_image"] = largeImageURL }
        if let largeText { assets["large_text"] = Self.clip(largeText) }
        if let smallImageURL { assets["small_image"] = smallImageURL }
        if let smallText { assets["small_text"] = Self.clip(smallText) }
        if !assets.isEmpty { activity["assets"] = assets }
        if let start { activity["timestamps"] = ["start": Int(start.timeIntervalSince1970)] }
        return activity
    }

    /// Discord refuses texts under 2 or over 128 characters.
    static func clip(_ text: String) -> String {
        let t = text.count > 128 ? String(text.prefix(127)) + "…" : text
        return t.count < 2 ? t + " " : t
    }
}

// MARK: - IPC client

/// Talks to the Discord desktop app over its local IPC socket (`$TMPDIR/discord-ipc-N`), the documented way
/// for a game to set its Rich Presence. Nothing goes over the network from here: Discord does that itself.
/// When Discord is not running, the client tries again every 15 s without any visible effect.
final class DiscordIPCClient: @unchecked Sendable {
    enum Opcode: UInt32 { case handshake = 0, frame = 1, close = 2, ping = 3, pong = 4 }

    private let applicationID: String
    private let socketDirectory: String
    private let queue = DispatchQueue(label: "com.nadhir.dualstream.discord", qos: .utility)

    // State below is touched on `queue` only.
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var ready = false
    private var wanted: DiscordActivity?
    private var wantsClear = false
    private var sent: DiscordActivity?
    private var sentSomething = false
    private var lastSend: Date = .distantPast
    private var sendScheduled = false
    private var retryTimer: DispatchSourceTimer?
    private var running = false
    /// Called (on the client queue) when Discord accepted the connection, for logs.
    var onReady: (@Sendable (String) -> Void)?
    /// Called (on the client queue) with each answer to a command: (command, error message or nil).
    var onResponse: (@Sendable (String, String?) -> Void)?

    init(applicationID: String, socketDirectory: String? = nil) {
        self.applicationID = applicationID
        self.socketDirectory = socketDirectory
            ?? ProcessInfo.processInfo.environment["TMPDIR"]
            ?? NSTemporaryDirectory()
    }

    deinit {
        retryTimer?.cancel()
        readSource?.cancel()
    }

    /// Shows `activity` (nil clears it). Only the latest value is sent, at most once every 4 s
    /// (Discord accepts 5 updates per 20 s).
    func setActivity(_ activity: DiscordActivity?) {
        queue.async { [self] in
            wanted = activity
            wantsClear = activity == nil
            if !running {
                running = true
                connectIfNeeded()
                startRetryTimer()
            }
            scheduleSend()
        }
    }

    /// Clears the activity and closes the connection.
    func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            running = false
            retryTimer?.cancel()
            retryTimer = nil
            if ready, sentSomething { send(op: .frame, json: command(activity: nil)) }
            disconnect()
            wanted = nil
            completion?()
        }
    }

    // MARK: Connection

    private func startRetryTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in self?.connectIfNeeded() }
        timer.resume()
        retryTimer = timer
    }

    private func connectIfNeeded() {
        guard running, fd < 0 else { return }
        for index in 0..<10 {
            let path = (socketDirectory as NSString).appendingPathComponent("discord-ipc-\(index)")
            guard FileManager.default.fileExists(atPath: path), let socket = Self.openSocket(path: path) else { continue }
            fd = socket
            buffer.removeAll()
            ready = false
            let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            source.setCancelHandler { close(socket) }
            source.resume()
            readSource = source
            send(op: .handshake, json: ["v": 1, "client_id": applicationID])
            return
        }
    }

    private static func openSocket(path: String) -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(s); return nil }
        return s
    }

    private func disconnect() {
        readSource?.cancel()   // closes the socket
        readSource = nil
        fd = -1
        ready = false
        sent = nil
        sentSomething = false
        buffer.removeAll()
    }

    // MARK: Frames

    static func frame(op: Opcode, json: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        var header = Data(count: 8)
        header.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: op.rawValue.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt32(body.count).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        return header + body
    }

    /// Splits complete frames off the front of `data`.
    static func takeFrames(from data: inout Data) -> [(op: UInt32, json: [String: Any])] {
        var frames: [(UInt32, [String: Any])] = []
        while data.count >= 8 {
            let bytes = [UInt8](data.prefix(8))
            let op = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let length = Int(UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24)
            guard data.count >= 8 + length else { break }
            let body = data.subdata(in: data.startIndex + 8 ..< data.startIndex + 8 + length)
            data.removeFirst(8 + length)
            frames.append((op, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]))
        }
        return frames
    }

    private func send(op: Opcode, json: [String: Any]) {
        guard fd >= 0, let data = Self.frame(op: op, json: json) else { return }
        let ok = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        if !ok { disconnect() }
    }

    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &chunk, chunk.count)
        guard n > 0 else { disconnect(); return }
        buffer.append(contentsOf: chunk[0..<n])
        for frame in Self.takeFrames(from: &buffer) {
            switch Opcode(rawValue: frame.op) {
            case .frame:
                if frame.json["evt"] as? String == "READY" {
                    ready = true
                    let user = (frame.json["data"] as? [String: Any])?["user"] as? [String: Any]
                    onReady?(user?["username"] as? String ?? "")
                    scheduleSend()
                } else if let cmd = frame.json["cmd"] as? String {
                    let error = frame.json["evt"] as? String == "ERROR"
                        ? ((frame.json["data"] as? [String: Any])?["message"] as? String ?? "?") : nil
                    onResponse?(cmd, error)
                }
            case .ping:
                send(op: .pong, json: frame.json)
            case .close:
                disconnect()   // wrong application ID, Discord quitting…: try again later
                return
            default:
                break
            }
        }
    }

    // MARK: Activity

    private func command(activity: DiscordActivity?) -> [String: Any] {
        var args: [String: Any] = ["pid": Int(ProcessInfo.processInfo.processIdentifier)]
        if let activity { args["activity"] = activity.payload }
        return ["cmd": "SET_ACTIVITY", "args": args, "nonce": UUID().uuidString]
    }

    private func scheduleSend() {
        guard ready, !sendScheduled else { return }
        let wait = max(0, 4 - Date().timeIntervalSince(lastSend))
        sendScheduled = true
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.sendScheduled = false
            guard self.ready, self.running else { return }
            if self.wantsClear {
                guard self.sentSomething else { return }
                self.send(op: .frame, json: self.command(activity: nil))
                self.sentSomething = false
                self.sent = nil
            } else {
                guard let wanted = self.wanted, wanted != self.sent || !self.sentSomething else { return }
                self.send(op: .frame, json: self.command(activity: wanted))
                self.sent = wanted
                self.sentSomething = true
            }
            self.lastSend = Date()
        }
    }
}

// MARK: - Game artwork

/// Square artwork of a PlayStation game from its title ID (CUSA… for PS4, PPSA… for PS5), read from the
/// public PlayStation Store catalogue. No account or token is sent. Results (found or not) are cached.
actor PlayStationArtworkLookup {
    static let shared = PlayStationArtworkLookup()
    private var cache: [String: String?] = [:]
    private let stores = ["US/en", "GB/en", "FR/fr", "JP/ja"]

    func artworkURL(titleID: String) async -> String? {
        let id = titleID.uppercased()
        guard id.range(of: #"^[A-Z]{4}\d{5}$"#, options: .regularExpression) != nil else { return nil }
        return await image(key: id, path: "titlecontainer", item: "\(id)_00")
    }

    /// Cover of one store product, e.g. "UP0002-PPSA01649_00-CODMW4STANDARD01".
    func artworkURL(productID: String) async -> String? {
        guard productID.range(of: #"^[A-Z]{2}\d{4}-[A-Z]{4}\d{5}_\d{2}-[A-Z0-9]{16}$"#, options: .regularExpression) != nil else { return nil }
        return await image(key: productID, path: "container", item: productID)
    }

    private func image(key id: String, path: String, item: String) async -> String? {
        if let cached = cache[id] { return cached }
        var found: String?
        var answered = false
        for store in stores {
            guard let url = URL(string: "https://store.playstation.com/store/api/chihiro/00_09_000/\(path)/\(store)/999/\(item)") else { continue }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { continue }
            answered = true
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let image = Self.bestImage(in: json) { found = image; break }
        }
        if answered { cache[id] = found } // offline: tried again next time
        return found
    }

    /// Smaller JPEG of a store image (about 80 KB instead of 1.5 MB), from Sony's own image server.
    static func thumbnail(_ url: String, width: Int = 440) -> URL? {
        let prefix = "https://vulcan.dl.playstation.net/"
        guard url.hasPrefix(prefix) else { return URL(string: url) }
        return URL(string: "https://image.api.playstation.com/vulcan/\(url.dropFirst(prefix.count))?w=\(width)")
    }

    /// Prefers the square icon (type 1), then the cover (10), then the master art (12), HTTPS only.
    static func bestImage(in json: [String: Any]) -> String? {
        let images = (json["images"] as? [[String: Any]] ?? []).compactMap { entry -> (Int, String)? in
            guard let url = entry["url"] as? String, url.hasPrefix("https://") else { return nil }
            return (entry["type"] as? Int ?? -1, url)
        }
        for type in [1, 10, 12] {
            if let match = images.first(where: { $0.0 == type }) { return match.1 }
        }
        return images.first?.1
    }
}

// MARK: - Presence controller

/// Turns the app state into a Discord activity: app open (menus), connecting, or playing a game, with the
/// game's artwork when the console reports which game runs.
@MainActor
final class DiscordPresenceController {
    struct Input: Equatable {
        var enabled: Bool
        var isStreaming: Bool
        var isConnecting: Bool
        var consoleIsPS5: Bool
        var game: RunningGame?
    }

    /// Discord application of DualStream (its name is what Discord shows: "Playing DualStream").
    nonisolated static var applicationID: String? {
        let id = (Bundle.main.object(forInfoDictionaryKey: "DSDiscordApplicationID") as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return id.isEmpty || !id.allSatisfy(\.isNumber) ? nil : id
    }

    nonisolated static let appIconURL = "https://raw.githubusercontent.com/Nadhir-BM/DualStream/main/App/Resources/AppIcon-Violet.png"

    private let client: DiscordIPCClient?
    private var last: Input?
    private var streamStart: Date?
    private var artworkTask: Task<Void, Never>?
    private var artwork: (titleID: String, url: String?)?

    init(client: DiscordIPCClient? = DiscordPresenceController.applicationID.map { DiscordIPCClient(applicationID: $0) }) {
        self.client = client
    }

    var isAvailable: Bool { client != nil }

    /// Writes connection events and Discord's answers to the app log.
    func setLogger(_ log: @escaping @Sendable (String) -> Void) {
        client?.onReady = { user in log("Discord connecté (\(user.isEmpty ? "compte inconnu" : user))") }
        client?.onResponse = { cmd, error in
            if let error { log("Discord a refusé \(cmd) : \(error)") }
        }
        self.log = log
    }
    private var log: (@Sendable (String) -> Void)?

    func update(_ input: Input) {
        guard let client, input != last else { return }
        let wasActive = (last?.isStreaming ?? false) || (last?.isConnecting ?? false)
        last = input
        guard input.enabled else {
            artworkTask?.cancel()
            client.stop()
            return
        }
        if input.isStreaming || input.isConnecting {
            if !wasActive { streamStart = Date() }
        } else {
            streamStart = nil
        }
        if let titleID = input.game?.titleID, artwork?.titleID != titleID {
            artwork = (titleID, nil)
            artworkTask?.cancel()
            artworkTask = Task { [weak self] in
                let url = await PlayStationArtworkLookup.shared.artworkURL(titleID: titleID)
                guard let self, !Task.isCancelled, self.artwork?.titleID == titleID else { return }
                self.artwork = (titleID, url)
                if let last = self.last { client.setActivity(self.activity(for: last)) }
            }
        }
        let next = activity(for: input)
        log?("Discord : \(next.details ?? "-") / \(next.state ?? "-")")
        client.setActivity(next)
    }

    func shutdown() {
        artworkTask?.cancel()
        client?.stop()
    }

    func activity(for input: Input) -> DiscordActivity {
        let console = input.consoleIsPS5 ? "PS5" : "PS4"
        var activity = DiscordActivity(largeImageURL: Self.appIconURL, largeText: "DualStream")
        if input.isStreaming {
            if let game = input.game {
                activity.details = game.name
                activity.state = L("Remote Play sur %@", console)
                if let titleID = game.titleID, artwork?.titleID == titleID, let url = artwork?.url {
                    activity.largeImageURL = url
                    activity.largeText = game.name
                    activity.smallImageURL = Self.appIconURL
                    activity.smallText = "DualStream"
                }
            } else {
                activity.details = L("En jeu sur %@", console)
                activity.state = "Remote Play"
            }
            activity.start = streamStart
        } else if input.isConnecting {
            activity.details = L("Connexion à la %@…", console)
            activity.start = streamStart
        } else {
            activity.details = L("Dans les menus")
        }
        return activity
    }
}

import XCTest
@testable import DualStream

final class DiscordPresenceTests: XCTestCase {
    func testFrameRoundTrip() throws {
        var data = try XCTUnwrap(DiscordIPCClient.frame(op: .frame, json: ["cmd": "SET_ACTIVITY"]))
        XCTAssertEqual(Array(data.prefix(4)), [1, 0, 0, 0])
        data.append(contentsOf: [3, 0])   // start of a next frame, incomplete
        let frames = DiscordIPCClient.takeFrames(from: &data)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.op, 1)
        XCTAssertEqual(frames.first?.json["cmd"] as? String, "SET_ACTIVITY")
        XCTAssertEqual(data.count, 2)
    }

    func testPayloadClipsTexts() {
        let activity = DiscordActivity(details: String(repeating: "a", count: 200), state: "x",
                                       largeImageURL: "https://example.com/a.png", start: Date(timeIntervalSince1970: 100))
        let payload = activity.payload
        XCTAssertEqual((payload["details"] as? String)?.count, 128)
        XCTAssertEqual(payload["state"] as? String, "x ")
        XCTAssertEqual((payload["assets"] as? [String: Any])?["large_image"] as? String, "https://example.com/a.png")
        XCTAssertEqual((payload["timestamps"] as? [String: Any])?["start"] as? Int, 100)
    }

    func testStoreImagePreference() {
        let json: [String: Any] = ["images": [["type": 12, "url": "https://x/master.jpg"],
                                              ["type": 10, "url": "https://x/cover.png"],
                                              ["type": 1, "url": "http://x/insecure.png"]]]
        XCTAssertEqual(PlayStationArtworkLookup.bestImage(in: json), "https://x/cover.png")
        XCTAssertNil(PlayStationArtworkLookup.bestImage(in: [:]))
    }

    @MainActor
    func testActivityTexts() {
        let controller = DiscordPresenceController(client: nil)
        let idle = controller.activity(for: .init(enabled: true, isStreaming: false, isConnecting: false, consoleIsPS5: true, game: nil))
        XCTAssertEqual(idle.details, L("Dans les menus"))
        XCTAssertNil(idle.start)
        let playing = controller.activity(for: .init(enabled: true, isStreaming: true, isConnecting: false, consoleIsPS5: false,
                                                     game: RunningGame(name: "Returnal", titleID: "PPSA01284")))
        XCTAssertEqual(playing.details, "Returnal")
        XCTAssertEqual(playing.state, L("Remote Play sur %@", "PS4"))
        XCTAssertEqual(playing.largeImageURL, DiscordPresenceController.appIconURL)   // artwork not loaded yet
    }

    /// Full exchange with a fake Discord: handshake with the application ID, READY, then SET_ACTIVITY.
    func testTalksToDiscordSocket() throws {
        let dir = "/tmp/dsipc-\(getpid())"
        try? FileManager.default.removeItem(atPath: dir)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try FakeDiscord(path: dir + "/discord-ipc-0")

        let client = DiscordIPCClient(applicationID: "123456789", socketDirectory: dir)
        client.setActivity(DiscordActivity(details: "Returnal", state: "Remote Play sur PS5"))

        let handshake = try XCTUnwrap(server.readFrame())
        XCTAssertEqual(handshake.op, 0)
        XCTAssertEqual(handshake.json["client_id"] as? String, "123456789")
        server.write(op: 1, json: ["cmd": "DISPATCH", "evt": "READY", "data": ["user": ["username": "test"]]])

        let command = try XCTUnwrap(server.readFrame())
        XCTAssertEqual(command.op, 1)
        XCTAssertEqual(command.json["cmd"] as? String, "SET_ACTIVITY")
        let activity = (command.json["args"] as? [String: Any])?["activity"] as? [String: Any]
        XCTAssertEqual(activity?["details"] as? String, "Returnal")

        let stopped = expectation(description: "stopped")
        client.stop { stopped.fulfill() }
        wait(for: [stopped], timeout: 2)
        let clear = try XCTUnwrap(server.readFrame())
        XCTAssertNil((clear.json["args"] as? [String: Any])?["activity"])
    }
}

/// Minimal Discord IPC server on a Unix socket.
private final class FakeDiscord {
    private let listener: Int32
    private var conn: Int32 = -1
    private var buffer = Data()

    init(path: String) throws {
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes); $0[bytes.count] = 0 }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 1) == 0 else { throw NSError(domain: "FakeDiscord", code: 1) }
    }

    deinit {
        if conn >= 0 { close(conn) }
        close(listener)
    }

    func readFrame(timeout: TimeInterval = 8) -> (op: UInt32, json: [String: Any])? {
        let deadline = Date().addingTimeInterval(timeout)
        if conn < 0 {
            var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return nil }
            conn = accept(listener, nil, nil)
        }
        while Date() < deadline {
            if let frame = DiscordIPCClient.takeFrames(from: &buffer).first { return frame }
            var pfd = pollfd(fd: conn, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 500) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(conn, &chunk, chunk.count)
            guard n > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
        return nil
    }

    func write(op: UInt32, json: [String: Any]) {
        guard let data = DiscordIPCClient.frame(op: DiscordIPCClient.Opcode(rawValue: op)!, json: json) else { return }
        _ = data.withUnsafeBytes { Darwin.write(conn, $0.baseAddress!, $0.count) }
    }
}

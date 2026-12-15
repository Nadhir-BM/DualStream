import XCTest
@testable import DualStream

/// The AirDrop / AWDL service script, run as the current user with a fake `ifconfig` and a stand-in process.
@MainActor
final class AWDLServiceTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("awdl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The script with the watched process renamed, a fake ifconfig logging its calls, one round only.
    private func runOnce(appName: String, paused: Bool = false) throws -> String {
        let script = AWDLSuppressor.script.replacingOccurrences(of: "pgrep -qx DualStream", with: "pgrep -qx \(appName)")
        let scriptURL = folder.appendingPathComponent("s.sh"), log = folder.appendingPathComponent("log")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: log)
        let fake = folder.appendingPathComponent("ifconfig")
        try "#!/bin/sh\necho \"$*\" >> '\(log.path)'\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        let pause = folder.appendingPathComponent("pause")
        if paused { FileManager.default.createFile(atPath: pause.path, contents: Data()) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path]
        p.environment = ["IFCONFIG": fake.path, "PAUSE": pause.path, "ONCE": "1"]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    }

    func testScriptIsValidAndVersioned() throws {
        let url = folder.appendingPathComponent("s.sh")
        try AWDLSuppressor.script.write(to: url, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-n", url.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertTrue(AWDLSuppressor.script.contains(AWDLSuppressor.versionMarker))
        XCTAssertTrue(AWDLSuppressor.plist.contains(AWDLSuppressor.scriptPath))
        // Only the exact program name counts: a command line that mentions the app does not.
        XCTAssertTrue(AWDLSuppressor.script.contains("pgrep -qx DualStream"))
    }

    func testDoesNothingWhileTheAppIsClosed() throws {
        XCTAssertEqual(try runOnce(appName: "NoSuchAppForAWDLTest"), "")
    }

    func testTurnsAWDLOffWhileTheAppRunsOnWiFiAndNotWhenPaused() throws {
        // A `sleep` process stands in for DualStream.
        let standIn = Process()
        standIn.executableURL = URL(fileURLWithPath: "/bin/sleep")
        standIn.arguments = ["10"]
        try standIn.run()
        defer { standIn.terminate() }
        Thread.sleep(forTimeInterval: 0.3)   // until the new process carries its own name
        let onWiFi = Self.defaultRouteIsWiFi()
        XCTAssertEqual(try runOnce(appName: "sleep"), onWiFi ? "awdl0 down\n" : "")
        XCTAssertEqual(try runOnce(appName: "sleep", paused: true), "")
    }

    private static func defaultRouteIsWiFi() -> Bool {
        func run(_ cmd: String) -> String {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", cmd]; p.standardOutput = pipe
            try? p.run(); p.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let wifi = run("/usr/sbin/networksetup -listallhardwareports | /usr/bin/awk '/Wi-Fi|AirPort/{getline; print $2; exit}'")
        let route = run("/sbin/route -n get default | /usr/bin/awk '/interface:/{print $2}'")
        return !wifi.isEmpty && wifi == route
    }
}

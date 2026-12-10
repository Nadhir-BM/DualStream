import XCTest
import DualStreamKit
@testable import DualStream

/// The settings files hold the PSN tokens and the consoles' pairing keys: they must be owner-only.
@MainActor
final class SettingsFilePermissionTests: XCTestCase {
    private func mode(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testSavedFilesAreOwnerOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir, useUserDefaults: false)
        store.preferences.audioVolume = 0.42
        store.preferences.manualEntries = [ManualConsoleEntry(hostAddress: "192.0.2.10")]
        store.flushPendingPersistence()
        XCTAssertEqual(try mode(dir.appendingPathComponent("preferences.json")), 0o600)
        XCTAssertEqual(try mode(dir.appendingPathComponent("consoles.json")), 0o600)
        XCTAssertEqual(try mode(dir), 0o700)

        // A file left world-readable by an older version is tightened when the app starts.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("consoles.json").path)
        _ = SettingsStore(directory: dir, useUserDefaults: false)
        XCTAssertEqual(try mode(dir.appendingPathComponent("consoles.json")), 0o600)
    }
}

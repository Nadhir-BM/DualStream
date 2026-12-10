import XCTest
@testable import DualStream

/// An update only installs a DualStream bundle with an intact signature.
final class UpdateBundleTrustTests: XCTestCase {
    func testOnlyIntactDualStreamBundlesAreAccepted() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = root.appendingPathComponent("build/DualStream.app")
        guard FileManager.default.fileExists(atPath: built.path) else { throw XCTSkip("run Scripts/build_dmg.sh first") }
        let id = try XCTUnwrap(NSDictionary(contentsOf: built.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("upd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent("DualStream.app")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = [built.path, copy.path]
        try ditto.run(); ditto.waitUntilExit()

        XCTAssertTrue(UpdateManager.isTrustedUpdateBundle(copy, expectedBundleID: id))
        XCTAssertFalse(UpdateManager.isTrustedUpdateBundle(copy, expectedBundleID: "com.example.other"), "another app")

        // Altered after signing (corrupt or tampered download): refused.
        let res = copy.appendingPathComponent("Contents/Resources/AppIcon-Violet.png")
        try Data("tampered".utf8).write(to: res)
        XCTAssertFalse(UpdateManager.isTrustedUpdateBundle(copy, expectedBundleID: id), "altered bundle")
    }
}

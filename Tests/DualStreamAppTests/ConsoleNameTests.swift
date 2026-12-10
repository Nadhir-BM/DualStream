import XCTest
import DualStreamKit
@testable import DualStream

/// Custom console names: shown instead of the console's own name, saved by MAC, kept across launches.
final class ConsoleNameTests: XCTestCase {
    func testTitleAndKey() {
        var card = ConsoleCardModel(id: "x", hostAddress: "10.0.0.2", name: "PS5-714", isPS5: true, platform: .ps5,
                                    state: .ready, macAddress: Data([0xAA, 0x01, 0x02, 0x03, 0x04, 0x05]))
        XCTAssertEqual(card.title, "PS5-714")
        XCTAssertEqual(card.nameKey, "mac:aa0102030405")
        card.customName = "PS5 Salon"
        XCTAssertEqual(card.title, "PS5 Salon")
        XCTAssertEqual(card.name, "PS5-714", "the console's own name stays for PSN matching")
        card.macAddress = nil
        XCTAssertEqual(card.nameKey, "host:10.0.0.2")
    }

    func testNamesAndAccountIDsSurviveSaving() throws {
        var prefs = SettingsStore.StoredPreferences()
        prefs.consoleNames = ["mac:aa0102030405": "PS5 Salon"]
        prefs.pairingAccountIDs = ["aa0102030405": "1234567890"]
        let decoded = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(decoded.consoleNames, prefs.consoleNames)
        XCTAssertEqual(decoded.pairingAccountIDs, prefs.pairingAccountIDs)
        let old = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data("{}".utf8))
        XCTAssertTrue(old.consoleNames.isEmpty)
    }
}

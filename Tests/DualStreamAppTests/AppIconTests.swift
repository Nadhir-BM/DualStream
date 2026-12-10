import XCTest
import AppKit
@testable import DualStream

/// The five app icons: violet by default, old saved choices fall back to it, every icon has its file.
final class AppIconTests: XCTestCase {
    func testDefaultAndOldChoicesAreViolet() {
        XCTAssertEqual(AppIconStyle.defaultStyle, .violet)
        XCTAssertEqual(SettingsStore.StoredPreferences().selectedAppIcon, AppIconStyle.violet.rawValue)
        for old in 0...6 { XCTAssertEqual(AppIconStyle.resolved(old), .violet, "old icon \(old)") }
        for style in AppIconStyle.allCases { XCTAssertEqual(AppIconStyle.resolved(style.rawValue), style) }
    }

    func testSavedOldIconLoadsAsViolet() throws {
        let json = #"{"selectedAppIcon": 4}"#.data(using: .utf8)!
        let prefs = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: json)
        XCTAssertEqual(prefs.selectedAppIcon, AppIconStyle.violet.rawValue)
    }

    func testEveryIconHasItsImage() {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Resources")
        for style in AppIconStyle.allCases {
            let image = NSImage(contentsOf: resources.appendingPathComponent("\(style.resourceName).png"))
            XCTAssertNotNil(image, style.resourceName)
            XCTAssertEqual(image?.representations.first?.pixelsWide, 1024, style.resourceName)
        }
        XCTAssertNotNil(NSImage(contentsOf: resources.appendingPathComponent("AppIcon.icns")))
    }
}

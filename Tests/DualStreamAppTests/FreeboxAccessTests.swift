import XCTest

final class FreeboxAccessTests: XCTestCase {
    /// The Freebox API is plain HTTP on the local network. Without this exception, macOS blocks every
    /// call (-1022) and the app wrongly reports that the box refuses to open the ports.
    func testInfoPlistAllowsTheFreeboxAPI() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("App/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let ats = try XCTUnwrap(plist["NSAppTransportSecurity"] as? [String: Any])
        let domains = try XCTUnwrap(ats["NSExceptionDomains"] as? [String: [String: Any]])
        XCTAssertEqual(domains["mafreebox.freebox.fr"]?["NSExceptionAllowsInsecureHTTPLoads"] as? Bool, true)
        XCTAssertNil(ats["NSAllowsArbitraryLoads"], "only the Freebox is exempted")
    }
}

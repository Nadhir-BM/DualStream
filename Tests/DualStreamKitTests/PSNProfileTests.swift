import XCTest
@testable import DualStreamKit

final class PSNProfileTests: XCTestCase {
    func testLargestHTTPSAvatarIsChosen() {
        let json: [String: Any] = ["onlineId": "Player", "avatars": [
            ["size": "s", "url": "https://example.com/s.png"],
            ["size": "xl", "url": "https://example.com/xl.png"],
            ["size": "l", "url": "https://example.com/l.png"],
        ]]
        XCTAssertEqual(DSPSNCloudService.profileAvatarURL(from: json)?.absoluteString, "https://example.com/xl.png")
    }

    func testInsecureOrMissingAvatarIsIgnored() {
        XCTAssertNil(DSPSNCloudService.profileAvatarURL(from: ["avatars": [["size": "l", "url": "http://example.com/a.png"]]]))
        XCTAssertNil(DSPSNCloudService.profileAvatarURL(from: [:]))
    }

    func testProfileDecodesFromOlderSettingsWithoutIt() throws {
        let p = DSPSNProfile(onlineID: "Player", avatarURL: nil, fetchedAt: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(try JSONDecoder().decode(DSPSNProfile.self, from: JSONEncoder().encode(p)), p)
    }
}

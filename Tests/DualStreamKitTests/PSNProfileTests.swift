import XCTest
@testable import DualStreamKit

final class PSNProfileTests: XCTestCase {
    func testSignInPageFollowsTheMacLanguage() {
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: ["ru-RU", "en-US"], systemRegion: "RU"), "ru_RU")
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: ["ru"], systemRegion: "RU"), "ru_RU")
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: ["en-GB"], systemRegion: "RU"), "en_GB")
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: ["es-419"], systemRegion: "MX"), "es_MX")
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: [], systemRegion: "RU"), "en_US")
        XCTAssertEqual(DSPSNCloudService.signInLocale(preferredLanguages: ["ru"], systemRegion: nil), "ru_US")
    }

    func testLoginURLNoLongerForcesFrench() {
        let items = URLComponents(url: DSPSNCloudService.buildLoginURL(), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "request_locale" }?.value, DSPSNCloudService.signInLocale())
    }

    func testLargestHTTPSAvatarIsChosen() {
        let json: [String: Any] = ["onlineId": "Player", "avatars": [
            ["size": "s", "url": "https://example.com/s.png"],
            ["size": "xl", "url": "https://example.com/xl.png"],
            ["size": "l", "url": "https://example.com/l.png"],
        ]]
        XCTAssertEqual(DSPSNCloudService.profileAvatarURL(from: json)?.absoluteString, "https://example.com/xl.png")
    }

    func testProfile2HTTPAvatarIsUpgradedToHTTPS() {
        let profile: [String: Any] = ["onlineId": "Player", "avatarUrls": [
            ["size": "m", "avatarUrl": "http://static-resource.np.community.playstation.net/avatar/m.png"],
            ["size": "xl", "avatarUrl": "http://static-resource.np.community.playstation.net/avatar/xl.png"],
        ]]
        XCTAssertEqual(DSPSNCloudService.profileAvatarURL(from: profile)?.absoluteString,
                       "https://static-resource.np.community.playstation.net/avatar/xl.png")
    }

    func testProfilePictureIsPreferredOverAvatar() {
        let profile: [String: Any] = [
            "avatarUrls": [["size": "xl", "avatarUrl": "http://static-resource.np.community.playstation.net/avatar/xl.png"]],
            "personalDetail": ["profilePictureUrls": [
                ["size": "m", "profilePictureUrl": "https://image.api.np.km.playstation.net/images/?format=png&w=200"],
                ["size": "xl", "profilePictureUrl": "https://image.api.np.km.playstation.net/images/?format=png&w=440"],
            ]],
        ]
        XCTAssertEqual(DSPSNCloudService.profilePictureURL(from: profile)?.absoluteString,
                       "https://image.api.np.km.playstation.net/images/?format=png&w=440")
        XCTAssertNil(DSPSNCloudService.profilePictureURL(from: ["avatarUrls": profile["avatarUrls"]!]))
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

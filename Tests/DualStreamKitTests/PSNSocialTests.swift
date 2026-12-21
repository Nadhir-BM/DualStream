import XCTest
@testable import DualStreamKit

/// Answers shaped like the ones PlayStation sends, with invented people.
final class PSNSocialTests: XCTestCase {
    func testLoginPageAsksForTheMobileAccessAndNoCaptchaBypass() throws {
        let url = DSPSNSocialService.buildLoginURL(locale: "en_US")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        XCTAssertEqual(url.host, "ca.account.sony.com")
        XCTAssertEqual(value("scope"), "psn:mobile.v2.core psn:clientapp")
        XCTAssertEqual(value("redirect_uri"), DSPSNSocialService.redirectURI)
        XCTAssertEqual(value("request_locale"), "en_US")
        XCTAssertNil(value("no_captcha"))
        XCTAssertEqual(DSPSNCloudService.extractAuthorizationCode(from: DSPSNSocialService.redirectURI + "/?code=v3.AbC&cid=1"), "v3.AbC")
        XCTAssertNil(DSPSNCloudService.extractAuthorizationCode(from: DSPSNSocialService.redirectURI + "?error=login_required"))
    }

    func testProfilesFollowTheOrderAskedFor() {
        let json: [String: Any] = ["profiles": [
            ["onlineId": "Kaori", "avatars": [["size": "l", "url": "https://example.com/k.png"]]], ["onlineId": "Max"]]]
        let list = DSPSNSocialService.parseProfiles(json, ids: ["1", "2"])
        XCTAssertEqual(list.map(\.id), ["1", "2"])
        XCTAssertEqual(list[0].avatarURL?.absoluteString, "https://example.com/k.png")
        XCTAssertTrue(DSPSNSocialService.parseProfiles(json, ids: ["1", "2", "3"]).isEmpty, "never put a name on the wrong account")
    }

    func testPresenceGivesTheGameOnlyWhenOnline() {
        let friends = [DSPSNFriend(id: "1", onlineID: "Kaori"), DSPSNFriend(id: "2", onlineID: "Max"), DSPSNFriend(id: "3", onlineID: "Tibo")]
        let game: [[String: Any]] = [["titleName": "Orbite Zéro"]]
        let out = DSPSNSocialService.applyPresences(["basicPresences": [
            ["accountId": "2", "primaryPlatformInfo": ["onlineStatus": "offline", "platform": "PS4", "lastOnlineDate": "2025-04-06T18:36:00.377Z"], "gameTitleInfoList": game],
            ["accountId": "1", "primaryPlatformInfo": ["onlineStatus": "online", "platform": "PS5"], "gameTitleInfoList": game],
        ]], to: friends)
        XCTAssertTrue(out[0].isOnline)
        XCTAssertEqual(out[0].game, "Orbite Zéro")
        XCTAssertFalse(out[1].isOnline)
        XCTAssertNil(out[1].game)
        XCTAssertNotNil(out[1].lastOnline)
        XCTAssertFalse(out[2].isOnline, "no answer for this friend")
    }

    func testChatsAreNewestFirstAndNamedAfterTheOthers() {
        func group(_ id: String, _ name: String, _ time: String, _ people: [[String: Any]], new: Bool) -> [String: Any] {
            ["groupId": id, "groupName": ["value": name, "status": 0], "existsNewArrival": new, "members": people,
             "mainThread": ["threadId": id, "latestMessage": ["messageUid": "1#1", "messageType": 1, "body": "Salut", "createdTimestamp": time,
                                                              "sender": ["accountId": "1", "onlineId": "Kaori"]]]]
        }
        let me: [String: Any] = ["accountId": "9", "onlineId": "Moi"], kaori: [String: Any] = ["accountId": "1", "onlineId": "Kaori"]
        let max: [String: Any] = ["accountId": "2", "onlineId": "Max"]
        let chats = DSPSNSocialService.parseChats(["groups": [
            group("a", "", "1663911908531", [me, kaori], new: false),
            group("b", "Équipe", "1763911908531", [me, kaori, max], new: true),
        ]])
        XCTAssertEqual(chats.map(\.id), ["b", "a"])
        XCTAssertEqual(chats[0].title(myID: "9"), "Équipe")
        XCTAssertTrue(chats[0].hasUnread)
        XCTAssertFalse(chats[0].isDirect(myID: "9"))
        XCTAssertEqual(chats[1].title(myID: "9"), "Kaori")
        XCTAssertTrue(chats[1].isDirect(myID: "9"))
    }

    func testMessagesReadOldestFirstWithTheirKind() {
        let list = DSPSNSocialService.parseMessages(["messages": [
            ["messageUid": "3", "messageType": 77, "createdTimestamp": "3000"],
            ["messageUid": "2", "messageType": 3, "createdTimestamp": "2000"],
            ["messageUid": "1", "messageType": 1, "body": "Coucou", "createdTimestamp": "1000"],
            ["body": "no id"],
        ]])
        XCTAssertEqual(list.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(list.map(\.kind), [.text, .image, .other])
    }
}

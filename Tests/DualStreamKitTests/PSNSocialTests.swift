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

    // MARK: Current game and figures

    func testAnswersAreNeverKept() {
        XCTAssertNil(DSPSNSocialService.session.configuration.urlCache)
    }

    func testCurrentGameNeedsAConsoleOnline() {
        func answer(_ status: String, _ platform: String, games: [[String: Any]] = [["titleName": "Orbite Zéro", "npTitleId": "PPSA01234_00", "conceptIconUrl": "https://example.com/a.png"]]) -> [String: Any] {
            ["basicPresence": ["primaryPlatformInfo": ["onlineStatus": status, "platform": platform], "gameTitleInfoList": games]]
        }
        XCTAssertEqual(DSPSNSocialService.parseCurrentGame(answer("online", "PS5")),
                       DSPSNCurrentGame(name: "Orbite Zéro", titleID: "PPSA01234_00", isPS5: true, imageURL: URL(string: "https://example.com/a.png")))
        XCTAssertEqual(DSPSNSocialService.parseCurrentGame(answer("online", "ps4"))?.isPS5, false)
        XCTAssertNil(DSPSNSocialService.parseCurrentGame(answer("offline", "PS5")))
        XCTAssertNil(DSPSNSocialService.parseCurrentGame(answer("online", "PSPC")))
        XCTAssertNil(DSPSNSocialService.parseCurrentGame(answer("online", "PS5", games: [])))
        XCTAssertNil(DSPSNSocialService.parseCurrentGame([:]))
    }

    func testPlayedGameIsFoundByVersionThenConceptThenName() {
        func title(_ id: String, _ name: String, _ time: String, concept: [String] = []) -> [String: Any] {
            ["titleId": id, "name": name, "playDuration": time, "lastPlayedDateTime": "2024-08-03T19:28:27Z", "concept": ["titleIds": concept]]
        }
        let json: [String: Any] = ["titles": [title("PPSA00001_00", "Orbite Zéro™", "PT1H"), title("CUSA00001_00", "Orbite Zéro", "PT2H", concept: ["CUSA00009_00"])]]
        XCTAssertEqual(DSPSNSocialService.parsePlayed(json, name: "x", titleID: "CUSA00001")?.playTime, 7200)
        XCTAssertEqual(DSPSNSocialService.parsePlayed(json, name: "x", titleID: "CUSA00009_00")?.playTime, 7200)
        let byName = DSPSNSocialService.parsePlayed(json, name: "ORBITE ZERO", titleID: nil)
        XCTAssertEqual(byName?.playTime, 3600)
        XCTAssertNotNil(byName?.lastPlayed, "dates without fractions of a second are read")
        XCTAssertNil(DSPSNSocialService.parsePlayed(json, name: "Autre", titleID: "CUSA77777"))

        // The last one by its date, whatever the order; a game without a date is left out.
        let list: [String: Any] = ["titles": [
            ["name": "Ancien", "lastPlayedDateTime": "2026-01-02T10:00:00Z", "playDuration": "PT1H"],
            ["name": "Recent", "localizedName": "Récent", "lastPlayedDateTime": "2026-12-20T10:00:00.120Z", "playDuration": "PT2H", "imageUrl": "http://x/y.png", "titleId": "PPSA00001_00"],
            ["name": "Sans date"]]]
        let last = DSPSNSocialService.parseLastGame(list, current: nil)
        XCTAssertEqual(last?.name, "Récent")
        XCTAssertEqual(last?.playTime, 7200)
        XCTAssertNil(last?.imageURL, "only https")
        XCTAssertEqual(last?.isCurrent, false)
        let now = DSPSNSocialService.parseLastGame(list, current: DSPSNCurrentGame(name: "Ancien", titleID: "", isPS5: true))
        XCTAssertEqual(now?.name, "Ancien")
        XCTAssertEqual(now?.playTime, 3600)
        XCTAssertEqual(now?.isCurrent, true)
        XCTAssertNil(DSPSNSocialService.parseLastGame([:], current: nil))
        XCTAssertEqual(DSPSNSocialService.parseRecentGames(list, current: nil, limit: 4).map(\.name), ["Récent", "Ancien"])
        XCTAssertEqual(DSPSNSocialService.parseRecentGames(list, current: DSPSNCurrentGame(name: "Ancien", titleID: "", isPS5: true), limit: 4).map(\.name), ["Ancien", "Récent"], "not twice")
        XCTAssertNil(DSPSNSocialService.parsePlayed(json, name: "", titleID: nil))
    }

    func testPlayTimeFormats() {
        XCTAssertEqual(DSPSNSocialService.seconds("PT228H56M33S"), 228 * 3600 + 56 * 60 + 33)
        XCTAssertEqual(DSPSNSocialService.seconds("P1DT2M"), 86_520)
        XCTAssertNil(DSPSNSocialService.seconds("12"))
        XCTAssertNil(DSPSNSocialService.seconds("PTxH"))
    }

    func testTrophiesGiveTheMostRecentOne() {
        var stats = DSPSNGameStats()
        let set = DSPSNSocialService.applyTrophySummary(["titles": [["trophyTitles": [["npCommunicationId": "NPWR1_00", "npServiceName": "trophy2", "progress": 33,
            "earnedTrophies": ["bronze": 17, "silver": 0, "gold": 1, "platinum": 0]]]]]], to: &stats)
        XCTAssertEqual(set?.id, "NPWR1_00")
        XCTAssertEqual(set?.service, "trophy2")
        XCTAssertEqual(stats.progress, 33)
        XCTAssertEqual(stats.earned[.bronze], 17)
        let earned: [String: Any] = ["trophies": [
            ["trophyId": 1, "earned": true, "earnedDateTime": "2025-01-01T10:00:00Z", "trophyType": "bronze"],
            ["trophyId": 2, "earned": true, "earnedDateTime": "2025-03-01T10:00:00Z", "trophyType": "gold"],
            ["trophyId": 3, "earned": false, "trophyType": "silver"]]]
        XCTAssertEqual(DSPSNSocialService.lastEarned(earned)?.id, 2)
        XCTAssertEqual(DSPSNSocialService.lastEarned(earned)?.grade, .gold)
        XCTAssertEqual(DSPSNSocialService.trophyName(2, in: ["trophies": [["trophyId": 2, "trophyName": "Fin"]]]), "Fin")
        XCTAssertNil(DSPSNSocialService.applyTrophySummary(["titles": [["trophyTitles": []]]], to: &stats))
    }

    func testSendingATextMessage() throws {
        let chat = DSPSNChat(id: "a~1/2", threadID: "t", name: "", members: [], lastMessage: nil, modified: Date(), hasUnread: false)
        let request = try DSPSNSocialService.sendRequest("Salut \"toi\" 👋", to: chat, accessToken: "x")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://m.np.playstation.com/api/gamingLoungeGroups/v1/groups/a~1%2F2/threads/t/messages")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["body"] as? String, "Salut \"toi\" 👋")
        XCTAssertEqual(body["messageType"] as? Int, 1)
        XCTAssertEqual(body.count, 2)
        let sent = DSPSNSocialService.parseSent(["messageUid": "1#2", "createdTimestamp": "1663911908531"])
        XCTAssertEqual(sent.id, "1#2")
        XCTAssertEqual(sent.date.timeIntervalSince1970, 1_663_911_908.531, accuracy: 0.001)
        XCTAssertNil(DSPSNSocialService.parseSent([:]).id)
    }
}

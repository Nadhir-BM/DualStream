import XCTest
@testable import DualStreamKit

/// PS4 over the Internet: PSN does not list PS4 consoles, the main PS4 of the account is woken
/// through the user-profile service, and its id is learned when it joins the session.
final class PS4RemotePlayTests: XCTestCase {
    func testWakeURLIsBuiltFromTheProfileBaseURL() {
        let url = DSPSNHolepunchSession.ps4WakeURL(profileBaseURL: "https://fr-prof.np.community.playstation.net/userProfile", onlineID: "Player_One-42")
        XCTAssertEqual(url?.absoluteString, "https://fr-prof.np.community.playstation.net/userProfile/v1/users/Player_One-42/remoteConsole/wakeUp?platform=PS4")
        // Trailing slash tolerated, never a double slash.
        XCTAssertEqual(DSPSNHolepunchSession.ps4WakeURL(profileBaseURL: "https://us-prof.np.community.playstation.net/userProfile/", onlineID: "a")?.absoluteString,
                       "https://us-prof.np.community.playstation.net/userProfile/v1/users/a/remoteConsole/wakeUp?platform=PS4")
    }

    func testWakeURLRejectsUnsafeInput() {
        XCTAssertNil(DSPSNHolepunchSession.ps4WakeURL(profileBaseURL: "http://insecure.example/userProfile", onlineID: "a"))
        XCTAssertNil(DSPSNHolepunchSession.ps4WakeURL(profileBaseURL: "https://x.playstation.net/userProfile", onlineID: ""))
        // A "/" in the online id must not change the path.
        let url = DSPSNHolepunchSession.ps4WakeURL(profileBaseURL: "https://x.playstation.net/p", onlineID: "a/b")
        XCTAssertEqual(url?.path, "/p/v1/users/a/b/remoteConsole/wakeUp".replacingOccurrences(of: "a/b", with: "a%2Fb").removingPercentEncoding)
        XCTAssertTrue(url?.absoluteString.contains("a%2Fb") ?? false)
    }

    func testWakeEnvelopeMatchesTheOfficialFormat() {
        let d1 = Data(repeating: 1, count: 16), d2 = Data(repeating: 2, count: 16)
        let body = DSPSNHolepunchSession.ps4WakeEnvelope(data1: d1, data2: d2, sessionID: "0f1e2d3c-aaaa-4bbb-8ccc-123456789abc")
        XCTAssertEqual(body, "{\"data\":{\"clientType\":\"Windows\",\"data1\":\"\(d1.base64EncodedString())\",\"data2\":\"\(d2.base64EncodedString())\",\"roomId\": 0,\"protocolVer\":\"10.0\",\"sessionId\":\"0f1e2d3c-aaaa-4bbb-8ccc-123456789abc\"},\"dataTypeSuffix\":\"remotePlay\"}")
        // Still valid JSON for PSN.
        let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        XCTAssertEqual((json?["data"] as? [String: Any])?["protocolVer"] as? String, "10.0")
    }

    func testOnlineIDIsReadFromSessionCreated() {
        let notif: [String: Any] = ["dataType": "psn:sessionManager:sys:remotePlaySession:created",
                                    "to": ["accountId": "123", "onlineId": "Player_One-42"]]
        XCTAssertEqual(DSPSNHolepunchSession.onlineID(fromSessionCreated: notif), "Player_One-42")
        XCTAssertNil(DSPSNHolepunchSession.onlineID(fromSessionCreated: ["to": ["onlineId": ""]]))
        XCTAssertNil(DSPSNHolepunchSession.onlineID(fromSessionCreated: [:]))
    }

    func testConsoleIDIsLearnedFromMemberCreated() {
        let duid = String(repeating: "AB", count: 32)
        let notif: [String: Any] = ["body": ["data": ["members": [["deviceUniqueId": duid, "platform": "PS4"]]]]]
        XCTAssertEqual(DSPSNHolepunchSession.memberDUID(from: notif), duid.lowercased())
        // Wrong length or non-hex ids are ignored.
        XCTAssertNil(DSPSNHolepunchSession.memberDUID(from: ["body": ["data": ["members": [["deviceUniqueId": "abcd"]]]]]))
        XCTAssertNil(DSPSNHolepunchSession.memberDUID(from: ["body": ["data": ["members": [["deviceUniqueId": String(repeating: "zz", count: 32)]]]]]))
        XCTAssertNil(DSPSNHolepunchSession.memberDUID(from: [:]))
    }

    func testPS4TargetNeedsNoListedDUID() {
        let target = DSInternetTarget(accessToken: "t", accountIDBytes: Data(count: 8), consoleDUIDHex: "")
        XCTAssertTrue(target.consoleDUIDHex.isEmpty)
    }
}

final class PS4WakeAnswerTests: XCTestCase {
    func testWakeAnswersMapToExplicitErrors() {
        XCTAssertNil(DSPSNHolepunchSession.ps4WakeFailure(status: 204, body: Data()))
        // Real answer recorded from PSN when no PS4 is set as primary for the account.
        let notBound = Data(#"{"error":{"code":2108419,"message":"Failed to send wake-up packet (device not bound)"}}"#.utf8)
        guard case .handshakeFailed(let msg)? = DSPSNHolepunchSession.ps4WakeFailure(status: 404, body: notBound) else { return XCTFail() }
        XCTAssertTrue(msg.contains("PS4 principale") && msg.contains("device not bound"))
        guard case .authenticationFailed? = DSPSNHolepunchSession.ps4WakeFailure(status: 401, body: Data()) else { return XCTFail() }
        guard case .handshakeFailed? = DSPSNHolepunchSession.ps4WakeFailure(status: 404, body: Data()) else { return XCTFail() }
        guard case .networkFailure? = DSPSNHolepunchSession.ps4WakeFailure(status: 503, body: Data()) else { return XCTFail() }
    }
}

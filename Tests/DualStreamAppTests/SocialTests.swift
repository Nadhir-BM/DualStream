import XCTest
import SwiftUI
import DualStreamKit
@testable import DualStream

@MainActor
final class SocialTests: XCTestCase {
    func testTokenFileIsReadThenRemovedAtSignOut() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(SocialStore(directory: dir).isSignedIn)
        let file = dir.appendingPathComponent("psn-social.json")
        try JSONEncoder().encode(DSPSNSocialToken(accessToken: "a", refreshToken: "r", expiresAt: Date())).write(to: file)
        let store = SocialStore(directory: dir)
        XCTAssertTrue(store.isSignedIn)
        store.signOut()
        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFriendOpensTheirOwnChatNotAGroup() {
        let me = DSPSNChat.Member(id: "9", onlineID: "Moi"), kaori = DSPSNChat.Member(id: "1", onlineID: "Kaori"), max = DSPSNChat.Member(id: "2", onlineID: "Max")
        func chat(_ id: String, _ people: [DSPSNChat.Member]) -> DSPSNChat {
            DSPSNChat(id: id, threadID: id, name: "", members: people, lastMessage: nil, modified: Date(), hasUnread: false)
        }
        let store = SocialStore(previewFriends: [], chats: [chat("group", [me, kaori, max]), chat("direct", [me, kaori])], messages: [], openChatID: "group", myID: "9")
        XCTAssertEqual(store.directChat(with: "1")?.id, "direct")
        XCTAssertFalse(store.openDirectChat(with: "2"), "only a group with Max")
        XCTAssertNil(store.openChatID, "the previous chat must not stay open under Max's name")
    }

    func testFriendsInAGameComeFirst() {
        var playing = DSPSNFriend(id: "1", onlineID: "Zoe"); playing.isOnline = true; playing.game = "Jeu"
        var online = DSPSNFriend(id: "2", onlineID: "Max"); online.isOnline = true
        let away = DSPSNFriend(id: "3", onlineID: "Abel")
        XCTAssertEqual(SocialStore.sorted([away, online, playing]).map(\.id), ["1", "2", "3"])
    }

    /// Both pages to PNG, with invented people (DS_SNAPSHOT_DIR=… to run).
    func testRenderPages() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        var kaori = DSPSNFriend(id: "1", onlineID: "Kaori_77"); kaori.isOnline = true; kaori.game = "Orbite Zéro"
        var max = DSPSNFriend(id: "2", onlineID: "MaxLeRenard"); max.lastOnline = Date(timeIntervalSinceNow: -90_000)
        func message(_ i: Int, _ sender: String, _ body: String, _ kind: DSPSNMessage.Kind = .text) -> DSPSNMessage {
            DSPSNMessage(id: "\(i)", kind: kind, body: body, date: Date(timeIntervalSinceNow: Double(i * 60 - 600)), senderID: sender, senderName: sender == "9" ? "Moi" : "Kaori_77")
        }
        let messages = [message(1, "1", "T'es là ce soir ?"), message(2, "9", "Oui, dans 10 minutes"), message(3, "1", "", .image)]
        let me = DSPSNChat.Member(id: "9", onlineID: "Moi")
        let chats = [
            DSPSNChat(id: "a", threadID: "a", name: "", members: [me, .init(id: "1", onlineID: "Kaori_77")], lastMessage: messages[2], modified: Date(), hasUnread: false),
            DSPSNChat(id: "b", threadID: "b", name: "Équipe du jeudi", members: [me, .init(id: "1", onlineID: "Kaori_77"), .init(id: "2", onlineID: "MaxLeRenard")], lastMessage: messages[0], modified: Date(timeIntervalSinceNow: -400_000), hasUnread: true),
        ] + (0..<12).map { i in
            DSPSNChat(id: "x\(i)", threadID: "x", name: "Groupe \(i)", members: [me], lastMessage: messages[0], modified: Date(timeIntervalSinceNow: Double(-(i + 1) * 5_000_000)), hasUnread: false)
        }
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let filled = { SocialStore(previewFriends: [kaori, max], chats: chats, messages: messages, openChatID: "a", myID: "9") }
        let list = filled(); list.closeChat()
        for (name, view) in [("chats", SocialView(social: list, showsFriends: .constant(false))), ("conversation", SocialView(social: filled(), showsFriends: .constant(false))),
                             ("amis", SocialView(social: list, showsFriends: .constant(true), watchedFriends: [kaori.id])),
                             ("invitation", SocialView(social: SocialStore(directory: empty), showsFriends: .constant(false)))] {
            let host = NSHostingView(rootView: view.frame(width: 404, height: 600).background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: 404, height: 600)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("social-\(name).png"))
        }
    }
}

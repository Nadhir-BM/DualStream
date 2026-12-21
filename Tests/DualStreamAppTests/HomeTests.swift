import XCTest
import SwiftUI
import DualStreamKit
@testable import DualStream

@MainActor
final class HomeTests: XCTestCase {
    private func card(_ id: String, _ name: String, _ state: DSConsolePowerState, mac: UInt8, ps5: Bool = true, game: String? = nil) -> ConsoleCardModel {
        ConsoleCardModel(id: id, hostAddress: "192.0.2.\(mac)", name: name, isPS5: ps5, platform: ps5 ? .ps5 : .ps4Modern, state: state,
                         runningAppTitle: game, macAddress: Data([0, 0, 0, 0, 0, mac]), isAvailableOnLAN: true, isCloudLinked: true)
    }

    func testPlayStartsTheLastConsolePlayedUnlessAnotherIsClicked() {
        let a = card("a", "A", .ready, mac: 1), b = card("b", "B", .standby, mac: 2), last = Data([0, 0, 0, 0, 0, 2])
        XCTAssertEqual(HomeLogic.target(in: [a, b], selectedID: nil, lastMAC: last, canPlay: { _ in true })?.id, "b")
        XCTAssertEqual(HomeLogic.target(in: [a, b], selectedID: "a", lastMAC: last, canPlay: { _ in true })?.id, "a")
        XCTAssertEqual(HomeLogic.target(in: [b, a], selectedID: nil, lastMAC: nil, canPlay: { _ in true })?.id, "a", "never played: one that is ready")
        XCTAssertEqual(HomeLogic.target(in: [a, b], selectedID: "gone", lastMAC: last, canPlay: { _ in true })?.id, "b")
        XCTAssertNil(HomeLogic.target(in: [], selectedID: nil, lastMAC: last, canPlay: { _ in true }))
    }

    func testBottomRowSharesTheWidth() {
        XCTAssertEqual(HomeLogic.consolesWidth(total: 1000, consoles: 550, friends: 424, gap: 24), 550)
        XCTAssertEqual(HomeLogic.consolesWidth(total: 800, consoles: 550, friends: 2000, gap: 24), 400)
        XCTAssertEqual(HomeLogic.consolesWidth(total: 1000, consoles: 1500, friends: 212, gap: 24), 764)
    }

    /// The page to PNG, with invented people (DS_SNAPSHOT_DIR=… to run).
    func testRenderHome() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let names = ["Kaori_77", "MaxLeRenard", "tibo-gg", "Lunaire_x", "Un_pseudo_tres_long", "Zed"]
        let friends = names.enumerated().map { i, n -> DSPSNFriend in
            var f = DSPSNFriend(id: "\(i)", onlineID: n); f.isOnline = true; f.game = i % 2 == 0 ? "Orbite Zéro" : nil; return f
        }
        let chats = (0..<3).map { DSPSNChat(id: "\($0)", threadID: "", name: "x", members: [], lastMessage: nil, modified: Date(), hasUnread: true) }
        func store(_ n: Int) -> SocialStore { SocialStore(previewFriends: Array(friends.prefix(n)), chats: chats, messages: [], openChatID: nil, myID: "9") }
        let idle = [card("a", "PS5 du salon", .ready, mac: 1), card("b", "PS4 chambre", .standby, mac: 2, ps5: false)]
        let playing = [card("a", "PS5 du salon", .ready, mac: 1, game: "Les Chroniques de la Grande Orbite")] + idle.dropFirst()
        let shots: [(String, [ConsoleCardModel], SocialStore, CGSize, String?)] = [
            ("image", idle, store(4), CGSize(width: 1036, height: 758), nil),
            ("petit", playing, store(6), CGSize(width: 920, height: 620), "La console a refusé la connexion."),
            ("sans-compte", [], SocialStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), CGSize(width: 1300, height: 800), nil),
        ]
        for (name, cards, social, size, notice) in shots {
            let view = ZStack {
                HomeBackdrop()
                VStack(spacing: 0) {
                    MainHeader(tab: .constant(.consoles), chatOpen: .constant(false), social: social)
                    HomeView(cards: cards, target: cards.first, specs: "1080p 60 FPS • MetalFX • Écran 120 Hz", playTitle: "Jouer",
                             playDisabled: cards.isEmpty, notice: notice, social: social, addMenu: AnyView(Text(verbatim: "x")))
                }
            }.environment(\.colorScheme, .dark).frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("home-\(name).png"))
        }
    }

    /// The waves move, but stay near their place at any time: text and cards are laid out around them.
    func testWavesMoveSlowlyAndStayInPlace() {
        for step in 0..<400 {
            let t = 800_000_000 + Double(step) * 0.5
            for x in stride(from: 0.0, through: 1, by: 0.1) {
                let y = HomeBackdrop.swell(x: x, y: 0.6, time: t)
                XCTAssertLessThan(abs(y), 0.036)
                XCTAssertLessThan(abs(HomeBackdrop.swell(x: x, y: 0.6, time: t + 1.0 / 30) - y), 0.0004)
            }
        }
        XCTAssertNotEqual(HomeBackdrop.swell(x: 0.5, y: 0.6, time: 0), HomeBackdrop.swell(x: 0.5, y: 0.6, time: 3), accuracy: 0.002)
    }

    /// One picture per app icon colour (DS_SNAPSHOT_DIR=… to run).
    func testRenderBackdropColours() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let view = VStack(spacing: 6) {
            ForEach(AppIconStyle.allCases) { style in
                HStack(spacing: 6) {
                    ForEach([1.0, 0.35], id: \.self) { strength in
                        ZStack(alignment: .leading) {
                            HomeBackdrop(style: style, strength: strength)
                            Text(verbatim: "DualStream").font(.system(size: 36, weight: .bold)).padding(30)
                        }.frame(width: 540, height: 300).clipped()
                    }
                }
            }
        }.foregroundStyle(.white)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1086, height: 1524)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("home-couleurs.png"))
    }
}

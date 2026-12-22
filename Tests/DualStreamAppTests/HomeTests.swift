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

    func testAccountGameGoesToTheOnlyConsoleItCanBe() {
        let ps5 = card("a", "A", .ready, mac: 1), ps4 = card("b", "B", .ready, mac: 2, ps5: false)
        let game = DSPSNCurrentGame(name: "Jeu", titleID: "PPSA01234_00", isPS5: true)
        func shown(_ cards: [ConsoleCardModel], _ game: DSPSNCurrentGame?) -> [String?] {
            HomeLogic.cards(cards, playing: game).map { HomeLogic.runningGame(on: $0)?.name }
        }
        XCTAssertEqual(shown([ps5, ps4], game), ["Jeu", nil])
        XCTAssertEqual(shown([ps5, ps4], DSPSNCurrentGame(name: "Jeu", titleID: "", isPS5: false)), [nil, "Jeu"])
        XCTAssertEqual(shown([ps5, card("c", "C", .ready, mac: 3)], game), [nil, nil], "two PS5 on: no guess")
        XCTAssertEqual(shown([ps5, card("c", "C", .standby, mac: 3)], game), ["Jeu", nil])
        XCTAssertEqual(shown([card("a", "A", .standby, mac: 1)], game), [nil], "a console asleep plays nothing")
        XCTAssertEqual(shown([card("b", "B", .ready, mac: 2, ps5: false, game: "Vu en LAN")], DSPSNCurrentGame(name: "Jeu", titleID: "", isPS5: false)), ["Vu en LAN"])
        XCTAssertEqual(shown([ps5], nil), [nil])
        // Away from this network: the state is unknown, or an old one from the account.
        let onPS4 = DSPSNCurrentGame(name: "Jeu", titleID: "", isPS5: false)
        func away(_ id: String, _ state: DSConsolePowerState, _ mac: UInt8) -> ConsoleCardModel {
            var c = card(id, id, state, mac: mac, ps5: false); c.isAvailableOnLAN = false; return c
        }
        XCTAssertEqual(shown([ps5, away("b", .unknown, 2)], onPS4), [nil, "Jeu"])
        XCTAssertEqual(shown([ps5, away("b", .standby, 2)], onPS4), [nil, "Jeu"])
        XCTAssertEqual(shown([ps5, away("b", .unknown, 2)], game), ["Jeu", nil])
        XCTAssertEqual(shown([away("b", .unknown, 2), away("d", .unknown, 4)], onPS4), [nil, nil], "two PS4 away: no guess")
    }

    func testOnlyAPairedPS4AwayIsCheckedAtItsPublicAddress() {
        let mac = Data([0, 0, 0, 0, 0, 2])
        func ps4(lan: Bool = false, paired: Bool = true, ps5: Bool = false) -> ConsoleCardModel {
            var c = card("b", "B", .unknown, mac: 2, ps5: ps5); c.isAvailableOnLAN = lan
            if paired { c.pairedConsole = DSPairedConsole(platform: ps5 ? .ps5 : .ps4Modern, serverMAC: mac, serverNickname: "B", registKey: Data(), morningKey: Data()) }
            return c
        }
        func hosts(_ c: ConsoleCardModel, _ address: String = "203.0.113.7") -> [String] {
            AppState.remoteChecks(cards: [c], entries: [ManualConsoleEntry(hostAddress: address, registeredMAC: mac)]).map(\.host)
        }
        XCTAssertEqual(hosts(ps4()), ["203.0.113.7"])
        XCTAssertEqual(hosts(ps4(lan: true)), [])
        XCTAssertEqual(hosts(ps4(paired: false)), [])
        XCTAssertEqual(hosts(ps4(ps5: true)), [])
        XCTAssertEqual(hosts(ps4(), "192.168.1.9"), [])
        var on = ps4()
        XCTAssertNotEqual(HomeLogic.status(of: on), L("Allumée • À distance"))
        on.isOnRemotely = true
        XCTAssertEqual(HomeLogic.status(of: on), L("Allumée • À distance"))
        XCTAssertNil(HomeLogic.runningGame(on: on), "on, but the game is not known")
    }

    func testConsolesInAGameComeFirst() {
        let a = card("a", "A", .unknown, mac: 1), b = card("b", "B", .ready, mac: 2, game: "Jeu"), c = card("c", "C", .ready, mac: 3)
        XCTAssertEqual(HomeLogic.gamesFirst([a, b, c]).map(\.id), ["b", "a", "c"])
        XCTAssertEqual(HomeLogic.gamesFirst([c, a]).map(\.id), ["c", "a"])
    }

    /// Going to Réglages and back: the pictures are there from the first frame, not loaded again.
    @MainActor func testPicturesStayWhenThePageComesBack() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("avatar-\(UUID().uuidString).png")
        let red = NSImage(size: NSSize(width: 40, height: 40), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(red.tiffRepresentation))?.representation(using: .png, properties: [:])).write(to: file)
        func firstFrame() throws -> NSColor {
            let host = NSHostingView(rootView: SocialAvatar(name: "Kaori_77", url: file, size: 40, fadesIn: true))
            host.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 6)?.usingColorSpace(.deviceRGB))
        }
        XCTAssertLessThan(try firstFrame().redComponent, 0.7, "not loaded yet: the initials")
        let loaded = await RemoteImageMemory.load(file)
        XCTAssertNotNil(loaded)
        // The file is gone: only the memory can give the picture.
        try FileManager.default.removeItem(at: file)
        let color = try firstFrame()
        XCTAssertGreaterThan(color.redComponent, 0.85)
        XCTAssertLessThan(color.greenComponent, 0.3)
        let missing = await RemoteImageMemory.load(file.appendingPathExtension("none"))
        XCTAssertNil(missing)
    }

    func testFriendsArriveOnceFromTheLeft() {
        XCTAssertEqual(["a", "b", "c"].map { HomeLogic.arrivalRank(of: $0, in: ["a", "b", "c"], greeted: []) }, [0, 1, 2])
        XCTAssertNil(HomeLogic.arrivalRank(of: "a", in: ["a", "b", "c"], greeted: ["a", "b"]), "already shown: no second arrival")
        XCTAssertEqual(HomeLogic.arrivalRank(of: "c", in: ["a", "b", "c"], greeted: ["a", "b"]), 0, "a friend who comes online later does not wait")
    }

    func testGameCardShrinksWithoutItsFiguresInTheWay() {
        XCTAssertEqual(GameConsoleCard.size(expanded: true), GameConsoleCard.size)
        XCTAssertEqual(GameConsoleCard.size(expanded: false), CGSize(width: HomeView.cardWidth, height: 80), "as small as the other consoles")
        XCTAssertEqual(GameCardFace.figuresOpacity(1), 1)
        XCTAssertEqual(GameCardFace.smallOpacity(0), 1)
        for rank in 0...GameCardFace.lastRank {
            XCTAssertEqual(GameCardFace.figuresOpacity(1, rank: rank), 1, "every part is fully there on the full card")
            XCTAssertEqual(GameCardFace.figuresOpacity(0.5, rank: rank), 0)
        }
        XCTAssertEqual(GameCardFace.veil(1), 0.58, accuracy: 0.001, "texts stay readable once the card is open")
        for e in stride(from: 0.0, through: 1, by: 0.05) {
            XCTAssertTrue(GameCardFace.figuresOpacity(e) == 0 || GameCardFace.smallOpacity(e) == 0, "never seen through each other, at \(e)")
        }
        let steps = stride(from: 0.0, through: 1, by: 0.05).map { GameCardFace.figuresOpacity($0) }
        XCTAssertEqual(steps, steps.sorted())
    }

    func testGameCardTexts() {
        XCTAssertEqual(GameConsoleCard.duration(128 * 3600 + 40 * 60 + 5), "128 h 40 min")
        XCTAssertEqual(GameConsoleCard.duration(125), "2 min")
        let now = Date()
        XCTAssertFalse(GameConsoleCard.ago(now.addingTimeInterval(60), now: now).hasPrefix("dans"), "never in the future")
        XCTAssertEqual(GameConsoleCard.sized(URL(string: "https://image.api.playstation.com/a.png")!).query, "w=880")
        XCTAssertNil(GameConsoleCard.sized(URL(string: "https://example.com/a.png")!).query)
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
        // A drawn picture stands for the cover.
        let art = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: art) }
        let drawn = NSImage(size: NSSize(width: 440, height: 440), flipped: false) { rect in
            NSGradient(colors: [.systemPink, .systemOrange, .systemTeal])?.draw(in: rect, angle: 60); return true
        }
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(drawn.tiffRepresentation))?.representation(using: .png, properties: [:])).write(to: art)
        var stats = DSPSNGameStats()
        stats.imageURL = art; stats.lastPlayed = Date(timeIntervalSinceNow: -72_000); stats.playTime = 463_200; stats.progress = 33
        stats.earned = [.bronze: 17, .silver: 0, .gold: 1, .platinum: 0]
        stats.lastTrophyName = "Il faut savoir quand descendre du train"; stats.lastTrophyGrade = .gold
        let current = DSPSNCurrentGame(name: "Orbite Zéro VI", titleID: "", isPS5: true)
        let account = SocialStore(previewFriends: Array(friends.prefix(4)), chats: chats, messages: [], openChatID: nil, myID: "9", myGame: current,
                                  gameStats: [RunningGame(name: current.name).key: stats])
        let shots: [(String, [ConsoleCardModel], SocialStore, CGSize, String?)] = [
            ("image", idle, store(4), CGSize(width: 1036, height: 758), nil),
            ("petit", playing, store(6), CGSize(width: 920, height: 620), "La console a refusé la connexion."),
            ("jeu", idle, account, CGSize(width: 1036, height: 758), nil),
            ("jeu-reduit", idle, account, CGSize(width: 1036, height: 758), nil),
            ("jeu-petit", idle, account, CGSize(width: 920, height: 620), nil),
            ("sans-compte", [], SocialStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), CGSize(width: 1300, height: 800), nil),
        ]
        for (name, cards, social, size, notice) in shots {
            let view = ZStack {
                HomeBackdrop()
                VStack(spacing: 0) {
                    MainHeader(tab: .constant(.consoles), chatOpen: .constant(false), social: social)
                    HomeView(consoles: cards, targetID: name == "jeu-reduit" ? cards.last?.id : cards.first?.id, specs: "1080p 60 FPS • MetalFX • Écran 120 Hz", playTitle: "Jouer",
                             playDisabled: cards.isEmpty, notice: notice, social: social, addMenu: AnyView(Text(verbatim: "x")))
                }
            }.environment(\.colorScheme, .dark).frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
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

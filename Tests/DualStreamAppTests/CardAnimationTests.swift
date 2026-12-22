import XCTest
import SwiftUI
import DualStreamKit
@testable import DualStream

/// The game's card shrinking when another console is chosen, on the real home page (DS_SNAPSHOT_DIR=… to run):
/// pictures taken on the way, and the time between two screen refreshes on the main thread.
@MainActor
final class CardAnimationTests: XCTestCase {
    private final class Choice: ObservableObject { @Published var id = "a"; @Published var hidesGame = false }
    private struct Page: View {
        @ObservedObject var choice: Choice
        let cards: [ConsoleCardModel], social: SocialStore
        var body: some View {
            ZStack {
                HomeBackdrop()
                HomeView(consoles: cards.map { var c = $0; if choice.hidesGame { c.runningAppTitle = nil }; return c }, targetID: choice.id, specs: "1080p 60 FPS", playTitle: "Jouer", playDisabled: false, social: social, onSelect: { choice.id = $0.id })
                    .padding(.top, 66)
            }.environment(\.colorScheme, .dark).frame(width: 1036, height: 700)
        }
    }
    private final class Ticker: NSObject {
        var times: [CFTimeInterval] = []
        @objc func tick(_ link: CADisplayLink) { times.append(CACurrentMediaTime()) }
    }

    /// Friends arriving when the app opens, then the page shown again: they must be there at once.
    func testFriendsArrive() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let friends = ["Kaori_77", "MaxLeRenard", "Lune_Bleue", "Otto-K"].enumerated().map { i, n -> DSPSNFriend in var f = DSPSNFriend(id: "\(i)", onlineID: n); f.isOnline = true; return f }
        let social = SocialStore(previewFriends: friends, chats: [], messages: [], openChatID: nil, myID: "9")
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1036, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var frames: [NSBitmapImageRep] = []
        for times in [[0.05, 0.2, 0.3, 0.4, 0.55, 1.2], [0.05]] {
            let host = NSHostingView(rootView: Page(choice: Choice(), cards: [], social: social))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: 1036, height: 700)
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            let start = CACurrentMediaTime()
            for t in times {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: max(0, start + t - CACurrentMediaTime())))
                let area = NSRect(x: 560, y: host.isFlipped ? 560 : 0, width: 476, height: 140)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
                host.cacheDisplay(in: area, to: rep)
                frames.append(rep)
            }
        }
        XCTAssertEqual(social.greetedFriends, ["0", "1", "2", "3"])
        let sheet = NSImage(size: NSSize(width: 480, height: 144 * frames.count), flipped: false) { _ in
            for (i, f) in frames.enumerated() { f.draw(in: NSRect(x: 0, y: CGFloat(frames.count - 1 - i) * 144, width: 476, height: 140)) }
            return true
        }
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("amis.jpg"))
    }

    /// A game found after the app opened: its card opens from the size of the console it replaces.
    func testGameArrives() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        var stats = DSPSNGameStats()
        stats.lastPlayed = Date(timeIntervalSinceNow: -480); stats.playTime = 463_200; stats.progress = 33
        stats.earned = [.bronze: 17, .gold: 1]; stats.lastTrophyName = "Il faut savoir quand descendre"; stats.lastTrophyGrade = .gold
        let game = "Les Chroniques de la Grande Orbite"
        let social = SocialStore(previewFriends: [], chats: [], messages: [], openChatID: nil, myID: "9", gameStats: [RunningGame(name: game).key: stats])
        var ps5 = ConsoleCardModel(id: "a", hostAddress: "192.0.2.1", name: "PS5 du salon", isPS5: true, platform: .ps5, state: .ready, isAvailableOnLAN: true)
        ps5.runningAppTitle = game
        let ps4 = ConsoleCardModel(id: "b", hostAddress: "192.0.2.2", name: "PS4 chambre", isPS5: false, platform: .ps4Modern, state: .ready, isAvailableOnLAN: true)
        let choice = Choice()
        choice.hidesGame = true
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1036, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var frames: [NSBitmapImageRep] = []
        for times in [[0.02, 0.12, 0.22, 0.32, 0.4, 0.46, 0.52, 0.6, 0.9], [0.05]] {
            let host = NSHostingView(rootView: Page(choice: choice, cards: [ps5, ps4], social: social))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: 1036, height: 700)
            window.contentView = host
            window.orderFrontRegardless()
            if choice.hidesGame { RunLoop.current.run(until: Date(timeIntervalSinceNow: 1)) }
            choice.hidesGame = false
            let start = CACurrentMediaTime()
            for t in times {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: max(0, start + t - CACurrentMediaTime())))
                let area = NSRect(x: 40, y: host.isFlipped ? 490 : 0, width: 760, height: 210)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
                host.cacheDisplay(in: area, to: rep)
                frames.append(rep)
            }
        }
        let sheet = NSImage(size: NSSize(width: 1528, height: 214 * 5), flipped: false) { _ in
            for (i, f) in frames.enumerated() { f.draw(in: NSRect(x: CGFloat(i % 2) * 764, y: CGFloat(4 - i / 2) * 214, width: 760, height: 210)) }
            return true
        }
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("arrivee.jpg"))
    }

    /// The app opens with the PS4 first, then the PS5's game is found and its card goes first: never one over the other.
    func testRowChangesOrderWithoutOverlap() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        var ps5 = ConsoleCardModel(id: "a", hostAddress: "192.0.2.1", name: "PS5 du salon", isPS5: true, platform: .ps5, state: .ready, isAvailableOnLAN: true)
        ps5.runningAppTitle = "Orbite"
        let ps4 = ConsoleCardModel(id: "b", hostAddress: "192.0.2.2", name: "PS4 chambre", isPS5: false, platform: .ps4Modern, state: .ready, isAvailableOnLAN: true)
        var frames: [NSBitmapImageRep] = []
        for (selected, launches) in [("b", false), ("a", false), ("a", true)] {
            // Third time: the app opens and the answer about the game has not come yet.
            let social = SocialStore(previewFriends: [], chats: [], messages: [], openChatID: nil, myID: "9", knowsMyGame: !launches)
            let choice = Choice()
            choice.id = selected
            choice.hidesGame = true
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1036, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: Page(choice: choice, cards: [ps4, ps5], social: social))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: 1036, height: 700)
            window.contentView = host
            window.orderFrontRegardless()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
            XCTAssertEqual(social.knowsMyGame, !launches)
            choice.hidesGame = false
            social.stopWaitingForMyGame()
            let start = CACurrentMediaTime()
            for t in [0.02, 0.1, 0.18, 0.26, 0.36, 0.48, 0.62, 1.1] {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: max(0, start + t - CACurrentMediaTime())))
                let area = NSRect(x: 40, y: host.isFlipped ? 490 : 0, width: 760, height: 210)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
                host.cacheDisplay(in: area, to: rep)
                frames.append(rep)
            }
        }
        let sheet = NSImage(size: NSSize(width: 2292, height: 214 * 8), flipped: false) { _ in
            for (i, f) in frames.enumerated() { f.draw(in: NSRect(x: CGFloat(i / 8) * 764, y: CGFloat(7 - i % 8) * 214, width: 760, height: 210)) }
            return true
        }
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("ordre.jpg"))
    }

    func testRenderAndMeasure() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let art = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: art) }
        let drawn = NSImage(size: NSSize(width: 440, height: 440), flipped: false) { rect in
            NSGradient(colors: [.systemPink, .systemOrange, .systemTeal])?.draw(in: rect, angle: 60)
            NSColor.white.setStroke(); NSBezierPath(ovalIn: rect.insetBy(dx: 120, dy: 120)).stroke(); return true
        }
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(drawn.tiffRepresentation))?.representation(using: .png, properties: [:])).write(to: art)
        var stats = DSPSNGameStats()
        stats.imageURL = art; stats.lastPlayed = Date(timeIntervalSinceNow: -72_000); stats.playTime = 463_200; stats.progress = 33
        stats.earned = [.bronze: 17, .gold: 1]; stats.lastTrophyName = "Il faut savoir quand descendre"; stats.lastTrophyGrade = .gold
        let game = DSPSNCurrentGame(name: "Les Chroniques de la Grande Orbite", titleID: "", isPS5: true)
        let friends = ["Kaori_77", "MaxLeRenard"].enumerated().map { i, n -> DSPSNFriend in var f = DSPSNFriend(id: "\(i)", onlineID: n); f.isOnline = true; return f }
        let social = SocialStore(previewFriends: friends, chats: [], messages: [], openChatID: nil, myID: "9", myGame: game, gameStats: [RunningGame(name: game.name).key: stats])
        func card(_ id: String, _ name: String, ps5: Bool) -> ConsoleCardModel {
            ConsoleCardModel(id: id, hostAddress: "192.0.2.1", name: name, isPS5: ps5, platform: ps5 ? .ps5 : .ps4Modern, state: .ready, isAvailableOnLAN: true)
        }
        let choice = Choice()
        let host = NSHostingView(rootView: Page(choice: choice, cards: [card("a", "PS5 du salon", ps5: true), card("b", "PS4 chambre", ps5: false)], social: social))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 1036, height: 700)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1036, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.2))

        // A real mouse click on the small card: it grows with the rest of the page instead of jumping to its size
        // (a click sent by accessibility never showed that).
        choice.id = "b"
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.2))
        func cornerColor() throws -> NSColor {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            // Inside the full card, above the small one.
            return try XCTUnwrap(rep.colorAt(x: Int(100 * scale), y: Int(518 * scale))?.usingColorSpace(.deviceRGB))
        }
        let small = try cornerColor()
        for (type, wait) in [(NSEvent.EventType.leftMouseDown, 0.08), (.leftMouseUp, 0.15)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 120, y: 105), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
            let end = Date(timeIntervalSinceNow: wait)
            while Date() < end { if let next = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(next) } }
        }
        let onTheWay = try cornerColor()
        XCTAssertEqual(choice.id, "a", "the click chose the card")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.2))
        let full = try cornerColor()
        XCTAssertGreaterThan(abs(full.redComponent - small.redComponent), 0.1, "the point checked is inside the full card only")
        XCTAssertEqual(onTheWay.redComponent, small.redComponent, accuracy: 0.03, "the card jumped to its full size")

        // Smoothness: both ways, three times, nothing else running.
        let ticker = Ticker(), link = host.displayLink(target: ticker, selector: #selector(Ticker.tick))
        link.add(to: .main, forMode: .common)
        var gaps: [Double] = []
        for i in 0..<6 {
            ticker.times = []
            choice.id = i % 2 == 0 ? "b" : "a"
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.1))
            gaps += zip(ticker.times.dropFirst(), ticker.times).map { ($0 - $1) * 1000 }
        }
        link.invalidate()
        gaps.sort()
        if !gaps.isEmpty {
            print(String(format: "ANIMATION refreshes %d, gap ms: median %.1f, p95 %.1f, p99 %.1f, max %.1f", gaps.count, gaps[gaps.count / 2], gaps[gaps.count * 95 / 100], gaps[gaps.count * 99 / 100], gaps[gaps.count - 1]))
        }
        // The card alone at exact steps.
        let steps = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
            ForEach([0, 0.2, 0.4, 0.55, 0.7, 0.85, 1], id: \.self) { step in
                GameCardFace(console: "PS5 du salon", name: game.name, stats: stats, cover: art, expansion: step)
            }
        }.foregroundStyle(.white).padding(10).background(Color.black))
        steps.frame = NSRect(origin: .zero, size: steps.fittingSize)
        let stepsWindow = NSWindow(contentRect: steps.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        stepsWindow.isReleasedWhenClosed = false
        stepsWindow.contentView = steps
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
        let stepsRep = try XCTUnwrap(steps.bitmapImageRepForCachingDisplay(in: steps.bounds))
        steps.cacheDisplay(in: steps.bounds, to: stepsRep)
        try XCTUnwrap(stepsRep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("anim-etapes.png"))
        // Pictures on the way.
        for (way, id) in [("retrecit", "b"), ("grandit", "a")] {
            let start = CACurrentMediaTime()
            choice.id = id
            var frames: [NSBitmapImageRep] = []
            for t in [0.06, 0.14, 0.24, 0.36, 0.52, 0.9] {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: max(0, start + t - CACurrentMediaTime())))
                let area = NSRect(x: 0, y: host.isFlipped ? 160 : 0, width: 1036, height: 540)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
                host.cacheDisplay(in: area, to: rep)
                frames.append(rep)
            }
            let sheet = NSImage(size: NSSize(width: 1036 * 2, height: 540 * 3), flipped: false) { _ in
                for (i, f) in frames.enumerated() { f.draw(in: NSRect(x: CGFloat(i % 2) * 1036, y: CGFloat(2 - i / 2) * 540, width: 1032, height: 536)) }
                return true
            }
            let tiff = try XCTUnwrap(sheet.tiffRepresentation)
            try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: 0.8])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("anim-\(way).jpg"))
        }
    }
}

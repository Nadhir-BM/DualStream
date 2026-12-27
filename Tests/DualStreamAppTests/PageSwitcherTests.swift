import XCTest
import SwiftUI
import DualStreamKit
@testable import DualStream

@MainActor
final class PageSwitcherTests: XCTestCase {
    func testSidesFollowTheMenuAndTurnBackWithoutAJump() {
        let travel = PageTravel()
        travel.go(to: .consoles)
        XCTAssertEqual(travel.side(of: .consoles), 0, "nothing moves when the app opens")
        travel.go(to: .settings)
        XCTAssertEqual(travel.side(of: .settings), 1)
        XCTAssertEqual(travel.side(of: .consoles), -1)
        travel.go(to: .settings)
        travel.go(to: .consoles)
        XCTAssertEqual(travel.side(of: .settings), 1, "same side as on the way in")
        XCTAssertEqual(travel.side(of: .consoles), -1)
        travel.go(to: .controller)
        XCTAssertEqual(travel.side(of: .controller), 1)
        travel.go(to: .settings)
        XCTAssertEqual(travel.side(of: .controller), -1)
    }

    func testPagesNeverMix() {
        for step in 0...100 {
            let progress = CGFloat(step) / 100
            let old = PageSlide.opacity(away: progress, isLeaving: true), new = PageSlide.opacity(away: 1 - progress, isLeaving: false)
            XCTAssertLessThan(min(old, new), 0.25, "both readable at \(progress)")
        }
        XCTAssertEqual(PageSlide.opacity(away: 0, isLeaving: false), 1)
        XCTAssertEqual(PageSlide.opacity(away: 1, isLeaving: false), 0)
        XCTAssertEqual(PageSlide.opacity(away: 1, isLeaving: true), 0)
    }

    private struct Shell: View {
        @State var tab = MainTab.consoles
        @State var chat = false
        let social: SocialStore
        var body: some View {
            ZStack {
                HomeBackdrop(strength: tab == .consoles ? 1 : 0.35)
                VStack(spacing: 0) {
                    MainHeader(tab: $tab, chatOpen: $chat, social: social)
                    PageSwitcher(tab: tab) { page in
                        switch page {
                        case .consoles, .chat:
                            HomeView(consoles: [ConsoleCardModel(id: "b", hostAddress: "192.0.2.2", name: "PS4 chambre", isPS5: false, platform: .ps4Modern, state: .ready, isAvailableOnLAN: true)],
                                     targetID: "b", specs: "1080p 60 FPS", playTitle: "Jouer", playDisabled: false, social: social)
                        case .gallery: Color.gray
                case .controller: Text("Manette").font(.largeTitle)
                        case .settings:
                            HStack(spacing: 0) {
                                List(0..<12) { Text("Réglage \($0)") }.listStyle(.sidebar).scrollContentBackground(.hidden).frame(width: 215)
                                Divider()
                                Form { ForEach(0..<8) { Toggle("Option \($0)", isOn: .constant(true)) } }.formStyle(.grouped).scrollContentBackground(.hidden)
                            }
                        }
                    }
                }
            }.environment(\.colorScheme, .dark).frame(width: 1036, height: 700)
        }
    }
    private final class Ticker: NSObject {
        var times: [CFTimeInterval] = []
        @objc func tick(_ link: CADisplayLink) { times.append(CACurrentMediaTime()) }
    }

    /// Real mouse clicks on the menu, there and back: pictures along the way, and the refreshes the screen got.
    func testRealClicksAnimateThePages() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let social = SocialStore(previewFriends: [], chats: [], messages: [], openChatID: nil, myID: "9")
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1036, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Shell(social: social))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 1036, height: 700)
        window.contentView = host
        window.orderFrontRegardless()
        func run(_ seconds: Double) {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end { if let next = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(next) } }
        }
        func click(x: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 700 - 38), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)), atStart: false)
                if type == .leftMouseDown { run(0.06) }
            }
        }
        func picture() throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        /// Left edge of the white capsule of the menu, in points.
        func capsule(_ rep: NSBitmapImageRep) -> Int? {
            let scale = CGFloat(rep.pixelsWide) / 1036
            return (560..<1030).first { x in
                guard let c = rep.colorAt(x: Int(CGFloat(x) * scale), y: Int(23 * scale))?.usingColorSpace(.deviceRGB) else { return false }
                return c.redComponent > 0.9 && c.greenComponent > 0.9
            }
        }
        run(1)
        var frames: [NSBitmapImageRep] = [], places: [[Int?]] = []
        for x in [CGFloat(965), 640] {
            try click(x: x)
            let start = CACurrentMediaTime()
            var row: [Int?] = []
            for t in [0.03, 0.09, 0.15, 0.22, 0.32, 0.9] {
                run(max(0.001, start + t - CACurrentMediaTime()))
                let rep = try picture()
                frames.append(rep); row.append(capsule(rep))
            }
            places.append(row)
        }
        let ticker = Ticker()
        let link = host.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        for x in [CGFloat(965), 640, 965, 640] { try click(x: x); run(0.8) }
        link.invalidate()
        let gaps = zip(ticker.times.dropFirst(), ticker.times).map { ($0 - $1) * 1000 }.sorted()
        print("PAGES capsule \(places) gaps ms: median \(gaps[gaps.count / 2]) p99 \(gaps[gaps.count * 99 / 100]) max \(gaps.last!)")
        let sheet = NSImage(size: NSSize(width: 1048, height: 354 * 6), flipped: false) { _ in
            for (i, f) in frames.enumerated() { f.draw(in: NSRect(x: CGFloat(i / 6) * 524, y: CGFloat(5 - i % 6) * 354, width: 520, height: 350)) }
            return true
        }
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("pages.jpg"))
        for row in places {
            let ends = [row.first!, row.last!].compactMap { $0 }
            XCTAssertEqual(ends.count, 2)
            XCTAssertGreaterThanOrEqual(Set(row.compactMap { $0 }).count, 3, "the capsule jumped \(row)")
        }
    }

    /// The real pages with real clicks: how long the window stays without a refresh, and when during the movement.
    /// DS_SETTINGS_DIR (an empty folder) keeps the user's own settings out of it.
    func testRealPagesStaySmooth() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["DS_BENCH"] != nil, let folder = environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_BENCH and DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false]) // no update check
        let state = AppState()
        XCTAssertTrue(state.settings.directory.path.hasPrefix(folder))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1080, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: StudioWorkspaceView().environmentObject(state))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 1080, height: 760)
        window.contentView = host
        window.orderFrontRegardless()
        func run(_ seconds: Double) {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end { if let next = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(next) } }
        }
        run(2)
        let ticker = Ticker()
        let link = host.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        for round in 1...4 {
            for (name, x) in [("Réglages", CGFloat(1009)), ("Manette", 921), ("Réglages", 1009), ("Consoles", 684)] {
                var start = 0.0
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 760 - 38), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)), atStart: false)
                    if type == .leftMouseDown { run(0.06) } else { start = CACurrentMediaTime() }
                }
                run(0.9)
                let ticks = [start] + ticker.times.filter { $0 > start && $0 < start + 0.7 }
                let late = zip(ticks.dropFirst(), ticks).filter { $0 - $1 > 0.025 }.map { "\(Int(($0 - $1) * 1000)) ms at \(Int(($1 - start) * 1000))" }
                if round == 4, let dir = environment["DS_SNAPSHOT_DIR"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("vraie-\(name).png"))
                }
                print("REAL \(round) \(name): \(late.isEmpty ? "smooth" : late.joined(separator: ", "))")
            }
        }
        // The pages still take clicks: Réglages, then "Audio" in its list.
        for (x, y) in [(CGFloat(1009), CGFloat(38)), (60, 256)] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 760 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)), atStart: false)
            }
            run(1)
        }
        if let dir = environment["DS_SNAPSHOT_DIR"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("vraie-clic.png"))
        }
    }
}

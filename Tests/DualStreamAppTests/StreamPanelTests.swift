import XCTest
import SwiftUI
@testable import DualStream

@MainActor
final class StreamPanelTests: XCTestCase {
    func testOnlyARealLossGetsAWarning() {
        XCTAssertFalse(StreamPanel.warns(loss: 0))
        XCTAssertFalse(StreamPanel.warns(loss: 0.9))
        XCTAssertTrue(StreamPanel.warns(loss: 1))
    }

    func testOpensOnlyAtTheBottom() {
        XCTAssertFalse(StreamPanel.isReached(y: 0, height: 900, isOpen: false), "the top of the picture no longer shows anything")
        XCTAssertFalse(StreamPanel.isReached(y: 780, height: 900, isOpen: false))
        XCTAssertTrue(StreamPanel.isReached(y: 820, height: 900, isOpen: false))
        XCTAssertTrue(StreamPanel.isReached(y: 780, height: 900, isOpen: true), "still over the panel")
        XCTAssertFalse(StreamPanel.isReached(y: 700, height: 900, isOpen: true))
        XCTAssertFalse(StreamPanel.isReached(y: 0, height: 0, isOpen: false), "size not known yet")
    }

    func testPictureButtonGoesThroughEveryMode() {
        XCTAssertEqual(VideoDisplayMode.fit.next, .fill)
        XCTAssertEqual(VideoDisplayMode.fill.next, .stretch)
        XCTAssertEqual(VideoDisplayMode.stretch.next, .fit)
        for mode in VideoDisplayMode.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: mode.systemImage, accessibilityDescription: nil), mode.systemImage)
        }
        // Stretched: exactly the screen, nothing cut.
        let all = MetalVideoPresenter.viewport(source: (1920, 1080), target: (2560, 1600), mode: .stretch)
        XCTAssertEqual([all.originX, all.originY, all.width, all.height], [0, 0, 2560, 1600])
    }

    func testFillDoesNotDistort() {
        // 1080p on a 2560×1600 full-screen area: no bar left, same scale both ways, picture centred.
        let vp = MetalVideoPresenter.viewport(source: (1920, 1080), target: (2560, 1600), mode: .fill)
        XCTAssertEqual(vp.height, 1600, accuracy: 0.01)
        XCTAssertEqual(vp.width / 1920, vp.height / 1080, accuracy: 0.0001)
        XCTAssertEqual(vp.originX, -(vp.width - 2560) / 2, accuracy: 0.01)
        XCTAssertGreaterThan(vp.width, 2560)
    }

    /// DS_SNAPSHOT_DIR=… to run: the panel over a dark then a bright picture, and in the smallest window.
    func testRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let icons = [("speaker.wave.2.fill", "Son"), ("mic.fill", "Micro"), ("arrow.clockwise", "Rafraîchir"), ("camera.fill", "Capture"), ("record.circle", "Filmer"), ("gobackward.30", "30 s"), ("playstation.logo", "PS"),
                     ("arrow.up.left.and.arrow.down.right", "Plein écran"), ("arrow.up.and.down", "Étirer"), ("pip.enter", "Mini"), ("moon.zzz.fill", "Repos")]
        let details = ["FSR", "1920×1080", "HEVC HW", "3.0 ms", "15.7 Mbps", "Perte 0,0%", "Réparées 1", "Images perdues 2"]
        func panel(_ loss: Double, _ rate: String? = "30 → 60 FPS") -> StreamPanel {
            StreamPanel(console: "PS5 du salon", isStreaming: true, rate: rate, loss: loss, details: details,
                        buttons: icons.map { .init(icon: $0.0, label: $0.1, name: $0.1) {} } + [.init(icon: "xmark", label: "Quitter", name: "Quitter", isQuit: true) {}])
        }
        let dark = Color(red: 0.5, green: 0.2, blue: 0.4), bright = Color(red: 0.85, green: 0.88, blue: 0.95)
        let view = VStack(spacing: 6) {
            panel(0).background(dark)
            panel(2.4).background(bright)
            panel(4, nil).background(dark)
            panel(0).background(dark).frame(width: 920)
            panel(0).measurementsOnly.padding(12).frame(maxWidth: .infinity).background(bright)
        }.frame(width: 1200)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("panneau.png"))
    }

    private final class Stage: ObservableObject { @Published var open = false; @Published var notice: StreamNotice?; @Published var tick = 0 }
    private struct StageView: View {
        @ObservedObject var stage: Stage
        var body: some View {
            ZStack {
                Color(red: 0.1, green: 0.3, blue: 0.7)
                Text("\(stage.tick)").opacity(0)
                VStack { StreamNoticeView(notice: stage.notice).padding(.top, 24); Spacer() }
                VStack {
                    Spacer()
                    SmoothPresence(isShown: stage.open, from: 40) {
                        StreamPanel(console: "PS5 du salon", isStreaming: true, rate: "60 FPS", loss: 0, details: ["\(stage.tick)"],
                                    buttons: [.init(icon: "mic.fill", label: "Micro", name: "Micro") {}, .init(icon: "xmark", label: "Quitter", name: "Quitter", isQuit: true) {}])
                    }
                }
            }.frame(width: 420, height: 300)
        }
    }

    /// The panel and a message come, then leave, while the page redraws itself: both ways must take several steps.
    func testPanelAndNoticeMoveBothWays() throws {
        // Reads the screen at set times: not reliable on a busy Mac, so only on request.
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let stage = Stage(), host = NSHostingView(rootView: StageView(stage: stage))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 420, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        var pictures: [NSBitmapImageRep] = []
        /// Brightness of the picture's bottom (panel) and of the top centre (message) along the way.
        func follow(_ times: [Double]) throws -> [(panel: Double, notice: Double)] {
            let start = CACurrentMediaTime()
            return try times.map { t in
                while CACurrentMediaTime() < start + t { stage.tick += 1; RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                pictures.append(rep)
                let scale = CGFloat(rep.pixelsWide) / 420
                func blue(_ x: CGFloat, _ y: CGFloat) throws -> Double { Double(try XCTUnwrap(rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB)).blueComponent) }
                return (try blue(20, 296), try blue(210, 27))
            }
        }
        let times = [0.03, 0.12, 0.2, 0.3, 0.9]
        let empty = try follow([0.1])[0]
        stage.open = true; stage.notice = StreamNotice(text: "Micro coupé", systemImage: "mic.slash.fill")
        let coming = try follow(times)
        stage.notice = StreamNotice(text: "Micro activé", systemImage: "mic.fill")
        _ = try follow([0.12, 0.5])
        stage.open = false; stage.notice = nil
        let leaving = try follow(times)
        for (name, way) in [("arrival", coming), ("departure", leaving)] {
            let full = coming.last!
            let panelSteps = way.filter { $0.panel < empty.panel - 0.03 && $0.panel > full.panel + 0.03 }.count
            let noticeSteps = way.filter { $0.notice < empty.notice - 0.03 && $0.notice > full.notice + 0.03 }.count
            XCTAssertGreaterThanOrEqual(panelSteps, 1, "\(name): the panel jumped \(way)")
            XCTAssertGreaterThanOrEqual(noticeSteps, 1, "\(name): the message jumped \(way)")
        }
        XCTAssertEqual(leaving.last!.panel, empty.panel, accuracy: 0.02, "nothing left over the game")
        XCTAssertEqual(leaving.last!.notice, empty.notice, accuracy: 0.02)
        let sheet = NSImage(size: NSSize(width: 424 * 5, height: 304 * 3), flipped: false) { _ in
            for (i, f) in pictures.enumerated() { f.draw(in: NSRect(x: CGFloat(i % 5) * 424, y: CGFloat(2 - i / 5) * 304, width: 420, height: 300)) }
            return true
        }
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("presence.jpg"))
    }

    /// The white outline of a screenshot, over the open panel: as bright at the bottom as at the top.
    func testScreenshotOutlineIsWhiteAllAround() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        final class Tick: ObservableObject { @Published var value = 0 }
        struct Shot: View {
            @ObservedObject var tick: Tick
            var body: some View {
                ZStack {
                    Color(red: 0.1, green: 0.3, blue: 0.7)
                    VStack { Spacer(); StreamPanel(console: "PS5 du salon", isStreaming: true, rate: "60 FPS", loss: 0, details: [], buttons: []) }
                    ScreenshotFlash(tick: tick.value)
                }.frame(width: 420, height: 300)
            }
        }
        let tick = Tick(), host = NSHostingView(rootView: Shot(tick: tick))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        tick.value += 1
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("contour.png"))
        func red(_ y: Int) throws -> CGFloat { try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB)).redComponent }
        XCTAssertGreaterThan(try red(4), 0.6)
        XCTAssertGreaterThan(try red(rep.pixelsHigh - 5), 0.6)
    }
}

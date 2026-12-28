import XCTest
import SwiftUI
import AppKit
import UniformTypeIdentifiers
@testable import DualStream

@MainActor
final class PhotoTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private func context(_ w: Int, _ h: Int) -> CGContext {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: Self.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)
        return c
    }

    /// Four quarters: red, green over blue, yellow. Each colour says where it comes from.
    private func corners(_ w: Int = 640, _ h: Int = 360) throws -> URL {
        let c = context(w, h)
        for (i, k) in [(1.0, 0.0, 0.0), (0, 1, 0), (0, 0, 1), (1, 1, 0)].enumerated() {
            c.setFillColor(CGColor(srgbRed: k.0, green: k.1, blue: k.2, alpha: 1))
            c.fill(CGRect(x: CGFloat(i % 2 * w / 2), y: CGFloat(i / 2 * h / 2), width: CGFloat(w / 2), height: CGFloat(h / 2)))
        }
        return try write(c.makeImage()!, "PS5 2026-12-19 à 10.41.32.png")
    }
    private func write(_ picture: CGImage, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try PhotoLab.data(picture, .png, quality: 1).write(to: url)
        return url
    }
    /// 0...255, from the top left corner, 0...1.
    private func colour(_ p: CGImage, _ x: Double, _ y: Double) -> [Int] {
        let c = CGColor.converted(p, x, y)
        return c
    }
    private func letter(_ c: [Int]) -> String {
        switch (c[0] > 128, c[1] > 128, c[2] > 128) { case (true, false, false): return "R"; case (false, true, false): return "G"; case (false, false, true): return "B"; case (true, true, false): return "Y"; case (true, true, true): return "W"; default: return "K" }
    }
    private func letters(_ p: CGImage) -> String { [(0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)].map { letter(colour(p, $0.0, $0.1)) }.joined() }
    private func made(_ url: URL, _ change: (inout PhotoEdit) -> Void) async throws -> CGImage {
        let lab = PhotoLab()
        _ = try await lab.open(url)
        var edit = PhotoEdit()
        change(&edit)
        return try await lab.picture(edit)
    }

    func testTurnsAndMirrorsAreThoseSeen() async throws {
        let url = try corners()
        let steps: [(String, String, CGSize, (inout PhotoGeometry) -> Void)] = [
            ("as it is", "RGBY", CGSize(width: 640, height: 360), { _ in }),
            ("right", "BRYG", CGSize(width: 360, height: 640), { $0.turnRight() }),
            ("mirror", "GRYB", CGSize(width: 640, height: 360), { $0.flip(vertically: false) }),
            ("upside down", "BYRG", CGSize(width: 640, height: 360), { $0.flip(vertically: true) }),
            ("mirror then right", "YGBR", CGSize(width: 360, height: 640), { $0.flip(vertically: false); $0.turnRight() }),
            ("right then mirror", "RBGY", CGSize(width: 360, height: 640), { $0.turnRight(); $0.flip(vertically: false) }),
            ("four turns", "RGBY", CGSize(width: 640, height: 360), { g in (0..<4).forEach { _ in g.turnRight() } }),
        ]
        for (name, wanted, size, change) in steps {
            let p = try await made(url) { change(&$0.geometry) }
            XCTAssertEqual(letters(p), wanted, name)
            XCTAssertEqual(CGSize(width: p.width, height: p.height), size, name)
        }
    }

    func testTheCropFollowsTheTurns() async throws {
        let url = try corners()
        for turns in 0..<4 { for mirror in [false, true] {
            let p = try await made(url) { e in
                e.geometry.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5) // the green quarter
                (0..<turns).forEach { _ in e.geometry.turnRight() }
                if mirror { e.geometry.flip(vertically: false) }
            }
            XCTAssertEqual(letters(p), "GGGG", "\(turns) \(mirror)")
        } }
    }

    func testAStraightenedPictureHasNoEmptyCorner() async throws {
        let url = try corners()
        for tilt in [-45.0, -20, 3, 45] {
            let p = try await made(url) { $0.geometry.tilt = tilt }
            for (x, y) in [(0.004, 0.006), (0.996, 0.006), (0.004, 0.994), (0.996, 0.994)] { XCTAssertEqual(CGColor.alpha(p, x, y), 255, "\(tilt) \(x) \(y)") }
        }
    }

    func testProportions() {
        var g = PhotoGeometry()
        let size = CGSize(width: 1920, height: 1080)
        for ratio in [1.0, 9.0 / 16, 4.0 / 5, 16.0 / 9] as [Double] {
            g.cut(to: ratio, of: size)
            let c = g.canvas(size)
            XCTAssertEqual(c.width / c.height, ratio, accuracy: 0.001)
            XCTAssertTrue(PhotoGeometry.whole.insetBy(dx: -0.0001, dy: -0.0001).contains(g.crop))
        }
        g.turnRight()
        g.cut(to: 1, of: size)
        XCTAssertEqual(g.canvas(size).width, g.canvas(size).height, accuracy: 0.001)
    }

    func testPlacesGoBothWays() {
        var g = PhotoGeometry()
        g.turnRight(); g.flip(vertically: true); g.tilt = 12; g.crop = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        let place = PhotoPlace(CGSize(width: 1920, height: 1080), g, scale: 0.4), p = CGPoint(x: 0.3, y: 0.7), back = place.back(place.point(p))
        XCTAssertEqual(back.x, p.x, accuracy: 1e-9); XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
        let box = place.box(p, CGSize(width: 0.3, height: 0.1)), kept = place.kept(box)
        XCTAssertGreaterThan(box.height, box.width) // turned
        XCTAssertEqual(kept.1.width, 0.3, accuracy: 1e-9); XCTAssertEqual(kept.0.x, p.x, accuracy: 1e-9)
    }

    func testCurves() async throws {
        var c = PhotoCurve()
        XCTAssertEqual(c.table[64], 64.0 / 127, accuracy: 1e-9)
        XCTAssertEqual(c.add(CGPoint(x: 0.5, y: 0.8)), 1)
        XCTAssertNil(c.add(CGPoint(x: 0.51, y: 0.2)), "too close")
        XCTAssertTrue(zip(c.table, c.table.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "never turns back")
        c.move(1, to: CGPoint(x: 5, y: 5))
        XCTAssertLessThan(c.points[1].x, 1); XCTAssertEqual(c.points[1].y, 1)
        c.remove(0); XCTAssertEqual(c.points.count, 3)
        c.remove(1); XCTAssertTrue(c.isStraight)

        let g = context(64, 64)
        g.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)); g.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let url = try write(g.makeImage()!, "gris.png")
        let p = try await made(url) { e in
            var all = PhotoCurve(), red = PhotoCurve()
            _ = all.add(CGPoint(x: 0.5, y: 0.7)); _ = red.add(CGPoint(x: 0.7, y: 0.9))
            e.curves[.all] = all; e.curves[.red] = red
        }
        let v = colour(p, 0.5, 0.5)
        XCTAssertEqual(Double(v[1]) / 255, 0.7, accuracy: 0.02); XCTAssertEqual(Double(v[0]) / 255, 0.9, accuracy: 0.02)
    }

    func testAnUntouchedPictureKeepsItsPixels() async throws {
        let c = context(321, 181)
        for i in 0..<321 { c.setFillColor(CGColor(srgbRed: CGFloat(i % 7) / 6, green: CGFloat(i % 5) / 4, blue: CGFloat(i) / 320, alpha: 1)); c.fill(CGRect(x: i, y: 0, width: 1, height: 181)) }
        let source = c.makeImage()!, url = try write(source, "fin.png")
        for crop in [PhotoGeometry.whole, CGRect(x: 0.21, y: 0.13, width: 0.4, height: 0.6)] {
            let p = try await made(url) { $0.geometry.crop = crop; $0.marks = [] }
            let from = Int((crop.minX * 321).rounded())
            for x in 2..<(p.width - 2) { XCTAssertEqual(CGColor.pixel(p, x, p.height / 2), CGColor.pixel(source, x + from, 90), "\(crop) \(x)") }
        }
    }

    func testAHiddenPartIsWhereItWasDrawn() async throws {
        let url = try corners()
        for tilt in [0.0, 10] { for turns in 0..<2 {
            var g = PhotoGeometry()
            (0..<turns).forEach { _ in g.turnRight() }
            g.tilt = tilt
            let size = CGSize(width: 640, height: 360), canvas = g.canvas(size)
            // Drawn on screen over the middle, where the four colours meet.
            let (middle, s) = PhotoPlace(size, g).kept(CGRect(x: canvas.width * 0.4, y: canvas.height * 0.4, width: canvas.width * 0.2, height: canvas.height * 0.2))
            let plain = try await made(url) { $0.geometry = g }, p = try await made(url) { $0.geometry = g; $0.hidden = [PhotoHidden(middle: middle, size: s)] }
            func far(_ x: Double, _ y: Double) -> Int { zip(colour(plain, x, y), colour(p, x, y)).map { abs($0 - $1) }.max()! }
            XCTAssertGreaterThan(far(0.49, 0.49), 60, "\(tilt) \(turns)")
            XCTAssertLessThan(far(0.39, 0.39), 4); XCTAssertLessThan(far(0.61, 0.61), 4)
        } }
    }

    /// A sky with a thing on it, and a wall of bricks: the two kinds of background that are promised.
    func testAThingIsRemovedFromASimpleBackground() async throws {
        func sky(thing: Bool) -> CGImage {
            let c = context(960, 540)
            let blue = CGGradient(colorsSpace: Self.space, colors: [CGColor(srgbRed: 0.1, green: 0.2, blue: 0.6, alpha: 1), CGColor(srgbRed: 0.8, green: 0.6, blue: 0.4, alpha: 1)] as CFArray, locations: nil)!
            c.drawLinearGradient(blue, start: .zero, end: CGPoint(x: 0, y: 540), options: [])
            if thing { c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); c.fillEllipse(in: CGRect(x: 440, y: 230, width: 80, height: 60)) }
            return c.makeImage()!
        }
        let url = try write(sky(thing: true), "ciel.png"), clean = sky(thing: false)
        let began = Date()
        let p = try await made(url) { $0.base.erased = [PhotoStroke(points: [CGPoint(x: 0.46, y: 0.48), CGPoint(x: 0.5, y: 0.48), CGPoint(x: 0.54, y: 0.48)], width: 0.2)] }
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        for x in stride(from: 0.4, through: 0.6, by: 0.02) { for y in stride(from: 0.38, through: 0.6, by: 0.02) {
            XCTAssertLessThan(zip(colour(p, x, y), colour(clean, x, y)).map { abs($0 - $1) }.max()!, 7, "\(x) \(y)")
        } }
    }

    func testMarksAndBorder() async throws {
        let url = try corners()
        let p = try await made(url) { e in
            e.border.style = .polaroid; e.border.width = 0.1
            var box = PhotoMark(kind: .box, points: [CGPoint(x: 0.25, y: 0.25)]); box.size = CGSize(width: 0.2, height: 0.2); box.color = .white; box.weight = 0.03
            var arrow = PhotoMark(kind: .arrow, points: [CGPoint(x: 0.6, y: 0.75), CGPoint(x: 0.9, y: 0.75)]); arrow.weight = 0.03; arrow.color = .white
            var text = PhotoMark(kind: .text, points: [CGPoint(x: 0.75, y: 0.25)]); text.words = "OK"; text.look = .label; text.color = .red
            e.marks = [box, arrow, text]
        }
        XCTAssertEqual(p.width, 640 + 72); XCTAssertEqual(p.height, 360 + 36 + 122)
        func at(_ x: Double, _ y: Double) -> [Int] { CGColor.pixel(p, Int(36 + x * 640), Int(36 + y * 360)) }
        XCTAssertEqual(letter(CGColor.pixel(p, 5, 5)), "W"); XCTAssertEqual(letter(CGColor.pixel(p, 300, p.height - 20)), "W")
        XCTAssertEqual(letter(at(0.25 - 0.2 * 360 / 640 / 2 + 0.006, 0.25)), "W", "side of the box"); XCTAssertEqual(letter(at(0.25, 0.25)), "R", "inside it")
        XCTAssertEqual(letter(at(0.85, 0.75)), "W", "arrow"); XCTAssertEqual(letter(at(0.95, 0.75)), "Y")
        XCTAssertGreaterThan(at(0.75, 0.21)[0], 200, "label of the text")
    }

    func testTheMagnifierShowsWhatItLooksAt() async throws {
        let url = try corners()
        let p = try await made(url) { e in
            var l = PhotoMark(kind: .loupe, points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.75, y: 0.75)]); l.size = CGSize(width: 0.4, height: 0.4)
            e.marks = [l]
        }
        XCTAssertEqual(letter(colour(p, 0.75, 0.75)), "R", "red is magnified over yellow"); XCTAssertEqual(letter(colour(p, 0.95, 0.6)), "Y")
    }

    func testCollageKeepsMarksOnTheirThing() async throws {
        let url = try corners(), c = context(640, 360)
        c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        let other = try write(c.makeImage()!, "blanc.png"), size = CGSize(width: 640, height: 360)
        for layout in PhotoCollage.Layout.allCases {
            for n in 1...3 where PhotoCollage.layouts(for: n + 1).contains(layout) {
                var collage = PhotoCollage(); collage.others = Array(repeating: other, count: n); collage.layout = layout
                let plan = collage.plan(size)
                XCTAssertEqual(plan.tiles.count, n + 1)
                for t in plan.tiles { XCTAssertTrue(CGRect(origin: .zero, size: plan.canvas).insetBy(dx: -0.01, dy: -0.01).contains(t), "\(layout) \(n)") }
                var edit = PhotoEdit(), box = PhotoMark(kind: .box, points: [CGPoint(x: 0.5, y: 0.5)]); box.size = CGSize(width: 0.2, height: 0.2)
                edit.marks = [box]
                edit.set(collage, size: size)
                // The middle of the first picture, where its four colours meet; the box has kept its size in pixels.
                let m = edit.marks[0]
                XCTAssertEqual(m.points[0].x * plan.canvas.width, plan.tiles[0].midX, accuracy: 0.01); XCTAssertEqual(m.points[0].y * plan.canvas.height, plan.tiles[0].midY, accuracy: 0.01)
                XCTAssertEqual(m.size.width * min(plan.canvas.width, plan.canvas.height), 72, accuracy: 0.01)
                edit.set(PhotoCollage(), size: size)
                XCTAssertEqual(edit.marks[0].points[0].x, 0.5, accuracy: 1e-6); XCTAssertEqual(edit.marks[0].size.width, 0.2, accuracy: 1e-6)
            }
        }
        let p = try await made(url) { e in var c = PhotoCollage(); c.others = [other]; e.set(c, size: size) }
        XCTAssertEqual(letters(p), "RWBW", "the picture, then the white one") // 0.2 of twice the width: 0.4 of the first one
    }

    func testFormatsAndSize() async throws {
        let url = try corners(), lab = PhotoLab()
        _ = try await lab.open(url)
        for format in PhotoEdit.Format.allCases {
            var edit = PhotoEdit(); edit.format = format; edit.isDoubled = true
            let out = CaptureLibrary.copyURL(of: url, suffix: "(modifié)", type: format.suffix)
            try await lab.save(edit, as: out)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil)), p = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, [.png: UTType.png, .jpeg: .jpeg, .heic: .heic][format]!.identifier)
            XCTAssertEqual(p.width, 1280); XCTAssertEqual(p.height, 720); XCTAssertEqual(letters(p), "RGBY")
            XCTAssertEqual(edit.outputSize(CGSize(width: 640, height: 360)), CGSize(width: 1280, height: 720))
        }
        // An original is never replaced.
        do { try await lab.save(PhotoEdit(), as: url); XCTFail("written over the original") } catch {}
    }

    func testAnHDRCaptureOpensWithOrdinaryColours() async throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_64RGBAHalf, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let context = CIContext(), pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!, url = folder.appendingPathComponent("hdr.heic")
        // Grey at the usual white of a game, then a light four times brighter.
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 180)), bright = CIImage(color: CIColor(red: 4, green: 4, blue: 4, colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!)!).cropped(to: CGRect(x: 160, y: 0, width: 160, height: 180))
        try context.writeHEIF10Representation(of: grey.composited(over: bright), to: url, colorSpace: pq, options: [:])
        let p = try await made(url) { _ in }, a = colour(p, 0.25, 0.5), b = colour(p, 0.75, 0.5)
        print("HDR", a, b)
        XCTAssertGreaterThan(a[0], 60); XCTAssertLessThan(a[0], 200); XCTAssertGreaterThan(b[0], 215); XCTAssertLessThan(abs(a[0] - a[2]), 6)
    }

    func testImprovement() async throws {
        let c = context(320, 180)
        for i in 0..<320 { let v = 0.05 + 0.2 * CGFloat(i) / 320; c.setFillColor(CGColor(srgbRed: v * 1.2, green: v, blue: v * 0.9, alpha: 1)); c.fill(CGRect(x: i, y: 0, width: 1, height: 180)) }
        let dark = c.makeImage()!, look = VideoLook.better(for: dark), url = try write(dark, "sombre.png")
        let p = try await made(url) { $0.better = look }
        XCTAssertGreaterThan(colour(p, 0.6, 0.5)[1], colour(dark, 0.6, 0.5)[1] + 8)
        let none = try await made(url) { $0.better = look; $0.betterAmount = 0 }
        XCTAssertEqual(colour(none, 0.6, 0.5), colour(dark, 0.6, 0.5))
    }

    func testEachGestureIsOneStep() {
        var h = PhotoHistory(), e = PhotoEdit()
        func change(_ t: Double, _ held: Bool, _ v: Double) { let old = e; e.look.light = v; h.note(old, at: t, isHeld: held) }
        change(0, true, 1.1); change(2, true, 1.2); change(2.1, true, 1.3); h.close() // one long drag
        change(2.2, false, 1.4) // a click right after
        change(5, false, 1.5)
        XCTAssertEqual(h.past.count, 3)
        for wanted in [1.4, 1.3, 1.0] { e = h.undo(e)!; XCTAssertEqual(e.look.light, wanted) }
        XCTAssertNil(h.undo(e))
        for wanted in [1.3, 1.4, 1.5] { e = h.redo(e)!; XCTAssertEqual(e.look.light, wanted) }
        _ = h.undo(e); change(9, false, 1.9); XCTAssertNil(h.redo(e), "a new change replaces what was undone")
    }
}

private extension CGColor {
    static func pixel(_ p: CGImage, _ x: Int, _ y: Int) -> [Int] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .none
        c.draw(p, in: CGRect(x: -x, y: y - p.height + 1, width: p.width, height: p.height))
        return bytes.map(Int.init)
    }
    static func converted(_ p: CGImage, _ x: Double, _ y: Double) -> [Int] { Array(pixel(p, min(p.width - 1, Int(x * Double(p.width))), min(p.height - 1, Int(y * Double(p.height)))).prefix(3)) }
    static func alpha(_ p: CGImage, _ x: Double, _ y: Double) -> Int { pixel(p, min(p.width - 1, Int(x * Double(p.width))), min(p.height - 1, Int(y * Double(p.height))))[3] }
}

/// What the engine makes of a real capture, to look at. Needs DS_SNAPSHOT_DIR and DS_PHOTO.
extension PhotoTests {
    func testRenderEngine() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["DS_SNAPSHOT_DIR"], let photo = env["DS_PHOTO"] else { throw XCTSkip("DS_SNAPSHOT_DIR, DS_PHOTO") }
        let lab = PhotoLab(), size = try await lab.open(URL(fileURLWithPath: photo))
        func save(_ name: String, _ change: (inout PhotoEdit) -> Void) async {
            var e = PhotoEdit(); change(&e)
            let began = Date()
            do { try PhotoLab.data(try await lab.picture(e), .jpeg, quality: 0.85).write(to: URL(fileURLWithPath: out + "/photo-\(name).jpg")) } catch { print("PHOTO", name, error.localizedDescription) }
            print("PHOTO", name, String(format: "%.2f s", Date().timeIntervalSince(began)))
        }
        await save("origine") { _ in }
        _ = try await lab.prepare(.init())
        let plain = try await XCTUnwrapAsync(lab.plain())
        await save("auto") { $0.better = .better(for: plain) }
        for s in [PhotoBackdrop.Style.blur, .grey, .black] { await save("fond-\(s)") { $0.base.backdrop.style = s } }
        // The name of the player and the notification.
        await save("effacer") { $0.base.erased = [PhotoStroke(points: [CGPoint(x: 0.46, y: 0.095), CGPoint(x: 0.565, y: 0.095)], width: 0.06), PhotoStroke(points: [CGPoint(x: 0.34, y: 0.53), CGPoint(x: 0.72, y: 0.53)], width: 0.09)] }
        await save("dessins") { e in
            var a = PhotoMark(kind: .arrow, points: [CGPoint(x: 0.5, y: 0.75), CGPoint(x: 0.34, y: 0.5)]); a.color = .red; a.weight = 0.02
            var t = PhotoMark(kind: .text, points: [CGPoint(x: 0.55, y: 0.82)]); t.words = "Mon préféré"; t.look = .label; t.color = .yellow
            var o = PhotoMark(kind: .text, points: [CGPoint(x: 0.8, y: 0.62)]); o.words = "À finir"; o.look = .outline; o.turn = -12
            var g = PhotoMark(kind: .sticker, points: [CGPoint(x: 0.12, y: 0.7)]); g.words = "GG"; g.size.height = 0.16; g.turn = -10
            var f = PhotoMark(kind: .sticker, points: [CGPoint(x: 0.28, y: 0.85)]); f.words = "🔥"; f.size.height = 0.18
            var l = PhotoMark(kind: .loupe, points: [CGPoint(x: 0.24, y: 0.36), CGPoint(x: 0.86, y: 0.76)]); l.size = CGSize(width: 0.42, height: 0.42)
            var m = PhotoMark(kind: .marker, points: (0...20).map { CGPoint(x: 0.34 + 0.018 * Double($0), y: 0.53 + 0.01 * sin(Double($0))) }); m.color = .pink; m.weight = 0.02
            e.marks = [m, a, t, o, g, f, l]
            e.border.style = .blurred; e.border.roundness = 0.4
        }
        await save("penchee") { $0.geometry.tilt = 8; $0.geometry.cut(to: 0.8, of: size); $0.border.style = .polaroid; $0.isDoubled = true }
    }
    private func XCTUnwrapAsync<T>(_ v: T?) async throws -> T { try XCTUnwrap(v) }
}

/// The page itself, as the system shows it.
extension PhotoTests {
    typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    static func capturer() throws -> Capture { unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self) }

    func page<V: View>(_ view: V, _ size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 60, y: 60), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(red: 0.05, green: 0.06, blue: 0.1)).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        return window
    }

    func testRenderPage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["DS_SNAPSHOT_DIR"], let photo = env["DS_PHOTO"].map(URL.init(fileURLWithPath:)) else { throw XCTSkip("DS_SNAPSHOT_DIR, DS_PHOTO") }
        let second = env["DS_PHOTO2"].map(URL.init(fileURLWithPath:)) ?? photo, capture = try Self.capturer()
        var text = PhotoMark(kind: .text, points: [CGPoint(x: 0.6, y: 0.4)]); text.words = "Bien joué"; text.look = .label; text.color = .yellow
        var arrow = PhotoMark(kind: .arrow, points: [CGPoint(x: 0.6, y: 0.6), CGPoint(x: 0.35, y: 0.4)]); arrow.color = .red; arrow.weight = 0.02
        var loupe = PhotoMark(kind: .loupe, points: [CGPoint(x: 0.24, y: 0.3), CGPoint(x: 0.7, y: 0.4)]); loupe.size = CGSize(width: 0.4, height: 0.4)
        var gg = PhotoMark(kind: .sticker, points: [CGPoint(x: 0.2, y: 0.5)]); gg.words = "GG"; gg.size.height = 0.14; gg.turn = -12
        let veil = PhotoHidden(middle: CGPoint(x: 0.52, y: 0.09), size: CGSize(width: 0.25, height: 0.08))
        let all: [(String, PhotoTool, URL, UUID?, (inout PhotoEdit) -> Void)] = [
            ("cadrer", .crop, photo, nil, { $0.geometry.tilt = 5; $0.geometry.crop = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.7) }),
            ("auto", .auto, photo, nil, { _ in }), ("filtres", .filter, photo, nil, { $0.filter = .cinema }), ("image", .look, photo, nil, { $0.look.color = 1.4 }),
            ("courbes", .curves, photo, nil, { _ = $0.curves[.all].add(CGPoint(x: 0.4, y: 0.6)) }), ("fond", .backdrop, second, nil, { $0.base.backdrop.style = .clear }), ("fond-flou", .backdrop, second, nil, { $0.base.backdrop.style = .blur }),
            ("fond-rien", .backdrop, photo, nil, { $0.base.backdrop.style = .grey }), ("gomme", .erase, photo, nil, { _ in }), ("cacher", .hide, photo, veil.id, { $0.hidden = [veil] }),
            ("texte", .title, photo, text.id, { $0.marks = [text] }), ("formes", .shape, photo, arrow.id, { $0.marks = [arrow] }), ("dessin", .draw, photo, nil, { _ in }),
            ("stickers", .sticker, photo, gg.id, { $0.marks = [gg] }), ("loupe", .loupe, photo, loupe.id, { $0.marks = [loupe] }), ("bordure", .border, photo, nil, { $0.border.style = .polaroid }),
            ("bordure-floue", .border, photo, nil, { $0.border.style = .blurred; $0.border.roundness = 0.5; $0.border.width = 0.1 }),
            ("collage", .collage, photo, nil, { $0.base.collage.others = [second, photo]; $0.base.collage.layout = .mosaic }), ("export", .output, photo, nil, { $0.isDoubled = true; $0.format = .jpeg }),
        ]
        for (suffix, size) in [("", CGSize(width: 1100, height: 700)), ("-petit", CGSize(width: 800, height: 520))] {
            for group in stride(from: 0, to: all.count, by: 5).map({ Array(all[$0..<min($0 + 5, all.count)]) }) {
                let windows = group.map { (name, tool, url, item, change) -> (String, NSWindow) in
                    var e = PhotoEdit(); change(&e)
                    return (name, page(PhotoEditorView(url: url, edit: e, tool: tool, item: item, others: [photo, second], onCancel: {}, onSaved: { _ in }), size))
                }
                try await Task.sleep(nanoseconds: 1_900_000_000)
                for (name, window) in windows {
                    let p = try XCTUnwrap(capture(.null, 8, UInt32(window.windowNumber), 17)).takeRetainedValue()
                    try PhotoLab.data(p, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/page-\(name)\(suffix).png"))
                    window.close()
                }
            }
        }
    }
}

/// Real clicks on the page.
extension PhotoTests {
    private func event(_ window: NSWindow, _ type: NSEvent.EventType, _ x: Double, _ y: Double) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: window.frame.height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
    }
    private func click(_ window: NSWindow, _ x: Double, _ y: Double) throws { try event(window, .leftMouseDown, x, y); try event(window, .leftMouseUp, x, y) }
    private func drag(_ window: NSWindow, _ a: (Double, Double), _ b: (Double, Double), steps: Int = 12) async throws {
        try event(window, .leftMouseDown, a.0, a.1)
        for i in 1...steps { let p = Double(i) / Double(steps); try event(window, .leftMouseDragged, a.0 + (b.0 - a.0) * p, a.1 + (b.1 - a.1) * p); try await Task.sleep(nanoseconds: 14_000_000) }
        try event(window, .leftMouseUp, b.0, b.1)
    }
    private func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    private func tab(_ t: PhotoTool) -> Double { 114 + 58.1 * Double(PhotoTool.allCases.firstIndex(of: t)!) }
    private func shot(_ window: NSWindow) throws -> CGImage { try XCTUnwrap(try Self.capturer()(.null, 8, UInt32(window.windowNumber), 17)).takeRetainedValue() }

    /// A picture with details everywhere, in 16:9.
    private func scene(_ name: String = "PS5 2026-12-19 à 10.41.32.png", hue: CGFloat = 0) throws -> URL {
        let c = context(1280, 720)
        for y in 0..<9 { for x in 0..<16 {
            c.setFillColor(NSColor(hue: (CGFloat(x) / 16 + hue).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.35 + 0.06 * CGFloat(y), alpha: 1).usingColorSpace(.sRGB)!.cgColor)
            c.fill(CGRect(x: x * 80, y: y * 80, width: 80, height: 80))
        } }
        c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fillEllipse(in: CGRect(x: 180, y: 140, width: 90, height: 90))
        return try write(c.makeImage()!, name)
    }

    /// What is seen is what is saved, whatever is done to the picture.
    func testThePageShowsTheCopy() async throws {
        let url = try scene()
        var text = PhotoMark(kind: .text, points: [CGPoint(x: 0.6, y: 0.3)]); text.words = "Bravo"; text.look = .label; text.color = .red; text.turn = 15; text.size.height = 0.12
        var arrow = PhotoMark(kind: .arrow, points: [CGPoint(x: 0.3, y: 0.6), CGPoint(x: 0.6, y: 0.5)]); arrow.weight = 0.03
        var loupe = PhotoMark(kind: .loupe, points: [CGPoint(x: 0.175, y: 0.26), CGPoint(x: 0.4, y: 0.4)]); loupe.size = CGSize(width: 0.3, height: 0.3)
        let veil = PhotoHidden(middle: CGPoint(x: 0.7, y: 0.55), size: CGSize(width: 0.4, height: 0.2))
        let cases: [(String, (inout PhotoEdit) -> Void)] = [
            ("marks", { $0.marks = [text, arrow, loupe]; $0.hidden = [veil]; $0.filter = .cinema }),
            ("turned", { $0.marks = [text, arrow, loupe]; $0.hidden = [veil]; $0.geometry.turnRight(); $0.geometry.flip(vertically: false); $0.geometry.tilt = 11 }),
            ("cut and framed", { $0.marks = [text, arrow]; $0.geometry.crop = CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.7); $0.border.style = .polaroid; $0.border.roundness = 0.6; _ = $0.curves[.red].add(CGPoint(x: 0.5, y: 0.8)) }),
        ]
        for (name, change) in cases {
            var edit = PhotoEdit(); change(&edit)
            let copy = try await made(url) { $0 = edit }
            let window = page(PhotoEditorView(url: url, edit: edit, tool: .look, onCancel: {}, onSaved: { _ in }), CGSize(width: 1100, height: 700))
            defer { window.close() }
            try await wait(1.4)
            let seen = try shot(window), k = Double(seen.width) / 1100, w = Double(copy.width), h = Double(copy.height), s = min(1060 / w, 680 / h)
            var far: [Int] = []
            // Between the two bars.
            for i in 0..<60 { for j in 0..<40 {
                let x = (Double(i) + 0.5) / 60, y = (Double(j) + 0.5) / 40, px = 20 + (1060 - w * s) / 2 + x * w * s, py = y * h * s
                guard py > 45, py < 545 else { continue }
                far.append(zip(CGColor.pixel(seen, Int(px * k), Int(py * k)), CGColor.pixel(copy, Int(x * w), Int(y * h))).prefix(3).map { abs($0 - $1) }.max()!)
            } }
            far.sort()
            print("ÉCRAN", name, "médiane", far[far.count / 2], "95 %", far[far.count * 95 / 100], "points", far.count)
            // The window server converts colours for the screen; edges of the shapes fall between pixels.
            XCTAssertLessThan(far[far.count / 2], 14, name)
            XCTAssertLessThan(far[far.count * 90 / 100], 40, name)
        }
    }

    /// Only what was changed on the picture gives the badge, not the kind of file nor its size.
    func testOnlyAChangedPictureHasTheBadge() async throws {
        let c = context(1280, 720)
        c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        let url = try write(c.makeImage()!, "blanc.png")
        func isBadged(_ change: @escaping (inout PhotoEdit) -> Void) async throws -> Bool {
            var e = PhotoEdit(); change(&e)
            let picture = try await made(url) { $0 = e }, f = Watermark.frame(in: CGSize(width: picture.width, height: picture.height))
            return CGColor.pixel(picture, Int(f.maxX - f.height * 0.25), Int(f.midY))[1] < 150
        }
        let plain: [(inout PhotoEdit) -> Void] = [{ _ in }, { $0.format = .jpeg; $0.quality = 0.5 }, { $0.isDoubled = true }, { $0.geometry.quarters = 4 }, { $0.border.width = 0.1 }]
        for (i, change) in plain.enumerated() { let has = try await isBadged(change); XCTAssertFalse(has, "untouched \(i)") }
        var text = PhotoMark(kind: .text, points: [CGPoint(x: 0.3, y: 0.3)]); text.words = "Bravo"
        let changed: [(inout PhotoEdit) -> Void] = [{ $0.filter = .cinema }, { $0.marks = [text] }, { $0.geometry.turnRight() }, { $0.geometry.crop = CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.8) }, { $0.look.exposure = 0.1 }, { $0.marks = [text]; $0.isDoubled = true }]
        for (i, change) in changed.enumerated() { let has = try await isBadged(change); XCTAssertTrue(has, "changed \(i)") }
        if let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"], let photo = ProcessInfo.processInfo.environment["DS_PHOTO2"] {
            for (name, change) in [("paysage", { $0.filter = .cinema }), ("polaroid", { $0.border.style = .polaroid; $0.border.roundness = 0.5 }), ("haut", { $0.geometry.crop = CGRect(x: 0.2, y: 0, width: 0.45, height: 1) })] as [(String, (inout PhotoEdit) -> Void)] {
                let picture = try await made(URL(fileURLWithPath: photo)) { change(&$0) }
                try PhotoLab.data(picture, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/badge-\(name).png"))
            }
        }
    }

    /// Drawn, chosen, undone, then saved: from the gallery and back to it.
    func testAPictureIsEditedFromTheGallery() async throws {
        let gallery = folder.appendingPathComponent("galerie"), photos = gallery.appendingPathComponent("PS5/Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        for (i, name) in ["PS5 2026-12-19 à 10.41.32.png", "PS5 2026-12-19 à 10.40.00.png"].enumerated() { try FileManager.default.moveItem(at: try scene("t\(i).png", hue: CGFloat(i) * 0.4), to: photos.appendingPathComponent(name)) }
        let original = photos.appendingPathComponent("PS5 2026-12-19 à 10.41.32.png"), before = try Data(contentsOf: original)
        let window = page(GalleryView(folder: gallery), CGSize(width: 1100, height: 700))
        defer { window.close() }
        try await wait(1.2)
        // "Modifier", the second of the four round buttons.
        try click(window, 1100 - 20 - 58 * 2.5 - 14 * 2, 632)
        try await wait(1.4)
        try click(window, tab(.shape), 649)
        try await wait(0.3) // a quick hand: what the last tool had on the picture must be gone
        try await drag(window, (300, 200), (600, 380))
        try await wait(0.5)
        if let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] { try PhotoLab.data(try shot(window), .png, quality: 1).write(to: URL(fileURLWithPath: out + "/flux-fleche.png")) }
        try click(window, tab(.draw), 649)
        try await wait(0.6)
        try await drag(window, (200, 420), (500, 450))
        try await wait(0.4)
        if let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] { try PhotoLab.data(try shot(window), .png, quality: 1).write(to: URL(fileURLWithPath: out + "/flux-dessin.png")) }
        try click(window, 85, 19) // one step back: the drawing goes, the arrow stays
        try await wait(0.6)
        try click(window, 1010, 19)
        try await wait(2.2)
        let files = try FileManager.default.contentsOfDirectory(atPath: photos.path).filter { !$0.hasPrefix(".") }
        XCTAssertEqual(files.count, 3, "\(files)")
        XCTAssertEqual(try Data(contentsOf: original), before, "the original has changed")
        let copy = try XCTUnwrap(files.first { $0.contains("(modifi") }).self, picture = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: photos.appendingPathComponent(copy)))?.cgImage)
        XCTAssertEqual(picture.width, 1280)
        // 1060 points for 1280 pixels.
        func at(_ x: Double, _ y: Double) -> [Int] { CGColor.pixel(picture, Int((x - 20) * 1280 / 1060), Int(y * 1280 / 1060)) }
        let arrow = at(530, 338), drawing = at(350, 435)
        XCTAssertTrue(arrow[0] > 220 && arrow[1] < 110, "the arrow is in the copy: \(arrow)")
        XCTAssertFalse(drawing[0] > 230 && drawing[1] < 90 && drawing[2] < 80, "the drawing was undone: \(drawing)")
        if let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] { try PhotoLab.data(try shot(window), .png, quality: 1).write(to: URL(fileURLWithPath: out + "/flux-fin.png")); try PhotoLab.data(picture, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/flux-copie.png")) }
    }

    /// Each choice moves smoothly. DS_SNAPSHOT_DIR=… to run.
    func testPhotoMotion() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["DS_SNAPSHOT_DIR"], let photo = env["DS_PHOTO"].map(URL.init(fileURLWithPath:)) else { throw XCTSkip("DS_SNAPSHOT_DIR, DS_PHOTO") }
        let second = env["DS_PHOTO2"].map(URL.init(fileURLWithPath:)) ?? photo, capture = try Self.capturer()
        let window = page(PhotoEditorView(url: photo, tool: .look, others: [second], onCancel: {}, onSaved: { _ in }), CGSize(width: 1100, height: 700)), number = UInt32(window.windowNumber)
        defer { window.close() }
        try await wait(1.6)
        func watch(_ name: String, _ area: CGRect, seconds: Double = 0.9, least: Int = 6, most: Double = 0.4, _ action: () async throws -> Void) async throws {
            let shots = Task.detached(priority: .userInitiated) { () -> [CGImage] in
                var all: [CGImage] = []
                let start = CACurrentMediaTime()
                while CACurrentMediaTime() - start < seconds { if let i = capture(.null, 8, number, 17)?.takeRetainedValue() { all.append(i) }; try? await Task.sleep(nanoseconds: 6_000_000) }
                return all
            }
            try await wait(0.05)
            try await action()
            var last = CACurrentMediaTime(), pause = 0.0
            let end = last + seconds - 0.08
            while last < end { try await Task.sleep(nanoseconds: 2_000_000); let now = CACurrentMediaTime(); pause = max(pause, now - last); last = now }
            let taken = await shots.value
            func small(_ image: CGImage) -> [UInt8] {
                let w = 160, h = 100
                var bytes = [UInt8](repeating: 0, count: w * h)
                bytes.withUnsafeMutableBytes {
                    let c = CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!, sx = Double(w) / area.width, sy = Double(h) / area.height
                    c.interpolationQuality = .medium
                    c.draw(image, in: CGRect(x: -area.minX * sx, y: -(700 - area.maxY) * sy, width: 1100 * sx, height: 700 * sy))
                }
                return bytes
            }
            let seen = taken.map(small), steps = zip(seen.dropFirst(), seen).map { a, b in zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }, moving = steps.filter { $0 > 0.03 }
            let top = (moving.max() ?? 0) / max(moving.reduce(0, +), 0.001)
            print("MOUVEMENT", name, "vues", taken.count, "différentes", moving.count, "plus grand pas", String(format: "%.0f %%", 100 * top), "pause", Int(pause * 1000), "ms")
            XCTAssertLessThan(pause, 0.15, "\(name): the page freezes"); XCTAssertGreaterThanOrEqual(moving.count, least, "\(name): it jumps"); XCTAssertLessThan(top, most, "\(name): one step is most of the movement")
            let a = steps.firstIndex { $0 > 0.03 } ?? 0, b = min(taken.count - 1, (steps.lastIndex { $0 > 0.03 } ?? 0) + 1), sheet = CGContext(data: nil, width: 1650, height: 700, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<6 { sheet.draw(taken[a + (b - a) * i / 5], in: CGRect(x: (i % 3) * 550, y: (1 - i / 3) * 350, width: 545, height: 346)) }
            try PhotoLab.data(sheet.makeImage()!, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/anim-\(name).png"))
        }
        let all = CGRect(x: 0, y: 0, width: 1100, height: 700), board = CGRect(x: 20, y: 50, width: 1060, height: 440), bar = CGRect(x: 80, y: 620, width: 940, height: 60)
        try await watch("cadrer", all) { try click(window, self.tab(.crop), 649) }
        try await watch("carre", board) { try click(window, 440, 584) }
        try await watch("tourner", board) { try click(window, 811, 584) }
        try await watch("miroir", board) { try click(window, 856, 584) }
        try await watch("auto", all, seconds: 1.4) { try click(window, self.tab(.auto), 649) }
        try await watch("icone", bar) { try click(window, self.tab(.collage), 649) }
        try await watch("collage", board, seconds: 1.3) { try click(window, 150, 548) }
        try await watch("annuler", board, seconds: 1.3) { try click(window, 85, 19) }
        try await watch("bordure-page", all) { try click(window, self.tab(.border), 649) }
        try await watch("bordure", board) { try click(window, 545, 584) }
        try await watch("stickers", all) { try click(window, self.tab(.sticker), 649) }
        try await watch("sticker", board, least: 5) { try click(window, 128, 584) }
        try await watch("gomme-page", all) { try click(window, self.tab(.erase), 649) }
        try await watch("gomme", board, seconds: 1.6) { try await self.drag(window, (420, 250), (640, 260)) }
        try await watch("comparer", board) { try click(window, 896, 19) }
        try await watch("comparer-fin", board) { try click(window, 896, 19) }
        try await watch("original", all) { try click(window, 220, 19) }
    }
}

/// The pages about the editors, in the presentation of a new version. DS_SNAPSHOT_DIR=… to run.
extension PhotoTests {
    func testNewsMotion() async throws {
        guard let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("DS_SNAPSHOT_DIR") }
        let capture = try Self.capturer()
        // All windows at once: each page plays once.
        for (sizeName, size) in [("grand", CGSize(width: 1180, height: 760)), ("petit", CGSize(width: 960, height: 620))] {
            for p in [WhatsNew.Page.editPhoto, .editVideo] {
                let window = page(WhatsNewView(photoShortcut: "⇧⌘S", keepsReplay: .constant(false), onClose: {}, page: p), size), number = UInt32(window.windowNumber)
                defer { window.close() }
                let shots = Task.detached(priority: .userInitiated) { () -> [(Double, CGImage)] in
                    var all: [(Double, CGImage)] = [], start = CACurrentMediaTime()
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    start = CACurrentMediaTime()
                    while CACurrentMediaTime() - start < 7 { if let i = capture(.null, 8, number, 17)?.takeRetainedValue() { all.append((CACurrentMediaTime() - start, i)) }; try? await Task.sleep(nanoseconds: 24_000_000) }
                    return all
                }
                var last = CACurrentMediaTime(), pause = 0.0
                let from = last + 0.9, end = last + 7.7
                while last < end { try await Task.sleep(nanoseconds: 2_000_000); let now = CACurrentMediaTime(); if last > from { pause = max(pause, now - last) }; last = now }
                let taken = await shots.value
                print("MOUVEMENT nouveautés", p, sizeName, "vues", taken.count, "pause", Int(pause * 1000), "ms")
                XCTAssertLessThan(pause, 0.15, "\(p) freezes"); XCTAssertGreaterThan(taken.count, 60)
                let w = 550, h = Int(550 * size.height / size.width), sheet = CGContext(data: nil, width: 3 * w, height: 3 * h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                for i in 0..<9 { sheet.draw(taken[min(taken.count - 1, i * taken.count / 8)].1, in: CGRect(x: (i % 3) * w, y: (2 - i / 3) * h, width: w - 5, height: h - 4)) }
                try PhotoLab.data(sheet.makeImage()!, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/news-\(p)-\(sizeName).png"))
            }
        }
    }

    /// Forwards, back, two quick steps, then a jump to the last page.
    func testNewsPagesChange() async throws {
        guard let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("DS_SNAPSHOT_DIR") }
        let capture = try Self.capturer(), size = CGSize(width: 1180, height: 760)
        let window = page(WhatsNewView(photoShortcut: "⇧⌘S", keepsReplay: .constant(false), onClose: {}, page: .editPhoto), size), number = UInt32(window.windowNumber)
        defer { window.close() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func arrow(_ right: Bool) throws {
            let key = String(UnicodeScalar(right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey)!)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: CACurrentMediaTime(), windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: right ? 124 : 123))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
        }
        for (name, steps) in [("suivante", [true]), ("retour", [false]), ("deux", [true, true]), ("encore", [true]), ("galerie", [true, true]), ("widgets", [true])] {
            let shots = Task.detached(priority: .userInitiated) { () -> [(Double, CGImage)] in
                var all: [(Double, CGImage)] = []; let start = CACurrentMediaTime()
                while CACurrentMediaTime() - start < 1.3 { if let i = capture(.null, 8, number, 17)?.takeRetainedValue() { all.append((CACurrentMediaTime() - start, i)) }; try? await Task.sleep(nanoseconds: 8_000_000) }
                return all
            }
            var last = CACurrentMediaTime(), pause = 0.0
            let begin = last
            var left = steps
            while last < begin + 1.4 {
                if let next = left.first, last - begin >= 0.05 + 0.18 * Double(steps.count - left.count) { left.removeFirst(); try arrow(next) }
                try await Task.sleep(nanoseconds: 2_000_000)
                let now = CACurrentMediaTime(); pause = max(pause, now - last); last = now
            }
            let taken = await shots.value
            print("MOUVEMENT page", name, "vues", taken.count, "pause", Int(pause * 1000), "ms")
            XCTAssertLessThan(pause, 0.1, name)
            let w = 550, h = Int(550 * size.height / size.width), sheet = CGContext(data: nil, width: 3 * w, height: 3 * h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<9 {
                let t = 0.06 + Double(i) * 0.065, shot = taken.min { abs($0.0 - t) < abs($1.0 - t) }!
                sheet.draw(shot.1, in: CGRect(x: (i % 3) * w, y: (2 - i / 3) * h, width: w - 5, height: h - 4))
            }
            try PhotoLab.data(sheet.makeImage()!, .png, quality: 1).write(to: URL(fileURLWithPath: out + "/pages-\(name).png"))
        }
    }
}

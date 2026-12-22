import XCTest
import CoreVideo
import CoreGraphics
import CoreImage
import Metal
@testable import DualStream

/// Offline bench (DS_BENCH=1): frame generation on game-like scenes whose true in-between pictures are known.
///
/// Each scene is drawn for any instant (camera over a real photo, objects in front, a fixed HUD, particles,
/// scene changes), encoded in real-time HEVC and decoded like the app receives it. Generated frames are compared
/// with the picture drawn for their own instant:
/// - PSNR / SSIM on luma: overall fidelity,
/// - SSIM of the worst 5 % of the 8×8 tiles: ghosts, doubled outlines and torn edges, lost in an average,
/// - detail: gradient energy against the true picture (100 % = as sharp; a soft generated frame between two
///   sharp ones is seen as flicker).
/// DS_SNAPSHOT_DIR saves one generated frame and its true picture per scene.
/// DS_BENCH_SCENARIO keeps the scenes whose name contains it, DS_BENCH_MODES=flow,apple the engines.
final class FrameGenerationScenesBenchmarkTests: XCTestCase {
    private static let w = 1920, h = 1080

    private func log(_ s: String) {
        print("SCENEBENCH " + s)
        if let path = ProcessInfo.processInfo.environment["DS_BENCH_OUT"] {
            let line = (s + "\n").data(using: .utf8)!
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line); h.closeFile() }
            else { FileManager.default.createFile(atPath: path, contents: line) }
        }
    }

    private struct Scene {
        let name: String
        /// Source frames per second (the refresh the frames are generated for is a multiple of it).
        var multiplier = 2
        let draw: (CGContext, CGImage, Double) -> Void
    }

    // MARK: Drawing

    private static func background(_ c: CGContext, _ photo: CGImage, x: Double, y: Double = 0, zoom: Double = 1, angle: Double = 0) {
        c.saveGState()
        c.translateBy(x: Double(w) / 2, y: Double(h) / 2)
        c.rotate(by: angle)
        c.scaleBy(x: zoom, y: zoom)
        c.translateBy(x: -Double(w) / 2 - x, y: -Double(h) / 2 - y)
        c.draw(photo, in: CGRect(x: 0, y: 0, width: Double(photo.width) / 2, height: Double(photo.height) / 2))
        c.restoreGState()
    }

    /// An opaque, detailed character: another part of the photo in a rounded shape with a bright outline.
    private static func object(_ c: CGContext, _ photo: CGImage, x: Double, y: Double, size: Double) {
        let r = CGRect(x: x, y: y, width: size * 0.6, height: size)
        c.saveGState()
        c.addPath(CGPath(roundedRect: r, cornerWidth: size * 0.2, cornerHeight: size * 0.2, transform: nil))
        c.clip()
        c.draw(photo, in: CGRect(x: x - 1500, y: y - 300, width: Double(photo.width) / 2, height: Double(photo.height) / 2))
        c.setFillColor(CGColor(red: 0.85, green: 0.3, blue: 0.15, alpha: 0.35))
        c.fill(r)
        c.restoreGState()
        c.setStrokeColor(CGColor(red: 0.95, green: 0.9, blue: 0.7, alpha: 1))
        c.setLineWidth(3)
        c.addPath(CGPath(roundedRect: r, cornerWidth: size * 0.2, cornerHeight: size * 0.2, transform: nil))
        c.strokePath()
    }

    private static func hud(_ c: CGContext) {
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        for (i, t) in ["SANTE 087 / 100", "MUNITIONS 30 | 120", "OBJECTIF  Rejoindre la porte nord", "SCORE 012480"].enumerated() {
            let font = CTFontCreateWithName("Helvetica" as CFString, CGFloat(20 + i * 6), nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: t, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
            c.textPosition = CGPoint(x: i % 2 == 0 ? 60 : 1450, y: i < 2 ? 70 : 980)
            CTLineDraw(line, c)
        }
        c.setFillColor(CGColor(red: 0.2, green: 0.9, blue: 0.3, alpha: 1))
        c.fill(CGRect(x: 60, y: 40, width: 260, height: 14))
    }

    private static func particles(_ c: CGContext, _ t: Double) {
        var seed: UInt64 = 42
        func next() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 40) / Double(1 << 24) }
        for _ in 0..<500 {
            let x0 = next() * Double(w), y0 = next() * Double(h)
            let vx = (next() - 0.5) * 24, vy = -4 - next() * 18, r = 1.5 + next() * 3.5
            let x = (x0 + vx * t).truncatingRemainder(dividingBy: Double(w)), y = (y0 + vy * t).truncatingRemainder(dividingBy: Double(h))
            c.setFillColor(CGColor(red: 1, green: 0.6 + next() * 0.4, blue: 0.3, alpha: 0.9))
            c.fillEllipse(in: CGRect(x: x < 0 ? x + Double(w) : x, y: y < 0 ? y + Double(h) : y, width: 2 * r, height: 2 * r))
        }
    }

    private static let scenes: [Scene] = [
        Scene(name: "statique + interface") { c, p, _ in background(c, p, x: 300); hud(c) },
        Scene(name: "caméra 13 px/image + interface") { c, p, t in background(c, p, x: 100 + 13 * t); hud(c) },
        Scene(name: "caméra rapide 61 px/image + interface") { c, p, t in background(c, p, x: 50 + 61 * t); hud(c) },
        Scene(name: "personnage devant caméra mobile") { c, p, t in
            background(c, p, x: 100 + 17 * t)
            object(c, p, x: 500 + 9 * t, y: 250, size: 520)
            object(c, p, x: 1500 - 31 * t, y: 120, size: 260)
            hud(c)
        },
        Scene(name: "objets très rapides (45 px/image)") { c, p, t in
            background(c, p, x: 300)
            object(c, p, x: 40 + 45 * t, y: 420, size: 300)
            object(c, p, x: 1700 - 52 * t, y: 150, size: 180)
        },
        Scene(name: "zoom + rotation") { c, p, t in background(c, p, x: 400, y: 40, zoom: 1.15 + 0.012 * t, angle: 0.006 * t); hud(c) },
        Scene(name: "particules (500)") { c, p, t in background(c, p, x: 200 + 6 * t); particles(c, t); hud(c) },
        Scene(name: "demi-tours de caméra") { c, p, t in background(c, p, x: 500 + 160 * sin(t * 0.8)); hud(c) },
        Scene(name: "changements de scène") { c, p, t in
            // The change happens on a game frame: the picture before it is still the old scene.
            let cut = floor(t / 4)
            background(c, p, x: cut.truncatingRemainder(dividingBy: 2) * 1100 + 14 * (t - cut * 4))
            hud(c)
        },
        Scene(name: "×4 : personnage devant caméra mobile", multiplier: 4) { c, p, t in
            background(c, p, x: 100 + 17 * t)
            object(c, p, x: 500 + 9 * t, y: 250, size: 520)
            object(c, p, x: 1500 - 31 * t, y: 120, size: 260)
            hud(c)
        },
    ]

    private static func picture(_ s: Scene, _ photo: CGImage, _ t: Double) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        // Drawn twice as large, then reduced: the picture is equally sharp at whole and fractional positions, like a
        // game's. Drawn at its final size, only the frames at whole positions would be sharp.
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let big = CGContext(data: nil, width: 2 * w, height: 2 * h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info),
              let c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space, bitmapInfo: info) else { return nil }
        big.interpolationQuality = .low
        big.scaleBy(x: 2, y: 2)
        s.draw(big, photo, t)
        guard let drawn = big.makeImage() else { return nil }
        c.interpolationQuality = .low   // exact 2:1: the mean of 2×2 pixels
        c.draw(drawn, in: CGRect(x: 0, y: 0, width: w, height: h))
        for (k, v) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                       (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                       (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
            CVBufferSetAttachment(pb, k, v, .shouldPropagate)
        }
        return pb
    }

    private static func save(_ pb: CVPixelBuffer, _ path: String) {
        let image = CIImage(cvPixelBuffer: pb)
        try? CIContext().writePNGRepresentation(of: image, to: URL(fileURLWithPath: path), format: .RGBA8,
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    // MARK: Measurement

    struct Score { var psnr = 0.0, ssim = 0.0, worst = 0.0, detail = 0.0 }

    static func score(_ a: [Float], _ b: [Float]) -> Score {
        var s = Score()
        s.psnr = min(60, VideoQualityBenchmarkTests.psnr(a, b))
        let c1 = pow(0.01 * 255.0, 2), c2 = pow(0.03 * 255.0, 2)
        var tiles: [Double] = []
        tiles.reserveCapacity(w * h / 64)
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            for ty in 0..<(h / 8) { for tx in 0..<(w / 8) {
                var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                for j in 0..<8 { let row = (ty * 8 + j) * w + tx * 8
                    for i in 0..<8 {
                        let va = Double(pa[row + i]), vb = Double(pb[row + i])
                        sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb
                    } }
                let ma = sa / 64, mb = sb / 64
                let va = (saa - 64 * ma * ma) / 63, vb = (sbb - 64 * mb * mb) / 63, cov = (sab - 64 * ma * mb) / 63
                tiles.append(((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2)))
            } }
            var ga = 0.0, gb = 0.0
            for y in 0..<(h - 1) { for x in 0..<(w - 1) {
                let i = y * w + x
                let dxa = pa[i + 1] - pa[i], dya = pa[i + w] - pa[i], dxb = pb[i + 1] - pb[i], dyb = pb[i + w] - pb[i]
                ga += Double(dxa * dxa + dya * dya); gb += Double(dxb * dxb + dyb * dyb)
            } }
            s.detail = ga / max(gb, 1)
        } }
        s.ssim = tiles.reduce(0, +) / Double(tiles.count)
        tiles.sort()
        let n = tiles.count / 20
        s.worst = tiles[0..<n].reduce(0, +) / Double(n)
        return s
    }

    func testScenes() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        guard let strip = VideoQualityBenchmarkTests.loadReferenceStrip(width: 4200, height: 1440),
              let provider = CGDataProvider(data: Data(strip.data) as CFData),
              let source = CGImage(width: strip.width, height: strip.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: strip.width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let enlarge = CGContext(data: nil, width: 6300, height: 2160, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: source.bitmapInfo.rawValue)
        else { throw XCTSkip("no reference image") }
        enlarge.interpolationQuality = .high
        enlarge.draw(source, in: CGRect(x: 0, y: 0, width: 6300, height: 2160))
        let photo = try XCTUnwrap(enlarge.makeImage())
        let modes = env["DS_BENCH_MODES"]?.split(separator: ",").map(String.init) ?? ["repeat", "flow", "apple"]
        let frames = 14, first = 5
        var means: [String: (Score, Double)] = [:]

        for scene in Self.scenes where env["DS_BENCH_SCENARIO"].map({ scene.name.contains($0) }) ?? true {
            let n = scene.multiplier
            let decoded = try VideoQualityBenchmarkTests.encodeDecode(frames: frames, srcW: Self.w, srcH: Self.h, bitrate: 20_000_000) {
                Self.picture(scene, photo, Double($0))
            }
            guard decoded.count == frames else { log("\(scene.name) : \(decoded.count) images décodées"); continue }
            let pairs = Array(first..<(frames - 1))
            var truth: [[[Float]]] = Array(repeating: [], count: pairs.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: pairs.count) { i in
                let t = (1..<n).map { FrameGenerationBenchmarkTests.luma(Self.picture(scene, photo, Double(pairs[i]) + Double($0) / Double(n))!) }
                lock.lock(); truth[i] = t; lock.unlock()
            }
            log("— \(scene.name)")
            for mode in modes {
                var outputs: [[CVPixelBuffer]] = []
                var times: [Double] = []
                if mode == "repeat" {
                    outputs = pairs.map { k in Array(repeating: decoded[k], count: n - 1) }
                } else {
                    var gen: FrameGenerator?
                    if mode == "flow" { gen = MetalOpticalFlowFrameGenerator(width: Self.w, height: Self.h, count: n - 1) }
                    else if #available(macOS 26.0, *) { gen = AppleLowLatencyFrameGenerator(width: Self.w, height: Self.h, count: n - 1) }
                    guard let gen else { log("  \(mode) : indisponible"); continue }
                    for k in 0..<(frames - 1) {
                        let sem = DispatchSemaphore(value: 0)
                        var result: [CVPixelBuffer]?
                        let t0 = CACurrentMediaTime()
                        gen.generate(previous: decoded[k], current: decoded[k + 1], count: n - 1) { result = $0; sem.signal() }
                        _ = sem.wait(timeout: .now() + 2)
                        if k >= 3 { times.append((CACurrentMediaTime() - t0) * 1000) }
                        if k >= first { outputs.append(result ?? []) }
                    }
                }
                if let dir = env["DS_SNAPSHOT_DIR"], let made = outputs[2].first {
                    Self.save(made, "\(dir)/\(scene.name.prefix(12))-\(mode).png")
                    Self.save(Self.picture(scene, photo, Double(pairs[2]) + 1 / Double(n))!, "\(dir)/\(scene.name.prefix(12))-vrai.png")
                }
                var scores: [Score] = []
                DispatchQueue.concurrentPerform(iterations: pairs.count) { i in
                    for (j, pb) in outputs[i].enumerated() {
                        let s = Self.score(FrameGenerationBenchmarkTests.luma(pb), truth[i][j])
                        lock.lock(); scores.append(s); lock.unlock()
                    }
                }
                guard !scores.isEmpty else { log("  \(mode) : aucune image"); continue }
                let c = Double(scores.count)
                let m = Score(psnr: scores.map(\.psnr).reduce(0, +) / c, ssim: scores.map(\.ssim).reduce(0, +) / c,
                              worst: scores.map(\.worst).reduce(0, +) / c, detail: scores.map(\.detail).reduce(0, +) / c)
                let ms = times.isEmpty ? 0 : times.sorted()[times.count / 2]
                log(String(format: "  %@ : PSNR %.2f dB • SSIM %.4f • pires tuiles %.4f • détail %.0f %%%@", mode, m.psnr, m.ssim, m.worst, m.detail * 100,
                           ms > 0 ? String(format: " • %.2f ms", ms) : ""))
                var acc = means[mode] ?? (Score(), 0)
                acc.0.psnr += m.psnr; acc.0.ssim += m.ssim; acc.0.worst += m.worst; acc.0.detail += m.detail; acc.1 += 1
                means[mode] = acc
            }
        }
        for mode in modes { if let (s, c) = means[mode] {
            log(String(format: "MOYENNE %@ : PSNR %.2f dB • SSIM %.4f • pires tuiles %.4f • détail %.0f %%", mode, s.psnr / c, s.ssim / c, s.worst / c, s.detail / c * 100))
        } }
    }
}

import XCTest
import CoreVideo
import Metal
@testable import DualStream

/// Offline bench (DS_BENCH=1): quality of Motion Predict against the frame it stands for.
///
/// A 30 FPS game shown at 60 Hz, real-time HEVC encoded and decoded to NV12 like the app receives it. For
/// each pair of game frames (k, k+1):
/// - no generation shows frame k+1 again at k+1.5 (repeat),
/// - interpolation (Motion Flow) shows the frame for k+0.5, after frame k+1 has arrived (half a frame late),
/// - prediction shows its guess of k+1.5 right after frame k+1, without waiting.
/// Each is compared with the true picture for its own instant (PSNR / SSIM on luma).
final class MotionPredictBenchmarkTests: XCTestCase {
    private func log(_ s: String) {
        print("PREDBENCH " + s)
        if let path = ProcessInfo.processInfo.environment["DS_BENCH_OUT"] {
            let line = (s + "\n").data(using: .utf8)!
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line); h.closeFile() }
            else { FileManager.default.createFile(atPath: path, contents: line) }
        }
    }

    private struct Scenario { let name: String; let position: (Double) -> Double }

    func testPredictionQuality() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        guard let strip = VideoQualityBenchmarkTests.loadReferenceStrip(width: 4200, height: 1440) else { throw XCTSkip("no reference image") }
        let w = 1920, h = 1080, refW = 2560, refH = 1440
        let frames = 36
        // Camera position (pixels of the 2560-wide reference) at game frame t (30 FPS).
        let scenarios = [
            Scenario(name: "panoramique régulier (12 px/image)") { 40 + 12 * $0 },
            Scenario(name: "panoramique rapide (40 px/image)") { 40 + 40 * $0 },
            Scenario(name: "vitesse variable (accélérations)") { 40 + 18 * $0 + 60 * sin($0 * 0.6) },
            Scenario(name: "demi-tours (va-et-vient)") { 400 + 220 * sin($0 * 0.9) },
            Scenario(name: "changements de scène (toutes les 8 images)") { t in
                let cut = floor(t / 8)
                return 40 + cut.truncatingRemainder(dividingBy: 2) * 1300 + 12 * (t - cut * 8)
            },
        ]
        let levels: [FramePredictionLevel?] = [.p50, .p70, .p80, .p90, .p100, .adaptive, nil]   // nil: 100 % without safeguard
        let env = ProcessInfo.processInfo.environment
        let onlyScenario = env["DS_BENCH_SCENARIO"]
        let onlyLevels = env["DS_BENCH_LEVELS"]?.split(separator: ",").map(String.init)

        for sc in scenarios where onlyScenario.map({ sc.name.contains($0) }) ?? true {
            let offsets = (0..<frames).map { Int(sc.position(Double($0)).rounded()) }
            let decoded = try VideoQualityBenchmarkTests.encodeDecodeSequence(strip: strip, refW: refW, refH: refH, srcW: w, srcH: h,
                                                                              frames: frames, step: 0, bitrate: 16_000_000, offsets: offsets)
            guard decoded.count == frames else { log("\(sc.name): \(decoded.count) images décodées"); continue }
            func truth(_ t: Double) -> [Float] {
                FrameGenerationBenchmarkTests.luma(VideoQualityBenchmarkTests.bgraBuffer(from: strip, offsetX: Int(sc.position(t).rounded()),
                                                                                         refW: refW, refH: refH, outW: w, outH: h)!)
            }
            let range = 6..<(frames - 1)   // encoder start-up skipped
            let truthAfter = Dictionary(uniqueKeysWithValues: range.map { ($0, truth(Double($0) + 1.5)) })
            let truthBetween = Dictionary(uniqueKeysWithValues: range.map { ($0, truth(Double($0) + 0.5)) })
            let lumaDecoded = decoded.map(FrameGenerationBenchmarkTests.luma)
            log("— \(sc.name)")

            func report(_ name: String, _ outputs: [Int: [Float]], _ reference: [Int: [Float]], extra: String = "") {
                var p = 0.0, s = 0.0, n = 0.0
                for k in range {
                    guard let y = outputs[k], let ref = reference[k], y.count == w * h else { continue }
                    p += VideoQualityBenchmarkTests.psnr(y, ref)
                    s += VideoQualityBenchmarkTests.ssim(y, ref, width: w, height: h)
                    n += 1
                }
                guard n > 0 else { log("  \(name): aucune image"); return }
                log(String(format: "  %@ : PSNR-Y %.2f dB • SSIM-Y %.4f%@", name, p / n, s / n, extra))
            }

            var repeatOut: [Int: [Float]] = [:]
            for k in range { repeatOut[k] = lumaDecoded[k + 1] }
            report("Sans génération (image répétée)", repeatOut, truthAfter)

            // Classic interpolation: compared with the in-between instant it stands for.
            if let gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: 1) {
                var out: [Int: [Float]] = [:]
                var times: [Double] = []
                for k in 0..<(frames - 1) {
                    let (r, dt) = run(gen, decoded[k], decoded[k + 1])
                    if k >= 3 { times.append(dt) }
                    if range.contains(k), let f = r { out[k] = FrameGenerationBenchmarkTests.luma(f) }
                }
                report("Interpolation classique (0 %, +½ image de latence)", out, truthBetween,
                       extra: String(format: " • %.2f ms", times.sorted()[times.count / 2]))
            }

            for level in levels where onlyLevels.map({ $0.contains(level?.rawValue ?? "raw") }) ?? true {
                guard let gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: 1, predictive: true) else { continue }
                var controller = PredictionController(level: level ?? .p100)
                let lock = NSLock()
                gen.onPredictionError = { p, r in lock.lock(); controller.record(predictionError: p, repeatError: r); lock.unlock() }
                var out: [Int: [Float]] = [:]
                var times: [Double] = []
                var shown = 0, withheld = 0
                var strengths: [Double] = []
                for k in 0..<(frames - 1) {
                    lock.lock(); var strength = controller.strength; var show = controller.shouldShow; lock.unlock()
                    if level == nil { strength = 1; show = true }
                    gen.predictionStrength = Float(strength)
                    gen.emitFrames = show
                    let (r, dt) = run(gen, decoded[k], decoded[k + 1])
                    if k >= 3 { times.append(dt) }
                    guard range.contains(k) else { continue }
                    lock.lock(); let cut = controller.lastPairWasCut && level != nil; controller.lastPairWasCut = false; lock.unlock()
                    if show, !cut, let f = r { out[k] = FrameGenerationBenchmarkTests.luma(f); shown += 1; strengths.append(strength) }
                    else { out[k] = lumaDecoded[k + 1]; withheld += 1 }   // what the presenter shows instead
                }
                let mean = strengths.isEmpty ? 0 : strengths.reduce(0, +) / Double(strengths.count)
                lock.lock(); let ratio = controller.emaRatio; lock.unlock()
                report("Prédiction \(level?.label ?? "100 % sans garde-fou")", out, truthAfter,
                       extra: String(format: " • %.2f ms • force moy. %.0f %% • prédites %d / retenues %d • erreur/répétition %.2f",
                                     times.sorted()[times.count / 2], mean * 100, shown, withheld, ratio))
            }
        }
    }

    private func run(_ gen: MetalOpticalFlowFrameGenerator, _ a: CVPixelBuffer, _ b: CVPixelBuffer) -> (CVPixelBuffer?, Double) {
        let sem = DispatchSemaphore(value: 0)
        var result: [CVPixelBuffer]?
        let t0 = CACurrentMediaTime()
        gen.generate(previous: a, current: b, count: 1) { result = $0; sem.signal() }
        _ = sem.wait(timeout: .now() + 2)
        return (result?.first, (CACurrentMediaTime() - t0) * 1000)
    }
}

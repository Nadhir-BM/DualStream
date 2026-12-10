import XCTest
import CoreVideo
import Metal
@testable import DualStream

/// DualStream Motion Predict (beta): accuracy control, jitter-buffer insertion, and the GPU accuracy signal.
final class MotionPredictTests: XCTestCase {

    // MARK: PredictionController

    func testAdaptiveFollowsTheMeasuredAccuracy() {
        var c = PredictionController(level: .adaptive)
        // Steady pan: prediction error a third of the repeat error.
        for _ in 0..<20 { c.record(predictionError: 0.01, repeatError: 0.03) }
        XCTAssertEqual(c.strength, 1, accuracy: 1e-9)
        // Erratic motion: prediction no better than repeating.
        c.record(predictionError: 0.03, repeatError: 0.03)
        c.record(predictionError: 0.03, repeatError: 0.03)
        XCTAssertLessThan(c.strength, 0.7, "comes down within two frames")
        for _ in 0..<10 { c.record(predictionError: 0.035, repeatError: 0.03) }
        XCTAssertFalse(c.shouldShow, "wrong predictions are not shown")
        // Steady again: back up, gently (0.1 per frame).
        for _ in 0..<5 { c.record(predictionError: 0.008, repeatError: 0.03) }
        XCTAssertTrue(c.shouldShow)
        XCTAssertLessThan(c.strength, 1)
        for _ in 0..<20 { c.record(predictionError: 0.008, repeatError: 0.03) }
        XCTAssertEqual(c.strength, 1, accuracy: 1e-9)
    }

    func testFixedLevelsAreCeilingsAndStillStopWhenWrong() {
        var c = PredictionController(level: .p70)
        for _ in 0..<20 { c.record(predictionError: 0.005, repeatError: 0.03) }
        XCTAssertEqual(c.strength, 0.7, accuracy: 1e-9, "never above the chosen level")
        for _ in 0..<10 { c.record(predictionError: 0.04, repeatError: 0.03) }
        XCTAssertFalse(c.shouldShow, "even a fixed level stops when predictions are worse than repeating")
    }

    func testSceneChangeDropsOnlyThePairAcrossIt() {
        var c = PredictionController(level: .p100)
        for _ in 0..<20 { c.record(predictionError: 0.005, repeatError: 0.03) }
        XCTAssertTrue(c.shouldShow)
        c.record(predictionError: 0.3, repeatError: 0.25)
        XCTAssertTrue(c.lastPairWasCut, "the frames predicted across the cut are dropped")
        XCTAssertEqual(c.strength, 1, accuracy: 1e-9, "a cut is not a wrong prediction")
        // Next measurement used the motion across the cut: ignored, whatever it says.
        c.record(predictionError: 0.2, repeatError: 0.03)
        XCTAssertFalse(c.lastPairWasCut)
        XCTAssertEqual(c.strength, 1, accuracy: 1e-9)
        XCTAssertEqual(c.withheld, 1)
    }

    func testStillPictureTeachesNothing() {
        var c = PredictionController(level: .adaptive)
        for _ in 0..<20 { c.record(predictionError: 0.008, repeatError: 0.03) }
        let ratio = c.emaRatio
        for _ in 0..<20 { c.record(predictionError: 0.001, repeatError: 0.0005) }
        XCTAssertEqual(c.emaRatio, ratio, accuracy: 1e-12)
    }

    func testPredictionDoesNotRaiseTheMultiplierCapInLowLatency() {
        var f = FrameEnhancementSettings()
        f.frameGeneration = .motionPredict
        f.lowLatency = true
        XCTAssertEqual(f.frameMultiplier(streamFPS: 30, screenMaxFPS: 120), 4, "predicted frames add no wait: ×4 kept")
        f.predictionLevel = .interpolation
        XCTAssertEqual(f.generationEngine, .motionFlow)
        XCTAssertFalse(f.predicts)
        XCTAssertEqual(f.frameMultiplier(streamFPS: 30, screenMaxFPS: 120), 2, "0 % is interpolation: low-latency cap")
    }

    // MARK: Jitter buffer

    func testPredictedFramesFollowTheGameFrameAndNeverReplaceANewerOne() {
        var pacer = FramePacer<Int>(nominalInterval: 1.0 / 30)
        pacer.leadTime = 0.01
        let (prev, cur) = pacer.slot(forArrival: 1.0, slots: 1)
        pacer.enqueue([100], previous: prev, current: cur, now: 1.0)
        let step = 1.0 / 60
        XCTAssertEqual(pacer.insertPredicted([101], after: cur, step: step, now: 1.001), 1)
        XCTAssertEqual(pacer.select(target: cur + pacer.delay), 100, "the game frame first, on time")
        XCTAssertEqual(pacer.select(target: cur + pacer.delay + step + 0.002), 101, "then the predicted one")

        // A prediction that comes after the next game frame arrived is dropped.
        let (p2, c2) = pacer.slot(forArrival: 1.0 + 1.0 / 30, slots: 1)
        pacer.enqueue([200], previous: p2, current: c2, now: 1.0 + 1.0 / 30)
        let (p3, c3) = pacer.slot(forArrival: 1.0 + 2.0 / 30, slots: 1)
        pacer.enqueue([300], previous: p3, current: c3, now: 1.0 + 2.0 / 30)
        XCTAssertEqual(pacer.insertPredicted([201], after: c2, step: step, now: 1.0 + 2.0 / 30), 0)

        // A prediction too late for its own refresh is dropped too.
        XCTAssertEqual(pacer.insertPredicted([301], after: c3, step: step, now: c3 + pacer.delay + step), 0)
    }

    // MARK: GPU accuracy signal

    /// The Motion Flow / Motion Predict shaders compile (a compile error would silently disable both engines).
    func testShadersCompile() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no GPU") }
        XCTAssertNoThrow(try device.makeLibrary(source: MetalOpticalFlowFrameGenerator.shaderSource, options: nil))
        XCTAssertNotNil(MetalOpticalFlowFrameGenerator(width: 640, height: 360, count: 1))
        XCTAssertNotNil(MetalOpticalFlowFrameGenerator(width: 640, height: 360, count: 3, predictive: true))
    }

    /// A steady pan: prediction beats repeating the frame by far. Unrelated frames: it does not.
    func testAccuracySignalOnRealFrames() throws {
        guard MTLCreateSystemDefaultDevice() != nil,
              let strip = VideoQualityBenchmarkTests.loadReferenceStrip(width: 1600, height: 360) else { throw XCTSkip("no GPU or reference image") }
        let w = 640, h = 360
        func frame(_ x: Int) -> CVPixelBuffer {
            VideoQualityBenchmarkTests.bgraBuffer(from: strip, offsetX: x, refW: w, refH: h, outW: w, outH: h)!
        }
        guard let gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: 1, predictive: true) else { throw XCTSkip("no generator") }
        let lock = NSLock()
        var ratios: [Double] = []
        gen.onPredictionError = { p, r in lock.lock(); ratios.append(p / max(r, 1e-6)); lock.unlock() }
        func run(_ offsets: [Int]) -> [Double] {
            lock.lock(); ratios.removeAll(); lock.unlock()
            let frames = offsets.map(frame)
            for k in 1..<frames.count {
                let sem = DispatchSemaphore(value: 0)
                var out: [CVPixelBuffer]?
                gen.generate(previous: frames[k - 1], current: frames[k], count: 1) { out = $0; sem.signal() }
                XCTAssertEqual(sem.wait(timeout: .now() + 2), .success)
                XCTAssertEqual(out?.count, 1)
            }
            lock.lock(); defer { lock.unlock() }
            return ratios
        }
        let pan = run((0..<8).map { $0 * 10 })
        XCTAssertGreaterThanOrEqual(pan.count, 5)
        XCTAssertLessThan(pan.dropFirst().max() ?? 1, 0.5, "steady pan: \(pan)")
        let erratic = run([0, 300, 40, 520, 90, 700, 10, 420])
        XCTAssertGreaterThan(erratic.dropFirst().min() ?? 0, 0.8, "jumps: \(erratic)")
    }
}

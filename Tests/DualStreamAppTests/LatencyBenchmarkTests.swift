import XCTest
import AppKit
import CoreVideo
import Metal
import QuartzCore
@testable import DualStream

/// Latency benchmarks (DS_BENCH=1). They measure the software pipeline on this Mac: no console, no network.
///
/// - `testGeneratorTiming`: time to create the in-between frames of one decoded frame (wall clock, call →
///   completion), per engine, resolution and multiplier.
/// - `testLivePresenterLatency`: real HEVC-decoded frames are submitted to the real `MetalVideoPresenter`
///   drawing into a real window (display link, vsync), at the console's frame rate. Measured per decoded
///   frame: submit → `presentedTime` reported by Core Animation (the moment the frame reaches the display).
///   That is "decoded → on screen"; network, decode and the panel's own response time are not part of it.
final class LatencyBenchmarkTests: XCTestCase {
    private func log(_ s: String) {
        print("LATBENCH " + s)
        if let path = ProcessInfo.processInfo.environment["DS_BENCH_OUT"] {
            let line = (s + "\n").data(using: .utf8)!
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line); h.closeFile() }
            else { FileManager.default.createFile(atPath: path, contents: line) }
        }
    }

    static func percentile(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
    }

    private static var cachedFrames: [String: [CVPixelBuffer]] = [:]

    /// Real-time HEVC encode + hardware decode of a panning game-like picture (NV12, like the console stream).
    static func decodedFrames(width: Int, height: Int, count: Int = 40) throws -> [CVPixelBuffer] {
        let key = "\(width)x\(height)"
        if let f = cachedFrames[key] { return f }
        let refW = max(2560, width), refH = max(1440, height)
        guard let strip = VideoQualityBenchmarkTests.loadReferenceStrip(width: refW + count * 12 + 64, height: refH) else {
            throw XCTSkip("no reference image")
        }
        let frames = try VideoQualityBenchmarkTests.encodeDecodeSequence(strip: strip, refW: refW, refH: refH, srcW: width, srcH: height,
                                                                         frames: count, step: 12, bitrate: 30_000_000)
        guard frames.count >= 20 else { throw XCTSkip("encoder produced too few frames") }
        cachedFrames[key] = frames
        return frames
    }

    // MARK: Generation time

    func testGeneratorTiming() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        let cases: [(Int, Int, Int)] = [(1920, 1080, 1), (1920, 1080, 3), (3840, 2160, 1)]
        for (w, h, count) in cases {
            let frames = try Self.decodedFrames(width: w, height: h)
            for mode in [FrameGenerationMode.motionFlow, .motionPredict, .appleLowLatency] where mode.isAvailableOnThisMac {
                let gen: FrameGenerator?
                switch mode {
                case .motionFlow: gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: count)
                case .motionPredict: gen = MetalOpticalFlowFrameGenerator(width: w, height: h, count: count, predictive: true)
                case .appleLowLatency:
                    if #available(macOS 26.0, *) { gen = AppleLowLatencyFrameGenerator(width: w, height: h, count: count) } else { gen = nil }
                case .off: gen = nil
                }
                guard let gen else { log("\(mode.rawValue) \(w)x\(h) ×\(count + 1): indisponible"); continue }
                var times: [Double] = []
                for k in 0..<90 {
                    let a = frames[k % (frames.count - 1)], b = frames[k % (frames.count - 1) + 1]
                    let sem = DispatchSemaphore(value: 0)
                    let t0 = CACurrentMediaTime()
                    gen.generate(previous: a, current: b, count: count) { _ in sem.signal() }
                    _ = sem.wait(timeout: .now() + 2)
                    if k >= 10 { times.append((CACurrentMediaTime() - t0) * 1000) }
                    // Frames arrive every 16.7 ms: the GPU is not hammered back to back.
                    Thread.sleep(forTimeInterval: 0.0167)
                }
                log(String(format: "GEN %@ %dx%d ×%d: médiane %.2f ms • p95 %.2f • p99 %.2f • max %.2f",
                           mode.rawValue, w, h, count + 1, Self.percentile(times, 0.5), Self.percentile(times, 0.95),
                           Self.percentile(times, 0.99), times.max() ?? 0))
            }
        }
    }

    // MARK: Live presentation

    struct LiveResult {
        var mean = 0.0, p50 = 0.0, p95 = 0.0, p99 = 0.0, tail = 0.0
        var samples = 0
        var diag = PresenterDiagnostics()
        var expectedSourceFrames = 0
        var visible = true
        var active = true
    }

    /// Streams `seconds` of frames at `fps` into a real window and measures submit → on screen per decoded frame.
    @MainActor
    static func runLive(frames: [CVPixelBuffer], fps: Int, settings: FrameEnhancementSettings, seconds: Double,
                        jitterMs: Double = 0, warmup: Double = 2, fullScreen: Bool = false) -> LiveResult {
        // Like the app: a regular, active app with a titled key window (or a window covering the screen).
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        let screen = NSScreen.main!
        let scale = screen.backingScaleFactor
        let rect = fullScreen ? screen.frame : NSRect(x: 40, y: 40, width: CGFloat(w) / scale / 1.25, height: CGFloat(h) / scale / 1.25)
        let window = NSWindow(contentRect: rect, styleMask: fullScreen ? [.borderless] : [.titled, .resizable],
                              backing: .buffered, defer: false)
        // Floating: stays visible (not occluded) even when another app is in front during the measurement.
        window.level = fullScreen ? .mainMenu + 1 : .floating
        // Shown on the current Space, even when another app is in full screen there.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = VideoContainerNSView(frame: NSRect(origin: .zero, size: rect.size))
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let presenter = MetalVideoPresenter()!
        presenter.streamFPS = fps
        presenter.configure(settings)
        presenter.reset()

        let lock = NSLock()
        var latencies: [Double] = []
        let measureFrom = CACurrentMediaTime() + warmup
        presenter.onSourcePresented = { received, presented in
            guard received >= measureFrom else { return }
            lock.lock(); latencies.append((presented - received) * 1000); lock.unlock()
        }
        view.setPresenter(presenter, displayMode: .fit)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        // An occluded window is not presented at all: wait (up to 10 s) until it is really on screen.
        let visibleBy = Date().addingTimeInterval(10)
        while !window.occlusionState.contains(.visible) && Date() < visibleBy {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }

        // Feeder: one decoded frame every 1/fps (optionally with arrival jitter), like the decode queue.
        let done = DispatchSemaphore(value: 0)
        var submittedAfterWarmup = 0
        let feeder = Thread {
            var state: UInt64 = 12345
            func rnd() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
            let interval = 1.0 / Double(fps)
            let start = CACurrentMediaTime() + 0.05
            var i = 0
            while true {
                let due = start + Double(i) * interval + (jitterMs > 0 ? rnd() * jitterMs / 1000 : 0)
                if due > start + seconds { break }
                let wait = due - CACurrentMediaTime()
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                let now = CACurrentMediaTime()
                presenter.submit(frames[i % frames.count], slots: 1, receivedAt: now)
                if now >= measureFrom { submittedAfterWarmup += 1 }
                i += 1
            }
            done.signal()
        }
        feeder.qualityOfService = .userInteractive
        feeder.start()
        let trace = ProcessInfo.processInfo.environment["DS_BENCH_TRACE"] != nil
        var nextTrace = CACurrentMediaTime() + 1
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if trace, CACurrentMediaTime() >= nextTrace {
                nextTrace += 1
                let d = presenter.diagnostics
                lock.lock(); let recent = latencies.suffix(30); lock.unlock()
                print(String(format: "LATTRACE affichées %.0f/s • abandonnées %d • présentation %.1f • file %.1f • visé +%d • latence récente %.1f",
                             d.sourcePresentedFPS, d.droppedFrames, d.presentMs, d.queueMs, d.presentOffset,
                             recent.isEmpty ? .nan : recent.reduce(0, +) / Double(recent.count)))
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let visible = window.occlusionState.contains(.visible)
        let active = NSApplication.shared.isActive
        let diag = presenter.diagnostics
        view.setPresenter(nil, displayMode: .fit)
        presenter.releaseGPUResources()
        window.orderOut(nil)

        lock.lock(); let l = latencies; lock.unlock()
        var r = LiveResult()
        r.samples = l.count
        r.mean = l.isEmpty ? .nan : l.reduce(0, +) / Double(l.count)
        let half = l.suffix(l.count / 2)
        r.tail = half.isEmpty ? .nan : half.reduce(0, +) / Double(half.count)
        r.p50 = percentile(l, 0.5); r.p95 = percentile(l, 0.95); r.p99 = percentile(l, 0.99)
        r.diag = diag
        r.expectedSourceFrames = submittedAfterWarmup
        r.visible = visible
        r.active = active
        return r
    }

    @MainActor
    func testLivePresenterLatency() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] == "1" else { throw XCTSkip("set DS_BENCH=1 to run the benchmark") }
        let frames = try Self.decodedFrames(width: 1920, height: 1080)
        let hz = NSScreen.main?.maximumFramesPerSecond ?? 60
        log("Écran : \(hz) Hz • source 1920×1080 HEVC décodé (NV12)")
        let env = ProcessInfo.processInfo.environment
        let seconds = Double(env["DS_BENCH_SECONDS"] ?? "") ?? 10
        let jitter = Double(env["DS_BENCH_JITTER_MS"] ?? "") ?? 0
        let full = env["DS_BENCH_FULL"] == "1"
        // "legacy" = former CAMetalDisplayLink clock, "new" = late latch, "both" = A/B one after the other.
        let clocks: [Bool] = env["DS_BENCH_CLOCK"] == "legacy" ? [true] : ["new", "macos13"].contains(env["DS_BENCH_CLOCK"] ?? "") ? [false] : [true, false]
        log("Fenêtre : \(full ? "plein écran" : "fenêtrée") • gigue d'arrivée \(jitter) ms • \(Int(seconds)) s par mesure")

        var configs: [(String, Int, FrameEnhancementSettings)] = []
        for fps in [30, 60] {
            for low in [false, true] {
                let variants: [(FrameGenerationMode, FramePredictionLevel?)] = [(.off, nil), (.motionFlow, nil), (.appleLowLatency, nil),
                    (.motionPredict, .p50), (.motionPredict, .p70), (.motionPredict, .p80), (.motionPredict, .adaptive)]
                for (mode, level) in variants where mode.isAvailableOnThisMac {
                    if fps == 60 && mode != .off && hz <= 60 { continue }   // ×1 on this screen: generation never runs
                    var s = FrameEnhancementSettings()
                    s.frameGeneration = mode
                    if let level { s.predictionLevel = level }
                    s.lowLatency = low
                    s.strongPacing = !low
                    let name = mode.rawValue + (level.map { " " + $0.rawValue } ?? "")
                    configs.append(("\(fps) FPS • \(low ? "faible latence" : "fluidité") • FG \(name)", fps, s))
                }
            }
        }
        if let only = ProcessInfo.processInfo.environment["DS_BENCH_ONLY"] {
            configs = configs.filter { $0.0.contains(only) }
        }
        // "macos13" = CoreVideo clock used when CADisplayLink does not exist.
        MetalVideoPresenter.useCoreVideoClock = env["DS_BENCH_CLOCK"] == "macos13"
        defer { MetalVideoPresenter.useCoreVideoClock = false }
        defer { MetalVideoPresenter.useLegacyDisplayLink = false }
        let leads: [Double?] = (env["DS_BENCH_LEADS"] ?? "").split(separator: ",").compactMap { Double($0) }.map { $0 / 1000 }
        defer { MetalVideoPresenter.forcedLead = nil }
        for (baseName, fps, s) in configs { for legacy in clocks { for lead in (legacy || leads.isEmpty ? [nil] : leads) {
            MetalVideoPresenter.useLegacyDisplayLink = legacy
            MetalVideoPresenter.forcedLead = lead
            let name = baseName + (legacy ? " • ancienne horloge" : " • late latch") + (lead.map { String(format: " (avance fixe %.0f ms)", $0 * 1000) } ?? "")
            let r = Self.runLive(frames: frames, fps: fps, settings: s, seconds: seconds, jitterMs: jitter, fullScreen: full)
            let d = r.diag
            if !r.visible { log("(macOS signale la fenêtre comme masquée ; seules les images réellement présentées sont comptées)") }
            if !r.active { log("(app de test non active : une autre app est au premier plan)") }
            log(String(format: "%@ → moy %.1f ms (2e moitié %.1f) • p50 %.1f • p95 %.1f • p99 %.1f (n=%d/%d) | tampon %.1f • entrée %.1f • file %.1f • présentation %.1f • génération %.2f • GPU %.2f ms | affichées jeu %.0f + générées %.0f /s • abandonnées %d • générations tardives %d • avance de rendu %.1f ms • images en retard %d • rafraîchissement visé +%d • prédiction %.0f %% (erreur/répétition %.2f, retenues %d)",
                       name, r.mean, r.tail, r.p50, r.p95, r.p99, r.samples, r.expectedSourceFrames,
                       d.jitterBufferMs, d.intakeMs, d.queueMs, d.presentMs, d.generationMs, d.gpuMs,
                       d.sourcePresentedFPS, d.generatedFPS, d.droppedFrames, d.lateGenerations, d.presentLeadMs, d.latePictures, d.presentOffset, d.predictionStrength * 100, d.predictionErrorRatio, d.predictionsWithheld))
        } } }
    }
}

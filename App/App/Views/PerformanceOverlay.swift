import SwiftUI

/// Performance dashboard over the game, at the top right: names in the colour of the interface, figures in white.
struct PerformanceOverlay: View {
    /// One figure and its small unit.
    struct Value: Equatable {
        let text: String
        var unit = ""

        init(_ text: String, _ unit: String = "") { self.text = text; self.unit = unit }

        /// "—" for what is not measured (yet): never a made-up zero.
        init(_ number: Double?, decimals: Int = 0, _ unit: String) {
            guard let number, number.isFinite else { self.init("—"); return }
            self.init(String(format: "%.\(decimals)f", locale: .current, number), unit)
        }
    }

    struct Row: Equatable, Identifiable {
        let label: String
        let values: [Value]
        var id: String { label }
    }

    let frameRows: [Row]
    /// nil: no graph.
    var frameTimeLog: FrameTimeLog?
    let systemRows: [Row]
    /// What explains a surprising figure (frame generation paused, resolution lowered…).
    var notes: [String] = []
    let accent: ArtRGB

    private static let width: CGFloat = 162

    /// The accents are made to sit behind white text; as text over a game they need more light, not another hue.
    static func readable(_ accent: ArtRGB) -> ArtRGB {
        let gain = 0.92 / max(accent.r, accent.g, accent.b, 0.01)
        return ArtRGB(r: accent.r * gain, g: accent.g * gain, b: accent.b * gain)
    }

    private var labelColor: Color { Self.readable(accent).color }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(frameRows) { row($0) }
            if let frameTimeLog { FrameTimeGraph(log: frameTimeLog, color: labelColor) }
            ForEach(systemRows) { row($0) }
            ForEach(notes, id: \.self) { note in
                Text(verbatim: note)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .frame(width: Self.width)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        // Plain colour instead of a live blur: blurring the video costs GPU time every frame.
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private func row(_ row: Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(verbatim: row.label)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 56, alignment: .leading)
            // Fixed columns: a figure that gains a digit does not move the others.
            ForEach(Array(row.values.enumerated()), id: \.offset) { _, value in
                HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                    Text(verbatim: value.text)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                    if !value.unit.isEmpty {
                        Text(verbatim: value.unit)
                            .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 53, alignment: .trailing)
            }
        }
        .shadow(color: .black.opacity(0.8), radius: 1, y: 0.5)
        .accessibilityElement(children: .combine)
    }
}

/// Time between the pictures on screen, drawn live: it reads the log itself 30 times a second, so that only this
/// small view is redrawn, not the whole window.
struct FrameTimeGraph: View {
    let log: FrameTimeLog
    let color: Color

    var body: some View {
        Curve(log: log, color: NSColor(color))
            .frame(height: 30)
            .overlay(alignment: .topLeading) {
                Text(verbatim: "Frametime")
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(color)
            }
        .padding(.vertical, 2)
        .accessibilityHidden(true)
    }

    /// Core Animation layers updated by the display link: SwiftUI timelines cost about a whole core here.
    private struct Curve: NSViewRepresentable {
        let log: FrameTimeLog
        let color: NSColor

        func makeNSView(context: Context) -> CurveView { CurveView(log: log) }
        func updateNSView(_ view: CurveView, context: Context) {
            view.log = log
            view.shape.strokeColor = color.cgColor
        }
        static func dismantleNSView(_ view: CurveView, coordinator: ()) { view.stop() }
    }

    final class CurveView: NSView {
        var log: FrameTimeLog
        let shape = CAShapeLayer()
        let figure = CATextLayer()
        private var figureChangedAt: CFTimeInterval = 0
        /// Stops the `CADisplayLink` (macOS 14) or the timer.
        private var stopClock: (() -> Void)?

        init(log: FrameTimeLog) {
            self.log = log
            super.init(frame: .zero)
            wantsLayer = true
            shape.fillColor = nil
            shape.lineWidth = 1
            shape.lineJoin = .round
            // No implicit animation: the curve must be where it is measured.
            shape.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeColor": NSNull(), "contentsScale": NSNull()]
            layer?.addSublayer(shape)
            figure.font = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)
            figure.fontSize = 8
            figure.foregroundColor = NSColor.white.cgColor
            figure.alignmentMode = .right
            figure.actions = ["contents": NSNull(), "string": NSNull(), "bounds": NSNull(), "position": NSNull(), "contentsScale": NSNull()]
            layer?.addSublayer(figure)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        /// Same orientation as SwiftUI: 0 at the top.
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            shape.contentsScale = window.backingScaleFactor
            figure.contentsScale = window.backingScaleFactor
            if #available(macOS 14.0, *) {
                let link = displayLink(target: self, selector: #selector(redraw))
                // The curve loses nothing at half the pace: every picture is in the log, whenever it is read.
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
                link.add(to: .main, forMode: .common)
                stopClock = { link.invalidate() }
            } else {
                let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.redraw() } }
                RunLoop.main.add(timer, forMode: .common)
                stopClock = { timer.invalidate() }
            }
        }

        /// The display link keeps the view alive until it is stopped.
        func stop() {
            stopClock?()
            stopClock = nil
        }

        @objc private func redraw() {
            let times = log.recent(), top: CGFloat = 10
            shape.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
            shape.path = FrameTimeGraph.line(times, in: shape.bounds.size).cgPath
            // Ten times a second: faster, the digits could not be read.
            let now = CACurrentMediaTime()
            guard now - figureChangedAt >= 0.1 else { return }
            figureChangedAt = now
            figure.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top)
            figure.string = times.last.map { String(format: "%.1f ms", locale: .current, $0) } ?? "—"
        }
    }

    /// The newest picture is at the right edge. Regular pictures draw a flat line at a third of the height; a stutter
    /// is a spike. The scale follows the median, which a spike does not move.
    static func line(_ times: [Double], in size: CGSize) -> Path {
        guard times.count > 1 else { return Path() }
        let top = max(1, times.sorted()[times.count / 2] * 3)
        let step = size.width / CGFloat(FrameTimeLog.graphSize - 1)
        return Path { path in
            path.addLines(times.enumerated().map { i, ms in
                CGPoint(x: size.width - step * CGFloat(times.count - 1 - i), y: size.height * (1 - CGFloat(min(ms / top, 1))))
            })
        }
    }
}

extension PerformanceOverlay {
    @MainActor
    init(_ app: AppState) {
        let video = app.videoStats, d = app.presenterDiagnostics, times = app.frameTimeReport
        let metal = app.usesEnhancedPresentation
        var frames = [Row(label: L("JEU"), values: [Value(video.fps, "FPS")])]
        if metal {
            frames += [
                Row(label: L("ÉCRAN"), values: [Value(d.presentedFPS, "FPS")]),
                Row(label: L("MOY."), values: [Value(times.averageFPS, "FPS")]),
                Row(label: L("1 %"), values: [Value(times.low1FPS, "FPS")]),
                Row(label: L("0,1 %"), values: [Value(times.low01FPS, "FPS")])
            ]
        }

        // Share of the whole Mac, like the GPU: the sampler counts in % of one core.
        let cpu = app.cpuPercent.map { Double($0) / Double(max(1, ProcessInfo.processInfo.activeProcessorCount)) }
        var gpuValues = [Value(app.gpuUtilizationPercent.map(Double.init), "%")]
        if metal { gpuValues.append(Value(d.processedGPUMs, decimals: 1, "ms")) }
        var picture: [Value] = video.height > 0 ? [Value("\(video.height)", "p")] : []
        if metal, d.renderHeight > 0, d.renderHeight != video.height { picture.append(Value("→\(d.renderHeight)", "p")) }

        frameRows = frames
        frameTimeLog = app.frameTimeLog
        systemRows = [
            Row(label: "GPU", values: gpuValues),
            Row(label: "CPU", values: [Value(cpu, "%"), Value(app.memoryFootprintMB, L("Mo"))]),
            Row(label: video.codecName, values: picture),
            Row(label: L("DÉCODAGE"), values: [Value(video.decodeTimeMs, decimals: 1, "ms")]),
            Row(label: L("LATENCE"), values: [Value(app.latencyReport[.total]?.mean, "ms")]),
            Row(label: L("RÉSEAU"), values: [Value(app.roundTripIfMeasured?.smoothedMs, "ms"), Value(app.streamBitrateMbps, decimals: 1, "Mb/s")]),
            Row(label: L("PERTE"), values: [Value(app.packetLossPercent, decimals: 1, "%")])
        ]
        notes = metal ? [app.settings.preferences.frameGeneration != .off ? app.generationStop : nil, app.outputStepDownNote].compactMap { $0 } : []
        accent = .appAccent
    }
}

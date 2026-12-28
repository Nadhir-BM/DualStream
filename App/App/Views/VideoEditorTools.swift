import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

// MARK: - Sound

/// The music and the voices of the preview: a second player, on the time of the copy.
@MainActor
final class EditorBand: ObservableObject {
    let player = AVPlayer()
    private var lines: [VideoEdit.BandLine] = []
    private var known: Shape?
    private var building: Task<Void, Never>?
    private var edit = VideoEdit(duration: 0)
    /// Where the copy is, when it is playing.
    private var isPlaying = false

    /// What needs other tracks; the rest is only a matter of loudness.
    private struct Shape: Equatable { let song: URL?, from: Double, voices: [VideoVoice], pieces: [TrimRange], speed: Double }

    func follow(_ edit: VideoEdit, at copyTime: @escaping () -> Double) {
        self.edit = edit
        let shape = Shape(song: edit.music?.url, from: edit.music?.from ?? 0, voices: edit.voices, pieces: edit.kept, speed: edit.speed)
        guard shape != known else {
            if !lines.isEmpty { player.currentItem?.audioMix = mix() }
            return
        }
        known = shape
        building?.cancel()
        guard edit.music != nil || !edit.voices.isEmpty else {
            lines = []
            player.replaceCurrentItem(with: nil)
            return
        }
        building = Task {
            // A slider or a handle being moved asks for many.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let movie = AVMutableComposition()
            guard let lines = try? await self.edit.addBand(to: movie), !Task.isCancelled else { return }
            self.lines = lines
            let item = AVPlayerItem(asset: movie)
            item.audioMix = mix()
            player.replaceCurrentItem(with: item)
            if isPlaying { play(at: copyTime()) }
        }
    }

    private func mix() -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = edit.bandMix(lines)
        return mix
    }

    func play(at seconds: Double) {
        isPlaying = true
        guard player.currentItem != nil else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60_000), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
    }

    /// The two players start each at its own pace, and the video jumps over what was removed.
    func keepUp(with seconds: Double) {
        guard isPlaying, player.timeControlStatus == .playing, abs(player.currentTime().seconds - seconds) > 0.15 else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60_000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pause() { isPlaying = false; player.pause() }

    func stop() { building?.cancel(); pause(); player.replaceCurrentItem(with: nil); known = nil; lines = [] }
}

/// Records what is said while the video plays. The files live as long as the page: the copy holds their sound.
@MainActor
final class VoiceRecorder: ObservableObject {
    enum Phase: Equatable { case idle, counting(Int), recording }
    @Published private(set) var phase = Phase.idle
    /// 0...1, the latest last.
    @Published private(set) var levels = [Double](repeating: 0, count: 24)
    @Published private(set) var seconds = 0.0
    private var recorder: AVAudioRecorder?
    private var meter: Task<Void, Never>?
    private lazy var folder = FileManager.default.temporaryDirectory.appendingPathComponent("DualStream-voix-\(UUID().uuidString)", isDirectory: true)
    private var hasFolder = false

    static func isAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// 3, 2, 1. False when it was stopped meanwhile.
    func count() async -> Bool {
        for n in [3, 2, 1] {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { phase = .counting(n) }
            try? await Task.sleep(nanoseconds: 750_000_000)
            if Task.isCancelled || phase != .counting(n) { return false }
        }
        return true
    }

    func start() throws {
        if !hasFolder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); hasFolder = true }
        let recorder = try AVAudioRecorder(url: folder.appendingPathComponent(UUID().uuidString + ".m4a"),
                                           settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
        recorder.isMeteringEnabled = true
        guard recorder.record() else { throw VideoEditor.Failure.unreadable }
        self.recorder = recorder
        withAnimation(.easeOut(duration: 0.2)) { phase = .recording }
        meter = Task {
            while !Task.isCancelled, let recorder = self.recorder {
                recorder.updateMeters()
                let level = pow(10, Double(recorder.averagePower(forChannel: 0)) / 40)
                withAnimation(.linear(duration: 0.06)) { levels = levels.dropFirst() + [min(1, level)] }
                seconds = recorder.currentTime
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// The file and its length; nil when nothing was really said.
    func finish() -> (URL, Double)? {
        meter?.cancel()
        let made = recorder.map { ($0.url, $0.currentTime) }
        recorder?.stop()
        recorder = nil
        withAnimation(.easeOut(duration: 0.25)) { phase = .idle; seconds = 0; levels = levels.map { _ in 0 } }
        guard let made, made.1 > 0.3 else { return nil }
        return made
    }

    func clean() { _ = finish(); if hasFolder { try? FileManager.default.removeItem(at: folder); hasFolder = false } }
}

/// The song as it looks: loudness of each of its parts, 0...1.
enum SongPicture {
    static let bars = 84

    static func open(_ url: URL) async throws -> (VideoMusic, [Double]) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first, try await asset.load(.hasProtectedContent) == false else { throw Failure.unreadable }
        let length = try await track.load(.timeRange).duration.seconds
        guard length > 0.5 else { throw Failure.unreadable }
        var title: String?
        for item in (try? await asset.load(.commonMetadata)) ?? [] where item.commonKey == .commonKeyTitle { title = try? await item.load(.stringValue) }
        let loudness = try await Task.detached(priority: .userInitiated) { try measure(asset, track, length) }.value
        return (VideoMusic(url: url, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent, length: length), loudness)
    }

    enum Failure: Error, LocalizedError {
        case unreadable
        var errorDescription: String? { L("ce fichier audio ne peut pas être lu") }
    }

    nonisolated private static func measure(_ asset: AVAsset, _ track: AVAssetTrack, _ length: Double) throws -> [Double] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                                                            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
        var sums = [Double](repeating: 0, count: bars), counts = sums, n = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = sample.dataBuffer, let data = try? block.dataBytes() else { continue }
            data.withUnsafeBytes { raw in
                for value in raw.bindMemory(to: Int16.self) {
                    let bar = min(bars - 1, Int(Double(n) / 8000 / length * Double(bars)))
                    sums[bar] += Double(value) * Double(value)
                    counts[bar] += 1
                    n += 1
                }
            }
        }
        let levels = zip(sums, counts).map { $1 > 0 ? ($0 / $1).squareRoot() : 0 }, top = max(levels.max() ?? 0, 1)
        return levels.map { max(0.08, $0 / top) }
    }
}

/// The song, with the part heard in the copy in white: it is moved to choose where it begins.
struct SongBar: View {
    @Binding var music: VideoMusic
    let levels: [Double]
    /// Of the copy.
    let length: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isIn = false
    @State private var held: Double?

    private var latest: Double { max(0, music.length - length) }

    var body: some View {
        GeometryReader { area in
            let width = area.size.width, scale = width / max(music.length, 0.1), part = min(width, length * scale), left = min(music.from * scale, width - part)
            ZStack(alignment: .leading) {
                bars(area.size).opacity(0.35)
                bars(area.size).mask(alignment: .leading) { Rectangle().frame(width: part).offset(x: left) }
                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.yellow, lineWidth: 2).frame(width: max(8, part)).offset(x: left)
                    .scaleEffect(y: held == nil ? 1 : 1.06)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                if held == nil {
                    withAnimation(motion) {
                        // A click elsewhere brings the part there.
                        if drag.startLocation.x < left || drag.startLocation.x > left + part { music.from = min(max(0, (drag.startLocation.x - part / 2) / scale), latest) }
                        held = music.from
                    }
                } else if let held, abs(drag.translation.width) > 1 { music.from = min(max(0, held + drag.translation.width / scale), latest) }
            }.onEnded { _ in withAnimation(motion) { held = nil } })
        }
        .onAppear { isIn = true }
        .accessibilityElement()
        .accessibilityLabel(L("Début de la musique"))
        .accessibilityValue(RecordingBadge.text(music.from))
        .accessibilityAdjustableAction { music.from = min(max(0, music.from + ($0 == .increment ? 5 : -5)), latest) }
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85) }

    /// They grow one after the other, from the left.
    private func bars(_ size: CGSize) -> some View {
        HStack(spacing: 0) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().fill(Color.white).frame(width: max(1, size.width / CGFloat(levels.count) - 1.4), height: max(3, (size.height - 12) * levels[i]))
                    .scaleEffect(y: isIn || reduceMotion ? 1 : 0.05)
                    .animation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.65).delay(Double(i) * 0.005), value: isIn)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

// MARK: - On the video

/// Shows a part of its content over its whole size: the camera comes closer. `amount`: 0 = the whole content.
struct ZoomEffect: GeometryEffect {
    var view: CGRect
    var amount: Double
    var animatableData: Double {
        get { amount }
        set { amount = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let seen = VideoEdit.mixed(CGRect(x: 0, y: 0, width: 1, height: 1), view, amount), scale = 1 / seen.width
        return ProjectionTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: -seen.minX * size.width * scale, ty: -seen.minY * size.height * scale))
    }
}

/// Everything around `hole` is darker.
struct Shade: Shape {
    var hole: CGRect
    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(hole.minX, hole.minY), .init(hole.width, hole.height)) }
        set { hole = CGRect(x: newValue.first.first, y: newValue.first.second, width: newValue.second.first, height: newValue.second.second) }
    }
    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addPath(Path(roundedRect: hole, cornerRadius: 6))
        return path
    }
}

/// A frame laid over the video, to move and to resize by its corners.
struct StageFrame: View {
    /// In the coordinate space "stage".
    let frame: CGRect
    var hasCorners = true
    var isDashed = false
    /// New middle asked for.
    let onMove: (CGPoint) -> Void
    /// Corner held (0 or 1 on each axis) and where it is now.
    var onResize: (CGPoint, CGPoint) -> Void = { _, _ in }
    var onEnd: () -> Void = {}
    @State private var grip: CGSize?
    @State private var isHovered = false

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .strokeBorder(Color.white.opacity(isHovered || grip != nil ? 1 : 0.85), style: StrokeStyle(lineWidth: grip != nil ? 3 : 2, dash: isDashed ? [6, 5] : []))
            .shadow(color: .black.opacity(0.5), radius: 2)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("stage")).onChanged { drag in
                let grip = grip ?? CGSize(width: frame.midX - drag.startLocation.x, height: frame.midY - drag.startLocation.y)
                self.grip = grip
                if drag.translation != .zero { onMove(CGPoint(x: drag.location.x + grip.width, y: drag.location.y + grip.height)) }
            }.onEnded { _ in grip = nil; onEnd() })
            .overlay {
                if hasCorners {
                    ForEach(0..<4, id: \.self) { i in
                        let x = CGFloat(i % 2), y = CGFloat(i / 2)
                        Corner(onDrag: { onResize(CGPoint(x: x, y: y), $0) }, onEnd: onEnd)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Alignment(horizontal: i % 2 == 0 ? .leading : .trailing, vertical: i / 2 == 0 ? .top : .bottom))
                            .offset(x: x == 0 ? -12 : 12, y: y == 0 ? -12 : 12)
                    }
                }
            }
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .animation(.easeOut(duration: 0.15), value: grip != nil)
            .frame(width: max(1, frame.width), height: max(1, frame.height))
            .position(x: frame.midX, y: frame.midY)
    }

    struct Corner: View {
        let onDrag: (CGPoint) -> Void, onEnd: () -> Void
        @State private var isHeld = false
        @State private var isHovered = false
        var body: some View {
            Circle().fill(Color.white).frame(width: 12, height: 12).shadow(color: .black.opacity(0.5), radius: 2)
                .scaleEffect(isHeld ? 1.5 : isHovered ? 1.25 : 1)
                .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isHeld)
                .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isHovered)
                .frame(width: 24, height: 24).contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("stage")).onChanged { isHeld = true; if $0.translation != .zero { onDrag($0.location) } }.onEnded { _ in isHeld = false; onEnd() })
        }
    }
}

/// The words of the texts, drawn once for each look they have had.
@MainActor
final class TextPictures {
    private var known: [VideoText.Drawing: CGImage] = [:]
    func picture(_ drawing: VideoText.Drawing) -> CGImage? {
        if let picture = known[drawing] { return picture }
        if known.count > 60 { known = [:] }
        let picture = VideoText.picture(drawing)
        known[drawing] = picture
        return picture
    }
}

// MARK: - Controls

/// Comes in from the side, a moment after the one before it.
private struct Arrives: ViewModifier {
    let place: Int, from: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isIn = false
    func body(content: Content) -> some View {
        content
            .offset(x: isIn || reduceMotion ? 0 : from).scaleEffect(isIn || reduceMotion ? 1 : 0.94)
            .blur(radius: isIn || reduceMotion ? 0 : 3).opacity(isIn ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.8).delay(Double(place) * 0.045), value: isIn)
            .onAppear { isIn = true }
    }
}

extension View {
    /// `place`: its rank in its row.
    func arrives(_ place: Int, from: CGFloat = 26) -> some View { modifier(Arrives(place: place, from: from)) }
}

/// A slider that glides to a click, swells while it is held, and holds to its neutral place. A double click goes back there.
struct GlideSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// Where it changes nothing: the white begins there.
    var neutral: Double?
    let name: String, text: String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeld = false
    @State private var isHovered = false
    /// From the hand to the middle of the knob.
    @State private var grip: CGFloat = 0
    private static let knob: CGFloat = 16

    private func part(_ value: Double) -> CGFloat { CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)) }

    var body: some View {
        GeometryReader { area in
            let run = max(1, area.size.width - Self.knob), at = part(value) * run + Self.knob / 2, zero = neutral.map { part($0) * run + Self.knob / 2 } ?? 0
            let thick: CGFloat = isHeld ? 8 : isHovered ? 6 : 5
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18)).frame(height: thick)
                Capsule().fill(Color.white).frame(width: max(thick, abs(at - zero)), height: thick).offset(x: min(at, zero))
                if neutral != nil, zero > Self.knob { Capsule().fill(Color.white.opacity(0.7)).frame(width: 2, height: thick + 7).offset(x: zero - 1) }
                Circle().fill(Color.white).frame(width: Self.knob, height: Self.knob).shadow(color: .black.opacity(0.4), radius: isHeld ? 5 : 2, y: 1)
                    .scaleEffect(isHeld ? 1.3 : isHovered ? 1.1 : 1).offset(x: at - Self.knob / 2)
            }
            .frame(height: area.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                if !isHeld {
                    let isOnKnob = abs(drag.startLocation.x - at) <= Self.knob
                    grip = isOnKnob ? at - drag.startLocation.x : 0
                    withAnimation(spring) {
                        isHeld = true
                        if !isOnKnob { set(drag.startLocation.x, run) }
                    }
                } else if drag.translation != .zero { set(drag.location.x + grip, run) }
            }.onEnded { _ in withAnimation(spring) { isHeld = false } })
            .simultaneousGesture(TapGesture(count: 2).onEnded { if let neutral { withAnimation(spring) { value = neutral } } })
        }
        .frame(height: 24)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityElement()
        .accessibilityLabel(name).accessibilityValue(text)
        .accessibilityAdjustableAction { value = min(max(value + ($0 == .increment ? 0.05 : -0.05) * (range.upperBound - range.lowerBound), range.lowerBound), range.upperBound) }
    }

    private var spring: Animation? { reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.78) }

    private func set(_ x: CGFloat, _ run: CGFloat) {
        var new = range.lowerBound + Double(min(max((x - Self.knob / 2) / run, 0), 1)) * (range.upperBound - range.lowerBound)
        new = (new * 100).rounded() / 100
        if let neutral, abs(part(new) - part(neutral)) * run < 5 { new = neutral }
        guard new != value else { return }
        if new == neutral { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        value = new
    }
}

/// A name, a slider and what it says. `isStacked`: the slider is under them, for rows that have many.
struct LevelControl: View {
    let name: LocalizedStringKey, spoken: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral: Double?
    var isStacked = false
    var text: (Double) -> String = { "\(Int(($0 * 100).rounded())) %" }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isChanged = neutral.map { abs($0 - value) > 0.001 } ?? false
        Group {
            if isStacked {
                VStack(spacing: 0) {
                    HStack(spacing: 4) { Text(name).lineLimit(1).minimumScaleFactor(0.75); Spacer(minLength: 2); number.fontWeight(isChanged ? .semibold : .regular).foregroundStyle(.white.opacity(isChanged ? 1 : 0.6)) }
                        .font(.caption)
                    slider
                }
            } else {
                HStack(spacing: 10) {
                    Text(name).lineLimit(1).fixedSize()
                    slider
                    number.frame(width: 46, alignment: .trailing)
                }
                .font(.callout)
            }
        }
    }

    private var slider: some View { GlideSlider(value: $value, range: range, neutral: neutral, name: spoken, text: text(value)) }
    private var number: some View { Text(verbatim: text(value)).monospacedDigit().lineLimit(1).modifier(RollingNumber(value: value)).animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: value) }
}

/// The figures roll from one number to the next.
private struct RollingNumber: ViewModifier {
    let value: Double
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.contentTransition(.numericText(value: value)) } else { content }
    }
}

/// Bars that dance while music plays, and breathe while it is waited for.
struct Equalizer: View {
    var isLively = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * (isLively ? 7 : 2)
            HStack(spacing: 2.5) {
                ForEach(0..<4, id: \.self) { i in
                    let wave = (sin(t + Double(i) * 1.7) + sin(t * 1.6 + Double(i) * 0.9)) / 4 + 0.5
                    Capsule().frame(width: 3, height: 4 + (isLively ? 14 : 7) * wave)
                }
            }
            .frame(width: 20, height: 20)
        }
        .animation(.easeInOut(duration: 0.3), value: isLively)
        .accessibilityHidden(true)
    }
}

// MARK: - Filters

extension VideoFilter {
    var name: LocalizedStringKey {
        switch self {
        case .none: return "Aucun"
        case .cinema: return "Cinéma"
        case .blockbuster: return "Action"
        case .drama: return "Drame"
        case .faded: return "Délavé"
        case .vivid: return "Vif"
        case .pop: return "Pop"
        case .pastel: return "Pastel"
        case .golden: return "Doré"
        case .sunset: return "Coucher de soleil"
        case .warm: return "Chaud"
        case .cold: return "Froid"
        case .night: return "Nuit"
        case .neon: return "Néon"
        case .forest: return "Forêt"
        case .rose: return "Rosé"
        case .retro: return "Rétro"
        case .sepia: return "Sépia"
        case .noir: return "Noir et blanc"
        case .silver: return "Argent"
        }
    }

    /// The same picture with each of them.
    static func samples(of picture: CGImage) async -> [VideoFilter: CGImage] {
        await Task.detached(priority: .userInitiated) {
            let source = CIImage(cgImage: picture), context = CIContext()
            return Dictionary(uniqueKeysWithValues: allCases.compactMap { filter in
                var edit = VideoEdit(duration: 1)
                edit.filter = filter
                return context.createCGImage(VideoPaint(edit).apply(to: source, at: 0), from: source.extent).map { (filter, $0) }
            })
        }.value
    }
}

/// One picture per filter, in a row that slides; the white frame goes to the chosen one, which comes to the middle.
struct FilterTiles: View {
    @Binding var filter: VideoFilter
    let samples: [VideoFilter: CGImage]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: VideoFilter?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Array(VideoFilter.allCases.enumerated()), id: \.offset) { i, f in
                        Button { filter = f } label: { tile(f) }
                            .buttonStyle(PressableStyle())
                            .onHover { if $0 { hovered = f } else if hovered == f { hovered = nil } }
                            .accessibilityAddTraits(f == filter ? .isSelected : [])
                            .anchorPreference(key: PillPlaces.self, value: .bounds) { [i: $0] }
                            .arrives(min(i, 12))
                            .id(f)
                    }
                }
                .overlayPreferenceValue(PillPlaces.self) { places in
                    GeometryReader { area in
                        if let place = VideoFilter.allCases.firstIndex(of: filter).flatMap({ places[$0] }).map({ area[$0] }) {
                            RoundedRectangle(cornerRadius: 9).strokeBorder(Color.white, lineWidth: 2.5)
                                .frame(width: place.width, height: place.height).offset(x: place.minX, y: place.minY)
                                .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.78), value: filter)
                        }
                    }
                    .allowsHitTesting(false)
                }
                .padding(.horizontal, 10)
            }
            // It goes on past the edges.
            .mask { HStack(spacing: 0) { fade(.leading); Color.black; fade(.trailing) } }
            .onAppear { proxy.scrollTo(filter, anchor: .center) }
            .onValueChange(of: filter) { f in withAnimation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.9)) { proxy.scrollTo(f, anchor: .center) } }
        }
        .padding(.horizontal, -10)
    }

    private func fade(_ side: UnitPoint) -> some View {
        LinearGradient(colors: [.clear, .black], startPoint: side, endPoint: side == .leading ? .trailing : .leading).frame(width: 14)
    }

    private func tile(_ f: VideoFilter) -> some View {
        let isUp = hovered == f && !reduceMotion
        return ZStack(alignment: .bottom) {
            Color.white.opacity(0.1)
            if let sample = samples[f] {
                Image(decorative: sample, scale: 1).resizable().scaledToFill().frame(width: 78, height: 44).scaleEffect(isUp ? 1.14 : 1).transition(.opacity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .init(x: 0.5, y: 0.35), endPoint: .bottom)
            Text(f.name).font(.system(size: 10.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.65).padding(.horizontal, 4).padding(.bottom, isUp ? 6 : 4)
        }
        .frame(width: 78, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.3), value: samples.isEmpty)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: hovered)
    }
}

// MARK: - Picture

/// The settings of the picture, by families.
struct LookPanel: View {
    @Binding var look: VideoLook
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var group = Group.light
    @State private var goesRight = true
    @State private var family = VideoShade.Family.red

    enum Group: CaseIterable { case light, tones, color, shades, details }

    var body: some View {
        HStack(spacing: 18) {
            SlidingPills(choice: Binding(get: { group }, set: { next in
                goesRight = (Group.allCases.firstIndex(of: next) ?? 0) > (Group.allCases.firstIndex(of: group) ?? 0)
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .easeOut(duration: 0.22)) { group = next }
            }), values: Group.allCases, titles: ["Lumière", "Tons", "Couleur", "Nuances", "Détails"]).arrives(0, from: 0)
            ZStack { settings.id(group).transition(.asymmetric(insertion: .identity, removal: .opacity)) }.frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var settings: some View {
        HStack(spacing: 16) {
            switch group {
            case .light:
                one(0, "Exposition", \.exposure); one(1, "Lumière", \.light, 0.5...1.5, 1); one(2, "Contraste", \.contrast, 0.5...1.5, 1)
            case .tones:
                one(0, "Hautes lumières", \.highlights); one(1, "Ombres", \.shadows); one(2, "Noirs", \.blacks)
            case .color:
                one(0, "Couleur", \.color, 0...2, 1); one(1, "Éclat", \.vibrance); one(2, "Température", \.warmth); one(3, "Teinte", \.tint)
            case .details:
                one(0, "Netteté", \.sharpness, 0...1); one(1, "Vignette", \.vignette, 0...1)
            case .shades:
                HStack(spacing: 2) { ForEach(VideoShade.Family.allCases, id: \.self) { dot($0) } }.arrives(0, from: side)
                shade(1, "Teinte", \.hue); shade(2, "Couleur", \.color); shade(3, "Lumière", \.light)
            }
        }
    }

    private var side: CGFloat { goesRight ? 26 : -26 }

    private func one(_ place: Int, _ key: String, _ number: WritableKeyPath<VideoLook, Double>, _ range: ClosedRange<Double> = -1...1, _ neutral: Double = 0) -> some View {
        LevelControl(name: LocalizedStringKey(key), spoken: L(key), value: Binding(get: { look[keyPath: number] }, set: { look[keyPath: number] = $0 }), range: range, neutral: neutral, isStacked: true,
                     text: { value in range.lowerBound < 0 && value > 0 ? "+\(Int((value * 100).rounded()))" : range.lowerBound < 0 || neutral == 0 ? "\(Int((value * 100).rounded()))" : "\(Int((value * 100).rounded())) %" })
            .arrives(place, from: side)
    }

    private func shade(_ place: Int, _ key: String, _ number: WritableKeyPath<VideoShade, Double>) -> some View {
        LevelControl(name: LocalizedStringKey(key), spoken: L(key), value: Binding(get: { look.shades[family.rawValue][keyPath: number] }, set: { look.shades[family.rawValue][keyPath: number] = $0 }), range: -1...1, neutral: 0, isStacked: true,
                     text: { ($0 > 0 ? "+" : "") + "\(Int(($0 * 100).rounded()))" })
            .arrives(place, from: side)
    }

    private func dot(_ f: VideoShade.Family) -> some View {
        let isChosen = f == family, isUsed = look.shades[f.rawValue] != VideoShade()
        return Button { withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75)) { family = f } } label: {
            Circle().fill(Color(hue: f.hue / 360, saturation: 0.8, brightness: 0.95)).frame(width: 15, height: 15)
                .overlay(Circle().strokeBorder(Color.white, lineWidth: 2).padding(-4).scaleEffect(isChosen ? 1 : 0.6).opacity(isChosen ? 1 : 0))
                .overlay(alignment: .bottom) { Circle().fill(Color.white).frame(width: 4, height: 4).offset(y: 11).opacity(isUsed ? 1 : 0).scaleEffect(isUsed ? 1 : 0.2) }
                .frame(width: 24, height: 38).contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.65), value: isUsed)
        .accessibilityLabel(L(["Rouge", "Orange", "Jaune", "Vert", "Bleu", "Violet"][f.rawValue])).accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

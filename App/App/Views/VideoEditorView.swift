import SwiftUI
import AVKit

// MARK: - Editing

/// Start and end of the part kept, in seconds.
struct TrimRange: Equatable {
    static let shortest = 1.0
    var start: Double, end: Double

    mutating func moveStart(to t: Double) { start = min(max(0, t), max(0, end - Self.shortest)) }
    mutating func moveEnd(to t: Double, duration: Double) { end = max(min(duration, t), min(duration, start + Self.shortest)) }
}

struct VideoEditorView: View {
    let url: URL
    /// Where the video comes from and goes back to.
    let stage: CaptureStage?
    /// The video leaves its place (true) or starts to go back (false).
    let onMove: (Bool) -> Void
    let onCancel: () -> Void, onSaved: (URL) -> Void
    @State private var player: AVPlayer?
    /// The video has its first image: before that, the page behind is still the one to see.
    @State private var isShown: Bool
    @State private var isOpen: Bool
    @State private var isPictureReady = false
    @State private var isClosing = false
    @State private var track: AVAssetTrack?
    @State private var duration = 0.0
    @State private var edit: VideoEdit
    /// The one the player shows.
    @State private var followed: VideoEdit?
    @State private var tool: Tool
    /// The options of the next tool come from the right (true) or from the left.
    @State private var goesRight = true
    /// Piece whose ends can be dragged.
    @State private var chosen = 0
    /// Text, zoom, hidden part or voice chosen.
    @State private var item: UUID?
    @State private var sounds: [AVAssetTrack] = []
    @State private var live = LivePaint()
    @State private var painting: Task<Void, Never>?
    @State private var needsPaint = false
    @StateObject private var band = EditorBand()
    @StateObject private var recorder = VoiceRecorder()
    @State private var speaking: Task<Void, Never>?
    /// Where the voice being recorded begins.
    @State private var speechStart = 0.0
    @State private var songLevels: [Double] = []
    @State private var isOpeningSong = false
    @State private var samples: [VideoFilter: CGImage] = [:]
    @State private var words = TextPictures()
    /// A text held near the middle: lines show it.
    @State private var isCentred = (x: false, y: false)
    @State private var isFlashing = false
    /// Part of the video already searched for what is in the frame of the chosen blur.
    @State private var following: Double?
    @State private var search: Task<Void, Never>?
    /// Close view being left because its zoom is no more: the camera goes back from there.
    @State private var leftView: CGRect?
    @State private var shot: Shot?
    @State private var isShotKept = false
    /// Middle of the button that keeps a picture, in the window.
    @State private var camera = CGPoint.zero
    @FocusState private var isTyping: Bool
    @State private var strip: [NSImage] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Width over height of the video.
    @State private var ratio: CGFloat = 16 / 9
    @State private var playhead = 0.0
    @State private var isPlaying = false
    @State private var saving: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var error: String?

    /// The picture just kept, on its way to its button.
    private struct Shot { let picture: CGImage; var isLeaving = false }

    enum Tool: CaseIterable {
        case cut, format, speed, zoom, sound, music, voice, title, filter, look, blur, output
        var name: LocalizedStringKey {
            switch self {
            case .cut: return "Découper"
            case .format: return "Format"
            case .speed: return "Vitesse"
            case .zoom: return "Zoom"
            case .sound: return "Son"
            case .music: return "Musique"
            case .voice: return "Voix off"
            case .title: return "Texte"
            case .filter: return "Filtres"
            case .look: return "Image"
            case .blur: return "Flou"
            case .output: return "Export"
            }
        }
        var symbol: String {
            switch self {
            case .cut: return "scissors"
            case .format: return "crop"
            case .speed: return "speedometer"
            case .zoom: return "plus.magnifyingglass"
            case .sound: return "speaker.wave.2"
            case .music: return "music.note"
            case .voice: return "mic"
            case .title: return "textformat"
            case .filter: return "camera.filters"
            case .look: return "slider.horizontal.3"
            case .blur: return "drop"
            case .output: return "square.and.arrow.up"
            }
        }
    }

    /// `edit`, `tool` and `item`: how the page opens, for the tests.
    init(url: URL, edit: VideoEdit? = nil, tool: Tool = .cut, item: UUID? = nil, stage: CaptureStage? = nil, onMove: @escaping (Bool) -> Void = { _ in }, onCancel: @escaping () -> Void, onSaved: @escaping (URL) -> Void) {
        self.url = url
        self.onCancel = onCancel
        self.onSaved = onSaved
        self.stage = stage
        self.onMove = onMove
        _edit = State(initialValue: edit ?? VideoEdit(duration: 0))
        _tool = State(initialValue: tool)
        _item = State(initialValue: item)
        _isShown = State(initialValue: stage == nil)
        _isOpen = State(initialValue: stage == nil)
        // The same player: the image does not change on the way, nor on the way back.
        _player = State(initialValue: stage?.url == url ? stage?.player : nil)
        if let frame = stage?.frame, frame.height > 0 { _ratio = State(initialValue: frame.width / frame.height) }
    }

    private var isChanged: Bool { duration > 0 && edit.isChanged(duration: duration) }
    /// The bars never change size: the pictures and their handles do not move from one tool to the other.
    private static let topHeight: CGFloat = 38, bottomHeight: CGFloat = 176, gap: CGFloat = 12, widest: CGFloat = 1000

    var body: some View {
        GeometryReader { area in
            let shown = edit.format.canvas.map { $0.width / $0.height } ?? ratio
            // The bars are above and below the video: its title and its edges stay visible.
            let top = Self.topHeight + Self.gap, bottom = Self.bottomHeight + Self.gap
            let height = max(1, min(area.size.height - top - bottom, area.size.width / shown)), full = CGSize(width: height * shown, height: height)
            // Opening and closing: from the place of the video in the gallery, and back to it.
            let page = area.frame(in: .global), home = stage?.frame ?? .zero
            let isHome = !isOpen && !reduceMotion && home.height > 0
            let window = isHome ? home.size : full
            let shift = isHome ? CGSize(width: home.midX - page.midX, height: home.midY - page.midY) : CGSize(width: 0, height: (top - bottom) / 2)
            ZStack {
                picture(in: window, isFramed: edit.format != .original && !isHome)
                    .frame(width: window.width, height: window.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .onTapGesture { isTyping = false; togglePlay() }
                    // Its corners may be on the edge of the video: over it, not in it.
                    .overlay { if isOpen { frames(in: window, isFramed: edit.format != .original) } }
                    .coordinateSpace(name: "stage")
                    .offset(shift)
                    .opacity(isShown && (isOpen || isHome) ? 1 : 0)
                if let shot { leaving(shot, window: window, from: shift, to: CGSize(width: camera.x - page.midX, height: camera.y - page.midY)) }
                VStack(spacing: 10) {
                    // Against the edges of the window, however wide it is; the tools stay together in the middle.
                    topBar.modifier(Entrance(isIn: isOpen, from: -14))
                    Spacer(minLength: 0)
                    if let error {
                        Text(verbatim: error).font(.callout).padding(.horizontal, 14).padding(.vertical, 8).modifier(FloatingBar(radius: 16))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    bottomBar.modifier(Entrance(isIn: isOpen, from: 20)).frame(maxWidth: Self.widest)
                }
                .allowsHitTesting(isOpen)
                .frame(width: area.size.width, height: area.size.height)
            }
            .frame(width: area.size.width, height: area.size.height)
            .animation(motion, value: edit.format)
            .animation(motion, value: edit.framing.style)
            .animation(motion, value: error)
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
        .task(id: url) { await load() }
        .task(id: isPlaying) { await followPlayhead() }
        .task {
            // Never stuck on a video that does not come.
            try? await Task.sleep(nanoseconds: 400_000_000)
            if !Task.isCancelled { open() }
        }
        .onValueChange(of: edit) { show($0) }
        .onValueChange(of: isPlaying) { if !$0 { finishVoice() } }
        .onDisappear { speaking?.cancel(); search?.cancel(); release(); recorder.clean(); saving?.cancel() }
    }

    /// The player follows the choices at once; nothing is written before the copy.
    private func show(_ edit: VideoEdit) {
        guard let player, let item = player.currentItem, duration > 0 else { return }
        let old = followed ?? edit
        followed = edit
        if edit.isMuted || edit.changesSound || edit.speed != 1 {
            let mix = AVMutableAudioMix()
            mix.inputParameters = edit.gameMix(sounds, isCopy: false)
            item.audioMix = mix
        } else { item.audioMix = nil }
        if isPlaying, player.rate != Float(edit.speed) { player.rate = Float(edit.speed) }
        band.follow(edit) { edit.copyTime(player.currentTime().seconds) }
        let paint = VideoPaint(edit)
        guard paint != VideoPaint(old) || (item.videoComposition == nil && !paint.changesNothing) else { return }
        // A choice goes smoothly to the next one; a slider or a frame being moved is followed at once.
        let isChoice = edit.filter != old.filter || edit.blurs.map(\.id) != old.blurs.map(\.id) || edit.blurs.map(\.style) != old.blurs.map(\.style) || edit.look.distance(old.look) > 0.12 || edit.blurs.map(\.path.isEmpty) != old.blurs.map(\.path.isEmpty)
        live.show(paint, isSmooth: isChoice && !reduceMotion)
        repaint()
    }

    /// A paused image is only computed again for a new composition: one at a time, until nothing moves any more.
    private func repaint() {
        guard let item = player?.currentItem else { return }
        if item.videoComposition == nil {
            let live = live
            let composition = AVMutableVideoComposition(asset: item.asset) { request in
                request.finish(with: live.apply(to: request.sourceImage, at: request.compositionTime.seconds), context: nil)
            }
            // Put on a video already open, a composition with other colours, or with none, shows darker pictures than the
            // video and than the copy: measured on screen.
            if #available(macOS 15, *) {
                composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
                composition.colorTransferFunction = AVVideoTransferFunction_IEC_sRGB
                composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            }
            item.videoComposition = composition
        }
        needsPaint = true
        guard painting == nil else { return }
        painting = Task {
            while !Task.isCancelled, needsPaint || live.isMoving {
                needsPaint = live.isMoving // once more when it has arrived
                if !isPlaying { item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            painting = nil
        }
    }

    /// The gallery takes its player back as it was.
    private func release() {
        painting?.cancel()
        band.stop()
        player?.pause()
        player?.volume = 1
        player?.currentItem?.audioMix = nil
        player?.currentItem?.videoComposition = nil
    }

    private func openIfReady() { if isPictureReady, duration > 0 { open() } }

    private func open() {
        guard !isShown, !isClosing else { return }
        isShown = true
        onMove(true)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = true }
    }

    /// Back to the gallery, then `done`.
    private func close(_ done: @escaping () -> Void) {
        guard !isClosing else { return }
        isClosing = true
        release()
        guard stage != nil, isShown else { return done() }
        onMove(false)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = false }
        // The spring has come to rest: the video of the gallery takes over at the same place.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.22 : 0.7), execute: done)
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 1) }
    /// For what comes, goes or changes place in the bars.
    private var swift: Animation? { reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.38, dampingFraction: 0.86) }

    // MARK: Video

    /// Place of the picture of the game in the window, the same as `VerticalFraming` in the copy.
    private func gameFrame(in window: CGSize, isFramed: Bool) -> CGRect {
        let fills = isFramed && edit.framing.style == .fill
        let height = fills ? max(window.width / ratio, window.height) : min(window.width / ratio, window.height), width = height * ratio
        let shift = fills ? (width - window.width) * (0.5 - min(max(edit.framing.position, 0), 1)) : 0
        return CGRect(x: (window.width - width) / 2 + shift, y: (window.height - height) / 2, width: width, height: height)
    }

    /// The framing and the zooms are only a matter of size and place here: the window closes around a video that goes on
    /// playing. Going through a new composition cut from one image to another.
    private func picture(in window: CGSize, isFramed: Bool) -> some View {
        let game = gameFrame(in: window, isFramed: isFramed), isWhole = isFramed && edit.framing.style == .whole
        let cover = max(window.width / ratio, window.height)
        // While a zoom or a hidden part is being placed, the whole picture is there to be seen.
        let isZoomed = isOpen && leftView == nil && (isPlaying || (tool != .zoom && tool != .blur))
        return ZStack {
            TimelineView(.animation(paused: !isPlaying || edit.zooms.isEmpty)) { _ in
                ZStack {
                    // Until the first image of the moving background: close to it, from the pictures of the bar.
                    if !strip.isEmpty {
                        let near = duration > 0 ? Int(playhead / duration * Double(strip.count)) : 0
                        Image(nsImage: strip[min(max(near, 0), strip.count - 1)]).resizable().scaledToFill()
                            .frame(width: window.width, height: window.height)
                            .blur(radius: window.width * 0.04, opaque: true).brightness(-0.12)
                            .opacity(isWhole ? 1 : 0)
                    }
                    if let player {
                        LiveBackdrop(player: player).frame(width: cover * ratio, height: cover).opacity(isWhole ? 1 : 0)
                        VideoSurface(player: player, onReady: { isPictureReady = true; openIfReady() }).frame(width: game.width, height: game.height)
                            .offset(x: game.midX - window.width / 2)
                    }
                }
                .frame(width: window.width, height: window.height)
                .modifier(ZoomEffect(view: leftView ?? edit.view(at: now), amount: isZoomed ? 1 : 0))
                .animation(motion, value: isZoomed)
            }
            if isOpen { texts(in: window).transition(.opacity) }
            WatermarkBadge(canvas: window, isShown: isOpen && edit.isMarked)
            Color.white.opacity(isFlashing ? 0.9 : 0).allowsHitTesting(false)
            if case .counting(let n) = recorder.phase {
                ZStack {
                    Color.black.opacity(0.45)
                    Text(verbatim: "\(n)").font(.system(size: 110, weight: .bold, design: .rounded)).foregroundStyle(.white).id(n)
                        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .scale(scale: 1.7).combined(with: .opacity), removal: .scale(scale: 0.5).combined(with: .opacity)))
                }
                .transition(.opacity).allowsHitTesting(false)
            }
        }
    }

    /// Of the image on screen: more often than `playhead` while it plays.
    private var now: Double { isPlaying ? player?.currentTime().seconds ?? playhead : playhead }

    private func texts(in window: CGSize) -> some View {
        let canvas = edit.format.canvas ?? CGSize(width: 1080 * ratio, height: 1080), scale = window.height / canvas.height
        return TimelineView(.animation(paused: !isPlaying || edit.texts.isEmpty)) { _ in
            let now = now
            ZStack {
                ForEach(edit.texts) { text in
                    if let picture = words.picture(text.drawing(canvas)) {
                        // The one being written is always there to be seen.
                        let p = !isPlaying && tool == .title && text.id == item ? 1 : text.presence(at: now, ramp: VideoText.ramp * edit.speed, duration: duration)
                        let size = CGSize(width: picture.width, height: picture.height), middle = text.middle(size, on: canvas)
                        ZStack {
                            // The same words, larger: they grow, without the old ones fading behind.
                            Image(decorative: picture, scale: 1).resizable().contentTransition(.identity).id(text.color).transition(.opacity)
                        }
                        .frame(width: size.width * scale, height: size.height * scale)
                        .opacity(p)
                        .position(x: middle.x * window.width, y: (middle.y + VideoText.rise(p)) * window.height)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                    }
                }
            }
            .frame(width: window.width, height: window.height)
        }
        .allowsHitTesting(false)
    }

    /// What can be moved on the video with the tool in use; hidden while it plays.
    private func frames(in window: CGSize, isFramed: Bool) -> some View {
        let game = gameFrame(in: window, isFramed: isFramed)
        return ZStack {
            switch isPlaying || saving != nil ? nil : tool {
            case .zoom:
                if let zoom = edit.zooms.first(where: { $0.id == item }) {
                    let f = zoom.frame, hole = CGRect(x: f.minX * window.width, y: f.minY * window.height, width: f.width * window.width, height: f.height * window.height)
                    ZStack {
                        Shade(hole: hole).fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true)).clipShape(RoundedRectangle(cornerRadius: 12)).allowsHitTesting(false)
                        StageFrame(frame: hole, onMove: { p in change(zoom.id) { (z: inout VideoZoom) in z.x = p.x / window.width; z.y = p.y / window.height } }, onResize: { _, p in
                            let half = max(abs(p.x - hole.midX) / window.width, abs(p.y - hole.midY) / window.height)
                            change(zoom.id) { (z: inout VideoZoom) in z.scale = min(max(0.5 / max(half, 0.01), VideoZoom.scales.lowerBound), VideoZoom.scales.upperBound); (z.x, z.y) = (f.midX, f.midY) }
                        })
                    }
                    .transition(reduceMotion ? .opacity : .scale(scale: 1.12).combined(with: .opacity))
                }
            case .blur:
                ForEach(edit.blurs) { blur in
                    let own = blur.frame(at: playhead), f = CGRect(x: game.minX + own.minX * game.width, y: game.minY + own.minY * game.height, width: own.width * game.width, height: own.height * game.height)
                    StageFrame(frame: f, hasCorners: blur.id == item, isDashed: blur.id != item, onMove: { p in
                        pick(blur.id)
                        change(blur.id) { (b: inout VideoBlur) in
                            b.place(CGRect(x: min(max(0, (p.x - game.minX) / game.width - own.width / 2), 1 - own.width), y: min(max(0, (p.y - game.minY) / game.height - own.height / 2), 1 - own.height),
                                           width: own.width, height: own.height), at: playhead)
                        }
                    }, onResize: { corner, p in change(blur.id) { (b: inout VideoBlur) in b.place(Self.resized(own, corner, CGPoint(x: (p.x - game.minX) / game.width, y: (p.y - game.minY) / game.height)), at: playhead) } })
                    .overlay { if following != nil, blur.id == item { Aim().frame(width: f.width + 26, height: f.height + 26).position(x: f.midX, y: f.midY).transition(.scale(scale: 1.4).combined(with: .opacity)) } }
                    .allowsHitTesting(following == nil)
                    .transition(reduceMotion ? .opacity : .scale(scale: 1.2).combined(with: .opacity))
                }
            case .title:
                let canvas = edit.format.canvas ?? CGSize(width: 1080 * ratio, height: 1080), scale = window.height / canvas.height
                if isCentred.x { Color.yellow.frame(width: 1).frame(maxHeight: .infinity).transition(.opacity).allowsHitTesting(false) }
                if isCentred.y { Color.yellow.frame(height: 1).frame(maxWidth: .infinity).transition(.opacity).allowsHitTesting(false) }
                ForEach(edit.texts) { text in
                    let isThere = text.id == item || text.presence(at: playhead, ramp: 0.001, duration: duration) > 0.5
                    if isThere, let picture = words.picture(text.drawing(canvas)) {
                        let size = CGSize(width: picture.width, height: picture.height), middle = text.middle(size, on: canvas)
                        StageFrame(frame: CGRect(x: middle.x * window.width - size.width * scale / 2, y: middle.y * window.height - size.height * scale / 2, width: size.width * scale, height: size.height * scale),
                                   hasCorners: false, isDashed: true, onMove: { move(text.id, to: CGPoint(x: $0.x / window.width, y: $0.y / window.height)) },
                                   onEnd: { pick(text.id); withAnimation(.easeOut(duration: 0.2)) { isCentred = (false, false) } })
                        .opacity(text.id == item ? 1 : 0.35)
                        .transition(.opacity)
                    }
                }
            default: EmptyView()
            }
        }
        .frame(width: window.width, height: window.height)
        .animation(swift, value: isPlaying)
        .animation(swift, value: item)
    }

    /// The corner held goes to `p`; the one across does not move.
    private static func resized(_ frame: CGRect, _ corner: CGPoint, _ p: CGPoint) -> CGRect {
        let p = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)), least = VideoBlur.smallest
        let left = corner.x == 0 ? min(p.x, frame.maxX - least) : frame.minX, right = corner.x == 1 ? max(p.x, frame.minX + least) : frame.maxX
        let top = corner.y == 0 ? min(p.y, frame.maxY - least) : frame.minY, low = corner.y == 1 ? max(p.y, frame.minY + least) : frame.maxY
        return CGRect(x: left, y: top, width: right - left, height: low - top)
    }

    /// The picture kept goes into its button.
    private func leaving(_ shot: Shot, window: CGSize, from: CGSize, to: CGSize) -> some View {
        Image(decorative: shot.picture, scale: 1).resizable().scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white, lineWidth: 3))
            .frame(width: window.width, height: window.height)
            .scaleEffect(shot.isLeaving ? 0.04 : 1)
            .offset(shot.isLeaving ? to : from)
            .opacity(shot.isLeaving ? 0.3 : 1)
            .allowsHitTesting(false)
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { cancel() } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 38, height: 38).modifier(FloatingBar(radius: 19)).contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            // While a title is written, Escape and the space bar belong to it.
            .keyboardShortcut(isTyping ? nil : .cancelAction)
            .help(L("Annuler")).accessibilityLabel(L("Annuler"))
            Button { reset() } label: {
                Label("Rétablir l'original", systemImage: "arrow.uturn.backward").font(.callout.weight(.medium)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 14).frame(height: 38).modifier(FloatingBar(radius: 19)).contentShape(Capsule())
            }
            .buttonStyle(PressableStyle())
            .scaleEffect(isChanged && saving == nil || reduceMotion ? 1 : 0.92, anchor: .leading)
            .opacity(isChanged && saving == nil ? 1 : 0).disabled(!isChanged || saving != nil || isBusy).accessibilityHidden(!isChanged || saving != nil)
            .animation(swift, value: isChanged)
            Spacer()
            Button { keepPicture() } label: {
                ZStack {
                    Image(systemName: "camera").opacity(isShotKept ? 0 : 1).scaleEffect(isShotKept ? 0.5 : 1)
                    Image(systemName: "checkmark").foregroundStyle(.green).opacity(isShotKept ? 1 : 0).scaleEffect(isShotKept ? 1 : 0.3)
                }
                .font(.system(size: 14, weight: .semibold)).frame(width: 38, height: 38).modifier(FloatingBar(radius: 19)).contentShape(Circle())
                .background {
                    GeometryReader { place in
                        let f = place.frame(in: .global)
                        Color.clear.onAppear { camera = CGPoint(x: f.midX, y: f.midY) }.onValueChange(of: f) { camera = CGPoint(x: $0.midX, y: $0.midY) }
                    }
                }
            }
            .buttonStyle(PressableStyle())
            .disabled(duration == 0 || saving != nil || isBusy || shot != nil)
            .help(L("Garder cette image en photo")).accessibilityLabel(L("Garder cette image en photo"))
            Button { save() } label: { Text("Enregistrer une copie") }
                .buttonStyle(WhitePillStyle())
                .disabled(saving != nil || !isChanged || isBusy)
                .help(L("La vidéo d'origine n'est pas modifiée."))
        }
        .frame(height: Self.topHeight)
    }

    private var bottomBar: some View {
        ZStack {
            VStack(spacing: 10) {
                ZStack(alignment: .leading) {
                    options.frame(maxWidth: .infinity, alignment: .leading).id(tool)
                        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .identity, removal: .offset(x: goesRight ? -30 : 30).combined(with: .opacity)))
                }
                .frame(height: 44)
                timeline.frame(height: 44)
                ToolTabs(tool: Binding(get: { tool }, set: { use($0) }), used: usedTools).frame(height: 46)
            }
            .opacity(saving == nil ? 1 : 0).offset(y: saving == nil || reduceMotion ? 0 : 10)
            .disabled(saving != nil)
            if saving != nil {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(edit.output == .gif ? "Création du GIF…" : "Enregistrement de la copie…")
                        Spacer()
                        Text(verbatim: "\(Int((progress * 100).rounded())) %").monospacedDigit()
                    }
                    .font(.callout.weight(.medium))
                    GeometryReader { area in
                        Capsule().fill(Color.white.opacity(0.16)).overlay(alignment: .leading) { Capsule().fill(Color.white).frame(width: max(8, area.size.width * progress)) }
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 24)
                .transition(reduceMotion ? .opacity : .offset(y: -10).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.bottomHeight).frame(maxWidth: .infinity)
        .modifier(FloatingBar(radius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .circular))
        .animation(swift, value: saving != nil)
    }

    /// Tools whose choices are in the copy: a point under their name.
    private var usedTools: Set<Tool> {
        var used: Set<Tool> = []
        if edit.kept.count > 1 || (edit.kept.first.map { $0.start > 0.01 || $0.end < duration - 0.01 } ?? false) { used.insert(.cut) }
        if edit.format != .original { used.insert(.format) }
        if edit.speed != 1 { used.insert(.speed) }
        if !edit.zooms.isEmpty { used.insert(.zoom) }
        if edit.isMuted || edit.volume != 1 || edit.fades { used.insert(.sound) }
        if edit.music != nil { used.insert(.music) }
        if !edit.voices.isEmpty { used.insert(.voice) }
        if edit.texts.contains(where: { !$0.words.isEmpty }) { used.insert(.title) }
        if edit.filter != .none { used.insert(.filter) }
        if edit.look != VideoLook() { used.insert(.look) }
        if !edit.blurs.isEmpty { used.insert(.blur) }
        if edit.output != .full { used.insert(.output) }
        return used
    }

    private var timeline: some View {
        HStack(spacing: 12) {
            Button { togglePlay() } label: {
                ZStack {
                    Image(systemName: "play.fill").opacity(isPlaying ? 0 : 1).scaleEffect(isPlaying ? 0.5 : 1)
                    Image(systemName: "pause.fill").opacity(isPlaying ? 1 : 0).scaleEffect(isPlaying ? 1 : 0.5)
                }
                .animation(swift, value: isPlaying)
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.14), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            .keyboardShortcut(isTyping ? nil : KeyboardShortcut(.space, modifiers: []))
            .accessibilityLabel(isPlaying ? L("Pause") : L("Lire"))
            TrimBar(edit: edit, duration: duration, playhead: playhead, strip: strip, frame: frame, frameID: frameID, bars: bars, chosen: item,
                    onScrub: { time in
                        if isTimed { preview(time) } else {
                            chosen = edit.piece(at: time)
                            preview(min(max(time, edit.pieces[chosen].start), edit.pieces[chosen].end))
                        }
                    }, onEdge: moveEdge, onRelease: snap, onPick: { pick($0) }, onMove: moveItem)
                .disabled(isBusy)
            Text(verbatim: L("%@ sur %@", RecordingBadge.text(edit.length.rounded()), RecordingBadge.text(duration.rounded())))
                .font(.callout.weight(.medium).monospacedDigit()).fixedSize()
        }
    }

    // MARK: Moments

    private var moments: [(id: UUID, start: Double, end: Double)] {
        switch tool {
        case .title: return edit.texts.map { ($0.id, $0.start, $0.end) }
        case .zoom: return edit.zooms.map { ($0.id, $0.start, $0.end) }
        case .blur: return edit.blurs.map { ($0.id, $0.start, $0.end) }
        case .voice: return edit.voices.map { ($0.id, $0.start, edit.originalTime(edit.copyTime($0.start) + $0.length)) }
        default: return []
        }
    }
    /// The bar shows moments instead of the pieces.
    private var isTimed: Bool { tool == .title || tool == .zoom || tool == .blur || tool == .voice }
    private var isSpeaking: Bool { recorder.phase != .idle }
    /// Something goes on that must end, or be stopped, first.
    private var isBusy: Bool { isSpeaking || following != nil }

    private var bars: [TrimBar.Bar] {
        var bars = moments.map { TrimBar.Bar(id: $0.id, start: $0.start, end: $0.end) }
        if tool == .voice, recorder.phase == .recording { bars.append(TrimBar.Bar(id: Self.speech, start: speechStart, end: max(playhead, speechStart), isLive: true)) }
        return bars
    }
    private static let speech = UUID()

    /// Between the yellow handles: the chosen piece, or the chosen moment. Nothing for a voice, whose length is what it is.
    private var frame: TrimRange? {
        guard isTimed else { return edit.pieces[min(chosen, edit.pieces.count - 1)] }
        return tool == .voice ? nil : moments.first { $0.id == item }.map { TrimRange(start: $0.start, end: $0.end) }
    }
    private var frameID: AnyHashable { isTimed ? AnyHashable(item) : AnyHashable(chosen) }

    private func change(_ id: UUID, _ change: (inout VideoZoom) -> Void) {
        guard var zoom = edit.zooms.first(where: { $0.id == id }) else { return }
        change(&zoom)
        edit.place(zoom)
    }
    private func change(_ id: UUID, _ change: (inout VideoBlur) -> Void) { if let i = edit.blurs.firstIndex(where: { $0.id == id }) { change(&edit.blurs[i]) } }
    private func change(_ id: UUID, _ change: (inout VideoText) -> Void) { if let i = edit.texts.firstIndex(where: { $0.id == id }) { change(&edit.texts[i]) } }

    /// By hand on the video: it holds to the middle when it comes close.
    private func move(_ id: UUID, to p: CGPoint) {
        let isX = abs(p.x - 0.5) < 0.015, isY = abs(p.y - 0.5) < 0.02
        if (isX && !isCentred.x) || (isY && !isCentred.y) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        if isX != isCentred.x || isY != isCentred.y { withAnimation(.easeOut(duration: 0.15)) { isCentred = (isX, isY) } }
        if item != id { item = id }
        change(id) { (text: inout VideoText) in
            text.place = nil
            (text.x, text.y) = (isX ? 0.5 : min(max(p.x, 0.02), 0.98), isY ? 0.5 : min(max(p.y, 0.02), 0.98))
        }
    }

    /// A bar moved along the video.
    private func moveItem(_ id: UUID, to t: Double) {
        item = id
        switch tool {
        case .title: change(id) { (text: inout VideoText) in text.move(to: t, duration: duration) }
        case .zoom: change(id) { (zoom: inout VideoZoom) in zoom.move(to: t, duration: duration) }
        case .blur: change(id) { (blur: inout VideoBlur) in blur.move(to: t, duration: duration) }
        case .voice: if let i = edit.voices.firstIndex(where: { $0.id == id }) { edit.voices[i].start = min(max(0, t), max(0, duration - 0.3)) }
        default: break
        }
    }

    private func moveEdge(_ isStart: Bool, _ t: Double) {
        guard isTimed, let item else {
            if isStart { edit.moveStart(chosen, to: t) } else { edit.moveEnd(chosen, to: t, duration: duration) }
            return preview(isStart ? edit.pieces[chosen].start : edit.pieces[chosen].end)
        }
        switch tool {
        case .title: change(item) { (text: inout VideoText) in if isStart { text.moveStart(to: t) } else { text.moveEnd(to: t, duration: duration) } }
        case .zoom: change(item) { (zoom: inout VideoZoom) in if isStart { zoom.moveStart(to: t) } else { zoom.moveEnd(to: t, duration: duration) } }
        case .blur: change(item) { (blur: inout VideoBlur) in if isStart { blur.moveStart(to: t) } else { blur.moveEnd(to: t, duration: duration) } }
        default: break
        }
        if let frame { preview(isStart ? frame.start : frame.end) }
    }

    /// Chooses a moment, and shows it.
    private func pick(_ id: UUID) {
        guard id != item else { return }
        isTyping = false
        withAnimation(swift) { item = id }
        if !isPlaying, let one = moments.first(where: { $0.id == id }), playhead < one.start || playhead > one.end { seek(one.start) }
    }

    private func use(_ next: Tool) {
        guard next != tool, !isBusy else { return }
        isTyping = false
        let all = Tool.allCases
        goesRight = (all.firstIndex(of: next) ?? 0) > (all.firstIndex(of: tool) ?? 0)
        withAnimation(swift) {
            edit.texts.removeAll { $0.words.isEmpty }
            tool = next
            item = (moments.first { playhead >= $0.start && playhead <= $0.end } ?? moments.first)?.id
        }
    }

    /// `length` seconds from the place shown, or as near as possible.
    private func moment(_ length: Double) -> (Double, Double) {
        let length = min(length, duration), start = min(playhead, duration - length)
        return (start, start + length)
    }

    private func addText() {
        stop()
        let (start, end) = moment(4), text = VideoText(start: start, end: end)
        withAnimation(swift) {
            edit.texts.removeAll { $0.words.isEmpty }
            edit.texts.append(text)
            item = text.id
        }
        // Once the field is there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { isTyping = true }
    }

    private func addZoom() {
        stop()
        withAnimation(swift) { if let id = edit.addZoom(at: min(playhead, max(0, duration - Moments.shortest)), length: 3) { item = id } }
    }

    private func addBlur() {
        stop()
        var blur = VideoBlur(start: 0, end: duration)
        // In the part of the game that is seen, and not over the last one.
        let seen = gameFrame(in: edit.format.canvas ?? CGSize(width: ratio, height: 1), isFramed: edit.format != .original), canvas = edit.format.canvas ?? CGSize(width: ratio, height: 1)
        let part = CGRect(x: max(0, -seen.minX / seen.width), y: 0, width: min(1, canvas.width / seen.width), height: 1), step = Double(edit.blurs.count % 4) * 0.06
        blur.frame = CGRect(x: part.midX - part.width * 0.15 + step * part.width, y: 0.4 + step, width: part.width * 0.3, height: 0.2)
        withAnimation(swift) { edit.blurs.append(blur); item = blur.id }
    }

    private func removeItem() {
        guard let item else { return }
        isTyping = false
        withAnimation(swift) {
            edit.texts.removeAll { $0.id == item }
            edit.zooms.removeAll { $0.id == item }
            edit.blurs.removeAll { $0.id == item }
            edit.voices.removeAll { $0.id == item }
            self.item = moments.last?.id
        }
    }

    private func reset() {
        isTyping = false
        let view = edit.view(at: now)
        if view.width < 1, isPlaying || (tool != .zoom && tool != .blur) {
            leftView = view
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { leftView = nil }
        }
        withAnimation(motion) {
            edit = VideoEdit(duration: duration)
            chosen = 0
            item = nil
        }
    }

    // MARK: Options

    @ViewBuilder private var options: some View {
        switch tool {
        case .cut:
            HStack(spacing: 10) {
                Button { cutHere() } label: { Label("Couper ici", systemImage: "scissors") }
                    .buttonStyle(EditorPillStyle()).disabled(!edit.canCut(at: playhead)).arrives(0, from: side)
                Button { removeChosen() } label: { Label("Retirer ce morceau", systemImage: "trash") }
                    .buttonStyle(EditorPillStyle()).disabled(edit.pieces.count < 2).arrives(1, from: side)
                hint(edit.pieces.count < 2 ? "Allez au bon moment, puis coupez." : "Cliquez sur un morceau pour le choisir.").arrives(2, from: side)
            }
        case .format:
            HStack(spacing: 16) {
                SlidingPills(choice: $edit.format.animation(motion), values: [.original, .vertical, .square], titles: ["Format d'origine", "Vertical 9:16", "Carré 1:1"]).arrives(0, from: side)
                if edit.format != .original {
                    HStack(spacing: 16) {
                        SlidingPills(choice: $edit.framing.style.animation(motion), values: [.fill, .whole], titles: ["Remplir l'écran", "Image entière"]).arrives(1)
                        if edit.framing.style == .fill {
                            HStack(spacing: 8) {
                                Text("Gauche")
                                GlideSlider(value: $edit.framing.position, range: 0...1, neutral: 0.5, name: L("Position"), text: "\(Int((edit.framing.position * 100).rounded())) %")
                                Text("Droite")
                            }
                            .font(.callout).lineLimit(1).frame(maxWidth: 300).arrives(2).transition(leaving)
                        }
                    }
                    .transition(leaving)
                }
            }
        case .speed:
            SlidingPills(choice: $edit.speed, values: VideoEdit.speeds,
                         titles: VideoEdit.speeds.map { "\($0.formatted(.number.locale(LanguageManager.shared.locale)))×" })
                .arrives(0, from: 0).frame(maxWidth: .infinity)
        case .zoom:
            HStack(spacing: 14) {
                Button { addZoom() } label: { Label("Zoomer ici", systemImage: "plus.magnifyingglass") }.buttonStyle(EditorPillStyle())
                    .disabled(duration == 0 || !edit.canZoom(at: min(playhead, max(0, duration - Moments.shortest)))).arrives(0, from: side)
                if let zoom = edit.zooms.first(where: { $0.id == item }) {
                    HStack(spacing: 14) {
                        level("Force", Binding(get: { zoom.scale }, set: { value in change(zoom.id) { (z: inout VideoZoom) in z.scale = value } }), VideoZoom.scales,
                              text: { "\($0.formatted(.number.precision(.fractionLength(1)).locale(LanguageManager.shared.locale)))×" }).frame(maxWidth: 270).arrives(1)
                        bin("Retirer ce zoom").arrives(2)
                        hint("Déplacez le cadre sur la vidéo.").arrives(3)
                    }
                    .transition(leaving)
                } else { hint("Le zoom avance et recule en douceur.").arrives(1, from: side).transition(leaving) }
            }
        case .sound:
            HStack(spacing: 14) {
                level("Volume du jeu", $edit.volume, 0...2, neutral: 1).frame(maxWidth: 380).disabled(edit.isMuted).arrives(0, from: side)
                Button { edit.isMuted.toggle() } label: { Label("Muet", systemImage: "speaker.slash") }.buttonStyle(EditorPillStyle(isOn: edit.isMuted))
                    .accessibilityAddTraits(edit.isMuted ? .isSelected : []).arrives(1, from: side)
                Button { edit.fades.toggle() } label: { Text("Fondu au début et à la fin") }.buttonStyle(EditorPillStyle(isOn: edit.fades))
                    .disabled(edit.isMuted).accessibilityAddTraits(edit.fades ? .isSelected : []).arrives(2, from: side)
            }
            .animation(swift, value: edit.isMuted)
            .disabled(sounds.isEmpty)
        case .music: musicOptions
        case .voice: voiceOptions
        case .title: textOptions
        case .filter:
            HStack(spacing: 20) {
                FilterTiles(filter: $edit.filter.animation(swift), samples: samples)
                if edit.filter != .none { level("Force", $edit.filterAmount, 0...1, isStacked: true).frame(width: 130).arrives(0).transition(leaving) }
            }
        case .look: LookPanel(look: $edit.look)
        case .blur: blurOptions
        case .output:
            HStack(spacing: 16) {
                SlidingPills(choice: $edit.output.animation(swift), values: [.full, .light, .gif], titles: ["Pleine qualité", "Léger", "GIF"]).arrives(0, from: side)
                ZStack(alignment: .leading) { hint(outputNote).id(edit.output).arrives(1, from: side).transition(leaving) }
            }
        }
    }

    /// Side the options come from.
    private var side: CGFloat { goesRight ? 26 : -26 }
    /// What arrives does it by itself, one after the other (`arrives`).
    private var leaving: AnyTransition { reduceMotion ? .opacity : .asymmetric(insertion: .identity, removal: .scale(scale: 0.96, anchor: .leading).combined(with: .opacity)) }

    private var blurOptions: some View {
        HStack(spacing: 14) {
            if let following {
                HStack(spacing: 14) {
                    Button { stopFollowing() } label: { Label("Arrêter", systemImage: "stop.fill") }.buttonStyle(EditorPillStyle(isOn: true)).arrives(0)
                    ProgressRing(progress: following).arrives(1)
                    hint("Suivi de la zone, image par image…").arrives(2)
                }
                .transition(leaving)
            } else {
                HStack(spacing: 14) {
                    Button { addBlur() } label: { Label("Cacher une zone", systemImage: "plus") }.buttonStyle(EditorPillStyle()).disabled(duration == 0).arrives(0, from: side)
                    if let blur = edit.blurs.first(where: { $0.id == item }) {
                        HStack(spacing: 14) {
                            SlidingPills(choice: Binding(get: { blur.style }, set: { style in change(blur.id) { (b: inout VideoBlur) in b.style = style } }), values: [.blur, .pixels], titles: ["Flou", "Pixels"]).arrives(1)
                            Button { follow(blur) } label: { Label(blur.path.isEmpty ? "Suivre la zone" : "Suivre à partir d'ici", systemImage: "viewfinder") }.buttonStyle(EditorPillStyle()).arrives(2)
                                .help(L("Ce qui est dans le cadre reste caché, même quand ça bouge."))
                            if !blur.path.isEmpty {
                                Button { withAnimation(swift) { change(blur.id) { (b: inout VideoBlur) in b.frame = b.frame(at: playhead); b.path = [] } } } label: { Label("Zone fixe", systemImage: "pin") }.buttonStyle(EditorPillStyle()).arrives(0).transition(leaving)
                            }
                            bin("Retirer cette zone").arrives(3)
                            hint(blur.path.isEmpty ? "Placez le cadre sur ce que vous voulez cacher." : "La zone bouge avec l'image.").arrives(4)
                        }
                        .transition(leaving)
                    } else { hint("Pratique pour cacher un pseudo ou un message.").arrives(1, from: side).transition(leaving) }
                }
                .transition(leaving)
            }
        }
    }

    private var outputNote: LocalizedStringKey {
        switch edit.output {
        case .full: return "Pour garder la vidéo ou la publier."
        case .light:
            let plan = LightPlan(length: edit.length), size = "\(max(1, Int((plan.bytes / 1_000_000).rounded(.up))))"
            return plan.isUnderLimit ? "\(Int(plan.side))p, environ \(size) Mo : facile à envoyer." : "\(Int(plan.side))p, environ \(size) Mo : coupez la vidéo pour passer sous 10 Mo."
        case .gif: return edit.length > VideoEditor.longestGIF ? "Une image animée, sans le son. Seules les 15 premières secondes sont gardées." : "Une image animée, sans le son."
        }
    }

    private var musicOptions: some View {
        ZStack(alignment: .leading) {
            if let music = edit.music {
                HStack(spacing: 14) {
                    Equalizer(isLively: isPlaying).arrives(0, from: side)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: music.title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.tail)
                        Text(verbatim: L("À partir de %@", RecordingBadge.text(music.from.rounded()))).font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(width: 104, alignment: .leading).arrives(1, from: side)
                    SongBar(music: Binding(get: { edit.music ?? music }, set: { edit.music = $0 }), levels: songLevels, length: edit.length).id(music.url)
                    level("Musique", Binding(get: { edit.music?.volume ?? 0 }, set: { edit.music?.volume = $0 }), 0...1.5, isStacked: true).frame(width: 116).arrives(2, from: side)
                    level("Jeu", gameVolume, 0...2, neutral: 1, isStacked: true).frame(width: 116).arrives(3, from: side)
                    Button { chooseMusic() } label: { Image(systemName: "arrow.triangle.2.circlepath") }.buttonStyle(EditorPillStyle()).help(L("Changer de musique")).accessibilityLabel(L("Changer de musique")).arrives(4, from: side)
                    Button { withAnimation(swift) { edit.music = nil } } label: { Image(systemName: "trash") }.buttonStyle(EditorPillStyle()).help(L("Retirer la musique")).accessibilityLabel(L("Retirer la musique")).arrives(5, from: side)
                }
                .transition(leaving)
            } else {
                HStack(spacing: 14) {
                    Button { chooseMusic() } label: { HStack(spacing: 7) { Equalizer(); Text("Choisir une musique…") } }.buttonStyle(EditorPillStyle()).disabled(isOpeningSong).arrives(0, from: side)
                    if isOpeningSong { ProgressView().controlSize(.small).transition(.opacity) }
                    hint("Prenez un fichier audio sur votre Mac. Vous gardez aussi le son du jeu.").arrives(1, from: side)
                }
                .transition(leaving)
            }
        }
    }

    /// Moving it brings back a game that was muted.
    private var gameVolume: Binding<Double> {
        Binding(get: { edit.isMuted ? 0 : edit.volume }, set: { edit.isMuted = false; edit.volume = $0 })
    }

    private var voiceOptions: some View {
        ZStack(alignment: .leading) {
            if isSpeaking {
                HStack(spacing: 14) {
                    Button { stopSpeaking() } label: { Label("Arrêter", systemImage: "stop.fill") }.buttonStyle(EditorPillStyle(isOn: true)).arrives(0)
                    Text(verbatim: RecordingBadge.text(recorder.seconds)).font(.callout.weight(.semibold).monospacedDigit()).arrives(1)
                    HStack(spacing: 3) {
                        ForEach(recorder.levels.indices, id: \.self) { i in
                            Capsule().fill(Color.red).frame(width: 4, height: 4 + 30 * recorder.levels[i])
                        }
                    }
                    .frame(height: 36).arrives(2).accessibilityHidden(true)
                    hint("Parlez en regardant la vidéo.").arrives(3)
                }
                .transition(leaving)
            } else {
                HStack(spacing: 18) {
                    Button { speak() } label: { Label("Enregistrer ma voix", systemImage: "mic") }.buttonStyle(EditorPillStyle()).disabled(duration == 0).arrives(0, from: side)
                    if edit.voices.isEmpty { hint("Votre voix commence à l'image affichée. Mettez un casque, sinon le micro reprend aussi le son du jeu.").arrives(1, from: side).transition(leaving) } else {
                        HStack(spacing: 18) {
                            level("Voix", $edit.voiceVolume, 0...2, neutral: 1).frame(maxWidth: 230).arrives(1, from: side)
                            level("Jeu sous la voix", $edit.underVoice, 0...1).frame(maxWidth: 290).arrives(2, from: side)
                                .help(L("Le volume du jeu et de la musique pendant que vous parlez."))
                            bin("Retirer cette voix").disabled(item == nil).arrives(3, from: side)
                        }
                        .transition(leaving)
                    }
                }
                .transition(leaving)
            }
        }
        .animation(swift, value: isSpeaking)
    }

    private var textOptions: some View {
        HStack(spacing: 12) {
            if let text = edit.texts.first(where: { $0.id == item }) {
                HStack(spacing: 12) {
                    Button { addText() } label: { Image(systemName: "plus") }.buttonStyle(EditorPillStyle()).disabled(text.words.isEmpty).help(L("Ajouter un texte")).accessibilityLabel(L("Ajouter un texte")).arrives(0, from: side)
                    TextField("Votre texte", text: Binding(get: { text.text }, set: { value in change(text.id) { (t: inout VideoText) in t.text = String(value.prefix(VideoText.longest)) } }))
                        .textFieldStyle(.plain).focused($isTyping)
                        .padding(.horizontal, 12).frame(minWidth: 110, maxWidth: 280).frame(height: 32)
                        .background(Color.white.opacity(isTyping ? 0.2 : 0.12), in: Capsule(style: .circular))
                        .overlay(Capsule(style: .circular).strokeBorder(Color.white.opacity(isTyping ? 0.6 : 0)))
                        .animation(.easeOut(duration: 0.18), value: isTyping)
                        .onSubmit { isTyping = false }.onExitCommand { isTyping = false }.arrives(1, from: side)
                    SlidingPills<VideoText.Place?>(choice: Binding(get: { text.place }, set: { place in withAnimation(motion) { change(text.id) { (t: inout VideoText) in t.place = place } } }),
                                                   values: [.top, .middle, .bottom], titles: ["Haut", "Milieu", "Bas"]).arrives(2, from: side)
                    SlidingPills(choice: Binding(get: { text.size }, set: { size in withAnimation(motion) { change(text.id) { (t: inout VideoText) in t.size = size } } }),
                                 values: VideoText.Size.allCases, titles: ["P", "M", "G"]).arrives(3, from: side)
                    ColourDots(color: Binding(get: { text.color }, set: { color in withAnimation(.easeInOut(duration: 0.25)) { change(text.id) { (t: inout VideoText) in t.color = color } } })).arrives(4, from: side)
                    bin("Retirer ce texte").arrives(5, from: side)
                }
                .transition(leaving)
            } else {
                Button { addText() } label: { Label("Ajouter un texte", systemImage: "plus") }.buttonStyle(EditorPillStyle()).disabled(duration == 0).arrives(0, from: side).transition(leaving)
                hint("Vous pourrez le déplacer à la souris sur la vidéo.").arrives(1, from: side).transition(leaving)
            }
        }
    }

    /// `name`: a key.
    private func bin(_ key: String) -> some View {
        let name = L(key)
        return Button { removeItem() } label: { Image(systemName: "trash") }.buttonStyle(EditorPillStyle()).help(name).accessibilityLabel(name)
    }

    private func hint(_ text: LocalizedStringKey) -> some View { Text(text).font(.callout).foregroundStyle(.white.opacity(0.7)).lineLimit(1).minimumScaleFactor(0.8) }

    /// `key`: of its name.
    private func level(_ key: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, neutral: Double? = nil, isStacked: Bool = false, text: ((Double) -> String)? = nil) -> LevelControl {
        var level = LevelControl(name: LocalizedStringKey(key), spoken: L(key), value: value, range: range, neutral: neutral, isStacked: isStacked)
        if let text { level.text = text }
        return level
    }

    // MARK: Pieces

    /// A piece can only begin on a complete picture: the nearest one, there is one per second.
    private func cutHere() {
        guard let track else { return }
        let places = [playhead, playhead + 1].map { VideoEditor.keyframe(before: min($0, duration), in: track) }.filter { edit.canCut(at: $0) }
        guard let place = places.min(by: { abs($0 - playhead) < abs($1 - playhead) }) else { return }
        stop()
        withAnimation(swift) {
            edit.cut(at: place)
            chosen = edit.piece(at: place)
        }
        seek(place)
    }

    private func removeChosen() {
        stop()
        withAnimation(swift) {
            edit.remove(chosen)
            chosen = min(chosen, edit.pieces.count - 1)
        }
        seek(edit.pieces[chosen].start)
    }

    private func stop() { player?.pause(); band.pause(); isPlaying = false }

    private func load() async {
        let asset = AVURLAsset(url: url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds > 0, let video = try? await asset.loadTracks(withMediaType: .video).first else {
            error = VideoEditor.Failure.unreadable.localizedDescription
            return
        }
        track = video
        if let (size, turn) = try? await video.load(.naturalSize, .preferredTransform) {
            let shown = size.applying(turn)
            if shown.height != 0 { ratio = abs(shown.width / shown.height) }
        }
        duration = seconds
        edit.duration = seconds
        if edit.pieces[0].end == 0 { edit.pieces = [TrimRange(start: 0, end: seconds)] }
        sounds = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if let player { playhead = player.currentTime().seconds } else { player = AVPlayer(playerItem: AVPlayerItem(asset: asset)) }
        show(edit)
        openIfReady()
        if let music = edit.music, songLevels.isEmpty { songLevels = (try? await SongPicture.open(music.url).1) ?? [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 200, height: 112)
        generator.appliesPreferredTrackTransform = true
        for i in 0..<12 {
            guard let picture = try? await generator.image(at: CMTime(seconds: seconds * (Double(i) + 0.5) / 12, preferredTimescale: 600)).image, !Task.isCancelled else { continue }
            strip.append(NSImage(cgImage: picture, size: .zero))
            if samples.isEmpty, i == 5 { samples = await VideoFilter.samples(of: picture) }
        }
    }

    private func seek(_ seconds: Double, exact: Bool = true) {
        let slack = exact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 60_000), toleranceBefore: slack, toleranceAfter: slack)
        playhead = seconds
    }

    private func preview(_ seconds: Double) {
        isTyping = false
        if isPlaying { stop() }
        seek(seconds, exact: false)
    }

    /// The start goes to a place where the copy can really begin: what is shown is what is kept.
    private func snap(isStart: Bool) {
        guard !isTimed else { return seek(playhead) }
        if isStart, let track {
            let start = edit.pieces[chosen].start, limit = chosen > 0 ? edit.pieces[chosen - 1].end : 0
            var place = VideoEditor.keyframe(before: start, in: track)
            // That one belongs to the piece before: the next one, or no gap at all.
            if place < limit, start > limit { place = VideoEditor.keyframe(before: min(start + 1, duration), in: track) }
            if place > edit.pieces[chosen].end - TrimRange.shortest { place = limit }
            withAnimation(swift) { edit.moveStart(chosen, to: place) }
        }
        let piece = edit.pieces[chosen]
        seek(isStart ? piece.start : max(piece.start, piece.end - 0.05))
    }

    private func togglePlay() {
        guard let player, saving == nil, following == nil else { return }
        if isPlaying { return stop() }
        if case .counting = recorder.phase { return stopSpeaking() }
        let now = player.currentTime().seconds
        if now >= (edit.pieces.last?.end ?? 0) - 0.1 { seek(edit.pieces[0].start) }
        else if let next = edit.pieces.first(where: { now < $0.end - 0.02 }), now < next.start - 0.05 { seek(next.start) }
        band.play(at: edit.copyTime(playhead))
        player.rate = Float(edit.speed)
        isPlaying = true
    }

    /// Goes over what was removed, and stops at the end of the last piece.
    private func followPlayhead() async {
        while isPlaying, !Task.isCancelled, let player {
            let now = player.currentTime().seconds, kept = edit.kept
            playhead = now
            if let i = kept.lastIndex(where: { now >= $0.start - 0.05 }), now >= kept[i].end - 0.02 {
                if i + 1 < kept.count {
                    await player.seek(to: CMTime(seconds: kept[i + 1].start, preferredTimescale: 60_000), toleranceBefore: .zero, toleranceAfter: .zero)
                } else {
                    stop()
                }
            } else if player.timeControlStatus == .playing { band.keepUp(with: edit.copyTime(now)) }
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    // MARK: Music and voice

    private func chooseMusic() {
        stop()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = L("Choisissez une musique pour la vidéo.")
        panel.prompt = L("Choisir")
        guard panel.runModal() == .OK, let file = panel.url else { return }
        error = nil
        withAnimation(swift) { isOpeningSong = true }
        Task {
            do {
                let (music, levels) = try await SongPicture.open(file)
                songLevels = levels
                withAnimation(swift) { edit.music = music }
            } catch { self.error = L("Impossible d'ouvrir la musique : %@", error.localizedDescription) }
            withAnimation(swift) { isOpeningSong = false }
        }
    }

    /// 3, 2, 1, then the video plays while the voice is recorded.
    private func speak() {
        stop()
        error = nil
        speaking = Task {
            guard await VoiceRecorder.isAllowed() else {
                error = L("DualStream n'a pas accès au micro. Autorisez-le dans Réglages Système › Confidentialité et sécurité › Microphone.")
                return
            }
            guard await recorder.count(), !Task.isCancelled else { return }
            do {
                try recorder.start()
                togglePlay()
                speechStart = playhead
                // The game stays under the voice, which would hear it.
                player?.volume = 0.3
                band.player.volume = 0.3
            } catch { self.error = L("Impossible d'enregistrer la voix : %@", error.localizedDescription) }
        }
    }

    /// The thing in the frame is looked for in every image: after this one, then before it if it was never followed.
    private func follow(_ blur: VideoBlur) {
        stop()
        error = nil
        let start = min(max(playhead, blur.start), blur.end), frame = blur.frame(at: start), isNew = blur.path.isEmpty, file = url
        let whole = max(0.1, blur.end - (isNew ? blur.start : start))
        withAnimation(swift) { following = 0 }
        let found = FoundPoints()
        // The video and the frame go along with the search, a few times per second: redrawing for each image would freeze the page.
        let show = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 90_000_000)
                let points = found.takeAll()
                guard !Task.isCancelled, let last = points.last else { continue }
                withAnimation(reduceMotion ? nil : .linear(duration: 0.1)) {
                    change(blur.id) { (b: inout VideoBlur) in b.path = (b.path + points).sorted { $0.time < $1.time } }
                    following = min(1, max(following ?? 0, Double(found.count) / 30 / whole))
                }
                seek(last.time, exact: false)
            }
        }
        search = Task {
            var lost: Double?, all = blur
            do {
                for (end, isAfter) in [(blur.end, true), (blur.start, false)] where isAfter || isNew {
                    let result = try await VideoTracker.follow(file, frame, from: start, to: end) { found.add($0) }
                    all.follow(result.points)
                    if isAfter { lost = result.lostAt }
                }
            } catch is CancellationError {} catch { self.error = L("Impossible de suivre la zone : %@", error.localizedDescription) }
            show.cancel()
            // Stopped in the middle: as it was before.
            let path = all.path
            change(blur.id) { (b: inout VideoBlur) in b.path = Task.isCancelled ? blur.path : path }
            withAnimation(swift) { following = nil }
            seek(lost ?? start)
            if let lost { error = L("DualStream a perdu la zone à %@. Replacez le cadre, puis cliquez sur « Suivre à partir d'ici ».", RecordingBadge.text(lost)) }
        }
    }

    private func stopFollowing() { search?.cancel() }

    private func stopSpeaking() {
        speaking?.cancel()
        if isPlaying { stop() } else { finishVoice() }
    }

    private func finishVoice() {
        player?.volume = 1
        band.player.volume = 1
        guard isSpeaking, let (file, length) = recorder.finish() else { return }
        let voice = VideoVoice(url: file, start: speechStart, length: length)
        withAnimation(swift) { edit.voices.append(voice); item = voice.id }
    }

    // MARK: Files

    /// A flash, then the picture goes into the button.
    private func keepPicture() {
        isTyping = false
        stop()
        error = nil
        withAnimation(.easeOut(duration: 0.06)) { isFlashing = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { withAnimation(.easeOut(duration: 0.55)) { isFlashing = false } }
        let edit = edit, playhead = playhead
        Task {
            do {
                let (_, picture) = try await VideoEditor.savePicture(of: url, edit, at: playhead)
                NotificationCenter.default.post(name: .captureSaved, object: nil)
                if !reduceMotion {
                    shot = Shot(picture: picture)
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    withAnimation(.spring(response: 0.6, dampingFraction: 0.9)) { shot?.isLeaving = true }
                    try? await Task.sleep(nanoseconds: 480_000_000)
                    withAnimation(.easeOut(duration: 0.12)) { shot = nil }
                }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.55)) { isShotKept = true }
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                withAnimation(swift) { isShotKept = false }
            } catch { self.error = L("Impossible d'enregistrer la photo : %@", error.localizedDescription) }
        }
    }

    private func cancel() {
        if let saving { saving.cancel() } else if isSpeaking { stopSpeaking() } else if following != nil { stopFollowing() } else { stop(); close(onCancel) }
    }

    private func save() {
        isTyping = false
        stop()
        error = nil
        progress = 0
        var plain = VideoEdit(duration: duration)
        plain.pieces = edit.pieces
        let edit = edit, isOnlyCut = !edit.changesPicture && !edit.changesSound && !edit.isMuted
        plain.format = .vertical
        plain.framing = edit.framing
        let output: URL
        do {
            output = edit.output == .gif ? try CaptureLibrary.pictureURL(of: url, at: 0, type: "gif")
                : CaptureLibrary.copyURL(of: url, suffix: edit.output == .light ? L("(léger)") : isOnlyCut ? L("(coupé)") : edit == plain ? L("(vertical)") : L("(modifié)"))
        } catch { self.error = L("Impossible d'enregistrer la copie : %@", error.localizedDescription); return }
        saving = Task {
            do {
                try await VideoEditor.export(url, edit, as: output) { value in
                    Task { @MainActor in withAnimation(.easeOut(duration: 0.25)) { progress = max(progress, value) } }
                }
                withAnimation(.easeOut(duration: 0.2)) { progress = 1 }
                try? await Task.sleep(nanoseconds: 220_000_000)
                saving = nil
                close { onSaved(output) }
            } catch {
                saving = nil
                if !(error is CancellationError) { self.error = L("Impossible d'enregistrer la copie : %@", error.localizedDescription) }
            }
        }
    }
}

/// The tools; the white behind the one in use slides to the next one.
private struct ToolTabs: View {
    @Binding var tool: VideoEditorView.Tool
    let used: Set<VideoEditorView.Tool>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: VideoEditorView.Tool?

    var body: some View {
        HStack(spacing: 5) {
            ForEach(Array(VideoEditorView.Tool.allCases.enumerated()), id: \.offset) { i, t in
                Button { tool = t } label: {
                    label(t).foregroundStyle(Color.white)
                        .background(Color.white.opacity(hovered == t ? 0.18 : 0.1), in: RoundedRectangle(cornerRadius: 11))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .onHover { if $0 { hovered = t } else if hovered == t { hovered = nil } }
                .accessibilityAddTraits(tool == t ? .isSelected : [])
                .anchorPreference(key: PillPlaces.self, value: .bounds) { [i: $0] }
            }
        }
        .animation(.easeOut(duration: 0.15), value: hovered)
        // The same row in black on white, seen only through the one in use, as in `SlidingPills`.
        .overlayPreferenceValue(PillPlaces.self) { places in
            GeometryReader { area in
                if let place = VideoEditorView.Tool.allCases.firstIndex(of: tool).flatMap({ places[$0] }).map({ area[$0] }) {
                    HStack(spacing: 5) { ForEach(VideoEditorView.Tool.allCases, id: \.self) { label($0).foregroundStyle(Color.black) } }
                        .frame(width: area.size.width, height: area.size.height)
                        .background(Color.white)
                        .mask(alignment: .topLeading) { RoundedRectangle(cornerRadius: 11).frame(width: place.width, height: place.height).offset(x: place.minX, y: place.minY) }
                        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.82), value: tool)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(MovesAsOne())
    }

    private func label(_ t: VideoEditorView.Tool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: t.symbol).font(.system(size: 15, weight: .medium)).frame(height: 18)
            Text(t.name).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            Circle().frame(width: 5, height: 5).padding(6)
                .scaleEffect(used.contains(t) ? 1 : 0.01).opacity(used.contains(t) ? 1 : 0)
                .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.6), value: used)
        }
    }
}

/// Colours of a text; the ring grows around the chosen one.
struct ColourDots: View {
    @Binding var color: VideoText.Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 3) {
            ForEach(VideoText.Color.allCases, id: \.self) { c in
                Button { color = c } label: {
                    Circle().fill(Color(nsColor: c.color)).frame(width: 15, height: 15)
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 2).padding(-4).scaleEffect(c == color ? 1 : 0.6).opacity(c == color ? 1 : 0))
                        .frame(width: 23, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel(name(c)).accessibilityAddTraits(c == color ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.65), value: color)
    }

    private func name(_ c: VideoText.Color) -> String {
        switch c {
        case .white: return L("Blanc")
        case .yellow: return L("Jaune")
        case .red: return L("Rouge")
        case .pink: return L("Rose")
        case .blue: return L("Bleu")
        case .green: return L("Vert")
        }
    }
}

/// The bars come in once the video is on its way, and leave before it goes back.
struct Entrance: ViewModifier {
    let isIn: Bool, from: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .offset(y: isIn || reduceMotion ? 0 : from)
            .opacity(isIn ? 1 : 0)
            .animation(isIn ? .easeOut(duration: 0.28).delay(reduceMotion ? 0 : 0.2) : .easeOut(duration: 0.12), value: isIn)
    }
}

/// Dark background of the controls laid over the video, readable on any picture.
struct FloatingBar: ViewModifier {
    let radius: CGFloat
    /// 1 = nothing is seen through it.
    var strength = 0.88
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.white)
            .background(Color(red: 0.06, green: 0.07, blue: 0.11).opacity(strength), in: RoundedRectangle(cornerRadius: radius, style: .circular))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .circular).strokeBorder(Color.white.opacity(0.1)))
    }
}

struct WhitePillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold)).foregroundStyle(.black)
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 16).frame(height: 38)
            // Grey, not see-through: the video must not show behind the words.
            .background(Color(white: isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5), in: Capsule(style: .circular))
    }
}

/// A choice of the editing page: white when it is on.
struct EditorPillStyle: ButtonStyle {
    var isOn = false
    func makeBody(configuration: Configuration) -> some View { Content(configuration: configuration, isOn: isOn) }

    private struct Content: View {
        let configuration: Configuration, isOn: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        var body: some View {
            configuration.label
                .font(.callout.weight(.medium)).lineLimit(1).fixedSize()
                .foregroundStyle(isOn ? Color.black : .white)
                .padding(.horizontal, 12).frame(height: 30)
                .background(Color.white.opacity(isOn ? 1 : configuration.isPressed ? 0.28 : isHovered && isEnabled ? 0.2 : 0.12), in: Capsule(style: .circular))
                .contentShape(Capsule(style: .circular))
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { isHovered = $0 }
                .animation(.easeOut(duration: 0.15), value: isHovered)
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
                .animation(.easeInOut(duration: 0.2), value: isOn)
                .animation(.easeOut(duration: 0.2), value: isEnabled)
        }
    }
}

/// Pictures of the video, its pieces, the moments of the tool in use, and two handles to drag.
private struct TrimBar: View {
    /// A text, a zoom, a hidden part or a voice.
    struct Bar: Identifiable { let id: UUID, start: Double, end: Double; var isLive = false }

    let edit: VideoEdit
    let duration: Double, playhead: Double
    let strip: [NSImage]
    /// Between the handles; nil: no handles.
    let frame: TrimRange?
    /// Another one: the handles slide to it. The same one: they follow the hand.
    let frameID: AnyHashable
    let bars: [Bar]
    let chosen: UUID?
    let onScrub: (Double) -> Void
    let onEdge: (_ isStart: Bool, Double) -> Void
    let onRelease: (_ isStart: Bool) -> Void
    let onPick: (UUID) -> Void
    let onMove: (UUID, Double) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Of the bar held, when it was taken.
    @State private var held: Double?
    /// The handles leave from where they were.
    @State private var lastFrame: TrimRange?
    private static let handle: CGFloat = 14

    /// What was removed, and the cuts that remove nothing.
    private var gaps: [TrimRange] {
        (0...edit.pieces.count).map { i in
            TrimRange(start: i == 0 ? 0 : edit.pieces[i - 1].end, end: i == edit.pieces.count ? duration : edit.pieces[i].start)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 2 * Self.handle), height = geo.size.height
            let scale = duration > 0 ? width / duration : 0
            let range = frame ?? lastFrame ?? TrimRange(start: 0, end: duration)
            let left = range.start * scale, right = range.end * scale
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(strip.enumerated()), id: \.offset) { _, picture in
                        Image(nsImage: picture).resizable().scaledToFill().frame(width: width / 12, height: height).clipped().transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.25), value: strip.count)
                .frame(width: width, height: height, alignment: .leading)
                .background(Color.white.opacity(0.06))
                .overlay(alignment: .leading) {
                    // Dark where the video is removed, a line where it is only cut.
                    ZStack(alignment: .leading) {
                        ForEach(Array(gaps.enumerated()), id: \.offset) { i, gap in
                            Color.black.opacity(0.7).frame(width: max(0, (gap.end - gap.start) * scale)).offset(x: gap.start * scale)
                            if i > 0, i < edit.pieces.count, gap.end - gap.start < 0.001 {
                                Color.white.frame(width: 2).offset(x: gap.start * scale - 1).transition(reduceMotion ? .opacity : .scale(scale: 0.01, anchor: .top).combined(with: .opacity))
                            }
                        }
                    }
                    .frame(width: width, alignment: .leading)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim")).onChanged { drag in
                    onScrub(min(max(0, (drag.location.x - Self.handle) / max(scale, 0.001)), duration))
                })
                .accessibilityHidden(true)
                .offset(x: Self.handle)
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.yellow, lineWidth: 3)
                    .frame(width: right - left + 2 * Self.handle).offset(x: left).allowsHitTesting(false)
                    .opacity(frame == nil ? 0 : 1)
                    .animation(slide, value: frameID).animation(slide, value: frame == nil)
                ForEach(bars) { bar(for: $0, scale: scale, height: height) }
                Capsule().fill(Color.white).frame(width: 2).shadow(color: .black.opacity(0.6), radius: 1).offset(x: Self.handle + min(max(playhead, 0), duration) * scale - 1).allowsHitTesting(false)
                Group {
                    handle("chevron.compact.left", L("Début de l'extrait"), range.start) { onEdge(true, $0) } step: { onEdge(true, range.start + $0); onRelease(true) }
                        release: { onRelease(true) } time: { ($0 - Self.handle / 2) / max(scale, 0.001) }.offset(x: left)
                    handle("chevron.compact.right", L("Fin de l'extrait"), range.end) { onEdge(false, $0) } step: { onEdge(false, range.end + $0); onRelease(false) }
                        release: { onRelease(false) } time: { ($0 - Self.handle * 1.5) / max(scale, 0.001) }.offset(x: right + Self.handle)
                }
                .opacity(frame == nil ? 0 : 1).allowsHitTesting(frame != nil).accessibilityHidden(frame == nil)
                .animation(slide, value: frameID).animation(slide, value: frame == nil)
            }
            .coordinateSpace(name: "trim")
        }
        .disabled(duration == 0)
        .onValueChange(of: frame) { if let frame = $0 { lastFrame = frame } }
    }

    private var slide: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86) }

    /// Along the bottom of the pictures: held, it goes along the video.
    private func bar(for bar: Bar, scale: CGFloat, height: CGFloat) -> some View {
        let isChosen = bar.id == chosen, tall: CGFloat = isChosen || bar.isLive ? 14 : 10
        return RoundedRectangle(cornerRadius: 4)
            .fill(bar.isLive ? Color.red : isChosen ? Color.yellow : Color.white.opacity(0.85))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.black.opacity(0.45)))
            .frame(width: max(8, (bar.end - bar.start) * scale), height: tall)
            .contentShape(Rectangle().inset(by: -3))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim")).onChanged { drag in
                if held == nil { held = bar.start; onPick(bar.id) }
                if let held, abs(drag.translation.width) > 2 { onMove(bar.id, held + drag.translation.width / max(scale, 0.001)) }
            }.onEnded { _ in held = nil })
            .offset(x: Self.handle + bar.start * scale, y: (height - tall) / 2 - 4)
            .animation(slide, value: isChosen)
            .transition(reduceMotion ? .opacity : .scale(scale: 0.3, anchor: .bottom).combined(with: .opacity))
            .accessibilityElement().accessibilityLabel(RecordingBadge.text(bar.start)).accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onPick(bar.id) }
    }

    private func handle(_ symbol: String, _ name: String, _ value: Double, move: @escaping (Double) -> Void, step: @escaping (Double) -> Void,
                        release: @escaping () -> Void, time: @escaping (CGFloat) -> Double) -> some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
            .frame(width: Self.handle).frame(maxHeight: .infinity)
            .background(Color.yellow, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim")).onChanged { move(time($0.location.x)) }.onEnded { _ in release() })
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(RecordingBadge.text(value))
            .accessibilityAdjustableAction { step($0 == .increment ? 1.05 : -1) }
    }
}

/// Around the frame while its content is followed: four corners that turn a little and breathe.
private struct Aim: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let wave = sin(timeline.date.timeIntervalSinceReferenceDate * 5) * 0.5 + 0.5
            // The phase stays within one dash and its gap: the system walks through it, and a large one freezes the page.
            RoundedRectangle(cornerRadius: 10).strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [14, 12], dashPhase: (timeline.date.timeIntervalSinceReferenceDate * 40).truncatingRemainder(dividingBy: 26)))
                .padding(reduceMotion ? 0 : 6 * wave).opacity(0.65 + 0.35 * wave)
        }
        .allowsHitTesting(false)
    }
}

struct ProgressRing: View {
    let progress: Double
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 3)
            Circle().trim(from: 0, to: max(0.02, progress)).stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
        }
        .frame(width: 22, height: 22)
        .accessibilityElement().accessibilityValue("\(Int(progress * 100)) %")
    }
}

/// Filled by the search, emptied by the page.
private final class FoundPoints: @unchecked Sendable {
    private let lock = NSLock()
    private var points: [VideoBlur.Point] = []
    private var total = 0
    var count: Int { lock.withLock { total } }
    func add(_ point: VideoBlur.Point) { lock.withLock { points.append(point); total += 1 } }
    func takeAll() -> [VideoBlur.Point] { lock.withLock { defer { points = [] }; return points } }
}

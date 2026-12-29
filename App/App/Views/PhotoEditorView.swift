import SwiftUI

/// The editing page of a picture: the picture as large as the window, the tools floating over it.
struct PhotoEditorView: View {
    let url: URL
    /// Where the picture comes from and goes back to.
    let stage: CaptureStage?
    /// For a collage.
    let others: [URL]
    /// The picture leaves its place (true) or starts to go back (false).
    let onMove: (Bool) -> Void
    let onCancel: () -> Void, onSaved: (URL) -> Void
    @StateObject private var screen = PhotoScreen()
    @State private var edit: PhotoEdit
    /// The one the screen shows: what changed since is one step of the history.
    @State private var followed: PhotoEdit?
    @State private var history = PhotoHistory()
    @State private var mouse: Any?
    @State private var tool: PhotoTool
    @State private var goesRight = true
    /// Mark or hidden part chosen.
    @State private var item: UUID?
    @State private var isShown: Bool
    @State private var isOpen: Bool
    @State private var isClosing = false
    /// Being drawn by the hand; it is in the edit once the mouse is released.
    @State private var draft: PhotoMark?
    @State private var veil: PhotoHidden?
    @State private var rubbed: PhotoStroke?
    @State private var brush = 0.08
    @State private var pointer: CGPoint?
    /// The hand is on the picture: the bars leave the view free.
    @State private var isTouching = false
    /// Room taken by the bars at the bottom of the page.
    @State private var bars = CGSize.zero
    @State private var isCentred = (x: false, y: false)
    @State private var ratio = Ratio.free
    @State private var channel = PhotoCurves.Channel.all
    @State private var shapeKind = PhotoMark.Kind.arrow
    @State private var penKind = PhotoMark.Kind.pen
    @State private var ink = VideoText.Color.red
    @State private var weight = 0.01
    /// Place of the line between before and after, 0...1.
    @State private var split = 0.0
    @State private var isCompared = false
    @State private var shines = 0
    @State private var samples: [VideoFilter: CGImage] = [:]
    @State private var saving: Task<Void, Never>?
    @State private var isCopied = false
    @State private var error: String?
    @FocusState private var isTyping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Ratio: CaseIterable {
        case free, original, wide, tall, square, portrait
        func value(_ size: CGSize) -> Double? {
            switch self {
            case .free: return nil
            case .original: return size.width / size.height
            case .wide: return 16 / 9
            case .tall: return 9 / 16
            case .square: return 1
            case .portrait: return 4 / 5
            }
        }
    }

    /// `edit`, `tool` and `item`: how the page opens, for the tests.
    init(url: URL, edit: PhotoEdit = PhotoEdit(), tool: PhotoTool = .crop, item: UUID? = nil, stage: CaptureStage? = nil, others: [URL] = [], onMove: @escaping (Bool) -> Void = { _ in }, onCancel: @escaping () -> Void, onSaved: @escaping (URL) -> Void) {
        (self.url, self.stage, self.others, self.onMove, self.onCancel, self.onSaved) = (url, stage, others, onMove, onCancel, onSaved)
        _edit = State(initialValue: edit)
        _tool = State(initialValue: tool)
        _item = State(initialValue: item)
        _isShown = State(initialValue: stage == nil)
        _isOpen = State(initialValue: stage == nil)
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 1) }
    /// For what comes, goes or changes place in the bars.
    private var swift: Animation? { reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.38, dampingFraction: 0.86) }
    private var isChanged: Bool { edit != PhotoEdit() }
    private var isBusy: Bool { saving != nil || isClosing || screen.size == .zero }
    private static let topHeight: CGFloat = 38, widest: CGFloat = 940

    // MARK: Page

    /// Everything that says where the picture is.
    private struct Layout {
        var geometry = PhotoGeometry()
        var inner = CGSize.zero, outer = CGSize.zero
        var margins = (side: CGFloat(0), top: CGFloat(0), bottom: CGFloat(0))
        var scale: CGFloat = 1, radius: CGFloat = 12
        var shift = CGSize.zero
        /// What the copy will keep, on the picture: the mark goes in its corner.
        var kept = CGRect.zero
        /// How much higher the mark is shown, so that the bars do not cover it. In the copy it is in the corner.
        var lift: CGFloat = 0
    }

    private func layout(in area: GeometryProxy) -> Layout {
        var l = Layout()
        let size = screen.size == .zero ? CGSize(width: 1920, height: 1080) : screen.size, page = area.frame(in: .global), home = stage?.frame ?? .zero
        if !isOpen, !reduceMotion, home.height > 0 {
            // Opening and closing: from the place of the picture in the gallery, and back to it.
            l.scale = max(home.width / size.width, home.height / size.height)
            (l.inner, l.outer) = (home.size, home.size)
            l.kept = CGRect(origin: .zero, size: home.size)
            l.shift = CGSize(width: home.midX - page.midX, height: home.midY - page.midY)
            return l
        }
        l.geometry = edit.geometry
        let isCutting = tool == .crop
        // The whole picture is there while it is being cut, and nothing covers its edges.
        if isCutting { l.geometry.crop = PhotoGeometry.whole }
        let canvas = l.geometry.canvas(size), m = isCutting ? (side: 0, top: 0, bottom: 0) : edit.border.margins(canvas), whole = CGSize(width: canvas.width + 2 * m.side, height: canvas.height + m.top + m.bottom)
        let top: CGFloat = isCutting ? Self.topHeight + 16 : 0, bottom: CGFloat = isCutting ? 146 : 0
        let room = CGSize(width: max(40, area.size.width - (isCutting ? 24 : 0)), height: max(40, area.size.height - top - bottom))
        l.scale = min(room.width / whole.width, room.height / whole.height)
        l.margins = (m.side * l.scale, m.top * l.scale, m.bottom * l.scale)
        l.inner = CGSize(width: canvas.width * l.scale, height: canvas.height * l.scale)
        l.outer = CGSize(width: whole.width * l.scale, height: whole.height * l.scale)
        l.radius = edit.border.style != .none && !isCutting ? edit.border.radius(canvas) * l.scale : isCutting ? 0 : 12
        // The room left over goes under it, where the tools are.
        l.shift = CGSize(width: 0, height: isCutting ? (top - bottom) / 2 : -(area.size.height - l.outer.height) / 2)
        let c = isCutting ? edit.geometry.crop : PhotoGeometry.whole
        l.kept = CGRect(x: c.minX * l.inner.width, y: c.minY * l.inner.height, width: c.width * l.inner.width, height: c.height * l.inner.height)
        if !isCutting {
            let mark = Watermark.frame(in: l.inner).offsetBy(dx: (area.size.width - l.outer.width) / 2 + l.margins.side, dy: l.margins.top)
            if mark.minX < (area.size.width + bars.width) / 2 { l.lift = max(0, mark.maxY - (area.size.height - bars.height - 12)) }
        }
        return l
    }

    var body: some View {
        GeometryReader { area in
            let l = layout(in: area)
            ZStack {
                board(l).offset(l.shift).opacity(isShown && screen.size != .zero && (isOpen || !reduceMotion) ? 1 : 0)
                VStack(spacing: 10) {
                    topBar.modifier(Entrance(isIn: isOpen, from: -14))
                    Spacer(minLength: 0)
                    if let error {
                        Text(verbatim: error).font(.callout).padding(.horizontal, 14).padding(.vertical, 8).modifier(FloatingBar(radius: 16))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    bottomBar(area.size.width)
                        .background { GeometryReader { b in Color.clear.onAppear { bars = b.size }.onValueChange(of: b.size) { size in withAnimation(swift) { bars = size } } } }
                        .modifier(Entrance(isIn: isOpen, from: 20))
                }
                // Out of the way of the hand.
                .opacity(isTouching ? 0.1 : 1).animation(.easeInOut(duration: 0.22), value: isTouching)
                .allowsHitTesting(isOpen && !isTouching)
                .frame(width: area.size.width, height: area.size.height)
            }
            .frame(width: area.size.width, height: area.size.height)
            .background { keys }
            .animation(motion, value: error)
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
        .task(id: url) { await load() }
        .onAppear { mouse = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in history.close(); return event } }
        .onDisappear { if let mouse { NSEvent.removeMonitor(mouse) }; saving?.cancel(); screen.stop() }
        .onValueChange(of: edit) { follow($0) }
        .onValueChange(of: tool) { _ in leaveTool() }
    }

    private func load() async {
        screen.animation = motion
        screen.onFailure = { problem, base in
            var back = edit
            back.base = base
            history.forget(backTo: back)
            followed = back
            withAnimation(swift) { edit = back; error = problem.localizedDescription }
        }
        do { try await screen.open(url) } catch {
            self.error = PhotoLab.Failure.unreadable.localizedDescription
            if !isShown { onCancel() }
            return
        }
        if followed == nil { followed = edit }
        screen.show(edit, isSmooth: false)
        if !isShown {
            isShown = true
            onMove(true)
            withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = true }
        }
        if let alone = screen.alone {
            let small = await Task.detached { () -> CGImage? in
                let c = CGContext(data: nil, width: 200, height: 112, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                c?.interpolationQuality = .high
                c?.draw(alone, in: PhotoCollage.fill(CGSize(width: alone.width, height: alone.height), CGRect(x: 0, y: 0, width: 200, height: 112)))
                return c?.makeImage()
            }.value
            if let small { samples = await VideoFilter.samples(of: small) }
        }
    }

    private func follow(_ new: PhotoEdit) {
        guard let old = followed, new != old else { return }
        history.note(old, at: CACurrentMediaTime(), isHeld: NSEvent.pressedMouseButtons & 1 != 0)
        render(new, from: old)
    }

    private func render(_ new: PhotoEdit, from old: PhotoEdit) {
        followed = new
        if error != nil, new.base != old.base, new.base != screen.ready { error = nil }
        // A choice goes smoothly to the next one; a slider being moved is followed at once.
        let isChoice = new.filter != old.filter || (new.better == nil) != (old.better == nil) || new.hidden.map(\.id) != old.hidden.map(\.id) || new.hidden.map(\.style) != old.hidden.map(\.style)
            || new.look.distance(old.look) > 0.12 || new.curves.isStraight != old.curves.isStraight
        screen.show(new, isSmooth: isChoice && !reduceMotion)
    }

    private func travel(_ step: (inout PhotoHistory, PhotoEdit) -> PhotoEdit?) {
        guard let old = followed, let next = step(&history, old) else { return }
        isTyping = false
        render(next, from: old)
        withAnimation(motion) {
            edit = next
            if let item, !next.marks.contains(where: { $0.id == item }), !next.hidden.contains(where: { $0.id == item }) { self.item = nil }
        }
    }
    private func undo() { travel { $0.undo($1) } }
    private func redo() { travel { $0.redo($1) } }

    private func leaveTool() {
        isTyping = false
        error = nil
        withAnimation(swift) {
            edit.marks.removeAll(where: \.isEmpty)
            if let chosen = edit.marks.first(where: { $0.id == item }), !tool.kinds.contains(chosen.kind) { item = nil }
            if edit.hidden.contains(where: { $0.id == item }), tool != .hide { item = nil }
        }
        pointer = nil
        if tool == .auto, edit.better == nil { improve() }
    }

    private func pick(_ t: PhotoTool) {
        guard t != tool else { return }
        goesRight = (PhotoTool.allCases.firstIndex(of: t) ?? 0) > (PhotoTool.allCases.firstIndex(of: tool) ?? 0)
        withAnimation(motion) { tool = t; if isCompared { compare() } }
    }

    private func close(_ done: @escaping () -> Void) {
        guard !isClosing else { return }
        isClosing = true
        isTyping = false
        guard stage != nil, isShown else { return done() }
        onMove(false)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = false; isCompared = false; split = 0 }
        // The spring has come to rest: the picture of the gallery takes over at the same place.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.22 : 0.7), execute: done)
    }

    // MARK: Picture

    private func board(_ l: Layout) -> some View {
        ZStack(alignment: .topLeading) {
            backing.frame(width: l.outer.width, height: l.outer.height).clipped()
                .shadow(color: .black.opacity(edit.border.style != .none && isOpen ? 0.35 : 0), radius: 14)
            content(l)
                .frame(width: l.inner.width, height: l.inner.height)
                .clipShape(RoundedRectangle(cornerRadius: l.radius))
                .contentShape(Rectangle())
                .gesture(hand(l))
                .onContinuousHover { phase in if case .active(let p) = phase, tool == .erase { pointer = p } else { pointer = nil } }
                .overlay { if isOpen { handles(l) } }
                .coordinateSpace(name: "stage")
                .offset(x: l.margins.side, y: l.margins.top)
        }
        .frame(width: l.outer.width, height: l.outer.height, alignment: .topLeading)
    }

    private var backing: some View {
        ZStack {
            if isOpen, tool != .crop {
                switch edit.border.style {
                case .none: EmptyView()
                case .white, .polaroid: Color.white.transition(.opacity)
                case .black: Color.black.transition(.opacity)
                case .blurred: ZStack { Color(white: 0.2); BlurredPicture(picture: screen.picture) }.transition(.opacity)
                }
            }
        }
    }

    private func content(_ l: Layout) -> some View {
        let place = PhotoPlace(screen.size, l.geometry, scale: l.scale)
        return ZStack {
            // Behind a character that was cut out.
            if edit.base.backdrop.style == .clear || screen.ready.backdrop.style == .clear { Checkers().transition(.opacity) }
            PlacedPicture(picture: screen.picture, size: screen.size, geometry: l.geometry, scale: l.scale, window: l.inner).id(screen.version).transition(.opacity)
            ZStack {
                ForEach(edit.marks + (draft.map { [$0] } ?? [])) { mark in
                    let b = mark.bounds(place)
                    MarkView(mark: mark, place: place, picture: screen.picture)
                        .transition(reduceMotion || mark.isDrawing ? .opacity : .scale(scale: 0.55, anchor: UnitPoint(x: b.midX / max(l.inner.width, 1), y: b.midY / max(l.inner.height, 1))).combined(with: .opacity))
                }
            }
            .frame(width: l.inner.width, height: l.inner.height)
            // They stay straight while the picture turns: the ones that go leave the place to the others.
            .id("\(edit.geometry.quarters) \(edit.geometry.isFlippedX) \(edit.geometry.isFlippedY)").transition(.opacity)
            .opacity(isOpen && screen.ready.collage == edit.base.collage ? 1 : 0)
            WatermarkBadge(canvas: l.kept.size, isShown: edit.isMarked && isOpen)
                .offset(x: l.kept.midX - l.inner.width / 2, y: l.kept.midY - l.inner.height / 2 - l.lift)
            if let rubbed { rubbing(rubbed, place) }
            if screen.isWorking { Searching().transition(.opacity) }
            Shine(count: shines)
            // Always there, without width: it has to go back to it.
            if let original = screen.original { before(original, l) }
            // Back to the gallery: it is the picture as it was that goes there.
            if let alone = screen.alone, stage != nil {
                Image(decorative: alone, scale: 1).resizable().scaledToFill().frame(width: l.inner.width, height: l.inner.height).clipped()
                    .opacity(isOpen ? 0 : 1).allowsHitTesting(false)
            }
        }
    }

    private func rubbing(_ stroke: PhotoStroke, _ place: PhotoPlace) -> some View {
        Path(PhotoStroke.path(stroke.points.map(place.point)))
            .stroke(Color(red: 1, green: 0.3, blue: 0.35).opacity(0.55), style: StrokeStyle(lineWidth: stroke.width * place.unit, lineCap: .round, lineJoin: .round))
            .transition(.opacity).allowsHitTesting(false)
    }

    private func before(_ original: CGImage, _ l: Layout) -> some View {
        PlacedPicture(picture: screen.picture, other: original, size: screen.size, geometry: l.geometry, scale: l.scale, window: l.inner)
            .mask(alignment: .leading) { Rectangle().frame(width: max(0, l.inner.width * split)) }
            .allowsHitTesting(false)
    }

    // MARK: Hand

    /// What the mouse does on the picture, with the tool in use.
    private func hand(_ l: Layout) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("stage"))
            .onChanged { drag in if !isBusy, !isCompared, isOpen { draw(drag, l) } }
            .onEnded { drag in if !isBusy, !isCompared, isOpen { release(drag, l) } }
    }

    private func draw(_ drag: DragGesture.Value, _ l: Layout) {
        let place = PhotoPlace(screen.size, l.geometry, scale: l.scale), from = place.back(drag.startLocation), to = place.back(drag.location), far = hypot(drag.translation.width, drag.translation.height)
        switch tool {
        case .erase:
            guard !screen.isWorking else { return }
            isTouching = true
            pointer = drag.location
            if rubbed == nil { rubbed = PhotoStroke(points: [from], width: brush) } else if let last = rubbed?.points.last, isApart(place.point(last), drag.location) { rubbed?.points.append(to) }
        case .draw:
            isTouching = true
            if draft == nil { draft = PhotoMark(kind: penKind, points: [from], color: ink, weight: weight) } else if let last = draft?.points.last, isApart(place.point(last), drag.location) { draft?.points.append(to) }
        case .shape where far > 4:
            isTouching = true
            if draft == nil { item = nil; draft = PhotoMark(kind: shapeKind, points: [from], color: ink, weight: weight) }
            if draft?.hasEnds == true { draft?.points = [from, to] } else {
                let (middle, size) = place.kept(CGRect(x: min(drag.startLocation.x, drag.location.x), y: min(drag.startLocation.y, drag.location.y), width: abs(drag.translation.width), height: abs(drag.translation.height)))
                draft?.points = [middle]
                draft?.size = size
            }
        case .hide where far > 4:
            isTouching = true
            let (middle, size) = place.kept(CGRect(x: min(drag.startLocation.x, drag.location.x), y: min(drag.startLocation.y, drag.location.y), width: abs(drag.translation.width), height: abs(drag.translation.height)))
            if veil == nil { veil = PhotoHidden(middle: middle, size: size, style: edit.hidden.last?.style ?? .blur) } else { veil?.middle = middle; veil?.size = size }
        default: break
        }
    }

    private func isApart(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) > 2 }

    private func release(_ drag: DragGesture.Value, _ l: Layout) {
        let place = PhotoPlace(screen.size, l.geometry, scale: l.scale), p = drag.location, far = hypot(drag.translation.width, drag.translation.height)
        isTouching = false
        if let stroke = rubbed {
            edit.base.erased.append(stroke)
            withAnimation(.easeOut(duration: 0.5)) { rubbed = nil }
        } else if let mark = draft {
            // The same one, now in the edit: it does not appear twice.
            edit.marks.append(mark)
            draft = nil
            if !mark.isDrawing { withAnimation(swift) { item = mark.id } }
        } else if let veil {
            self.veil = nil
            if min(veil.size.width, veil.size.height) > PhotoHidden.smallest / 2 { withAnimation(swift) { edit.hidden.append(veil); item = veil.id } }
        } else if far <= 4 {
            isTyping = false
            // A click chooses what is under it, else it adds what the tool adds.
            if let mark = edit.marks.last(where: { !$0.isDrawing && !$0.isEmpty && $0.bounds(place).insetBy(dx: -8, dy: -8).contains(p) }) {
                if let t = PhotoTool.allCases.first(where: { $0.kinds.contains(mark.kind) }) { pick(t) }
                withAnimation(swift) { item = mark.id }
                return
            }
            let spot = place.back(p)
            switch tool {
            case .title: addText(at: spot)
            case .loupe where !edit.marks.contains { $0.kind == .loupe && $0.id == item }: addLoupe(at: spot, place, l)
            default: withAnimation(swift) { edit.marks.removeAll(where: \.isEmpty); item = nil }
            }
        }
    }

    // MARK: Handles

    @ViewBuilder private func handles(_ l: Layout) -> some View {
        let place = PhotoPlace(screen.size, l.geometry, scale: l.scale)
        ZStack {
            if isCompared { divider(l) } else {
                if tool == .crop { cutting(l) }
                if tool == .hide {
                    ForEach(edit.hidden) { h in veilFrame(h, place, l) }
                    if let veil { let b = place.box(veil.middle, veil.size); RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white, lineWidth: 2).frame(width: max(1, b.width), height: max(1, b.height)).position(x: b.midX, y: b.midY).allowsHitTesting(false) }
                }
                if !tool.kinds.isEmpty, let mark = edit.marks.first(where: { $0.id == item }) { markFrame(mark, place, l).id(mark.id).transition(handled(1.05)) }
                if tool == .erase, let pointer, !screen.isWorking {
                    let side = brush * place.unit
                    Circle().strokeBorder(Color.white, lineWidth: 1.5).background(Circle().fill(Color.white.opacity(0.12))).shadow(color: .black.opacity(0.6), radius: 1.5)
                        .frame(width: side, height: side).scaleEffect(rubbed == nil ? 1 : 0.92).animation(.easeOut(duration: 0.15), value: rubbed == nil)
                        .position(pointer).allowsHitTesting(false).transition(.opacity)
                }
                if isCentred.x { Color.yellow.frame(width: 1).frame(maxHeight: .infinity).allowsHitTesting(false).transition(.opacity) }
                if isCentred.y { Color.yellow.frame(height: 1).frame(maxWidth: .infinity).allowsHitTesting(false).transition(.opacity) }
            }
        }
        .frame(width: l.inner.width, height: l.inner.height)
        .animation(swift, value: item)
    }

    /// Handles leave at once: while they fade they would still catch the mouse, and the next stroke would be lost.
    private func handled(_ scale: CGFloat) -> AnyTransition {
        .asymmetric(insertion: reduceMotion ? .opacity : .scale(scale: scale).combined(with: .opacity), removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

    private func divider(_ l: Layout) -> some View {
        let x = l.inner.width * split
        return ZStack {
            Color.white.frame(width: 2, height: l.inner.height).shadow(color: .black.opacity(0.5), radius: 3).position(x: x, y: l.inner.height / 2)
            Image(systemName: "arrow.left.and.right").font(.system(size: 13, weight: .bold)).foregroundStyle(.black).frame(width: 34, height: 34).background(Color.white, in: Circle())
                .shadow(color: .black.opacity(0.4), radius: 4).position(x: x, y: l.inner.height / 2)
            side("Avant").position(x: x - 44, y: l.inner.height / 2 - 34).opacity(split > 0.12 ? 1 : 0)
            side("Après").position(x: x + 44, y: l.inner.height / 2 - 34).opacity(split < 0.88 ? 1 : 0)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("stage")).onChanged { drag in
            let at = min(max(drag.location.x / max(1, l.inner.width), 0), 1)
            if drag.translation == .zero { withAnimation(swift) { split = at } } else { split = at }
        })
        .transition(handled(1))
    }
    private func side(_ name: LocalizedStringKey) -> some View { Text(name).font(.caption.weight(.semibold)).foregroundStyle(.white).padding(.horizontal, 8).frame(height: 20).background(Color.black.opacity(0.65), in: Capsule()) }

    private func cutting(_ l: Layout) -> some View {
        let c = edit.geometry.crop, w = l.inner.width, h = l.inner.height, f = CGRect(x: c.minX * w, y: c.minY * h, width: c.width * w, height: c.height * h)
        return ZStack {
            Shade(hole: f).fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true)).allowsHitTesting(false)
            Thirds().stroke(Color.white.opacity(0.4), lineWidth: 1).frame(width: max(1, f.width), height: max(1, f.height)).position(x: f.midX, y: f.midY).allowsHitTesting(false)
            StageFrame(frame: f, onMove: { p in
                edit.geometry.crop.origin = CGPoint(x: min(max(0, p.x / w - c.width / 2), 1 - c.width), y: min(max(0, p.y / h - c.height / 2), 1 - c.height))
            }, onResize: { corner, p in
                edit.geometry.crop = Self.resized(c, corner, CGPoint(x: p.x / w, y: p.y / h), ratio: ratio.value(edit.geometry.turned(screen.size)).map { $0 * h / w })
            })
        }
        .transition(handled(1.06))
    }

    /// The corner held goes to `p`; the one across does not move. `ratio`: of the frame, in parts of the picture.
    static func resized(_ frame: CGRect, _ corner: CGPoint, _ p: CGPoint, least: CGFloat = PhotoGeometry.smallest, ratio: Double? = nil) -> CGRect {
        let p = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)), fixed = CGPoint(x: corner.x == 0 ? frame.maxX : frame.minX, y: corner.y == 0 ? frame.maxY : frame.minY)
        var width = max(least, corner.x == 0 ? fixed.x - p.x : p.x - fixed.x), height = max(least, corner.y == 0 ? fixed.y - p.y : p.y - fixed.y)
        if let ratio {
            // As large as the hand asks, without leaving the picture.
            let wide = corner.x == 0 ? fixed.x : 1 - fixed.x, tall = corner.y == 0 ? fixed.y : 1 - fixed.y
            width = min(max(width, height * ratio), wide, tall * ratio)
            height = width / ratio
        }
        return CGRect(x: corner.x == 0 ? fixed.x - width : fixed.x, y: corner.y == 0 ? fixed.y - height : fixed.y, width: width, height: height)
    }

    private func veilFrame(_ h: PhotoHidden, _ place: PhotoPlace, _ l: Layout) -> some View {
        let box = place.box(h.middle, h.size), w = l.inner.width, height = l.inner.height
        func put(_ b: CGRect) { let (middle, size) = place.kept(b); change(h.id) { $0.middle = middle; $0.size = size } }
        return StageFrame(frame: box, hasCorners: h.id == item, isDashed: h.id != item, onMove: { p in
            if item != h.id { withAnimation(swift) { item = h.id } }
            isTouching = true
            put(CGRect(x: min(max(-box.width / 2, p.x - box.width / 2), w - box.width / 2), y: min(max(-box.height / 2, p.y - box.height / 2), height - box.height / 2), width: box.width, height: box.height))
        }, onResize: { corner, p in
            isTouching = true
            put(Self.box(box, corner, p, least: 12))
        }, onEnd: { isTouching = false; withAnimation(swift) { item = h.id } })
        .transition(handled(1.1))
    }

    /// In points, free to leave the picture.
    private static func box(_ frame: CGRect, _ corner: CGPoint, _ p: CGPoint, least: CGFloat) -> CGRect {
        let left = corner.x == 0 ? min(p.x, frame.maxX - least) : frame.minX, right = corner.x == 1 ? max(p.x, frame.minX + least) : frame.maxX
        let top = corner.y == 0 ? min(p.y, frame.maxY - least) : frame.minY, low = corner.y == 1 ? max(p.y, frame.minY + least) : frame.maxY
        return CGRect(x: left, y: top, width: right - left, height: low - top)
    }

    private func markFrame(_ mark: PhotoMark, _ place: PhotoPlace, _ l: Layout) -> some View {
        let b = mark.bounds(place)
        return ZStack {
            StageFrame(frame: b, hasCorners: !mark.hasEnds, isDashed: true, onMove: { p in move(mark, from: b, to: p, place, l) }, onResize: { corner, p in
                isTouching = true
                if mark.kind == .box || mark.kind == .oval {
                    let (middle, size) = place.kept(Self.box(b, corner, p, least: 8))
                    changeMark(mark.id) { $0.points = [middle]; $0.size = size }
                } else {
                    // The middle stays: it grows with the distance from it.
                    let k = hypot(p.x - b.midX, p.y - b.midY) / max(1, hypot(b.width, b.height) / 2), least = 0.03 / mark.size.height, most = 0.9 / mark.size.height, s = min(max(k, least), most)
                    changeMark(mark.id) { $0.size = CGSize(width: $0.size.width * s, height: $0.size.height * s) }
                }
            }, onEnd: { isTouching = false; withAnimation(.easeOut(duration: 0.2)) { isCentred = (false, false) } })
            // An arrow is held by its ends.
            .opacity(mark.hasEnds ? 0.3 : 1)
            if mark.hasEnds || mark.kind == .loupe {
                ForEach(mark.hasEnds ? [0, 1] : [0], id: \.self) { i in
                    StageFrame.Corner(onDrag: { p in isTouching = true; changeMark(mark.id) { $0.points[i] = place.back(p) } }, onEnd: { isTouching = false }).position(place.point(mark.points[i]))
                }
            }
        }
    }

    private func move(_ mark: PhotoMark, from b: CGRect, to p: CGPoint, _ place: PhotoPlace, _ l: Layout) {
        isTouching = true
        var p = CGPoint(x: min(max(p.x, 0), l.inner.width), y: min(max(p.y, 0), l.inner.height)), near = (x: false, y: false)
        if mark.kind == .text || mark.kind == .sticker {
            if abs(p.x - l.inner.width / 2) < 7 { p.x = l.inner.width / 2; near.x = true }
            if abs(p.y - l.inner.height / 2) < 7 { p.y = l.inner.height / 2; near.y = true }
        }
        if near != isCentred {
            if near.x && !isCentred.x || near.y && !isCentred.y { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            withAnimation(.easeOut(duration: 0.12)) { isCentred = near }
        }
        let dx = p.x - b.midX, dy = p.y - b.midY
        changeMark(mark.id) { m in
            // A magnifier goes on looking at the same thing.
            for i in m.points.indices where m.kind != .loupe || i == 1 { let q = place.point(m.points[i]); m.points[i] = place.back(CGPoint(x: q.x + dx, y: q.y + dy)) }
        }
    }

    private func change(_ id: UUID, _ f: (inout PhotoHidden) -> Void) { if let i = edit.hidden.firstIndex(where: { $0.id == id }) { f(&edit.hidden[i]) } }
    private func changeMark(_ id: UUID, _ f: (inout PhotoMark) -> Void) { if let i = edit.marks.firstIndex(where: { $0.id == id }) { f(&edit.marks[i]) } }

    // MARK: Adding

    /// The middle of what is kept, a little lower for each thing already there.
    private var middle: CGPoint {
        let g = edit.geometry, place = PhotoPlace(screen.size, g), c = g.canvas(screen.size), n = Double(edit.marks.filter { !$0.isDrawing }.count % 5)
        return place.back(CGPoint(x: c.width * (0.5 + n * 0.02), y: c.height * (0.42 + n * 0.05)))
    }

    private func add(_ mark: PhotoMark) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.62)) { edit.marks.removeAll(where: \.isEmpty); edit.marks.append(mark); item = mark.id }
    }
    private func addText(at p: CGPoint) {
        add(PhotoMark(kind: .text, points: [p], color: edit.marks.last { $0.kind == .text }?.color ?? .white, look: edit.marks.last { $0.kind == .text }?.look ?? .plain))
        DispatchQueue.main.async { isTyping = true }
    }
    private func addSticker(_ words: String) {
        var mark = PhotoMark(kind: .sticker, points: [middle], words: words)
        mark.size.height = PhotoMark.badges.contains(words) ? 0.13 : 0.18
        add(mark)
    }
    private func addLoupe(at p: CGPoint, _ place: PhotoPlace, _ l: Layout) {
        var mark = PhotoMark(kind: .loupe, points: [p, p])
        mark.size = CGSize(width: 0.36, height: 0.36)
        // Beside what it looks at, on the side that has more room.
        let at = place.point(p), half = 0.18 * place.unit, away = half * 1.9
        mark.points[1] = place.back(CGPoint(x: at.x < l.inner.width / 2 ? min(at.x + away, l.inner.width - half) : max(at.x - away, half), y: min(max(at.y, half * 1.1), max(l.inner.height - half * 1.1, half))))
        add(mark)
    }
    private func removeItem() {
        withAnimation(swift) { edit.marks.removeAll { $0.id == item }; edit.hidden.removeAll { $0.id == item }; item = nil }
        isTyping = false
    }

    private func improve() {
        Task {
            guard let plain = await screen.lab.plain() else { return }
            let better = await Task.detached { VideoLook.better(for: plain) }.value
            shines += 1
            edit.better = better
        }
    }

    private func compare() {
        isTyping = false
        if isCompared { withAnimation(motion) { isCompared = false; split = 0 } } else { withAnimation(motion) { isCompared = true; split = 0.5 } }
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 8) {
            RoundTool(symbol: "xmark", name: L("Annuler"), wink: .turn(90)) { if let saving { saving.cancel() } else { close(onCancel) } }
                // While a text is written, Escape belongs to it.
                .keyboardShortcut(isTyping ? nil : .cancelAction)
            RoundTool(symbol: "arrow.uturn.backward", name: L("Revenir en arrière"), wink: .turn(-40)) { undo() }.keyboardShortcut(isTyping ? nil : KeyboardShortcut("z")).disabled(history.past.isEmpty || isBusy)
            RoundTool(symbol: "arrow.uturn.forward", name: L("Refaire"), wink: .turn(40)) { redo() }.keyboardShortcut(isTyping ? nil : KeyboardShortcut("z", modifiers: [.command, .shift])).disabled(history.future.isEmpty || isBusy)
            Button { reset() } label: {
                Text("Rétablir l'original").font(.callout.weight(.medium)).lineLimit(1).fixedSize().padding(.horizontal, 14).frame(height: 38).modifier(FloatingBar(radius: 19)).contentShape(Capsule())
            }
            .buttonStyle(PressableStyle())
            .scaleEffect(isChanged || reduceMotion ? 1 : 0.92, anchor: .leading).opacity(isChanged ? 1 : 0).disabled(!isChanged || isBusy).accessibilityHidden(!isChanged)
            .animation(swift, value: isChanged)
            Spacer()
            RoundTool(symbol: "square.split.2x1", name: L("Comparer avant et après"), wink: .flip, isOn: isCompared) { compare() }.disabled(!isChanged || isBusy)
            Button { save() } label: { Text(saving == nil ? "Enregistrer une copie" : "Enregistrement…") }
                .buttonStyle(WhitePillStyle()).disabled(!isChanged || isBusy)
                .help(L("La photo d'origine n'est pas modifiée."))
        }
        .frame(height: Self.topHeight)
    }

    private func reset() {
        isTyping = false
        withAnimation(motion) { edit = PhotoEdit(); item = nil; ratio = .free; if isCompared { compare() } }
    }

    private var used: Set<PhotoTool> {
        var used = Set<PhotoTool>()
        if edit.geometry != PhotoGeometry() { used.insert(.crop) }
        if edit.better != nil { used.insert(.auto) }
        if edit.filter != .none { used.insert(.filter) }
        if edit.look != VideoLook() { used.insert(.look) }
        if !edit.curves.isStraight { used.insert(.curves) }
        if edit.base.backdrop.style != .none { used.insert(.backdrop) }
        if !edit.base.erased.isEmpty { used.insert(.erase) }
        if !edit.hidden.isEmpty { used.insert(.hide) }
        for t in PhotoTool.allCases where edit.marks.contains(where: { t.kinds.contains($0.kind) && !$0.isEmpty }) { used.insert(t) }
        if edit.border.style != .none { used.insert(.border) }
        if !edit.base.collage.others.isEmpty { used.insert(.collage) }
        if edit.isDoubled || edit.format != .png { used.insert(.output) }
        return used
    }

    private func bottomBar(_ width: CGFloat) -> some View {
        VStack(spacing: 8) {
            ZStack {
                options(min(width, Self.widest)).id(tool)
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)), removal: .opacity.combined(with: .offset(x: goesRight ? -24 : 24))))
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .frame(maxWidth: min(width, Self.widest)).fixedSize(horizontal: true, vertical: true)
            .modifier(FloatingBar(radius: 22, strength: 0.95))
            .clipShape(RoundedRectangle(cornerRadius: 22))
            PhotoToolBar(tool: Binding(get: { tool }, set: { pick($0) }), used: used, isNarrow: width < 820).frame(maxWidth: Self.widest)
        }
        .disabled(isBusy)
        .foregroundStyle(.white)
    }

    private var side: CGFloat { goesRight ? 22 : -22 }

    @ViewBuilder private func options(_ width: CGFloat) -> some View {
        let room = width - 28
        switch tool {
        case .crop: cropOptions(room)
        case .auto: autoOptions
        case .filter:
            VStack(spacing: 4) {
                FilterTiles(filter: $edit.filter, samples: samples).frame(width: room - 20, height: 50)
                if edit.filter != .none { level("Intensité", $edit.filterAmount, 0...1, neutral: 1).frame(width: 320).transition(.opacity.combined(with: .move(edge: .bottom))) }
            }
            .animation(swift, value: edit.filter == .none)
        case .look: LookPanel(look: $edit.look).frame(width: room, height: 44)
        case .curves: curveOptions
        case .backdrop: backdropOptions
        case .erase:
            row {
                level("Taille", $brush, 0.02...0.25).frame(width: 260).arrives(0, from: side)
                if screen.isWorking { waiting("Effacement…") } else { hint("Peignez ce que vous voulez effacer.").arrives(1, from: side) }
            }
        case .hide: hideOptions
        case .title: textOptions(room)
        case .shape: shapeOptions
        case .draw: penOptions
        case .sticker: stickerOptions(room)
        case .loupe: loupeOptions
        case .border: borderOptions(room)
        case .collage: collageOptions(room)
        case .output: outputOptions
        }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View { HStack(spacing: 12) { content() }.frame(height: 38) }
    private func hint(_ text: LocalizedStringKey) -> some View { Text(text).font(.callout).foregroundStyle(.white.opacity(0.75)).lineLimit(1).fixedSize() }
    private func waiting(_ text: LocalizedStringKey) -> some View { HStack(spacing: 8) { ProgressView().controlSize(.small); hint(text) }.transition(.opacity) }
    private func bin(_ key: String) -> some View {
        let name = L(key)
        return Button { removeItem() } label: { Image(systemName: "trash") }.buttonStyle(EditorPillStyle()).help(name).accessibilityLabel(name)
    }
    private func icon(_ symbol: String, _ key: String, isOn: Bool = false, _ action: @escaping () -> Void) -> some View {
        let name = L(key)
        return Button { withAnimation(motion) { action() } } label: { Image(systemName: symbol) }.buttonStyle(EditorPillStyle(isOn: isOn)).help(name).accessibilityLabel(name)
    }
    private func level(_ key: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, neutral: Double? = nil, text: ((Double) -> String)? = nil) -> LevelControl {
        var level = LevelControl(name: LocalizedStringKey(key), spoken: L(key), value: value, range: range, neutral: neutral)
        level.text = text ?? { "\(Int((($0 - range.lowerBound) / (range.upperBound - range.lowerBound) * 100).rounded())) %" }
        return level
    }

    private func cropOptions(_ room: CGFloat) -> some View {
        row {
            SlidingPills(choice: Binding(get: { ratio }, set: { next in
                withAnimation(motion) { ratio = next; if let r = next.value(edit.geometry.turned(screen.size)) { edit.geometry.cut(to: r, of: screen.size) } }
            }), values: Ratio.allCases, titles: ["Libre", "Original", "16:9", "9:16", "1:1", "4:5"]).arrives(0, from: side)
            level("Redresser", $edit.geometry.tilt, PhotoGeometry.tilts, neutral: 0) { "\(Int($0.rounded()))°" }.frame(width: max(170, min(260, room - 610))).arrives(1, from: side)
            HStack(spacing: 6) {
                icon("rotate.right", "Tourner") { edit.geometry.turnRight(); ratio = .free }
                icon("arrow.left.and.right.righttriangle.left.righttriangle.right", "Miroir horizontal") { edit.geometry.flip(vertically: false) }
                icon("arrow.up.and.down.righttriangle.up.righttriangle.down", "Miroir vertical") { edit.geometry.flip(vertically: true) }
            }.arrives(2, from: side)
        }
    }

    private var autoOptions: some View {
        row {
            if edit.better != nil {
                level("Intensité", $edit.betterAmount, 0...1, neutral: 1).frame(width: 300).arrives(0, from: side)
                Button { edit.better = nil; edit.betterAmount = 1 } label: { Text("Retirer") }.buttonStyle(EditorPillStyle()).arrives(1, from: side)
            } else {
                Button { improve() } label: { Label("Améliorer", systemImage: "wand.and.stars") }.buttonStyle(EditorPillStyle()).arrives(0, from: side)
                hint("Règle la lumière et les couleurs pour vous.").arrives(1, from: side)
            }
        }
        .animation(swift, value: edit.better == nil)
    }

    private var curveOptions: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SlidingPills(choice: $channel, values: PhotoCurves.Channel.allCases, titles: ["Tout", "Rouge", "Vert", "Bleu"]).arrives(0, from: side)
                Text("Cliquez sur la ligne pour ajouter un point, puis tirez-le. Un double-clic le retire.").font(.callout).foregroundStyle(.white.opacity(0.75)).frame(width: 250, alignment: .leading).arrives(1, from: side)
                Button { withAnimation(swift) { edit.curves[channel] = PhotoCurve() } } label: { Text("Ligne droite") }.buttonStyle(EditorPillStyle()).disabled(edit.curves[channel].isStraight).arrives(2, from: side)
            }
            CurveBox(curve: $edit.curves[channel], color: [Color.white, .red, .green, Color(red: 0.35, green: 0.6, blue: 1)][channel.rawValue])
                .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.85), value: channel).arrives(1, from: side)
        }
        .padding(.vertical, 6)
    }

    private var backdropOptions: some View {
        row {
            SlidingPills(choice: Binding(get: { edit.base.backdrop.style }, set: { edit.base.backdrop.style = $0 }), values: PhotoBackdrop.Style.allCases, titles: ["Normal", "Flou", "Gris", "Transparent", "Blanc", "Noir"]).arrives(0, from: side)
            if screen.isWorking { waiting("Recherche du personnage…") } else if edit.base.backdrop.style == .blur {
                level("Flou", $edit.base.backdrop.amount, 0...1).frame(width: 220).transition(.opacity)
            } else if edit.base.backdrop.style == .none { hint("Détache le personnage du décor.").arrives(1, from: side) }
        }
        .animation(swift, value: edit.base.backdrop.style)
    }

    private var hideOptions: some View {
        row {
            Button {
                let place = PhotoPlace(screen.size, edit.geometry), c = edit.geometry.canvas(screen.size), (m, s) = place.kept(CGRect(x: c.width * 0.36, y: c.height * 0.4, width: c.width * 0.28, height: c.height * 0.14))
                let new = PhotoHidden(middle: m, size: s, style: edit.hidden.last?.style ?? .blur)
                withAnimation(swift) { edit.hidden.append(new); item = new.id }
            } label: { Label("Cacher une zone", systemImage: "plus") }.buttonStyle(EditorPillStyle()).arrives(0, from: side)
            if let h = edit.hidden.first(where: { $0.id == item }) {
                SlidingPills(choice: Binding(get: { h.style }, set: { style in change(h.id) { $0.style = style } }), values: VideoBlur.Style.allCases, titles: ["Flou", "Pixels"]).arrives(1, from: side)
                bin("Retirer cette zone").arrives(2, from: side)
            } else { hint("Ou tracez un cadre sur la photo.").arrives(1, from: side) }
        }
    }

    private func textOptions(_ room: CGFloat) -> some View {
        row {
            if let text = edit.marks.first(where: { $0.id == item && $0.kind == .text }) {
                TextField("Votre texte", text: Binding(get: { text.words }, set: { value in changeMark(text.id) { $0.words = String(value.prefix(PhotoMark.longest)) } }))
                    .textFieldStyle(.plain).focused($isTyping).padding(.horizontal, 12).frame(width: room > 830 ? 210 : 110, height: 32)
                    .background(Color.white.opacity(isTyping ? 0.2 : 0.12), in: Capsule(style: .circular)).overlay(Capsule(style: .circular).strokeBorder(Color.white.opacity(isTyping ? 0.6 : 0)))
                    .animation(.easeOut(duration: 0.18), value: isTyping)
                    .onSubmit { isTyping = false }.onExitCommand { isTyping = false }.arrives(0, from: side)
                SlidingPills(choice: Binding(get: { text.look }, set: { look in changeMark(text.id) { $0.look = look } }), values: PhotoMark.Look.allCases, titles: ["Simple", "Étiquette", "Contour"]).arrives(1, from: side)
                colours(of: text).arrives(2, from: side)
                turning(text, room > 830 ? 190 : 165).arrives(3, from: side)
                bin("Retirer ce texte").arrives(4, from: side)
            } else {
                Button { addText(at: middle) } label: { Label("Ajouter un texte", systemImage: "plus") }.buttonStyle(EditorPillStyle()).arrives(0, from: side)
                hint("Ou cliquez sur la photo, là où vous voulez écrire.").arrives(1, from: side)
            }
        }
    }

    private func colours(of mark: PhotoMark) -> some View {
        ColourDots(color: Binding(get: { mark.color }, set: { c in ink = c; withAnimation(.easeInOut(duration: 0.25)) { changeMark(mark.id) { $0.color = c } } }))
    }
    private func turning(_ mark: PhotoMark, _ width: CGFloat = 190) -> some View {
        level("Rotation", Binding(get: { mark.turn }, set: { v in changeMark(mark.id) { $0.turn = v } }), -180...180, neutral: 0) { "\(Int($0.rounded()))°" }.frame(width: width)
    }

    private var shapeOptions: some View {
        let mark = edit.marks.first { $0.id == item && tool.kinds.contains($0.kind) }
        return row {
            SlidingPills(choice: Binding(get: { mark?.kind ?? shapeKind }, set: { kind in shapeKind = kind; withAnimation(swift) { item = nil } }), values: [.arrow, .line, .box, .oval], titles: ["Flèche", "Ligne", "Rectangle", "Ovale"]).arrives(0, from: side)
            ColourDots(color: Binding(get: { mark?.color ?? ink }, set: { c in ink = c; if let mark { changeMark(mark.id) { $0.color = c } } })).arrives(1, from: side)
            level("Épaisseur", Binding(get: { mark?.weight ?? weight }, set: { v in weight = v; if let mark { changeMark(mark.id) { $0.weight = v } } }), PhotoMark.weights) .frame(width: 210).arrives(2, from: side)
            if let mark {
                if !mark.hasEnds { icon("square.fill", "Remplir", isOn: mark.isFilled) { changeMark(mark.id) { $0.isFilled.toggle() } }.transition(.opacity) }
                bin("Retirer cette forme").transition(.opacity)
            } else { hint("Tracez-la sur la photo.").transition(.opacity) }
        }
    }

    private var penOptions: some View {
        row {
            SlidingPills(choice: $penKind, values: [.pen, .marker], titles: ["Crayon", "Surligneur"]).arrives(0, from: side)
            ColourDots(color: $ink).arrives(1, from: side)
            level("Épaisseur", $weight, PhotoMark.weights).frame(width: 230).arrives(2, from: side)
            Button { withAnimation(swift) { if let i = edit.marks.lastIndex(where: \.isDrawing) { edit.marks.remove(at: i) } } } label: { Label("Dernier trait", systemImage: "trash") }.buttonStyle(EditorPillStyle())
                .disabled(!edit.marks.contains(where: \.isDrawing)).help(L("Retirer le dernier trait")).arrives(3, from: side)
        }
    }

    private func stickerOptions(_ room: CGFloat) -> some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array((PhotoMark.badges + PhotoMark.emoji).enumerated()), id: \.offset) { i, words in
                        StickerButton(words: words) { addSticker(words) }.arrives(min(i, 16), from: side)
                    }
                }
            }
            .frame(width: min(room, 880), height: 40)
            if let mark = edit.marks.first(where: { $0.id == item && $0.kind == .sticker }) {
                HStack(spacing: 14) {
                    turning(mark)
                    if PhotoMark.badges.contains(mark.words) { colours(of: mark) }
                    bin("Retirer ce sticker")
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(swift, value: item)
    }

    private var loupeOptions: some View {
        row {
            if let mark = edit.marks.first(where: { $0.id == item && $0.kind == .loupe }) {
                level("Zoom", Binding(get: { mark.zoom }, set: { v in changeMark(mark.id) { $0.zoom = v } }), PhotoMark.zooms) { String(format: "×%.1f", $0) }.frame(width: 260).arrives(0, from: side)
                colours(of: mark).arrives(1, from: side)
                bin("Retirer cette loupe").arrives(2, from: side)
            } else { hint("Cliquez sur le détail à agrandir.").arrives(0, from: side) }
        }
    }

    private func borderOptions(_ room: CGFloat) -> some View {
        row {
            SlidingPills(choice: Binding(get: { edit.border.style }, set: { s in withAnimation(motion) { edit.border.style = s } }), values: PhotoBorder.Style.allCases, titles: ["Aucune", "Blanche", "Noire", "Floue", "Polaroid"]).arrives(0, from: side)
            if edit.border.style != .none {
                level("Largeur", $edit.border.width, PhotoBorder.widths).frame(width: room > 830 ? 190 : 155).transition(.opacity)
                level("Arrondi", $edit.border.roundness, 0...1, neutral: 0).frame(width: room > 830 ? 190 : 155).transition(.opacity)
            }
        }
    }

    private func collageOptions(_ room: CGFloat) -> some View {
        let collage = edit.base.collage
        func set(_ change: (inout PhotoCollage) -> Void) {
            var next = collage
            change(&next)
            if !PhotoCollage.layouts(for: next.others.count + 1).contains(next.layout) { next.layout = .row }
            guard let alone = screen.alone else { return }
            // Only the proportions of the picture count here.
            withAnimation(motion) { edit.set(next, size: CGSize(width: alone.width, height: alone.height)) }
        }
        return VStack(spacing: 7) {
            if others.isEmpty { hint("Il faut au moins deux photos dans la galerie.").frame(height: 38) } else {
                PhotoStrip(pictures: others, chosen: collage.others) { url in set { if let i = $0.others.firstIndex(of: url) { $0.others.remove(at: i) } else { $0.others.append(url) } } }.frame(width: min(room, 880))
                if collage.others.isEmpty { hint("Choisissez jusqu'à trois autres photos.").frame(height: 30) } else {
                    let layouts = PhotoCollage.layouts(for: collage.others.count + 1), names: [PhotoCollage.Layout: LocalizedStringKey] = [.row: "Côte à côte", .stack: "Empilées", .mosaic: "Mosaïque", .bands: "Bandes"]
                    HStack(spacing: 14) {
                        SlidingPills(choice: Binding(get: { collage.layout }, set: { l in set { $0.layout = l } }), values: layouts, titles: layouts.map { names[$0]! }).id(layouts.count)
                        level("Écart", Binding(get: { collage.gap }, set: { v in set { $0.gap = v } }), PhotoCollage.gaps).frame(width: 180)
                        SlidingPills(choice: Binding(get: { collage.isWhite }, set: { w in set { $0.isWhite = w } }), values: [false, true], titles: ["Noir", "Blanc"])
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(.vertical, 4)
        .animation(swift, value: collage.others)
    }

    private var outputOptions: some View {
        let out = edit.outputSize(screen.size)
        return row {
            SlidingPills(choice: Binding(get: { edit.format }, set: { f in withAnimation(swift) { edit.format = f } }), values: PhotoEdit.Format.allCases, titles: ["PNG", "JPEG", "HEIC"]).arrives(0, from: side)
            if edit.format != .png { level("Qualité", $edit.quality, 0.4...1) { "\(Int(($0 * 100).rounded())) %" }.frame(width: 190).transition(.opacity) }
            Button { withAnimation(swift) { edit.isDoubled.toggle() } } label: { Text("Agrandir ×2") }.buttonStyle(EditorPillStyle(isOn: edit.isDoubled)).arrives(1, from: side)
            Text(verbatim: "\(Int(out.width)) × \(Int(out.height))").font(.callout).monospacedDigit().foregroundStyle(.white.opacity(0.75)).lineLimit(1).fixedSize().contentTransition(.opacity).arrives(2, from: side)
            Button { copy() } label: { Label(isCopied ? "Copiée" : "Copier", systemImage: isCopied ? "checkmark" : "doc.on.doc") }.buttonStyle(EditorPillStyle(isOn: isCopied)).help(L("Pour la coller dans une autre app")).arrives(3, from: side)
        }
        .animation(swift, value: isCopied)
    }

    // MARK: Files

    private func copy() {
        let edit = ready
        error = nil
        Task {
            do {
                let picture = try await screen.lab.picture(edit), data = try PhotoLab.data(picture, .png, quality: 1)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
                shines += 1
                isCopied = true
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                isCopied = false
            } catch { self.error = L("Impossible de copier la photo : %@", error.localizedDescription) }
        }
    }

    /// Without the text that was never written.
    private var ready: PhotoEdit { var e = edit; e.marks.removeAll(where: \.isEmpty); return e }

    private func save() {
        isTyping = false
        error = nil
        let edit = ready, output = CaptureLibrary.copyURL(of: url, suffix: L("(modifié)"), type: edit.format.suffix)
        saving = Task {
            do {
                try await screen.lab.save(edit, as: output)
                saving = nil
                close { onSaved(output) }
            } catch {
                saving = nil
                if !(error is CancellationError) { self.error = L("Impossible d'enregistrer la copie : %@", error.localizedDescription) }
            }
        }
    }

    private var keys: some View {
        ZStack {
            Button("") { removeItem() }.keyboardShortcut(.delete, modifiers: []).disabled(item == nil || isTyping)
            Button("") { copy() }.keyboardShortcut("c").disabled(isTyping || isBusy)
        }
        .opacity(0).accessibilityHidden(true)
    }
}

// MARK: - Small things

/// Two lines each way.
private struct Thirds: Shape {
    func path(in r: CGRect) -> Path {
        var path = Path()
        for i in 1...2 {
            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
            path.move(to: CGPoint(x: x, y: r.minY)); path.addLine(to: CGPoint(x: x, y: r.maxY)); path.move(to: CGPoint(x: r.minX, y: y)); path.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        return path
    }
}

/// Says that there is nothing behind.
private struct Checkers: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.32)))
            var path = Path()
            for y in 0...Int(size.height / 12) { for x in 0...Int(size.width / 12) where (x + y) % 2 == 0 { path.addRect(CGRect(x: CGFloat(x) * 12, y: CGFloat(y) * 12, width: 12, height: 12)) } }
            context.fill(path, with: .color(Color(white: 0.42)))
        }
        .allowsHitTesting(false)
    }
}

/// The picture breathes a little while something is being looked for.
private struct Searching: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            Color.white.opacity(0.05 + 0.045 * sin(timeline.date.timeIntervalSinceReferenceDate * 5))
        }
        .allowsHitTesting(false)
    }
}

private struct StickerButton: View {
    let words: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var count = 0.0
    var body: some View {
        Button {
            if !reduceMotion { withAnimation(.easeInOut(duration: 0.4)) { count += 1 } }
            action()
        } label: {
            Group {
                if PhotoMark.badges.contains(words) {
                    Text(verbatim: words).font(.system(size: 12, weight: .black)).padding(.horizontal, 8).frame(height: 24)
                        .background(Color(red: 0.42, green: 0.3, blue: 1), in: RoundedRectangle(cornerRadius: 7)).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white, lineWidth: 2))
                } else { Text(verbatim: words).font(.system(size: 23)).frame(width: 34) }
            }
            .scaleEffect(isHovered ? 1.15 : 1).modifier(Wink(phase: count, kind: .swing(18))).frame(height: 38).contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { isHovered = $0 }
        .animation(.spring(response: 0.28, dampingFraction: 0.65), value: isHovered)
    }
}

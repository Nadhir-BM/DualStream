import SwiftUI

// MARK: - What the page shows

/// The picture alone: it may change at each image without the rest of the page being computed again.
@MainActor
final class PhotoPicture: ObservableObject {
    @Published var image: CGImage?
    /// Blurred, for a border.
    @Published var blurred: CGImage?
}

/// Follows the choices: one image at a time, always for the latest ones.
@MainActor
final class PhotoScreen: ObservableObject {
    /// In pixels, of what the settings are put on.
    @Published private(set) var size = CGSize.zero
    /// Another one when the picture takes another shape.
    @Published private(set) var version = 0
    @Published private(set) var isWorking = false
    @Published private(set) var ready = PhotoEdit.Base()
    /// As the console sent it.
    @Published private(set) var alone: CGImage?
    @Published private(set) var original: CGImage?
    let picture = PhotoPicture(), lab = PhotoLab()
    var animation: Animation?
    /// The page goes back to what was there.
    var onFailure: (Error, PhotoEdit.Base) -> Void = { _, _ in }

    private var old = PhotoPaint(PhotoEdit()), new = PhotoPaint(PhotoEdit())
    private var began = -10.0, arrived = -10.0
    private var wanted = PhotoEdit.Base()
    private var isDirty = false, needsBlur = false
    private var work: Task<Void, Never>?
    static let length = 0.4

    func open(_ url: URL) async throws {
        _ = try await lab.open(url)
        let size = try await lab.prepare(ready)
        let first = await lab.original()
        (alone, original) = (first.alone, first.together)
        picture.image = first.alone
        self.size = size
    }

    /// `isSmooth`: one goes into the other instead of taking its place at once.
    func show(_ edit: PhotoEdit, isSmooth: Bool) {
        guard size != .zero else { return }
        let paint = PhotoPaint(edit), now = CACurrentMediaTime()
        if paint != new {
            old = isSmooth ? mix(now) : paint
            (new, began) = (paint, now)
            isDirty = true
        }
        if needsBlur != (edit.border.style == .blurred) { needsBlur.toggle(); isDirty = true }
        wanted = edit.base
        guard work == nil, isDirty || wanted != ready else { return }
        work = Task { await follow(); work = nil }
    }

    func stop() { work?.cancel() }

    private func part(_ since: Double, _ now: Double) -> Double { min(max((now - since) / Self.length, 0), 1) }
    private func mix(_ now: Double) -> PhotoPaint { let p = part(began, now); return p >= 1 || old == new ? new : old.mixed(new, eased(p)) }

    private func follow() async {
        while !Task.isCancelled {
            if wanted != ready { await prepare() }
            let now = CACurrentMediaTime(), isMoving = part(began, now) < 1 || part(arrived, now) < 1
            guard isDirty || isMoving else { break }
            isDirty = isMoving // once more when it has arrived
            if let next = await lab.frame(mix(now), arrival: eased(part(arrived, now))) { picture.image = next }
            if !isMoving, needsBlur, let image = picture.image { picture.blurred = await Task.detached { PhotoLab.blurred(image) }.value }
            if isMoving { try? await Task.sleep(nanoseconds: 9_000_000) }
        }
    }

    private func prepare() async {
        let base = wanted
        withAnimation(.easeOut(duration: 0.2)) { isWorking = true }
        do {
            let next = try await lab.prepare(base), first = await lab.original()
            if next != size {
                // The new shape and its picture come together: the old one would be stretched.
                let image = await lab.frame(mix(CACurrentMediaTime()))
                withAnimation(animation) { (size, ready) = (next, base); version += 1; picture.image = image; original = first.together }
            } else {
                arrived = CACurrentMediaTime()
                (ready, original) = (base, first.together)
            }
        } catch {
            if wanted == base { wanted = ready; onFailure(error, ready) }
        }
        isDirty = true
        withAnimation(.easeOut(duration: 0.2)) { isWorking = false }
    }
}

// MARK: - Placing

/// Numbers that move together.
struct Numbers: VectorArithmetic {
    var values: [Double] = []
    static let zero = Numbers()
    private static func each(_ a: Numbers, _ b: Numbers, _ f: (Double, Double) -> Double) -> Numbers {
        Numbers(values: (0..<max(a.values.count, b.values.count)).map { f($0 < a.values.count ? a.values[$0] : 0, $0 < b.values.count ? b.values[$0] : 0) })
    }
    static func + (a: Numbers, b: Numbers) -> Numbers { each(a, b, +) }
    static func - (a: Numbers, b: Numbers) -> Numbers { each(a, b, -) }
    mutating func scale(by k: Double) { values = values.map { $0 * k } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

/// Turns, straightens and cuts the picture on screen, as `PhotoPlace` does in the copy. The angle and the enlargement
/// move together, so that no empty corner is seen on the way.
struct Placing: GeometryEffect {
    private let size: CGSize
    private var numbers: Numbers

    init(_ size: CGSize, _ g: PhotoGeometry, scale: CGFloat) {
        self.size = size
        numbers = Numbers(values: [Double(g.quarters) * 90, g.isFlippedX ? -1 : 1, g.isFlippedY ? -1 : 1, g.tilt, g.crop.minX, g.crop.minY, g.crop.width, g.crop.height, scale])
    }
    var animatableData: Numbers {
        get { numbers }
        set { numbers = newValue }
    }
    func effectValue(size _: CGSize) -> ProjectionTransform {
        let v = numbers.values
        guard v.count == 9, size.width > 0 else { return ProjectionTransform() }
        return ProjectionTransform(PhotoGeometry.transform(size, degrees: v[0], flip: CGSize(width: v[1], height: v[2]), tilt: v[3], crop: CGRect(x: v[4], y: v[5], width: v[6], height: v[7])).concatenating(.init(scaleX: v[8], y: v[8])))
    }
}

/// The picture in the window that shows what is kept of it.
struct PlacedPicture: View {
    @ObservedObject var picture: PhotoPicture
    /// Another one than the picture being edited.
    var other: CGImage?
    let size: CGSize, geometry: PhotoGeometry, scale: CGFloat, window: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let image = other ?? picture.image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).contentTransition(.identity)
                    .frame(width: size.width, height: size.height)
                    .modifier(Placing(size, geometry, scale: scale))
            }
        }
        .frame(width: max(1, window.width), height: max(1, window.height), alignment: .topLeading)
        .clipped()
    }
}

struct BlurredPicture: View {
    @ObservedObject var picture: PhotoPicture
    var body: some View { if let image = picture.blurred { Image(decorative: image, scale: 1).resizable().scaledToFill().transition(.opacity) } }
}

/// A text, a shape, a drawing, a sticker or a magnifier, drawn as in the copy.
struct MarkView: View {
    let mark: PhotoMark, place: PhotoPlace
    @ObservedObject var picture: PhotoPicture

    var body: some View {
        let area = mark.area(place), photo = mark.kind == .loupe ? picture.image : nil
        Canvas { context, size in
            context.withCGContext { c in
                // Its size may be on the way to another one.
                c.scaleBy(x: size.width / max(area.width, 1), y: size.height / max(area.height, 1))
                c.translateBy(x: -area.minX, y: -area.minY)
                mark.draw(in: c, place, photo: photo)
            }
        }
        .frame(width: max(1, area.width), height: max(1, area.height))
        .position(x: area.midX, y: area.midY)
        .allowsHitTesting(false)
    }
}

/// A light that passes over the picture each time `count` grows.
struct Shine: View {
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var at = 1.0
    var body: some View {
        GeometryReader { area in
            LinearGradient(colors: [.clear, .white.opacity(0.35), .white.opacity(0.12), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: area.size.width * 0.35).rotationEffect(.degrees(14)).scaleEffect(y: 1.6)
                .offset(x: -area.size.width * 0.55 + area.size.width * 1.75 * at)
                .opacity(at < 1 ? 1 : 0)
        }
        .clipped().allowsHitTesting(false).accessibilityHidden(true)
        .onValueChange(of: count) { _ in
            guard !reduceMotion else { return }
            at = 0
            withAnimation(.easeInOut(duration: 0.85)) { at = 1 }
        }
    }
}

// MARK: - Tools

enum PhotoTool: CaseIterable {
    case crop, auto, filter, look, curves, backdrop, erase, hide, title, shape, draw, sticker, loupe, border, collage, output

    var name: LocalizedStringKey {
        switch self {
        case .crop: return "Cadrer"
        case .auto: return "Auto"
        case .filter: return "Filtres"
        case .look: return "Image"
        case .curves: return "Courbes"
        case .backdrop: return "Fond"
        case .erase: return "Gomme"
        case .hide: return "Cacher"
        case .title: return "Texte"
        case .shape: return "Formes"
        case .draw: return "Dessin"
        case .sticker: return "Stickers"
        case .loupe: return "Loupe"
        case .border: return "Bordure"
        case .collage: return "Collage"
        case .output: return "Export"
        }
    }
    var symbol: String {
        switch self {
        case .crop: return "crop.rotate"
        case .auto: return "wand.and.stars"
        case .filter: return "camera.filters"
        case .look: return "slider.horizontal.3"
        case .curves: return "point.topleft.down.curvedto.point.bottomright.up"
        case .backdrop: return "person.crop.rectangle"
        case .erase: return "eraser"
        case .hide: return "drop"
        case .title: return "textformat"
        case .shape: return "arrow.up.right"
        case .draw: return "pencil.tip"
        case .sticker: return "face.smiling"
        case .loupe: return "magnifyingglass"
        case .border: return "square.inset.filled"
        case .collage: return "square.grid.2x2"
        case .output: return "square.and.arrow.up"
        }
    }
    /// The small movement of its icon when it is chosen: a hint of what it does.
    var wink: Wink.Kind {
        switch self {
        case .crop: return .turn(-90)
        case .auto: return .swing(18)
        case .filter: return .turn(120)
        case .look: return .slide(4, 0)
        case .curves: return .flip
        case .backdrop: return .grow(1.2)
        case .erase: return .slide(-5, 1)
        case .hide: return .slide(0, 5)
        case .title: return .grow(1.25)
        case .shape: return .slide(5, -5)
        case .draw: return .swing(-16)
        case .sticker: return .swing(22)
        case .loupe: return .grow(1.3)
        case .border: return .grow(0.72)
        case .collage: return .turn(90)
        case .output: return .slide(0, -6)
        }
    }
    /// Kinds of marks it makes.
    var kinds: [PhotoMark.Kind] {
        switch self {
        case .title: return [.text]
        case .shape: return [.arrow, .line, .box, .oval]
        case .draw: return [.pen, .marker]
        case .sticker: return [.sticker]
        case .loupe: return [.loupe]
        default: return []
        }
    }
}

/// Each time `phase` grows by one, a short movement that ends where it began.
struct Wink: ViewModifier, Animatable {
    enum Kind { case turn(Double), swing(Double), slide(CGFloat, CGFloat), grow(Double), flip }
    var phase: Double
    let kind: Kind
    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        let p = phase - phase.rounded(.down), there = sin(.pi * p), sway = sin(2 * .pi * p)
        var turn = 0.0, x: CGFloat = 0, y: CGFloat = 0, size = 1.0, flip = 0.0
        switch kind {
        case .turn(let a): turn = a * there
        case .swing(let a): turn = a * sway
        case .slide(let dx, let dy): x = dx * there; y = dy * there
        case .grow(let s): size = 1 + (s - 1) * there
        case .flip: flip = 360 * eased(p)
        }
        return content.scaleEffect(size).rotationEffect(.degrees(turn)).rotation3DEffect(.degrees(flip), axis: (x: 0, y: 1, z: 0)).offset(x: x, y: y)
    }
}

/// The floating bar; the white behind the tool in use slides to the next one.
struct PhotoToolBar: View {
    @Binding var tool: PhotoTool
    let used: Set<PhotoTool>
    /// Icons only.
    let isNarrow: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: PhotoTool?
    @State private var winks: [PhotoTool: Double] = [:]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(PhotoTool.allCases.enumerated()), id: \.offset) { i, t in
                Button { choose(t) } label: {
                    label(t).foregroundStyle(Color.white)
                        .background(Color.white.opacity(hovered == t ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 13))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .onHover { if $0 { hovered = t } else if hovered == t { hovered = nil } }
                .help(Text(t.name)).accessibilityLabel(Text(t.name)).accessibilityAddTraits(tool == t ? .isSelected : [])
                .anchorPreference(key: PillPlaces.self, value: .bounds) { [i: $0] }
            }
        }
        .animation(.easeOut(duration: 0.15), value: hovered)
        // The same row in black on white, seen only through the one in use, as in `SlidingPills`.
        .overlayPreferenceValue(PillPlaces.self) { places in
            GeometryReader { area in
                if let place = PhotoTool.allCases.firstIndex(of: tool).flatMap({ places[$0] }).map({ area[$0] }) {
                    HStack(spacing: 2) { ForEach(PhotoTool.allCases, id: \.self) { label($0).foregroundStyle(Color.black) } }
                        .frame(width: area.size.width, height: area.size.height)
                        .background(Color.white)
                        .mask(alignment: .topLeading) { RoundedRectangle(cornerRadius: 13).frame(width: place.width, height: place.height).offset(x: place.minX, y: place.minY) }
                        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.8), value: tool)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(MovesAsOne())
        .frame(height: isNarrow ? 40 : 50)
        .padding(6)
        .modifier(FloatingBar(radius: 19, strength: 0.95))
    }

    private func choose(_ t: PhotoTool) {
        tool = t
        if !reduceMotion { withAnimation(.easeInOut(duration: 0.55)) { winks[t, default: 0] += 1 } }
    }

    private func label(_ t: PhotoTool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: t.symbol).font(.system(size: 15, weight: .medium)).frame(height: 19).modifier(Wink(phase: winks[t] ?? 0, kind: t.wink))
            if !isNarrow { Text(t.name).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            Circle().frame(width: 5, height: 5).padding(5)
                .scaleEffect(used.contains(t) ? 1 : 0.01).opacity(used.contains(t) ? 1 : 0)
                .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.6), value: used)
        }
    }
}

/// A round button of the top bar, whose icon moves when it is pressed.
struct RoundTool: View {
    let symbol: String, name: String
    var wink = Wink.Kind.grow(1.25)
    var isOn = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var count = 0.0
    var body: some View {
        Button {
            if !reduceMotion { withAnimation(.easeInOut(duration: 0.45)) { count += 1 } }
            action()
        } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(isOn ? Color.black : .white).modifier(Wink(phase: count, kind: wink))
                .opacity(isEnabled ? 1 : 0.35)
                .frame(width: 38, height: 38).background(Circle().fill(Color.white).opacity(isOn ? 1 : 0)).modifier(FloatingBar(radius: 19)).contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .animation(.easeOut(duration: 0.2), value: isEnabled).animation(.easeOut(duration: 0.2), value: isOn)
        .help(name).accessibilityLabel(name).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Curves

/// The line itself; its points glide from one shape to the next.
private struct CurveLine: Shape {
    var numbers: Numbers
    var animatableData: Numbers {
        get { numbers }
        set { numbers = newValue }
    }
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (i, y) in numbers.values.enumerated() {
            let p = CGPoint(x: rect.minX + rect.width * CGFloat(i) / CGFloat(max(1, numbers.values.count - 1)), y: rect.maxY - rect.height * CGFloat(min(max(y, 0), 1)))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

struct CurveBox: View {
    @Binding var curve: PhotoCurve
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var held: Int?
    @State private var hovered: Int?
    static let size = CGSize(width: 250, height: 150)

    private func spot(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * Self.size.width, y: (1 - p.y) * Self.size.height) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07))
            Path { path in
                for i in 1..<4 {
                    let x = Self.size.width * CGFloat(i) / 4, y = Self.size.height * CGFloat(i) / 4
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: Self.size.height)); path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: Self.size.width, y: y))
                }
                path.move(to: CGPoint(x: 0, y: Self.size.height)); path.addLine(to: CGPoint(x: Self.size.width, y: 0))
            }
            .stroke(Color.white.opacity(0.13))
            CurveLine(numbers: Numbers(values: curve.table)).stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            ForEach(curve.points.indices, id: \.self) { i in
                Circle().fill(Color.white).frame(width: 11, height: 11).shadow(color: .black.opacity(0.5), radius: 2)
                    .scaleEffect(held == i ? 1.45 : hovered == i ? 1.2 : 1)
                    .position(spot(curve.points[i]))
                    .transition(.scale(scale: 0.1).combined(with: .opacity))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.65), value: held)
        .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.65), value: hovered)
        .contentShape(Rectangle().inset(by: -8))
        .onContinuousHover { phase in if case .active(let p) = phase { hovered = near(p) } else { hovered = nil } }
        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            let p = CGPoint(x: drag.location.x / Self.size.width, y: 1 - drag.location.y / Self.size.height)
            if held == nil {
                if let i = near(drag.startLocation) { held = i } else { withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { held = curve.add(p) } }
            } else if let held, drag.translation != .zero { curve.move(held, to: p) }
        }.onEnded { _ in held = nil })
        .simultaneousGesture(TapGesture(count: 2).onEnded { if let hovered { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { curve.remove(hovered) } } })
        .accessibilityElement().accessibilityLabel(L("Courbes"))
    }

    private func near(_ p: CGPoint) -> Int? {
        curve.points.indices.min { distance($0, p) < distance($1, p) }.flatMap { distance($0, p) < 13 ? $0 : nil }
    }
    private func distance(_ i: Int, _ p: CGPoint) -> CGFloat { let s = spot(curve.points[i]); return hypot(s.x - p.x, s.y - p.y) }
}

// MARK: - Collage

/// The other pictures of the gallery; those taken have their number.
struct PhotoStrip: View {
    let pictures: [URL], chosen: [URL]
    let onPick: (URL) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                ForEach(Array(pictures.enumerated()), id: \.element) { i, url in
                    Tile(url: url, number: chosen.firstIndex(of: url).map { $0 + 2 }, isFull: chosen.count >= PhotoCollage.most - 1) { onPick(url) }.arrives(min(i, 12))
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 50)
    }

    private struct Tile: View {
        let url: URL, number: Int?, isFull: Bool
        let action: () -> Void
        @State private var image: NSImage?
        @State private var isHovered = false
        var body: some View {
            Button(action: action) {
                Color.white.opacity(0.1)
                    .overlay { if let image { Image(nsImage: image).resizable().scaledToFill().transition(.opacity) } }
                    .frame(width: 80, height: 45).clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white, lineWidth: 2.5).opacity(number != nil ? 1 : isHovered ? 0.5 : 0))
                    .overlay(alignment: .topTrailing) {
                        if let number {
                            Text(verbatim: "\(number)").font(.caption2.weight(.bold)).foregroundStyle(.black).frame(width: 17, height: 17).background(Color.white, in: Circle()).padding(4)
                                .transition(.scale(scale: 0.2).combined(with: .opacity))
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .disabled(number == nil && isFull).opacity(number == nil && isFull ? 0.4 : 1)
            .onHover { isHovered = $0 }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: number).animation(.easeOut(duration: 0.15), value: isHovered).animation(.easeOut(duration: 0.2), value: isFull)
            .task(id: url) { let found = await Thumbnails.image(for: url); withAnimation(.easeOut(duration: 0.25)) { image = found } }
            .accessibilityLabel(L("Photo")).accessibilityAddTraits(number != nil ? .isSelected : [])
        }
    }
}

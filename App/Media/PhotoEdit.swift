import AppKit
import CoreImage

// MARK: - Framing

/// How the picture is turned, straightened and cut. The same transform places it on screen and in the copy.
struct PhotoGeometry: Equatable, Sendable {
    static let tilts = -45.0...45.0, smallest = 0.05
    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Clockwise. It may go past 4, or under 0: the picture then turns the short way.
    var quarters = 0
    var isFlippedX = false, isFlippedY = false
    /// Degrees, clockwise. The picture is enlarged just enough to leave no empty corner.
    var tilt = 0.0
    /// Part kept of the turned picture, from its top left corner, 0...1.
    var crop = PhotoGeometry.whole

    var isSideways: Bool { quarters % 2 != 0 }
    func turned(_ size: CGSize) -> CGSize { isSideways ? CGSize(width: size.height, height: size.width) : size }
    func canvas(_ size: CGSize) -> CGSize { let t = turned(size); return CGSize(width: t.width * crop.width, height: t.height * crop.height) }

    mutating func turnRight() {
        // Seen in a mirror, a turn goes the other way.
        quarters += isFlippedX != isFlippedY ? -1 : 1
        crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
    }

    mutating func flip(vertically: Bool) {
        tilt = -tilt
        if vertically { isFlippedY.toggle(); crop.origin.y = 1 - crop.maxY } else { isFlippedX.toggle(); crop.origin.x = 1 - crop.maxX }
    }

    /// The largest part with these proportions (width over height), around the middle of the present one.
    mutating func cut(to ratio: Double, of size: CGSize) {
        let t = turned(size), wide = ratio * t.height / t.width
        let width = min(1, wide), height = min(1, 1 / wide)
        crop = CGRect(x: min(max(crop.midX - width / 2, 0), 1 - width), y: min(max(crop.midY - height / 2, 0), 1 - height), width: width, height: height)
    }

    /// From the pixels of the picture to those of what is kept, both from the top left corner.
    func transform(_ size: CGSize) -> CGAffineTransform {
        Self.transform(size, degrees: Double(quarters) * 90, flip: CGSize(width: isFlippedX ? -1 : 1, height: isFlippedY ? -1 : 1), tilt: tilt, crop: crop)
    }

    static func transform(_ size: CGSize, degrees: Double, flip: CGSize, tilt: Double, crop: CGRect) -> CGAffineTransform {
        let turn = degrees * .pi / 180, lean = tilt * .pi / 180
        let width = abs(size.width * cos(turn)) + abs(size.height * sin(turn)), height = abs(size.width * sin(turn)) + abs(size.height * cos(turn))
        let zoom = cos(abs(lean)) + sin(abs(lean)) * max(width / height, height / width)
        return CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(.init(rotationAngle: turn)).concatenating(.init(scaleX: flip.width, y: flip.height))
            .concatenating(.init(rotationAngle: lean)).concatenating(.init(scaleX: zoom, y: zoom))
            .concatenating(.init(translationX: width * (0.5 - crop.minX), y: height * (0.5 - crop.minY)))
    }
}

/// Where the picture is: from its places, 0...1, to points of the screen or to pixels of the copy.
struct PhotoPlace {
    let size: CGSize, transform: CGAffineTransform, isSideways: Bool

    init(_ size: CGSize, _ geometry: PhotoGeometry, scale: CGFloat = 1) {
        self.size = size
        isSideways = geometry.isSideways
        transform = geometry.transform(size).concatenating(.init(scaleX: scale, y: scale))
    }

    /// Every size is a part of this: the shorter side of the picture, as it is shown.
    var unit: CGFloat { min(size.width, size.height) * abs(transform.a * transform.d - transform.b * transform.c).squareRoot() }
    func point(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height).applying(transform) }
    func back(_ p: CGPoint) -> CGPoint { let q = p.applying(transform.inverted()); return CGPoint(x: q.x / size.width, y: q.y / size.height) }
    /// A size kept along the sides of the picture, seen once it is turned. It is its own opposite.
    func seen(_ s: CGSize) -> CGSize { isSideways ? CGSize(width: s.height, height: s.width) : s }
    func box(_ middle: CGPoint, _ s: CGSize) -> CGRect {
        let m = point(middle), s = seen(s)
        return CGRect(x: m.x - s.width * unit / 2, y: m.y - s.height * unit / 2, width: s.width * unit, height: s.height * unit)
    }
    /// The middle and the size of a box drawn on what is shown.
    func kept(_ box: CGRect) -> (CGPoint, CGSize) { (back(CGPoint(x: box.midX, y: box.midY)), seen(CGSize(width: box.width / unit, height: box.height / unit))) }

    func draw(_ photo: CGImage, in c: CGContext) {
        c.saveGState()
        c.concatenate(transform)
        c.translateBy(x: 0, y: size.height)
        c.scaleBy(x: 1, y: -1)
        c.interpolationQuality = .high
        c.draw(photo, in: CGRect(origin: .zero, size: size))
        c.restoreGState()
    }
}

// MARK: - Curves

/// Light that goes in, light that comes out. It never turns back between two points.
struct PhotoCurve: Equatable, Sendable {
    static let straight = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)], most = 8, steps = 128, gap = 0.03
    var points = PhotoCurve.straight
    var isStraight: Bool { points == Self.straight }

    /// Place of the new point; nil when there is no room.
    mutating func add(_ p: CGPoint) -> Int? {
        guard points.count < Self.most, let next = points.firstIndex(where: { $0.x > p.x }), next > 0, p.x - points[next - 1].x > Self.gap, points[next].x - p.x > Self.gap else { return nil }
        points.insert(CGPoint(x: p.x, y: min(max(p.y, 0), 1)), at: next)
        return next
    }

    /// Between its neighbours; the two ends stay on their side.
    mutating func move(_ i: Int, to p: CGPoint) {
        guard points.indices.contains(i) else { return }
        let low = i == 0 ? 0 : points[i - 1].x + Self.gap, high = i == points.count - 1 ? 1 : points[i + 1].x - Self.gap
        points[i] = CGPoint(x: min(max(p.x, low), high), y: min(max(p.y, 0), 1))
    }

    mutating func remove(_ i: Int) { if i > 0, i < points.count - 1 { points.remove(at: i) } }

    var table: [Double] {
        let n = points.count
        guard n > 1 else { return (0..<Self.steps).map { Double($0) / Double(Self.steps - 1) } }
        let slopes = (0..<(n - 1)).map { Double((points[$0 + 1].y - points[$0].y) / max(points[$0 + 1].x - points[$0].x, 0.0001)) }
        // Fritsch and Carlson: the slope at a point is never steep enough to go past the next one.
        let tangents = (0..<n).map { i -> Double in
            if i == 0 { return slopes[0] }
            if i == n - 1 { return slopes[n - 2] }
            let a = slopes[i - 1], b = slopes[i]
            return a * b <= 0 ? 0 : 2 * a * b / (a + b)
        }
        var i = 0
        return (0..<Self.steps).map { step in
            let x = Double(step) / Double(Self.steps - 1)
            if x <= points[0].x { return points[0].y }
            if x >= points[n - 1].x { return points[n - 1].y }
            while i < n - 2, x > points[i + 1].x { i += 1 }
            let width = Double(points[i + 1].x - points[i].x), t = (x - points[i].x) / width, t2 = t * t, t3 = t2 * t
            let y = (2 * t3 - 3 * t2 + 1) * points[i].y + (t3 - 2 * t2 + t) * width * tangents[i] + (3 * t2 - 2 * t3) * points[i + 1].y + (t3 - t2) * width * tangents[i + 1]
            return min(max(y, 0), 1)
        }
    }
}

struct PhotoCurves: Equatable, Sendable {
    enum Channel: Int, CaseIterable, Sendable { case all, red, green, blue }
    private var curves = [PhotoCurve](repeating: .init(), count: 4)
    subscript(_ c: Channel) -> PhotoCurve { get { curves[c.rawValue] } set { curves[c.rawValue] = newValue } }
    var isStraight: Bool { curves.allSatisfy(\.isStraight) }

    /// Red, green, blue of each step, one after the other.
    var table: [Double] {
        let all = self[.all].table, own = [self[.red].table, self[.green].table, self[.blue].table], last = Double(PhotoCurve.steps - 1)
        return all.flatMap { value -> [Double] in
            let at = value * last, i = min(Int(at), PhotoCurve.steps - 2), part = at - Double(i)
            return own.map { $0[i] + ($0[i + 1] - $0[i]) * part }
        }
    }
}

// MARK: - On the picture

/// A part that nobody should read. Its sides stay straight on screen, whatever the angle of the picture.
struct PhotoHidden: Identifiable, Equatable, Sendable {
    static let smallest = 0.03
    var id = UUID()
    var middle: CGPoint, size: CGSize
    var style = VideoBlur.Style.blur
}

/// What a finger draws. `width`: part of the shorter side.
struct PhotoStroke: Equatable, Sendable {
    var points: [CGPoint]
    var width: Double

    /// Without the shaking of the hand: it goes through the middle of each step.
    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else { path.addLine(to: points.count == 2 ? points[1] : CGPoint(x: first.x + 0.01, y: first.y)); return path }
        for i in 1..<(points.count - 1) { path.addQuadCurve(to: CGPoint(x: (points[i].x + points[i + 1].x) / 2, y: (points[i].y + points[i + 1].y) / 2), control: points[i]) }
        path.addLine(to: points[points.count - 1])
        return path
    }
}

/// Text, shape, drawing, sticker or magnifier. Drawn by the same lines on screen and in the copy.
struct PhotoMark: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case text, arrow, line, box, oval, pen, marker, sticker, loupe }
    enum Look: CaseIterable, Sendable { case plain, label, outline }
    static let longest = 80, weights = 0.003...0.03, zooms = 1.5...5.0
    /// Words drawn as stickers, the others are emoji.
    static let badges = ["GG", "WIN", "EPIC", "LOL", "OMG", "NOPE"]
    static let emoji = ["🎮", "🏆", "🔥", "💀", "😂", "😎", "😱", "🤯", "😈", "👑", "💥", "⚡️", "❤️", "👀", "👍", "🎯", "💯", "⭐️"]

    var id = UUID()
    var kind: Kind
    /// 0...1 on the picture. Text, box, oval, sticker: the middle. Arrow, line: start and end. Magnifier: what it looks at, and its middle.
    var points: [CGPoint]
    /// Part of the shorter side. For words and stickers, the height counts.
    var size = CGSize(width: 0.3, height: 0.09)
    var color = VideoText.Color.white
    var weight = 0.01
    var words = ""
    var look = Look.plain
    var isFilled = false
    /// Degrees, clockwise.
    var turn = 0.0
    var zoom = 2.5

    var isDrawing: Bool { kind == .pen || kind == .marker }
    var hasEnds: Bool { kind == .arrow || kind == .line }
    var isEmpty: Bool { kind == .text && words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Of what is drawn, without the room for the shadow.
    func bounds(_ place: PhotoPlace) -> CGRect {
        let unit = place.unit
        switch kind {
        case .text, .sticker:
            let m = place.point(points[0]), s = extent(unit), a = abs(turn) * .pi / 180
            let w = s.width * abs(cos(a)) + s.height * abs(sin(a)), h = s.width * abs(sin(a)) + s.height * abs(cos(a))
            return CGRect(x: m.x - w / 2, y: m.y - h / 2, width: w, height: h)
        case .box, .oval: return place.box(points[0], size)
        case .loupe:
            let m = place.point(points[1]), side = size.width * unit
            return CGRect(x: m.x - side / 2, y: m.y - side / 2, width: side, height: side)
        case .arrow, .line, .pen, .marker:
            let all = points.map(place.point), edge = thickness(unit) * (kind == .arrow ? 2.4 : 0.5)
            guard let first = all.first else { return .zero }
            return all.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -edge, dy: -edge)
        }
    }

    /// Everything it covers, with its shadow and, for a magnifier, what it looks at.
    func area(_ place: PhotoPlace) -> CGRect {
        var all = bounds(place)
        if kind == .loupe { let t = place.point(points[0]), r = size.width * place.unit / 2 / zoom; all = all.union(CGRect(x: t.x - r, y: t.y - r, width: 2 * r, height: 2 * r)) }
        let edge = place.unit * 0.03 + 2
        return all.insetBy(dx: -edge, dy: -edge)
    }

    private func thickness(_ unit: CGFloat) -> CGFloat { max(0.5, unit * weight * (kind == .marker ? 3.2 : 1)) }

    private func string(_ unit: CGFloat, color: NSColor, stroke: (NSColor, Double)? = nil) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let isBadge = kind == .sticker && Self.badges.contains(words), height = size.height * unit
        let font = kind == .sticker && !isBadge ? NSFont.systemFont(ofSize: height) : NSFont.systemFont(ofSize: height, weight: isBadge ? .black : .bold)
        var all: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        if let stroke { all[.strokeColor] = stroke.0; all[.strokeWidth] = stroke.1 }
        return NSAttributedString(string: words.isEmpty ? " " : words, attributes: all)
    }

    private static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    private func lines(_ unit: CGFloat) -> CGSize {
        let box = string(unit, color: .white).boundingRect(with: CGSize(width: unit * 1.5, height: .greatestFiniteMagnitude), options: Self.options).size
        return CGSize(width: box.width.rounded(.up) + 2, height: box.height.rounded(.up))
    }

    /// Before it is turned.
    private func extent(_ unit: CGFloat) -> CGSize {
        let s = lines(unit), height = size.height * unit
        let hasRoom = look == .label && kind == .text || kind == .sticker && Self.badges.contains(words)
        return hasRoom ? CGSize(width: s.width + height * 0.7, height: s.height + height * 0.2) : s
    }

    private func shadow(_ c: CGContext, _ unit: CGFloat, _ strength: Double = 0.55) { c.setShadow(offset: .zero, blur: unit * 0.014, color: NSColor.black.withAlphaComponent(strength).cgColor) }

    /// In a context whose origin is at the top left corner. `photo`: the whole picture, for a magnifier.
    func draw(in c: CGContext, _ place: PhotoPlace, photo: CGImage?) {
        let unit = place.unit, ink = color.color
        c.saveGState()
        defer { c.restoreGState() }
        c.setLineCap(.round)
        c.setLineJoin(.round)
        switch kind {
        case .text, .sticker:
            guard !isEmpty else { return }
            let m = place.point(points[0]), s = lines(unit), whole = extent(unit), height = size.height * unit
            c.translateBy(x: m.x, y: m.y)
            c.rotate(by: turn * .pi / 180)
            let box = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height), back = CGRect(x: -whole.width / 2, y: -whole.height / 2, width: whole.width, height: whole.height)
            let bright = color == .white || color == .yellow || color == .green || color == .blue
            func write(_ text: NSAttributedString) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
                text.draw(with: box, options: Self.options)
                NSGraphicsContext.restoreGraphicsState()
            }
            shadow(c, unit, 0.75)
            if kind == .sticker, Self.badges.contains(words) {
                // Like a real one: a coloured label with a white edge.
                c.setFillColor(NSColor.white.cgColor)
                c.addPath(CGPath(roundedRect: back, cornerWidth: height * 0.3, cornerHeight: height * 0.3, transform: nil)); c.fillPath()
                c.setShadow(offset: .zero, blur: 0, color: nil)
                let inner = back.insetBy(dx: height * 0.07, dy: height * 0.07)
                c.setFillColor((color == .white ? NSColor(srgbRed: 0.42, green: 0.3, blue: 1, alpha: 1) : ink).cgColor)
                c.addPath(CGPath(roundedRect: inner, cornerWidth: height * 0.24, cornerHeight: height * 0.24, transform: nil)); c.fillPath()
                write(string(unit, color: color == .white || !bright ? .white : .black))
            } else if kind == .text, look == .label {
                c.setFillColor(ink.cgColor)
                c.addPath(CGPath(roundedRect: back, cornerWidth: height * 0.28, cornerHeight: height * 0.28, transform: nil)); c.fillPath()
                c.setShadow(offset: .zero, blur: 0, color: nil)
                write(string(unit, color: bright ? .black : .white))
            } else {
                if kind == .text, look == .outline { write(string(unit, color: .black, stroke: (.black, 14))); c.setShadow(offset: .zero, blur: 0, color: nil) }
                write(string(unit, color: ink))
            }
        case .box, .oval:
            let frame = bounds(place), wide = thickness(unit), inner = frame.insetBy(dx: min(wide / 2, frame.width / 2), dy: min(wide / 2, frame.height / 2))
            let round = min(unit * 0.015, inner.width / 2, inner.height / 2), path = kind == .oval ? CGPath(ellipseIn: inner, transform: nil) : CGPath(roundedRect: inner, cornerWidth: round, cornerHeight: round, transform: nil)
            if isFilled { c.addPath(path); c.setFillColor(ink.withAlphaComponent(0.35).cgColor); c.fillPath() }
            shadow(c, unit)
            c.addPath(path); c.setStrokeColor(ink.cgColor); c.setLineWidth(wide); c.strokePath()
        case .line:
            shadow(c, unit)
            c.move(to: place.point(points[0])); c.addLine(to: place.point(points[1]))
            c.setStrokeColor(ink.cgColor); c.setLineWidth(thickness(unit)); c.strokePath()
        case .arrow:
            let a = place.point(points[0]), b = place.point(points[1]), wide = thickness(unit), length = hypot(b.x - a.x, b.y - a.y)
            guard length > 0.5 else { return }
            let head = min(wide * 4.6, length), half = head * 0.48, neck = length - head * 0.8
            shadow(c, unit)
            c.translateBy(x: a.x, y: a.y)
            c.rotate(by: atan2(b.y - a.y, b.x - a.x))
            // It gets wider towards its point.
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: 0, y: -wide * 0.2), CGPoint(x: neck, y: -wide * 0.6), CGPoint(x: length - head, y: -half), CGPoint(x: length, y: 0), CGPoint(x: length - head, y: half), CGPoint(x: neck, y: wide * 0.6), CGPoint(x: 0, y: wide * 0.2)])
            path.closeSubpath()
            c.addPath(path); c.setFillColor(ink.cgColor); c.fillPath()
        case .pen, .marker:
            if kind == .marker { c.setAlpha(0.45) } else { shadow(c, unit, 0.4) }
            c.addPath(PhotoStroke.path(points.map(place.point)))
            c.setStrokeColor(ink.cgColor); c.setLineWidth(thickness(unit)); c.strokePath()
        case .loupe:
            let target = place.point(points[0]), frame = bounds(place), middle = CGPoint(x: frame.midX, y: frame.midY), radius = frame.width / 2, small = radius / zoom, wide = max(1, unit * 0.006)
            let away = hypot(middle.x - target.x, middle.y - target.y), angle = atan2(middle.y - target.y, middle.x - target.x)
            c.setStrokeColor(ink.cgColor)
            c.setLineWidth(wide)
            shadow(c, unit)
            if away > radius + small {
                c.move(to: CGPoint(x: target.x + cos(angle) * small, y: target.y + sin(angle) * small)); c.addLine(to: CGPoint(x: middle.x - cos(angle) * radius, y: middle.y - sin(angle) * radius)); c.strokePath()
            }
            if away > radius - small { c.strokeEllipse(in: CGRect(x: target.x - small, y: target.y - small, width: 2 * small, height: 2 * small)) }
            c.setFillColor(NSColor.black.cgColor)
            c.fillEllipse(in: frame)
            c.setShadow(offset: .zero, blur: 0, color: nil)
            if let photo {
                c.saveGState()
                c.addEllipse(in: frame); c.clip()
                c.translateBy(x: middle.x, y: middle.y); c.scaleBy(x: zoom, y: zoom); c.translateBy(x: -target.x, y: -target.y)
                place.draw(photo, in: c)
                c.restoreGState()
            }
            c.setLineWidth(wide * 1.6)
            c.strokeEllipse(in: frame.insetBy(dx: wide * 0.8, dy: wide * 0.8))
        }
    }
}

// MARK: - Around the picture

struct PhotoBorder: Equatable, Sendable {
    enum Style: CaseIterable, Sendable { case none, white, black, blurred, polaroid }
    static let widths = 0.01...0.15
    var style = Style.none
    /// Part of the shorter side of what is kept.
    var width = 0.05
    /// Of the corners of the picture inside, 0...1.
    var roundness = 0.0

    var isDark: Bool { style == .black }
    func margins(_ canvas: CGSize) -> (side: CGFloat, top: CGFloat, bottom: CGFloat) {
        guard style != .none else { return (0, 0, 0) }
        let edge = min(canvas.width, canvas.height) * width
        return (edge, edge, style == .polaroid ? edge * 3.4 : edge)
    }
    func radius(_ canvas: CGSize) -> CGFloat { style == .none ? 0 : min(canvas.width, canvas.height) * 0.12 * roundness }
}

/// Several pictures in one. The one being edited is always the first.
struct PhotoCollage: Equatable, Sendable {
    /// `row`, `stack`, `mosaic`: whole pictures. `bands`: the shape of one picture, their sides are cut.
    enum Layout: CaseIterable, Sendable { case row, stack, mosaic, bands }
    static let most = 4, gaps = 0.0...0.04
    var others: [URL] = []
    var layout = Layout.row
    var gap = 0.01
    var isWhite = false

    /// The mosaic needs three pictures.
    static func layouts(for count: Int) -> [Layout] { count < 3 ? [.row, .stack, .bands] : Layout.allCases }

    /// Canvas and places of the pictures, in pixels, from the top left corner. `size`: of the picture being edited.
    func plan(_ size: CGSize) -> (canvas: CGSize, tiles: [CGRect]) {
        let w = size.width, h = size.height, n = others.count + 1, g = min(w, h) * gap
        guard n > 1 else { return (size, [CGRect(origin: .zero, size: size)]) }
        func cell(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect { CGRect(x: x, y: y, width: width, height: height) }
        switch layout {
        case .row: return (CGSize(width: w * CGFloat(n) + g * CGFloat(n - 1), height: h), (0..<n).map { cell(CGFloat($0) * (w + g), 0, w, h) })
        case .stack: return (CGSize(width: w, height: h * CGFloat(n) + g * CGFloat(n - 1)), (0..<n).map { cell(0, CGFloat($0) * (h + g), w, h) })
        case .bands:
            let one = (w - g * CGFloat(n - 1)) / CGFloat(n)
            return (size, (0..<n).map { cell(CGFloat($0) * (one + g), 0, one, h) })
        case .mosaic:
            if n >= 4 { return (CGSize(width: 2 * w + g, height: 2 * h + g), [cell(0, 0, w, h), cell(w + g, 0, w, h), cell(0, h + g, w, h), cell(w + g, h + g, w, h)]) }
            let small = (h - g) / 2, narrow = small * w / h
            return (CGSize(width: w + g + narrow, height: h), [cell(0, 0, w, h), cell(w + g, 0, narrow, small), cell(w + g, small + g, narrow, small)])
        }
    }

    /// A picture of this size fills its tile.
    static func fill(_ size: CGSize, _ tile: CGRect) -> CGRect {
        let s = max(tile.width / size.width, tile.height / size.height)
        return CGRect(x: tile.midX - size.width * s / 2, y: tile.midY - size.height * s / 2, width: size.width * s, height: size.height * s)
    }
}

struct PhotoBackdrop: Equatable, Sendable {
    /// `blur`: behind the character. `grey`: only the character keeps its colours. The others replace what is behind.
    enum Style: CaseIterable, Sendable { case none, blur, grey, clear, white, black }
    var style = Style.none
    var amount = 0.5
}

// MARK: - Everything

struct PhotoEdit: Equatable, Sendable {
    enum Format: String, CaseIterable, Sendable { case png, jpeg, heic; var suffix: String { self == .jpeg ? "jpg" : rawValue } }
    /// What the colours are put on.
    struct Base: Equatable, Sendable { var collage = PhotoCollage(), erased: [PhotoStroke] = [], backdrop = PhotoBackdrop() }

    var base = Base()
    var geometry = PhotoGeometry()
    /// Settings found for this picture by the improvement.
    var better: VideoLook?
    var betterAmount = 1.0
    var filter = VideoFilter.none, filterAmount = 1.0
    var look = VideoLook()
    var curves = PhotoCurves()
    var hidden: [PhotoHidden] = []
    var marks: [PhotoMark] = []
    var border = PhotoBorder()
    var format = Format.png
    var quality = 0.9
    var isDoubled = false

    /// Something is changed on the picture, not only its file: the copy has the badge.
    var isMarked: Bool {
        var edit = self
        edit.marks.removeAll(where: \.isEmpty)
        // Settings without the thing they belong to, and a full turn.
        if edit.base.collage.others.isEmpty { edit.base.collage = PhotoCollage() }
        if edit.base.backdrop.style == .none { edit.base.backdrop = PhotoBackdrop() }
        if edit.border.style == .none { edit.border = PhotoBorder() }
        if edit.better == nil { edit.betterAmount = 1 }
        if edit.filter == .none { edit.filterAmount = 1 }
        edit.geometry.quarters = (edit.geometry.quarters % 4 + 4) % 4
        let plain = PhotoEdit()
        (edit.format, edit.quality, edit.isDoubled) = (plain.format, plain.quality, plain.isDoubled)
        return edit != plain
    }

    /// Pixels of the copy. `size`: of the base.
    func outputSize(_ size: CGSize) -> CGSize {
        let c = geometry.canvas(size), m = border.margins(c), k: CGFloat = isDoubled ? 2 : 1
        return CGSize(width: max(1, (c.width + 2 * m.side).rounded()) * k, height: max(1, (c.height + m.top + m.bottom).rounded()) * k)
    }

    /// What was put on the picture stays at the same place on it when others come beside it.
    mutating func set(_ collage: PhotoCollage, size: CGSize) {
        func own(_ c: PhotoCollage) -> CGRect {
            let (canvas, tiles) = c.plan(size), f = PhotoCollage.fill(size, tiles[0])
            return CGRect(x: f.minX / canvas.width, y: f.minY / canvas.height, width: f.width / canvas.width, height: f.height / canvas.height)
        }
        func shorter(_ c: PhotoCollage) -> CGFloat { let s = c.plan(size).canvas; return min(s.width, s.height) }
        let a = own(base.collage), b = own(collage)
        // Sizes are parts of the shorter side of the whole, which changes too.
        let k = b.width * collage.plan(size).canvas.width / shorter(collage) / (a.width * base.collage.plan(size).canvas.width / shorter(base.collage))
        func go(_ p: CGPoint) -> CGPoint { CGPoint(x: b.minX + (p.x - a.minX) / a.width * b.width, y: b.minY + (p.y - a.minY) / a.height * b.height) }
        if own(base.collage) != b || k != 1 {
            for i in marks.indices {
                marks[i].points = marks[i].points.map(go)
                marks[i].size = CGSize(width: marks[i].size.width * k, height: marks[i].size.height * k)
                marks[i].weight *= k
            }
            for i in hidden.indices { hidden[i].middle = go(hidden[i].middle); hidden[i].size = CGSize(width: hidden[i].size.width * k, height: hidden[i].size.height * k) }
            for i in base.erased.indices { base.erased[i].points = base.erased[i].points.map(go); base.erased[i].width *= k }
        }
        let shape = { (c: PhotoCollage) -> CGFloat in let s = c.plan(size).canvas; return s.width / s.height }
        // Another shape: what was cut no longer means anything.
        if abs(shape(collage) - shape(base.collage)) > 0.001 { geometry.crop = PhotoGeometry.whole }
        base.collage = collage
    }
}

/// Each gesture is one step, whatever the number of changes it makes.
struct PhotoHistory {
    private(set) var past: [PhotoEdit] = [], future: [PhotoEdit] = []
    private var last = -10.0, isOpen = false
    static let most = 100, pause = 0.6

    /// `isHeld`: the button of the mouse is down, so this belongs to the same gesture as the change before it.
    mutating func note(_ old: PhotoEdit, at time: Double, isHeld: Bool) {
        if !isOpen || (!isHeld && time - last > Self.pause) {
            past = past.suffix(Self.most - 1) + [old]
            isOpen = true
        }
        future = []
        last = time
    }
    /// The last change could not be made: nothing is left of it.
    mutating func forget(backTo old: PhotoEdit) { if past.last == old { past.removeLast() }; isOpen = false }
    /// The next change begins a new step.
    mutating func close() { isOpen = false }
    mutating func undo(_ now: PhotoEdit) -> PhotoEdit? { guard let old = past.popLast() else { return nil }; future.append(now); isOpen = false; return old }
    mutating func redo(_ now: PhotoEdit) -> PhotoEdit? { guard let next = future.popLast() else { return nil }; past.append(now); isOpen = false; return next }
}

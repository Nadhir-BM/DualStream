import AppKit
import AVFoundation
import CoreImage

// MARK: - Editing a video

/// Another shape than the one of the game: 9:16 for phones, or a square.
struct VerticalFraming: Equatable, Sendable {
    enum Style: String, CaseIterable, Sendable { case fill, whole }
    /// `fill`: the game fills the height, its sides are cut. `whole`: the whole picture over a blurred background.
    var style: Style = .fill
    /// Part kept with `fill`: 0 = left edge, 1 = right edge.
    var position: Double = 0.5

    static let size = CGSize(width: 1080, height: 1920), square = CGSize(width: 1080, height: 1080)
    var canvas = VerticalFraming.size

    func apply(to source: CIImage) -> CIImage {
        let picture = source.transformed(by: .init(translationX: -source.extent.minX, y: -source.extent.minY))
        let size = canvas, canvas = CGRect(origin: .zero, size: size)
        let width = picture.extent.width, height = picture.extent.height
        guard width > 0, height > 0 else { return source }
        func scaled(_ s: CGFloat, along x: CGFloat) -> CIImage {
            picture.samplingLinear()
                .transformed(by: .init(scaleX: s, y: s))
                .transformed(by: .init(translationX: (size.width - width * s) * x, y: (size.height - height * s) / 2))
        }
        let cover = max(size.height / height, size.width / width)
        guard style == .whole else { return scaled(cover, along: min(max(position, 0), 1)).cropped(to: canvas) }
        let back = Self.blurred(scaled(cover, along: 0.5), height: size.height).cropped(to: canvas)
        return scaled(min(size.width / width, size.height / height), along: 0.5).composited(over: back).cropped(to: canvas)
    }

    /// `height`: of the whole picture, so that a small one gets the same blur.
    private static func blurred(_ picture: CIImage, height: CGFloat) -> CIImage {
        picture.clampedToExtent().applyingGaussianBlur(sigma: 40 * height / size.height)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.12])
    }

    /// The same background for the preview, from a small image of the video.
    static func backdrop(_ small: CIImage, context: CIContext) -> CGImage? {
        context.createCGImage(blurred(small, height: small.extent.height), from: small.extent)
    }
}

// MARK: - Moments

/// 0...1 without a jolt at either end.
func eased(_ x: Double) -> Double {
    let x = min(max(x, 0), 1)
    return x * x * x * (x * (x * 6 - 15) + 10)
}

private func between(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }

/// Something that is there during a part of the video only. Times are those of the original, in seconds.
protocol VideoMoment: Identifiable, Equatable, Sendable {
    var id: UUID { get }
    var start: Double { get set }
    var end: Double { get set }
}

enum Moments {
    static let shortest = 0.5
}

extension VideoMoment {
    /// 0 = not there, 1 = fully there. It comes and goes in `ramp` seconds, except at the two ends of the video.
    func presence(at t: Double, ramp: Double, duration: Double) -> Double {
        let begins = start > 0.05, stops = end < duration - 0.05
        guard !begins || t >= start, !stops || t <= end else { return 0 }
        let ramp = max(0.001, min(ramp, (end - start) / 2))
        return eased(min(begins ? (t - start) / ramp : 1, stops ? (end - t) / ramp : 1))
    }

    mutating func moveStart(to t: Double) { start = min(max(0, t), end - Moments.shortest) }
    mutating func moveEnd(to t: Double, duration: Double) { end = max(min(duration, t), start + Moments.shortest) }
    /// The same length, somewhere else.
    mutating func move(to t: Double, duration: Double) {
        let length = end - start
        start = max(0, min(t, duration - length))
        end = start + length
    }
}

/// A text laid over the video.
struct VideoText: VideoMoment {
    enum Place: CaseIterable, Sendable { case top, middle, bottom }
    enum Size: CaseIterable, Sendable {
        case small, medium, large
        var factor: Double { self == .small ? 0.045 : self == .medium ? 0.07 : 0.115 }
    }
    enum Color: CaseIterable, Sendable {
        case white, yellow, red, pink, blue, green
        var color: NSColor {
            switch self {
            case .white: return .white
            case .yellow: return NSColor(srgbRed: 1, green: 0.84, blue: 0.1, alpha: 1)
            case .red: return NSColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)
            case .pink: return NSColor(srgbRed: 1, green: 0.42, blue: 0.75, alpha: 1)
            case .blue: return NSColor(srgbRed: 0.3, green: 0.72, blue: 1, alpha: 1)
            case .green: return NSColor(srgbRed: 0.3, green: 0.9, blue: 0.45, alpha: 1)
            }
        }
    }
    static let longest = 80, ramp = 0.35

    var id = UUID()
    var start: Double, end: Double
    var text = ""
    /// nil once it has been moved by hand: its middle is then at `x`, `y`, from the top left corner, 0...1.
    var place: Place? = .bottom
    var x = 0.5, y = 0.5
    var size = Size.medium
    var color = Color.white

    var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Everything its picture depends on.
    struct Drawing: Hashable, Sendable { let words: String, size: Size, color: Color, canvas: CGSize }
    func drawing(_ canvas: CGSize) -> Drawing { Drawing(words: words, size: size, color: color, canvas: canvas) }

    /// The words alone on a clear picture, just large enough: the same one is laid over the preview and over the copy.
    static func picture(_ drawing: Drawing) -> CGImage? {
        let canvas = drawing.canvas, unit = min(canvas.width, canvas.height), style = NSMutableParagraphStyle(), shadow = NSShadow()
        guard !drawing.words.isEmpty, unit > 0 else { return nil }
        style.alignment = .center
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.75)
        shadow.shadowBlurRadius = unit * 0.014
        shadow.shadowOffset = NSSize(width: 0, height: -unit * 0.003)
        let text = NSAttributedString(string: drawing.words, attributes: [.font: NSFont.systemFont(ofSize: unit * drawing.size.factor, weight: .bold), .foregroundColor: drawing.color.color,
                                                                          .paragraphStyle: style, .shadow: shadow])
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading], edge = edge(canvas)
        let box = text.boundingRect(with: CGSize(width: canvas.width * 0.88, height: .greatestFiniteMagnitude), options: options).size
        let width = box.width.rounded(.up) + 2, height = box.height.rounded(.up)
        guard let context = CGContext(data: nil, width: Int(width + 2 * edge), height: Int(height + 2 * edge), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(with: CGRect(x: edge, y: edge, width: width, height: height), options: options)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Room for the shadow around the words.
    private static func edge(_ canvas: CGSize) -> CGFloat { (min(canvas.width, canvas.height) * 0.03).rounded() }

    /// Middle of a picture of this size on the canvas, from the top left corner, 0...1.
    func middle(_ picture: CGSize, on canvas: CGSize) -> CGPoint {
        // On a phone, the buttons of the applications cover the top and the bottom.
        let margin = canvas.height > canvas.width ? 0.14 : 0.07, half = (picture.height / 2 - Self.edge(canvas)) / canvas.height
        switch place {
        case .top: return CGPoint(x: 0.5, y: margin + half)
        case .middle: return CGPoint(x: 0.5, y: 0.5)
        case .bottom: return CGPoint(x: 0.5, y: 1 - margin - half)
        case nil: return CGPoint(x: x, y: y)
        }
    }
    /// It comes up a little while it appears. Part of the height of the canvas.
    static func rise(_ presence: Double) -> Double { (1 - presence) * 0.02 }
}

/// The picture comes closer to a place, then goes back.
struct VideoZoom: VideoMoment {
    static let scales = 1.2...4.0, ramp = 0.7
    var id = UUID()
    var start: Double, end: Double
    /// From the top left corner of the copy, 0...1.
    var x = 0.5, y = 0.5
    var scale = 2.0

    /// What is seen when it is fully there; never outside of the picture.
    var frame: CGRect {
        let side = 1 / min(max(scale, 1), 10)
        return CGRect(x: min(max(x - side / 2, 0), 1 - side), y: min(max(y - side / 2, 0), 1 - side), width: side, height: side)
    }
}

/// A part of the game that nobody should read.
struct VideoBlur: VideoMoment {
    enum Style: CaseIterable, Sendable { case blur, pixels }
    static let ramp = 0.25, smallest = 0.05
    var id = UUID()
    var start: Double, end: Double
    /// On the picture of the game, from its top left corner, 0...1.
    var frame = CGRect(x: 0.35, y: 0.4, width: 0.3, height: 0.2)
    var style = Style.blur
    /// Where the thing followed was found, in the order of the video; empty when the frame does not move.
    struct Point: Equatable, Sendable { var time: Double, frame: CGRect }
    var path: [Point] = []

    func frame(at t: Double) -> CGRect {
        guard let first = path.first, let last = path.last else { return frame }
        if t <= first.time { return first.frame }
        if t >= last.time { return last.frame }
        var low = 0, high = path.count - 1
        while high - low > 1 { let middle = (low + high) / 2; if path[middle].time <= t { low = middle } else { high = middle } }
        let a = path[low], b = path[high]
        return VideoEdit.mixed(a.frame, b.frame, (t - a.time) / max(b.time - a.time, 0.0001))
    }

    /// A bit more than the frame when it moves: a letter must not come out at the edge.
    func hidden(at t: Double) -> CGRect {
        let frame = frame(at: t)
        return path.isEmpty ? frame : frame.insetBy(dx: -frame.width * 0.12, dy: -frame.height * 0.12)
    }

    /// Placed by hand at `t`: what was followed before stays, what comes after moves along.
    mutating func place(_ new: CGRect, at t: Double) {
        let old = frame(at: t)
        frame = new
        for i in path.indices where path[i].time >= t - 0.02 {
            let f = path[i].frame, width = min(1, max(Self.smallest / 2, f.width + new.width - old.width)), height = min(1, max(Self.smallest / 2, f.height + new.height - old.height))
            path[i].frame = CGRect(x: min(max(0, f.minX + new.minX - old.minX), 1 - width), y: min(max(0, f.minY + new.minY - old.minY), 1 - height), width: width, height: height)
        }
    }

    /// What was just followed takes the place of what was known for the same moments.
    mutating func follow(_ points: [Point]) {
        guard let from = points.first?.time, let to = points.last?.time else { return }
        path = path.filter { $0.time < from - 0.001 } + points + path.filter { $0.time > to + 0.001 }
    }

    /// It is complete during the whole moment chosen: it comes before it and goes after it.
    func strength(at t: Double, ramp: Double, duration: Double) -> Double {
        var wide = self
        (wide.start, wide.end) = (start - ramp, end + ramp)
        return wide.presence(at: t, ramp: ramp, duration: duration)
    }

    func apply(to picture: CIImage, at t: Double, strength: Double) -> CIImage {
        let all = picture.extent, frame = hidden(at: t)
        guard strength > 0.001, all.height > 0 else { return picture }
        let hidden: CIImage
        switch style {
        case .blur: hidden = picture.clampedToExtent().applyingGaussianBlur(sigma: all.height * 0.035 * strength)
        case .pixels:
            hidden = picture.clampedToExtent().applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: max(1, all.height * 0.045 * strength), kCIInputCenterKey: CIVector(x: all.minX, y: all.minY)])
        }
        let place = CGRect(x: all.minX + frame.minX * all.width, y: all.maxY - frame.maxY * all.height, width: frame.width * all.width, height: frame.height * all.height)
        let shape = CIFilter(name: "CIRoundedRectangleGenerator", parameters: ["inputExtent": CIVector(cgRect: place), "inputRadius": all.height * 0.012, "inputColor": CIColor.white])?.outputImage
        return hidden.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: picture, kCIInputMaskImageKey: shape ?? CIImage.empty()]).cropped(to: all)
    }
}

// MARK: - Colours

/// One family of colours, in the mixer. 0 changes nothing.
struct VideoShade: Equatable, Hashable, Sendable {
    enum Family: Int, CaseIterable, Sendable {
        case red, orange, yellow, green, blue, purple
        /// Its place on the wheel, in degrees.
        var hue: Double { [0, 30, 60, 125, 215, 290][rawValue] }
    }
    /// -1...1
    var hue = 0.0, color = 0.0, light = 0.0
}

/// Settings of the picture. The first three are 1 when they change nothing, the others 0.
struct VideoLook: Equatable, Sendable {
    var light = 1.0, contrast = 1.0, color = 1.0
    /// -1...1
    var exposure = 0.0, highlights = 0.0, shadows = 0.0, blacks = 0.0, vibrance = 0.0, warmth = 0.0, tint = 0.0
    /// 0...1
    var sharpness = 0.0, vignette = 0.0
    var shades = [VideoShade](repeating: VideoShade(), count: VideoShade.Family.allCases.count)

    static let numbers: [WritableKeyPath<VideoLook, Double>] = [\.light, \.contrast, \.color, \.exposure, \.highlights, \.shadows, \.blacks, \.vibrance, \.warmth, \.tint, \.sharpness, \.vignette]

    func mixed(_ b: VideoLook, _ p: Double) -> VideoLook {
        var mix = b
        for number in Self.numbers { mix[keyPath: number] = between(self[keyPath: number], b[keyPath: number], p) }
        mix.shades = zip(shades, b.shades).map { VideoShade(hue: between($0.hue, $1.hue, p), color: between($0.color, $1.color, p), light: between($0.light, $1.light, p)) }
        return mix
    }

    /// The largest change of one setting.
    func distance(_ b: VideoLook) -> Double {
        let shades = zip(shades, b.shades).map { max(abs($0.hue - $1.hue), abs($0.color - $1.color), abs($0.light - $1.light)) }
        return (Self.numbers.map { abs(self[keyPath: $0] - b[keyPath: $0]) } + shades).max() ?? 0
    }

    /// On values as they are shown.
    fileprivate func colours(_ picture: CIImage) -> CIImage {
        var picture = Grade(light: (light - 1) * 0.5, contrast: contrast, color: color, slope: [1 + warmth * 0.22, 1 - tint * 0.16, 1 - warmth * 0.22]).apply(to: picture)
        if vibrance != 0 { picture = picture.applyingFilter("CIVibrance", parameters: ["inputAmount": vibrance]) }
        if highlights != 0 || shadows != 0 || blacks != 0 {
            // Three humps added to the straight line: over the dark, over the bright, and at the very bottom.
            // Not more, or a dark part would become brighter than a lighter one.
            let s = shadows * (shadows > 0 ? 0.95 : 0.6), h = highlights * 0.95, b = blacks * 0.12
            let curve = CIVector(x: b, y: 1 + s - 3 * b, z: -2 * s + h + 3 * b, w: s - h - b)
            picture = picture.applyingFilter("CIColorClamp").applyingFilter("CIColorPolynomial", parameters: ["inputRedCoefficients": curve, "inputGreenCoefficients": curve, "inputBlueCoefficients": curve])
        }
        if shades.contains(where: { $0 != VideoShade() }) {
            picture = picture.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": ShadeCube.side, "inputCubeData": ShadeCube.data(shades)])
        }
        return picture
    }

    /// On linear light.
    fileprivate func finish(_ picture: CIImage) -> CIImage {
        var picture = picture
        let all = picture.extent
        if sharpness > 0 { picture = picture.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: sharpness * 1.6, kCIInputRadiusKey: all.height * 0.0025]).cropped(to: all) }
        if vignette > 0 {
            let far = hypot(all.width, all.height) / 2
            let shade = CIFilter(name: "CIRadialGradient", parameters: ["inputCenter": CIVector(x: all.midX, y: all.midY), "inputRadius0": far * 0.45, "inputRadius1": far * 1.05,
                                                                       "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: vignette * 0.9)])?.outputImage
            if let shade { picture = shade.cropped(to: all).composited(over: picture) }
        }
        return picture
    }
}

/// Every colour and what the mixer makes of it. Kept: the same one serves for all the images of a video.
private enum ShadeCube {
    static let side = 32
    private static let lock = NSLock()
    private static var last: [(shades: [VideoShade], data: Data)] = []

    static func data(_ shades: [VideoShade]) -> Data {
        if let known = lock.withLock({ last.first { $0.shades == shades }?.data }) { return known }
        let data = make(shades)
        lock.withLock { last = [(shades, data)] + last.prefix(3) }
        return data
    }

    private static func make(_ shades: [VideoShade]) -> Data {
        let places = VideoShade.Family.allCases.map(\.hue), n = places.count
        var values = [Float](repeating: 1, count: side * side * side * 4), i = 0
        for blue in 0..<side { for green in 0..<side { for red in 0..<side {
            let rgb = [red, green, blue].map { Double($0) / Double(side - 1) }, top = rgb.max()!, low = rgb.min()!, spread = top - low
            var out = rgb
            if spread > 0.0001 {
                var hue = top == rgb[0] ? (rgb[1] - rgb[2]) / spread : top == rgb[1] ? 2 + (rgb[2] - rgb[0]) / spread : 4 + (rgb[0] - rgb[1]) / spread
                hue = (hue * 60 + 360).truncatingRemainder(dividingBy: 360)
                // Between two families, a bit of each: no line where one ends.
                let after = places.firstIndex { $0 > hue } ?? n, a = after - 1, b = after % n
                let part = (hue - places[a]) / ((after == n ? 360 : places[after]) - places[a]), smooth = eased(part)
                let shift = between(shades[a].hue, shades[b].hue, smooth), colour = between(shades[a].color, shades[b].color, smooth), light = between(shades[a].light, shades[b].light, smooth)
                let saturation = spread / top, new = (hue + shift * 40 + 360).truncatingRemainder(dividingBy: 360) / 60
                let v = min(1, max(0, top * (1 + light * 0.6 * saturation))), s = min(1, max(0, saturation * (1 + colour)))
                out = [5.0, 3, 1].map { k in
                    let x = (k + new).truncatingRemainder(dividingBy: 6)
                    return v - v * s * max(0, min(x, 4 - x, 1))
                }
            }
            for c in 0..<3 { values[i + c] = Float(out[c]) }
            i += 4
        } } }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

enum VideoFilter: CaseIterable, Sendable {
    case none, cinema, blockbuster, drama, faded, vivid, pop, pastel, golden, sunset, warm, cold, night, neon, forest, rose, retro, sepia, noir, silver

    fileprivate var grade: Grade {
        switch self {
        case .none: return Grade()
        case .cinema: return Grade(contrast: 1.1, color: 0.92, slope: [1.08, 1, 0.9], shift: [-0.03, 0.005, 0.05])
        case .blockbuster: return Grade(contrast: 1.18, color: 1.12, slope: [1.18, 0.98, 0.78], shift: [-0.08, 0.01, 0.11])
        case .drama: return Grade(light: -0.03, contrast: 1.35, color: 0.72)
        case .faded: return Grade(contrast: 0.8, color: 0.8, slope: [0.95, 0.95, 0.95], shift: [0.07, 0.07, 0.08])
        case .vivid: return Grade(contrast: 1.08, color: 1.4)
        case .pop: return Grade(light: 0.03, contrast: 1.2, color: 1.75)
        case .pastel: return Grade(light: 0.05, contrast: 0.82, color: 0.75, slope: [1, 0.97, 1], shift: [0.05, 0.04, 0.06])
        case .golden: return Grade(contrast: 1.05, color: 1.1, slope: [1.14, 1.03, 0.72], shift: [0.02, 0.01, 0])
        case .sunset: return Grade(contrast: 1.08, color: 1.2, slope: [1.2, 0.9, 0.82], shift: [0.02, -0.01, 0.05])
        case .warm: return Grade(slope: [1.06, 1, 0.86], shift: [0.02, 0.005, 0])
        case .cold: return Grade(slope: [0.9, 0.98, 1.06], shift: [0, 0, 0.02])
        case .night: return Grade(light: -0.08, contrast: 1.1, color: 0.7, slope: [0.7, 0.85, 1.12], shift: [0, 0, 0.04])
        case .neon: return Grade(contrast: 1.2, color: 1.55, slope: [1.08, 0.88, 1.18], shift: [0.03, -0.02, 0.07])
        case .forest: return Grade(contrast: 1.05, color: 0.95, slope: [0.9, 1.06, 0.84], shift: [0, 0.02, 0.01])
        case .rose: return Grade(contrast: 0.97, color: 1.02, slope: [1.08, 0.92, 1.0], shift: [0.03, 0, 0.03])
        case .retro: return Grade(contrast: 0.9, color: 0.7, slope: [0.96, 0.94, 0.78], shift: [0.07, 0.04, 0.06])
        case .sepia: return Grade(contrast: 1.02, color: 0, slope: [1.07, 0.93, 0.72], shift: [0.03, 0.01, 0])
        case .noir: return Grade(contrast: 1.2, color: 0)
        case .silver: return Grade(light: 0.04, contrast: 0.88, color: 0, slope: [0.98, 1, 1.03], shift: [0.02, 0.02, 0.03])
        }
    }
}

/// Numbers only: going from one filter to another is going from one set of numbers to the other.
private struct Grade: Equatable {
    var light = 0.0, contrast = 1.0, color = 1.0
    var slope = SIMD3(1.0, 1, 1), shift = SIMD3(0.0, 0, 0)

    func mixed(_ b: Grade, _ p: Double) -> Grade {
        Grade(light: between(light, b.light, p), contrast: between(contrast, b.contrast, p), color: between(color, b.color, p),
              slope: slope + (b.slope - slope) * p, shift: shift + (b.shift - shift) * p)
    }

    /// On values as they are shown.
    func apply(to picture: CIImage) -> CIImage {
        var picture = picture
        if light != 0 || contrast != 1 || color != 1 {
            picture = picture.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: light, kCIInputContrastKey: contrast, kCIInputSaturationKey: color])
        }
        guard slope != SIMD3(1, 1, 1) || shift != SIMD3(0, 0, 0) else { return picture }
        return picture.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: slope.x, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: slope.y, z: 0, w: 0),
                                                                   "inputBVector": CIVector(x: 0, y: 0, z: slope.z, w: 0), "inputBiasVector": CIVector(x: shift.x, y: shift.y, z: shift.z, w: 0)])
    }
}

/// What is done to the pictures of the game themselves: colours, then the hidden parts.
struct VideoPaint: Equatable, Sendable {
    private var look = VideoLook(), filter = Grade()
    private var blurs: [VideoBlur] = []
    /// Of each blur, for those that come or go in the preview.
    private var strengths: [UUID: Double] = [:]
    private var duration = 0.0, speed = 1.0

    init(_ edit: VideoEdit) {
        look = edit.look
        filter = Grade().mixed(edit.filter.grade, edit.filterAmount)
        (blurs, duration, speed) = (edit.blurs, edit.duration, edit.speed)
    }

    var changesNothing: Bool { look == VideoLook() && filter == Grade() && blurs.isEmpty }

    /// Part of the way to `b`.
    func mixed(_ b: VideoPaint, _ p: Double) -> VideoPaint {
        var mix = b
        (mix.look, mix.filter) = (look.mixed(b.look, p), filter.mixed(b.filter, p))
        for blur in b.blurs { mix.strengths[blur.id] = between(blurs.contains { $0.id == blur.id && $0.style == blur.style } ? strengths[blur.id] ?? 1 : 0, 1, p) }
        for blur in blurs where !b.blurs.contains(where: { $0.id == blur.id }) {
            mix.blurs.append(blur)
            mix.strengths[blur.id] = between(strengths[blur.id] ?? 1, 0, p)
        }
        return mix
    }

    func apply(to picture: CIImage, at t: Double) -> CIImage {
        var picture = picture
        if look != VideoLook() || filter != Grade() {
            if look.exposure != 0 { picture = picture.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: look.exposure * 1.5]) }
            // On the values as they are shown: on linear light, a little contrast would already crush the dark parts.
            picture = look.finish(filter.apply(to: look.colours(picture.applyingFilter("CILinearToSRGBToneCurve"))).applyingFilter("CISRGBToneCurveToLinear"))
        }
        for blur in blurs {
            picture = blur.apply(to: picture, at: t, strength: blur.strength(at: t, ramp: VideoBlur.ramp * speed, duration: duration) * (strengths[blur.id] ?? 1))
        }
        return picture
    }
}

/// What the player shows: read by the player on its own thread.
final class LivePaint: @unchecked Sendable {
    private let lock = NSLock()
    private var old: VideoPaint, new: VideoPaint
    /// `began`: when its first picture was asked for. The player can take longer than the whole movement to get ready for
    /// its first filter; counted from the click, the filter would then come at once.
    private var asked = 0.0, began: Double?
    static let length = 0.4, patience = 1.5

    init() {
        old = VideoPaint(VideoEdit(duration: 0))
        new = old
    }

    /// `isSmooth`: one goes into the other instead of taking its place at once.
    func show(_ paint: VideoPaint, isSmooth: Bool) {
        let now = CACurrentMediaTime()
        lock.withLock {
            guard paint != new else { return }
            old = isSmooth ? mix(now) : paint
            (new, asked, began) = (paint, now, nil)
        }
    }
    var isMoving: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { old != new && now - (began ?? now) < Self.length && (began != nil || now - asked < Self.patience) }
    }

    func apply(to picture: CIImage, at t: Double) -> CIImage {
        let now = CACurrentMediaTime()
        return lock.withLock {
            if began == nil { began = now }
            return mix(now)
        }.apply(to: picture, at: t)
    }

    private func mix(_ now: Double) -> VideoPaint {
        let p = (now - (began ?? now)) / Self.length
        return p >= 1 || old == new ? new : old.mixed(new, eased(p))
    }
}

// MARK: - Sound

/// A song under the whole copy; it starts again when it is too short.
struct VideoMusic: Equatable, Sendable {
    static let opening = 0.8, closing = 1.5
    let url: URL, title: String
    /// In seconds.
    let length: Double
    /// Place of the song where the copy begins.
    var from = 0.0
    var volume = 0.6
}

/// Something said while watching.
struct VideoVoice: Identifiable, Equatable, Sendable {
    var id = UUID()
    let url: URL
    /// Place in the original video.
    var start: Double
    /// Seconds heard, whatever the speed of the video.
    var length: Double
}

// MARK: - The whole edit

/// Everything chosen for a copy. Times are those of the original video, in seconds.
struct VideoEdit: Equatable, Sendable {
    enum Format: CaseIterable, Sendable {
        case original, vertical, square
        var canvas: CGSize? { self == .original ? nil : self == .vertical ? VerticalFraming.size : VerticalFraming.square }
    }
    enum Output: CaseIterable, Sendable { case full, light, gif }
    static let speeds = [0.25, 0.5, 1, 1.5, 2, 4]

    /// Of the original.
    var duration: Double
    /// Parts kept, in order. Two neighbours that touch are only separated by a cut.
    var pieces: [TrimRange]
    var format = Format.original
    var framing = VerticalFraming()
    var speed = 1.0
    /// 0...2
    var volume = 1.0
    var isMuted = false
    var fades = false
    var texts: [VideoText] = []
    var zooms: [VideoZoom] = []
    var blurs: [VideoBlur] = []
    var look = VideoLook()
    var filter = VideoFilter.none
    var filterAmount = 1.0
    var music: VideoMusic?
    var voices: [VideoVoice] = []
    var voiceVolume = 1.0
    /// What is left of the game and of the music while someone speaks: 1 = they are not lowered.
    var underVoice = 0.3
    var output = Output.full

    init(duration: Double) {
        self.duration = duration
        pieces = [TrimRange(start: 0, end: duration)]
    }

    /// The pieces without the cuts that remove nothing.
    var kept: [TrimRange] {
        pieces.reduce(into: []) { list, piece in
            if let last = list.last, piece.start - last.end < 0.001 { list[list.count - 1].end = piece.end } else { list.append(piece) }
        }
    }
    /// Length of the copy.
    var length: Double { pieces.reduce(0) { $0 + $1.end - $1.start } / speed }

    var changesPicture: Bool { format != .original || speed != 1 || texts.contains { !$0.words.isEmpty } || !zooms.isEmpty || !VideoPaint(self).changesNothing }
    /// A muted copy has no sound at all: nothing to compute.
    var changesSound: Bool { !isMuted && (volume != 1 || fades) || music != nil || !voices.isEmpty }

    func isChanged(duration: Double) -> Bool {
        let kept = kept
        return changesPicture || changesSound || isMuted || output != .full || kept.count != 1 || kept[0].start > 0.01 || kept[0].end < duration - 0.01
    }

    /// Something is changed, not only the kind of file: the copy has the badge.
    var isMarked: Bool {
        var edit = self
        edit.output = .full
        return edit.isChanged(duration: duration)
    }

    // MARK: Times

    /// Where a moment of the original is found in the copy; for a removed one, where the video goes on after it.
    func copyTime(_ original: Double) -> Double {
        pieces.reduce(0) { $0 + min(max(original - $1.start, 0), $1.end - $1.start) } / speed
    }

    func originalTime(_ copy: Double) -> Double {
        var left = max(0, copy) * speed
        for piece in pieces {
            if left < piece.end - piece.start { return piece.start + left }
            left -= piece.end - piece.start
        }
        return pieces.last?.end ?? 0
    }

    // MARK: Pieces

    /// The piece at `seconds`, or the nearest one.
    func piece(at seconds: Double) -> Int {
        pieces.firstIndex { seconds >= $0.start && seconds < $0.end }
            ?? pieces.indices.min { distance(pieces[$0], seconds) < distance(pieces[$1], seconds) } ?? 0
    }
    private func distance(_ p: TrimRange, _ t: Double) -> Double { max(p.start - t, t - p.end, 0) }

    func canCut(at seconds: Double) -> Bool {
        pieces.contains { seconds - $0.start >= TrimRange.shortest && $0.end - seconds >= TrimRange.shortest }
    }

    mutating func cut(at seconds: Double) {
        guard canCut(at: seconds) else { return }
        let i = piece(at: seconds), end = pieces[i].end
        pieces[i].end = seconds
        pieces.insert(TrimRange(start: seconds, end: end), at: i + 1)
    }

    mutating func remove(_ i: Int) { if pieces.count > 1, pieces.indices.contains(i) { pieces.remove(at: i) } }

    /// An end never goes over the piece next to it.
    mutating func moveStart(_ i: Int, to seconds: Double) { pieces[i].moveStart(to: max(seconds, i > 0 ? pieces[i - 1].end : 0)) }
    mutating func moveEnd(_ i: Int, to seconds: Double, duration: Double) {
        pieces[i].moveEnd(to: seconds, duration: i + 1 < pieces.count ? pieces[i + 1].start : duration)
    }

    // MARK: Zooms

    /// Free place around `t`; two zooms never overlap.
    private func room(at t: Double, without id: UUID? = nil) -> ClosedRange<Double> {
        let others = zooms.filter { $0.id != id }
        let low = others.filter { $0.end <= t + 0.001 }.map(\.end).max() ?? 0, high = others.filter { $0.start >= t - 0.001 }.map(\.start).min() ?? duration
        return low...max(low, high)
    }

    func canZoom(at t: Double) -> Bool {
        let room = room(at: t)
        return room.upperBound - room.lowerBound >= Moments.shortest && !zooms.contains { t > $0.start - 0.001 && t < $0.end - 0.001 }
    }

    /// The new one, `length` seconds long if there is room.
    mutating func addZoom(at t: Double, length: Double) -> UUID? {
        guard canZoom(at: t) else { return nil }
        let room = room(at: t), length = min(length, room.upperBound - room.lowerBound), start = min(max(t, room.lowerBound), room.upperBound - length)
        let zoom = VideoZoom(start: start, end: start + length)
        zooms.append(zoom)
        zooms.sort { $0.start < $1.start }
        return zoom.id
    }

    /// Replaces the one that has the same id, kept between its neighbours.
    mutating func place(_ zoom: VideoZoom) {
        guard let i = zooms.firstIndex(where: { $0.id == zoom.id }) else { return }
        let room = room(at: (zooms[i].start + zooms[i].end) / 2, without: zoom.id), old = zooms[i]
        var new = zoom
        if abs((new.end - new.start) - (old.end - old.start)) < 0.0001 { // moved, not resized
            let length = new.end - new.start
            new.start = min(max(new.start, room.lowerBound), max(room.lowerBound, room.upperBound - length))
            new.end = min(new.start + length, room.upperBound)
        } else {
            (new.start, new.end) = (max(new.start, room.lowerBound), min(new.end, room.upperBound))
        }
        zooms[i] = new
    }

    /// Part of the picture seen at `t`, from the top left corner, 0...1.
    func view(at t: Double) -> CGRect {
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let (zoom, p) = zooms.map({ ($0, $0.presence(at: t, ramp: VideoZoom.ramp * speed, duration: duration)) }).max(by: { $0.1 < $1.1 }), p > 0 else { return whole }
        return Self.mixed(whole, zoom.frame, p)
    }

    static func mixed(_ a: CGRect, _ b: CGRect, _ p: Double) -> CGRect {
        CGRect(x: between(a.minX, b.minX, p), y: between(a.minY, b.minY, p), width: between(a.width, b.width, p), height: between(a.height, b.height, p))
    }

    // MARK: Sound

    /// Moments of the copy where someone speaks.
    private var spoken: [ClosedRange<Double>] { voices.map { let c = copyTime($0.start); return c...(c + $0.length) } }

    /// 0...1: someone speaks at this moment of the copy.
    private func speech(_ c: Double) -> Double {
        guard underVoice < 1 else { return 0 }
        return spoken.map { min(max(min(c - $0.lowerBound, $0.upperBound - c) / 0.3 + 1, 0), 1) }.max() ?? 0
    }
    private func fade(_ c: Double, _ opening: Double, _ closing: Double) -> Double {
        let half = max(0.001, length / 2)
        return min(max(min(c / min(opening, half), (length - c) / min(closing, half)), 0), 1)
    }

    /// Loudness of the game at `c` seconds in the copy.
    func gameLevel(_ c: Double) -> Double { isMuted ? 0 : volume * (fades ? fade(c, 1, 1) : 1) * (1 - (1 - underVoice) * speech(c)) }
    func musicLevel(_ c: Double) -> Double { (music?.volume ?? 0) * fade(c, VideoMusic.opening, VideoMusic.closing) * (1 - (1 - underVoice) * speech(c)) }

    /// Moments of the copy where a level begins or stops changing.
    private var turns: [Double] {
        let near = [0, 1, VideoMusic.opening, length / 2, length - VideoMusic.closing, length - 1, length]
        let speech = underVoice < 1 ? spoken.flatMap { [$0.lowerBound - 0.3, $0.lowerBound, $0.upperBound, $0.upperBound + 0.3] } : []
        return Set((near + speech).map { min(max($0, 0), length) }).sorted()
    }

    /// Follows `level` from `from` to `to` seconds of the copy; `place`: the same moment on the time of the track.
    private func follow(_ level: (Double) -> Double, on sound: AVMutableAudioMixInputParameters, from: Double, to: Double, place: (Double) -> Double) {
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
        let stops = [from] + turns.filter { $0 > from + 0.001 && $0 < to - 0.001 } + [to]
        sound.setVolume(Float(level(from)), at: time(place(from)))
        for (a, b) in zip(stops, stops.dropFirst()) where b - a > 0.002 && level(a) != level(b) {
            sound.setVolumeRamp(fromStartVolume: Float(level(a)), toEndVolume: Float(level(b)), timeRange: CMTimeRange(start: time(place(a)), end: time(place(b))))
        }
    }

    /// Sound of the game. `isCopy`: these tracks are those of the copy; else those of the original, for the preview.
    func gameMix(_ tracks: [AVAssetTrack], isCopy: Bool) -> [AVMutableAudioMixInputParameters] {
        tracks.map { track in
            let sound = AVMutableAudioMixInputParameters(track: track)
            sound.audioTimePitchAlgorithm = .spectral // voices keep their pitch
            if isCopy { follow(gameLevel, on: sound, from: 0, to: length) { $0 } } else {
                var c = 0.0
                for piece in kept {
                    let from = c, to = c + (piece.end - piece.start) / speed
                    follow(gameLevel, on: sound, from: from, to: to) { piece.start + ($0 - from) * speed }
                    c = to
                }
            }
            return sound
        }
    }

    /// A line of sound added to the one of the game.
    struct BandLine: @unchecked Sendable { let track: AVMutableCompositionTrack, isMusic: Bool }

    /// Adds the music and the voices to `movie`, on the time of the copy.
    func addBand(to movie: AVMutableComposition) async throws -> [BandLine] {
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
        let length = length
        var lines: [BandLine] = []
        // A track is nothing without its file, which it does not keep.
        func sound(_ url: URL) async throws -> (AVAsset, AVAssetTrack, Double)? {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
            return (asset, track, try await track.load(.timeRange).duration.seconds)
        }
        if let music, let (file, track, song) = try await sound(music.url), song > 0.1, let line = movie.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            var at = 0.0, from = min(max(music.from, 0), song - 0.1)
            while length - at > 0.01 {
                let part = min(song - from, length - at)
                try line.insertTimeRange(CMTimeRange(start: time(from), duration: time(part)), of: track, at: time(at))
                at += part
                from = 0
            }
            withExtendedLifetime(file) {}
            lines.append(BandLine(track: line, isMusic: true))
        }
        for voice in voices {
            let at = copyTime(voice.start)
            guard length - at > 0.05, let (file, track, spoken) = try await sound(voice.url), let line = movie.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try line.insertTimeRange(CMTimeRange(start: .zero, duration: time(min(spoken, voice.length, length - at))), of: track, at: time(at))
            withExtendedLifetime(file) {}
            lines.append(BandLine(track: line, isMusic: false))
        }
        return lines
    }

    func bandMix(_ lines: [BandLine]) -> [AVMutableAudioMixInputParameters] {
        lines.map { line in
            let sound = AVMutableAudioMixInputParameters(track: line.track)
            if line.isMusic { follow(musicLevel, on: sound, from: 0, to: length) { $0 } } else { sound.setVolume(Float(voiceVolume), at: .zero) }
            return sound
        }
    }

    // MARK: Picture

    /// `size`: of the original video. `isCopy`: the pictures come at the time of the copy. `scale`: of the pictures written.
    /// `hdr`: the light curve of the original, when the copy keeps it.
    func composition(for asset: AVAsset, size: CGSize, isCopy: Bool, frame: CMTime? = nil, scale: CGFloat = 1, hdr: String? = nil) async throws -> AVVideoComposition {
        let canvas = format.canvas ?? size, output = CGSize(width: (canvas.width * scale / 2).rounded() * 2, height: (canvas.height * scale / 2).rounded() * 2)
        var framing = format == .original ? nil : framing
        framing?.canvas = canvas
        let texts: [(VideoText, CIImage)] = texts.compactMap { text in VideoText.picture(text.drawing(canvas)).map { (text, CIImage(cgImage: $0)) } }
        let shape = framing, paint = VideoPaint(self), edit = self
        let badge = isMarked ? Watermark.picture(for: canvas, isLinear: true).map { CIImage(cgImage: $0) } : nil
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let now = request.compositionTime.seconds, t = isCopy ? edit.originalTime(now) : now
            let game = paint.apply(to: request.sourceImage, at: t)
            var picture = shape?.apply(to: game) ?? game
            let all = picture.extent, view = edit.view(at: t)
            if view.width < 1 {
                picture = picture.samplingLinear().transformed(by: CGAffineTransform(translationX: -all.minX - view.minX * all.width, y: -all.minY - (1 - view.maxY) * all.height)
                    .concatenating(.init(scaleX: 1 / view.width, y: 1 / view.height)).concatenating(.init(translationX: all.minX, y: all.minY))).cropped(to: all)
            }
            for (text, words) in texts {
                let p = text.presence(at: t, ramp: VideoText.ramp * edit.speed, duration: edit.duration)
                guard p > 0 else { continue }
                let middle = text.middle(words.extent.size, on: canvas)
                let place = words.transformed(by: .init(translationX: (all.minX + middle.x * canvas.width - words.extent.width / 2).rounded(),
                                                        y: (all.maxY - (middle.y + VideoText.rise(p)) * canvas.height - words.extent.height / 2).rounded()))
                picture = place.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: p)]).composited(over: picture)
            }
            picture = picture.cropped(to: all)
            if let badge { picture = Watermark.draw(badge, on: picture, canvas) }
            if scale != 1 {
                picture = picture.samplingLinear().transformed(by: .init(translationX: -all.minX, y: -all.minY)).transformed(by: .init(scaleX: output.width / all.width, y: output.height / all.height))
            }
            request.finish(with: picture, context: nil)
        }
        if format.canvas != nil || scale != 1 { composition.renderSize = output }
        if let frame {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid // else the duration is ignored
            composition.frameDuration = frame
        }
        // Phones and social networks: ordinary colours, also from an HDR game.
        composition.colorPrimaries = hdr == nil ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_ITU_R_2020
        composition.colorTransferFunction = hdr ?? AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = hdr == nil ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_2020
        return composition
    }
}

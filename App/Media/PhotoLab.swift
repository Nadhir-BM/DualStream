import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers
import Vision

// MARK: - Colours

/// Everything that is done to the picture itself; one can go smoothly into the next one.
struct PhotoPaint: Equatable, Sendable {
    private var better: VideoPaint, main: VideoPaint
    private var curves: [Double]?
    private var hidden: [PhotoHidden]
    private var strengths: [UUID: Double] = [:]
    private let geometry: PhotoGeometry

    init(_ edit: PhotoEdit) {
        var a = VideoEdit(duration: 1), b = a
        if let better = edit.better { a.look = VideoLook().mixed(better, edit.betterAmount) }
        (b.look, b.filter, b.filterAmount) = (edit.look, edit.filter, edit.filterAmount)
        (better, main) = (VideoPaint(a), VideoPaint(b))
        curves = edit.curves.isStraight ? nil : edit.curves.table
        hidden = edit.hidden
        geometry = edit.geometry
    }

    private static let straight = PhotoCurves().table

    func mixed(_ b: PhotoPaint, _ p: Double) -> PhotoPaint {
        var mix = b
        (mix.better, mix.main) = (better.mixed(b.better, p), main.mixed(b.main, p))
        if curves != b.curves { mix.curves = zip(curves ?? Self.straight, b.curves ?? Self.straight).map { $0 + ($1 - $0) * p } }
        for h in b.hidden { let was = hidden.contains { $0.id == h.id && $0.style == h.style } ? strengths[h.id] ?? 1 : 0; mix.strengths[h.id] = was + (1 - was) * p }
        for h in hidden where !b.hidden.contains(where: { $0.id == h.id }) { mix.hidden.append(h); mix.strengths[h.id] = (strengths[h.id] ?? 1) * (1 - p) }
        return mix
    }

    func apply(to source: CIImage) -> CIImage {
        var picture = main.apply(to: better.apply(to: source, at: 0), at: 0)
        if let curves {
            let data = curves.map(Float.init).withUnsafeBufferPointer { Data(buffer: $0) }
            picture = picture.applyingFilter("CIColorCurves", parameters: ["inputCurvesData": data, "inputCurvesDomain": CIVector(x: 0, y: 1), "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!])
        }
        let all = source.extent, place = PhotoPlace(all.size, geometry)
        for h in hidden {
            let strength = strengths[h.id] ?? 1, box = place.box(h.middle, h.size), side = min(all.width, all.height)
            guard strength > 0.001, box.width > 0, box.height > 0 else { continue }
            let covered: CIImage
            switch h.style {
            case .blur: covered = picture.clampedToExtent().applyingGaussianBlur(sigma: side * 0.035 * strength)
            case .pixels: covered = picture.clampedToExtent().applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: max(1, side * 0.045 * strength), kCIInputCenterKey: CIVector(x: 0, y: 0)])
            }
            // The box is straight on screen: it is brought back onto the picture, whose origin is at the bottom.
            let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: ["inputExtent": CIVector(cgRect: box), "inputRadius": min(place.unit * 0.012, box.width / 2, box.height / 2), "inputColor": CIColor.white])?.outputImage
            let back = place.transform.inverted().concatenating(CGAffineTransform(scaleX: 1, y: -1)).concatenating(.init(translationX: 0, y: all.height))
            picture = covered.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: picture, kCIInputMaskImageKey: mask?.transformed(by: back) ?? CIImage.empty()]).cropped(to: all)
        }
        return picture.cropped(to: all)
    }
}

// MARK: - Improvement

extension VideoLook {
    /// Settings that suit this picture: they bring its light to the middle and give a little life to dull colours.
    static func better(for picture: CGImage) -> VideoLook {
        let width = 96, height = 54
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            c.interpolationQuality = .medium
            c.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var lights: [Double] = [], life = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Double(bytes[i]) / 255, g = Double(bytes[i + 1]) / 255, b = Double(bytes[i + 2]) / 255, top = max(r, g, b)
            lights.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            life += top > 0.05 ? (top - min(r, g, b)) / top : 0
        }
        lights.sort()
        life /= Double(lights.count)
        func at(_ p: Double) -> Double { lights[Int(p * Double(lights.count - 1))] }
        let mean = lights.reduce(0, +) / Double(lights.count), spread = at(0.98) - at(0.02)
        var look = VideoLook()
        look.contrast = 1 + min(max((0.85 - spread) * 0.3, 0.02), 0.12)
        // A quarter of the way only: a night must stay a night. More contrast makes the dark darker, which counts too.
        let wanted = (mean + (0.44 - mean) * 0.25 - 0.5) / look.contrast + 0.5
        look.exposure = min(max(2.2 * log2(max(wanted, 0.05) / max(mean, 0.05)) / 1.5, -0.3), 0.7)
        look.shadows = min(max((0.16 - at(0.25)) * 2.2, 0), 0.3)
        look.highlights = at(0.98) > 0.96 ? -0.2 : 0
        look.vibrance = min(max((0.62 - life) * 0.6, 0.06), 0.3)
        look.sharpness = 0.15
        return look
    }
}

// MARK: - Removing something

/// Covers what was painted with a similar part of the same picture, whose light is adjusted to join its surroundings.
enum PhotoHealer {
    static func heal(_ picture: CGImage, _ stroke: PhotoStroke) -> CGImage? {
        let w = picture.width, h = picture.height, unit = Double(min(w, h)), space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let m = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        c.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        m.translateBy(x: 0, y: CGFloat(h)); m.scaleBy(x: 1, y: -1)
        m.setLineCap(.round); m.setLineJoin(.round); m.setStrokeColor(gray: 1, alpha: 1)
        // Edges as soft as two or three pixels.
        let path = PhotoStroke.path(stroke.points.map { CGPoint(x: $0.x * Double(w), y: $0.y * Double(h)) }), wide = max(2, stroke.width * unit)
        for (more, value) in [(3.0, 0.25), (1.5, 0.6), (0, 1)] { m.setStrokeColor(gray: value, alpha: 1); m.setLineWidth(wide + more * 2); m.addPath(path); m.strokePath() }
        guard let colours = c.data?.assumingMemoryBound(to: UInt8.self), let mask = m.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let box = path.boundingBoxOfPath.insetBy(dx: -wide / 2 - 4, dy: -wide / 2 - 4).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard box.width > 1, box.height > 1 else { return picture }
        let x0 = Int(box.minX), y0 = Int(box.minY), bw = Int(box.width), bh = Int(box.height)
        let shift = bestShift(colours, mask, w, h, x0, y0, bw, bh)

        // What the borrowed part lacks to join its surroundings, spread over the hole. It is smooth: a small grid is enough.
        let edge = max(8, min(bw, bh) / 6), cell = max(1, Int((Double(max(bw, bh) + 2 * edge) / 128).rounded(.up)))
        let gw = (bw + 2 * edge) / cell + 1, gh = (bh + 2 * edge) / cell + 1
        var sums = [Float](repeating: 0, count: gw * gh * 4)
        for gy in 0..<gh { for gx in 0..<gw {
            var r: Float = 0, g: Float = 0, b: Float = 0, n: Float = 0
            // A few pixels of each cell say enough.
            for sy in 0..<min(3, cell) { for sx in 0..<min(3, cell) {
                let x = x0 - edge + gx * cell + sx * cell / 3, y = y0 - edge + gy * cell + sy * cell / 3, fx = x + shift.0, fy = y + shift.1
                guard x >= 0, y >= 0, x < w, y < h, fx >= 0, fy >= 0, fx < w, fy < h, mask[y * w + x] == 0, mask[fy * w + fx] == 0 else { continue }
                let a = (y * w + x) * 4, f = (fy * w + fx) * 4
                r += Float(colours[a]) - Float(colours[f]); g += Float(colours[a + 1]) - Float(colours[f + 1]); b += Float(colours[a + 2]) - Float(colours[f + 2]); n += 1
            } }
            if n > 0 { let i = (gy * gw + gx) * 4; (sums[i], sums[i + 1], sums[i + 2], sums[i + 3]) = (r / n, g / n, b / n, 1) }
        } }
        let smooth = spread(sums, gw, gh)

        smooth.withUnsafeBufferPointer { s in
            // The copy never reads what it has already written: the borrowed part is outside of the hole.
            for y in y0..<(y0 + bh) { for x in x0..<(x0 + bw) where mask[y * w + x] > 0 {
                let fx = min(max(x + shift.0, 0), w - 1), fy = min(max(y + shift.1, 0), h - 1), a = (y * w + x) * 4, f = (fy * w + fx) * 4
                let ux = Float(x - x0 + edge) / Float(cell), uy = Float(y - y0 + edge) / Float(cell), ix = min(Int(ux), gw - 2), iy = min(Int(uy), gh - 2), px = min(ux - Float(ix), 1), py = min(uy - Float(iy), 1)
                let i = (iy * gw + ix) * 4, part = Float(mask[y * w + x]) / 255
                for k in 0..<3 {
                    let up = s[i + k] * (1 - px) + s[i + 4 + k] * px, low = s[i + gw * 4 + k] * (1 - px) + s[i + gw * 4 + 4 + k] * px
                    let new = Float(colours[f + k]) + up * (1 - py) + low * py, old = Float(colours[a + k])
                    colours[a + k] = UInt8(min(max(old + (new - old) * part, 0), 255))
                }
            } }
        }
        return c.makeImage()
    }

    /// The neighbouring part whose surroundings look most like those of the hole.
    private static func bestShift(_ colours: UnsafePointer<UInt8>, _ mask: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ x0: Int, _ y0: Int, _ bw: Int, _ bh: Int) -> (Int, Int) {
        let step = max(1, max(bw, bh) / 20), edge = 3 * step
        var ring: [(Int, Int)] = [], inside: [(Int, Int)] = []
        for y in stride(from: y0 - edge, to: y0 + bh + edge, by: step) { for x in stride(from: x0 - edge, to: x0 + bw + edge, by: step) where x >= 0 && y >= 0 && x < w && y < h {
            if mask[y * w + x] == 0 {
                // Close to the hole only: a thin stroke has a large box.
                let isNear = [(-edge, 0), (edge, 0), (0, -edge), (0, edge), (-edge, -edge), (edge, edge), (edge, -edge), (-edge, edge)].contains { d in
                    let nx = x + d.0, ny = y + d.1
                    return nx >= 0 && ny >= 0 && nx < w && ny < h && mask[ny * w + nx] > 0
                }
                if isNear { ring.append((x, y)) }
            } else { inside.append((x, y)) }
        } }
        guard !ring.isEmpty, !inside.isEmpty else { return (0, 0) }
        func light(_ x: Int, _ y: Int) -> Int { let i = (y * w + x) * 4; return Int(colours[i]) + Int(colours[i + 1]) + Int(colours[i + 2]) }
        let around = ring.map { light($0.0, $0.1) }, middle = around.reduce(0, +) / around.count, rough = around.reduce(0) { $0 + abs($1 - middle) } / around.count
        var best = (0, 0), least = Int.max
        let sx = max(2, bw / 4), sy = max(2, bh / 4), few = stride(from: 0, to: inside.count, by: max(1, inside.count / 60)).map { inside[$0] }
        for ky in -10...10 { for kx in -10...10 where kx != 0 || ky != 0 {
            let dx = kx * sx, dy = ky * sy
            guard inside.allSatisfy({ p in let x = p.0 + dx, y = p.1 + dy; return x >= 0 && y >= 0 && x < w && y < h && mask[y * w + x] == 0 }) else { continue }
            var cost = 0, n = 0
            for (x, y) in ring {
                let fx = x + dx, fy = y + dy
                guard fx >= 0, fy >= 0, fx < w, fy < h, mask[fy * w + fx] == 0 else { continue }
                let a = (y * w + x) * 4, f = (fy * w + fx) * 4
                for k in 0..<3 { let d = Int(colours[a + k]) - Int(colours[f + k]); cost += d * d }
                n += 1
            }
            guard n * 2 > ring.count else { continue }
            cost /= n
            // Another thing must not come in the place of the one that leaves.
            let odd = few.reduce(0) { $0 + abs(light($1.0 + dx, $1.1 + dy) - middle) } / few.count
            cost += max(0, odd - rough) * 12 + (abs(kx) + abs(ky))
            if cost < least { (least, best) = (cost, (dx, dy)) }
        } }
        return best
    }

    /// Fills the cells that know nothing from those around them, from far to near.
    private static func spread(_ cells: [Float], _ w: Int, _ h: Int) -> [Float] {
        guard w > 2 || h > 2 else { return cells }
        let cw = (w + 1) / 2, ch = (h + 1) / 2
        var coarse = [Float](repeating: 0, count: cw * ch * 4)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, j = (y / 2 * cw + x / 2) * 4, n = cells[i + 3]
            if n > 0 { for k in 0..<3 { coarse[j + k] += cells[i + k] * n }; coarse[j + 3] += n }
        } }
        for j in stride(from: 0, to: coarse.count, by: 4) where coarse[j + 3] > 0 { for k in 0..<3 { coarse[j + k] /= coarse[j + 3] }; coarse[j + 3] = min(1, coarse[j + 3]) }
        let far = spread(coarse, cw, ch)
        var full = cells
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, n = cells[i + 3]
            guard n < 1 else { continue }
            let ux = max(0, Float(x) / 2 - 0.25), uy = max(0, Float(y) / 2 - 0.25), ix = min(Int(ux), cw - 1), iy = min(Int(uy), ch - 1), nx = min(ix + 1, cw - 1), ny = min(iy + 1, ch - 1), px = ux - Float(ix), py = uy - Float(iy)
            for k in 0..<3 {
                let up = far[(iy * cw + ix) * 4 + k] * (1 - px) + far[(iy * cw + nx) * 4 + k] * px, low = far[(ny * cw + ix) * 4 + k] * (1 - px) + far[(ny * cw + nx) * 4 + k] * px
                full[i + k] = cells[i + k] * n + (up * (1 - py) + low * py) * (1 - n)
            }
            full[i + 3] = 1
        } }
        return full
    }
}

// MARK: - Laboratory

/// Opens the picture, prepares what the page shows, and writes the copy. One thing at a time, away from the page.
actor PhotoLab {
    enum Failure: Error, LocalizedError {
        case unreadable, noSubject, needsSonoma
        var errorDescription: String? {
            switch self {
            case .unreadable: return L("Impossible d'ouvrir cette photo.")
            case .noSubject: return L("DualStream n'a pas trouvé de personnage sur cette photo.")
            case .needsSonoma: return L("Il faut macOS 14 ou plus récent pour utiliser cet outil.")
            }
        }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false]), space = CGColorSpace(name: CGColorSpace.sRGB)!
    /// Longer side of what the page shows, in pixels.
    private static let longest: CGFloat = 2560

    private var source: CGImage?
    private var others: [URL: CGImage] = [:]
    /// Each step is kept until the one before it changes.
    private var collage: (PhotoCollage, CGImage)?
    private var healed: [(strokes: [PhotoStroke], picture: CGImage)] = []
    private var mask: (picture: CGImage, mask: CIImage)?
    private var full: (PhotoEdit.Base, CGImage)?
    private var shown: CIImage?, before: CIImage?

    /// Its size, in pixels.
    func open(_ url: URL) throws -> CGSize {
        let picture = try Self.read(url)
        source = picture
        return CGSize(width: picture.width, height: picture.height)
    }

    /// An HDR capture is opened with ordinary colours: those of the copy.
    private static func read(_ url: URL) throws -> CGImage {
        guard let picture = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .toneMapHDRtoSDR: true]), let made = bake(picture) else { throw Failure.unreadable }
        return made
    }

    private static func bake(_ picture: CIImage) -> CGImage? { context.createCGImage(picture, from: picture.extent, format: .RGBA8, colorSpace: space) }

    private static func small(_ picture: CGImage) -> CIImage {
        let image = CIImage(cgImage: picture), k = longest / CGFloat(max(picture.width, picture.height))
        guard k < 1, let less = bake(image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k])) else { return image }
        return CIImage(cgImage: less)
    }

    private func made(_ base: PhotoEdit.Base) throws -> CGImage {
        if let full, full.0 == base { return full.1 }
        guard let source else { throw Failure.unreadable }
        var picture = source
        if !base.collage.others.isEmpty {
            if let collage, collage.0 == base.collage { picture = collage.1 } else {
                picture = try together(source, base.collage)
                collage = (base.collage, picture)
                healed = []
            }
        } else if collage != nil { collage = nil; healed = [] }
        // The strokes already done are not done again, also when the last one is undone.
        if !base.erased.isEmpty {
            healed.removeAll { !base.erased.starts(with: $0.strokes) && !$0.strokes.starts(with: base.erased) }
            var done = healed.last { base.erased.starts(with: $0.strokes) }?.strokes.count ?? 0
            if let last = healed.last(where: { $0.strokes.count == done }) { picture = last.picture }
            while done < base.erased.count {
                try Task.checkCancellation()
                guard let next = PhotoHealer.heal(picture, base.erased[done]) else { throw Failure.unreadable }
                picture = next
                done += 1
                healed.removeAll { $0.strokes.count == done }
                healed.append((Array(base.erased[..<done]), next))
                healed.sort { $0.strokes.count < $1.strokes.count }
                if healed.count > 6 { healed.removeFirst() }
            }
        }
        if base.backdrop.style != .none { picture = try behind(picture, base.backdrop) }
        full = (base, picture)
        return picture
    }

    private func together(_ source: CGImage, _ collage: PhotoCollage) throws -> CGImage {
        let size = CGSize(width: source.width, height: source.height), (canvas, tiles) = collage.plan(size)
        // Four pictures in 4K would be too large for the graphics card.
        let k = min(1, 8192 / max(canvas.width, canvas.height)), pixels = CGSize(width: (canvas.width * k).rounded(), height: (canvas.height * k).rounded())
        guard let c = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0, space: Self.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.unreadable }
        c.setFillColor(gray: collage.isWhite ? 1 : 0, alpha: 1)
        c.fill(CGRect(origin: .zero, size: pixels))
        c.interpolationQuality = .high
        c.scaleBy(x: k, y: k)
        for (i, tile) in tiles.enumerated() {
            let picture: CGImage
            if i == 0 { picture = source } else {
                let url = collage.others[i - 1]
                picture = try others[url] ?? Self.read(url)
                others[url] = picture
            }
            let up = { (r: CGRect) in CGRect(x: r.minX, y: canvas.height - r.maxY, width: r.width, height: r.height) }
            c.saveGState()
            c.clip(to: up(tile))
            c.draw(picture, in: up(PhotoCollage.fill(CGSize(width: picture.width, height: picture.height), tile)))
            c.restoreGState()
        }
        guard let made = c.makeImage() else { throw Failure.unreadable }
        return made
    }

    private func behind(_ picture: CGImage, _ backdrop: PhotoBackdrop) throws -> CGImage {
        let image = CIImage(cgImage: picture), all = image.extent, subject = try subject(of: picture)
        let front = image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: subject]).cropped(to: all)
        let back: CIImage
        switch backdrop.style {
        case .none: return picture
        case .blur:
            let sigma = min(all.width, all.height) * (0.004 + 0.03 * backdrop.amount)
            // Without the character: its colours would spread around it.
            let alone = image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: subject.applyingFilter("CIColorInvert")]).cropped(to: all)
            back = alone.applyingGaussianBlur(sigma: sigma).composited(over: image.clampedToExtent().applyingGaussianBlur(sigma: sigma))
        case .grey: back = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        case .clear: back = CIImage(color: .clear)
        case .white: back = CIImage(color: CIColor(red: 1, green: 1, blue: 1, colorSpace: Self.space)!)
        case .black: back = CIImage(color: .black)
        }
        guard let made = Self.bake(front.composited(over: back.cropped(to: all)).cropped(to: all)) else { throw Failure.unreadable }
        return made
    }

    private func subject(of picture: CGImage) throws -> CIImage {
        if let mask, mask.picture === picture { return mask.mask }
        guard #available(macOS 14, *) else { throw Failure.needsSonoma }
        let handler = VNImageRequestHandler(cgImage: picture), request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        guard let found = request.results?.first, !found.allInstances.isEmpty else { throw Failure.noSubject }
        let made = CIImage(cvPixelBuffer: try found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler))
        mask = (picture, made)
        return made
    }

    /// What the page shows next. Its size, in pixels of the copy.
    func prepare(_ base: PhotoEdit.Base) throws -> CGSize {
        let picture = try made(base)
        before = shown
        shown = Self.small(picture)
        return CGSize(width: picture.width, height: picture.height)
    }

    /// `arrival`: how far the last base has taken the place of the one before.
    func frame(_ paint: PhotoPaint, arrival: Double = 1) -> CGImage? {
        guard var picture = shown else { return nil }
        if arrival < 1, let before, before.extent == picture.extent {
            picture = before.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: picture, kCIInputTimeKey: arrival]).cropped(to: picture.extent)
        }
        return Self.bake(paint.apply(to: picture))
    }

    /// As the console sent it: alone, and beside the others when there are some.
    func original() -> (alone: CGImage?, together: CGImage?) {
        let alone = source.flatMap { Self.bake(Self.small($0)) }
        return (alone, collage.flatMap { Self.bake(Self.small($0.1)) } ?? alone)
    }

    /// A small picture of what is behind the settings, to compute them.
    func plain() -> CGImage? { shown.flatMap(Self.bake) }

    /// Blurred, for a border.
    static func blurred(_ picture: CGImage) -> CGImage? {
        let image = CIImage(cgImage: picture), k = 320 / image.extent.width, less = image.transformed(by: .init(scaleX: k, y: k))
        return bake(less.clampedToExtent().applyingGaussianBlur(sigma: 14).applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.1]).cropped(to: less.extent.integral))
    }

    /// The finished picture.
    func picture(_ edit: PhotoEdit) throws -> CGImage {
        let base = try made(edit.base), size = CGSize(width: base.width, height: base.height)
        guard let photo = Self.bake(PhotoPaint(edit).apply(to: CIImage(cgImage: base))) else { throw Failure.unreadable }
        try Task.checkCancellation()
        var single = edit
        single.isDoubled = false
        let canvas = edit.geometry.canvas(size), out = single.outputSize(size), m = edit.border.margins(canvas), inner = CGRect(x: m.side, y: m.top, width: canvas.width, height: canvas.height)
        guard let c = CGContext(data: nil, width: Int(out.width), height: Int(out.height), bitsPerComponent: 8, bytesPerRow: 0, space: Self.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.unreadable }
        c.translateBy(x: 0, y: out.height); c.scaleBy(x: 1, y: -1)
        switch edit.border.style {
        case .none: break
        case .white, .polaroid: c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(origin: .zero, size: out))
        case .black: c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(origin: .zero, size: out))
        case .blurred:
            if let back = Self.blurred(photo) {
                c.saveGState()
                c.translateBy(x: 0, y: out.height); c.scaleBy(x: 1, y: -1)
                c.interpolationQuality = .high
                c.draw(back, in: PhotoCollage.fill(size, CGRect(origin: .zero, size: out)))
                c.restoreGState()
            }
        }
        let radius = edit.border.radius(canvas)
        if radius > 0 { c.addPath(CGPath(roundedRect: inner, cornerWidth: radius, cornerHeight: radius, transform: nil)); c.clip() } else { c.clip(to: inner) }
        // On whole pixels when nothing leans: the picture stays as sharp as it was.
        c.translateBy(x: inner.minX, y: inner.minY)
        if edit.geometry.tilt == 0 {
            let t = c.ctm, k = edit.geometry.transform(size)
            c.translateBy(x: (t.tx + k.tx).rounded() - t.tx - k.tx, y: -((t.ty - k.ty).rounded() - t.ty + k.ty))
        }
        let place = PhotoPlace(size, edit.geometry)
        place.draw(photo, in: c)
        for mark in edit.marks { mark.draw(in: c, place, photo: photo) }
        if edit.isMarked { Watermark.draw(in: c, canvas) }
        guard var made = c.makeImage() else { throw Failure.unreadable }
        if edit.isDoubled {
            try Task.checkCancellation()
            let large = CIImage(cgImage: made).clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 2]).applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 2.2, kCIInputIntensityKey: 0.55])
            guard let baked = Self.context.createCGImage(large, from: CGRect(x: 0, y: 0, width: out.width * 2, height: out.height * 2), format: .RGBA8, colorSpace: Self.space) else { throw Failure.unreadable }
            made = baked
        }
        return made
    }

    func save(_ edit: PhotoEdit, as url: URL) throws {
        let data = try Self.data(picture(edit), edit.format, quality: edit.quality)
        try Task.checkCancellation()
        // Complete or not there at all, and never in the place of another one.
        let draft = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        do { try data.write(to: draft); try FileManager.default.moveItem(at: draft, to: url) } catch { try? FileManager.default.removeItem(at: draft); throw error }
    }

    static func data(_ picture: CGImage, _ format: PhotoEdit.Format, quality: Double) throws -> Data {
        var picture = picture
        // This format has no transparency: white, not black, behind a cut-out character.
        if format == .jpeg, let c = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
            c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(all); c.draw(picture, in: all)
            picture = c.makeImage() ?? picture
        }
        let data = NSMutableData(), type: UTType = format == .png ? .png : format == .jpeg ? .jpeg : .heic
        guard let file = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw ScreenshotWriter.Failure.encode }
        CGImageDestinationAddImage(file, picture, format == .png ? nil : [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw ScreenshotWriter.Failure.encode }
        return data as Data
    }
}

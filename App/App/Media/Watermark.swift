import AppKit
import SwiftUI

/// The badge in the corner of what was changed in the gallery: the icon and the name, on their own dark background so
/// that they can be read on any game. Captures are never given one: only the editors draw it, in their copies.
enum Watermark {
    /// Small enough to be forgotten: it is drawn at this part of the sizes below, for a picture whose shorter side is 540.
    private static let size: CGFloat = 0.62
    private static let height: CGFloat = 44, edge: CGFloat = 24, icon: CGFloat = 40, before: CGFloat = 6, between: CGFloat = 8, after: CGFloat = 17

    private static let logo: CGImage? = ControllerImages.image(AppIconStyle.violet.resourceName)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    private static var name: NSAttributedString {
        NSAttributedString(string: "DualStream", attributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.88)])
    }
    private static let width: CGFloat = (before + icon + between + name.size().width + after).rounded(.up)

    /// Its place, from the top left corner of a picture of this size.
    static func frame(in canvas: CGSize) -> CGRect {
        let k = min(canvas.width, canvas.height) / 540 * size
        return CGRect(x: canvas.width - (width + edge) * k, y: canvas.height - (height + edge) * k, width: width * k, height: height * k)
    }

    /// On `c`, whose origin is the top left corner of a picture of this size.
    static func draw(in c: CGContext, _ canvas: CGSize) {
        let f = frame(in: canvas)
        c.saveGState()
        c.translateBy(x: f.minX, y: f.maxY)
        c.scaleBy(x: f.width / width, y: -f.height / height)
        badge(in: c)
        c.restoreGState()
    }

    /// On a picture of a video, `badge` being made by `picture(for:isLinear:)` for this size.
    static func draw(_ badge: CIImage, on picture: CIImage, _ canvas: CGSize) -> CIImage {
        let f = frame(in: canvas), all = picture.extent, placed = badge.transformed(by: .init(translationX: (all.minX + f.minX).rounded(), y: (all.maxY - f.maxY).rounded()))
        // The white of an HDR game is much brighter than the one of the name: it would shine through the background.
        // Its whole shape, not only as much as it is opaque.
        let shape = placed.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 2)]).applyingFilter("CIColorClamp")
        let calm = picture.cropped(to: placed.extent).applyingFilter("CIColorClamp")
            .applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: picture, kCIInputMaskImageKey: shape])
        return placed.composited(over: calm).cropped(to: all)
    }

    /// Alone, for a picture of this size. `isLinear`: for a video, whose pictures are mixed as light and not as they are
    /// shown; the same transparency would look much lighter there.
    static func picture(for canvas: CGSize, isLinear: Bool = false) -> CGImage? {
        let f = frame(in: canvas)
        guard f.width >= 1, let c = CGContext(data: nil, width: Int(f.width.rounded(.up)), height: Int(f.height.rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: CGFloat(c.width) / width, y: CGFloat(c.height) / height)
        badge(in: c, isLinear: isLinear)
        return c.makeImage()
    }

    /// From (0, 0), upwards.
    private static func badge(in c: CGContext, isLinear: Bool = false) {
        let all = CGRect(x: 0, y: 0, width: width, height: height), line = all.insetBy(dx: 0.5, dy: 0.5)
        c.addPath(CGPath(roundedRect: all, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
        c.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.09, alpha: isLinear ? 0.76 : 0.48))
        c.fillPath()
        c.addPath(CGPath(roundedRect: line, cornerWidth: line.height / 2, cornerHeight: line.height / 2, transform: nil))
        c.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: isLinear ? 0.015 : 0.1))
        c.setLineWidth(1)
        c.strokePath()
        c.interpolationQuality = .high
        if let logo {
            c.setAlpha(0.85)
            c.draw(logo, in: CGRect(x: before, y: (height - icon) / 2, width: icon, height: icon))
            c.setAlpha(1)
        }
        let words = name
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        words.draw(at: NSPoint(x: before + icon + between, y: (height - words.size().height) / 2))
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// The same one over the picture of an editor, as soon as something is changed.
struct WatermarkBadge: View {
    let canvas: CGSize, isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let picture = Watermark.picture(for: CGSize(width: 2160, height: 2160))

    var body: some View {
        let f = Watermark.frame(in: canvas)
        ZStack(alignment: .topLeading) {
            Color.clear
            if isShown, let picture = Self.picture {
                Image(decorative: picture, scale: 1).resizable().interpolation(.high).frame(width: f.width, height: f.height)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.8, anchor: .bottomTrailing).combined(with: .opacity))
                    .offset(x: f.minX, y: f.minY)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.8), value: isShown)
        .allowsHitTesting(false)
    }
}

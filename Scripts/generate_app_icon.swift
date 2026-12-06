//
//  generate_app_icon.swift
//  DualStream
//
//  Génère l'icône moderne macOS 3D Néo-Verre style PlayStation Portal (#1 Cyber Cobalt)
//  et assemble directement le fichier multi-résolution AppIcon.icns.
//

import AppKit
import Foundation

func makePrismBladePath(center: NSPoint, radius: CGFloat) -> NSBezierPath {
    let cx = center.x
    let cy = center.y
    let path = NSBezierPath()
    path.move(to: NSPoint(x: cx - radius * 0.52, y: cy + radius * 0.72))
    path.curve(
        to: NSPoint(x: cx + radius * 0.92, y: cy + radius * 0.08),
        controlPoint1: NSPoint(x: cx - radius * 0.10, y: cy + radius * 0.66),
        controlPoint2: NSPoint(x: cx + radius * 0.56, y: cy + radius * 0.34)
    )
    path.curve(
        to: NSPoint(x: cx + radius * 0.92, y: cy - radius * 0.08),
        controlPoint1: NSPoint(x: cx + radius * 1.02, y: cy + radius * 0.03),
        controlPoint2: NSPoint(x: cx + radius * 1.02, y: cy - radius * 0.03)
    )
    path.curve(
        to: NSPoint(x: cx - radius * 0.52, y: cy - radius * 0.72),
        controlPoint1: NSPoint(x: cx + radius * 0.56, y: cy - radius * 0.34),
        controlPoint2: NSPoint(x: cx - radius * 0.10, y: cy - radius * 0.66)
    )
    path.curve(
        to: NSPoint(x: cx - radius * 0.68, y: cy - radius * 0.58),
        controlPoint1: NSPoint(x: cx - radius * 0.64, y: cy - radius * 0.78),
        controlPoint2: NSPoint(x: cx - radius * 0.68, y: cy - radius * 0.70)
    )
    path.curve(
        to: NSPoint(x: cx - radius * 0.68, y: cy + radius * 0.58),
        controlPoint1: NSPoint(x: cx - radius * 0.56, y: cy - radius * 0.18),
        controlPoint2: NSPoint(x: cx - radius * 0.56, y: cy + radius * 0.18)
    )
    path.curve(
        to: NSPoint(x: cx - radius * 0.52, y: cy + radius * 0.72),
        controlPoint1: NSPoint(x: cx - radius * 0.68, y: cy + radius * 0.70),
        controlPoint2: NSPoint(x: cx - radius * 0.64, y: cy + radius * 0.78)
    )
    path.close()
    return path
}

func cgStrokePath(from bezier: NSBezierPath) -> CGPath {
    let mutable = CGMutablePath()
    var pts = [NSPoint](repeating: .zero, count: 3)
    for i in 0..<bezier.elementCount {
        switch bezier.element(at: i, associatedPoints: &pts) {
        case .moveTo: mutable.move(to: pts[0])
        case .lineTo: mutable.addLine(to: pts[0])
        case .curveTo, .cubicCurveTo: mutable.addCurve(to: pts[2], control1: pts[0], control2: pts[1])
        case .quadraticCurveTo: mutable.addQuadCurve(to: pts[1], control: pts[0])
        case .closePath: mutable.closeSubpath()
        @unknown default: break
        }
    }
    return mutable
}

func makePortalWingPath(mirrored: Bool, scale: CGFloat = 0.96, offsetY: CGFloat = 0.0) -> NSBezierPath {
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        let rawX = mirrored ? (1024.0 - x) : x
        let cx: CGFloat = 512.0
        let cy: CGFloat = 512.0
        return NSPoint(x: cx + (rawX - cx) * scale, y: cy + (y - cy) * scale + offsetY)
    }

    let path = NSBezierPath()
    path.move(to: p(346, 636))
    path.curve(to: p(222, 634), controlPoint1: p(300, 650), controlPoint2: p(248, 648))
    path.curve(to: p(168, 520), controlPoint1: p(186, 616), controlPoint2: p(162, 574))
    path.curve(to: p(192, 336), controlPoint1: p(170, 456), controlPoint2: p(172, 376))
    path.curve(to: p(262, 352), controlPoint1: p(206, 312), controlPoint2: p(244, 316))
    path.curve(to: p(338, 424), controlPoint1: p(286, 392), controlPoint2: p(312, 424))
    path.line(to: p(346, 636))
    path.close()
    return path
}

func makeCombinedPortalSilhouette(scale: CGFloat = 0.96, offsetY: CGFloat = 0.0) -> NSBezierPath {
    func sc(_ rect: CGRect) -> CGRect {
        let cx: CGFloat = 512.0
        let cy: CGFloat = 512.0
        return CGRect(
            x: cx + (rect.origin.x - cx) * scale,
            y: cy + (rect.origin.y - cy) * scale + offsetY,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    let combined = NSBezierPath()
    combined.append(makePortalWingPath(mirrored: false, scale: scale, offsetY: offsetY))
    combined.append(makePortalWingPath(mirrored: true, scale: scale, offsetY: offsetY))
    combined.append(NSBezierPath(roundedRect: sc(CGRect(x: 326, y: 422, width: 372, height: 226)), xRadius: 22 * scale, yRadius: 22 * scale))
    return combined
}

func drawDualStreamIcon(size: CGFloat) -> NSBitmapImageRep {
    let px = Int(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    let cg = ctx.cgContext

    let s = size / 1024.0
    cg.scaleBy(x: s, y: s)

    let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: iconRect, xRadius: 186, yRadius: 186)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -18), blur: 32, color: NSColor(calibratedRed: 0.01, green: 0.03, blue: 0.12, alpha: 0.54).cgColor)
    NSColor.black.setFill()
    squircle.fill()
    cg.restoreGState()

    cg.saveGState()
    squircle.addClip()

    NSGradient(colors: [
        NSColor(calibratedRed: 0.04, green: 0.16, blue: 0.42, alpha: 1.0),
        NSColor(calibratedRed: 0.03, green: 0.07, blue: 0.22, alpha: 1.0),
        NSColor(calibratedRed: 0.09, green: 0.04, blue: 0.22, alpha: 1.0)
    ], atLocations: [0.0, 0.55, 1.0], colorSpace: .deviceRGB)!.draw(in: iconRect, angle: -50)

    NSGradient(colors: [
        NSColor(calibratedRed: 0.10, green: 0.64, blue: 1.0, alpha: 0.52),
        NSColor.clear
    ])!.draw(fromCenter: NSPoint(x: 340, y: 760), radius: 0, toCenter: NSPoint(x: 340, y: 760), radius: 470, options: [])

    let scale: CGFloat = 0.96
    func sx(_ x: CGFloat) -> CGFloat { 512.0 + (x - 512.0) * scale }
    func sy(_ y: CGFloat) -> CGFloat { 512.0 + (y - 512.0) * scale }
    func srect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: sx(x), y: sy(y), width: w * scale, height: h * scale)
    }

    let orbitalColor = NSColor(calibratedRed: 0.16, green: 0.84, blue: 1.0, alpha: 1.0)
    cg.saveGState()
    cg.translateBy(x: 512, y: 506)
    cg.rotate(by: -0.26)
    let ring = NSBezierPath(ovalIn: CGRect(x: -355 * scale, y: -125 * scale, width: 710 * scale, height: 250 * scale))
    cg.setShadow(offset: .zero, blur: 20, color: orbitalColor.withAlphaComponent(0.70).cgColor)
    ring.lineWidth = 3.2 * scale
    orbitalColor.withAlphaComponent(0.45).setStroke()
    ring.stroke()
    cg.restoreGState()

    for mirrored in [false, true] {
        let bx: CGFloat = mirrored ? (1024 - 294) : 210
        let shoulder = NSBezierPath(roundedRect: srect(bx, 622, 84, 34), xRadius: 14 * scale, yRadius: 14 * scale)
        NSColor(calibratedRed: 0.14, green: 0.18, blue: 0.28, alpha: 0.95).setFill()
        shoulder.fill()
        shoulder.lineWidth = 1.6 * scale
        NSColor.white.withAlphaComponent(0.30).setStroke()
        shoulder.stroke()
    }

    let baseSilhouette = makeCombinedPortalSilhouette(scale: scale)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -26 * scale), blur: 40 * scale, color: NSColor(calibratedRed: 0.0, green: 0.01, blue: 0.06, alpha: 0.72).cgColor)
    NSColor.black.setFill()
    baseSilhouette.fill()
    cg.restoreGState()

    let extruded = makeCombinedPortalSilhouette(scale: scale, offsetY: -11.0 * scale)
    NSGradient(colors: [
        NSColor(calibratedRed: 0.14, green: 0.22, blue: 0.42, alpha: 0.95),
        NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.14, alpha: 1.0)
    ])!.draw(in: extruded, angle: -90)

    let gripGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.99, green: 0.995, blue: 1.0, alpha: 1.0),
        NSColor(calibratedRed: 0.88, green: 0.92, blue: 0.99, alpha: 0.99),
        NSColor(calibratedRed: 0.67, green: 0.76, blue: 0.92, alpha: 0.98)
    ], atLocations: [0.0, 0.54, 1.0], colorSpace: .deviceRGB)!
    let collarGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.09, green: 0.13, blue: 0.24, alpha: 1.0),
        NSColor(calibratedRed: 0.03, green: 0.05, blue: 0.10, alpha: 1.0)
    ])!

    for mirrored in [false, true] {
        let wing = makePortalWingPath(mirrored: mirrored, scale: scale)
        gripGrad.draw(in: wing, angle: -90)

        cg.saveGState()
        wing.addClip()
        let specX: CGFloat = mirrored ? 790 : 234
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.48), NSColor.clear])!
            .draw(fromCenter: NSPoint(x: sx(specX), y: sy(605)), radius: 0, toCenter: NSPoint(x: sx(specX), y: sy(605)), radius: 135 * scale, options: [])

        let collarX: CGFloat = mirrored ? 660 : 254
        collarGrad.draw(in: NSBezierPath(roundedRect: srect(collarX, 340, 110, 178), xRadius: 36 * scale, yRadius: 36 * scale), angle: -90)

        let shadowEdgeX: CGFloat = mirrored ? 688 : 310
        NSGradient(colors: [
            NSColor.black.withAlphaComponent(mirrored ? 0.38 : 0.0),
            NSColor.black.withAlphaComponent(mirrored ? 0.0 : 0.38)
        ])!.draw(in: srect(shadowEdgeX, 415, 26, 228), angle: 0)
        cg.restoreGState()

        wing.lineWidth = 2.6 * scale
        NSColor.white.withAlphaComponent(0.85).setStroke()
        wing.stroke()
    }

    let ledPrimary = NSColor(calibratedRed: 0.10, green: 0.88, blue: 1.0, alpha: 1.0)
    let ledSecondary = NSColor(calibratedRed: 0.38, green: 0.44, blue: 1.0, alpha: 1.0)
    for mirrored in [false, true] {
        let led = NSBezierPath()
        let xEdge: CGFloat = mirrored ? (1024 - 320) : 320
        let xShoulder: CGFloat = mirrored ? (1024 - 280) : 280
        led.move(to: NSPoint(x: sx(xEdge), y: sy(434)))
        led.line(to: NSPoint(x: sx(xEdge), y: sy(616)))
        led.curve(
            to: NSPoint(x: sx(xShoulder), y: sy(635)),
            controlPoint1: NSPoint(x: sx(xEdge), y: sy(630)),
            controlPoint2: NSPoint(x: sx(mirrored ? (1024 - 304) : 304), y: sy(636))
        )
        let rawCG = cgStrokePath(from: led)
        let areaRect = srect(mirrored ? 668 : 268, 418, 92, 234)

        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 26 * scale, color: ledPrimary.withAlphaComponent(0.75).cgColor)
        cg.addPath(rawCG.copy(strokingWithWidth: 16.0 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSGradient(colors: [ledSecondary.withAlphaComponent(0.45), ledPrimary.withAlphaComponent(0.55), ledSecondary.withAlphaComponent(0.45)])!
            .draw(in: areaRect, angle: -90)
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(rawCG.copy(strokingWithWidth: 8.5 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSGradient(colors: [ledSecondary, ledPrimary, ledSecondary])!.draw(in: areaRect, angle: -90)
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(rawCG.copy(strokingWithWidth: 2.8 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(rect: areaRect).fill()
        cg.restoreGState()
    }

    let bezelPath = NSBezierPath(roundedRect: srect(325, 421, 374, 228), xRadius: 22 * scale, yRadius: 22 * scale)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale, color: NSColor.black.withAlphaComponent(0.65).cgColor)
    NSGradient(colors: [
        NSColor(calibratedRed: 0.14, green: 0.17, blue: 0.25, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0)
    ])!.draw(in: bezelPath, angle: -90)
    cg.restoreGState()
    bezelPath.lineWidth = 2.6 * scale
    NSColor.white.withAlphaComponent(0.42).setStroke()
    bezelPath.stroke()

    let lcdRect = srect(336, 432, 352, 206)
    let lcdPath = NSBezierPath(roundedRect: lcdRect, xRadius: 15 * scale, yRadius: 15 * scale)
    cg.saveGState()
    lcdPath.addClip()
    NSGradient(colors: [
        NSColor(calibratedRed: 0.05, green: 0.44, blue: 0.96, alpha: 1.0),
        NSColor(calibratedRed: 0.14, green: 0.20, blue: 0.62, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.08, blue: 0.26, alpha: 1.0)
    ], atLocations: [0.0, 0.50, 1.0], colorSpace: .deviceRGB)!.draw(in: lcdRect, angle: -38)

    NSGradient(colors: [ledPrimary.withAlphaComponent(0.55), ledSecondary.withAlphaComponent(0.18), NSColor.clear])!
        .draw(fromCenter: NSPoint(x: sx(512), y: sy(535)), radius: 0, toCenter: NSPoint(x: sx(512), y: sy(535)), radius: 175 * scale, options: [])

    let glassSheen = NSBezierPath()
    glassSheen.move(to: NSPoint(x: sx(336), y: sy(638)))
    glassSheen.line(to: NSPoint(x: sx(576), y: sy(638)))
    glassSheen.line(to: NSPoint(x: sx(450), y: sy(432)))
    glassSheen.line(to: NSPoint(x: sx(336), y: sy(432)))
    glassSheen.close()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.20), NSColor.white.withAlphaComponent(0.0)])!.draw(in: glassSheen, angle: -32)
    cg.restoreGState()

    cg.saveGState()
    cg.setShadow(offset: .zero, blur: 18 * scale, color: ledPrimary.withAlphaComponent(0.95).cgColor)
    ledPrimary.withAlphaComponent(0.48).setFill()
    makePrismBladePath(center: NSPoint(x: sx(504), y: sy(535)), radius: 48 * scale).fill()

    let mainPrism = makePrismBladePath(center: NSPoint(x: sx(522), y: sy(535)), radius: 46 * scale)
    NSGradient(colors: [NSColor.white, NSColor(calibratedRed: 0.85, green: 0.94, blue: 1.0, alpha: 0.96)])!.draw(in: mainPrism, angle: -90)
    mainPrism.lineWidth = 1.8 * scale
    NSColor.white.withAlphaComponent(0.85).setStroke()
    mainPrism.stroke()
    cg.restoreGState()

    NSColor(calibratedRed: 0.16, green: 0.21, blue: 0.34, alpha: 0.94).setFill()
    NSBezierPath(roundedRect: srect(246 - 7.5, 566 - 21, 15, 42), xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()
    NSBezierPath(roundedRect: srect(246 - 21, 566 - 7.5, 42, 15), xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()

    let dots: [(CGFloat, CGFloat, NSColor)] = [
        (778, 586, NSColor(calibratedRed: 0.18, green: 0.88, blue: 0.72, alpha: 1.0)),
        (798, 566, NSColor(calibratedRed: 0.98, green: 0.36, blue: 0.60, alpha: 1.0)),
        (778, 546, NSColor(calibratedRed: 0.26, green: 0.66, blue: 1.00, alpha: 1.0)),
        (758, 566, NSColor(calibratedRed: 0.74, green: 0.52, blue: 1.00, alpha: 1.0))
    ]
    for (dx, dy, col) in dots {
        let cap = NSBezierPath(ovalIn: srect(dx - 8.2, dy - 8.2, 16.4, 16.4))
        NSColor(calibratedRed: 0.10, green: 0.14, blue: 0.24, alpha: 0.92).setFill()
        cap.fill()
        cap.lineWidth = 1.2 * scale
        NSColor.white.withAlphaComponent(0.32).setStroke()
        cap.stroke()

        col.setFill()
        NSBezierPath(ovalIn: srect(dx - 4.6, dy - 4.6, 9.2, 9.2)).fill()
    }

    for stickX in [CGFloat(278), CGFloat(746)] {
        let well = NSBezierPath(ovalIn: srect(stickX - 28, 466 - 28, 56, 56))
        NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.15, alpha: 1.0).setFill()
        well.fill()
        well.lineWidth = 2.0 * scale
        NSColor.white.withAlphaComponent(0.28).setStroke()
        well.stroke()

        let dome = NSBezierPath(ovalIn: srect(stickX - 18.5, 466 - 18.5, 37, 37))
        NSGradient(colors: [
            NSColor(calibratedRed: 0.28, green: 0.34, blue: 0.48, alpha: 1.0),
            NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.17, alpha: 1.0)
        ])!.draw(in: dome, angle: -90)
        dome.lineWidth = 1.4 * scale
        NSColor.white.withAlphaComponent(0.24).setStroke()
        dome.stroke()
    }

    NSGradient(colors: [NSColor.white.withAlphaComponent(0.18), NSColor.white.withAlphaComponent(0.0)])!
        .draw(in: CGRect(x: 100, y: 690, width: 824, height: 240), angle: -90)

    cg.restoreGState()
    cg.saveGState()
    squircle.lineWidth = 3.5
    NSColor.white.withAlphaComponent(0.28).setStroke()
    squircle.stroke()
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func pngData(for rep: NSBitmapImageRep) throws -> Data {
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "DualStreamIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Impossible d'encoder le PNG"])
    }
    return data
}

func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

func buildICNS(from blocks: [(fourCC: String, png: Data)]) -> Data {
    var body = Data()
    for (fourCC, png) in blocks {
        precondition(fourCC.utf8.count == 4)
        body.append(contentsOf: fourCC.utf8)
        appendUInt32BE(&body, UInt32(8 + png.count))
        body.append(png)
    }
    var icns = Data()
    icns.append(contentsOf: "icns".utf8)
    appendUInt32BE(&icns, UInt32(8 + body.count))
    icns.append(body)
    return icns
}

let args = CommandLine.arguments
let outIcnsPath = args.count > 1 ? args[1] : "App/Resources/AppIcon.icns"
let previewPngPath = args.count > 2 ? args[2] : "/tmp/dualstream_transparent_icon.png"

let specs: [(fourCC: String, size: CGFloat)] = [
    ("icp4", 16), ("ic11", 32), ("icp5", 32), ("ic12", 64), ("ic07", 128),
    ("ic13", 256), ("ic08", 256), ("ic14", 512), ("ic09", 512), ("ic10", 1024)
]

var blocks: [(String, Data)] = []
var cache: [Int: Data] = [:]

for (fourCC, size) in specs {
    let key = Int(size)
    let data: Data
    if let existing = cache[key] {
        data = existing
    } else {
        data = try pngData(for: drawDualStreamIcon(size: size))
        cache[key] = data
    }
    blocks.append((fourCC, data))
}

let fm = FileManager.default
let outURL = URL(fileURLWithPath: outIcnsPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try buildICNS(from: blocks).write(to: outURL)

if let masterPng = cache[1024] {
    try masterPng.write(to: URL(fileURLWithPath: previewPngPath))
}

print("Icône 3D PS Portal générée : \(outIcnsPath) (aperçu: \(previewPngPath))")

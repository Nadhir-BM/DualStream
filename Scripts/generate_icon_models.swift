//
//  generate_icon_models.swift
//  DualStream
//
//  Génère 6 éditions 3D Néo-Verre style PlayStation Portal (Apple VisionOS / macOS Liquid Glass)
//  avec tranche extrudée 3D, gâchettes L1/R1, triple halo néon, écran OLED Quantum Aurora,
//  prisme optique DualStream biseauté, boutons cristal et sticks 3D haute précision.
//

import AppKit
import Foundation

struct IconCandidate {
    let number: Int
    let title: String
    let subtitle: String
}

let candidates: [IconCandidate] = [
    IconCandidate(number: 1, title: "PS Portal Cyber Cobalt", subtitle: "Néo-Verre 3D, anneau orbital & OLED"),
    IconCandidate(number: 2, title: "PS Portal Stealth Obsidian", subtitle: "Titane carbone 3D & triple néon saphir"),
    IconCandidate(number: 3, title: "PS Portal Vision Glass", subtitle: "Coques givrées irisées & aurora Sequoia"),
    IconCandidate(number: 4, title: "PS Portal Titanium Pro", subtitle: "Titane brossé spatial & cristal rétro"),
    IconCandidate(number: 5, title: "PS Portal HyperWave 120Hz", subtitle: "Ondes laser & double prisme 120 Hz"),
    IconCandidate(number: 6, title: "PS Portal Studio Ceramic", subtitle: "Céramique argent & orbe saphir 3D")
]

enum PortalGripStyle {
    case cyberCobaltPearl
    case stealthObsidian
    case visionFrosted
    case titaniumPro
}

struct PortalTheme {
    let gripStyle: PortalGripStyle
    let ledPrimary: NSColor
    let ledSecondary: NSColor
    let screenTop: NSColor
    let screenMid: NSColor
    let screenBottom: NSColor
    let orbitalColor: NSColor
    let retroButtons: Bool
    let doublePrism: Bool
}

func makePrismBladePath(center: NSPoint, radius: CGFloat, shiftX: CGFloat = 0, shiftY: CGFloat = 0) -> NSBezierPath {
    let cx = center.x + shiftX
    let cy = center.y + shiftY
    let path = NSBezierPath()
    // Prisme aérodynamique à arête supérieure incurvée (style optique moderne)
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

func makePortalWingPath(mirrored: Bool, scale: CGFloat = 1.0, offsetY: CGFloat = 0.0) -> NSBezierPath {
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        let rawX = mirrored ? (1024.0 - x) : x
        let cx: CGFloat = 512.0
        let cy: CGFloat = 512.0
        return NSPoint(
            x: cx + (rawX - cx) * scale,
            y: cy + (y - cy) * scale + offsetY
        )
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

func makeCombinedPortalSilhouette(scale: CGFloat = 1.0, offsetY: CGFloat = 0.0) -> NSBezierPath {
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
    combined.append(NSBezierPath(
        roundedRect: sc(CGRect(x: 326, y: 422, width: 372, height: 226)),
        xRadius: 22 * scale,
        yRadius: 22 * scale
    ))
    return combined
}

func drawOrbitalRing(in cg: CGContext, color: NSColor, scale: CGFloat = 1.0) {
    cg.saveGState()
    cg.translateBy(x: 512, y: 506)
    cg.rotate(by: -0.26)
    let ringRect = CGRect(x: -355 * scale, y: -125 * scale, width: 710 * scale, height: 250 * scale)
    let ring = NSBezierPath(ovalIn: ringRect)
    cg.setShadow(offset: .zero, blur: 20, color: color.withAlphaComponent(0.70).cgColor)
    ring.lineWidth = 3.2 * scale
    color.withAlphaComponent(0.45).setStroke()
    ring.stroke()
    cg.restoreGState()
}

func drawPSPortal(in cg: CGContext, theme: PortalTheme, scale: CGFloat = 1.0, offsetY: CGFloat = 0.0) {
    func sx(_ x: CGFloat) -> CGFloat { 512.0 + (x - 512.0) * scale }
    func sy(_ y: CGFloat) -> CGFloat { 512.0 + (y - 512.0) * scale + offsetY }
    func srect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: sx(x), y: sy(y), width: w * scale, height: h * scale)
    }

    // 0. Anneau orbital 3D lumineux en arrière-plan
    drawOrbitalRing(in: cg, color: theme.orbitalColor, scale: scale)

    // 1. Gâchettes d'épaule L1 / R1 biseautées
    for mirrored in [false, true] {
        let bx: CGFloat = mirrored ? (1024 - 294) : 210
        let shoulderRect = srect(bx, 622, 84, 34)
        let shoulder = NSBezierPath(roundedRect: shoulderRect, xRadius: 14 * scale, yRadius: 14 * scale)
        let shoulderCol = (theme.gripStyle == .stealthObsidian)
            ? NSColor(calibratedRed: 0.24, green: 0.28, blue: 0.36, alpha: 0.95)
            : NSColor(calibratedRed: 0.14, green: 0.18, blue: 0.28, alpha: 0.95)
        shoulderCol.setFill()
        shoulder.fill()
        shoulder.lineWidth = 1.6 * scale
        NSColor.white.withAlphaComponent(0.30).setStroke()
        shoulder.stroke()
    }

    // 2. Ombre portée globale + tranche inférieure 3D extrudée (-11 px)
    let baseSilhouette = makeCombinedPortalSilhouette(scale: scale, offsetY: offsetY)
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -26 * scale),
        blur: 40 * scale,
        color: NSColor(calibratedRed: 0.0, green: 0.01, blue: 0.06, alpha: 0.72).cgColor
    )
    NSColor.black.setFill()
    baseSilhouette.fill()
    cg.restoreGState()

    let extrudedSilhouette = makeCombinedPortalSilhouette(scale: scale, offsetY: offsetY - 11.0 * scale)
    let extrudeGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.14, green: 0.22, blue: 0.42, alpha: 0.95),
        NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.14, alpha: 1.0)
    ])!
    extrudeGrad.draw(in: extrudedSilhouette, angle: -90)

    // 3. Dégradés volumétriques des poignées 3D
    let gripGrad: NSGradient
    let gripStrokeAlpha: CGFloat
    let innerCollarColors: [NSColor]
    switch theme.gripStyle {
    case .cyberCobaltPearl:
        gripGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.99, green: 0.995, blue: 1.0, alpha: 1.0),
            NSColor(calibratedRed: 0.88, green: 0.92, blue: 0.99, alpha: 0.99),
            NSColor(calibratedRed: 0.67, green: 0.76, blue: 0.92, alpha: 0.98)
        ], atLocations: [0.0, 0.54, 1.0], colorSpace: .deviceRGB)!
        gripStrokeAlpha = 0.85
        innerCollarColors = [
            NSColor(calibratedRed: 0.09, green: 0.13, blue: 0.24, alpha: 1.0),
            NSColor(calibratedRed: 0.03, green: 0.05, blue: 0.10, alpha: 1.0)
        ]
    case .stealthObsidian:
        gripGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.26, green: 0.30, blue: 0.39, alpha: 1.0),
            NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.22, alpha: 1.0),
            NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.11, alpha: 1.0)
        ], atLocations: [0.0, 0.52, 1.0], colorSpace: .deviceRGB)!
        gripStrokeAlpha = 0.36
        innerCollarColors = [
            NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0),
            NSColor(calibratedRed: 0.015, green: 0.02, blue: 0.04, alpha: 1.0)
        ]
    case .visionFrosted:
        gripGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.86),
            NSColor(calibratedRed: 0.76, green: 0.86, blue: 1.0, alpha: 0.74),
            NSColor(calibratedRed: 0.56, green: 0.68, blue: 0.96, alpha: 0.68)
        ], atLocations: [0.0, 0.55, 1.0], colorSpace: .deviceRGB)!
        gripStrokeAlpha = 0.88
        innerCollarColors = [
            NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.28, alpha: 0.88),
            NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.16, alpha: 0.94)
        ]
    case .titaniumPro:
        gripGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.84, green: 0.87, blue: 0.91, alpha: 1.0),
            NSColor(calibratedRed: 0.66, green: 0.70, blue: 0.76, alpha: 1.0),
            NSColor(calibratedRed: 0.48, green: 0.52, blue: 0.59, alpha: 1.0)
        ], atLocations: [0.0, 0.55, 1.0], colorSpace: .deviceRGB)!
        gripStrokeAlpha = 0.72
        innerCollarColors = [
            NSColor(calibratedRed: 0.16, green: 0.18, blue: 0.23, alpha: 1.0),
            NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
        ]
    }

    for mirrored in [false, true] {
        let wing = makePortalWingPath(mirrored: mirrored, scale: scale, offsetY: offsetY)
        gripGrad.draw(in: wing, angle: -90)

        cg.saveGState()
        wing.addClip()
        // Halo spéculaire courbe sur l'épaule de chaque poignée
        let specX: CGFloat = mirrored ? 790 : 234
        NSGradient(colors: [
            NSColor.white.withAlphaComponent(theme.gripStyle == .stealthObsidian ? 0.22 : 0.48),
            NSColor.clear
        ])!.draw(fromCenter: NSPoint(x: sx(specX), y: sy(605)), radius: 0, toCenter: NSPoint(x: sx(specX), y: sy(605)), radius: 135 * scale, options: [])

        // Collier sombre DualSense interne
        let collarX: CGFloat = mirrored ? 660 : 254
        let collarPath = NSBezierPath(roundedRect: srect(collarX, 340, 110, 178), xRadius: 36 * scale, yRadius: 36 * scale)
        NSGradient(colors: innerCollarColors)!.draw(in: collarPath, angle: -90)

        // Ombre portée projetée par l'écran central sur la jonction interne
        let shadowEdgeX: CGFloat = mirrored ? 688 : 310
        let edgeShadowRect = srect(shadowEdgeX, 415, 26, 228)
        NSGradient(colors: [
            NSColor.black.withAlphaComponent(mirrored ? 0.38 : 0.0),
            NSColor.black.withAlphaComponent(mirrored ? 0.0 : 0.38)
        ])!.draw(in: edgeShadowRect, angle: 0)
        cg.restoreGState()

        wing.lineWidth = 2.6 * scale
        NSColor.white.withAlphaComponent(gripStrokeAlpha).setStroke()
        wing.stroke()
    }

    // 4. Triple Halo Néon sur les 2 barres LED PS Portal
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

        // Couche 1 : aura large atmosphérique
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 26 * scale, color: theme.ledPrimary.withAlphaComponent(0.75).cgColor)
        cg.addPath(rawCG.copy(strokingWithWidth: 16.0 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSGradient(colors: [
            theme.ledSecondary.withAlphaComponent(0.45),
            theme.ledPrimary.withAlphaComponent(0.55),
            theme.ledSecondary.withAlphaComponent(0.45)
        ])!.draw(in: areaRect, angle: -90)
        cg.restoreGState()

        // Couche 2 : tube néon principal
        cg.saveGState()
        cg.addPath(rawCG.copy(strokingWithWidth: 8.5 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSGradient(colors: [theme.ledSecondary, theme.ledPrimary, theme.ledSecondary])!.draw(in: areaRect, angle: -90)
        cg.restoreGState()

        // Couche 3 : filament blanc incandescent au cœur
        cg.saveGState()
        cg.addPath(rawCG.copy(strokingWithWidth: 2.8 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4))
        cg.clip()
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(rect: areaRect).fill()
        cg.restoreGState()
    }

    // 5. Grand écran OLED bord-à-bord 16:9 flottant
    let bezelRect = srect(325, 421, 374, 228)
    let bezelPath = NSBezierPath(roundedRect: bezelRect, xRadius: 22 * scale, yRadius: 22 * scale)
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -10 * scale),
        blur: 20 * scale,
        color: NSColor.black.withAlphaComponent(0.65).cgColor
    )
    NSGradient(colors: [
        NSColor(calibratedRed: 0.14, green: 0.17, blue: 0.25, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0)
    ])!.draw(in: bezelPath, angle: -90)
    cg.restoreGState()

    bezelPath.lineWidth = 2.6 * scale
    NSColor.white.withAlphaComponent(0.42).setStroke()
    bezelPath.stroke()

    // Dalle OLED active Quantum Aurora
    let lcdRect = srect(336, 432, 352, 206)
    let lcdPath = NSBezierPath(roundedRect: lcdRect, xRadius: 15 * scale, yRadius: 15 * scale)
    cg.saveGState()
    lcdPath.addClip()
    NSGradient(
        colors: [theme.screenTop, theme.screenMid, theme.screenBottom],
        atLocations: [0.0, 0.50, 1.0],
        colorSpace: .deviceRGB
    )!.draw(in: lcdRect, angle: -38)

    // Halo radial interne derrière le prisme central
    NSGradient(colors: [
        theme.ledPrimary.withAlphaComponent(0.55),
        theme.ledSecondary.withAlphaComponent(0.18),
        NSColor.clear
    ])!.draw(fromCenter: NSPoint(x: sx(512), y: sy(535)), radius: 0, toCenter: NSPoint(x: sx(512), y: sy(535)), radius: 175 * scale, options: [])

    // Double vague aurora fluide OLED
    let screenWave = NSBezierPath()
    screenWave.move(to: NSPoint(x: sx(328), y: sy(504)))
    screenWave.curve(
        to: NSPoint(x: sx(516), y: sy(554)),
        controlPoint1: NSPoint(x: sx(402), y: sy(596)),
        controlPoint2: NSPoint(x: sx(456), y: sy(492))
    )
    screenWave.curve(
        to: NSPoint(x: sx(698), y: sy(578)),
        controlPoint1: NSPoint(x: sx(584), y: sy(614)),
        controlPoint2: NSPoint(x: sx(640), y: sy(536))
    )
    screenWave.line(to: NSPoint(x: sx(698), y: sy(428)))
    screenWave.line(to: NSPoint(x: sx(328), y: sy(428)))
    screenWave.close()
    NSGradient(colors: [
        theme.ledPrimary.withAlphaComponent(0.38),
        theme.ledSecondary.withAlphaComponent(0.05)
    ])!.draw(in: screenWave, angle: -90)

    // Reflet vitré supérieur saphir
    let glassSheen = NSBezierPath()
    glassSheen.move(to: NSPoint(x: sx(336), y: sy(638)))
    glassSheen.line(to: NSPoint(x: sx(576), y: sy(638)))
    glassSheen.line(to: NSPoint(x: sx(450), y: sy(432)))
    glassSheen.line(to: NSPoint(x: sx(336), y: sy(432)))
    glassSheen.close()
    NSGradient(colors: [
        NSColor.white.withAlphaComponent(0.20),
        NSColor.white.withAlphaComponent(0.0)
    ])!.draw(in: glassSheen, angle: -32)
    cg.restoreGState()

    // Mini pilule HUD DualStream en haut de la dalle
    let miniHud = NSBezierPath(roundedRect: srect(458, 617, 108, 11), xRadius: 5.5 * scale, yRadius: 5.5 * scale)
    NSColor.black.withAlphaComponent(0.46).setFill()
    miniHud.fill()
    miniHud.lineWidth = 1.0 * scale
    NSColor.white.withAlphaComponent(0.22).setStroke()
    miniHud.stroke()
    NSColor(calibratedRed: 0.16, green: 0.92, blue: 0.62, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: srect(465, 620, 5, 5)).fill()

    // 6. Emblème Prisme DualStream 3D au centre de l'écran OLED
    cg.saveGState()
    cg.setShadow(offset: .zero, blur: 18 * scale, color: theme.ledPrimary.withAlphaComponent(0.95).cgColor)
    if theme.doublePrism {
        let backBlade = makePrismBladePath(center: NSPoint(x: sx(486), y: sy(535)), radius: 42 * scale)
        theme.ledPrimary.withAlphaComponent(0.72).setFill()
        backBlade.fill()

        let frontBlade = makePrismBladePath(center: NSPoint(x: sx(538), y: sy(535)), radius: 42 * scale)
        NSGradient(colors: [NSColor.white, NSColor(calibratedRed: 0.84, green: 0.95, blue: 1.0, alpha: 1.0)])!
            .draw(in: frontBlade, angle: -90)
    } else {
        // Lame optique arrière translucide + prisme principal blanc cristal
        let backLayer = makePrismBladePath(center: NSPoint(x: sx(504), y: sy(535)), radius: 48 * scale)
        theme.ledPrimary.withAlphaComponent(0.48).setFill()
        backLayer.fill()

        let mainPrism = makePrismBladePath(center: NSPoint(x: sx(522), y: sy(535)), radius: 46 * scale)
        NSGradient(colors: [
            NSColor.white,
            NSColor(calibratedRed: 0.85, green: 0.94, blue: 1.0, alpha: 0.96)
        ])!.draw(in: mainPrism, angle: -90)
        mainPrism.lineWidth = 1.8 * scale
        NSColor.white.withAlphaComponent(0.85).setStroke()
        mainPrism.stroke()
    }
    cg.restoreGState()

    // 7. Commandes 3D sur les poignées (D-Pad sculpté, boutons cristal, sticks 3D)
    let dpadCol = (theme.gripStyle == .stealthObsidian)
        ? NSColor(calibratedRed: 0.36, green: 0.43, blue: 0.56, alpha: 0.98)
        : NSColor(calibratedRed: 0.16, green: 0.21, blue: 0.34, alpha: 0.94)
    dpadCol.setFill()
    NSBezierPath(roundedRect: srect(246 - 7.5, 566 - 21, 15, 42), xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()
    NSBezierPath(roundedRect: srect(246 - 21, 566 - 7.5, 42, 15), xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()

    // Boutons cristal translucides à droite
    let dots: [(CGFloat, CGFloat, NSColor)] = theme.retroButtons ? [
        (778, 586, NSColor(calibratedRed: 0.14, green: 0.80, blue: 0.64, alpha: 1.0)),
        (798, 566, NSColor(calibratedRed: 0.96, green: 0.34, blue: 0.38, alpha: 1.0)),
        (778, 546, NSColor(calibratedRed: 0.22, green: 0.60, blue: 1.00, alpha: 1.0)),
        (758, 566, NSColor(calibratedRed: 0.94, green: 0.44, blue: 0.80, alpha: 1.0))
    ] : [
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

        let jewel = NSBezierPath(ovalIn: srect(dx - 4.6, dy - 4.6, 9.2, 9.2))
        col.setFill()
        jewel.fill()
    }

    // Sticks analogiques 3D à triple anneau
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
}

func drawModel(_ model: Int, in cg: CGContext, iconRect: CGRect) {
    switch model {
    case 1:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.04, green: 0.16, blue: 0.42, alpha: 1.0),
            NSColor(calibratedRed: 0.03, green: 0.07, blue: 0.22, alpha: 1.0),
            NSColor(calibratedRed: 0.09, green: 0.04, blue: 0.22, alpha: 1.0)
        ], atLocations: [0.0, 0.55, 1.0], colorSpace: .deviceRGB)!.draw(in: iconRect, angle: -50)

        NSGradient(colors: [
            NSColor(calibratedRed: 0.10, green: 0.64, blue: 1.0, alpha: 0.52),
            NSColor.clear
        ])!.draw(fromCenter: NSPoint(x: 340, y: 760), radius: 0, toCenter: NSPoint(x: 340, y: 760), radius: 470, options: [])

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .cyberCobaltPearl,
            ledPrimary: NSColor(calibratedRed: 0.10, green: 0.88, blue: 1.0, alpha: 1.0),
            ledSecondary: NSColor(calibratedRed: 0.38, green: 0.44, blue: 1.0, alpha: 1.0),
            screenTop: NSColor(calibratedRed: 0.05, green: 0.44, blue: 0.96, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.14, green: 0.20, blue: 0.62, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.04, green: 0.08, blue: 0.26, alpha: 1.0),
            orbitalColor: NSColor(calibratedRed: 0.16, green: 0.84, blue: 1.0, alpha: 1.0),
            retroButtons: false,
            doublePrism: false
        ), scale: 0.96)

    case 2:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.11, green: 0.13, blue: 0.20, alpha: 1.0),
            NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0),
            NSColor(calibratedRed: 0.02, green: 0.025, blue: 0.05, alpha: 1.0)
        ])!.draw(in: iconRect, angle: -90)

        NSGradient(colors: [
            NSColor(calibratedRed: 0.08, green: 0.54, blue: 1.0, alpha: 0.40),
            NSColor.clear
        ])!.draw(fromCenter: NSPoint(x: 512, y: 512), radius: 0, toCenter: NSPoint(x: 512, y: 512), radius: 420, options: [])

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .stealthObsidian,
            ledPrimary: NSColor(calibratedRed: 0.14, green: 0.82, blue: 1.0, alpha: 1.0),
            ledSecondary: NSColor(calibratedRed: 0.48, green: 0.34, blue: 1.0, alpha: 1.0),
            screenTop: NSColor(calibratedRed: 0.08, green: 0.34, blue: 0.86, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.20, green: 0.14, blue: 0.54, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.03, green: 0.05, blue: 0.14, alpha: 1.0),
            orbitalColor: NSColor(calibratedRed: 0.24, green: 0.64, blue: 1.0, alpha: 1.0),
            retroButtons: false,
            doublePrism: false
        ), scale: 0.96)

    case 3:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.13, green: 0.10, blue: 0.38, alpha: 1.0),
            NSColor(calibratedRed: 0.42, green: 0.16, blue: 0.72, alpha: 1.0),
            NSColor(calibratedRed: 0.04, green: 0.56, blue: 0.96, alpha: 1.0)
        ], atLocations: [0.0, 0.5, 1.0], colorSpace: .deviceRGB)!.draw(in: iconRect, angle: -42)

        NSGradient(colors: [
            NSColor(calibratedRed: 0.32, green: 0.92, blue: 1.0, alpha: 0.48),
            NSColor.clear
        ])!.draw(fromCenter: NSPoint(x: 512, y: 560), radius: 0, toCenter: NSPoint(x: 512, y: 560), radius: 430, options: [])

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .visionFrosted,
            ledPrimary: NSColor(calibratedRed: 0.22, green: 0.96, blue: 1.0, alpha: 1.0),
            ledSecondary: NSColor(calibratedRed: 0.98, green: 0.40, blue: 0.88, alpha: 1.0),
            screenTop: NSColor(calibratedRed: 0.12, green: 0.50, blue: 0.98, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.38, green: 0.20, blue: 0.70, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.06, green: 0.10, blue: 0.28, alpha: 1.0),
            orbitalColor: NSColor(calibratedRed: 0.96, green: 0.54, blue: 1.0, alpha: 1.0),
            retroButtons: false,
            doublePrism: false
        ), scale: 0.96)

    case 4:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.15, green: 0.16, blue: 0.21, alpha: 1.0),
            NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1.0),
            NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.07, alpha: 1.0)
        ])!.draw(in: iconRect, angle: -90)

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .titaniumPro,
            ledPrimary: NSColor(calibratedRed: 0.18, green: 0.68, blue: 1.0, alpha: 1.0),
            ledSecondary: NSColor(calibratedRed: 0.30, green: 0.86, blue: 1.0, alpha: 1.0),
            screenTop: NSColor(calibratedRed: 0.10, green: 0.24, blue: 0.54, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.06, green: 0.12, blue: 0.28, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.11, alpha: 1.0),
            orbitalColor: NSColor(calibratedRed: 0.78, green: 0.84, blue: 0.94, alpha: 1.0),
            retroButtons: true,
            doublePrism: false
        ), scale: 0.96)

    case 5:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.02, green: 0.09, blue: 0.15, alpha: 1.0),
            NSColor(calibratedRed: 0.03, green: 0.17, blue: 0.27, alpha: 1.0),
            NSColor(calibratedRed: 0.02, green: 0.06, blue: 0.12, alpha: 1.0)
        ])!.draw(in: iconRect, angle: -45)

        let waveCols: [NSColor] = [
            NSColor(calibratedRed: 0.13, green: 0.86, blue: 0.96, alpha: 0.58),
            NSColor(calibratedRed: 0.06, green: 0.76, blue: 0.54, alpha: 0.45),
            NSColor(calibratedRed: 0.23, green: 0.54, blue: 1.00, alpha: 0.45)
        ]
        for (idx, col) in waveCols.enumerated() {
            let path = NSBezierPath()
            let baseY = 512.0 + CGFloat(idx - 1) * 44.0
            for step in 0...72 {
                let t = CGFloat(step) / 72.0
                let x = 100.0 + t * 824.0
                let y = baseY + sin(t * .pi * 3.0 + CGFloat(idx) * 0.8) * (110.0 - CGFloat(idx) * 18.0)
                if step == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
            }
            cg.saveGState()
            cg.setShadow(offset: .zero, blur: 16, color: col.cgColor)
            path.lineWidth = 5.5
            col.setStroke()
            path.stroke()
            cg.restoreGState()
        }

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .cyberCobaltPearl,
            ledPrimary: NSColor(calibratedRed: 0.10, green: 0.94, blue: 0.88, alpha: 1.0),
            ledSecondary: NSColor(calibratedRed: 0.18, green: 0.74, blue: 1.0, alpha: 1.0),
            screenTop: NSColor(calibratedRed: 0.04, green: 0.48, blue: 0.72, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.03, green: 0.24, blue: 0.42, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.02, green: 0.10, blue: 0.22, alpha: 1.0),
            orbitalColor: NSColor(calibratedRed: 0.14, green: 0.92, blue: 0.82, alpha: 1.0),
            retroButtons: false,
            doublePrism: true
        ), scale: 0.95)

    default:
        NSGradient(colors: [
            NSColor(calibratedRed: 0.99, green: 0.995, blue: 1.0, alpha: 1.0),
            NSColor(calibratedRed: 0.90, green: 0.93, blue: 0.98, alpha: 1.0),
            NSColor(calibratedRed: 0.81, green: 0.87, blue: 0.95, alpha: 1.0)
        ], atLocations: [0.0, 0.58, 1.0], colorSpace: .deviceRGB)!.draw(in: iconRect, angle: -65)

        let orbBack = NSBezierPath(ovalIn: CGRect(x: 196, y: 196, width: 632, height: 632))
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: NSColor(calibratedRed: 0.08, green: 0.18, blue: 0.42, alpha: 0.28).cgColor)
        NSGradient(colors: [
            NSColor(calibratedRed: 0.04, green: 0.50, blue: 0.98, alpha: 1.0),
            NSColor(calibratedRed: 0.03, green: 0.24, blue: 0.68, alpha: 1.0),
            NSColor(calibratedRed: 0.26, green: 0.18, blue: 0.66, alpha: 1.0)
        ])!.draw(in: orbBack, angle: -55)
        cg.restoreGState()
        orbBack.lineWidth = 5.0
        NSColor.white.withAlphaComponent(0.85).setStroke()
        orbBack.stroke()

        drawPSPortal(in: cg, theme: PortalTheme(
            gripStyle: .cyberCobaltPearl,
            ledPrimary: NSColor(calibratedRed: 0.18, green: 0.90, blue: 1.0, alpha: 1.0),
            ledSecondary: NSColor.white,
            screenTop: NSColor(calibratedRed: 0.04, green: 0.42, blue: 0.94, alpha: 1.0),
            screenMid: NSColor(calibratedRed: 0.06, green: 0.20, blue: 0.58, alpha: 1.0),
            screenBottom: NSColor(calibratedRed: 0.04, green: 0.09, blue: 0.30, alpha: 1.0),
            orbitalColor: NSColor.white,
            retroButtons: false,
            doublePrism: false
        ), scale: 0.78)
    }
}

func renderIconModel(_ model: Int, size: CGFloat) -> NSBitmapImageRep {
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
    cg.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: NSColor(calibratedRed: 0.01, green: 0.03, blue: 0.12, alpha: 0.54).cgColor
    )
    NSColor.black.setFill()
    squircle.fill()
    cg.restoreGState()

    cg.saveGState()
    squircle.addClip()
    drawModel(model, in: cg, iconRect: iconRect)

    let sheenRect = CGRect(x: 100, y: 690, width: 824, height: 240)
    NSGradient(colors: [
        NSColor.white.withAlphaComponent(model == 6 ? 0.26 : 0.18),
        NSColor.white.withAlphaComponent(0.0)
    ])!.draw(in: sheenRect, angle: -90)
    cg.restoreGState()

    cg.saveGState()
    squircle.lineWidth = 3.5
    NSColor.white.withAlphaComponent(model == 6 ? 0.68 : 0.28).setStroke()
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

func generateGridPreview(icons: [Int: NSBitmapImageRep], outputPath: String) throws {
    let width: CGFloat = 2100
    let height: CGFloat = 1400
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width),
        pixelsHigh: Int(height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high

    NSGradient(colors: [
        NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.10, alpha: 1.0),
        NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.15, alpha: 1.0)
    ])!.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -90)

    let headerAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 44, weight: .bold),
        .foregroundColor: NSColor.white
    ]
    let subHeaderAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 22, weight: .regular),
        .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1.0)
    ]
    NSString(string: "DualStream — 6 icônes 3D Néo-Verre style PlayStation Portal").draw(at: NSPoint(x: 90, y: height - 92), withAttributes: headerAttrs)
    NSString(string: "Choisissez votre édition préférée (1 à 6) — le modèle #1 est appliqué par défaut")
        .draw(at: NSPoint(x: 90, y: height - 130), withAttributes: subHeaderAttrs)

    let cardW: CGFloat = 600
    let cardH: CGFloat = 540
    let gapX: CGFloat = 60
    let gapY: CGFloat = 50
    let startX: CGFloat = 90
    let startY: CGFloat = height - 190 - cardH

    for (index, item) in candidates.enumerated() {
        let col = index % 3
        let row = index / 3
        let x = startX + CGFloat(col) * (cardW + gapX)
        let y = startY - CGFloat(row) * (cardH + gapY)

        let cardRect = NSRect(x: x, y: y, width: cardW, height: cardH)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 34, yRadius: 34)
        NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.19, alpha: 0.92).setFill()
        cardPath.fill()
        cardPath.lineWidth = 2.0
        NSColor.white.withAlphaComponent(0.12).setStroke()
        cardPath.stroke()

        let badgeRect = NSRect(x: x + 28, y: y + cardH - 72, width: 62, height: 42)
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 14, yRadius: 14)
        NSColor(calibratedRed: 0.0, green: 0.44, blue: 0.88, alpha: 1.0).setFill()
        badgePath.fill()
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 24, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        NSString(string: "#\(item.number)").draw(at: NSPoint(x: x + 42, y: y + cardH - 65), withAttributes: numAttrs)

        if let iconRep = icons[item.number] {
            let iconSize: CGFloat = 340
            let iconDest = NSRect(x: x + (cardW - iconSize) / 2.0, y: y + 128, width: iconSize, height: iconSize)
            iconRep.draw(in: iconDest, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
        }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 26, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 19, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1.0)
        ]
        NSString(string: "\(item.number). \(item.title)").draw(at: NSPoint(x: x + 32, y: y + 72), withAttributes: titleAttrs)
        NSString(string: item.subtitle).draw(at: NSPoint(x: x + 32, y: y + 38), withAttributes: subAttrs)
    }

    NSGraphicsContext.restoreGraphicsState()

    let data = try pngData(for: rep)
    let url = URL(fileURLWithPath: outputPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

let args = CommandLine.arguments
let fm = FileManager.default

if let applyIdx = args.firstIndex(of: "--apply"), applyIdx + 1 < args.count,
   let chosen = Int(args[applyIdx + 1]), (1...6).contains(chosen) {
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
            data = try pngData(for: renderIconModel(chosen, size: size))
            cache[key] = data
        }
        blocks.append((fourCC, data))
    }

    let icnsURL = URL(fileURLWithPath: "App/Resources/AppIcon.icns")
    try fm.createDirectory(at: icnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try buildICNS(from: blocks).write(to: icnsURL)

    if let png512 = cache[512] {
        try png512.write(to: URL(fileURLWithPath: "docs/icon.png"))
        try png512.write(to: URL(fileURLWithPath: "App/Resources/AppIcon-\(chosen).png"))
    }
    print("Modèle PS Portal 3D #\(chosen) appliqué à App/Resources/AppIcon.icns et docs/icon.png")
} else {
    let docsIconsDir = URL(fileURLWithPath: "docs/icons")
    let appResDir = URL(fileURLWithPath: "App/Resources")
    try fm.createDirectory(at: docsIconsDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: appResDir, withIntermediateDirectories: true)

    let outputDir = URL(fileURLWithPath: "/tmp/dualstream-icons")
    try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

    var previewReps: [Int: NSBitmapImageRep] = [:]
    for item in candidates {
        let rep1024 = renderIconModel(item.number, size: 1024)
        let data1024 = try pngData(for: rep1024)
        try data1024.write(to: docsIconsDir.appendingPathComponent("icon-\(item.number).png"))
        try data1024.write(to: outputDir.appendingPathComponent("icon-\(item.number).png"))

        let rep512 = renderIconModel(item.number, size: 512)
        try pngData(for: rep512).write(to: appResDir.appendingPathComponent("AppIcon-\(item.number).png"))

        previewReps[item.number] = rep1024
    }

    let gridPath = outputDir.appendingPathComponent("icons-grid-preview.png").path
    try generateGridPreview(icons: previewReps, outputPath: gridPath)
    print("6 modèles PS Portal 3D générés et galerie mise à jour : \(gridPath)")
}

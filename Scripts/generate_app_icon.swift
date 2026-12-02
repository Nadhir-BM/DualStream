//
//  generate_app_icon.swift
//  DualStream
//
//  Génère l'icône moderne macOS (Liquid Glass + DualSense Remote Play) de DualStream
//  et assemble directement le fichier multi-résolution AppIcon.icns.
//

import AppKit
import Foundation

func makeControllerPath() -> NSBezierPath {
    // Coordonnées centrées autour de (512, 500) dans l'espace 1024x1024 (origine en bas à gauche)
    let path = NSBezierPath()
    // Haut centre du pont (légèrement incurvé)
    path.move(to: NSPoint(x: 345, y: 632))
    path.curve(to: NSPoint(x: 679, y: 632),
               controlPoint1: NSPoint(x: 420, y: 646),
               controlPoint2: NSPoint(x: 604, y: 646))
    // Épaule droite -> poignée droite arrondie
    path.curve(to: NSPoint(x: 780, y: 515),
               controlPoint1: NSPoint(x: 742, y: 630),
               controlPoint2: NSPoint(x: 778, y: 585))
    path.curve(to: NSPoint(x: 752, y: 318),
               controlPoint1: NSPoint(x: 786, y: 425),
               controlPoint2: NSPoint(x: 785, y: 340))
    path.curve(to: NSPoint(x: 662, y: 344),
               controlPoint1: NSPoint(x: 726, y: 298),
               controlPoint2: NSPoint(x: 688, y: 312))
    // Creux inférieur droit -> pont central inférieur
    path.curve(to: NSPoint(x: 600, y: 416),
               controlPoint1: NSPoint(x: 640, y: 374),
               controlPoint2: NSPoint(x: 626, y: 416))
    path.line(to: NSPoint(x: 424, y: 416))
    // Creux inférieur gauche -> poignée gauche arrondie
    path.curve(to: NSPoint(x: 362, y: 344),
               controlPoint1: NSPoint(x: 398, y: 416),
               controlPoint2: NSPoint(x: 384, y: 374))
    path.curve(to: NSPoint(x: 272, y: 318),
               controlPoint1: NSPoint(x: 336, y: 312),
               controlPoint2: NSPoint(x: 298, y: 298))
    path.curve(to: NSPoint(x: 244, y: 515),
               controlPoint1: NSPoint(x: 239, y: 340),
               controlPoint2: NSPoint(x: 238, y: 425))
    path.curve(to: NSPoint(x: 345, y: 632),
               controlPoint1: NSPoint(x: 246, y: 585),
               controlPoint2: NSPoint(x: 282, y: 630))
    path.close()
    return path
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

    // 1. Squircle macOS HIG (824x824 centrée dans 1024x1024)
    let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: iconRect, xRadius: 186, yRadius: 186)

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: NSColor(calibratedRed: 0.01, green: 0.03, blue: 0.12, alpha: 0.56).cgColor
    )
    NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.18, alpha: 1.0).setFill()
    squircle.fill()
    cg.restoreGState()

    // Clip principal dans la forme de l'icône
    cg.saveGState()
    squircle.addClip()

    // 2. Dégradé de fond profond
    let bgGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.05, green: 0.13, blue: 0.34, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.21, alpha: 1.0),
        NSColor(calibratedRed: 0.08, green: 0.04, blue: 0.18, alpha: 1.0)
    ], atLocations: [0.0, 0.52, 1.0], colorSpace: .deviceRGB)!
    bgGrad.draw(in: iconRect, angle: -52)

    // Halos lumineux PlayStation Blue & Indigo
    let aura1 = NSGradient(colors: [
        NSColor(calibratedRed: 0.10, green: 0.56, blue: 1.0, alpha: 0.45),
        NSColor(calibratedRed: 0.10, green: 0.56, blue: 1.0, alpha: 0.0)
    ])!
    aura1.draw(fromCenter: NSPoint(x: 340, y: 740), radius: 0, toCenter: NSPoint(x: 340, y: 740), radius: 460, options: [])

    let aura2 = NSGradient(colors: [
        NSColor(calibratedRed: 0.48, green: 0.24, blue: 0.98, alpha: 0.36),
        NSColor(calibratedRed: 0.48, green: 0.24, blue: 0.98, alpha: 0.0)
    ])!
    aura2.draw(fromCenter: NSPoint(x: 710, y: 260), radius: 0, toCenter: NSPoint(x: 710, y: 260), radius: 420, options: [])

    // 3. Ondes de signal concentriques subtiles en arrière-plan
    for i in 0..<3 {
        let r = CGFloat(285 + i * 74)
        let ring = NSBezierPath(ovalIn: CGRect(x: 512 - r, y: 500 - r, width: r * 2, height: r * 2))
        ring.lineWidth = 3.0
        NSColor.white.withAlphaComponent(0.065 - CGFloat(i) * 0.016).setStroke()
        ring.stroke()
    }

    // 4. Silhouette DualSense Liquid Glass
    let controller = makeControllerPath()

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -20),
        blur: 34,
        color: NSColor(calibratedRed: 0.01, green: 0.02, blue: 0.10, alpha: 0.60).cgColor
    )
    let ctrlGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.95),
        NSColor(calibratedRed: 0.80, green: 0.87, blue: 0.98, alpha: 0.92),
        NSColor(calibratedRed: 0.65, green: 0.74, blue: 0.92, alpha: 0.90)
    ], atLocations: [0.0, 0.55, 1.0], colorSpace: .deviceRGB)!
    ctrlGrad.draw(in: controller, angle: -90)
    cg.restoreGState()

    // Bande centrale sombre inférieure (façon DualSense)
    cg.saveGState()
    controller.addClip()
    let lowerTrim = NSBezierPath(roundedRect: CGRect(x: 374, y: 310, width: 276, height: 176), xRadius: 48, yRadius: 48)
    let trimGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.20, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.11, alpha: 1.0)
    ])!
    trimGrad.draw(in: lowerTrim, angle: -90)
    cg.restoreGState()

    // Reflet de bord de la manette
    controller.lineWidth = 3.0
    NSColor.white.withAlphaComponent(0.65).setStroke()
    controller.stroke()

    // 5. Pavé tactile central sombre + Barre lumineuse DualSense néon
    let padRect = CGRect(x: 412, y: 498, width: 200, height: 126)
    let padPath = NSBezierPath(roundedRect: padRect, xRadius: 24, yRadius: 24)

    // Lueur néon cyan/indigo de la barre LED autour du pavé tactile
    let ledPath = NSBezierPath()
    ledPath.move(to: NSPoint(x: 402, y: 612))
    ledPath.line(to: NSPoint(x: 416, y: 506))
    ledPath.curve(to: NSPoint(x: 434, y: 493), controlPoint1: NSPoint(x: 418, y: 497), controlPoint2: NSPoint(x: 425, y: 493))
    ledPath.line(to: NSPoint(x: 590, y: 493))
    ledPath.curve(to: NSPoint(x: 608, y: 506), controlPoint1: NSPoint(x: 599, y: 493), controlPoint2: NSPoint(x: 606, y: 497))
    ledPath.line(to: NSPoint(x: 622, y: 612))

    cg.saveGState()
    cg.setShadow(offset: .zero, blur: 20, color: NSColor(calibratedRed: 0.15, green: 0.65, blue: 1.0, alpha: 0.95).cgColor)
    let ledGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.18, green: 0.82, blue: 1.0, alpha: 1.0),
        NSColor(calibratedRed: 0.30, green: 0.56, blue: 1.0, alpha: 1.0),
        NSColor(calibratedRed: 0.56, green: 0.38, blue: 1.0, alpha: 1.0)
    ])!
    let strokedLed = ledPath.cgPath.copy(strokingWithWidth: 10.0, lineCap: .round, lineJoin: .round, miterLimit: 4)
    cg.addPath(strokedLed)
    cg.clip()
    ledGrad.draw(in: CGRect(x: 385, y: 480, width: 254, height: 160), angle: 0)
    cg.restoreGState()

    // Corps sombre brillant du pavé tactile
    let padGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.24, alpha: 1.0),
        NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.14, alpha: 1.0)
    ])!
    padGrad.draw(in: padPath, angle: -90)
    padPath.lineWidth = 2.0
    NSColor(calibratedRed: 0.35, green: 0.72, blue: 1.0, alpha: 0.50).setStroke()
    padPath.stroke()

    // Triangle Play lumineux au centre du pavé tactile
    let playPath = NSBezierPath()
    playPath.move(to: NSPoint(x: 490, y: 530))
    playPath.line(to: NSPoint(x: 490, y: 602))
    playPath.line(to: NSPoint(x: 552, y: 566))
    playPath.close()

    cg.saveGState()
    cg.setShadow(offset: .zero, blur: 14, color: NSColor(calibratedRed: 0.30, green: 0.78, blue: 1.0, alpha: 0.85).cgColor)
    NSColor.white.setFill()
    playPath.fill()
    cg.restoreGState()

    // 6. Croix directionnelle à gauche & 4 boutons PlayStation à droite
    let dpadColor = NSColor(calibratedRed: 0.16, green: 0.21, blue: 0.34, alpha: 0.92)
    dpadColor.setFill()
    NSBezierPath(roundedRect: CGRect(x: 332 - 8.5, y: 554 - 24, width: 17, height: 48), xRadius: 5, yRadius: 5).fill()
    NSBezierPath(roundedRect: CGRect(x: 332 - 24, y: 554 - 8.5, width: 48, height: 17), xRadius: 5, yRadius: 5).fill()

    // 4 points d'action à droite (vert/cyan, rose, bleu, lavande)
    let actionDots: [(CGFloat, CGFloat, NSColor)] = [
        (692, 576, NSColor(calibratedRed: 0.18, green: 0.82, blue: 0.68, alpha: 0.95)), // Triangle
        (714, 554, NSColor(calibratedRed: 0.95, green: 0.36, blue: 0.56, alpha: 0.95)), // Rond
        (692, 532, NSColor(calibratedRed: 0.28, green: 0.62, blue: 1.00, alpha: 0.95)), // Croix
        (670, 554, NSColor(calibratedRed: 0.72, green: 0.52, blue: 1.00, alpha: 0.95))  // Carré
    ]
    for (dx, dy, col) in actionDots {
        let dot = NSBezierPath(ovalIn: CGRect(x: dx - 8.5, y: dy - 8.5, width: 17, height: 17))
        col.setFill()
        dot.fill()
    }

    // 7. Deux joysticks symétriques
    for stickX in [CGFloat(422), CGFloat(602)] {
        let outer = NSBezierPath(ovalIn: CGRect(x: stickX - 34, y: 446 - 34, width: 68, height: 68))
        NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.28, alpha: 1.0).setFill()
        outer.fill()
        outer.lineWidth = 2.5
        NSColor.white.withAlphaComponent(0.18).setStroke()
        outer.stroke()

        let cap = NSBezierPath(ovalIn: CGRect(x: stickX - 22, y: 446 - 22, width: 44, height: 44))
        let capGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.22, green: 0.27, blue: 0.42, alpha: 1.0),
            NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.22, alpha: 1.0)
        ])!
        capGrad.draw(in: cap, angle: -90)
    }

    // 8. Reflet de verre supérieur & bordure du squircle
    let sheenRect = CGRect(x: 100, y: 690, width: 824, height: 240)
    let sheenGrad = NSGradient(colors: [
        NSColor.white.withAlphaComponent(0.16),
        NSColor.white.withAlphaComponent(0.0)
    ])!
    sheenGrad.draw(in: sheenRect, angle: -90)

    cg.restoreGState()
    cg.saveGState()
    squircle.lineWidth = 3.5
    NSColor.white.withAlphaComponent(0.24).setStroke()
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
    ("icp4", 16),
    ("ic11", 32),
    ("icp5", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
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

print("Icône moderne DualStream générée : \(outIcnsPath) (aperçu: \(previewPngPath))")

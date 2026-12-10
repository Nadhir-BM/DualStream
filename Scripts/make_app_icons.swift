//
//  make_app_icons.swift
//  DualStream
//
//  Builds the app icons from the artwork in Scripts/icon-sources (1024 px renders of a tile on a
//  dark backdrop): cuts the tile out, places it on the macOS icon grid with a soft shadow, and writes
//    App/Resources/AppIcon-<Colour>.png   icons offered in Settings › Language & Style (violet = default)
//    App/Resources/AppIcon.icns       the app's own icon (violet)
//    icon.png                         logo shown in the README
//  Run from the repository root:  swift Scripts/make_app_icons.swift
//

import AppKit

/// Source file → resource name (AppIconStyle.resourceName); the first one is the app icon.
let sources = [("violet", "Violet"), ("red", "Red"), ("green", "Green"), ("blue", "Blue"), ("amber", "Amber")]
/// Where the tile sits in every source image (pixels, top-left origin) and its corner radius.
let tile = CGRect(x: 202, y: 202, width: 620, height: 620)
let tileRadius: CGFloat = 133

func render(_ source: CGImage, size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    // macOS icon grid: 824/1024 body, centred, a little room below for the shadow.
    let body = CGRect(x: s * 100 / 1024, y: s * 112 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    let radius = tileRadius * body.width / tile.width
    let path = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 10 / 1024), blur: s * 22 / 1024,
                  color: CGColor(gray: 0, alpha: 0.45))
    ctx.addPath(path)
    ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(path)
    ctx.clip()
    let crop = source.cropping(to: tile)!
    ctx.draw(crop, in: body)
    return ctx.makeImage()!
}

func png(_ image: CGImage) -> Data {
    NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
}

func load(_ name: String) -> CGImage {
    let url = URL(fileURLWithPath: "Scripts/icon-sources/\(name).png")
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fatalError("missing \(url.path)") }
    return img
}

let fm = FileManager.default
for (file, name) in sources {
    try png(render(load(file), size: 1024)).write(to: URL(fileURLWithPath: "App/Resources/AppIcon-\(name).png"))
}

// App icon (violet) through iconutil.
let violet = load(sources[0].0)
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("DualStream-\(UUID().uuidString).iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(render(violet, size: base)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(render(violet, size: base * 2)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "App/Resources/AppIcon.icns"]
try p.run(); p.waitUntilExit()
try? fm.removeItem(at: iconset)
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }

try png(render(violet, size: 512)).write(to: URL(fileURLWithPath: "icon.png"))
print("Icons written: \(sources.map { "AppIcon-\($0.1).png" }.joined(separator: ", ")), AppIcon.icns, icon.png")

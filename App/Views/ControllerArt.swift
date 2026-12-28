import SwiftUI
import AppKit

// Controller illustrations for the bindings screen, built from photos of each controller (DualSense,
// DualShock 4, Xbox). Each family has its own layout; the PlayStation light (a separate mask), the glow
// and the backdrop are coloured at runtime, so no image is needed per colour.

// MARK: - Colour

/// An sRGB colour that can be animated component by component.
struct ArtRGB: Equatable {
    var r: Double
    var g: Double
    var b: Double

    var color: Color { Color(red: r, green: g, blue: b) }
    /// A switched-off light bar (black) has no glow.
    var isOff: Bool { max(r, g, b) < 0.08 }

    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }

    init(_ c: LightBarColor) {
        self.init(r: Double(c.r) / 255, g: Double(c.g) / 255, b: Double(c.b) / 255)
    }

    /// Xbox green, a little brighter than the brand #107C10 so the halo reads on the dark page.
    static let xboxGreen = ArtRGB(r: 40 / 255, g: 180 / 255, b: 40 / 255)

    /// The app's accent colour: the one of the icon chosen in Langue et style.
    static var appAccent: ArtRGB { AppIconStyle.applied.accentRGB }

    /// Neutral grey used for the backdrop when the light is switched off.
    static let neutral = ArtRGB(r: 0.42, g: 0.45, b: 0.52)
}

extension AppIconStyle {
    /// Icon in use. Written on the main thread only (`AppState.applySelectedAppIcon`), read while drawing.
    nonisolated(unsafe) static var applied = AppIconStyle.defaultStyle

    /// Buttons, outlines and switches. Dark enough for white text on top.
    var accentRGB: ArtRGB {
        switch self {
        case .violet: return ArtRGB(r: 0.647, g: 0.314, b: 0.655)
        case .red: return ArtRGB(r: 0.80, g: 0.24, b: 0.28)
        case .green: return ArtRGB(r: 0.12, g: 0.52, b: 0.31)
        case .blue: return ArtRGB(r: 0.16, g: 0.47, b: 0.86)
        case .amber: return ArtRGB(r: 0.70, g: 0.41, b: 0.07)
        }
    }
}

extension Color {
    /// Use this, never `Color.accentColor`: that one is the Mac's, and ignores `.tint`.
    static var appAccent: Color { AppIconStyle.applied.accentRGB.color }
}

extension View {
    /// Gives a whole window the colour of the app icon instead of the Mac's accent colour.
    func appAccent(_ style: AppIconStyle) -> some View {
        tint(style.accentRGB.color)
    }
}

extension LightBarColor {
    /// Colours offered for the PlayStation light bar.
    static let presets: [(String, LightBarColor)] = [
        ("Bleu PlayStation", LightBarColor(r: 0, g: 60, b: 255)),
        ("Rouge", LightBarColor(r: 255, g: 0, b: 0)),
        ("Vert", LightBarColor(r: 0, g: 255, b: 40)),
        ("Violet", LightBarColor(r: 165, g: 80, b: 167)),
        ("Rose", LightBarColor(r: 255, g: 40, b: 160)),
        ("Orange", LightBarColor(r: 255, g: 100, b: 0)),
        ("Cyan", LightBarColor(r: 0, g: 220, b: 255)),
        ("Blanc", LightBarColor(r: 255, g: 255, b: 255)),
        ("Éteinte", LightBarColor(r: 0, g: 0, b: 0)),
    ]
}

extension ControllerModel {
    /// PlayStation controllers have a light bar whose colour DualStream can set; Xbox controllers don't.
    var hasColorableLight: Bool { self != .xbox }
}

// MARK: - Geometry

/// Where each control sits on a controller photo, mapped into a 1000 × 640 drawing space.
struct ControllerGeometry {
    enum Zone {
        case circle(CGPoint, CGFloat)
        case rect(CGRect, CGFloat)
        /// Outline traced from the photo (or drawn to its shape), in photo units.
        case poly([CGPoint])
        /// Several separate pieces (the PlayStation logo).
        case pieces([[CGPoint]])

        static func poly(_ pts: [(CGFloat, CGFloat)]) -> Zone { .poly(pts.map { CGPoint(x: $0.0, y: $0.1) }) }
        static func pieces(_ parts: [[(CGFloat, CGFloat)]]) -> Zone { .pieces(parts.map { $0.map { CGPoint(x: $0.0, y: $0.1) } }) }

        func scaled(_ t: (CGPoint) -> CGPoint, _ k: CGFloat) -> Zone {
            switch self {
            case .circle(let c, let r): return .circle(t(c), r * k)
            case .rect(let rect, let corner):
                let o = t(rect.origin)
                return .rect(CGRect(x: o.x, y: o.y, width: rect.width * k, height: rect.height * k), corner * k)
            case .poly(let pts): return .poly(pts.map(t))
            case .pieces(let parts): return .pieces(parts.map { $0.map(t) })
            }
        }

        var center: CGPoint {
            switch self {
            case .circle(let c, _): return c
            case .rect(let r, _): return CGPoint(x: r.midX, y: r.midY)
            case .poly, .pieces:
                let b = path.boundingRect
                return CGPoint(x: b.midX, y: b.midY)
            }
        }

        var path: Path {
            switch self {
            case .circle(let c, let r): return Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            case .rect(let r, let corner): return Path(roundedRect: r, cornerRadius: corner)
            case .poly(let pts):
                var p = Path()
                p.addLines(pts)
                p.closeSubpath()
                return p
            case .pieces(let parts):
                var p = Path()
                for pts in parts {
                    p.addLines(pts)
                    p.closeSubpath()
                }
                return p
            }
        }
    }

    let model: ControllerModel
    /// Where the photo is drawn in the 1000 × 640 space.
    let photoRect: CGRect
    let zones: [PSAction: Zone]
    let dpad: CGPoint
    let leftStick: CGPoint
    let rightStick: CGPoint
    let touchpad: CGRect?
    /// Each drawn control once, with every action it carries (a stick carries five). Built once with
    /// the geometry: the controller is redrawn on every hover and press.
    let markables: [(Path, Set<PSAction>)]

    static let canvas = CGSize(width: 1000, height: 640)

    private static func c(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Zone { .circle(CGPoint(x: x, y: y), r) }
    private static func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ k: CGFloat) -> Zone { .rect(CGRect(x: x, y: y, width: w, height: h), k) }

    /// Builds the geometry from positions measured on the photo (pixels of the cut-out image).
    private static func make(_ model: ControllerModel, photo: CGSize, zones: [PSAction: Zone],
                             dpad: CGPoint, leftStick: Zone, rightStick: Zone, touchpad: CGRect?) -> ControllerGeometry {
        let maxW: CGFloat = 940, maxH: CGFloat = 580
        let k = min(maxW / photo.width, maxH / photo.height)
        let rect = CGRect(x: (canvas.width - photo.width * k) / 2, y: 34 + (maxH - photo.height * k) / 2,
                          width: photo.width * k, height: photo.height * k)
        let t: (CGPoint) -> CGPoint = { CGPoint(x: rect.minX + $0.x * k, y: rect.minY + $0.y * k) }
        var all = zones.mapValues { $0.scaled(t, k) }
        let ls = leftStick.scaled(t, k), rs = rightStick.scaled(t, k)
        for a in [PSAction.l3, .leftStickUp, .leftStickDown, .leftStickLeft, .leftStickRight] { all[a] = ls }
        for a in [PSAction.r3, .rightStickUp, .rightStickDown, .rightStickLeft, .rightStickRight] { all[a] = rs }
        let tp = touchpad.map { CGRect(origin: t($0.origin), size: CGSize(width: $0.width * k, height: $0.height * k)) }
        return ControllerGeometry(model: model, photoRect: rect, zones: all, dpad: t(dpad),
                                  leftStick: ls.center, rightStick: rs.center, touchpad: tp,
                                  markables: markables(of: all))
    }

    static func of(_ model: ControllerModel) -> ControllerGeometry {
        switch model {
        case .dualSense: return dualSense
        case .dualShock4: return dualShock4
        case .xbox: return xbox
        }
    }

    /// PS5 DualSense photo (1670 × 1109, positions measured at 900 px wide).
    static let dualSense = make(.dualSense, photo: CGSize(width: 900, height: 597.6), zones: [
        .l2: r(115, -26, 115, 22, 10), .r2: r(670, -26, 115, 22, 10),
        .l1: .poly([(112.5, 43.2), (114.6, 30.3), (117.3, 26.2), (140.3, 13.2), (158.5, 6.4), (180.3, 2.6), (203.4, 1.9), (224.7, 4.6), (228.1, 6.6), (230.1, 10.0), (232.6, 23.9)]), .r1: .poly([(790.0, 43.2), (788.0, 30.3), (785.2, 26.2), (762.3, 13.2), (744.0, 6.4), (722.2, 2.6), (699.2, 1.9), (677.9, 4.6), (674.4, 6.6), (672.5, 10.0), (670.0, 23.9)]),
        .share: .poly([(237.6, 54.3), (234.4, 55.6), (232.1, 57.5), (229.7, 63.1), (234.0, 84.9), (235.5, 89.6), (238.2, 92.8), (242.0, 94.7), (246.6, 94.7), (250.9, 92.7), (253.5, 89.4), (254.6, 85.4), (253.9, 80.5), (248.6, 58.9), (244.0, 54.9), (241.1, 54.1)]), .options: .poly([(665.0, 54.3), (668.2, 55.6), (670.4, 57.5), (672.9, 63.1), (668.6, 84.9), (667.1, 89.6), (664.4, 92.8), (660.6, 94.7), (655.9, 94.7), (651.7, 92.7), (649.1, 89.4), (648.0, 85.4), (648.7, 80.5), (654.0, 58.9), (658.6, 54.9), (661.4, 54.1)]),
        .touchpad: .poly([(613.1, 124.8), (629.2, 34.6), (628.3, 28.9), (625.6, 24.7), (621.1, 21.4), (614.0, 18.6), (600.9, 15.9), (576.3, 13.1), (520.7, 9.6), (451.3, 8.5), (381.9, 9.6), (340.1, 11.9), (296.3, 16.8), (287.4, 18.9), (280.7, 21.8), (276.5, 25.3), (273.9, 30.2), (273.5, 37.0), (277.7, 61.6), (292.3, 141.6), (297.5, 162.2), (303.0, 175.8), (310.7, 187.1), (318.6, 193.8), (330.0, 198.8), (338.1, 200.5), (349.5, 201.6), (387.7, 202.0), (546.0, 201.8), (559.9, 201.1), (571.0, 199.2), (580.2, 195.9), (587.0, 191.7), (592.7, 186.2), (598.4, 178.0), (603.0, 168.3), (607.5, 154.1)]),
        .dpadUp: .poly([(182.7, 99.4), (187.9, 100.0), (191.5, 101.4), (194.9, 104.4), (196.6, 108.1), (197.2, 114.4), (194.8, 138.9), (193.3, 141.9), (176.2, 159.5), (174.0, 160.8), (171.2, 161.0), (167.9, 159.4), (150.0, 140.4), (147.1, 115.7), (147.4, 109.3), (150.1, 103.5), (155.6, 100.2), (160.3, 99.5)]), .dpadDown: .poly([(161.5, 246.0), (156.4, 245.4), (152.7, 244.1), (149.4, 241.0), (147.6, 237.4), (147.0, 231.0), (149.5, 206.6), (151.0, 203.5), (168.0, 186.0), (170.3, 184.6), (173.1, 184.4), (176.4, 186.1), (194.3, 205.0), (197.2, 229.8), (196.9, 236.2), (194.2, 241.9), (188.6, 245.2), (183.9, 246.0)]),
        .dpadLeft: .poly([(98.8, 162.1), (99.4, 157.0), (100.8, 153.3), (103.8, 150.0), (107.5, 148.2), (113.8, 147.6), (138.3, 150.1), (141.3, 151.6), (158.9, 168.6), (160.2, 170.9), (160.4, 173.7), (158.8, 177.0), (139.8, 194.9), (115.1, 197.8), (108.7, 197.5), (102.9, 194.8), (99.6, 189.2), (98.9, 184.5)]), .dpadRight: .poly([(245.4, 183.7), (244.8, 188.9), (243.4, 192.5), (240.3, 195.8), (236.6, 197.5), (230.3, 198.1), (205.8, 195.5), (202.8, 194.0), (185.3, 176.9), (184.0, 174.6), (183.8, 171.8), (185.5, 168.6), (204.6, 150.7), (229.3, 148.0), (235.7, 148.3), (241.5, 151.0), (244.7, 156.6), (245.4, 161.3)]),
        .triangle: c(730, 105, 31), .square: c(663, 172, 31), .circle: c(796, 172, 31), .cross: c(730, 238, 31),
        .ps: .pieces([[(456.8, 290.2), (456.7, 274.9), (456.2, 273.7), (455.5, 273.0), (454.4, 272.7), (453.6, 273.2), (453.1, 274.8), (453.1, 309.7), (443.8, 306.8), (443.7, 265.5), (451.9, 267.5), (459.8, 270.3), (463.8, 272.9), (465.7, 275.4), (466.8, 278.3), (467.2, 282.4), (467.0, 285.4), (465.9, 288.3), (464.4, 290.1), (462.2, 291.1), (459.5, 291.1)], [(426.6, 303.1), (424.1, 302.1), (422.7, 300.8), (422.3, 299.2), (423.3, 297.8), (427.2, 295.7), (441.9, 290.5), (441.9, 295.9), (432.1, 299.4), (430.8, 300.5), (432.1, 301.4), (435.2, 301.4), (441.9, 299.3), (441.9, 304.1), (434.6, 304.6), (430.5, 304.2)], [(479.1, 299.4), (475.5, 301.7), (454.9, 309.1), (454.8, 303.7), (470.0, 298.3), (471.3, 297.2), (470.9, 296.6), (469.7, 296.3), (466.4, 296.3), (454.9, 300.2), (454.8, 294.6), (458.9, 293.5), (463.1, 292.9), (467.5, 292.9), (471.5, 293.4), (476.1, 294.7), (478.4, 296.0), (479.6, 297.7)]]),
    ], dpad: CGPoint(x: 172, y: 171), leftStick: c(310, 296, 58), rightStick: c(592, 296, 58),
       touchpad: CGRect(x: 275, y: 12, width: 350, height: 190))

    /// PS4 DualShock 4 photo (888 × 559).
    static let dualShock4 = make(.dualShock4, photo: CGSize(width: 888, height: 559), zones: [
        .l2: r(120, -24, 100, 20, 10), .r2: r(668, -24, 100, 20, 10),
        .l1: .poly([(115.0, 12.9), (136.0, 6.6), (158.2, 3.0), (181.3, 2.0), (205.0, 3.9), (229.0, 8.7), (229.0, 26.0), (115.0, 26.0)]), .r1: .poly([(773.0, 12.9), (752.0, 6.6), (729.8, 3.0), (706.7, 2.0), (683.0, 3.9), (659.0, 8.7), (659.0, 26.0), (773.0, 26.0)]),
        .share: .poly([(258.8, 56.2), (254.2, 57.0), (250.3, 59.0), (247.2, 62.1), (245.2, 66.0), (244.5, 70.5), (244.5, 92.3), (245.2, 96.8), (248.6, 102.4), (254.2, 105.9), (258.8, 106.6), (263.3, 105.9), (267.2, 103.9), (270.3, 100.8), (272.3, 96.8), (273.1, 92.3), (273.1, 70.5), (272.3, 66.0), (268.9, 60.4), (263.3, 57.0)]), .options: .poly([(625.5, 56.2), (621.0, 57.0), (615.4, 60.4), (611.9, 66.0), (611.2, 70.5), (611.2, 92.3), (611.9, 96.8), (613.9, 100.8), (617.0, 103.9), (621.0, 105.9), (625.5, 106.6), (630.0, 105.9), (635.6, 102.4), (639.1, 96.8), (639.8, 92.3), (639.8, 70.5), (639.1, 66.0), (637.0, 62.1), (633.9, 59.0), (630.0, 57.0)]),
        .touchpad: .poly([(305.7, 37.6), (300.0, 38.4), (296.9, 39.8), (294.5, 42.4), (293.5, 46.3), (293.5, 181.9), (293.9, 184.9), (296.3, 190.4), (300.6, 195.2), (306.1, 198.7), (315.2, 200.9), (572.4, 200.9), (580.9, 198.7), (585.6, 195.3), (589.1, 190.6), (591.3, 182.1), (591.3, 46.3), (590.3, 42.4), (586.4, 39.0), (579.1, 37.6)]),
        .dpadUp: .poly([(140.0, 105.0), (142.5, 98.0), (148.8, 95.0), (183.8, 95.0), (190.0, 98.0), (192.0, 105.0), (192.0, 133.8), (170.0, 154.5), (166.2, 156.8), (162.5, 154.5), (140.0, 135.0)]),
        .dpadDown: .poly([(162.5, 180.5), (166.2, 178.5), (170.0, 180.5), (192.0, 201.2), (192.0, 235.0), (190.0, 240.5), (183.8, 243.0), (148.8, 243.0), (142.5, 240.5), (140.0, 235.0), (140.0, 201.2)]),
        .dpadLeft: .poly([(90.0, 151.2), (92.0, 145.0), (97.5, 142.0), (136.2, 142.5), (153.8, 163.8), (155.0, 167.5), (153.8, 171.2), (138.8, 194.5), (97.5, 195.0), (92.0, 192.0), (90.0, 186.2)]),
        .dpadRight: .poly([(240.0, 151.2), (238.0, 145.5), (233.0, 143.0), (193.8, 143.0), (177.5, 164.5), (176.2, 168.0), (177.5, 171.5), (192.5, 195.0), (233.0, 195.0), (238.0, 192.0), (240.0, 186.2)]),
        .triangle: c(722.6, 102.9, 29), .square: c(656.9, 167.9, 29), .circle: c(789.7, 167.9, 29), .cross: c(722.6, 233.6, 29),
        .ps: c(440.8, 296.6, 22.5),
    ], dpad: CGPoint(x: 165, y: 165), leftStick: c(299.0, 287.6, 54), rightStick: c(585.4, 287.6, 54),
       touchpad: CGRect(x: 297, y: 32, width: 295, height: 165))

    /// Xbox Wireless Controller photo (554 × 387). No touchpad.
    static let xbox = make(.xbox, photo: CGSize(width: 554, height: 387), zones: [
        .l2: r(95, -22, 100, 18, 9), .r2: r(359, -22, 100, 18, 9),
        .l1: .poly([(85, 42.5), (90, 34), (98, 25), (106, 17), (115, 11.7), (125, 7.5), (135, 5), (148, 3), (160, 2), (175, 2.5), (182, 6.7), (189, 12.5), (189, 13.5), (175, 14), (160, 15), (140, 18.3), (123, 23.3), (108, 30), (95, 37.5), (87, 43.7)]),
        .r1: .poly([(469, 42.5), (464, 34), (456, 25), (448, 17), (439, 11.7), (429, 7.5), (419, 5), (406, 3), (394, 2), (379, 2.5), (372, 6.7), (365, 12.5), (365, 13.5), (379, 14), (394, 15), (414, 18.3), (431, 23.3), (446, 30), (459, 37.5), (467, 43.7)]),
        .share: c(236.7, 103.7, 13.6), .options: c(317.8, 103.3, 13.6),
        .ps: c(276.1, 48.9, 22.2),
        .triangle: c(419.4, 68.3, 20.7), .square: c(382.4, 105.3, 20.7), .circle: c(458.8, 106.7, 20.7), .cross: c(420.2, 145.1, 20.7),
        .dpadUp: .poly([(190.0, 158.7), (192.0, 156.7), (216.3, 156.7), (218.3, 158.7), (218.3, 183.7), (204.2, 197.7), (190.0, 183.7)]), .dpadDown: .poly([(190.0, 211.7), (204.2, 197.7), (218.3, 211.7), (218.3, 233.8), (216.3, 235.8), (192.0, 235.8), (190.0, 233.8)]),
        .dpadLeft: .poly([(165.8, 185.7), (167.8, 183.7), (190.0, 183.7), (204.2, 197.7), (190.0, 211.7), (167.8, 211.7), (165.8, 209.7)]), .dpadRight: .poly([(218.3, 183.7), (240.5, 183.7), (242.5, 185.7), (242.5, 209.7), (240.5, 211.7), (218.3, 211.7), (204.2, 197.7)]),
    ], dpad: CGPoint(x: 204.2, y: 197.7), leftStick: c(134.0, 107.7, 36), rightStick: c(348.5, 192.8, 36), touchpad: nil)

    var bodyPath: Path { Path(roundedRect: photoRect, cornerRadius: 60) }

    /// Centre of the control that sends `action` (nil when this controller has no such control).
    func position(of action: PSAction) -> CGPoint? { zones[action]?.center }

    /// Outline used for highlights and click targets.
    func path(of action: PSAction) -> Path? { zones[action]?.path }

    private static func markables(of zones: [PSAction: Zone]) -> [(Path, Set<PSAction>)] {
        var out: [(Path, Set<PSAction>)] = [
            (zones[.l3]!.path, [.l3, .leftStickUp, .leftStickDown, .leftStickLeft, .leftStickRight]),
            (zones[.r3]!.path, [.r3, .rightStickUp, .rightStickDown, .rightStickLeft, .rightStickRight]),
        ]
        // Sorted so the drawing order is the same on every launch (dictionary order is not).
        for (a, z) in zones.sorted(by: { $0.key.rawValue < $1.key.rawValue })
        where !(out[0].1.contains(a) || out[1].1.contains(a)) { out.append((z.path, [a])) }
        return out
    }
}

// MARK: - Drawing

/// What a renderer needs besides the geometry: highlights and the light.
struct ArtState {
    var selected: Set<PSAction>
    var hovered: Set<PSAction>
    var pressed: Set<PSAction>
    var light: ArtRGB
    var accent: Color = .appAccent
}

protocol ControllerRenderer {
    var geometry: ControllerGeometry { get }
    func draw(_ ctx: inout GraphicsContext, _ s: ArtState)
}

/// Photos bundled with the app (looked up next to the sources in debug builds and tests).
enum ControllerImages {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(_ name: String) -> NSImage? {
        if let hit = cache.object(forKey: name as NSString) { return hit }
        var url = Bundle.main.url(forResource: name, withExtension: "png")
        #if DEBUG
        if url == nil {
            url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/\(name).png")
        }
        #endif
        guard let url, let img = NSImage(contentsOf: url) else { return nil }
        cache.setObject(img, forKey: name as NSString)
        return img
    }
}

enum ArtKit {
    /// Pressed, selected and hovered states, drawn the same way on every controller.
    static func mark(_ ctx: inout GraphicsContext, _ path: Path, _ actions: Set<PSAction>, _ s: ArtState) {
        if !actions.isDisjoint(with: s.pressed) {
            ctx.fill(path, with: .color(s.accent.opacity(0.5)))
        }
        if !actions.isDisjoint(with: s.selected) {
            ctx.drawLayer { layer in
                layer.addFilter(.blur(radius: 6))
                layer.stroke(path, with: .color(s.accent.opacity(0.85)), lineWidth: 8)
            }
            ctx.stroke(path, with: .color(s.accent), lineWidth: 3.5)
        } else if !actions.isDisjoint(with: s.hovered) {
            ctx.stroke(path, with: .color(s.accent.opacity(0.65)), lineWidth: 3)
        }
    }

}

/// Draws a controller photo; PlayStation photos also get their light layer recoloured live.
struct PhotoControllerRenderer: ControllerRenderer {
    let geometry: ControllerGeometry
    let photo: String
    /// White mask of the lit areas (light strips, light bar), tinted at draw time.
    let lightMask: String?

    func draw(_ ctx: inout GraphicsContext, _ s: ArtState) {
        let rect = geometry.photoRect
        let lit = lightMask != nil && !s.light.isOff
        if let img = ControllerImages.image(photo) {
            ctx.draw(Image(nsImage: img).interpolation(.high), in: rect)
        }
        if let lightMask, let mask = ControllerImages.image(lightMask) {
            let base = Image(nsImage: mask).renderingMode(.template).interpolation(.high)
            var tinted = ctx.resolve(base)
            tinted.shading = .color(lit ? s.light.color : Color(white: 0.55))
            if lit {
                // Glow around the strips, the coloured light itself, then a pale hot core.
                ctx.drawLayer { layer in
                    layer.addFilter(.blur(radius: 9))
                    layer.draw(tinted, in: rect)
                    layer.draw(tinted, in: rect)
                }
                ctx.draw(tinted, in: rect)
                var core = ctx.resolve(base)
                core.shading = .color(.white.opacity(0.35))
                ctx.draw(core, in: rect)
            } else {
                ctx.draw(tinted, in: rect)
            }
        }
        for (path, actions) in geometry.markables {
            ArtKit.mark(&ctx, path, actions, s)
        }
    }
}

// MARK: - View

/// The detected controller, drawn by its own renderer, with an animated light colour.
struct ControllerArt: View, Animatable {
    let model: ControllerModel
    var selected: Set<PSAction> = []
    var hovered: Set<PSAction> = []
    var pressed: Set<PSAction> = []
    var light: ArtRGB = .appAccent
    /// Colour of the selection / hover / press marks on the buttons.
    var highlight: Color = .appAccent

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(light.r, AnimatablePair(light.g, light.b)) }
        set { light = ArtRGB(r: newValue.first, g: newValue.second.first, b: newValue.second.second) }
    }

    /// One renderer per family: its own photo, layout and light treatment.
    static func renderer(for model: ControllerModel) -> ControllerRenderer {
        switch model {
        case .dualSense:
            return PhotoControllerRenderer(geometry: .dualSense, photo: "Controller-DualSense", lightMask: "Controller-DualSense-Light")
        case .dualShock4:
            return PhotoControllerRenderer(geometry: .dualShock4, photo: "Controller-DualShock4", lightMask: "Controller-DualShock4-Light")
        case .xbox:
            // Xbox keeps its natural look: no light layer, halo in the system colour.
            return PhotoControllerRenderer(geometry: .xbox, photo: "Controller-Xbox", lightMask: nil)
        }
    }

    var body: some View {
        let state = ArtState(selected: selected, hovered: hovered, pressed: pressed, light: light, accent: highlight)
        let renderer = Self.renderer(for: model)
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / ControllerGeometry.canvas.width, y: size.height / ControllerGeometry.canvas.height)
            renderer.draw(&ctx, state)
        }
    }
}

// MARK: - Console silhouettes (console cards)

/// One part of a console drawing, traced on an 800×800 artboard and scaled to fit (vector, any size).
struct ConsolePartShape: Shape {
    let points: [CGPoint]
    /// The drawing's bounds on the artboard: every part of a console shares them so the parts line up.
    let artBounds: CGRect

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / artBounds.width, rect.height / artBounds.height)
        let dx = rect.midX - artBounds.midX * scale
        let dy = rect.midY - artBounds.midY * scale
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: first.x * scale + dx, y: first.y * scale + dy))
        for p in points.dropFirst() {
            path.addLine(to: CGPoint(x: p.x * scale + dx, y: p.y * scale + dy))
        }
        path.closeSubpath()
        return path
    }
}

/// PS5 or PS4 drawn as a silhouette, in the card's accent colour.
struct ConsoleGlyph: View {
    let isPS5: Bool
    let color: Color

    var body: some View {
        if isPS5 {
            let b = Self.ps5Bounds
            ZStack {
                // Black core between the two white covers, then the covers, the stand and the light.
                ConsolePartShape(points: Self.ps5Core, artBounds: b).fill(color.opacity(0.45))
                ConsolePartShape(points: Self.ps5FrontCover, artBounds: b).fill(color)
                ConsolePartShape(points: Self.ps5SideCover, artBounds: b).fill(color)
                ConsolePartShape(points: Self.ps5Stand, artBounds: b).fill(color.opacity(0.7))
                ConsolePartShape(points: Self.ps5Light, artBounds: b).fill(color)
            }
        } else {
            let b = Self.ps4Bounds
            ZStack {
                ForEach(Self.ps4Parts.indices, id: \.self) { i in
                    ConsolePartShape(points: Self.ps4Parts[i], artBounds: b).fill(color)
                }
            }
        }
    }

    private static func pts(_ xy: [(CGFloat, CGFloat)]) -> [CGPoint] { xy.map { CGPoint(x: $0.0, y: $0.1) } }

    // PS5 (standing, seen from the front left).
    static let ps5Bounds = CGRect(x: 213, y: 50, width: 373, height: 702)
    static let ps5FrontCover = pts([(216, 150), (219, 142), (226, 138), (451, 51), (458, 52), (462, 58),
                                    (527, 712), (523, 719), (222, 719), (216, 713)])
    static let ps5Core = pts([(463, 86), (541, 86), (553, 98), (558, 130), (566, 400), (572, 716), (527, 716)])
    static let ps5SideCover = pts([(470, 86), (576, 59), (583, 61), (586, 67), (586, 716), (572, 716),
                                   (566, 400), (558, 130), (553, 98), (541, 90), (470, 90)])
    static let ps5Stand = pts([(290, 722), (522, 722), (530, 752), (285, 752)])
    static let ps5Light = pts([(532, 376), (538, 376), (538, 410), (532, 410)])

    // PS4 (standing, seen from the front left): two vertical strips split by the horizontal groove.
    static let ps4Bounds = CGRect(x: 138, y: 0, width: 523, height: 800)
    static let ps4Parts: [[CGPoint]] = [
        pts([(191, 0), (244, 0), (244, 237), (191, 237)]),
        pts([(191, 258), (244, 258), (244, 800), (138, 800), (191, 748)]),
        pts([(260, 0), (314, 0), (622, 103), (622, 308), (310, 243), (260, 238)]),
        pts([(260, 258), (300, 260), (622, 326), (622, 748), (661, 800), (260, 800)])
    ]
}

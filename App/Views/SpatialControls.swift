import SwiftUI
import AppKit

// "Spatial" bindings screen: the controller floats over a plum backdrop between two frosted-glass panels,
// and hovering a button or a row traces a glowing curve between them (slow start, fast finish).

// MARK: - Palette

enum Spatial {
    /// #0C0811, deep plum black.
    static let base = Color(red: 12 / 255, green: 8 / 255, blue: 17 / 255)
    /// #261030, plum used at the edge of the halo.
    static let plum = ArtRGB(r: 38 / 255, g: 16 / 255, b: 48 / 255)
    /// #D946EF, magenta end of the links.
    static let magenta = ArtRGB(r: 217 / 255, g: 70 / 255, b: 239 / 255)
    /// #9CA3AF, secondary labels.
    static let secondary = Color(red: 156 / 255, green: 163 / 255, blue: 175 / 255)
    static let hairline = Color.white.opacity(0.1)
    /// Soft start and a long gentle landing: the link glides from the button to the panel.
    static let traceCurve = Animation.timingCurve(0.3, 0, 0.12, 1, duration: 0.55)
}

extension ArtRGB {
    func mixed(with other: ArtRGB, _ t: Double) -> ArtRGB {
        ArtRGB(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t)
    }
}

// MARK: - Glass

/// Card surface used across the app's settings (same fill and hairline as the other settings cards).
struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
    }
}

extension View {
    func glassSurface(cornerRadius: CGFloat = 12) -> some View { modifier(GlassSurface(cornerRadius: cornerRadius)) }
}

// MARK: - Backdrop

/// #0C0811 with a soft radial halo behind the controller, tinted by the light colour (PlayStation)
/// or the system colour (Xbox), going out through magenta to plum.
struct SpatialBackdrop: View, Animatable {
    var tint: ArtRGB

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(tint.r, AnimatablePair(tint.g, tint.b)) }
        set { tint = ArtRGB(r: newValue.first, g: newValue.second.first, b: newValue.second.second) }
    }

    var body: some View {
        // Same grey as the rest of the app: renders as #2A2F2D on screen in dark mode.
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 32 / 255, green: 36 / 255, blue: 34 / 255, alpha: 1)
                : .windowBackgroundColor
        })
    }
}

/// Soft light halo centred on the controller, in the light colour (PlayStation) or system colour (Xbox).
struct ControllerHalo: View, Animatable {
    var tint: ArtRGB
    /// How strong the glow is (Xbox green needs more than the PlayStation lights to read on the dark grey).
    var strength: Double = 1
    /// Keep the colour to the edge (Xbox green) instead of fading out through magenta (PlayStation lights).
    var pure = false

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(tint.r, AnimatablePair(tint.g, tint.b)) }
        set { tint = ArtRGB(r: newValue.first, g: newValue.second.first, b: newValue.second.second) }
    }

    var body: some View {
        let pink = pure ? tint : tint.mixed(with: Spatial.magenta, 0.45)
        GeometryReader { geo in
            let w = geo.size.width, h = max(1, geo.size.height)
            // A circular gradient fading to clear at its edge, stretched to the controller's proportions.
            Circle()
                .fill(RadialGradient(colors: [tint.color.opacity(min(1, 0.5 * strength)), pink.color.opacity(min(1, 0.22 * strength)),
                                              pink.color.opacity(0.06 * strength), .clear],
                                     center: .center, startRadius: 0, endRadius: h / 2))
                .frame(width: h, height: h)
                .scaleEffect(x: w / h, y: 1)
                .frame(width: w, height: h)
        }
    }
}

// MARK: - Keycap

/// Translucent keycap with a faint inner reflection; glows when hovered, lit or recording.
struct Keycap: View {
    let text: String
    var prefix: String? = nil
    var empty = false
    var listening = false
    var lit = false
    var tint: Color = .accentColor

    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let glow = hover || lit || listening
        HStack(spacing: 3) {
            if let prefix {
                Text(prefix)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            Text(listening ? "…" : text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(empty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(minWidth: 26, minHeight: 25)
        .background(shape.fill(Color(nsColor: .textBackgroundColor).opacity(empty ? 0.4 : 1)))
        .background(shape.fill(listening ? tint.opacity(0.3) : lit ? tint.opacity(0.22) : .clear))
        .overlay(shape.strokeBorder(glow ? tint.opacity(0.8) : Color.primary.opacity(0.15), lineWidth: listening ? 1.5 : 1))
        .shadow(color: .black.opacity(empty ? 0 : 0.08), radius: 0.5, y: 1)
        // Never squeezed by its row: a narrower keycap would let its text spill over the border.
        .fixedSize()
        .scaleEffect(hover ? 1.03 : 1)
        .animation(.easeOut(duration: 0.15), value: hover)
        .animation(.easeOut(duration: 0.1), value: lit)
        .onHover { hover = $0 }
    }
}

// MARK: - Button glyph

/// Small badge naming a control in the panels (coloured symbols for the face buttons).
struct SpatialGlyph: View {
    let spot: BindingSpot
    let model: ControllerModel
    var lit = false

    private var face: (String, Color)? {
        guard !spot.isGroup else { return nil }
        let xbox = model == .xbox
        switch spot.actions[0] {
        case .triangle: return xbox ? ("Y", Color(red: 0.98, green: 0.8, blue: 0.2)) : ("△", Color(red: 0.18, green: 0.83, blue: 0.75))
        case .circle: return xbox ? ("B", Color(red: 0.97, green: 0.33, blue: 0.33)) : ("○", Color(red: 0.97, green: 0.44, blue: 0.44))
        case .square: return xbox ? ("X", Color(red: 0.3, green: 0.6, blue: 1)) : ("□", Color(red: 0.96, green: 0.45, blue: 0.71))
        case .cross: return xbox ? ("A", Color(red: 0.35, green: 0.8, blue: 0.35)) : ("✕", Color(red: 0.38, green: 0.65, blue: 0.98))
        default: return nil
        }
    }

    private var symbol: String? {
        switch spot.id {
        case "dpad": return "dpad"
        case "lstick": return "l.joystick"
        case "rstick": return "r.joystick"
        default: break
        }
        switch spot.actions[0] {
        case .share: return model == .xbox ? "rectangle.on.rectangle" : "square.and.arrow.up"
        case .options: return "line.3.horizontal"
        case .touchpad: return "hand.point.up.left"
        case .ps: return model == .xbox ? "xbox.logo" : "playstation.logo"
        default: return nil
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Group {
            if let face {
                Text(face.0)
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(face.1)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(face.1.opacity(0.16)))
                    .overlay(Circle().strokeBorder(face.1.opacity(0.45), lineWidth: 1))
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
                    .background(shape.fill(Color.primary.opacity(0.06)))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            } else {
                Text(model.buttonName(spot.actions[0]))
                    .font(.system(size: 9, weight: .heavy, design: .rounded))
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
                    .background(shape.fill(Color.primary.opacity(0.06)))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            }
        }
        .shadow(color: lit ? model.controlsAccent.opacity(0.7) : .clear, radius: 6)
    }
}

// MARK: - Link curve

/// Cubic curve that leaves the button horizontally and lands flat on the panel row.
struct LinkCurve: Shape {
    var from: CGPoint
    var to: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: from)
        let dx = to.x - from.x
        p.addCurve(to: to,
                   control1: CGPoint(x: from.x + dx * 0.5, y: from.y),
                   control2: CGPoint(x: to.x - dx * 0.45, y: to.y))
        return p
    }
}

/// Dot riding the tip of a `LinkCurve` while it is drawn. Animatable, so it follows the curve frame
/// by frame (a plain position would slide in a straight line), at the same spot as `trim(to:)`.
struct LinkTip: Shape {
    var curve: LinkCurve
    var progress: CGFloat
    var diameter: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 0.001 else { return Path() }
        let tip = curve.path(in: rect).trimmedPath(from: 0, to: min(1, progress)).currentPoint ?? curve.from
        return Path(ellipseIn: CGRect(x: tip.x - diameter / 2, y: tip.y - diameter / 2, width: diameter, height: diameter))
    }
}

// MARK: - Tabs

enum ControlsTab: String, CaseIterable, Identifiable {
    case commands, sticks, profiles
    var id: String { rawValue }

    var title: String {
        switch self {
        case .commands: return L("Commandes")
        case .sticks: return L("Sticks")
        case .profiles: return L("Profils")
        }
    }

    var symbol: String {
        switch self {
        case .commands: return "gamecontroller.fill"
        case .sticks: return "l.joystick.fill"
        case .profiles: return "person.fill"
        }
    }
}

/// Segmented control drawn like the system one, but in a colour of our choice (Xbox green on the
/// Controls page; the native control always uses the system accent).
struct AccentSegmented<Value: Hashable>: View {
    let items: [(value: Value, title: String)]
    @Binding var selection: Value
    var accent: Color = .accentColor
    var compact = false

    @Namespace private var pill

    var body: some View {
        let radius: CGFloat = compact ? 5 : 6
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                let item = items[i]
                let on = item.value == selection
                if i > 0 {
                    // Separator only between two unselected segments, as in the system control.
                    Rectangle().fill(Color.primary.opacity(on || items[i - 1].value == selection ? 0 : 0.18))
                        .frame(width: 1, height: compact ? 11 : 14)
                }
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { selection = item.value }
                } label: {
                    Text(item.title)
                        .font(.system(size: compact ? 11 : 13, weight: on ? .medium : .regular))
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .lineLimit(1)
                        .padding(.horizontal, compact ? 9 : 16)
                        .frame(height: compact ? 18 : 24)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: radius, style: .continuous)
                                    .fill(accent)
                                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: radius + 2, style: .continuous).fill(Color.primary.opacity(0.08)))
        .animation(.easeInOut(duration: 0.35), value: accent)
        .fixedSize()
    }
}

/// The three tabs of the Controls page.
struct SpatialTabBar: View {
    @Binding var tab: ControlsTab
    let tint: ArtRGB
    var accent: Color = .accentColor

    var body: some View {
        AccentSegmented(items: ControlsTab.allCases.map { ($0, $0.title) },
                        selection: Binding(get: { tab }, set: { t in withAnimation(.easeInOut(duration: 0.25)) { tab = t } }),
                        accent: accent)
    }
}

/// Accent of the Controls page: Xbox green on Xbox, the system colour on PlayStation.
private struct ControlsAccentKey: EnvironmentKey {
    static let defaultValue: Color = .accentColor
}

extension EnvironmentValues {
    var controlsAccent: Color {
        get { self[ControlsAccentKey.self] }
        set { self[ControlsAccentKey.self] = newValue }
    }
}

extension ControllerModel {
    /// Accent used on the Controls page for this controller.
    var controlsAccent: Color { self == .xbox ? ArtRGB.xboxGreen.color : .accentColor }
}

// MARK: - Stage

/// The "Commandes" stage: floating controller, two glass panels and the animated links.
struct SpatialBoard: View {
    let model: ControllerModel
    let profile: ControlProfile
    let selectedSpotID: String?
    let listening: ListenTarget?
    let pressed: Set<PSAction>
    var light: ArtRGB = .systemAccent
    var tint: ArtRGB = .systemAccent
    /// Off for snapshots and Reduce Motion.
    var floating = true
    /// Snapshots: show the selected link fully drawn.
    var linkDrawn = false
    let onSelect: (BindingSpot) -> Void
    let onListen: (ListenTarget) -> Void
    let onUnbind: (PSAction) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredSpotID: String?
    /// Button under the pointer on the controller itself.
    @State private var artHoverID: String?
    @State private var linkSpotID: String?
    @State private var linkProgress: CGFloat = 0
    @State private var appeared = false

    /// PlayStation halo intensity (1 = the first, fainter version).
    static let haloStrength: Double = 1.7

    private static let singleRow: CGFloat = 44
    private static let groupRow: CGFloat = 70
    private static let header: CGFloat = 44

    private func rowHeight(_ s: BindingSpot) -> CGFloat { s.isGroup ? Self.groupRow : Self.singleRow }

    private func panelHeight(_ list: [BindingSpot]) -> CGFloat {
        Self.header + list.reduce(0) { $0 + rowHeight($1) } + 10
    }

    /// Centre of row `index` measured from the top of its panel.
    private func rowCenter(_ list: [BindingSpot], _ index: Int) -> CGFloat {
        Self.header + list.prefix(index).reduce(0) { $0 + rowHeight($1) } + rowHeight(list[index]) / 2
    }

    var body: some View {
        // Drawn only when something changes (hover, selection, a key press): no per-frame redraw.
        GeometryReader { geo in
            stage(size: geo.size, time: 0)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.55).delay(0.05)) { appeared = true }
        }
        .onChange(of: hoveredSpotID ?? selectedSpotID) { _, id in retrace(id) }
        .onAppear {
            if linkDrawn { linkSpotID = selectedSpotID; linkProgress = 1; appeared = true }
            else if let id = selectedSpotID { retrace(id) }
        }
    }

    /// Restart the link trace: slow start, fast arrival on the panel.
    private func retrace(_ id: String?) {
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) {
            linkSpotID = id
            linkProgress = 0
        }
        guard id != nil else { return }
        DispatchQueue.main.async {
            withAnimation(Spatial.traceCurve) { linkProgress = 1 }
        }
    }

    private func stage(size: CGSize, time t: Double) -> some View {
        let w = size.width, h = size.height
        let g = ControllerGeometry.of(model)
        let spots = BindingSpot.spots(for: model)
        let left = spots.filter(\.left), right = spots.filter { !$0.left }
        let margin: CGFloat = 20
        let panelW = min(310, max(250, w * 0.25))
        let artW = max(300, min(w - 2 * (panelW + margin) - 40, 660))
        let artH = artW * ControllerGeometry.canvas.height / ControllerGeometry.canvas.width
        let artOrigin = CGPoint(x: (w - artW) / 2, y: (h - artH) / 2 - 4)
        let leftH = panelHeight(left), rightH = panelHeight(right)
        let leftOrigin = CGPoint(x: margin, y: max(8, (h - leftH) / 2))
        let rightOrigin = CGPoint(x: w - margin - panelW, y: max(8, (h - rightH) / 2))

        // Levitation: slow vertical drift, a little out of phase between the three elements.
        let artDY = CGFloat(sin(t * 2 * .pi / 6.0)) * 6
        let leftDY = CGFloat(sin(t * 2 * .pi / 7.0 + 1.3)) * 4.5
        let rightDY = CGFloat(sin(t * 2 * .pi / 7.4 + 2.7)) * 4.5

        let k = artW / ControllerGeometry.canvas.width
        func onArt(_ p: CGPoint) -> CGPoint { CGPoint(x: artOrigin.x + p.x * k, y: artOrigin.y + p.y * k + artDY) }

        // Hovering another command takes the focus: the clicked one is outlined again once the pointer leaves.
        let showsSelection = hoveredSpotID == nil || hoveredSpotID == selectedSpotID
        let selectedActions = showsSelection ? Set(spots.first { $0.id == selectedSpotID }?.actions ?? []) : []
        let hoveredActions = Set(spots.first { $0.id == hoveredSpotID }?.actions ?? [])

        // Link endpoints: the button on the controller and the inner edge of its row.
        var link: (CGPoint, CGPoint)?
        if let id = linkSpotID, let spot = spots.first(where: { $0.id == id }), let anchor = spot.anchor(in: g) {
            let list = spot.left ? left : right
            if let i = list.firstIndex(where: { $0.id == id }) {
                let y = (spot.left ? leftOrigin.y + leftDY : rightOrigin.y + rightDY) + rowCenter(list, i)
                let x = spot.left ? leftOrigin.x + panelW : rightOrigin.x
                link = (onArt(anchor), CGPoint(x: x, y: y))
            }
        }
        let start = tint.color, end = rowAccent

        return ZStack(alignment: .topLeading) {
            // Halo centred on the controller, following it as it floats.
            ControllerHalo(tint: tint, strength: model == .xbox ? 1.5 : Self.haloStrength, pure: model == .xbox)
                .animation(.easeInOut(duration: 0.5), value: tint)
                .frame(width: artW * 1.45, height: artH * 1.6)
                .offset(x: artOrigin.x + artW / 2 - artW * 1.45 / 2, y: artOrigin.y + artH / 2 - artH * 1.6 / 2 + artDY)
                .opacity(appeared ? (colorScheme == .dark ? 0.85 : 0.45) : 0)
                .allowsHitTesting(false)

            // Controller (soft drop shadow, no outline).
            ControllerArt(model: model, selected: selectedActions, hovered: hoveredActions, pressed: pressed, light: light,
                          highlight: tint.mixed(with: .init(r: 1, g: 1, b: 1), 0.15).color)
                .animation(.easeInOut(duration: 0.45), value: light)
                .frame(width: artW, height: artH)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.22), radius: 22, y: 16)
                .offset(x: artOrigin.x, y: artOrigin.y + artDY)
                .opacity(appeared ? 1 : 0)
                .scaleEffect(appeared ? 1 : 0.97)
                .allowsHitTesting(false)
                // Changing controller cross-fades the photos: the new one settles in, the old one fades away.
                .id(model)
                .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.95)),
                                        removal: .opacity.combined(with: .scale(scale: 1.03))))

            // Hover and click on the real buttons: one layer, hit-tested against each button's outline.
            let toArt = CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: artOrigin.x, ty: artOrigin.y + artDY)
            let zones: [(BindingSpot, Path)] = spots.compactMap { spot in
                HitZoneCache.zone(model: model, spot: spot, build: { hitPath(spot, g) }).map { (spot, $0.applying(toArt)) }
            }
            let spotAt: (CGPoint) -> BindingSpot? = { p in
                // Smallest zone first, so a small button wins over a larger neighbour it overlaps.
                zones.filter { $0.1.contains(p) }
                    .min { $0.1.boundingRect.width * $0.1.boundingRect.height < $1.1.boundingRect.width * $1.1.boundingRect.height }?.0
            }
            Color.clear
                .frame(width: w, height: h)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        let id = spotAt(p)?.id
                        if id != artHoverID {
                            if let old = artHoverID, hoveredSpotID == old { hoveredSpotID = nil }
                            artHoverID = id
                            if let id { hoveredSpotID = id }
                            if id != nil { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                        }
                    case .ended:
                        if let old = artHoverID, hoveredSpotID == old { hoveredSpotID = nil }
                        artHoverID = nil
                        NSCursor.arrow.set()
                    }
                }
                .gesture(SpatialTapGesture().onEnded { v in
                    if let spot = spotAt(v.location) { tapOnArt(spot) }
                })

            panel(left, title: L("Touches gauches"), leading: false)
                .frame(width: panelW, height: leftH)
                .offset(x: leftOrigin.x + (appeared ? 0 : -14), y: leftOrigin.y + leftDY)
                .opacity(appeared ? 1 : 0)

            panel(right, title: L("Touches droites"), leading: true)
                .frame(width: panelW, height: rightH)
                .offset(x: rightOrigin.x + (appeared ? 0 : 14), y: rightOrigin.y + rightDY)
                .opacity(appeared ? 1 : 0)

            // Animated link, drawn above everything.
            if let (a, b) = link {
                let curve = LinkCurve(from: a, to: b)
                ZStack(alignment: .topLeading) {
                    curve.trim(from: 0, to: linkProgress)
                        .stroke(LinearGradient(colors: [start, end], startPoint: UnitPoint(x: a.x / w, y: a.y / h), endPoint: UnitPoint(x: b.x / w, y: b.y / h)),
                                style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .blur(radius: 6)
                        .opacity(0.7)
                    curve.trim(from: 0, to: linkProgress)
                        .stroke(LinearGradient(colors: [start, end], startPoint: UnitPoint(x: a.x / w, y: a.y / h), endPoint: UnitPoint(x: b.x / w, y: b.y / h)),
                                style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    // Anchor dot on the button, with a halo.
                    Group {
                        Circle().fill(start.opacity(0.55)).frame(width: 22, height: 22).blur(radius: 6)
                        Circle().fill(.white).frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(start, lineWidth: 2))
                    }
                    .position(a)
                    // Fades in as the line leaves the button instead of popping.
                    .opacity(Double(min(1, linkProgress * 5)))
                    // Dot at the tip of the line: it travels with the stroke and rests on the row.
                    LinkTip(curve: curve, progress: linkProgress, diameter: 16)
                        .fill(end.opacity(0.45))
                        .blur(radius: 4)
                    LinkTip(curve: curve, progress: linkProgress, diameter: 7)
                        .fill(end)
                }
                .frame(width: w, height: h, alignment: .topLeading)
                .allowsHitTesting(false)
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
        // Panels resize and move smoothly to the new controller's list of buttons.
        .animation(.spring(response: 0.5, dampingFraction: 0.88), value: model)
    }

    private func hover(_ id: String, _ inside: Bool) {
        if inside { hoveredSpotID = id } else if hoveredSpotID == id { hoveredSpotID = nil }
    }

    /// A click draws the link to the clicked command again, so the click always shows.
    private func showLink(_ id: String?) {
        guard let id else { return }
        retrace(id)
    }

    private func spotID(for action: PSAction) -> String? {
        BindingSpot.spots(for: model).first { $0.actions.contains(action) }?.id
    }

    private func tapOnArt(_ spot: BindingSpot) {
        showLink(spot.id)
        if spot.isGroup {
            onSelect(spot)
        } else {
            onListen(ListenTarget(action: spot.actions[0], slot: 0))
        }
    }

    /// Click zone of a callout in the 1000 × 640 drawing space, a little larger than the button.
    private func hitPath(_ spot: BindingSpot, _ g: ControllerGeometry) -> Path? {
        guard let anchor = spot.anchor(in: g) else { return nil }
        switch spot.id {
        case "dpad":
            var keys = Path()
            for a in [PSAction.dpadUp, .dpadDown, .dpadLeft, .dpadRight] { if let p = g.path(of: a) { keys.addPath(p) } }
            if keys.isEmpty {
                let r: CGFloat = model == .xbox ? 62 : 74
                return Path(ellipseIn: CGRect(x: anchor.x - r, y: anchor.y - r, width: r * 2, height: r * 2))
            }
            // The keys plus the gap between them, so the whole cross responds.
            return keys.union(keys.strokedPath(StrokeStyle(lineWidth: 16, lineJoin: .round)))
        case "lstick": return g.path(of: .l3)
        case "rstick": return g.path(of: .r3)
        default:
            guard let zone = g.path(of: spot.actions[0]) else { return nil }
            // The button's own outline, widened a little so small buttons stay easy to hit.
            let b = zone.boundingRect
            let margin: CGFloat = min(b.width, b.height) < 44 ? 18 : 8
            return zone.union(zone.strokedPath(StrokeStyle(lineWidth: margin, lineJoin: .round)))
        }
    }

    // MARK: Panels

    private func panel(_ list: [BindingSpot], title: String, leading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .frame(height: Self.header)
            .padding(.horizontal, 16)
            ForEach(Array(list.enumerated()), id: \.element.id) { i, spot in
                row(spot)
                    .frame(height: rowHeight(spot))
                    .overlay(alignment: .top) {
                        if i > 0 {
                            Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1).padding(.horizontal, 14)
                        }
                    }
            }
            Spacer(minLength: 0)
        }
        .glassSurface()
    }

    private func row(_ spot: BindingSpot) -> some View {
        // One highlighted row at a time: the hovered one, else the selected one.
        let active = spot.id == (hoveredSpotID ?? selectedSpotID)
        let lit = !pressed.isDisjoint(with: spot.actions)
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return Group {
            if spot.isGroup {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 9) {
                        SpatialGlyph(spot: spot, model: model, lit: lit)
                        rowTitle(spot)
                        Spacer(minLength: 4)
                        HStack(spacing: 4) { groupKeycaps(spot, clicks: true) }
                    }
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        groupKeycaps(spot, clicks: false)
                    }
                }
            } else {
                HStack(spacing: 9) {
                    SpatialGlyph(spot: spot, model: model, lit: lit)
                    rowTitle(spot)
                    Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1).frame(minWidth: 8)
                    singleKeycaps(spot, showAdd: active)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxHeight: .infinity)
        .background(shape.fill(active ? rowAccent.opacity(0.14) : .clear))
        .overlay(shape.strokeBorder(active ? rowAccent.opacity(0.5) : .clear, lineWidth: 1))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHover { hover(spot.id, $0) }
        .onTapGesture {
            onSelect(spot)
            showLink(spot.id)
        }
        .animation(.easeOut(duration: 0.18), value: active)
    }

    /// Selected row and link end: the system accent, except on Xbox where everything stays plain green.
    private var rowAccent: Color { model.controlsAccent }

    private func rowTitle(_ spot: BindingSpot) -> some View {
        // Face buttons already show their symbol in the badge: name them in words.
        var title = spot.title(for: model), sub = spot.subtitle(for: model)
        if title.count == 1, let s = sub, title.first.map({ !$0.isLetter }) ?? false { title = s; sub = nil }
        return VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if let sub {
                Text(sub)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
        }
        // Ahead of the dotted line, behind the keycaps (which never shrink).
        .layoutPriority(0.5)
    }

    @ViewBuilder
    private func singleKeycaps(_ spot: BindingSpot, showAdd: Bool) -> some View {
        let a = spot.actions[0]
        let triggers = profile.triggers(for: a)
        let lit = pressed.contains(a)
        if triggers.isEmpty {
            keycapButton(Keycap(text: L("Non attribuée"), empty: true, listening: listening == ListenTarget(action: a, slot: 0), tint: tint.color),
                         target: ListenTarget(action: a, slot: 0), action: a)
        } else {
            ForEach(Array(triggers.enumerated()), id: \.offset) { slot, trig in
                keycapButton(Keycap(text: trig.displayName, listening: listening == ListenTarget(action: a, slot: slot), lit: lit, tint: tint.color),
                             target: ListenTarget(action: a, slot: slot), action: a)
            }
            if triggers.count < ControlProfile.maxTriggersPerAction && (showAdd || listening == ListenTarget(action: a, slot: triggers.count)) {
                keycapButton(Keycap(text: "+", empty: true, listening: listening == ListenTarget(action: a, slot: triggers.count), tint: tint.color),
                             target: ListenTarget(action: a, slot: triggers.count), action: a)
                    .help(L("Ajouter une seconde touche"))
            }
        }
    }

    @ViewBuilder
    private func groupKeycaps(_ spot: BindingSpot, clicks: Bool) -> some View {
        let clickActions: Set<PSAction> = [.l3, .r3]
        ForEach(spot.actions.filter { clickActions.contains($0) == clicks }) { a in
            let t = profile.triggers(for: a).first
            keycapButton(Keycap(text: t?.compactName ?? "—", prefix: BindingSpot.groupGlyph(a, model: model), empty: t == nil,
                                listening: listening == ListenTarget(action: a, slot: 0), lit: pressed.contains(a), tint: tint.color),
                         target: ListenTarget(action: a, slot: 0), action: a)
                .help(t.map { "\(a.label) : \($0.displayName)" } ?? a.label)
        }
    }

    private func keycapButton(_ cap: Keycap, target: ListenTarget, action: PSAction) -> some View {
        Button {
            onListen(target)
            showLink(spotID(for: action))
        } label: { cap }
            .buttonStyle(.plain)
            .contextMenu {
                Button(L("Changer la touche…")) { onListen(target) }
                Button(L("Retirer les touches"), role: .destructive) { onUnbind(action) }
                    .disabled(profile.triggers(for: action).isEmpty)
            }
    }
}

/// A path placed with an affine transform (the controller's scale and floating offset).
/// Click zones per controller and command, built once (unions of outlines are costly to recompute).
@MainActor
enum HitZoneCache {
    private static var cache: [String: Path?] = [:]

    static func zone(model: ControllerModel, spot: BindingSpot, build: () -> Path?) -> Path? {
        let key = model.rawValue + "/" + spot.id
        if let hit = cache[key] { return hit }
        let path = build()
        cache[key] = .some(path)
        return path
    }
}

struct TransformedShape: Shape {
    let path: Path
    let transform: CGAffineTransform
    func path(in rect: CGRect) -> Path { path.applying(transform) }
}

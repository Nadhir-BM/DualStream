import SwiftUI
import WidgetKit

/// Drawing of the six widgets of `WidgetBoard`.
struct WidgetBoardView: View {
    let board: WidgetBoard?
    let pictures: [String: CGImage]
    var now = Date()
    /// Tests only: the size normally given by the system.
    var forcedFamily: WidgetFamily?
    @Environment(\.widgetFamily) private var systemFamily
    /// On the desktop, macOS may draw widgets in one colour: only how see-through things are counts then.
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var family: WidgetFamily { forcedFamily ?? systemFamily }
    private var isColored: Bool { renderingMode == .fullColor }
    private let soft = Color.white.opacity(0.7)

    var body: some View {
        Group {
            if let board, board.message == nil {
                switch board.kind {
                case .games: games(board)
                case .trophies: trophies(board)
                case .friends: friends(board)
                case .captures: captures(board)
                case .consoles: consoles(board)
                case .pad: pad(board)
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if let title = board?.title, !title.isEmpty { Text(verbatim: title).font(.system(size: 14, weight: .semibold)) }
                    Group {
                        if let message = board?.message { Text(verbatim: message) } else { Text("Ouvrez DualStream pour remplir ce widget.") }
                    }
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        // A small widget is a single button for the system.
        .widgetURL(family == .systemSmall ? board?.items.first?.link : nil)
    }

    // MARK: Recent games

    private func games(_ b: WidgetBoard) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: b.title).font(.system(size: 13, weight: .semibold))
            HStack(alignment: .top, spacing: 10) {
                ForEach(0..<4, id: \.self) { i in
                    if i < b.items.count {
                        link(b.items[i].link) {
                            VStack(alignment: .leading, spacing: 2) {
                                tile(b.items[i], symbol: "gamecontroller.fill").aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 10))
                                    .padding(.bottom, 3)
                                Text(verbatim: b.items[i].text).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                Text(verbatim: detail(b.items[i], b)).font(.system(size: 10)).foregroundStyle(soft).lineLimit(1).minimumScaleFactor(0.8)
                            }
                        }
                    } else {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Trophies

    private func trophies(_ b: WidgetBoard) -> some View {
        let isSmall = family == .systemSmall
        return HStack(spacing: 18) {
            VStack(spacing: 7) {
                ring(b.percent ?? 0, color: Color(red: 0.98, green: 0.78, blue: 0.46)) {
                    Text(verbatim: "\(b.percent ?? 0) %").font(.system(size: isSmall ? 18 : 21, weight: .semibold))
                }
                if isSmall { Text(verbatim: b.items.first?.text ?? "").font(.system(size: 12, weight: .medium)).lineLimit(1) }
            }
            .frame(width: isSmall ? nil : 112)
            if !isSmall {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: b.items.first?.text ?? "").font(.system(size: 15, weight: .semibold)).lineLimit(2).minimumScaleFactor(0.85)
                    HStack(spacing: 11) {
                        ForEach(Array(zip(b.trophies, Self.metals).enumerated()), id: \.offset) { _, one in
                            HStack(spacing: 3) {
                                Image(systemName: "trophy.fill").font(.system(size: 11)).foregroundStyle(one.1)
                                Text(verbatim: "\(one.0)").font(.system(size: 12, weight: .medium))
                            }
                        }
                    }
                    if let name = b.items.first?.detail {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: b.caption ?? "").font(.system(size: 11)).foregroundStyle(soft)
                            Text(verbatim: name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(isSmall ? 14 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetURL(b.items.first?.link)
    }

    private static let metals = [Color(red: 0.71, green: 0.83, blue: 0.96), Color(red: 0.98, green: 0.78, blue: 0.46), Color(white: 0.82), Color(red: 0.94, green: 0.6, blue: 0.48)]

    // MARK: Friends

    private func friends(_ b: WidgetBoard) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: b.title).font(.system(size: 13, weight: .semibold))
            ForEach(Array(b.items.prefix(family == .systemLarge ? 8 : 3).enumerated()), id: \.offset) { _, f in
                link(f.link) {
                    HStack(spacing: 9) {
                        Group {
                            if let image = f.image.flatMap({ pictures[$0] }) { picture(image).scaledToFill() } else {
                                Color.white.opacity(0.18).overlay { Text(verbatim: String(f.text.prefix(1))).font(.system(size: 12, weight: .semibold)) }
                            }
                        }
                        .frame(width: 28, height: 28).clipShape(Circle())
                        Text(verbatim: f.text).font(.system(size: 13, weight: .medium)).lineLimit(1).layoutPriority(1)
                        Spacer(minLength: 6)
                        Text(verbatim: f.detail ?? "").font(.system(size: 12)).foregroundStyle(soft).lineLimit(1)
                        Image(systemName: "bubble.left.fill").font(.system(size: 11)).foregroundStyle(soft)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Captures

    private func captures(_ b: WidgetBoard) -> some View {
        GeometryReader { area in
            let gap: CGFloat = 3, w = area.size.width, h = area.size.height
            let spots = Self.mosaic(count: family == .systemSmall ? 1 : min(4, b.items.count), isTall: family == .systemLarge)
            ZStack(alignment: .topLeading) {
                ForEach(Array(spots.enumerated()), id: \.offset) { i, r in
                    link(b.items[i].link) {
                        tile(b.items[i], symbol: "photo", isShaded: i == 0)
                            .overlay { if b.items[i].isVideo { Image(systemName: "play.circle.fill").font(.system(size: i == 0 ? 30 : 21)).shadow(radius: 3) } }
                            .overlay(alignment: .bottomLeading) {
                                if i == 0 {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: b.items[0].text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                        Text(verbatim: detail(b.items[0], b)).font(.system(size: 11)).opacity(0.85).lineLimit(1)
                                    }
                                    .padding(12)
                                }
                            }
                    }
                    .frame(width: max(0, r.width * w - (r.maxX < 0.99 ? gap : 0)), height: max(0, r.height * h - (r.maxY < 0.99 ? gap : 0))).clipped()
                    .offset(x: r.minX * w, y: r.minY * h)
                }
            }
        }
    }

    /// Places of the captures, the newest first and largest. No hole, whatever their number.
    static func mosaic(count: Int, isTall: Bool) -> [CGRect] {
        guard count > 1 else { return count == 1 ? [CGRect(x: 0, y: 0, width: 1, height: 1)] : [] }
        let main: CGFloat = isTall ? 0.62 : 0.56, rest = 1 - main
        let first = isTall ? CGRect(x: 0, y: 0, width: 1, height: main) : CGRect(x: 0, y: 0, width: main, height: 1)
        if isTall {
            let n = CGFloat(count - 1)
            return [first] + (0..<count - 1).map { CGRect(x: CGFloat($0) / n, y: main, width: 1 / n, height: rest) }
        }
        switch count {
        case 2: return [first, CGRect(x: main, y: 0, width: rest, height: 1)]
        case 3: return [first] + (0..<2).map { CGRect(x: main, y: CGFloat($0) / 2, width: rest, height: 0.5) }
        default: return [first, CGRect(x: main, y: 0, width: rest, height: 0.5)] + (0..<2).map { CGRect(x: main + CGFloat($0) * rest / 2, y: 0.5, width: rest / 2, height: 0.5) }
        }
    }

    // MARK: Consoles

    private func consoles(_ b: WidgetBoard) -> some View {
        let shown = Array(b.items.prefix(family == .systemLarge ? 6 : 3)), isTight = family == .systemMedium && shown.count > 2
        return VStack(spacing: isTight ? 5 : 8) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, c in
                HStack(spacing: 10) {
                    Circle().fill(c.power == .on ? Color.green : (c.power == .standby ? .orange : .gray)).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: c.text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text(verbatim: c.detail ?? "").font(.system(size: 11)).foregroundStyle(soft).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let to = c.secondLink, let words = c.secondAction { link(to) { pill(words, isMain: false) } }
                    if let to = c.link, let words = c.action { link(to) { pill(words, isMain: true) } }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: isTight ? 40 : 52, maxHeight: isTight ? 40 : 58)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: family == .systemLarge ? .top : .center)
    }

    private func pill(_ words: String, isMain: Bool) -> some View {
        Text(verbatim: words).font(.system(size: 12, weight: .semibold)).fixedSize()
            .foregroundStyle(isMain && isColored ? Color.black : .white)
            .padding(.horizontal, 11).frame(height: 25)
            .background(Color.white.opacity(isMain && isColored ? 1 : (isMain ? 0.3 : 0.17)), in: Capsule())
    }

    // MARK: Controller

    private func pad(_ b: WidgetBoard) -> some View {
        let percent = b.percent ?? 0
        return VStack(spacing: 5) {
            ring(percent, color: b.isCharging || percent > 20 ? Color(red: 0.37, green: 0.82, blue: 0.41) : .red) {
                VStack(spacing: 3) {
                    Image(systemName: "gamecontroller.fill").font(.system(size: 22))
                    if b.isCharging { Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(.green) }
                }
            }
            Text(verbatim: "\(percent) %").font(.system(size: 16, weight: .semibold))
            Text(verbatim: b.items.first?.detail ?? b.items.first?.text ?? "").font(.system(size: 11)).foregroundStyle(soft).lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Shared

    private func ring<C: View>(_ percent: Int, color: Color, @ViewBuilder _ content: () -> C) -> some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.17), lineWidth: 8)
            Circle().trim(from: 0, to: CGFloat(min(max(percent, 0), 100)) / 100).stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round)).rotationEffect(.degrees(-90))
            content()
        }
        .padding(4).aspectRatio(1, contentMode: .fit).frame(maxHeight: 112)
    }

    private func detail(_ item: WidgetBoard.Item, _ b: WidgetBoard) -> String { item.detail ?? item.date.map { b.when($0, now: now) } ?? "" }

    @ViewBuilder private func link<C: View>(_ url: URL?, @ViewBuilder _ content: () -> C) -> some View {
        if let url, family != .systemSmall { Link(destination: url, label: content) } else { content() }
    }

    private func tile(_ item: WidgetBoard.Item, symbol: String, isShaded: Bool = false) -> some View {
        Color.white.opacity(0.12).overlay {
            if let image = item.image.flatMap({ pictures[$0] }), let drawn = isShaded ? LastGameView.shaded(image) : image {
                picture(drawn).scaledToFill()
            } else {
                Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(soft)
            }
        }
        .clipped()
    }

    @ViewBuilder private func picture(_ image: CGImage) -> some View {
        let base = Image(decorative: image, scale: 1).resizable()
        if #available(macOS 15.0, *) { base.widgetAccentedRenderingMode(.fullColor) } else { base }
    }
}

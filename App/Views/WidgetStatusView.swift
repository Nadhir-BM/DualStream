import SwiftUI
import WidgetKit

/// Content of the desktop widget. Compiled into the widget, and into the app for its tests.
struct StatusView: View {
    let snapshot: WidgetSnapshot?
    /// Tests only: the size normally given by the system.
    var forcedFamily: WidgetFamily?
    @Environment(\.widgetFamily) private var systemFamily

    private var isSmall: Bool { (forcedFamily ?? systemFamily) == .systemSmall }

    var body: some View {
        Group {
            if let snapshot {
                if isSmall { small(snapshot) } else { medium(snapshot) }
            } else {
                Text("Ouvrez DualStream pour remplir ce widget.").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func small(_ s: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let console = s.main {
                Text(verbatim: console.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                state(console, closed: s.closedText)
                Spacer(minLength: 4)
                if let game = console.game, s.closedText == nil {
                    Text(verbatim: game).font(.system(size: 17, weight: .bold)).lineLimit(3).minimumScaleFactor(0.7)
                } else if let title = s.friendsTitle {
                    Text(verbatim: title).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(2)
                }
            } else {
                Text(verbatim: s.emptyText).font(.system(size: 14))
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func medium(_ s: WidgetSnapshot) -> some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 9) {
                if s.consoles.isEmpty { Text(verbatim: s.emptyText).font(.system(size: 14)) }
                ForEach(Array(s.consoles.prefix(3).enumerated()), id: \.offset) { _, console in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: console.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        state(console, closed: s.closedText, showsGame: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let title = s.friendsTitle {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    ForEach(Array(s.friends.prefix(4).enumerated()), id: \.offset) { _, friend in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: friend.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            if let game = friend.game { Text(verbatim: game).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func state(_ console: WidgetSnapshot.Console, closed: String?, showsGame: Bool = false) -> some View {
        let color: Color = closed != nil ? .gray : (console.power == .on ? .green : (console.power == .standby ? .orange : .gray))
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: closed ?? (showsGame ? console.game : nil) ?? console.status)
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
        }
    }
}

/// The game played last: its cover, and a button that starts the console.
struct LastGameView: View {
    let snapshot: LastGameSnapshot?
    let cover: CGImage?
    var now = Date()
    /// Tests only: the size normally given by the system.
    var forcedFamily: WidgetFamily?
    @Environment(\.widgetFamily) private var systemFamily
    /// On the desktop, macOS may draw widgets in one colour: only how see-through things are counts then.
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var family: WidgetFamily { forcedFamily ?? systemFamily }

    var body: some View {
        Group {
            if let snapshot, let name = snapshot.name {
                if family == .systemMedium { medium(snapshot, name) } else { poster(snapshot, name) }
            } else {
                Group {
                    if let message = snapshot?.message { Text(verbatim: message) } else { Text("Ouvrez DualStream pour remplir ce widget.") }
                }
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        // The small one is a single button for the system.
        .widgetURL(family == .systemSmall && snapshot?.name != nil ? LastGameSnapshot.playLink : nil)
    }

    /// Small and large: the cover fills everything.
    private func poster(_ s: LastGameSnapshot, _ name: String) -> some View {
        let isSmall = family == .systemSmall
        return VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            Text(verbatim: name).font(.system(size: isSmall ? 15 : 22, weight: .bold)).lineLimit(2).minimumScaleFactor(0.8)
            if !isSmall { details(s, size: 13).padding(.top, 3) }
            HStack(spacing: 10) {
                if isSmall { button(s) } else { Link(destination: LastGameSnapshot.playLink) { button(s) } }
                Spacer(minLength: 0)
                if !isSmall { console(s) }
            }
            .padding(.top, isSmall ? 7 : 12)
        }
        .padding(isSmall ? 13 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background {
            // The shade is part of the picture: drawn as a view, it would turn white when macOS uses one colour.
            if let cover, let shaded = Self.shaded(cover) { picture(shaded).scaledToFill() }
        }
        .clipped()
    }

    private func medium(_ s: LastGameSnapshot, _ name: String) -> some View {
        HStack(spacing: 14) {
            if let cover { Color.clear.aspectRatio(1, contentMode: .fit).overlay { picture(cover).scaledToFill() }.clipShape(RoundedRectangle(cornerRadius: 12)) }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.system(size: 16, weight: .bold)).lineLimit(2).minimumScaleFactor(0.8)
                details(s, size: 12)
                console(s)
                Spacer(minLength: 0)
                Link(destination: LastGameSnapshot.playLink) { button(s) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func details(_ s: LastGameSnapshot, size: CGFloat) -> some View {
        Text(verbatim: [s.when(now: now), s.playTime].compactMap { $0 }.joined(separator: " • "))
            .font(.system(size: size)).foregroundStyle(.white.opacity(0.8)).lineLimit(1).minimumScaleFactor(0.8)
    }

    @ViewBuilder private func console(_ s: LastGameSnapshot) -> some View {
        if let text = s.console {
            HStack(spacing: 6) {
                Circle().fill(s.power == .on ? Color.green : (s.power == .standby ? .orange : .gray)).frame(width: 7, height: 7)
                Text(verbatim: text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
            }
        }
    }

    private func button(_ s: LastGameSnapshot) -> some View {
        let isColored = renderingMode == .fullColor
        return HStack(spacing: 5) {
            Image(systemName: "play.fill").font(.system(size: 9))
            Text(verbatim: s.playText).font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(isColored ? Color.black : .white)
        .padding(.horizontal, 13).frame(height: 27)
        .background(Color.white.opacity(isColored ? 1 : 0.25), in: Capsule())
    }

    @ViewBuilder private func picture(_ image: CGImage) -> some View {
        let base = Image(decorative: image, scale: 1).resizable()
        if #available(macOS 15.0, *) { base.widgetAccentedRenderingMode(.fullColor) } else { base }
    }

    /// The cover, darker towards the bottom where the words are.
    static func shaded(_ cover: CGImage) -> CGImage? {
        let w = cover.width, h = cover.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let shade = CGGradient(colorsSpace: space, colors: [0.94, 0.8, 0.45, 0.12, 0].map { CGColor(srgbRed: 0.03, green: 0.035, blue: 0.07, alpha: $0) } as CFArray, locations: [0, 0.32, 0.52, 0.72, 0.92])
        else { return nil }
        c.draw(cover, in: CGRect(x: 0, y: 0, width: w, height: h))
        c.drawLinearGradient(shade, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        return c.makeImage()
    }
}

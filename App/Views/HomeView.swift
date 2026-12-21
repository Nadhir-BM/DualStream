import SwiftUI
import DualStreamKit

/// Top-right menu: the pages, and the chat panel that opens over them.
enum MainTab: String, CaseIterable, Identifiable {
    case consoles = "Consoles", chat = "Chat", controller = "Manette", settings = "Réglages"
    var id: String { rawValue }
}

/// What the home page shows, apart from the views so that it can be tested.
enum HomeLogic {
    static func isLastPlayed(_ card: ConsoleCardModel, lastMAC: Data?) -> Bool {
        guard let lastMAC else { return false }
        return card.pairedConsole?.serverMAC == lastMAC || card.macAddress == lastMAC
    }

    /// Console started by "Jouer": the one the user clicked, else the last one played, else one ready to play.
    static func target(in cards: [ConsoleCardModel], selectedID: String?, lastMAC: Data?,
                       canPlay: (ConsoleCardModel) -> Bool) -> ConsoleCardModel? {
        cards.first { $0.id == selectedID }
            ?? cards.first { isLastPlayed($0, lastMAC: lastMAC) }
            ?? cards.first { canPlay($0) && $0.state == .ready }
            ?? cards.first(where: canPlay)
            ?? cards.first
    }

    static func game(on card: ConsoleCardModel?) -> String? {
        card?.runningAppTitle.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func kicker(for card: ConsoleCardModel?) -> String {
        guard let card else { return L("Recherche de consoles…") }
        if game(on: card) != nil { return L("En cours sur %@", card.title) }
        switch card.state {
        case .ready: return L("Prête sur %@", card.title)
        case .standby: return L("En veille sur %@", card.title)
        case .unknown: return L("À distance sur %@", card.title)
        }
    }

    static func status(of card: ConsoleCardModel) -> String {
        let place = card.isAvailableOnLAN ? "LAN" : (card.isCloudLinked ? "PSN" : nil)
        switch card.state {
        case .ready: return [L("Prête"), place].compactMap { $0 }.joined(separator: " • ")
        case .standby: return L("En veille")
        case .unknown: return card.isPaired || card.isCloudLinked ? [L("Hors du réseau"), place].compactMap { $0 }.joined(separator: " • ") : L("À associer")
        }
    }

    /// Consoles and friends share the bottom row: friends keep their place unless they would leave
    /// the consoles less than half of it.
    static func consolesWidth(total: CGFloat, consoles: CGFloat, friends: CGFloat, gap: CGFloat) -> CGFloat {
        min(consoles, max(total - friends - gap, total * 0.5))
    }
}

/// Top line: the pages, at the right of the window buttons.
struct MainHeader: View {
    @Binding var tab: MainTab
    @Binding var chatOpen: Bool
    @ObservedObject var social: SocialStore
    var hasUpdate = false
    @Namespace private var pillSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            Spacer()
            ForEach(MainTab.allCases) { pill($0) }
        }
        // One white capsule for the page shown; it slides from button to button.
        .background {
            Capsule(style: .circular).fill(Color.white).matchedGeometryEffect(id: tab, in: pillSpace, isSource: false)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.82), value: tab)
        .animation(.easeOut(duration: 0.2), value: chatOpen)
        .padding(.top, 18)
        .padding(.trailing, 24)
        .frame(height: 66, alignment: .top)
        // One refresh for the whole window: friends, chats and the unread count.
        .task(id: social.isSignedIn) {
            while social.isSignedIn, !Task.isCancelled {
                await social.refresh()
                try? await Task.sleep(nanoseconds: 45_000_000_000)
            }
        }
    }

    private func pill(_ item: MainTab) -> some View {
        let selected = item == .chat ? chatOpen : tab == item
        let unread = item == .chat ? social.chats.filter(\.hasUnread).count : 0
        return Button { if item == .chat { chatOpen.toggle() } else { tab = item; chatOpen = false } } label: {
            HStack(spacing: 5) {
                // Turns black exactly where the white capsule passes under it.
                Text(L(item.rawValue)).blendMode(.difference)
                if unread > 0 {
                    Text("\(unread)").opacity(0.6).accessibilityLabel(L("%d non lus", unread))
                }
                if item == .settings && hasUpdate {
                    Circle().fill(Color.appAccent).frame(width: 7, height: 7)
                        .accessibilityLabel(L("Mise à jour disponible"))
                }
            }
            .font(.system(size: 15.5, weight: .medium))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 17)
            .frame(height: 40)
            // Translucent = the chat panel open over the page.
            .background(Capsule(style: .circular).fill(Color.white.opacity(item == .chat && selected ? 0.2 : 0)))
            .matchedGeometryEffect(id: item, in: pillSpace)
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct HomeView: View {
    let cards: [ConsoleCardModel]
    let target: ConsoleCardModel?
    /// Stream settings that will really be used, e.g. "1080p 60 FPS • MetalFX • 120 Hz".
    let specs: String
    let playTitle: String
    let playDisabled: Bool
    var notice: String?
    @ObservedObject var social: SocialStore
    var onPlay: () -> Void = {}
    var onSelect: (ConsoleCardModel) -> Void = { _ in }
    var onFriend: (DSPSNFriend) -> Void = { _ in }
    var onSignIn: () -> Void = {}
    var onDismissNotice: () -> Void = {}
    var consoleMenu: (ConsoleCardModel) -> AnyView = { _ in AnyView(EmptyView()) }
    var addMenu: AnyView = AnyView(EmptyView())

    static let cardWidth: CGFloat = 240, friendWidth: CGFloat = 100, gap: CGFloat = 18, addWidth: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 16)
            hero
            Spacer(minLength: 16)
            if let notice { noticeRow(notice).padding(.bottom, 18) }
            bottomRow.frame(height: 108)
        }
        .padding(.leading, 57)
        .padding(.trailing, 20)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .foregroundStyle(.white)
    }

    // MARK: Game and Play

    /// On the left, halfway up.
    private var hero: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(HomeLogic.kicker(for: target)).font(.system(size: 17))
            Text(verbatim: HomeLogic.game(on: target) ?? "DualStream")
                .font(.system(size: 72, weight: .bold))
                .tracking(-1.5)
                .lineLimit(2)
                .minimumScaleFactor(0.45)
                .frame(maxWidth: 720, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            Text(specs).font(.system(size: 16.5)).foregroundStyle(Color.white.opacity(0.7)).padding(.top, 8)
            Button(action: onPlay) {
                Text(playTitle)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 43)
                    .frame(minWidth: 142, minHeight: 58)
                    .background(.white, in: Capsule(style: .circular))
                    .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(PressableStyle())
            .disabled(playDisabled)
            .opacity(playDisabled ? 0.45 : 1)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 28)
        }
    }

    private func noticeRow(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).lineLimit(3).textSelection(.enabled)
            Button(action: onDismissNotice) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Fermer"))
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.5)))
        .frame(maxWidth: 720, alignment: .leading)
    }

    // MARK: Consoles and friends

    private var online: [DSPSNFriend] { social.friends.filter(\.isOnline) }

    private var bottomRow: some View {
        GeometryReader { proxy in
            let consoles = CGFloat(cards.count) * (Self.cardWidth + 16) + Self.addWidth
            let friends = online.isEmpty ? 230 : CGFloat(online.count) * Self.friendWidth
            let left = HomeLogic.consolesWidth(total: proxy.size.width, consoles: consoles, friends: friends, gap: Self.gap)
            HStack(alignment: .center, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(cards) { consoleCard($0) }
                        addButton
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(width: left)
                .mask { FadedEnd(active: left < consoles) }
                Spacer(minLength: Self.gap)
                let right = max(proxy.size.width - left - Self.gap, 0)
                friendsRow.frame(width: min(friends, right), alignment: .trailing)
                    .mask { FadedEnd(active: !online.isEmpty && right < friends) }
            }
        }
    }

    private func consoleCard(_ card: ConsoleCardModel) -> some View {
        let selected = card.id == target?.id
        return Button { onSelect(card) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(card.title).font(.system(size: 16.5, weight: .semibold)).lineLimit(1)
                HStack(spacing: 8) {
                    Circle().fill(color(card.state)).frame(width: 10, height: 10)
                    Text(HomeLogic.status(of: card)).font(.system(size: 15)).foregroundStyle(Color.white.opacity(0.6)).lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .frame(width: Self.cardWidth, height: 80, alignment: .leading)
            .background(Color(red: 0.13, green: 0.14, blue: 0.19).opacity(0.72), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.white.opacity(selected ? 1 : 0.14), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 13))
        }
        .buttonStyle(.plain)
        .contextMenu { consoleMenu(card) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var addButton: some View {
        Menu { addMenu } label: {
            Image(systemName: "plus").font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: Self.addWidth, height: Self.addWidth)
        .background(Color.white.opacity(0.08), in: Circle())
        .help(L("Ajouter ou gérer les consoles"))
        .accessibilityLabel(L("Ajouter ou gérer les consoles"))
    }

    private func color(_ state: DSConsolePowerState) -> Color {
        switch state {
        case .ready: return Color(red: 0.2, green: 0.75, blue: 0.4)
        case .standby: return Color(red: 0.95, green: 0.65, blue: 0.3)
        case .unknown: return .gray
        }
    }

    @ViewBuilder private var friendsRow: some View {
        if !social.isSignedIn {
            Button(action: onSignIn) {
                Label("Voir mes amis connectés", systemImage: "person.2.fill")
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(Color.white.opacity(0.1), in: Capsule(style: .circular))
                    .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
        } else if online.isEmpty {
            Text(friendsMessage).font(.callout).foregroundStyle(Color.white.opacity(0.6)).multilineTextAlignment(.trailing).lineLimit(3)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) { ForEach(online) { friendTile($0) } }
            }
        }
    }

    private var friendsMessage: String {
        if let error = social.friendsError { return error }
        return social.friends.isEmpty && social.isRefreshing ? L("Chargement des amis…") : L("Aucun ami connecté.")
    }

    private func friendTile(_ f: DSPSNFriend) -> some View {
        Button { onFriend(f) } label: {
            VStack(spacing: 9) {
                SocialAvatar(name: f.onlineID, url: f.avatarURL, size: 58)
                    .padding(4)
                    .overlay(Circle().strokeBorder(SocialAvatar.color(for: f.onlineID, brightness: 0.85), lineWidth: 2.5))
                    .overlay(alignment: .bottomTrailing) {
                        Circle().fill(Color(red: 0.2, green: 0.75, blue: 0.4)).frame(width: 14, height: 14)
                            .overlay(Circle().stroke(Color(red: 0.04, green: 0.05, blue: 0.09), lineWidth: 2))
                    }
                    .overlay(alignment: .topTrailing) {
                        // In a game right now.
                        if f.game != nil {
                            Image(systemName: "gamecontroller.fill").font(.system(size: 10))
                                .frame(width: 24, height: 24)
                                .background(Color(red: 0.2, green: 0.22, blue: 0.29), in: Circle())
                                .offset(x: 5, y: -4)
                        }
                    }
                Text(f.onlineID).font(.system(size: 14.5)).lineLimit(1).truncationMode(.tail)
            }
            .padding(.top, 6)
            .frame(width: Self.friendWidth - 6)
            .frame(width: Self.friendWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(f.game.map { L("Joue à %@", $0) } ?? L("En ligne"))
        .accessibilityLabel(f.onlineID + ", " + (f.game.map { L("Joue à %@", $0) } ?? L("En ligne")))
    }
}

/// Fades the right end of a row that scrolls, so a cut item reads as "more this way".
private struct FadedEnd: View {
    let active: Bool
    var body: some View {
        HStack(spacing: 0) {
            Color.black
            LinearGradient(colors: [.black, active ? .clear : .black], startPoint: .leading, endPoint: .trailing).frame(width: 34)
        }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Colours of the backdrop, taken from the app icon chosen in Langue & Style.
struct BackdropPalette {
    let sky: [Color]
    let glow: Color
    let fan: [Color]
    let ribbon: [Color]
    let edge: Color

    init(_ style: AppIconStyle) {
        /// Main hue, hue at the far right of the ribbons, and a brightness correction: amber and
        /// green look lighter than violet at equal values.
        let hue: Double, far: Double, light: Double
        switch style {
        case .violet:
            sky = [Color(red: 0.012, green: 0.02, blue: 0.04), Color(red: 0.035, green: 0.05, blue: 0.095), Color(red: 0.015, green: 0.025, blue: 0.055)]
            glow = Color(red: 0.36, green: 0.24, blue: 0.5)
            fan = [Color(red: 0.55, green: 0.42, blue: 0.75), Color(red: 0.52, green: 0.38, blue: 0.68)]
            ribbon = [Color(red: 0.4, green: 0.45, blue: 0.6), Color(red: 0.42, green: 0.42, blue: 0.6), Color(red: 0.55, green: 0.33, blue: 0.65)]
            edge = Color(red: 0.74, green: 0.68, blue: 0.9)
            return
        case .red: (hue, far, light) = (0.985, 0.955, 1)
        case .green: (hue, far, light) = (0.41, 0.45, 0.82)
        case .blue: (hue, far, light) = (0.585, 0.62, 1)
        case .amber: (hue, far, light) = (0.095, 0.06, 0.88)
        }
        func tone(_ h: Double, _ saturation: Double, _ brightness: Double) -> Color {
            Color(hue: h, saturation: saturation, brightness: brightness * light)
        }
        sky = [tone(hue, 0.6, 0.035), tone(hue, 0.55, 0.085), tone(hue, 0.6, 0.05)]
        glow = tone(hue, 0.68, 0.5)
        fan = [tone(hue, 0.55, 0.75), tone(hue, 0.6, 0.7)]
        ribbon = [tone(hue, 0.35, 0.58), tone(hue, 0.42, 0.6), tone(far, 0.65, 0.66)]
        edge = tone(hue, 0.3, 0.92)
    }
}

/// Dark night with soft ribbons, behind every page.
struct HomeBackdrop: View {
    /// The ribbons take the colour of the app icon.
    var style = AppIconStyle.defaultStyle
    /// Pages full of text get fainter ribbons.
    var strength = 1.0

    /// False while a game is running: nothing is drawn for a window nobody looks at.
    var moves = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = true

    var body: some View {
        ZStack {
            ZStack {
                sky
                Group {
                    glow
                    // The waves are slow enough for 30 images a second.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moves || reduceMotion || !isVisible)) { timeline in
                        ribbons(at: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                    }
                }
                .opacity(strength)
                .animation(.easeInOut(duration: 0.4), value: strength)
            }
            // A new colour fades over the previous one; both show the waves at the same place.
            .id(style)
            .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.6), value: style)
        .background(WindowVisibilityReader(isVisible: $isVisible))
        .accessibilityHidden(true)
    }

    private var palette: BackdropPalette { BackdropPalette(style) }

    private var sky: some View {
        LinearGradient(colors: palette.sky,
                       startPoint: .topLeading, endPoint: UnitPoint(x: 0.75, y: 1))
    }

    private var glow: some View {
        GeometryReader { geo in
            RadialGradient(colors: [palette.glow.opacity(0.38), .clear],
                           center: UnitPoint(x: 0.93, y: 0.52), startRadius: 0, endRadius: geo.size.width * 0.5)
        }
    }

    /// Vertical shift of a point, as a share of the height. Every ribbon goes through the same
    /// swell, so shared edges stay joined; the part that depends on `y` makes them breathe.
    static func swell(x: Double, y: Double, time: Double) -> Double {
        0.024 * sin(2 * .pi * 0.8 * x - 0.32 * time + 3 * y) + 0.011 * sin(2 * .pi * 1.7 * x + 0.21 * time + 7 * y)
    }

    /// The path cut into short lines, each point moved by the swell.
    static func flow(_ path: Path, size: CGSize, time: Double) -> Path {
        var out = Path(), last = CGPoint.zero
        func moved(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x, y: p.y + swell(x: p.x / max(size.width, 1), y: p.y / max(size.height, 1), time: time) * size.height)
        }
        path.forEach { element in
            switch element {
            case .move(let to): out.move(to: moved(to)); last = to
            case .line(let to): out.addLine(to: moved(to)); last = to
            case .quadCurve(let to, _): out.addLine(to: moved(to)); last = to // none here
            case .curve(let to, let c1, let c2):
                for i in 1...40 {
                    let t = Double(i) / 40, u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    out.addLine(to: moved(CGPoint(x: a * last.x + b * c1.x + c * c2.x + d * to.x, y: a * last.y + b * c1.y + c * c2.y + d * to.y)))
                }
                last = to
            case .closeSubpath: out.closeSubpath()
            }
        }
        return out
    }

    private func ribbons(at time: Double) -> some View {
        let palette = palette
        return Canvas { context, size in
            func flow(_ path: Path) -> Path { Self.flow(path, size: size, time: time) }
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }

            // Upper ribbon: from the left, down to a trough, then up to the right edge.
            let upper: (inout Path) -> Void = { p in
                p.addCurve(to: at(0.6, 0.61), control1: at(0.2, 0.4), control2: at(0.36, 0.61))
                p.addCurve(to: at(1, 0.305), control1: at(0.78, 0.61), control2: at(0.9, 0.45))
            }
            let middle: (inout Path) -> Void = { p in
                p.addCurve(to: at(0.6, 0.61), control1: at(0.2, 0.4), control2: at(0.36, 0.61))
                p.addCurve(to: at(1, 0.5), control1: at(0.76, 0.61), control2: at(0.88, 0.555))
            }
            var fan = Path()
            fan.move(to: at(0.6, 0.61))
            fan.addCurve(to: at(1, 0.305), control1: at(0.78, 0.61), control2: at(0.9, 0.45))
            fan.addLine(to: at(1, 0.5))
            fan.addCurve(to: at(0.6, 0.61), control1: at(0.88, 0.555), control2: at(0.76, 0.61))
            context.fill(flow(fan), with: .linearGradient(
                Gradient(colors: [palette.fan[0].opacity(0.05), palette.fan[1].opacity(0.36)]),
                startPoint: at(0.6, 0.6), endPoint: at(1, 0.4)))

            var body = Path()
            body.move(to: at(0, 0.43))
            middle(&body)
            body.addLine(to: at(1, 0.665))
            body.addCurve(to: at(0.64, 0.75), control1: at(0.88, 0.65), control2: at(0.8, 0.75))
            body.addCurve(to: at(0, 0.43), control1: at(0.4, 0.75), control2: at(0.24, 0.42))
            context.fill(flow(body), with: .linearGradient(
                Gradient(colors: [palette.ribbon[0].opacity(0.05), palette.ribbon[1].opacity(0.24),
                                  palette.ribbon[2].opacity(0.36)]),
                startPoint: at(0.1, 0.45), endPoint: at(1, 0.62)))

            var low = Path()
            low.move(to: at(0, 0.643))
            low.addCurve(to: at(0.83, 0.835), control1: at(0.3, 0.53), control2: at(0.52, 0.84))
            var lowBody = low
            lowBody.addCurve(to: at(0, 0.8), control1: at(0.5, 0.93), control2: at(0.25, 0.7))
            lowBody.closeSubpath()
            context.fill(flow(lowBody), with: .linearGradient(
                Gradient(colors: [palette.ribbon[0].opacity(0.10), .clear]),
                startPoint: at(0.2, 0.6), endPoint: at(0.5, 0.86)))

            // Thin lit edges.
            func edge(_ start: CGPoint, _ curve: (inout Path) -> Void, _ from: Double, _ to: Double, width: CGFloat = 1.3, end: CGFloat = 1) {
                var p = Path(); p.move(to: start); curve(&p)
                let light = palette.edge
                context.stroke(flow(p), with: .linearGradient(
                    Gradient(colors: [light.opacity(from), light.opacity(max(from, to)), light.opacity(to)]),
                    startPoint: at(0, 0.5), endPoint: at(end, 0.5)), lineWidth: width)
            }
            edge(at(0, 0.43), upper, 0.08, 0.5)
            edge(at(0.6, 0.61), { $0.addCurve(to: at(1, 0.5), control1: at(0.76, 0.61), control2: at(0.88, 0.555)) }, 0.02, 0.3, width: 1)
            edge(at(0, 0.43), { p in
                p.addCurve(to: at(0.64, 0.75), control1: at(0.24, 0.42), control2: at(0.4, 0.75))
                p.addCurve(to: at(1, 0.665), control1: at(0.8, 0.75), control2: at(0.88, 0.65))
            }, 0.0, 0.3, width: 1)
            edge(at(0, 0.643), { $0.addCurve(to: at(0.83, 0.835), control1: at(0.3, 0.53), control2: at(0.52, 0.84)) }, 0.28, 0, end: 0.8)
        }
    }
}

/// Tells whether the window can be seen: the waves stop when it is closed, minimized or covered.
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    final class Probe: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var observer: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] note in
                self?.onChange((note.object as? NSWindow)?.occlusionState.contains(.visible) ?? false)
            }
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onChange = { isVisible = $0 }
        return probe
    }
    func updateNSView(_ view: Probe, context: Context) {}
}

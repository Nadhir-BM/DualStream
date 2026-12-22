import SwiftUI
import DualStreamKit

/// Console running a game, on the home page: the game's cover, with the account's figures when signed in.
struct GameConsoleCard: View {
    let console: String
    let game: RunningGame
    let stats: DSPSNGameStats?
    /// Picture sent with the account's current game.
    var accountImage: URL?
    let isSelected: Bool
    /// The page's own animation, so the card moves with its neighbours.
    var motion: Animation?
    /// False when the page comes back with a card already seen: it is there at once.
    var opensOnArrival = false
    var menu: AnyView
    let action: () -> Void

    static let size = CGSize(width: 400, height: 174)
    @State private var storeImage: URL?
    @State private var hasArrived = false
    /// A card that has just come starts small, like the console it replaces, then opens.
    private var isOpen: Bool { isSelected && (hasArrived || !opensOnArrival) }

    private var cover: URL? { (stats?.imageURL ?? accountImage).map(Self.sized) ?? storeImage }

    /// Size of the card: the full figures when it is the console chosen, else as small as the other consoles.
    static func size(expanded: Bool) -> CGSize { size(at: expanded ? 1 : 0) }
    static func size(at expansion: CGFloat) -> CGSize {
        CGSize(width: HomeView.cardWidth + (size.width - HomeView.cardWidth) * expansion, height: 80 + (size.height - 80) * expansion)
    }

    var body: some View {
        Button(action: action) {
            GameCardFace(console: console, name: game.name, stats: stats, cover: cover, expansion: isOpen ? 1 : 0)
                // Said again inside the button: when the mouse button is released, the system redraws the label
                // without the page's animation, and the card clicked jumped to its new size.
                .animation(motion, value: isOpen)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            // Always there, only transparent on a small card: it stays in its corner while the card moves.
            Menu { menu } label: {
                Image(systemName: "gearshape.fill").font(.system(size: 15)).foregroundStyle(.white)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            // Drawn as is: the borderless style takes the app's own colour.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(10)
            .modifier(FadesWithFigures(expansion: isOpen ? 1 : 0))
            .allowsHitTesting(isSelected)
            .accessibilityLabel(L("Options de la console"))
            .accessibilityHidden(!isSelected)
        }
        .onAppear { withAnimation(motion) { hasArrived = true } }
        .task(id: game.key) {
            storeImage = nil
            guard let id = game.titleID?.prefix(9),
                  let url = await PlayStationArtworkLookup.shared.artworkURL(titleID: String(id)), !Task.isCancelled else { return }
            storeImage = PlayStationArtworkLookup.thumbnail(url, width: 880)
        }
    }

    // MARK: Texts

    static func duration(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func ago(_ date: Date, now: Date = Date()) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: LocalizationTable.code)
        // The console's clock can be slightly ahead of the Mac's.
        return f.localizedString(for: min(date, now.addingTimeInterval(-1)), relativeTo: now)
    }

    static func name(_ grade: DSPSNTrophyGrade) -> String {
        switch grade {
        case .bronze: return L("Trophées de bronze")
        case .silver: return L("Trophées d'argent")
        case .gold: return L("Trophées d'or")
        case .platinum: return L("Trophées de platine")
        }
    }

    static func color(_ grade: DSPSNTrophyGrade) -> Color {
        switch grade {
        case .bronze: return Color(red: 0.85, green: 0.52, blue: 0.28)
        case .silver: return Color(red: 0.78, green: 0.8, blue: 0.84)
        case .gold: return Color(red: 1, green: 0.8, blue: 0.15)
        case .platinum: return Color(red: 0.6, green: 0.85, blue: 1)
        }
    }

    /// Sony's image server makes a smaller copy when asked.
    static func sized(_ url: URL) -> URL {
        guard url.host == "image.api.playstation.com", url.query == nil else { return url }
        return URL(string: url.absoluteString + "?w=880") ?? url
    }
}

/// What the card shows, drawn from one number: 0 = small, 1 = full. Every part is always there and its place
/// follows from that number, so nothing is added, removed, wrapped or resized on the way.
struct GameCardFace: View, Animatable {
    let console: String
    let name: String
    let stats: DSPSNGameStats?
    let cover: URL?
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    private func between(_ small: CGFloat, _ full: CGFloat) -> CGFloat { small + (full - small) * expansion }

    /// The full card's parts belong to the upper half of the change, the small card's own line to the lower half:
    /// they are never seen together. The parts come one after the other (`rank`) and leave in the reverse order.
    static func figuresOpacity(_ expansion: CGFloat, rank: Int = 0) -> Double {
        fade((expansion - 0.5 - 0.055 * CGFloat(rank)) / 0.22)
    }
    static let lastRank = 5
    /// Black over the cover: lighter while the card moves, so the picture shows before the texts come over it.
    static func veil(_ expansion: CGFloat) -> Double { 0.58 - 0.9 * Double(expansion * (1 - expansion)) }
    static func smallOpacity(_ expansion: CGFloat) -> Double { fade((0.5 - expansion) / 0.45) }

    private static func fade(_ part: CGFloat) -> Double {
        let t = min(max(part, 0), 1)
        return Double(t * t * (3 - 2 * t))
    }

    var body: some View {
        let size = GameConsoleCard.size(at: expansion), margin = between(20, 16)
        let shape = RoundedRectangle(cornerRadius: between(13, 16))
        ZStack(alignment: .topLeading) {
            GameCardCover(url: cover).equatable()
                // A little closer on a small card: the picture settles as the card opens.
                .scaleEffect(size.width / GameConsoleCard.size.width * between(1.12, 1))
                .frame(width: size.width, height: size.height)
            Color.black.opacity(Self.veil(expansion)).frame(width: size.width, height: size.height)
            // Room for the gear as long as it can be seen.
            title(width: size.width - margin - 16 - 28 * min(expansion / 0.5, 1))
                .offset(x: margin, y: between(17, 14))
            // The full card's content shrinks with the card's height, so its edge never cuts a word.
            ZStack(alignment: .topLeading) {
                if let stats { GameCardFigures(stats: stats, expansion: expansion).offset(x: 16).transition(.opacity) }
                status.padding(.trailing, 16).padding(.bottom, 18.5)
                    .frame(width: GameConsoleCard.size.width, height: GameConsoleCard.size.height, alignment: .bottomTrailing)
                    .modifier(Arrival(expansion: expansion, rank: Self.lastRank))
            }
            .scaleEffect(size.height / GameConsoleCard.size.height, anchor: .topLeading)
            .accessibilityHidden(expansion < 0.5)
            status.padding(.leading, 20).padding(.bottom, 17)
                .frame(width: size.width, height: size.height, alignment: .bottomLeading)
                .opacity(Self.smallOpacity(expansion))
                .accessibilityHidden(expansion >= 0.5)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(Double(between(0.14, 1))), lineWidth: between(1, 2)))
        .contentShape(shape)
        // Figures that arrive after the card do not pop in.
        .animation(.easeOut(duration: 0.3), value: stats == nil)
    }

    /// Laid out once at full width: a long name fades at the edge of a small card instead of being cut again and again.
    private func title(width: CGFloat) -> some View {
        Text(verbatim: name).font(.system(size: 18, weight: .bold)).lineLimit(1)
            .frame(width: GameConsoleCard.size.width - 60, alignment: .leading)
            .scaleEffect(between(16.5 / 18, 1), anchor: .topLeading)
            .mask(alignment: .leading) {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(Double(expansion))], startPoint: .leading, endPoint: .trailing).frame(width: 26)
                }
                .frame(width: max(width, 0))
            }
    }

    private var status: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(red: 0.2, green: 0.75, blue: 0.4)).frame(width: 9, height: 9)
            Text(verbatim: console).font(.system(size: 13, weight: .medium)).lineLimit(1)
        }
        .frame(maxWidth: 170)
        .fixedSize()
    }
}

/// One part of the full card rising into its place while it fades in. Driven by the card's own number.
private struct Arrival: ViewModifier {
    let expansion: CGFloat, rank: Int
    func body(content: Content) -> some View {
        let shown = GameCardFace.figuresOpacity(expansion, rank: rank)
        content.offset(y: 10 * (1 - shown)).opacity(shown)
    }
}

/// The gear comes and goes with the figures.
private struct FadesWithFigures: ViewModifier, Animatable {
    var expansion: CGFloat
    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }
    func body(content: Content) -> some View { content.opacity(GameCardFace.figuresOpacity(expansion)) }
}

/// The cover at one size: the card only shows more or less of it, the picture is never drawn again.
private struct GameCardCover: View, Equatable {
    let url: URL?

    var body: some View {
        ZStack {
            Color(red: 0.13, green: 0.14, blue: 0.19)
            RemoteImage(url: url, fade: 0.25) { Color.clear }
        }
        .frame(width: GameConsoleCard.size.width, height: GameConsoleCard.size.width)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// The four figures and the trophies, placed for the full card.
private struct GameCardFigures: View {
    let stats: DSPSNGameStats
    let expansion: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            grid
            if !stats.earned.isEmpty { trophies.modifier(Arrival(expansion: expansion, rank: 4)) }
        }
        .padding(.top, 50)
        .frame(width: GameConsoleCard.size.width - 32, height: GameConsoleCard.size.height, alignment: .topLeading)
    }

    private var grid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 9) {
            GridRow {
                figure(0, L("Dernière partie"), stats.lastPlayed.map { GameConsoleCard.ago($0) })
                figure(1, L("Temps de jeu"), stats.playTime.map(GameConsoleCard.duration))
            }
            GridRow {
                figure(2, L("Progression"), stats.progress.map { "\($0) %" })
                figure(3, L("Dernier trophée"), stats.lastTrophyName, grade: stats.lastTrophyGrade)
            }
        }
    }

    private func figure(_ rank: Int, _ label: String, _ value: String?, grade: DSPSNTrophyGrade? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label).font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.75))
            HStack(spacing: 5) {
                if value != nil, let grade { Image(systemName: "trophy.fill").font(.system(size: 11)).foregroundStyle(GameConsoleCard.color(grade)) }
                Text(verbatim: value ?? "–").font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Arrival(expansion: expansion, rank: rank))
        .accessibilityElement(children: .combine)
    }

    private var trophies: some View {
        HStack(spacing: 9) {
            ForEach(DSPSNTrophyGrade.allCases, id: \.self) { grade in
                let count = stats.earned[grade] ?? 0
                HStack(spacing: 4) {
                    Image(systemName: "trophy.fill").font(.system(size: 11)).foregroundStyle(GameConsoleCard.color(grade))
                    Text(verbatim: "\(count)").font(.system(size: 12.5, weight: .semibold))
                }
                .opacity(count == 0 ? 0.5 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(GameConsoleCard.name(grade)) : \(count)"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 25)
        .background(Color.black.opacity(0.45), in: Capsule(style: .circular))
        .fixedSize()
    }
}

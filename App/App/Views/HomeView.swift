import SwiftUI
import DualStreamKit

/// Top-right menu: the pages, and the chat panel that opens over them.
enum MainTab: String, CaseIterable, Identifiable {
    case consoles = "Consoles", chat = "Chat", gallery = "Galerie", controller = "Manette", settings = "Réglages"
    var id: String { rawValue }
}

/// What the home page shows, apart from the views so that it can be tested.
enum HomeLogic {
    /// Place of a friend among those not shown yet, from the left; nil when already shown.
    static func arrivalRank(of id: String, in online: [String], greeted: Set<String>) -> Int? {
        greeted.contains(id) ? nil : online.filter { !greeted.contains($0) }.firstIndex(of: id)
    }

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

    /// Adds the account's current game to its console when the console does not name it itself (a PS5
    /// never does, nor a console away from this network). A console seen switched on comes first; else one
    /// off the network, whose state is unknown here: the account playing on it proves it is on.
    /// Several possible consoles: nothing tells which one, so none gets it.
    static func cards(_ cards: [ConsoleCardModel], playing game: DSPSNCurrentGame?) -> [ConsoleCardModel] {
        guard let game else { return cards }
        let same = cards.indices.filter { cards[$0].isPS5 == game.isPS5 }
        let on = same.filter { cards[$0].state == .ready }
        let away = same.filter { !cards[$0].isAvailableOnLAN }
        let pairedAway = away.filter { cards[$0].isPaired }
        let possible = !on.isEmpty ? on : (pairedAway.isEmpty ? away : pairedAway)
        guard possible.count == 1, let i = possible.first, Self.game(on: cards[i]) == nil else { return cards }
        var out = cards
        out[i].state = .ready
        out[i].runningAppTitle = game.name
        out[i].runningAppTitleID = game.titleID
        return out
    }

    /// Consoles in a game first; the order stays the same otherwise.
    static func gamesFirst(_ cards: [ConsoleCardModel]) -> [ConsoleCardModel] {
        cards.filter { runningGame(on: $0) != nil } + cards.filter { runningGame(on: $0) == nil }
    }

    static func runningGame(on card: ConsoleCardModel) -> RunningGame? {
        guard card.state == .ready, let name = game(on: card) else { return nil }
        return RunningGame(name: name, titleID: card.runningAppTitleID)
    }

    static func kicker(for card: ConsoleCardModel?) -> String {
        guard let card else { return L("Recherche de consoles…") }
        if game(on: card) != nil { return L("En cours sur %@", card.title) }
        switch card.state {
        case .ready: return L("Prête sur %@", card.title)
        case .standby: return L("En veille sur %@", card.title)
        case .unknown where card.isOnRemotely: return L("Allumée à distance : %@", card.title)
        case .unknown: return L("À distance sur %@", card.title)
        }
    }

    static func status(of card: ConsoleCardModel) -> String {
        let place = card.isAvailableOnLAN ? "LAN" : (card.isCloudLinked ? "PSN" : nil)
        switch card.state {
        case .ready: return [L("Prête"), place].compactMap { $0 }.joined(separator: " • ")
        case .standby: return L("En veille")
        case .unknown where card.isOnRemotely: return L("Allumée • À distance")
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

/// Shows the page of the menu. The page left goes out on its side of the menu while the new one comes in from the
/// other: towards "Réglages" everything moves left, back towards "Consoles" everything moves right.
struct PageSwitcher<Content: View>: View {
    let tab: MainTab
    @ViewBuilder var content: (MainTab) -> Content
    @State private var travel = PageTravel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        travel.go(to: tab)
        // The gallery appears in place: its filters must not move when it opens.
        let slides = !reduceMotion && tab != .gallery
        return ZStack {
            content(tab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(tab)
                .transition(.modifier(active: PageSlide(away: 1, page: tab, travel: travel, slides: slides),
                                      identity: PageSlide(away: 0, page: tab, travel: travel, slides: slides)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The short delay leaves time to build the new page: the movement starts once it is ready.
        .animation(.spring(response: 0.45, dampingFraction: 1).delay(0.04), value: tab)
    }
}

/// Page shown and the one before it. Shared with the pages on their way out: they keep the values they had when they
/// were shown, so the side to leave by has to be read while they move.
final class PageTravel {
    private(set) var current: MainTab?, previous: MainTab?

    func go(to tab: MainTab) {
        guard tab != current else { return }
        previous = current
        current = tab
    }

    /// Side of the window where `page` goes when it is not shown: -1 = left, 1 = right. The same on the way in and
    /// on the way out, so turning back half-way never makes a page jump.
    func side(of page: MainTab) -> CGFloat {
        let order = MainTab.allCases
        guard let other = page == current ? previous : current,
              let mine = order.firstIndex(of: page), let its = order.firstIndex(of: other) else { return 0 }
        return mine < its ? -1 : 1
    }
}

struct PageSlide: ViewModifier, Animatable {
    /// 0 = in place, 1 = gone.
    var away: CGFloat
    let page: MainTab
    let travel: PageTravel
    let slides: Bool

    var animatableData: CGFloat {
        get { away }
        set { away = newValue }
    }

    /// The page left has faded before the new one is readable: two pages of text never mix.
    static func opacity(away: CGFloat, isLeaving: Bool) -> Double {
        let value = isLeaving ? 1 - away / 0.45 : (0.7 - away) / 0.7
        return Double(min(1, max(0, value)))
    }

    func body(content: Content) -> some View {
        content
            // One picture faded as a whole, instead of every shadow of the page drawn again at each step.
            .compositingGroup()
            .opacity(Self.opacity(away: away, isLeaving: travel.current != page))
            // Moves the page as one block. With `offset`, every text, list and switch in it was laid out and drawn
            // again at each frame: 50 to 100 ms on the settings page.
            .modifier(BlockShift(x: slides ? away * 70 * travel.side(of: page) : 0).ignoredByLayout())
            .allowsHitTesting(travel.current == page)
    }
}

private struct BlockShift: GeometryEffect {
    var x: CGFloat
    func effectValue(size: CGSize) -> ProjectionTransform { ProjectionTransform(CGAffineTransform(translationX: x, y: 0)) }
}

struct HomeView: View {
    let consoles: [ConsoleCardModel]
    let targetID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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

    private var cards: [ConsoleCardModel] { HomeLogic.gamesFirst(HomeLogic.cards(consoles, playing: social.myGame)) }
    private var target: ConsoleCardModel? { cards.first { $0.id == targetID } }
    private var games: [RunningGame] { cards.compactMap(HomeLogic.runningGame) }
    private func width(of card: ConsoleCardModel) -> CGFloat {
        HomeLogic.runningGame(on: card) == nil ? Self.cardWidth : GameConsoleCard.size(expanded: card.id == targetID).width
    }

    static let cardWidth: CGFloat = 240, friendWidth: CGFloat = 100, gap: CGFloat = 18, addWidth: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 16)
            hero
            Spacer(minLength: 16)
            if let notice { noticeRow(notice).padding(.bottom, 18) }
            bottomRow.frame(height: games.isEmpty ? 108 : GameConsoleCard.size.height + 4)
                // The game's card shrinks or grows when another console is chosen.
                .animation(motion, value: targetID)
                .animation(motion, value: games.map(\.key))
                .animation(motion, value: cards.map(\.id))
                .animation(motion, value: waitsForGame)
        }
        .padding(.leading, 57)
        .padding(.trailing, 20)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .task(id: social.isSignedIn) {
            while social.isSignedIn, !Task.isCancelled {
                await social.refreshMyGame()
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { social.stopWaitingForMyGame() }
        }
        // Back from another app: at once.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await social.refreshMyGame() }
        }
        // A game that ended is forgotten: the next one opens its card again.
        .onChange(of: games.map(\.key)) { _ in
            social.shownGameCards.formIntersection(cards.filter { HomeLogic.runningGame(on: $0) != nil }.map(\.id))
        }
        .task(id: games.map(\.key) + [social.isSignedIn ? "1" : "0"]) {
            while social.isSignedIn, !games.isEmpty, !Task.isCancelled {
                for game in games { await social.loadStats(for: game) }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    /// The old words leave before the new ones come: two titles are never read through each other.
    private static let wordsChange = AnyTransition.asymmetric(insertion: .opacity.animation(.easeOut(duration: changeTime * 0.6).delay(changeTime * 0.4)),
                                                              removal: .opacity.animation(.easeIn(duration: changeTime * 0.4)))

    /// Everything that changes with the console chosen starts and ends together. The curve is the same read
    /// backwards, so a card grows exactly as it shrinks.
    private static let changeTime = 0.7
    private var motion: Animation? { reduceMotion ? nil : .easeInOut(duration: Self.changeTime) }

    /// A console's card replaced by its game's card, or the reverse: done before the new one opens, so the two
    /// are not read through each other.
    private static let cardChange = AnyTransition.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.16).delay(0.08)),
                                                             removal: .opacity.animation(.easeOut(duration: 0.1)))

    private static let rowChange = AnyTransition.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.12)),
                                                            removal: .opacity.animation(.easeOut(duration: 0.12)))
    private var waitsForGame: Bool { social.isSignedIn && !social.knowsMyGame }

    // MARK: Game and Play

    /// On the left, halfway up.
    private var hero: some View {
        VStack(alignment: .leading, spacing: 0) {
            let kicker = HomeLogic.kicker(for: target), title = HomeLogic.game(on: target) ?? "DualStream"
            ZStack(alignment: .leading) { Text(kicker).font(.system(size: 17)).id(kicker).transition(Self.wordsChange) }
            ZStack(alignment: .topLeading) {
                Text(verbatim: title)
                    .font(.system(size: 72, weight: .bold))
                    .tracking(-1.5)
                    .lineLimit(2)
                    .minimumScaleFactor(0.45)
                    .frame(maxWidth: 720, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(title)
                    .transition(Self.wordsChange)
            }
            .padding(.top, 6)
            ZStack(alignment: .leading) {
                Text(specs).font(.system(size: 16.5)).foregroundStyle(Color.white.opacity(0.7)).id(specs).transition(Self.wordsChange)
            }
            .padding(.top, 8)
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
        .animation(motion, value: targetID)
        .animation(motion, value: HomeLogic.game(on: target))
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
            let consoles = cards.reduce(Self.addWidth) { $0 + width(of: $1) + 16 }
            let friends = online.isEmpty ? 230 : CGFloat(online.count) * Self.friendWidth
            // Room for the full card, whether or not it is small now: the row and the friends keep their
            // place, so nothing is cut or pushed while the card changes size.
            let widest = cards.contains { HomeLogic.runningGame(on: $0) != nil && $0.id == targetID } || games.isEmpty
                ? consoles : consoles + GameConsoleCard.size.width - Self.cardWidth
            let left = HomeLogic.consolesWidth(total: proxy.size.width, consoles: widest, friends: friends, gap: Self.gap)
            HStack(alignment: .center, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    ZStack(alignment: .leading) {
                        if !waitsForGame {
                            HStack(spacing: 16) {
                                ForEach(cards) { card in
                                    if let game = HomeLogic.runningGame(on: card) {
                                        gameCard(card, game).transition(Self.cardChange)
                                    } else {
                                        consoleCard(card).transition(Self.cardChange)
                                    }
                                }
                                addButton
                            }
                            // Another order is another row, faded in where the first one was: cards that swap
                            // places would slide over each other.
                            .id(cards.map(\.id))
                            .transition(Self.rowChange)
                        }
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

    private func gameCard(_ card: ConsoleCardModel, _ game: RunningGame) -> some View {
        // The menu acts on the console as the network knows it.
        let known = consoles.first { $0.id == card.id } ?? card
        return GameConsoleCard(console: card.title, game: game, stats: social.gameStats[game.key],
                        accountImage: social.myGame?.titleID == game.titleID ? social.myGame?.imageURL : nil,
                        isSelected: card.id == target?.id, motion: motion,
                        opensOnArrival: !social.shownGameCards.contains(card.id), menu: consoleMenu(known)) { onSelect(known) }
            .contextMenu { consoleMenu(known) }
            .onAppear { social.shownGameCards.insert(card.id) }
    }

    private func consoleCard(_ card: ConsoleCardModel) -> some View {
        let selected = card.id == target?.id
        return Button { onSelect(card) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(card.title).font(.system(size: 16.5, weight: .semibold)).lineLimit(1)
                HStack(spacing: 8) {
                    Circle().fill(color(card.isOnRemotely && card.state == .unknown ? .ready : card.state)).frame(width: 10, height: 10)
                    Text(HomeLogic.status(of: card)).font(.system(size: 15)).foregroundStyle(Color.white.opacity(0.6)).lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .frame(width: Self.cardWidth, height: 80, alignment: .leading)
            .background(Color(red: 0.13, green: 0.14, blue: 0.19).opacity(0.72), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.white.opacity(selected ? 1 : 0.14), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 13))
            .animation(motion, value: selected) // see GameConsoleCard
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
                HStack(spacing: 0) {
                    ForEach(online) { friend in
                        friendTile(friend).modifier(FriendArrival(rank: HomeLogic.arrivalRank(of: friend.id, in: online.map(\.id), greeted: social.greetedFriends),
                                                                  still: reduceMotion) { social.greetedFriends.insert(friend.id) })
                    }
                }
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
                SocialAvatar(name: f.onlineID, url: f.avatarURL, size: 58, fadesIn: true)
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

/// A friend grows and fades in, one after the other from the left, the first time they are shown.
private struct FriendArrival: ViewModifier {
    /// Place among the friends arriving together; nil = already seen, shown at once.
    let rank: Int?
    let still: Bool
    let onArrival: () -> Void
    @State private var isHere: Bool

    init(rank: Int?, still: Bool, onArrival: @escaping () -> Void) {
        self.rank = rank
        self.still = still
        self.onArrival = onArrival
        _isHere = State(initialValue: rank == nil || still)
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(isHere ? 1 : 0.6)
            .opacity(isHere ? 1 : 0)
            .onAppear {
                onArrival()
                guard !isHere, let rank else { return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.72).delay(0.1 + 0.09 * Double(rank))) { isHere = true }
            }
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

/// Colours of the backdrop, taken from the app icon chosen in Langue et style.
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
    @State private var clock = WaveClock()

    /// Time of the waves. It stops with them, so that they start again from where they were.
    final class WaveClock {
        private var time = Date.timeIntervalSinceReferenceDate, last: Double?

        func time(at date: Double) -> Double {
            if let last, date > last, date - last < 0.5 { time += date - last }
            last = max(last ?? date, date)
            return time
        }
    }

    var body: some View {
        ZStack {
            ZStack {
                sky
                Group {
                    glow
                    // At their fastest, the waves move by less than a pixel from one of these 20 images a second to the next.
                    TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !moves || reduceMotion || !isVisible)) { timeline in
                        ribbons(at: reduceMotion ? 0 : clock.time(at: timeline.date.timeIntervalSinceReferenceDate))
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

/// Tells whether the window is being used: the waves stop when it is closed, minimized or covered, and while the user
/// works in another app (they cost a tenth of a processor core).
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    final class Probe: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let changes: [(Notification.Name, AnyObject?)] = [(NSWindow.didChangeOcclusionStateNotification, window),
                                                              (NSApplication.didBecomeActiveNotification, nil), (NSApplication.didResignActiveNotification, nil)]
            observers = changes.map { name, object in
                NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                }
            }
        }
        private func update() { onChange(NSApplication.shared.isActive && window?.occlusionState.contains(.visible) ?? false) }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onChange = { isVisible = $0 }
        return probe
    }
    func updateNSView(_ view: Probe, context: Context) {}
}

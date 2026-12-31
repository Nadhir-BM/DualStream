import AVFoundation
import SwiftUI

/// Presentation of a new version, shown once to those who update: what its last build brings first,
/// then the builds before it. The pages never name a build: only the version means something to the player.
enum WhatsNew {
    /// Version these pages talk about.
    static let version = "1.0.9", build = 5
    private static let key = "DualStreamPresentedVersion", buildKey = "DualStreamPresentedBuild"

    /// Someone who updates sees it at the first launch; a new user does not: everything is new to them.
    static func isDue(hadSettings: Bool, presented: (version: String, build: Int)?, installed: (version: String, build: Int)) -> Bool {
        /// These pages are newer than `other`.
        func isNewer(than other: (version: String, build: Int)) -> Bool {
            UpdateManager.isRemoteVersionNewer(version, than: other.version) || (!UpdateManager.isRemoteVersionNewer(other.version, than: version) && build > other.build)
        }
        return hadSettings && !isNewer(than: installed) && (presented.map(isNewer) ?? true)
    }

    /// A copy started for a test has its own settings: nothing is noted for the real one.
    private static var isTest: Bool { ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"] != nil }

    @MainActor static func isDue(_ settings: SettingsStore) -> Bool {
        guard settings.hadSettings else { markPresented(); return false }
        // The first build noted its version only.
        let seen = isTest ? nil : UserDefaults.standard.string(forKey: key).map { (version: $0, build: UserDefaults.standard.object(forKey: buildKey) as? Int ?? 1) }
        return isDue(hadSettings: true, presented: seen, installed: (UpdateManager.shared.currentAppVersion, UpdateManager.shared.currentAppBuild))
    }

    static func markPresented() {
        guard !isTest else { return }
        UserDefaults.standard.set(version, forKey: key)
        UserDefaults.standard.set(build, forKey: buildKey)
    }

    enum Page: Int, CaseIterable, Identifiable {
        case better, phone, voice, bar, care, editPhoto, editVideo, widgets
        var id: Int { rawValue }

        var title: String {
            switch self {
            case .better: return L("Plus de détails, moins de latence")
            case .phone: return L("Vos captures sur votre téléphone")
            case .voice: return L("On vous entend mieux")
            case .bar: return L("Une barre de jeu à votre goût")
            case .care: return L("Casque débranché, jeu en pause")
            case .editPhoto: return L("Retouchez vos photos")
            case .editVideo: return L("Montez vos vidéos")
            case .widgets: return L("Ajoutez des widgets au bureau")
            }
        }

        var text: String {
            switch self {
            case .better: return L("Une nouvelle IA redessine les contours et les textures, même sur les images ajoutées pour passer de 30 à 60 FPS. Avec une DualSense, vos gestes sur les sticks partent aussi plus tôt vers la console. Pour essayer l'IA, passez les réglages en mode Avancé et ouvrez Image et fluidité.")
            case .phone: return L("Dans la Galerie, choisissez une ou plusieurs captures, cliquez sur Téléphone, puis scannez le code avec l'appareil photo. Tout reste sur votre Wi-Fi.")
            case .voice: return L("DualStream atténue le bruit du ventilateur, celui du clavier et l'écho du jeu, dans le chat vocal et dans vos vidéos. C'est déjà activé. Vous pouvez le désactiver dans Réglages, Audio.")
            case .bar: return L("Gardez les boutons qui vous servent, dans l'ordre que vous voulez, et placez la barre en bas, en haut ou sur un côté. Ouvrez Réglages, puis Général.")
            case .care: return L("Si votre casque ou vos AirPods se déconnectent, DualStream peut couper le son et appuyer sur Options, qui met en pause beaucoup de jeux. Activez cette option dans Réglages, Audio.")
            case .editPhoto: return L("Changez les couleurs, ajoutez un texte ou un sticker, cachez un pseudo. Ouvrez une photo dans la Galerie, puis cliquez sur Modifier. Votre photo d'origine ne change pas.")
            case .editVideo: return L("Gardez le meilleur moment, accélérez-le, mettez une musique ou passez en vertical pour votre téléphone. Ouvrez une vidéo dans la Galerie, puis cliquez sur Modifier.")
            case .widgets: return L("Dernier jeu, trophées, amis, captures, consoles ou batterie de la manette : faites un clic droit sur le bureau, puis « Modifier les widgets ».")
            }
        }
    }

    static func resource(_ name: String, _ type: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: type) { return url }
        #if DEBUG
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/\(name).\(type)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #else
        return nil
        #endif
    }

    /// Pictures of the pages, ready to draw: nothing is decoded while a page slides in.
    static func picture(_ name: String) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let url = resource(name, "jpg"), let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
    }

    /// Cover of a game, read from the PlayStation Store like the ones in the settings: none is stored in the app.
    static func cover(_ game: PictureGame) async -> CGImage? {
        var address: String?
        if let product = game.coverProductID { address = await PlayStationArtworkLookup.shared.artworkURL(productID: product) }
        if address == nil { address = await PlayStationArtworkLookup.shared.artworkURL(titleID: game.id) }
        guard let url = address.flatMap({ PlayStationArtworkLookup.thumbnail($0) }),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// The whole window, like the home page: words and a white button on the left, a large picture on the right,
/// over the blurred page. Used by the presentation and by the update window.
struct NewsStage<Words: View, Picture: View>: View {
    @ViewBuilder let words: (_ titleSize: CGFloat) -> Words
    @ViewBuilder let picture: (CGSize) -> Picture
    @State private var isIn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func leading(_ width: CGFloat) -> CGFloat { width < 1100 ? 44 : 64 }
    static func wordsWidth(_ width: CGFloat) -> CGFloat { width * 0.4 - leading(width) }
    static func titleSize(_ width: CGFloat) -> CGFloat { min(50, max(34, width * 0.037)) }

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: geo.size.width * 0.6 - 28, height: min(geo.size.height - 150, geo.size.width * 0.43))
            ZStack(alignment: .leading) {
                Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.42))
                    .contentShape(Rectangle())
                    .onTapGesture {} // blocks clicks to the window behind
                words(Self.titleSize(geo.size.width))
                    .frame(width: Self.wordsWidth(geo.size.width), alignment: .leading)
                    .padding(.leading, Self.leading(geo.size.width))
                    .offset(x: isIn || reduceMotion ? 0 : -30)
                picture(size)
                    // Rounded on the left only: the last 40 points are past the edge of the window.
                    .frame(width: size.width + 40, height: size.height, alignment: .leading)
                    .background(Color(red: 0.05, green: 0.06, blue: 0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Color.white.opacity(0.14)))
                    .shadow(color: .black.opacity(0.4), radius: 30, y: 12)
                    .offset(x: geo.size.width - size.width + (isIn || reduceMotion ? 0 : 90))
            }
            .opacity(isIn ? 1 : 0)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear { withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.86)) { isIn = true } }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

/// The white button of the home page.
struct NewsButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.black).lineLimit(1).fixedSize()
                .padding(.horizontal, 34).frame(height: 52).background(Color.white, in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(PressableStyle())
        .keyboardShortcut(.defaultAction)
    }
}

/// The quiet button next to it.
struct NewsQuietButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.system(size: 14)).foregroundStyle(.white.opacity(0.72)).lineLimit(1).fixedSize().frame(height: 52).contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
    }
}

/// The pages, over the blurred window.
struct WhatsNewView: View {
    let onClose: () -> Void
    @State var page: WhatsNew.Page = .better
    /// The pages on screen just before this one, the latest first.
    @State private var trail: [WhatsNew.Page] = []
    @State private var pictures: [String: CGImage] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NewsStage { titleSize in
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottomLeading) {
                    ForEach(WhatsNew.Page.allCases) { p in
                        WhatsNewWords(page: p, titleSize: titleSize, side: side(p))
                    }
                }
                // Long pages grow upwards: the buttons never move.
                .frame(height: 230, alignment: .bottomLeading)
                HStack(spacing: 22) {
                    NewsButton(title: isLast ? L("Terminer") : L("Suivant")) { isLast ? onClose() : step(1) }
                    if !isLast { NewsQuietButton(title: L("Passer"), action: onClose).keyboardShortcut(.cancelAction).transition(.opacity) }
                }
                .padding(.top, 26)
                dots.padding(.top, 24)
            }
        } picture: { size in
            ZStack {
                // The next one opens over the previous one, in a circle that grows from the side of the button.
                // Every page keeps its own side, so going back is always the reverse of going on.
                ForEach(WhatsNew.Page.allCases) { p in
                    WhatsNewPicture(page: p, isCurrent: p == page, pictures: pictures, size: size)
                        .modifier(NewsOpening(place: Double(side(p)), isDrawn: isDrawn(p), fades: reduceMotion))
                        .zIndex(Double(p.rawValue))
                }
            }
        }
        .background { keys }
        .task {
            await withTaskGroup(of: (String, CGImage?).self) { group in
                for name in WhatsNewPicture.names { group.addTask { (name, await WhatsNew.picture(name)) } }
                for game in PictureGame.all { group.addTask { (game.id, await WhatsNew.cover(game)) } }
                for await (name, image) in group {
                    if let image { withAnimation(.easeOut(duration: 0.3)) { pictures[name] = image } }
                }
            }
        }
    }

    /// -1 for the pages already seen, 1 for the next ones.
    private func side(_ p: WhatsNew.Page) -> Int { (p.rawValue - page.rawValue).signum() }

    /// With a jump from the dots, the pages in between stay out of it.
    private func isDrawn(_ p: WhatsNew.Page) -> Bool {
        guard p != page, p != trail.first else { return true }
        // Two quick steps: the first card is still sinking while the third one comes.
        guard trail.count > 1, p == trail[1] else { return false }
        return side(p) == (p.rawValue - trail[0].rawValue).signum()
    }

    private var dots: some View {
        HStack(spacing: 7) {
            ForEach(WhatsNew.Page.allCases) { p in
                Button { go(to: p) } label: {
                    Capsule().fill(Color.white.opacity(p == page ? 1 : 0.28)).frame(width: p == page ? 20 : 7, height: 7).frame(height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.title).accessibilityAddTraits(p == page ? .isSelected : [])
            }
        }
    }

    private var keys: some View {
        Group {
            Button("") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
            if isLast { Button("", action: onClose).keyboardShortcut(.cancelAction) }
        }
        .opacity(0).accessibilityHidden(true)
    }

    private var isLast: Bool { page == WhatsNew.Page.allCases.last }

    private func step(_ by: Int) { if let next = WhatsNew.Page(rawValue: page.rawValue + by) { go(to: next) } }

    private func go(to next: WhatsNew.Page) {
        guard next != page else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .timingCurve(0.5, 0, 0.14, 1, duration: 0.85)) {
            trail = [page] + trail.prefix(1)
            page = next
        }
    }
}

/// A picture that comes or goes. 1: still to come, 0: on screen, -1: already seen. Everything follows `place`,
/// so going back is the exact reverse, and a quick second step carries on from where the first one is.
private struct NewsOpening: ViewModifier, Animatable {
    var place: Double
    let isDrawn: Bool
    /// Reduced motion: nothing moves.
    let fades: Bool
    var animatableData: Double { get { place } set { place = newValue } }

    @ViewBuilder func body(content: Content) -> some View {
        if fades {
            content.opacity(1 - min(1, abs(place)))
        } else {
            let coming = max(0, min(1, place)), gone = max(0, min(1, -place)), circle = Growing(progress: 1 - coming)
            content.opacity(isDrawn ? 1 : 0).animation(nil, value: isDrawn)
                .scaleEffect(1 + 0.16 * coming - 0.05 * gone, anchor: UnitPoint(x: 0, y: Growing.height))
                .overlay(Color.black.opacity(gone * 0.6))
                .mask(circle)
                .overlay(circle.stroke(Color.white, lineWidth: 3).opacity(isDrawn && coming < 1 ? 0.85 * min(1, coming * 6) : 0))
        }
    }

    private struct Growing: Shape {
        /// Of its middle, on the left edge: level with the button.
        static let height = 0.72
        let progress: Double
        func path(in rect: CGRect) -> Path {
            let radius = hypot(rect.width, rect.height * Self.height) * 1.02 * progress
            return Path(ellipseIn: CGRect(x: -radius, y: rect.height * Self.height - radius, width: 2 * radius, height: 2 * radius))
        }
    }
}

/// Title and explanation of a page. They arrive one after the other.
struct WhatsNewWords: View {
    let page: WhatsNew.Page
    let titleSize: CGFloat
    /// -1 already seen, 0 on screen, 1 still to come.
    var side = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: L("Nouveau dans la %@", WhatsNew.version)).font(.system(size: 15)).modifier(arrival(0))
            Text(verbatim: page.title).font(.system(size: titleSize, weight: .bold)).tracking(-0.6)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                .accessibilityAddTraits(.isHeader).modifier(arrival(1))
            Text(verbatim: page.text).font(.system(size: 15)).lineSpacing(3)
                .foregroundStyle(.white.opacity(0.8)).fixedSize(horizontal: false, vertical: true).padding(.top, 12).modifier(arrival(2))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(side == 0).disabled(side != 0).accessibilityHidden(side != 0)
    }

    private func arrival(_ i: Int) -> Arrival { Arrival(side: side, line: i, reduced: reduceMotion) }

    /// The words leave at once, and rise line by line, each one from behind its own edge.
    private struct Arrival: ViewModifier {
        let side: Int, line: Int, reduced: Bool
        func body(content: Content) -> some View {
            content.offset(y: reduced ? 0 : CGFloat(side) * 54).opacity(side == 0 ? 1 : 0)
                .mask(Rectangle().padding(.horizontal, -8).padding(.vertical, -3))
                .animation(side != 0 ? .easeIn(duration: 0.2) : reduced ? .easeOut(duration: 0.2) : .timingCurve(0.1, 0.7, 0.1, 1, duration: 0.6).delay(0.2 + Double(line) * 0.07), value: side)
        }
    }
}

/// Large picture of a page, with a small scene that plays when the page comes.
private struct WhatsNewPicture: View {
    static let names = ["News-photo", "News-video", "News-replay", "News-walk", "News-car", "News-pair-soft", "News-pair-sharp"]
    let page: WhatsNew.Page
    let isCurrent: Bool
    let pictures: [String: CGImage]
    let size: CGSize
    @State private var isOn = false
    @State private var isFilled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch page {
            case .better: NewsBetter(soft: pictures["News-pair-soft"], sharp: pictures["News-pair-sharp"], isCurrent: isCurrent, size: size)
            case .phone: NewsPhoneSending(pictures: ["News-car", "News-replay", "News-photo"].compactMap { pictures[$0] }, isCurrent: isCurrent, size: size)
            case .voice: NewsCleanVoice(picture: pictures["News-walk"], isCurrent: isCurrent, size: size)
            case .bar:
                NewsGameBar(isCurrent: isCurrent, size: size) {
                    image("News-video").overlay { if !reduceMotion { NewsClip(name: "News-walk", isPlaying: isCurrent) } }.padding(.trailing, -40)
                }
            case .care:
                NewsCare(isCurrent: isCurrent, size: size) { plays in
                    image("News-replay").overlay { if !reduceMotion { NewsClip(name: "News-drive", isPlaying: isCurrent && plays, resumes: true) } }
                }
            case .editPhoto: NewsPhotoEditing(picture: pictures["News-photo"], isCurrent: isCurrent, size: size)
            case .editVideo:
                NewsVideoEditing(pictures: ["News-video", "News-car", "News-walk", "News-replay"].compactMap { pictures[$0] }, isCurrent: isCurrent, size: size) {
                    image("News-video").overlay { if !reduceMotion { NewsClip(name: "News-walk", isPlaying: isCurrent) } }
                }
            case .widgets: widgets
            }
        }
        .frame(width: size.width, height: size.height)
        .padding(.trailing, 40)
        .background(Color(red: 0.05, green: 0.06, blue: 0.1))
        .clipped()
        .accessibilityHidden(true)
        .task(id: isCurrent) {
            guard isCurrent else {
                // Ready to play again, once the page is out of sight.
                try? await Task.sleep(nanoseconds: 900_000_000)
                if !Task.isCancelled { isOn = false; isFilled = false }
                return
            }
            guard !isOn else { return }
            // The card is well on its way before its scene begins.
            if !reduceMotion { try? await Task.sleep(nanoseconds: 120_000_000) }
            guard !Task.isCancelled else { return }
            isOn = true
            guard !reduceMotion else { isFilled = true; return }
            withAnimation(.easeInOut(duration: 2.6).delay(0.5)) { isFilled = true }
        }
    }

    /// Fills the frame, without changing its size.
    private func image(_ name: String) -> some View {
        Color(red: 0.08, green: 0.09, blue: 0.15).overlay {
            if let picture = pictures[name] { Image(decorative: picture, scale: 1).resizable().scaledToFill().transition(.opacity) }
        }
        .clipped()
    }

    private func pop(_ delay: Double) -> Animation? { reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.68).delay(delay) }

    // MARK: Widgets, with the covers of games

    private var widgets: some View {
        let side = min(190, (size.height - 60) / 2, (size.width - 70) / 2), games = PictureGame.all
        return ZStack {
            image(games[0].id).padding(.trailing, -40).blur(radius: 34).scaleEffect(1.25).overlay(Color.black.opacity(0.38).padding(.trailing, -40))
            VStack(spacing: 16) {
                HStack(spacing: 16) {
                    widget(0, width: side, height: side) {
                        image(games[0].id)
                            .overlay(LinearGradient(colors: [.clear, .black.opacity(0.95)], startPoint: UnitPoint(x: 0.5, y: 0.35), endPoint: .bottom))
                            .overlay(alignment: .bottomLeading) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Dernier jeu").font(.system(size: 13, weight: .semibold))
                                    Text("Jouer").font(.system(size: 12, weight: .semibold)).foregroundStyle(.black).padding(.horizontal, 13).frame(height: 24).background(Color.white, in: Capsule())
                                }
                                .padding(14)
                            }
                    }
                    widget(1, width: side, height: side) {
                        VStack(spacing: 10) {
                            ZStack {
                                Circle().stroke(Color.white.opacity(0.16), lineWidth: 9)
                                Circle().trim(from: 0, to: isFilled ? 0.62 : 0).stroke(Color.yellow, style: StrokeStyle(lineWidth: 9, lineCap: .round)).rotationEffect(.degrees(-90))
                                Image(systemName: "trophy.fill").font(.system(size: 24)).foregroundStyle(.yellow)
                            }
                            .frame(width: side * 0.5, height: side * 0.5)
                            Text("Trophées").font(.system(size: 13, weight: .semibold))
                        }
                    }
                }
                widget(2, width: side * 2 + 16, height: side) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Jeux récents").font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 10) {
                            ForEach(games) { game in
                                image(game.id).aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func widget<C: View>(_ i: Int, width: CGFloat, height: CGFloat, @ViewBuilder _ content: () -> C) -> some View {
        content().frame(width: width, height: height)
            .background(Color(red: 0.07, green: 0.08, blue: 0.13)).clipShape(RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Color.white.opacity(0.1)))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 7)
            .offset(y: isOn ? 0 : 70).scaleEffect(isOn ? 1 : 0.85).opacity(isOn ? 1 : 0)
            .animation(pop(0.25 + Double(i) * 0.12), value: isOn)
    }
}

/// Short silent video of a page. It plays only while its page is on screen, and starts again at each visit.
private struct NewsClip: NSViewRepresentable {
    let name: String
    let isPlaying: Bool
    /// Goes on from where it was paused.
    var resumes = false

    func makeNSView(context: Context) -> ClipView { ClipView(name: name) }

    func updateNSView(_ view: ClipView, context: Context) {
        view.resumes = resumes
        view.isPlaying = isPlaying
    }

    static func dismantleNSView(_ view: ClipView, coordinator: ()) { view.stop() }

    final class ClipView: NSView {
        var resumes = false
        private let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?

        init(name: String) {
            super.init(frame: .zero)
            let layer = AVPlayerLayer(player: player)
            layer.videoGravity = .resizeAspectFill
            self.layer = layer
            wantsLayer = true
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            guard let url = WhatsNew.resource(name, "mp4") else { return }
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        }

        required init?(coder: NSCoder) { nil }

        /// Clicks belong to the page.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        var isPlaying = false {
            didSet {
                guard isPlaying != oldValue else { return }
                guard isPlaying else { player.pause(); return }
                if !resumes, player.currentTime() > .zero { player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) }
                player.play()
            }
        }

        func stop() {
            player.pause()
            looper?.disableLooping()
            player.removeAllItems()
        }
    }
}

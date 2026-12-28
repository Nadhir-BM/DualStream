import SwiftUI
import AVKit
import QuickLookThumbnailing

/// "Galerie": the pictures, videos and clips of every console. The list on the left, the chosen one on the right.
struct GalleryView: View {
    let folder: URL
    var recordingSince: Date?
    /// A video is being cut: Escape closes that instead of going back to the first page.
    @Binding var isViewing: Bool
    /// Capture asked for by a desktop widget.
    @Binding var link: AppLink?
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var items: [CaptureItem]?
    @State private var console: String?
    @State private var kind: ScreenshotWriter.Kind?
    @State private var selected: CaptureItem?
    /// Chosen by a click: a video then plays at once. Not the one shown when the page opens.
    @State private var playsAtOnce = false
    @State private var isEditing = false
    /// The rest of the page has made room for the cutting page.
    @State private var isAway = false
    /// The video on screen is the one of the cutting page, which left from here and comes back here.
    @State private var isLent = false
    @State private var stage = CaptureStage()
    @State private var deleting: CaptureItem?
    @State private var error: String?

    static let listWidth: CGFloat = 300
    /// On each side of the line between the list and the chosen capture.
    static let lineGap: CGFloat = 12

    init(folder: URL, recordingSince: Date? = nil, isViewing: Binding<Bool> = .constant(false), link: Binding<AppLink?> = .constant(nil), preview: (items: [CaptureItem], selected: CaptureItem?)? = nil) {
        self.folder = folder
        self.recordingSince = recordingSince
        _isViewing = isViewing
        _link = link
        let known = preview?.items ?? (Self.last?.folder == folder ? Self.last?.items : nil)
        _items = State(initialValue: known)
        _selected = State(initialValue: preview == nil ? known?.first : preview?.selected)
    }

    /// The list as last read, so that the page opens complete instead of filling up under the eyes. It is read again at once.
    private static var last: (folder: URL, items: [CaptureItem])?

    static func warm(_ folder: URL, recordingSince: Date?) async {
        guard last?.folder != folder else { return }
        let found = await Task.detached(priority: .utility) { CaptureLibrary.scan(folder, recordingSince: recordingSince) }.value
        if last?.folder != folder { last = (folder, found) }
    }

    static func shown(_ items: [CaptureItem], console: String?, kind: ScreenshotWriter.Kind?) -> [CaptureItem] {
        items.filter { (console == nil || $0.console == console) && (kind == nil || $0.kind == kind) }
    }

    /// What to show once the list has changed: the same one if it is still there, else the one that took its place.
    static func selection(_ current: CaptureItem?, before: [CaptureItem], after: [CaptureItem]) -> CaptureItem? {
        if let current, after.contains(current) { return current }
        guard let current, let place = before.firstIndex(of: current) else { return after.first }
        let kept = Set(after)
        return before[place...].first { kept.contains($0) } ?? before[..<place].last { kept.contains($0) } ?? after.first
    }

    private var shown: [CaptureItem] { Self.shown(items ?? [], console: console, kind: kind) }
    private var consoles: [String] { Set((items ?? []).map(\.console)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    var body: some View {
        ZStack {
            if items?.isEmpty == true {
                empty
            } else {
                HStack(spacing: 0) {
                    list.frame(width: Self.listWidth)
                    // Fades out at both ends, so that it does not stop dead under the menu.
                    Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1)
                        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15), .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                             startPoint: .top, endPoint: .bottom))
                        .padding(.leading, Self.lineGap)
                        .accessibilityHidden(true)
                    preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // The page behind stays visible around the cutting page: no edge under the menu.
                .opacity(isAway ? 0 : 1).animation(.easeOut(duration: 0.25), value: isAway)
                .disabled(isEditing).accessibilityHidden(isEditing)
            }
            if isEditing, let selected {
                VideoEditorView(url: selected.url, stage: stage, onMove: { opens in
                    isAway = opens
                    if opens { isLent = true }
                }, onCancel: { isEditing = false }, onSaved: { url in
                    isEditing = false
                    Task { await reload(selecting: url) }
                })
                .id(selected.url)
                .transition(.identity)
            }
        }
        .onValueChange(of: isEditing) {
            isViewing = $0
            if !$0 { isAway = false; isLent = false }
        }
        .onDisappear { isViewing = false }
        .onValueChange(of: console) { _ in keepSelection() }
        .onValueChange(of: kind) { _ in keepSelection() }
        .task(id: folder) { await reload() }
        .task(id: link) { await followLink() }
        .onReceive(NotificationCenter.default.publisher(for: .captureSaved)) { _ in Task { await reload() } }
        // Files may have been moved in the Finder meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await reload() } }
        .confirmationDialog(L("Placer cette capture dans la corbeille ?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("Placer dans la corbeille", role: .destructive) { trash(item) }
        } message: { Text(verbatim: $0.url.lastPathComponent) }
        .alert(L("Impossible de supprimer la capture"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(verbatim: error ?? "") }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Aucune capture pour l'instant").font(.title3.weight(.semibold))
            Text("Pendant le jeu, appuyez sur Create : une fois pour une photo, deux fois pour les 30 dernières secondes.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                KindPills(kind: $kind)
                if consoles.count > 1 { consoleMenu }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            if items != nil, shown.isEmpty {
                Text("Aucune capture avec ce filtre").foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                thumbnails
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var consoleMenu: some View {
        Menu {
            Picker("Console", selection: $console) {
                Text("Toutes les consoles").tag(String?.none)
                ForEach(consoles, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: console ?? L("Toutes les consoles")).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.white)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var thumbnails: some View {
        let days = Dictionary(grouping: shown) { Calendar.current.startOfDay(for: $0.date) }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MosaicRow.gap) {
                    ForEach(days.keys.sorted(by: >), id: \.self) { day in
                        Section {
                            ForEach(MosaicRow.rows(of: days[day] ?? [])) { row in row.view { tile($0) } }
                        } header: {
                            Text(verbatim: title(of: day)).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
                        }
                    }
                }
                .padding(.bottom, 20)
            }
            .onValueChange(of: selected) { item in
                // By row: a capture whose row is not on screen yet is unknown to the scroll view.
                guard let item, let row = MosaicRow.rows(of: days[Calendar.current.startOfDay(for: item.date)] ?? []).first(where: { $0.items.contains(item) }) else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(row.id) }
            }
        }
    }

    private func tile(_ item: CaptureItem) -> some View {
        Button { select(item, plays: true) } label: { CaptureTile(item: item, isSelected: item == selected) }
            .buttonStyle(.plain)
            .contextMenu {
                ShareLink(item: item.url) { Text("Partager…") }
                Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                Divider()
                Button("Placer dans la corbeille…", role: .destructive) { deleting = item }
            }
    }

    /// "Aujourd'hui", "Hier", then the date; the year only when it is another one.
    private func title(of day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return L("Aujourd'hui") }
        if Calendar.current.isDateInYesterday(day) { return L("Hier") }
        let style = Date.FormatStyle().day().month(.wide).locale(languageManager.locale)
        return day.formatted(Calendar.current.isDate(day, equalTo: Date(), toGranularity: .year) ? style : style.year())
    }

    // MARK: Chosen capture

    @ViewBuilder private var preview: some View {
        if let selected {
            VStack(spacing: 16) {
                CapturePreview(item: selected, place: (items ?? []).firstIndex(of: selected) ?? 0, playsAtOnce: playsAtOnce, isPaused: isEditing, stage: stage)
                    .opacity(isLent ? 0 : 1).animation(nil, value: isLent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Up to the line and to the edge of the window, where the captures come and go.
                    .padding(.leading, -Self.lineGap).padding(.trailing, -20)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: selected.kindName + ", " + selected.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(languageManager.locale)))
                            .font(.headline)
                        Text(verbatim: selected.console).foregroundStyle(.secondary)
                    }
                    .contentTransition(.opacity)
                    .lineLimit(1)
                    Spacer(minLength: 12)
                    actions(selected)
                }
            }
            .padding([.vertical, .trailing], 20).padding(.leading, Self.lineGap)
            .background { arrowKeys }
        }
    }

    private func actions(_ item: CaptureItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ShareLink(item: item.url) { Label("Partager", systemImage: "square.and.arrow.up") }
            if item.isVideo { Button { isEditing = true } label: { Label("Modifier", systemImage: "slider.horizontal.3") } }
            Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Label { Text(verbatim: "Finder") } icon: { Image(systemName: "folder") } }
                .help(L("Afficher dans le Finder")).accessibilityLabel(L("Afficher dans le Finder"))
            Button { deleting = item } label: { Label("Supprimer", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: .command)
                .help(L("Placer dans la corbeille"))
        }
        .buttonStyle(RoundActionStyle())
        .fixedSize()
    }

    /// The arrows go through the list.
    private var arrowKeys: some View {
        ZStack {
            ForEach([KeyEquivalent.leftArrow, .upArrow], id: \.character) { key in Button("") { step(-1) }.keyboardShortcut(key, modifiers: []) }
            ForEach([KeyEquivalent.rightArrow, .downArrow], id: \.character) { key in Button("") { step(1) }.keyboardShortcut(key, modifiers: []) }
        }
        .disabled(isEditing)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func step(_ by: Int) {
        guard let selected, let i = shown.firstIndex(of: selected), shown.indices.contains(i + by) else { return }
        select(shown[i + by], plays: false)
    }

    private func select(_ item: CaptureItem, plays: Bool) {
        guard item != selected else { return }
        playsAtOnce = plays
        withAnimation(.easeInOut(duration: 0.2)) { selected = item }
    }

    private func keepSelection() {
        let after = shown
        if let selected, after.contains(selected) { return }
        playsAtOnce = false
        selected = after.first
    }

    private func followLink() async {
        guard case .capture(let console, let name)? = link else { return }
        await reload()
        guard !Task.isCancelled else { return }
        // A video being cut is not left for that.
        if !isEditing, let item = items?.first(where: { $0.console == console && $0.url.lastPathComponent == name }) {
            (self.console, kind) = (nil, nil)
            select(item, plays: false)
        }
        link = nil
    }

    private func reload(selecting url: URL? = nil) async {
        let folder = folder, since = recordingSince
        let found = await Task.detached(priority: .userInitiated) { CaptureLibrary.scan(folder, recordingSince: since) }.value
        guard !Task.isCancelled else { return }
        replace(with: found)
        // The folder is read again under another spelling of the same path: the names are compared.
        if let url, let copy = shown.first(where: { $0.url.lastPathComponent == url.lastPathComponent && $0.console == selected?.console }) { select(copy, plays: false) }
    }

    private func replace(with found: [CaptureItem]) {
        let before = shown
        if found != items { items = found }
        Self.last = (folder, found)
        if let console, !found.contains(where: { $0.console == console }) { self.console = nil }
        let next = Self.selection(selected, before: before, after: shown)
        guard next != selected else { return }
        playsAtOnce = false
        isEditing = false
        selected = next
    }

    private func trash(_ item: CaptureItem) {
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            replace(with: (items ?? []).filter { $0 != item })
        } catch { self.error = error.localizedDescription }
    }
}

extension CaptureItem {
    var kindName: String {
        switch kind { case .photo: return L("Photo"); case .video: return L("Vidéo"); case .clip: return L("Clip") }
    }
}

// MARK: - Mosaic

/// One row of the pictures of a day, which touch each other from edge to edge.
struct MosaicRow: Identifiable, Equatable {
    static let gap: CGFloat = 2
    /// The first one large, two small ones beside it.
    let isLarge: Bool
    let items: [CaptureItem]
    var id: String { "row " + (items.first?.url.path ?? "") }

    /// Every row is full, whatever the number: one large picture with two small ones, then rows of three, and rows of two for what is left.
    static func rows(of items: [CaptureItem]) -> [MosaicRow] {
        var rest = items[...], rows: [MosaicRow] = []
        func take(_ count: Int, large: Bool = false) {
            rows.append(MosaicRow(isLarge: large, items: Array(rest.prefix(count))))
            rest = rest.dropFirst(count)
        }
        if rest.count == 3 || rest.count > 4 { take(3, large: true) }
        while !rest.isEmpty { take(rest.count == 4 ? 2 : min(3, rest.count)) }
        return rows
    }

    /// Width over height, with pictures in 16:9.
    var ratio: CGFloat { 16 / 9 * (isLarge ? 1.5 : CGFloat(items.count)) }

    func view<Tile: View>(@ViewBuilder _ tile: @escaping (CaptureItem) -> Tile) -> some View {
        Color.clear.aspectRatio(ratio, contentMode: .fit).overlay {
            GeometryReader { area in
                let small = (area.size.width - 2 * Self.gap) / 3
                HStack(spacing: Self.gap) {
                    if isLarge {
                        tile(items[0])
                        VStack(spacing: Self.gap) { ForEach(items.dropFirst()) { tile($0) } }.frame(width: small)
                    } else {
                        ForEach(items) { tile($0) }
                    }
                }
            }
        }
    }
}

// MARK: - Thumbnails

@MainActor
private enum Thumbnails {
    static let cache: NSCache<NSURL, NSImage> = { let c = NSCache<NSURL, NSImage>(); c.countLimit = 400; return c }()
    static let durations = NSCache<NSURL, NSNumber>()

    static func image(for url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 320, height: 180), scale: 2, representationTypes: .thumbnail)
        guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    static func duration(of url: URL) async -> Double? {
        if let hit = durations.object(forKey: url as NSURL) { return hit.doubleValue }
        guard let seconds = try? await AVURLAsset(url: url).load(.duration).seconds, seconds.isFinite else { return nil }
        durations.setObject(seconds as NSNumber, forKey: url as NSURL)
        return seconds
    }
}

private struct CaptureTile: View {
    let item: CaptureItem
    let isSelected: Bool
    @ObservedObject private var languageManager = LanguageManager.shared
    @State private var image: NSImage?
    @State private var duration: Double?
    @State private var isHovered = false

    var body: some View {
        Color.white.opacity(0.06)
            .overlay { if let image = image ?? Thumbnails.cache.object(forKey: item.url as NSURL) { Image(nsImage: image).resizable().scaledToFill() } }
            .overlay(alignment: .bottomTrailing) {
                if item.isVideo {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill").font(.system(size: 7))
                        if let duration { Text(verbatim: RecordingBadge.text(duration.rounded())).monospacedDigit() }
                    }
                    .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).frame(height: 17)
                    .background(Color.black.opacity(0.7), in: Capsule())
                    .padding(4)
                }
            }
            .clipped()
            .overlay { if isHovered, !isSelected { Rectangle().strokeBorder(Color.white.opacity(0.6)) } }
            // Inside, since the pictures touch; the dark line keeps it visible on any colour.
            .overlay { if isSelected { Rectangle().strokeBorder(Color.black.opacity(0.7), lineWidth: 4.5).overlay(Rectangle().strokeBorder(Color.appAccent, lineWidth: 3)) } }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .accessibilityElement()
            .accessibilityLabel([item.kindName, item.date.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(languageManager.locale)), item.console].joined(separator: ", "))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .task(id: item.url) {
                image = await Thumbnails.image(for: item.url)
                if item.isVideo { duration = await Thumbnails.duration(of: item.url) }
            }
    }
}

/// The filters of the gallery.
struct KindPills: View {
    @Binding var kind: ScreenshotWriter.Kind?
    var body: some View { SlidingPills(choice: $kind, values: [nil, .photo, .video, .clip], titles: ["Tout", "Photos", "Vidéos", "Clips"]) }
}

/// One white capsule slides from one choice to the other, as in the menu of the pages (`MainHeader`).
struct SlidingPills<Value: Hashable>: View {
    @Binding var choice: Value
    let values: [Value], titles: [LocalizedStringKey]
    /// Grey behind each choice; not needed on a bar that has its own background.
    var isFilled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Int?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(values.indices, id: \.self) { i in
                Button { choice = values[i] } label: {
                    label(i).foregroundStyle(Color.white)
                        .background(Capsule(style: .circular).fill(Color.white.opacity((isFilled ? 0.12 : 0) + (hovered == i ? 0.08 : 0))))
                        .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .onHover { if $0 { hovered = i } else if hovered == i { hovered = nil } }
                .accessibilityAddTraits(choice == values[i] ? .isSelected : [])
                .anchorPreference(key: PillPlaces.self, value: .bounds) { [i: $0] }
            }
        }
        // The same row in black on white, seen only through the capsule. Its place is known as soon as the row is
        // laid out: with `matchedGeometryEffect` it was found one frame later, and moved when the page opened.
        .overlayPreferenceValue(PillPlaces.self) { places in
            GeometryReader { area in
                if let place = places[values.firstIndex(of: choice) ?? 0].map({ area[$0] }) {
                    HStack(spacing: 6) { ForEach(values.indices, id: \.self) { label($0).foregroundStyle(Color.black) } }
                        .frame(width: area.size.width, height: area.size.height)
                        .background(Color.white)
                        .mask(alignment: .topLeading) {
                            Capsule(style: .circular).frame(width: place.width, height: place.height).offset(x: place.minX, y: place.minY)
                        }
                        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.82), value: choice)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(MovesAsOne())
    }

    private func label(_ i: Int) -> some View {
        Text(titles[i])
            .font(.callout.weight(.medium))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 30)
    }
}

/// When the row itself is moved, its capsule and its words follow together instead of each with its own animation.
private struct MovesAsOne: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.geometryGroup() } else { content }
    }
}

private struct PillPlaces: PreferenceKey {
    static let defaultValue: [Int: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

/// A round button with its name under it.
private struct RoundActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Content(configuration: configuration) }

    private struct Content: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .labelStyle(Stacked(fill: configuration.isPressed ? 0.32 : isHovered ? 0.24 : 0.14))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }

    private struct Stacked: LabelStyle {
        let fill: Double
        func makeBody(configuration: Configuration) -> some View {
            VStack(spacing: 5) {
                configuration.icon.font(.system(size: 17, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(fill), in: Circle())
                configuration.title.font(.caption)
            }
            .foregroundStyle(.white)
            .frame(minWidth: 58)
        }
    }
}

// MARK: - Chosen capture

/// Sides by which the captures come and go. Shared with those on their way out: they keep the values they had when they
/// were shown, so the side has to be read while they move (see `PageTravel`).
final class CaptureTravel {
    private var sides: [URL: CGFloat] = [:]

    func go(from old: URL?, to new: URL, forward: Bool) {
        if let old { sides[old] = forward ? -1 : 1 }
        sides[new] = forward ? 1 : -1
    }

    func side(of url: URL) -> CGFloat { sides[url] ?? 0 }
}

/// The two captures move side by side, like pictures pushed with a finger.
private struct CaptureSlide: ViewModifier, Animatable {
    /// 0 = in place, 1 = gone.
    var away: CGFloat
    let url: URL
    let travel: CaptureTravel
    let width: CGFloat

    var animatableData: CGFloat {
        get { away }
        set { away = newValue }
    }

    func body(content: Content) -> some View { content.offset(x: away * width * travel.side(of: url)) }
}

/// Where the chosen video is on screen, and its player: the cutting page starts from there, at the same image.
final class CaptureStage {
    var url: URL?
    var player: AVPlayer?
    /// In the window.
    var frame = CGRect.zero
}

struct CapturePreview: View {
    let item: CaptureItem
    /// Place in the list: a later one comes from the right, an earlier one from the left.
    var place = 0
    var playsAtOnce = false
    /// The same video is open in the cutting page.
    var isPaused = false
    var stage: CaptureStage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var content: Content?
    @State private var travel = CaptureTravel()

    static let slide = Animation.spring(response: 0.42, dampingFraction: 1)

    /// What is on screen: the previous one stays until the next one is ready, then one pushes the other.
    private struct Content {
        let url: URL
        let place: Int
        let shownAt = Date()
        /// The picture, or the first image of the video, shown until the player has its own.
        let picture: NSImage?
        var player: AVPlayer?
        var isPlayerReady = false
        var ratio: CGFloat {
            guard let size = picture?.size, size.width > 0, size.height > 0 else { return 16 / 9 }
            return size.width / size.height
        }
    }

    var body: some View {
        GeometryReader { area in
            ZStack {
                if let content {
                    let slide = { (away: CGFloat) in CaptureSlide(away: away, url: content.url, travel: travel, width: area.size.width) }
                    view(of: content)
                        .padding(.leading, GalleryView.lineGap).padding(.trailing, 20)
                        .frame(width: area.size.width, height: area.size.height)
                        .id(content.url)
                        .transition(reduceMotion ? .opacity : .modifier(active: slide(1), identity: slide(0)))
                }
            }
            .frame(width: area.size.width, height: area.size.height)
            .clipped()
        }
        .task(id: item.url) { await load() }
        .onValueChange(of: isPaused) { if $0 { content?.player?.pause() } }
        .onDisappear { content?.player?.pause() }
    }

    private func view(of content: Content) -> some View {
        ZStack {
            if let player = content.player {
                PlayerView(player: player, controls: .inline, onReady: { started(player) })
            }
            if let picture = content.picture {
                Image(nsImage: picture).resizable().modifier(FullDynamicRange())
                    .opacity(content.isPlayerReady ? 0 : 1)
                    .allowsHitTesting(false)
            }
        }
        .aspectRatio(content.ratio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background {
            GeometryReader { place in
                let frame = place.frame(in: .global)
                Color.clear.onAppear { note(content, frame) }.onValueChange(of: frame) { note(content, $0) }
            }
        }
    }

    private func note(_ shown: Content, _ frame: CGRect) {
        guard let stage, shown.url == content?.url else { return }
        (stage.url, stage.player, stage.frame) = (shown.url, shown.player, frame)
    }

    private func started(_ player: AVPlayer) {
        guard let shown = content, shown.player === player, !shown.isPlayerReady else { return }
        // Once it has stopped moving: the first images would be lost in the movement.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 0.4 + shown.shownAt.timeIntervalSinceNow)) {
            guard content?.player === player else { return }
            content?.isPlayerReady = true
            if playsAtOnce, !isPaused, content?.url == item.url { player.play() }
        }
    }

    private func load() async {
        content?.player?.pause()
        let url = item.url
        var next: Content
        if item.isVideo {
            var picture = await Self.firstImage(of: url)
            if picture == nil { picture = await Thumbnails.image(for: url) }
            next = Content(url: url, place: place, picture: picture, player: AVPlayer(url: url))
        } else {
            let data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
            next = Content(url: url, place: place, picture: data.flatMap(NSImage.init(data:)))
        }
        guard !Task.isCancelled else { return }
        travel.go(from: content?.url, to: url, forward: place >= content?.place ?? 0)
        withAnimation(content == nil ? nil : Self.slide) { content = next }
    }

    private static func firstImage(of url: URL) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        guard let image = try? await generator.image(at: .zero).image else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

private struct FullDynamicRange: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.allowedDynamicRange(.high) } else { content }
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    let controls: AVPlayerViewControlsStyle
    /// The first image of the video is on screen.
    var onReady: (() -> Void)?

    final class Coordinator { var observation: NSKeyValueObservation? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        if let onReady {
            context.coordinator.observation = view.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
                if change.newValue == true { DispatchQueue.main.async(execute: onReady) }
            }
        }
        view.controlsStyle = controls
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.observation = nil
        view.player = nil
    }
}

/// The video alone, whose size can be animated: its layer follows the view at once, without the movement of its own
/// that `AVPlayerView` adds.
struct VideoSurface: NSViewRepresentable {
    let player: AVPlayer
    /// The first image is on screen.
    var onReady: (() -> Void)?

    final class Surface: NSView {
        let video = AVPlayerLayer()
        var observation: NSKeyValueObservation?
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            video.videoGravity = .resize // the view already has the proportions of the video
            layer?.addSublayer(video)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.frame = bounds
            CATransaction.commit()
        }
        /// Clicks are for the page.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        if let onReady {
            view.observation = view.video.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
                if change.newValue == true { DispatchQueue.main.async(execute: onReady) }
            }
        }
        view.video.player = player
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { if view.video.player !== player { view.video.player = player } }
    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.observation = nil
        view.video.player = nil
    }
}

/// The blurred background of a vertical copy, moving with the video: the same image, small, blurred as in
/// `VerticalFraming`. A second player layer on the same player is not sure to show anything.
struct LiveBackdrop: NSViewRepresentable {
    let player: AVPlayer

    final class Surface: NSView {
        private let queue = DispatchQueue(label: "com.nadhir.dualstream.backdrop", qos: .userInitiated)
        private var timer: DispatchSourceTimer?
        private var output: AVPlayerItemVideoOutput?
        private weak var item: AVPlayerItem?
        /// Images drawn, for the tests.
        private(set) var drawn = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.contentsGravity = .resize // the view already has the proportions of the video
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func follow(_ player: AVPlayer) {
            guard let new = player.currentItem, new !== item else { return }
            stop()
            // Ordinary colours, also from an HDR game, as in the copy.
            let output = AVPlayerItemVideoOutput(outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180,
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
            output.suppressesPlayerRendering = false
            new.add(output)
            (item, self.output) = (new, output)
            let context = CIContext(options: [.cacheIntermediates: false])
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / 30, leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in
                let time = output.itemTime(forHostTime: CACurrentMediaTime())
                guard output.hasNewPixelBuffer(forItemTime: time), let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
                      let image = VerticalFraming.backdrop(CIImage(cvPixelBuffer: buffer), context: context) else { return }
                DispatchQueue.main.async {
                    guard let self, self.output === output else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.layer?.contents = image
                    CATransaction.commit()
                    self.drawn += 1
                }
            }
            timer.resume()
            self.timer = timer
        }

        func stop() {
            timer?.cancel()
            timer = nil
            if let output { item?.remove(output) }
            (output, item) = (nil, nil)
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.follow(player)
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { view.follow(player) }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.stop() }
}

// MARK: - Editing

/// Start and end of the part kept, in seconds.
struct TrimRange: Equatable {
    static let shortest = 1.0
    var start: Double, end: Double

    mutating func moveStart(to t: Double) { start = min(max(0, t), max(0, end - Self.shortest)) }
    mutating func moveEnd(to t: Double, duration: Double) { end = max(min(duration, t), min(duration, start + Self.shortest)) }
}

struct VideoEditorView: View {
    let url: URL
    /// Where the video comes from and goes back to.
    let stage: CaptureStage?
    /// The video leaves its place (true) or starts to go back (false).
    let onMove: (Bool) -> Void
    let onCancel: () -> Void, onSaved: (URL) -> Void
    @State private var player: AVPlayer?
    /// The video has its first image: before that, the page behind is still the one to see.
    @State private var isShown: Bool
    @State private var isOpen: Bool
    @State private var isPictureReady = false
    @State private var isClosing = false
    @State private var track: AVAssetTrack?
    @State private var duration = 0.0
    @State private var edit: VideoEdit
    @State private var tool: Tool
    /// Piece whose ends can be dragged.
    @State private var chosen = 0
    @State private var sounds: [AVAssetTrack] = []
    @State private var live = LiveLook()
    @State private var titlePicture: CGImage?
    @FocusState private var isTyping: Bool
    @State private var strip: [NSImage] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Width over height of the video.
    @State private var ratio: CGFloat = 16 / 9
    @State private var playhead = 0.0
    @State private var isPlaying = false
    @State private var saving: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var error: String?

    enum Tool: CaseIterable {
        case cut, format, speed, sound, title, look
        var name: LocalizedStringKey {
            switch self {
            case .cut: return "Découper"
            case .format: return "Format"
            case .speed: return "Vitesse"
            case .sound: return "Son"
            case .title: return "Texte"
            case .look: return "Image"
            }
        }
        var symbol: String {
            switch self {
            case .cut: return "scissors"
            case .format: return "crop"
            case .speed: return "speedometer"
            case .sound: return "speaker.wave.2"
            case .title: return "textformat"
            case .look: return "slider.horizontal.3"
            }
        }
    }

    /// `edit` and `tool`: how the page opens, for the tests.
    init(url: URL, edit: VideoEdit? = nil, tool: Tool = .cut, stage: CaptureStage? = nil, onMove: @escaping (Bool) -> Void = { _ in }, onCancel: @escaping () -> Void, onSaved: @escaping (URL) -> Void) {
        self.url = url
        self.onCancel = onCancel
        self.onSaved = onSaved
        self.stage = stage
        self.onMove = onMove
        _edit = State(initialValue: edit ?? VideoEdit(duration: 0))
        _tool = State(initialValue: tool)
        _isShown = State(initialValue: stage == nil)
        _isOpen = State(initialValue: stage == nil)
        // The same player: the image does not change on the way, nor on the way back.
        _player = State(initialValue: stage?.url == url ? stage?.player : nil)
        if let frame = stage?.frame, frame.height > 0 { _ratio = State(initialValue: frame.width / frame.height) }
    }

    private var isChanged: Bool { duration > 0 && edit.isChanged(duration: duration) }
    /// The bars never change size: the pictures and their handles do not move from one tool to the other.
    private static let topHeight: CGFloat = 38, bottomHeight: CGFloat = 166, gap: CGFloat = 12, widest: CGFloat = 1000

    var body: some View {
        GeometryReader { area in
            let shown = edit.format.canvas.map { $0.width / $0.height } ?? ratio
            // The bars are above and below the video: its title and its edges stay visible.
            let top = Self.topHeight + Self.gap, bottom = Self.bottomHeight + Self.gap
            let height = max(1, min(area.size.height - top - bottom, area.size.width / shown)), full = CGSize(width: height * shown, height: height)
            // Opening and closing: from the place of the video in the gallery, and back to it.
            let page = area.frame(in: .global), home = stage?.frame ?? .zero
            let isHome = !isOpen && !reduceMotion && home.height > 0
            let window = isHome ? home.size : full
            let shift = isHome ? CGSize(width: home.midX - page.midX, height: home.midY - page.midY) : CGSize(width: 0, height: (top - bottom) / 2)
            ZStack {
                picture(in: window, isFramed: edit.format != .original && !isHome)
                    .frame(width: window.width, height: window.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .onTapGesture { isTyping = false; togglePlay() }
                    .offset(shift)
                    .opacity(isShown && (isOpen || isHome) ? 1 : 0)
                VStack(spacing: 10) {
                    topBar.modifier(Entrance(isIn: isOpen, from: -14))
                    Spacer(minLength: 0)
                    if let error { Text(verbatim: error).font(.callout).padding(.horizontal, 14).padding(.vertical, 8).modifier(FloatingBar(radius: 16)) }
                    bottomBar.modifier(Entrance(isIn: isOpen, from: 20))
                }
                .allowsHitTesting(isOpen)
                .frame(width: min(area.size.width, Self.widest), height: area.size.height)
            }
            .frame(width: area.size.width, height: area.size.height)
            .animation(motion, value: edit.format)
            .animation(motion, value: edit.framing.style)
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
        .task(id: url) { await load() }
        .task(id: isPlaying) { await followPlayhead() }
        .task {
            // Never stuck on a video that does not come.
            try? await Task.sleep(nanoseconds: 400_000_000)
            if !Task.isCancelled { open() }
        }
        .onValueChange(of: edit) { show($0) }
        .onDisappear { release(); saving?.cancel() }
    }

    /// The player follows the choices at once; nothing is written before the copy.
    private func show(_ edit: VideoEdit) {
        guard let player, let item = player.currentItem, let first = edit.pieces.first, let last = edit.pieces.last else { return }
        item.audioMix = edit.mix(sounds, first: first, last: last, second: edit.speed)
        if isPlaying, player.rate != Float(edit.speed) { player.rate = Float(edit.speed) }
        if live.look != edit.look {
            live.look = edit.look
            if item.videoComposition == nil {
                let live = live
                item.videoComposition = AVMutableVideoComposition(asset: item.asset) { request in
                    request.finish(with: live.look.apply(to: request.sourceImage), context: nil)
                }
            } else if !isPlaying {
                // A paused image is only computed again for a new composition.
                item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition
            }
        }
        drawTitle(edit)
    }

    private func drawTitle(_ edit: VideoEdit) {
        let canvas = edit.format.canvas ?? CGSize(width: 1080 * ratio, height: 1080)
        titlePicture = edit.titlePicture(canvas)
    }

    /// The gallery takes its player back as it was.
    private func release() {
        player?.pause()
        player?.currentItem?.audioMix = nil
        player?.currentItem?.videoComposition = nil
    }

    private func openIfReady() { if isPictureReady, duration > 0 { open() } }

    private func open() {
        guard !isShown, !isClosing else { return }
        isShown = true
        onMove(true)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = true }
    }

    /// Back to the gallery, then `done`.
    private func close(_ done: @escaping () -> Void) {
        guard !isClosing else { return }
        isClosing = true
        release()
        guard stage != nil, isShown else { return done() }
        onMove(false)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = false }
        // The spring has come to rest: the video of the gallery takes over at the same place.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.22 : 0.7), execute: done)
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 1) }

    /// The framing is only a matter of size and place here, the same as `VerticalFraming` in the copy: the window closes
    /// around a video that goes on playing. Going through a new composition cut from one image to another.
    private func picture(in window: CGSize, isFramed: Bool) -> some View {
        let framing = edit.framing, isWhole = isFramed && framing.style == .whole
        let fit = min(window.width / ratio, window.height), cover = max(window.width / ratio, window.height)
        let height = isFramed && !isWhole ? cover : fit, width = height * ratio
        let shift = isFramed && !isWhole ? (width - window.width) * (0.5 - min(max(framing.position, 0), 1)) : 0
        return ZStack {
            // Until the first image of the moving background: close to it, from the pictures of the bar.
            if !strip.isEmpty {
                let near = duration > 0 ? Int(playhead / duration * Double(strip.count)) : 0
                Image(nsImage: strip[min(max(near, 0), strip.count - 1)]).resizable().scaledToFill()
                    .frame(width: window.width, height: window.height)
                    .blur(radius: window.width * 0.04, opaque: true).brightness(-0.12)
                    .opacity(isWhole ? 1 : 0)
            }
            if let player {
                LiveBackdrop(player: player).frame(width: cover * ratio, height: cover).opacity(isWhole ? 1 : 0)
                VideoSurface(player: player, onReady: { isPictureReady = true; openIfReady() }).frame(width: width, height: height).offset(x: shift)
            }
            if let titlePicture, isOpen { Image(decorative: titlePicture, scale: 1).resizable().scaledToFit().frame(width: window.width, height: window.height).allowsHitTesting(false) }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { cancel() } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 38, height: 38).modifier(FloatingBar(radius: 19)).contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            // While a title is written, Escape and the space bar belong to it.
            .keyboardShortcut(isTyping ? nil : .cancelAction)
            .help(L("Annuler")).accessibilityLabel(L("Annuler"))
            Button { isTyping = false; edit = VideoEdit(duration: duration); chosen = 0 } label: {
                Label("Rétablir l'original", systemImage: "arrow.uturn.backward").font(.callout.weight(.medium)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 14).frame(height: 38).modifier(FloatingBar(radius: 19)).contentShape(Capsule())
            }
            .buttonStyle(PressableStyle())
            .opacity(isChanged && saving == nil ? 1 : 0).disabled(!isChanged || saving != nil).accessibilityHidden(!isChanged || saving != nil)
            .animation(.easeOut(duration: 0.15), value: isChanged)
            Spacer()
            Button { save() } label: { Text("Enregistrer une copie") }
                .buttonStyle(WhitePillStyle())
                .disabled(saving != nil || !isChanged)
                .help(L("La vidéo d'origine n'est pas modifiée."))
        }
        .frame(height: Self.topHeight)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if saving != nil {
                ProgressView(value: progress) { Text("Enregistrement de la copie…") }.tint(.white).padding(.horizontal, 12)
            } else {
                options.frame(height: 34).frame(maxWidth: .infinity, alignment: .leading)
                timeline.frame(height: 44)
                tools.frame(height: 46)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.bottomHeight).frame(maxWidth: .infinity)
        .modifier(FloatingBar(radius: 16))
    }

    private var timeline: some View {
        HStack(spacing: 12) {
            Button { togglePlay() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.14), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            .keyboardShortcut(isTyping ? nil : KeyboardShortcut(.space, modifiers: []))
            .accessibilityLabel(isPlaying ? L("Pause") : L("Lire"))
            TrimBar(edit: $edit, chosen: $chosen, duration: duration, playhead: playhead, strip: strip, onDrag: preview, onRelease: snap)
            Text(verbatim: L("%@ sur %@", RecordingBadge.text(edit.length.rounded()), RecordingBadge.text(duration.rounded())))
                .font(.callout.weight(.medium).monospacedDigit()).fixedSize()
        }
    }

    private var tools: some View {
        HStack(spacing: 8) {
            ForEach(Tool.allCases, id: \.self) { t in
                Button { isTyping = false; tool = t } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol).font(.system(size: 15, weight: .medium)).frame(height: 18)
                        Text(t.name).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .foregroundStyle(tool == t ? Color.black : .white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(tool == t ? 1 : 0.1), in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityAddTraits(tool == t ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var options: some View {
        switch tool {
        case .cut:
            HStack(spacing: 10) {
                Button { cutHere() } label: { Label("Couper ici", systemImage: "scissors") }
                    .buttonStyle(EditorPillStyle()).disabled(!edit.canCut(at: playhead))
                Button { removeChosen() } label: { Label("Retirer ce morceau", systemImage: "trash") }
                    .buttonStyle(EditorPillStyle()).disabled(edit.pieces.count < 2)
                Text(edit.pieces.count < 2 ? "Placez la lecture, puis coupez." : "Cliquez sur un morceau pour le choisir.")
                    .font(.callout).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
            }
        case .format:
            HStack(spacing: 16) {
                SlidingPills(choice: $edit.format, values: [.original, .vertical, .square], titles: ["Format d'origine", "Vertical 9:16", "Carré 1:1"])
                if edit.format != .original {
                    SlidingPills(choice: $edit.framing.style, values: [.fill, .whole], titles: ["Remplir l'écran", "Image entière"])
                    if edit.framing.style == .fill {
                        Slider(value: $edit.framing.position, in: 0...1) { Text("Position") } minimumValueLabel: { Text("Gauche") } maximumValueLabel: { Text("Droite") }
                            .labelsHidden().tint(.white).font(.callout).frame(maxWidth: 300)
                    }
                }
            }
        case .speed:
            SlidingPills(choice: $edit.speed, values: VideoEdit.speeds,
                         titles: VideoEdit.speeds.map { "\($0.formatted(.number.locale(LanguageManager.shared.locale)))×" })
        case .sound:
            HStack(spacing: 14) {
                level("Volume", $edit.volume, 0...2).frame(maxWidth: 340).disabled(edit.isMuted).opacity(edit.isMuted ? 0.4 : 1)
                Button { edit.isMuted.toggle() } label: { Label("Muet", systemImage: "speaker.slash") }.buttonStyle(EditorPillStyle(isOn: edit.isMuted))
                    .accessibilityAddTraits(edit.isMuted ? .isSelected : [])
                Button { edit.fades.toggle() } label: { Text("Fondu au début et à la fin") }.buttonStyle(EditorPillStyle(isOn: edit.fades))
                    .disabled(edit.isMuted).accessibilityAddTraits(edit.fades ? .isSelected : [])
            }
            .disabled(sounds.isEmpty)
        case .title:
            HStack(spacing: 16) {
                TextField("Votre titre", text: Binding(get: { edit.title }, set: { edit.title = String($0.prefix(VideoEdit.longestTitle)) }))
                    .textFieldStyle(.plain).focused($isTyping)
                    .padding(.horizontal, 12).frame(maxWidth: 380).frame(height: 32)
                    .background(Color.white.opacity(0.12), in: Capsule(style: .circular))
                    .onSubmit { isTyping = false }.onExitCommand { isTyping = false }
                SlidingPills(choice: $edit.place, values: [.top, .middle, .bottom], titles: ["Haut", "Milieu", "Bas"])
            }
        case .look:
            HStack(spacing: 20) {
                level("Lumière", $edit.look.light, 0.5...1.5)
                level("Contraste", $edit.look.contrast, 0.5...1.5)
                level("Couleur", $edit.look.color, 0...2)
            }
        }
    }

    private func level(_ name: LocalizedStringKey, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(name).lineLimit(1).fixedSize()
            // Whole percents, so that 100 % is found again by hand.
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 * 100).rounded() / 100 }), in: range) { Text(name) }.labelsHidden().tint(.white)
            Text(verbatim: "\(Int((value.wrappedValue * 100).rounded())) %").monospacedDigit().frame(width: 48, alignment: .trailing)
        }
        .font(.callout)
    }

    /// A piece can only begin on a complete picture: the nearest one, there is one per second.
    private func cutHere() {
        guard let track else { return }
        let places = [playhead, playhead + 1].map { VideoEditor.keyframe(before: min($0, duration), in: track) }.filter { edit.canCut(at: $0) }
        guard let place = places.min(by: { abs($0 - playhead) < abs($1 - playhead) }) else { return }
        stop()
        edit.cut(at: place)
        chosen = edit.piece(at: place)
        seek(place)
    }

    private func removeChosen() {
        stop()
        edit.remove(chosen)
        chosen = min(chosen, edit.pieces.count - 1)
        seek(edit.pieces[chosen].start)
    }

    private func stop() { player?.pause(); isPlaying = false }

    private func load() async {
        let asset = AVURLAsset(url: url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds > 0, let video = try? await asset.loadTracks(withMediaType: .video).first else {
            error = VideoEditor.Failure.unreadable.localizedDescription
            return
        }
        track = video
        if let (size, turn) = try? await video.load(.naturalSize, .preferredTransform) {
            let shown = size.applying(turn)
            if shown.height != 0 { ratio = abs(shown.width / shown.height) }
        }
        duration = seconds
        if edit.pieces[0].end == 0 { edit.pieces = [TrimRange(start: 0, end: seconds)] }
        sounds = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if let player { playhead = player.currentTime().seconds } else { player = AVPlayer(playerItem: AVPlayerItem(asset: asset)) }
        show(edit)
        openIfReady()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 200, height: 112)
        generator.appliesPreferredTrackTransform = true
        for i in 0..<12 {
            guard let picture = try? await generator.image(at: CMTime(seconds: seconds * (Double(i) + 0.5) / 12, preferredTimescale: 600)).image, !Task.isCancelled else { continue }
            strip.append(NSImage(cgImage: picture, size: .zero))
        }
    }

    private func seek(_ seconds: Double, exact: Bool = true) {
        let slack = exact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 60_000), toleranceBefore: slack, toleranceAfter: slack)
        playhead = seconds
    }

    private func preview(_ seconds: Double) {
        isTyping = false
        stop()
        seek(seconds, exact: false)
    }

    /// The start goes to a place where the copy can really begin: what is shown is what is kept.
    private func snap(isStart: Bool) {
        if isStart, let track {
            let start = edit.pieces[chosen].start, limit = chosen > 0 ? edit.pieces[chosen - 1].end : 0
            var place = VideoEditor.keyframe(before: start, in: track)
            // That one belongs to the piece before: the next one, or no gap at all.
            if place < limit, start > limit { place = VideoEditor.keyframe(before: min(start + 1, duration), in: track) }
            if place > edit.pieces[chosen].end - TrimRange.shortest { place = limit }
            edit.moveStart(chosen, to: place)
        }
        let piece = edit.pieces[chosen]
        seek(isStart ? piece.start : max(piece.start, piece.end - 0.05))
    }

    private func togglePlay() {
        guard let player else { return }
        if isPlaying { return stop() }
        let now = player.currentTime().seconds
        if now >= (edit.pieces.last?.end ?? 0) - 0.1 { seek(edit.pieces[0].start) }
        else if let next = edit.pieces.first(where: { now < $0.end - 0.02 }), now < next.start - 0.05 { seek(next.start) }
        player.rate = Float(edit.speed)
        isPlaying = true
    }

    /// Goes over what was removed, and stops at the end of the last piece.
    private func followPlayhead() async {
        while isPlaying, !Task.isCancelled, let player {
            let now = player.currentTime().seconds, kept = edit.kept
            playhead = now
            if let i = kept.lastIndex(where: { now >= $0.start - 0.05 }), now >= kept[i].end - 0.02 {
                if i + 1 < kept.count {
                    await player.seek(to: CMTime(seconds: kept[i + 1].start, preferredTimescale: 60_000), toleranceBefore: .zero, toleranceAfter: .zero)
                } else {
                    stop()
                }
            }
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    private func cancel() {
        if let saving { saving.cancel() } else { stop(); close(onCancel) }
    }

    private func save() {
        isTyping = false
        stop()
        error = nil
        progress = 0
        var plain = VideoEdit(duration: duration)
        plain.pieces = edit.pieces
        let edit = edit, isOnlyCut = !edit.changesPicture && !edit.changesSound && !edit.isMuted
        plain.format = .vertical
        plain.framing = edit.framing
        let output = CaptureLibrary.copyURL(of: url, suffix: isOnlyCut ? L("(coupé)") : edit == plain ? L("(vertical)") : L("(modifié)"))
        saving = Task {
            do {
                try await VideoEditor.export(url, edit, as: output) { value in
                    Task { @MainActor in progress = value }
                }
                saving = nil
                close { onSaved(output) }
            } catch {
                saving = nil
                if !(error is CancellationError) { self.error = L("Impossible d'enregistrer la copie : %@", error.localizedDescription) }
            }
        }
    }
}

/// The bars come in once the video is on its way, and leave before it goes back.
private struct Entrance: ViewModifier {
    let isIn: Bool, from: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .offset(y: isIn || reduceMotion ? 0 : from)
            .opacity(isIn ? 1 : 0)
            .animation(isIn ? .easeOut(duration: 0.28).delay(reduceMotion ? 0 : 0.2) : .easeOut(duration: 0.12), value: isIn)
    }
}

/// Dark background of the controls laid over the video, readable on any picture.
private struct FloatingBar: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.white)
            .background(Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.88), in: RoundedRectangle(cornerRadius: radius, style: .circular))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .circular).strokeBorder(Color.white.opacity(0.1)))
    }
}

struct WhitePillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold)).foregroundStyle(.black)
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 16).frame(height: 38)
            // Grey, not see-through: the video must not show behind the words.
            .background(Color(white: isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5), in: Capsule(style: .circular))
    }
}

/// A choice of the editing page: white when it is on.
private struct EditorPillStyle: ButtonStyle {
    var isOn = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium)).lineLimit(1).fixedSize()
            .foregroundStyle(isOn ? Color.black : .white)
            .padding(.horizontal, 12).frame(height: 30)
            .background(Color.white.opacity(isOn ? 1 : configuration.isPressed ? 0.24 : 0.12), in: Capsule(style: .circular))
            .contentShape(Capsule(style: .circular))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Pictures of the video, its pieces, and the two ends of the chosen one to drag.
private struct TrimBar: View {
    @Binding var edit: VideoEdit
    @Binding var chosen: Int
    let duration: Double, playhead: Double
    let strip: [NSImage]
    let onDrag: (Double) -> Void
    let onRelease: (_ isStart: Bool) -> Void
    private static let handle: CGFloat = 14

    private var range: TrimRange { edit.pieces[min(chosen, edit.pieces.count - 1)] }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 2 * Self.handle), height = geo.size.height
            let scale = duration > 0 ? width / duration : 0
            let left = range.start * scale, right = range.end * scale
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(strip.enumerated()), id: \.offset) { _, picture in
                        Image(nsImage: picture).resizable().scaledToFill().frame(width: width / 12, height: height).clipped()
                    }
                }
                .frame(width: width, height: height, alignment: .leading)
                .background(Color.white.opacity(0.06))
                .overlay(alignment: .leading) {
                    // Dark where the video is removed, a line where it is only cut.
                    ZStack(alignment: .leading) {
                        ForEach(0...edit.pieces.count, id: \.self) { i in
                            let from = i == 0 ? 0 : edit.pieces[i - 1].end, to = i == edit.pieces.count ? duration : edit.pieces[i].start
                            Color.black.opacity(0.7).frame(width: max(0, (to - from) * scale)).offset(x: from * scale)
                            if i > 0, i < edit.pieces.count, to - from < 0.001 { Color.white.frame(width: 2).offset(x: from * scale - 1) }
                        }
                    }
                    .frame(width: width, alignment: .leading)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim")).onChanged { drag in
                    let time = min(max(0, (drag.location.x - Self.handle) / max(scale, 0.001)), duration)
                    chosen = edit.piece(at: time)
                    onDrag(min(max(time, range.start), range.end))
                })
                .accessibilityHidden(true)
                .offset(x: Self.handle)
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.yellow, lineWidth: 3)
                    .frame(width: right - left + 2 * Self.handle).offset(x: left).allowsHitTesting(false)
                Color.white.frame(width: 2).offset(x: Self.handle + min(max(playhead, 0), duration) * scale - 1).allowsHitTesting(false)
                handle("chevron.compact.left", L("Début de l'extrait")) { edit.moveStart(chosen, to: $0); onDrag(range.start) } step: { edit.moveStart(chosen, to: range.start + $0); onRelease(true) }
                    release: { onRelease(true) } time: { ($0 - Self.handle / 2) / scale }.offset(x: left)
                handle("chevron.compact.right", L("Fin de l'extrait")) { edit.moveEnd(chosen, to: $0, duration: duration); onDrag(range.end) } step: { edit.moveEnd(chosen, to: range.end + $0, duration: duration); onRelease(false) }
                    release: { onRelease(false) } time: { ($0 - Self.handle * 1.5) / scale }.offset(x: right + Self.handle)
            }
            .coordinateSpace(name: "trim")
        }
        .disabled(duration == 0)
    }

    private func handle(_ symbol: String, _ name: String, move: @escaping (Double) -> Void, step: @escaping (Double) -> Void,
                        release: @escaping () -> Void, time: @escaping (CGFloat) -> Double) -> some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
            .frame(width: Self.handle).frame(maxHeight: .infinity)
            .background(Color.yellow, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim")).onChanged { move(time($0.location.x)) }.onEnded { _ in release() })
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(RecordingBadge.text(name == L("Début de l'extrait") ? range.start : range.end))
            .accessibilityAdjustableAction { step($0 == .increment ? 1.05 : -1) }
    }
}

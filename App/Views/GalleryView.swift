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
            if item.isVideo { Button { isEditing = true } label: { Label("Raccourcir", systemImage: "scissors") } }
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

// MARK: - Cutting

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
    @State private var range = TrimRange(start: 0, end: 0)
    @State private var strip: [NSImage] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVertical: Bool
    /// Width over height of the video.
    @State private var ratio: CGFloat = 16 / 9
    @State private var framing = VerticalFraming()
    @State private var playhead = 0.0
    @State private var isPlaying = false
    @State private var saving: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var error: String?

    init(url: URL, isVertical: Bool = false, stage: CaptureStage? = nil, onMove: @escaping (Bool) -> Void = { _ in }, onCancel: @escaping () -> Void, onSaved: @escaping (URL) -> Void) {
        self.url = url
        self.onCancel = onCancel
        self.onSaved = onSaved
        self.stage = stage
        self.onMove = onMove
        _isVertical = State(initialValue: isVertical)
        _isShown = State(initialValue: stage == nil)
        _isOpen = State(initialValue: stage == nil)
        // The same player: the image does not change on the way, nor on the way back.
        _player = State(initialValue: stage?.url == url ? stage?.player : nil)
        if let frame = stage?.frame, frame.height > 0 { _ratio = State(initialValue: frame.width / frame.height) }
    }

    private var isCut: Bool { range.start > 0.01 || range.end < duration - 0.01 }

    var body: some View {
        GeometryReader { area in
            let shown = isVertical ? VerticalFraming.size.width / VerticalFraming.size.height : ratio
            // A tall video is too narrow for the bars: they go around it, over the whole page.
            let isTall = shown < 1.2
            // The bars keep the place they have over the original video: the pictures and their handles never move.
            let original = min(area.size.height, area.size.width / ratio), isOver = ratio >= 1.2
            let barWidth = isOver ? original * ratio - 28 : area.size.width, barBottom = isOver ? (area.size.height - original) / 2 + 14 : 0
            let top: CGFloat = isTall ? 54 : 0, bottom: CGFloat = isVertical ? barBottom + 122 : isTall ? 78 : 0
            let height = max(1, min(area.size.height - top - bottom, area.size.width / shown)), full = CGSize(width: height * shown, height: height)
            // Opening and closing: from the place of the video in the gallery, and back to it.
            let page = area.frame(in: .global), home = stage?.frame ?? .zero
            let isHome = !isOpen && !reduceMotion && home.height > 0
            let window = isHome ? home.size : full
            let shift = isHome ? CGSize(width: home.midX - page.midX, height: home.midY - page.midY) : CGSize(width: 0, height: (top - bottom) / 2)
            ZStack {
                picture(in: window, isVertical: isVertical && !isHome)
                    .frame(width: window.width, height: window.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .onTapGesture { togglePlay() }
                    .offset(shift)
                    .opacity(isShown && (isOpen || isHome) ? 1 : 0)
                VStack(spacing: 10) {
                    topBar.modifier(Entrance(isIn: isOpen, from: -14))
                    Spacer(minLength: 0)
                    if let error { Text(verbatim: error).font(.callout).padding(.horizontal, 14).padding(.vertical, 8).modifier(FloatingBar(radius: 16)) }
                    bottomBar.modifier(Entrance(isIn: isOpen, from: 20))
                }
                .allowsHitTesting(isOpen)
                .padding(.top, isTall ? 0 : barBottom).padding(.bottom, barBottom)
                .frame(width: barWidth, height: area.size.height)
            }
            .frame(width: area.size.width, height: area.size.height)
            .animation(motion, value: isVertical)
            .animation(motion, value: framing.style)
            .animation(motion, value: saving != nil)
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
        .task(id: url) { await load() }
        .task(id: isPlaying) { await followPlayhead() }
        .task {
            // Never stuck on a video that does not come.
            try? await Task.sleep(nanoseconds: 400_000_000)
            if !Task.isCancelled { open() }
        }
        .onDisappear { player?.pause(); saving?.cancel() }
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
        guard stage != nil, isShown else { return done() }
        onMove(false)
        withAnimation(motion ?? .easeOut(duration: 0.2)) { isOpen = false }
        // The spring has come to rest: the video of the gallery takes over at the same place.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.22 : 0.7), execute: done)
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 1) }

    /// The framing is only a matter of size and place here, the same as `VerticalFraming` in the copy: the window closes
    /// around a video that goes on playing. Going through a new composition cut from one image to another.
    private func picture(in window: CGSize, isVertical: Bool) -> some View {
        let isWhole = isVertical && framing.style == .whole
        let fit = min(window.width / ratio, window.height), cover = max(window.width / ratio, window.height)
        let height = isVertical && !isWhole ? cover : fit, width = height * ratio
        let shift = isVertical && !isWhole ? (width - window.width) * (0.5 - min(max(framing.position, 0), 1)) : 0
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
        }
    }

    private var topBar: some View {
        ZStack {
            SlidingPills(choice: $isVertical, values: [false, true], titles: ["Format d'origine", "Vertical 9:16"], isFilled: false)
                .padding(4)
                .modifier(FloatingBar(radius: 19))
                .disabled(saving != nil)
            HStack {
                Button { cancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 38, height: 38).modifier(FloatingBar(radius: 19)).contentShape(Circle())
                }
                .buttonStyle(PressableStyle())
                .keyboardShortcut(.cancelAction)
                .help(L("Annuler")).accessibilityLabel(L("Annuler"))
                Spacer()
                Button { save() } label: { Text("Enregistrer une copie") }
                    .buttonStyle(WhitePillStyle())
                    .disabled(saving != nil || duration == 0 || !(isCut || isVertical))
                    .help(L("La vidéo d'origine n'est pas modifiée."))
            }
        }
    }

    private var bottomBar: some View {
        let showsFraming = isVertical && saving == nil
        return VStack(spacing: 0) {
            // Always there, with no height when unused. The bar opens upwards first, then the row comes in; it leaves
            // before the bar closes, so that its buttons are never seen cut in two.
            framingRow
                .offset(y: showsFraming || reduceMotion ? 0 : 8)
                .opacity(showsFraming ? 1 : 0)
                .animation(showsFraming ? .easeOut(duration: 0.25).delay(reduceMotion ? 0 : 0.18) : .easeOut(duration: 0.1), value: showsFraming)
                .padding(.bottom, 10)
                .frame(height: showsFraming ? 44 : 0, alignment: .bottom)
                .disabled(!showsFraming).accessibilityHidden(!showsFraming)
            HStack(spacing: 12) {
                if saving != nil {
                    ProgressView(value: progress) { Text("Enregistrement de la copie…") }.tint(.white)
                } else {
                    Button { togglePlay() } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill").frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.14), in: Circle()).contentShape(Circle())
                    }
                    .buttonStyle(PressableStyle())
                    .keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(isPlaying ? L("Pause") : L("Lire"))
                    TrimBar(range: $range, duration: duration, playhead: playhead, strip: strip, onDrag: preview, onRelease: snap)
                    Text(verbatim: L("%@ sur %@", RecordingBadge.text((range.end - range.start).rounded()), RecordingBadge.text(duration.rounded())))
                        .font(.callout.weight(.medium).monospacedDigit()).fixedSize()
                }
            }
            .frame(height: 44)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .modifier(FloatingBar(radius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .circular))
    }

    private var framingRow: some View {
        HStack(spacing: 20) {
            SlidingPills(choice: $framing.style, values: [.fill, .whole], titles: ["Remplir l'écran", "Image entière"])
            Spacer(minLength: 0)
            Slider(value: $framing.position, in: 0...1) { Text("Position") } minimumValueLabel: { Text("Gauche") } maximumValueLabel: { Text("Droite") }
                .labelsHidden().tint(.white).font(.callout).frame(maxWidth: 320)
                // Nothing to move when the whole picture is kept.
                .opacity(framing.style == .fill ? 1 : 0).disabled(framing.style != .fill).accessibilityHidden(framing.style != .fill)
        }
        .frame(height: 34)
    }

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
        range = TrimRange(start: 0, end: seconds)
        if let player { playhead = player.currentTime().seconds } else { player = AVPlayer(playerItem: AVPlayerItem(asset: asset)) }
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
        player?.pause()
        isPlaying = false
        seek(seconds, exact: false)
    }

    /// The start goes to a place where the copy can really begin: what is shown is what is kept.
    private func snap(isStart: Bool) {
        if isStart, let track { range.start = min(VideoEditor.keyframe(before: range.start, in: track), range.start) }
        seek(isStart ? range.start : max(range.start, range.end - 0.05))
    }

    private func togglePlay() {
        guard let player else { return }
        if isPlaying { player.pause(); isPlaying = false; return }
        let now = player.currentTime().seconds
        if now < range.start - 0.05 || now >= range.end - 0.1 { seek(range.start) }
        player.play()
        isPlaying = true
    }

    private func followPlayhead() async {
        while isPlaying, !Task.isCancelled, let player {
            playhead = player.currentTime().seconds
            if playhead >= range.end - 0.02 {
                player.pause()
                isPlaying = false
            }
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    private func cancel() {
        if let saving { saving.cancel() } else { player?.pause(); isPlaying = false; close(onCancel) }
    }

    private func save() {
        player?.pause()
        isPlaying = false
        error = nil
        progress = 0
        let vertical = isVertical ? framing : nil
        let output = CaptureLibrary.copyURL(of: url, suffix: isVertical ? L("(vertical)") : L("(coupé)"))
        saving = Task {
            do {
                try await VideoEditor.export(url, from: range.start, to: range.end, vertical: vertical, as: output) { value in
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

/// Pictures of the video with the two ends to drag.
private struct TrimBar: View {
    @Binding var range: TrimRange
    let duration: Double, playhead: Double
    let strip: [NSImage]
    let onDrag: (Double) -> Void
    let onRelease: (_ isStart: Bool) -> Void
    private static let handle: CGFloat = 14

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
                .overlay(alignment: .leading) { Color.black.opacity(0.65).frame(width: left) }
                .overlay(alignment: .trailing) { Color.black.opacity(0.65).frame(width: max(0, width - right)) }
                .offset(x: Self.handle)
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.yellow, lineWidth: 3)
                    .frame(width: right - left + 2 * Self.handle).offset(x: left).allowsHitTesting(false)
                Color.white.frame(width: 2).offset(x: Self.handle + min(max(playhead, range.start), range.end) * scale - 1).allowsHitTesting(false)
                handle("chevron.compact.left", L("Début de l'extrait")) { range.moveStart(to: $0); onDrag(range.start) } step: { range.moveStart(to: range.start + $0); onRelease(true) }
                    release: { onRelease(true) } time: { ($0 - Self.handle / 2) / scale }.offset(x: left)
                handle("chevron.compact.right", L("Fin de l'extrait")) { range.moveEnd(to: $0, duration: duration); onDrag(range.end) } step: { range.moveEnd(to: range.end + $0, duration: duration); onRelease(false) }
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

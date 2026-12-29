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
    /// Several captures are being chosen: a click adds or removes one.
    @State private var isChoosing = false
    @State private var chosen = Set<CaptureItem>()
    /// Last one clicked: Shift takes all those from there.
    @State private var anchor: CaptureItem?
    @State private var deleting: [CaptureItem] = []
    /// Being given to the phone.
    @State private var sending: [CaptureItem] = []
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

    /// From one to the other, both included, whichever comes first.
    static func range(from start: CaptureItem?, to end: CaptureItem, in items: [CaptureItem]) -> [CaptureItem] {
        guard let to = items.firstIndex(of: end) else { return [] }
        let from = start.flatMap(items.firstIndex(of:)) ?? to
        return Array(items[min(from, to)...max(from, to)])
    }

    /// In the order of the list.
    private var chosenItems: [CaptureItem] { shown.filter(chosen.contains) }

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
                editor(of: selected).id(selected.url).transition(.identity)
            }
        }
        .onValueChange(of: isEditing) {
            isViewing = $0 || isChoosing
            if !$0 { isAway = false; isLent = false }
        }
        .onValueChange(of: isChoosing) { isViewing = $0 || isEditing }
        .onDisappear { isViewing = false }
        .onValueChange(of: console) { _ in keepSelection() }
        .onValueChange(of: kind) { _ in keepSelection() }
        .task(id: folder) { await reload() }
        .task(id: link) { await followLink() }
        .onReceive(NotificationCenter.default.publisher(for: .captureSaved)) { _ in Task { await reload() } }
        // Files may have been moved in the Finder meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await reload() } }
        .confirmationDialog(deleting.count > 1 ? L("Placer %ld captures dans la corbeille ?", deleting.count) : L("Placer cette capture dans la corbeille ?"),
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }), presenting: deleting) { items in
            Button("Placer dans la corbeille", role: .destructive) { trash(items) }
        } message: { items in if items.count == 1 { Text(verbatim: items[0].url.lastPathComponent) } }
        .sheet(isPresented: Binding(get: { !sending.isEmpty }, set: { if !$0 { sending = [] } })) {
            PhoneShareView(files: sending.map(\.url), cards: sending.map(PhoneShare.card)) { sending = [] }
        }
        .alert(L("Impossible de supprimer la capture"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(verbatim: error ?? "") }
    }

    @ViewBuilder private func editor(of item: CaptureItem) -> some View {
        let onMove = { (opens: Bool) in
            isAway = opens
            if opens { isLent = true }
        }
        let onSaved = { (url: URL) in
            isEditing = false
            Task { await reload(selecting: url) }
        }
        if item.isVideo { VideoEditorView(url: item.url, stage: stage, onMove: onMove, onCancel: { isEditing = false }, onSaved: onSaved) } else {
            PhotoEditorView(url: item.url, stage: stage, others: (items ?? []).filter { $0.canBeDrawnOn && $0 != item }.map(\.url), onMove: onMove, onCancel: { isEditing = false }, onSaved: onSaved)
        }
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
                HStack(spacing: 3) {
                    if isChoosing {
                        Button { choose(shown) } label: { Text("Tout sélectionner") }
                            .buttonStyle(PillStyle()).disabled(chosen.count == shown.count)
                            .transition(.opacity)
                    } else if consoles.count > 1 {
                        consoleMenu.transition(.opacity)
                    }
                    Spacer(minLength: 0)
                    Button { isChoosing ? stopChoosing() : choose([]) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isChoosing ? "checkmark" : "checkmark.circle").font(.system(size: 12, weight: .semibold))
                            Text(isChoosing ? "Terminer" : "Sélectionner")
                        }
                        .contentTransition(.opacity)
                    }
                    .buttonStyle(PillStyle(isOn: isChoosing))
                    .help(L("Sélectionner plusieurs captures (⌘ clic ou ⇧ clic)"))
                }
                .frame(height: 30)
                .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: isChoosing)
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
        // On one of the chosen ones, the menu is for all of them.
        let targets = chosen.contains(item) ? chosenItems : [item]
        return Button { click(item, NSApp.currentEvent?.modifierFlags ?? []) } label: { CaptureTile(item: item, isSelected: isChoosing ? chosen.contains(item) : item == selected, isChoosing: isChoosing) }
            .buttonStyle(.plain)
            .contextMenu {
                ShareLink(items: targets.map(\.url)) { Text("Partager…") }
                Button("Envoyer au téléphone…") { sending = targets }
                Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url)) }
                Divider()
                Button("Placer dans la corbeille…", role: .destructive) { deleting = targets }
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
                    if isChoosing {
                        Text(chosen.isEmpty ? L("Cliquez sur les captures que vous voulez") : chosen.count == 1 ? L("1 capture sélectionnée") : L("%ld captures sélectionnées", chosen.count))
                            .font(.headline).lineLimit(1).monospacedDigit()
                    } else { VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: selected.kindName + ", " + selected.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(languageManager.locale)))
                            .font(.headline)
                        Text(verbatim: selected.console).foregroundStyle(.secondary)
                    }
                    .contentTransition(.opacity)
                    .lineLimit(1) }
                    Spacer(minLength: 12)
                    if isChoosing { chosenActions } else { actions(selected) }
                }
            }
            .padding([.vertical, .trailing], 20).padding(.leading, Self.lineGap)
            .background { arrowKeys }
        }
    }

    private func actions(_ item: CaptureItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ShareLink(item: item.url) { Label("Partager", systemImage: "square.and.arrow.up") }
            phoneButton([item])
            if item.isVideo || item.canBeDrawnOn { Button { isEditing = true } label: { Label("Modifier", systemImage: "paintbrush.pointed") } }
            Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Label { Text(verbatim: "Finder") } icon: { Image(systemName: "folder") } }
                .help(L("Afficher dans le Finder")).accessibilityLabel(L("Afficher dans le Finder"))
            Button { deleting = [item] } label: { Label("Supprimer", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: .command)
                .help(L("Placer dans la corbeille"))
        }
        .buttonStyle(RoundActionStyle())
        .fixedSize()
    }

    private func phoneButton(_ items: [CaptureItem]) -> some View {
        Button { sending = items } label: { Label("Téléphone", systemImage: "iphone") }
            .help(L("Envoyer au téléphone avec un code QR"))
    }

    private var chosenActions: some View {
        let items = chosenItems
        return HStack(alignment: .top, spacing: 14) {
            ShareLink(items: items.map(\.url)) { Label("Partager", systemImage: "square.and.arrow.up") }
            phoneButton(items)
            Button { NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url)) } label: { Label { Text(verbatim: "Finder") } icon: { Image(systemName: "folder") } }
                .help(L("Afficher dans le Finder")).accessibilityLabel(L("Afficher dans le Finder"))
            Button { deleting = items } label: { Label("Supprimer", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: .command)
                .help(L("Placer dans la corbeille"))
        }
        .buttonStyle(RoundActionStyle())
        .fixedSize()
        .disabled(items.isEmpty)
        .opacity(items.isEmpty ? 0.4 : 1)
    }

    /// The arrows go through the list.
    private var arrowKeys: some View {
        ZStack {
            ForEach([KeyEquivalent.leftArrow, .upArrow], id: \.character) { key in Button("") { step(-1) }.keyboardShortcut(key, modifiers: []) }
            ForEach([KeyEquivalent.rightArrow, .downArrow], id: \.character) { key in Button("") { step(1) }.keyboardShortcut(key, modifiers: []) }
            Button("") { choose(shown) }.keyboardShortcut("a", modifiers: .command)
            if isChoosing { Button("") { stopChoosing() }.keyboardShortcut(.cancelAction) }
        }
        .disabled(isEditing)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func step(_ by: Int) {
        guard let selected, let i = shown.firstIndex(of: selected), shown.indices.contains(i + by) else { return }
        select(shown[i + by], plays: false)
    }

    /// ⌘ adds one, ⇧ all those in between, as in the Finder. Both start a choice of several.
    private func click(_ item: CaptureItem, _ keys: NSEvent.ModifierFlags) {
        if keys.contains(.shift) {
            choose(Self.range(from: isChoosing ? anchor : selected, to: item, in: shown))
        } else if isChoosing {
            withAnimation(.easeOut(duration: 0.15)) { if chosen.remove(item) == nil { chosen.insert(item) } }
        } else if keys.contains(.command) {
            choose([selected, item].compactMap { $0 })
        } else {
            return select(item, plays: true)
        }
        anchor = item
        select(item, plays: false)
    }

    private func choose(_ items: [CaptureItem]) {
        withAnimation(.easeOut(duration: 0.15)) {
            isChoosing = true
            chosen.formUnion(items)
        }
    }

    private func stopChoosing() {
        withAnimation(.easeOut(duration: 0.15)) { (isChoosing, chosen, anchor) = (false, [], nil) }
    }

    private func select(_ item: CaptureItem, plays: Bool) {
        guard item != selected else { return }
        playsAtOnce = plays
        withAnimation(.easeInOut(duration: 0.2)) { selected = item }
    }

    private func keepSelection() {
        let after = shown
        // Never something out of sight: it could be deleted without being seen.
        chosen.formIntersection(after)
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
        chosen.formIntersection(found)
        if found.isEmpty { stopChoosing() }
        if let console, !found.contains(where: { $0.console == console }) { self.console = nil }
        let next = Self.selection(selected, before: before, after: shown)
        guard next != selected else { return }
        playsAtOnce = false
        isEditing = false
        selected = next
    }

    /// Replaced in the tests, which leave the Trash alone.
    static var toTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    private func trash(_ unwanted: [CaptureItem]) {
        var gone = Set<CaptureItem>(), failure: Error?
        for item in unwanted {
            do {
                try Self.toTrash(item.url)
                gone.insert(item)
            } catch { failure = error }
        }
        if gone.count > 1 { stopChoosing() }
        replace(with: (items ?? []).filter { !gone.contains($0) })
        if let failure { error = failure.localizedDescription }
    }
}

extension CaptureItem {
    /// A picture that does not move.
    var canBeDrawnOn: Bool { !isVideo && url.pathExtension.lowercased() != "gif" }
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
enum Thumbnails {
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
    var isChoosing = false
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
            .overlay(alignment: .topTrailing) {
                if isChoosing {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette).foregroundStyle(.white, isSelected ? Color.appAccent : .white)
                        .font(.system(size: 17, weight: .semibold)).shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(6).transition(.opacity)
                }
            }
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
    /// Where the capsule was: the edge in front leaves first, the one behind catches up.
    @State private var last: Int?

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
                if let chosen = values.firstIndex(of: choice), let place = places[chosen].map({ area[$0] }) {
                    let goesRight = chosen > last ?? chosen
                    HStack(spacing: 6) { ForEach(values.indices, id: \.self) { label($0).foregroundStyle(Color.black) } }
                        .frame(width: area.size.width, height: area.size.height)
                        .background(Color.white)
                        .mask {
                            Capsule(style: .circular)
                                .padding(.leading, place.minX).animation(edge(isFront: !goesRight), value: choice)
                                .padding(.trailing, area.size.width - place.maxX).animation(edge(isFront: goesRight), value: choice)
                        }
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(MovesAsOne())
        .onAppear { last = values.firstIndex(of: choice) }
        .onValueChange(of: choice) { last = values.firstIndex(of: $0) }
    }

    private func edge(isFront: Bool) -> Animation? {
        reduceMotion ? nil : isFront ? .spring(response: 0.3, dampingFraction: 0.84) : .spring(response: 0.46, dampingFraction: 0.86)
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
struct MovesAsOne: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.geometryGroup() } else { content }
    }
}

struct PillPlaces: PreferenceKey {
    static let defaultValue: [Int: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

/// The same capsule as the filters; white when what it starts is going on.
struct PillStyle: ButtonStyle {
    var isOn = false
    func makeBody(configuration: Configuration) -> some View { Content(configuration: configuration, isOn: isOn) }

    private struct Content: View {
        let configuration: Configuration
        let isOn: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.callout.weight(.medium)).lineLimit(1).fixedSize()
                .foregroundStyle(isOn ? Color.black : .white)
                .padding(.horizontal, 12).frame(height: 30)
                .background(Capsule(style: .circular).fill(Color.white.opacity(isOn ? (isHovered ? 0.88 : 1) : (isHovered && isEnabled ? 0.2 : 0.12))))
                .contentShape(Capsule(style: .circular))
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .onHover { isHovered = $0 }
        }
    }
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
            if let picture = content.picture, content.url.pathExtension.lowercased() == "gif" {
                MovingPicture(picture: picture)
            } else if let picture = content.picture {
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

/// A GIF, moving.
private struct MovingPicture: NSViewRepresentable {
    let picture: NSImage
    final class Frame: NSImageView {
        /// The page gives the size, not the picture.
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    }
    func makeNSView(context: Context) -> Frame {
        let view = Frame()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.image = picture
        return view
    }
    func updateNSView(_ view: Frame, context: Context) { if view.image !== picture { view.image = picture } }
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

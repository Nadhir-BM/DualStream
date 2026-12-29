import SwiftUI
import AppKit

private struct StreamWindowReader: NSViewRepresentable {
    let onWindowResolved: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowTrackingNSView()
        view.onWindowChanged = onWindowResolved
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let tracking = nsView as? WindowTrackingNSView {
            tracking.onWindowChanged = onWindowResolved
        }
    }

    private final class WindowTrackingNSView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let win = window
            DispatchQueue.main.async { [weak self] in
                self?.onWindowChanged?(win)
            }
        }
    }
}

/// Makes the green title-bar button put the game in full screen instead of only enlarging the
/// window. SwiftUI creates the single `Window` scene with `.fullScreenNone` (and re-applies it after
/// every transition), so the zoom button only maximises the window and is disabled once in full
/// screen. The window is marked as a full-screen primary window again on each transition, and the
/// button is routed to `toggleFullScreen(_:)` on the stream window itself (in full screen the button
/// lives in a separate title-bar window).
@MainActor
final class StreamFullScreenButton: NSObject {
    static let shared = StreamFullScreenButton()

    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []

    func attach(_ newWindow: NSWindow?) {
        guard let newWindow, newWindow !== window else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        window = newWindow
        Self.allowFullScreen(newWindow)
        if let zoom = newWindow.standardWindowButton(.zoomButton) {
            zoom.target = self
            zoom.action = #selector(toggleFullScreen(_:))
        }
        let names: [Notification.Name] = [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResizeNotification
        ]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: newWindow, queue: .main) { note in
                guard let win = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { Self.allowFullScreen(win) }
            })
        }
    }

    @objc private func toggleFullScreen(_ sender: Any?) {
        toggle()
    }

    func toggle() {
        guard let window else { return }
        Self.allowFullScreen(window)
        window.toggleFullScreen(nil)
    }

    private static func allowFullScreen(_ window: NSWindow) {
        guard !MiniWindow.shared.isActive else { return }
        window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone])
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.standardWindowButton(.zoomButton)?.isEnabled = true
    }
}

/// Buttons of the panel over the game.
public enum StreamButton: String, Codable, CaseIterable, Sendable {
    case sound, microphone, refresh, screenshot, record, replay, ps, fullScreen, format, mini, rest, quit

    /// Icon and name in the settings; over the game they follow what the button does next.
    var icon: String {
        switch self {
        case .sound: return "speaker.wave.2.fill"
        case .microphone: return "mic.fill"
        case .refresh: return "arrow.clockwise"
        case .screenshot: return "camera.fill"
        case .record: return "record.circle"
        case .replay: return "gobackward.30"
        case .ps: return "playstation.logo"
        case .fullScreen: return "arrow.up.left.and.arrow.down.right"
        case .format: return "aspectratio"
        case .mini: return "pip.enter"
        case .rest: return "moon.zzz.fill"
        case .quit: return "xmark"
        }
    }

    var label: String {
        switch self {
        case .sound: return "Son"
        case .microphone: return "Micro"
        case .refresh: return "Rafraîchir"
        case .screenshot: return "Capture"
        case .record: return "Filmer"
        case .replay: return "30 s"
        case .ps: return "PS"
        case .fullScreen: return "Plein écran"
        case .format: return "Format"
        case .mini: return "Mini"
        case .rest: return "Repos"
        case .quit: return "Quitter"
        }
    }
}

/// The player's own panel: which buttons, in which order, on which side of the picture.
public struct StreamBar: Codable, Equatable, Sendable {
    public enum Place: String, Codable, CaseIterable, Sendable {
        case bottom, top, left, right
        var title: String {
            switch self {
            case .bottom: return "Bas"
            case .top: return "Haut"
            case .left: return "Gauche"
            case .right: return "Droite"
            }
        }
        var isSide: Bool { self == .left || self == .right }
        var alignment: Alignment {
            switch self {
            case .bottom: return .bottom
            case .top: return .top
            case .left: return .leading
            case .right: return .trailing
            }
        }
    }

    public var place = Place.bottom
    /// Every button, those out of the panel too: they keep their place.
    public private(set) var order = StreamButton.allCases
    public private(set) var hidden = Set<StreamButton>()

    public init() {}

    var shown: [StreamButton] { order.filter { !hidden.contains($0) } }

    /// Without "Quit", a full-screen game would have no visible way out.
    mutating func toggle(_ button: StreamButton) {
        guard button != .quit else { return }
        if hidden.remove(button) == nil { hidden.insert(button) }
    }

    /// `button` takes the place of `other`; the ones in between make room.
    mutating func move(_ button: StreamButton, to other: StreamButton) {
        guard button != other, let from = order.firstIndex(of: button), let to = order.firstIndex(of: other) else { return }
        order.remove(at: from)
        order.insert(button, at: to)
    }

    mutating func shift(_ button: StreamButton, by step: Int) {
        let shown = shown
        guard let i = shown.firstIndex(of: button), shown.indices.contains(i + step) else { return }
        move(button, to: shown[i + step])
    }

    private enum CodingKeys: String, CodingKey { case place, order, hidden }

    /// Buttons of a later version are ignored; those added since the file was written come before the last one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        place = (try? c.decode(Place.self, forKey: .place)) ?? .bottom
        hidden = Set(((try? c.decode([String].self, forKey: .hidden)) ?? []).compactMap(StreamButton.init(rawValue:))).subtracting([.quit])
        var known: [StreamButton] = []
        for button in ((try? c.decode([String].self, forKey: .order)) ?? []).compactMap(StreamButton.init(rawValue:)) where !known.contains(button) { known.append(button) }
        guard !known.isEmpty else { return }
        known.insert(contentsOf: StreamButton.allCases.filter { !known.contains($0) }, at: known.count - 1)
        order = known
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(place, forKey: .place)
        try c.encode(order, forKey: .order)
        try c.encode(order.filter(hidden.contains), forKey: .hidden)
    }
}

/// Panel at one edge of the game, like the console's own: measurements, then large buttons with their names.
/// Nothing is on the picture until the pointer reaches that edge.
struct StreamPanel: View {
    struct Item: Identifiable {
        let icon: String, label: String
        /// Longer name, for the tooltip and VoiceOver.
        let name: String
        var isQuit = false
        let action: () -> Void
        var id: String { name }
    }

    let console: String
    let isStreaming: Bool
    /// nil when the statistics are turned off.
    let rate: String?
    var rateHelp = ""
    let loss: Double
    let details: [String]
    let buttons: [Item]
    var place = StreamBar.Place.bottom

    static func warns(loss: Double) -> Bool { loss >= 1 }
    private var warningColor: Color { loss < 3 ? .yellow : .orange }

    /// The same for any edge.
    static func isReached(_ point: CGPoint, in size: CGSize, place: StreamBar.Place, isOpen: Bool) -> Bool {
        switch place {
        case .bottom: return isReached(y: point.y, height: size.height, isOpen: isOpen)
        case .top: return isReached(y: size.height - point.y, height: size.height, isOpen: isOpen)
        case .left: return size.width > 0 && point.x <= (isOpen ? 210 : 70)
        case .right: return size.width > 0 && point.x >= size.width - (isOpen ? 210 : 70)
        }
    }

    /// The pointer opens the panel near the bottom, and keeps it open anywhere over it.
    static func isReached(y: CGFloat, height: CGFloat, isOpen: Bool) -> Bool {
        height > 0 && y >= height - (isOpen ? 150 : 90)
    }

    @ViewBuilder private var content: some View {
        if place.isSide {
            VStack(spacing: 16) {
                sideState
                // One column, then two, then without the names when the window is low.
                ViewThatFits(in: .vertical) {
                    columns(1, named: true)
                    columns(2, named: true)
                    columns(2, named: false)
                }
            }
            .padding(.vertical, 24)
            .padding(place == .left ? .leading : .trailing, 14)
            .padding(place == .left ? .trailing : .leading, 44)
            .frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 14) {
                if place == .bottom { state }
                HStack(alignment: .top, spacing: 0) { ForEach(buttons) { PanelButton(item: $0) } }
                if place == .top { state }
            }
            .padding(place == .bottom ? .top : .bottom, 56)
            .padding(place == .bottom ? .bottom : .top, 20)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
        }
    }

    private func columns(_ count: Int, named: Bool) -> some View {
        let height = (buttons.count + count - 1) / count
        return HStack(alignment: .top, spacing: 0) {
            ForEach(0..<count, id: \.self) { column in
                VStack(spacing: 10) { ForEach(buttons.dropFirst(column * height).prefix(height)) { PanelButton(item: $0, isNamed: named) } }
            }
        }
    }

    private var startPoint: UnitPoint {
        switch place { case .bottom: return .top; case .top: return .bottom; case .left: return .trailing; case .right: return .leading }
    }
    private var endPoint: UnitPoint {
        switch place { case .bottom: return .bottom; case .top: return .top; case .left: return .leading; case .right: return .trailing }
    }

    var body: some View {
        content
        // Plain gradient instead of a live blur: blurring the video costs GPU time every frame.
        .background {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.62), location: 0.4), .init(color: .black.opacity(0.88), location: 1)],
                           startPoint: startPoint, endPoint: endPoint)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }

    /// The measurements alone, for those who chose to keep them on screen.
    var measurementsOnly: some View {
        state.padding(.horizontal, 13).frame(height: 28)
            .background(Color.black.opacity(0.55), in: Capsule())
            .environment(\.colorScheme, .dark)
    }

    private var light: some View {
        Circle().fill(!isStreaming ? .orange : rate != nil && Self.warns(loss: loss) ? warningColor : .green).frame(width: 6, height: 6)
    }

    /// Narrow: only what matters most, one under the other.
    private var sideState: some View {
        VStack(spacing: 3) {
            HStack(spacing: 6) { light; Text(verbatim: console).fontWeight(.semibold).foregroundStyle(.white.opacity(0.95)).lineLimit(1) }
            if let rate {
                Text(verbatim: rate).fixedSize().help(rateHelp)
                if Self.warns(loss: loss) { Text(L("Perte %.1f%%", loss)).foregroundStyle(warningColor).fixedSize() }
            }
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.7))
        .frame(width: 120)
        .accessibilityElement(children: .combine)
    }

    private var state: some View {
        HStack(spacing: 8) {
            light
            Text(verbatim: console).fontWeight(.semibold).foregroundStyle(.white.opacity(0.95)).fixedSize()
            if let rate {
                Text(verbatim: rate).fixedSize().help(rateHelp)
                if Self.warns(loss: loss) { Text(L("Perte %.1f%%", loss)).foregroundStyle(warningColor).fixedSize() }
                Text(verbatim: details.joined(separator: "   ")).lineLimit(1)
            }
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.7))
        .accessibilityElement(children: .combine)
    }

    private struct PanelButton: View {
        let item: Item
        var isNamed = true
        @State private var isOver = false
        var body: some View {
            Button(action: item.action) {
                VStack(spacing: 6) {
                    Image(systemName: item.icon)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(!item.isQuit && isOver ? .black : .white)
                        .frame(width: 44, height: 44)
                        .background(item.isQuit ? Color.red.opacity(isOver ? 1 : 0.8) : .white.opacity(isOver ? 0.95 : 0.16), in: Circle())
                    if isNamed { Text(L(item.label)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(isOver ? 1 : 0.8)).lineLimit(1) }
                }
                .frame(width: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isOver = $0 }
            .animation(.easeOut(duration: 0.12), value: isOver)
            .help(L(item.name))
            .accessibilityLabel(L(item.name))
        }
    }
}

public struct StreamStageView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    /// The panel is open: only while the pointer is at the bottom of the picture.
    @State private var showHUD = false
    @State private var stageSize = CGSize.zero
    @State private var passcodeDraft: String = ""
    @State private var keyboardDraft: String = ""
    @State private var streamWindow: NSWindow?
    @State private var showCaptureHint = false
    /// Pointer auto-hide: last movement over the picture, and the arrow image fading out in its place.
    @State private var lastPointerMove: CFAbsoluteTime = 0
    @State private var pointerLocation: CGPoint?
    @State private var pointerIdleCheck: DispatchWorkItem?

    private static let pointerIdleDelay: CFAbsoluteTime = 3

    public init() {}

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .alert(
                    appState.pendingConnectionAdvice?.recommendation.tier.label ?? "",
                    isPresented: Binding(get: { appState.pendingConnectionAdvice != nil },
                                         set: { if !$0 && appState.pendingConnectionAdvice != nil { appState.resolveConnectionAdvice(apply: false) } }),
                    presenting: appState.pendingConnectionAdvice
                ) { _ in
                    Button(L("Appliquer et jouer")) { appState.resolveConnectionAdvice(apply: true) }
                    Button(L("Garder mes réglages")) { appState.resolveConnectionAdvice(apply: false) }
                } message: { advice in
                    Text(L("%@ Vos réglages actuels : %@p %@ à %ld Mb/s. Pour revenir en arrière : Général › Revenir à la configuration précédente.",
                           advice.recommendation.summary, String(advice.current.resolution.dimensions.height),
                           advice.current.frameRate.displayName, Int(advice.current.bitrateKbps / 1000)))
                }

            VideoRendererView(
                renderer: appState.videoRenderer,
                displayMode: appState.settings.preferences.displayMode,
                presenter: appState.enhancedPresenterForView,
                onMouseDown: { event, size in
                    appState.handleMouseDown(event, viewSize: size)
                },
                onMouseUp: { event, size in
                    appState.handleMouseUp(event, viewSize: size)
                },
                onMouseDragged: { event, size in
                    appState.handleMouseDragged(event, viewSize: size)
                },
                onScroll: { event in
                    appState.handleScroll(event)
                }
            )
            .ignoresSafeArea()

            if appState.isConnecting {
                connectingOverlay
            } else if appState.showVideoContentProtected {
                protectedContentOverlay
            }

            if showCaptureHint {
                VStack {
                    Spacer()
                    Label(L("Souris verrouillée dans le jeu • ⌘ pour libérer le curseur"), systemImage: "computermouse.fill")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 30)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            VStack {
                StreamNoticeView(notice: appState.isStreaming ? appState.streamNotice : nil).padding(.top, 24)
                Spacer()
            }
            .allowsHitTesting(false)

            SmoothPresence(isShown: showHUD, from: bar.place.isSide ? 0 : bar.place == .top ? -40 : 40, fromSide: bar.place == .left ? -40 : bar.place == .right ? 40 : 0) { streamPanel }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: bar.place.alignment)
                // At the top, below the title of the window.
                .ignoresSafeArea(edges: bar.place == .bottom ? .all : [.horizontal, .bottom])
            VStack {
                Spacer()
                SmoothPresence(isShown: keepsMeasurements && !showHUD && !appState.isMiniWindow, from: 0) { streamPanel.measurementsOnly.padding(.bottom, 12) }
            }
            .allowsHitTesting(false)

            if let start = appState.recordingStartedAt {
                RecordingBadge(start: start)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(14)
                    .allowsHitTesting(false)
            }

            if appState.isMiniWindow {
                MiniWindowControls(isMuted: appState.isAudioMuted, onSound: { appState.toggleAudioMute() },
                                   onEnlarge: { MiniWindow.shared.leave(appState: appState) },
                                   onQuit: { appState.disconnect(enterStandby: false); dismiss() })
                    .ignoresSafeArea()
            }

            // Over the panel: its dark background hid the bottom line of the outline.
            ScreenshotFlash(tick: appState.screenshotFlashTick)
                .ignoresSafeArea()

            if appState.isStreaming && appState.settings.preferences.showVideoDiagnostics && !appState.isMiniWindow {
                VStack {
                    Spacer()
                    HStack {
                        videoDiagnosticsPanel
                        Spacer()
                    }
                }
                .padding(18)
                .allowsHitTesting(false)
            }

            if appState.isRemoteKeyboardOpen {
                VStack {
                    Spacer()
                    remoteKeyboardBar
                        .padding(18)
                }
            }

            if appState.showPasscodePrompt {
                passcodeOverlay
            }
        }
        .background(GeometryReader { geo in
            Color.clear.onAppear { stageSize = geo.size }.onValueChange(of: geo.size) { stageSize = $0 }
        })
        .onValueChange(of: appState.isRemoteKeyboardOpen || appState.isMouseCaptured || appState.showPasscodePrompt) { busy in
            if busy { hudPointer(over: false) }
        }
        .background(
            StreamWindowReader { win in
                streamWindow = win
                StreamFullScreenButton.shared.attach(win)
            }
        )
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                hudPointer(over: StreamPanel.isReached(location, in: stageSize, place: bar.place, isOpen: showHUD))
                pointerMoved(to: location)
            case .ended:
                hudPointer(over: false)
                pointerLocation = nil
                PointerFadeOverlay.shared.cancel()
            }
        }
        .onValueChange(of: showHUD || keepsMeasurements) { visible in appState.setStreamHUDVisible(visible) }
        .onAppear {
            appState.setStreamHUDVisible(showHUD || keepsMeasurements)
            keyboardDraft = appState.remoteKeyboardText
            if appState.isStreaming {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { hidePointer(fade: false) }
            }
            // Nothing to show (connection refused before the window opened): close right away.
            if !appState.isStreaming && !appState.isConnecting {
                DispatchQueue.main.async { dismiss() }
                return
            }
            if appState.settings.preferences.startInFullscreen {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if let window = streamWindow, !window.styleMask.contains(.fullScreen) {
                        StreamFullScreenButton.shared.attach(window)
                        StreamFullScreenButton.shared.toggle()
                    }
                }
            }
        }
        // The picture opens without a pointer on it; it comes back as soon as the mouse moves.
        .onValueChange(of: appState.isStreaming) { streaming in
            if streaming { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { hidePointer(fade: false) } }
        }
        .onValueChange(of: appState.isStreaming || appState.isConnecting) { active in
            // Session ended (console turned off, network lost, error…): close the stream window
            // instead of leaving a black screen. The reason stays visible in the main window.
            if !active {
                dismiss()
            }
        }
        .onDisappear {
            appState.setStreamHUDVisible(true)
            pointerIdleCheck?.cancel()
            pointerIdleCheck = nil
            PointerFadeOverlay.shared.cancel()
            if appState.isStreaming || appState.isConnecting {
                appState.disconnect(enterStandby: false)
            }
        }
        .onValueChange(of: appState.isMouseCaptured) { captured in
            withAnimation(.easeOut(duration: 0.2)) { showCaptureHint = captured }
            guard captured else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                withAnimation(.easeOut(duration: 0.4)) { showCaptureHint = false }
            }
        }
        .onValueChange(of: appState.isRemoteKeyboardOpen) { opened in
            if opened {
                keyboardDraft = appState.remoteKeyboardText
            }
        }
        .onValueChange(of: appState.remoteKeyboardText) { newValue in
            keyboardDraft = newValue
        }
    }

    // MARK: - Pointer auto-hide

    private func pointerMoved(to location: CGPoint) {
        pointerLocation = location
        lastPointerMove = CFAbsoluteTimeGetCurrent()
        // The real pointer is back (macOS shows it on movement): drop the fading copy at once.
        PointerFadeOverlay.shared.cancel()
        scheduleIdleCheck(after: Self.pointerIdleDelay)
    }

    /// One pending check at a time (mouse moves arrive continuously): when it runs, it waits for
    /// whatever is left of the 3 seconds since the last movement, then hides the pointer.
    private func scheduleIdleCheck(after delay: CFAbsoluteTime) {
        guard pointerIdleCheck == nil else { return }
        let item = DispatchWorkItem {
            pointerIdleCheck = nil
            let idle = CFAbsoluteTimeGetCurrent() - lastPointerMove
            if idle < Self.pointerIdleDelay {
                scheduleIdleCheck(after: Self.pointerIdleDelay - idle)
            } else {
                hidePointer(fade: true)
            }
        }
        pointerIdleCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, delay), execute: item)
    }

    /// Hides the pointer until the mouse moves, only while streaming with the pointer over this window.
    private func hidePointer(fade: Bool) {
        guard appState.isStreaming, !appState.isMiniWindow, !appState.isMouseCaptured, !appState.showPasscodePrompt,
              let window = streamWindow, window.isKeyWindow, NSApp.isActive,
              window.frame.contains(NSEvent.mouseLocation) else { return }
        // A pointer left at the bottom does not keep the panel over the game; moving it brings both back.
        hudPointer(over: false)
        if fade, pointerLocation != nil {
            PointerFadeOverlay.shared.fadeOut()
        } else {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    // MARK: - Panel over the game

    private var keepsMeasurements: Bool { appState.settings.preferences.keepHUDVisible && showsStats }

    private var bar: StreamBar { appState.settings.preferences.streamBar }

    /// What the picture button does next.
    private var nextDisplayMode: VideoDisplayMode { appState.settings.preferences.displayMode.next }

    private var streamPanel: StreamPanel {
        StreamPanel(
            console: appState.activeConsoleName.isEmpty ? "DualStream" : appState.activeConsoleName,
            isStreaming: appState.isStreaming,
            rate: showsStats ? barRate : nil,
            rateHelp: appState.usesEnhancedPresentation && appState.generatedFPS > 0
                ? L("%ld images générées par seconde (interpolation) : elles ne sont pas des images du jeu.", appState.generatedFPS) : "",
            loss: appState.packetLossPercent,
            details: showsStats ? barDetails : [],
            buttons: bar.shown.map(item),
            place: bar.place
        )
    }

    private func item(_ button: StreamButton) -> StreamPanel.Item {
        switch button {
        case .sound:
            return .init(icon: appState.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: "Son", name: "Son") { appState.toggleAudioMute() }
        case .microphone:
            return .init(icon: (appState.isMicEnabled && !appState.isMicMuted) ? "mic.fill" : "mic.slash.fill", label: "Micro", name: "Microphone") { appState.toggleMicrophone() }
        case .refresh:
            return .init(icon: "arrow.clockwise", label: "Rafraîchir", name: "Rafraîchir l'image (Image clé IDR)") { appState.requestIDRKeyframe() }
        case .screenshot:
            return .init(icon: "camera.fill", label: "Capture", name: "Capture d'écran") { appState.takeScreenshot() }
        case .record:
            return .init(icon: appState.recordingStartedAt == nil ? "record.circle" : "stop.circle.fill",
                         label: appState.recordingStartedAt == nil ? "Filmer" : "Arrêter",
                         name: appState.recordingStartedAt == nil ? "Enregistrer la partie en vidéo" : "Arrêter la vidéo") { appState.toggleRecording() }
        case .replay:
            return .init(icon: "gobackward.30", label: "30 s", name: "Garder les 30 dernières secondes") { appState.saveReplay() }
        case .ps:
            return .init(icon: "playstation.logo", label: "PS", name: "Bouton PS") { appState.sendPSButton() }
        case .fullScreen:
            return .init(icon: "arrow.up.left.and.arrow.down.right", label: "Plein écran", name: "Plein écran") {
                StreamFullScreenButton.shared.attach(streamWindow ?? NSApp.keyWindow)
                StreamFullScreenButton.shared.toggle()
            }
        case .format:
            return .init(icon: nextDisplayMode.systemImage, label: nextDisplayMode.buttonLabel,
                         name: "Format de l'image : entière, remplie ou étirée") { appState.cycleDisplayMode() }
        case .mini:
            return .init(icon: "pip.enter", label: "Mini", name: "Mini-fenêtre toujours visible") {
                showHUD = false
                MiniWindow.shared.toggle(streamWindow ?? NSApp.keyWindow, appState: appState)
            }
        case .rest:
            return .init(icon: "moon.zzz.fill", label: "Repos", name: "Mettre la console en repos et quitter") {
                appState.disconnect(enterStandby: true)
                dismiss()
            }
        case .quit:
            return .init(icon: "xmark", label: "Quitter", name: "Quitter", isQuit: true) {
                appState.disconnect(enterStandby: false)
                dismiss()
            }
        }
    }

    private var showsStats: Bool { appState.settings.preferences.showHUDStats && appState.isStreaming }

    /// Frame generation: the game's own rate, then the one shown (the rest is interpolated).
    private var barRate: String {
        let game = Int(appState.videoStats.fps.rounded())
        return appState.usesEnhancedPresentation && appState.generatedFPS > 0 ? "\(game) → \(appState.displayedFPS) FPS" : "\(game) FPS"
    }

    private var barDetails: [String] {
        let video = appState.videoStats, quality = appState.settings.preferences.resolvedQuality
        var out: [String] = []
        if appState.usesEnhancedPresentation && quality.upscaler != .off && !appState.isSavingBattery, !appState.isCooling { out.append(quality.upscaler == .fsr1 ? "FSR" : "MetalFX") }
        if video.width > 0 { out.append("\(video.width)×\(video.height)") }
        out.append(video.codecName + (video.isHardwareAccelerated ? " HW" : ""))
        out.append(String(format: "%.1f ms", video.decodeTimeMs))
        if appState.streamBitrateMbps > 0 { out.append(String(format: "%.1f Mbps", appState.streamBitrateMbps)) }
        if !StreamPanel.warns(loss: appState.packetLossPercent) { out.append(L("Perte %.1f%%", appState.packetLossPercent)) }
        if appState.fecRecoveredFrames > 0 { out.append(L("Réparées %ld", Int(appState.fecRecoveredFrames))) }
        if appState.framesLostTotal > 0 { out.append(L("Images perdues %ld", Int(appState.framesLostTotal))) }
        return out
    }

    /// Detailed measurements (enabled in Réglages › Vidéo › Qualité vidéo).
    private var videoDiagnosticsPanel: some View {
        let v = appState.videoStats
        let d = appState.presenterDiagnostics
        let metal = appState.usesEnhancedPresentation
        let q = appState.settings.preferences.resolvedQuality
        var lines: [String] = []
        lines.append(L("FPS reçus %.0f • décodés %.0f • affichés %@", v.fps, v.decodedFPS, metal ? String(format: "%.0f", d.presentedFPS) : "—"))
        if metal {
            lines.append(L("Affichées : jeu %.0f + générées %.0f • abandonnées %ld", d.sourcePresentedFPS, d.generatedFPS, d.droppedFrames))
        }
        lines.append(L("Décodage %@ %@ • %.2f ms (moy.)", v.codecName, v.isHardwareAccelerated ? L("matériel") : L("logiciel"), v.decodeTimeMs))
        lines.append(L("Flux reçu %@ • %@", pixelSize(v.width, v.height), v.colorDescription.isEmpty ? "—" : v.colorDescription))
        if metal {
            let out = appState.settings.preferences.effectiveOutputResolution
            lines.append(L("Source %@ → rendu %@ (%@) → écran %@ • sortie %@", pixelSize(d.sourceWidth, d.sourceHeight),
                           pixelSize(d.renderWidth, d.renderHeight), d.upscalerName.isEmpty ? "—" : d.upscalerName,
                           pixelSize(d.outputWidth, d.outputHeight), out == .native ? L("native") : out.label))
            lines.append(L("Artefacts %@ • débruitage %@ • temporel %@ • netteté %ld %% • %ld passes GPU", q.artifactReduction.label,
                           q.denoise.label, q.temporalDenoise ? L("oui") : L("non"), Int((q.sharpness * 100).rounded()), d.passes))
            let usage = appState.gpuUtilizationPercent.map { L("%ld %% (tout le système)", $0) } ?? L("indisponible")
            lines.append(L("GPU %.2f ms par image traitée (%.2f ms en moyenne) sur %.1f ms par rafraîchissement • occupation %@",
                           d.processedGPUMs, d.gpuMs, d.refreshPeriodMs, usage))
            lines.append(L("Latence pipeline %.1f ms (dont tampon %.1f ms)", d.latencyMs, d.jitterBufferMs))
            if let note = appState.outputStepDownNote {
                lines.append(note)
            }
        } else {
            lines.append(L("Affichage AVSampleBufferDisplayLayer (HDR10) : traitements Metal inactifs"))
        }
        lines += LatencyTable.lines(appState.latencyReport, metal: metal, layerDropped: appState.layerDroppedFrames,
                                    roundTripMs: appState.roundTripIfMeasured?.smoothedMs, inputMs: appState.inputPathStats.processingMicros / 1000)
        lines.append(L("Débit %.1f Mbps • perte %.1f%% • images perdues %ld • réparées FEC %ld", appState.streamBitrateMbps, appState.packetLossPercent, Int(appState.framesLostTotal), Int(appState.fecRecoveredFrames)))
        let rtt = appState.roundTrip
        if rtt.samples > 0 {
            lines.append(L("RTT %.1f ms • gigue %.1f ms (mesurés sur %ld accusés Takion)", rtt.smoothedMs, rtt.variationMs, rtt.samples))
        } else {
            lines.append(L("RTT : pas encore mesuré (aucun accusé Takion)"))
        }
        let input = appState.inputPathStats
        let report = appState.controllerReport
        let age = report.reportAgeMs.map { String(format: "%.1f ms", $0) } ?? L("indisponible")
        lines.append(L("Manette : %.0f rapports/s • âge à réception %@", report.reportsPerSecond, age))
        lines.append(L("Manette → réseau : %.0f µs (max %.0f µs) • boutons %.0f/s • sticks %.0f/s • échecs d'envoi %ld",
                       input.processingMicros, input.processingMaxMicros, input.historyPacketsPerSecond, input.statePacketsPerSecond, Int(input.sendFailures)))
        let a = appState.audioDiagnostics
        lines.append(L("Audio : tampon %.0f ms (marge gigue %.0f ms) • sortie macOS %.0f ms + E/S %.1f ms", a.bufferedMs, a.jitterTargetMs, a.deviceLatencyMs, a.ioBufferMs))
        lines.append(L("Audio : vitesse %+.2f %% • coupures %ld • corrections %ld", (a.playbackRate - 1) * 100, a.underruns, a.corrections))
        if let drift = a.avDriftMs, let video = a.videoLatencyMs {
            lines.append(L("Synchro A/V : son %+.0f ms vs image (estimé) • image %.0f ms après réception", drift, video))
        } else {
            lines.append(L("Synchro A/V : inactive (latence image non mesurée)"))
        }
        let cpu = appState.cpuPercent.map { L("%ld %% d'un cœur", $0) } ?? L("mesure en cours")
        lines.append(L("Processeur DualStream %@ • mémoire %.0f Mo", cpu, appState.memoryFootprintMB))
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(10)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Overlays

    private var connectingOverlay: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(appState.statusMessage)
                .font(.headline)
                .foregroundStyle(.white)
            Button("Annuler") {
                appState.disconnect(enterStandby: false)
                dismiss()
            }
            .buttonStyle(.bordered)
        }
        .padding(28)
        .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 18))
        .environment(\.colorScheme, .dark)
    }

    private var protectedContentOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.tv.fill")
                .font(.system(size: 36))
                .foregroundStyle(.white)
            Text("Scène protégée par la console")
                .font(.headline)
                .foregroundStyle(.white)
            Text("La PlayStation cache l'image pour le moment.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding(24)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
    }

    private var remoteKeyboardBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard.fill")
                .foregroundStyle(.white)
            TextField("Clavier distant PlayStation…", text: $keyboardDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    appState.submitRemoteKeyboard(keyboardDraft)
                    appState.closeRemoteKeyboard(accepted: true)
                }
            Button("Envoyer") {
                appState.submitRemoteKeyboard(keyboardDraft)
                appState.closeRemoteKeyboard(accepted: true)
            }
            .buttonStyle(.borderedProminent)
            Button("Annuler") {
                appState.closeRemoteKeyboard(accepted: false)
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: 560)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
    }

    private var passcodeOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.title)
                .foregroundStyle(.white)
            Text("Code d'accès PlayStation requis")
                .font(.headline)
                .foregroundStyle(.white)
            if appState.passcodeError {
                Text("Code incorrect. Réessayez.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            SecureField("Code à 4 chiffres", text: $passcodeDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
                .onSubmit {
                    appState.submitLoginPasscode(passcodeDraft)
                    passcodeDraft = ""
                }
            HStack(spacing: 10) {
                Button("Annuler") {
                    appState.disconnect(enterStandby: false)
                    dismiss()
                }
                Button("Valider") {
                    appState.submitLoginPasscode(passcodeDraft)
                    passcodeDraft = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(passcodeDraft.count < 4)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .environment(\.colorScheme, .dark)
    }

    // MARK: - HUD Auto-Hide & Keyboard Monitors

    /// Open while the pointer is at the bottom, gone as soon as it leaves. Not over the console's keyboard,
    /// which is at the same place, nor with the mouse locked in the game.
    private func hudPointer(over: Bool) {
        let open = over && !appState.isMiniWindow && !appState.isRemoteKeyboardOpen && !appState.isMouseCaptured && !appState.showPasscodePrompt
        guard open != showHUD else { return }
        showHUD = open // animated by SmoothPresence
    }
}

/// Fades the pointer out. macOS can only show or hide the pointer, so a copy of the current cursor
/// is put in a click-through window exactly over it (screen coordinates and hot spot), the real one
/// is hidden underneath and the copy fades: nothing moves on screen.
@MainActor
final class PointerFadeOverlay {
    static let shared = PointerFadeOverlay()

    private var panel: NSPanel?
    private var generation = 0

    func fadeOut() {
        let cursor = NSCursor.currentSystem ?? NSCursor.current
        let image = cursor.image
        let size = image.size
        guard size.width > 0, size.height > 0 else {
            NSCursor.setHiddenUntilMouseMoves(true)
            return
        }
        let mouse = NSEvent.mouseLocation
        let hot = cursor.hotSpot   // from the image's top-left corner
        let frame = NSRect(x: mouse.x - hot.x, y: mouse.y - (size.height - hot.y), width: size.width, height: size.height)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        (panel.contentView as? NSImageView)?.image = image
        panel.setFrame(frame, display: false)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        NSCursor.setHiddenUntilMouseMoves(true)

        generation += 1
        let current = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    /// The real pointer is visible again: remove the copy at once.
    func cancel() {
        guard let panel, panel.isVisible else { return }
        generation += 1
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSImageView()
        view.imageScaling = .scaleNone
        view.imageAlignment = .alignCenter
        panel.contentView = view
        return panel
    }
}


/// Short message over the stream (microphone on/off…).
struct StreamNoticePill: View {
    let notice: StreamNotice

    var body: some View {
        ZStack {
            // A newer message fades over the previous one, in the same pill.
            Label(notice.text, systemImage: notice.systemImage).fixedSize().id(notice.id).transition(.opacity)
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(.white.opacity(0.95))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        // Plain translucent fill instead of a live blur: blurring the video costs GPU time every frame.
        .background(Color.black.opacity(0.62), in: Capsule())
    }
}

/// Short message over the game (microphone, capture…): slides in from the top, and leaves the same way.
struct StreamNoticeView: View {
    let notice: StreamNotice?
    /// Kept while the pill leaves: its words must not vanish before it does.
    @State private var last: StreamNotice?

    var body: some View {
        SmoothPresence(isShown: notice != nil, from: -28) {
            if let shown = notice ?? last { StreamNoticePill(notice: shown) }
        }
        .animation(.easeInOut(duration: 0.25), value: notice?.id)
        .onAppear { last = notice }
        .onValueChange(of: notice) { if let new = $0 { last = new } }
    }
}

/// Shows and hides `content` with one smooth movement, the same both ways and free to turn back half-way.
/// The content is taken out once it has left: nothing stays over the video.
struct SmoothPresence<Content: View>: View {
    let isShown: Bool
    /// Where it comes from and goes back to, in points from its place (positive = below).
    let from: CGFloat
    /// The same sideways (positive = from the right).
    var fromSide: CGFloat = 0
    @ViewBuilder var content: Content
    @State private var isMounted = false
    @State private var isVisible = false
    @State private var change = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var motion: Animation { .spring(response: 0.42, dampingFraction: 1) }

    var body: some View {
        ZStack {
            if isMounted {
                content
                    .opacity(isVisible ? 1 : 0)
                    .offset(x: isVisible || reduceMotion ? 0 : fromSide, y: isVisible || reduceMotion ? 0 : from)
                    .allowsHitTesting(isVisible)
                    .accessibilityHidden(!isVisible)
                    .transition(.identity)
            }
        }
        .onAppear { if isShown { show() } }
        .onValueChange(of: isShown) { $0 ? show() : hide() }
    }

    private func show() {
        change += 1
        let current = change
        isMounted = true
        // Next pass: the content is laid out at its starting place first.
        DispatchQueue.main.async {
            guard change == current else { return }
            withAnimation(Self.motion) { isVisible = true }
        }
    }

    private func hide() {
        change += 1
        let current = change
        withAnimation(Self.motion) { isVisible = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if change == current { isMounted = false }
        }
    }
}

/// White outline on the edges of the picture after a screenshot, fading into the image.
struct ScreenshotFlash: View {
    let tick: Int
    @State private var opacity: Double = 0

    var body: some View {
        ZStack {
            Rectangle().strokeBorder(.white, lineWidth: 5)
            Rectangle().strokeBorder(.white.opacity(0.7), lineWidth: 26).blur(radius: 18)
        }
        .clipped()
        .opacity(opacity)
        .allowsHitTesting(false)
        .onValueChange(of: tick) { _ in
            opacity = 1
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.7)) { opacity = 0 }
            }
        }
    }
}

// MARK: - Settings of the panel

/// The player arranges the panel on a small picture of the game: buttons are dragged to another place or down to the
/// tray, a click does the same, and the panel itself is dragged to another edge.
struct StreamBarEditor: View {
    @Binding var bar: StreamBar
    /// The one that follows the pointer, and where its centre is.
    @State private var dragged: StreamButton?
    @State private var centre = CGPoint.zero
    /// From the pointer to the centre of what it holds.
    @State private var grab = CGSize.zero
    /// The panel is being moved to another edge.
    @State private var isMovingPanel = false
    @State private var hovered: StreamButton?
    @State private var picture: CGImage?
    private static let area = "barre"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82) }

    /// Where everything is, for a width.
    struct Plan {
        static let screenHeight: CGFloat = 300, trayTop: CGFloat = 350, height: CGFloat = 426
        let screen: CGRect, tray: CGRect, panel: CGRect, cell: CGSize
        let places: [StreamButton: CGPoint]

        init(bar: StreamBar, width: CGFloat) {
            let wide = min(width, Self.screenHeight * 16 / 9), shown = bar.shown, n = CGFloat(shown.count)
            screen = CGRect(x: (width - wide) / 2, y: 0, width: wide, height: Self.screenHeight)
            tray = CGRect(x: 0, y: Self.trayTop, width: width, height: Self.height - Self.trayTop)
            // On a side: one column, then two, like the panel in a low window.
            let columns = bar.place.isSide && n > 6 ? 2 : 1, rows = (shown.count + columns - 1) / columns
            cell = bar.place.isSide ? CGSize(width: 54, height: 47) : CGSize(width: min(50, (wide - 32) / max(1, n)), height: 45)
            let size = bar.place.isSide ? CGSize(width: CGFloat(columns) * cell.width + 8, height: CGFloat(rows) * cell.height + 8)
                                        : CGSize(width: n * cell.width + 12, height: cell.height + 10)
            let origin: CGPoint
            switch bar.place {
            case .bottom: origin = CGPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 8)
            case .top: origin = CGPoint(x: screen.midX - size.width / 2, y: 8)
            case .left: origin = CGPoint(x: screen.minX + 8, y: screen.midY - size.height / 2)
            case .right: origin = CGPoint(x: screen.maxX - size.width - 8, y: screen.midY - size.height / 2)
            }
            panel = CGRect(origin: origin, size: size)
            var places: [StreamButton: CGPoint] = [:]
            for (i, button) in shown.enumerated() {
                places[button] = bar.place.isSide
                    ? CGPoint(x: panel.minX + 4 + (CGFloat(i / rows) + 0.5) * cell.width, y: panel.minY + 4 + (CGFloat(i % rows) + 0.5) * cell.height)
                    : CGPoint(x: panel.minX + 6 + (CGFloat(i) + 0.5) * cell.width, y: panel.midY)
            }
            let hidden = bar.order.filter(bar.hidden.contains), step = min(58, (width - 20) / CGFloat(max(1, hidden.count)))
            for (i, button) in hidden.enumerated() { places[button] = CGPoint(x: 10 + (CGFloat(i) + 0.5) * step, y: tray.midY) }
            self.places = places
        }

        /// The edge the pointer is closest to.
        func edge(_ point: CGPoint) -> StreamBar.Place {
            let x = (point.x - screen.minX) / screen.width, y = point.y / screen.height
            return [(StreamBar.Place.bottom, 1 - y), (.top, y), (.left, x), (.right, 1 - x)].min { $0.1 < $1.1 }!.0
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text("Place à l'écran")
                Spacer()
                SlidingPills(choice: $bar.place.animation(motion), values: StreamBar.Place.allCases, titles: StreamBar.Place.allCases.map { LocalizedStringKey($0.title) })
            }
            GeometryReader { geo in editor(Plan(bar: bar, width: geo.size.width)) }.frame(height: Plan.height)
        }
        .padding(.vertical, 4)
        .task { if let image = await WhatsNew.picture("News-replay") { withAnimation(.easeOut(duration: 0.25)) { picture = image } } }
    }

    private func editor(_ plan: Plan) -> some View {
        ZStack(alignment: .topLeading) {
            screen(plan)
            tray(plan)
            // One view for each button, in the panel or in the tray: it travels from one to the other.
            ForEach(StreamButton.allCases, id: \.self) { button in
                let isHeld = button == dragged
                chip(button, width: bar.hidden.contains(button) ? 56 : plan.cell.width)
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.area))
                        .onChanged { drag(button, $0, plan) }
                        .onEnded { _ in withAnimation(motion) { dragged = nil } })
                    .position(isHeld ? centre : plan.places[button] ?? .zero)
                    // Under the pointer at once: only the others take their time.
                    .transaction { if isHeld { $0.animation = nil } }
                    .zIndex(isHeld ? 1 : 0)
            }
        }
        .coordinateSpace(name: Self.area)
    }

    /// The game, small, with the panel where it will open.
    private func screen(_ plan: Plan) -> some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.2, green: 0.24, blue: 0.5), Color(red: 0.55, green: 0.3, blue: 0.5)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill().transition(.opacity) } }
                .frame(width: plan.screen.width, height: plan.screen.height).clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.14)))
                .offset(x: plan.screen.minX)
                .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 17).fill(Color.black.opacity(0.66))
                .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(Color.white.opacity(isMovingPanel ? 0.7 : 0.16)))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                .frame(width: plan.panel.width, height: plan.panel.height)
                .contentShape(RoundedRectangle(cornerRadius: 17))
                .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.area))
                    .onChanged { drag in
                        let edge = plan.edge(drag.location)
                        withAnimation(motion) { isMovingPanel = true; if edge != bar.place { bar.place = edge } }
                    }
                    .onEnded { _ in withAnimation(motion) { isMovingPanel = false } })
                .position(x: plan.panel.midX, y: plan.panel.midY)
                .accessibilityHidden(true)
        }
    }

    /// What is out of the panel, ready to come back.
    private func tray(_ plan: Plan) -> some View {
        let isTarget = dragged.map { bar.hidden.contains($0) } ?? false
        return ZStack(alignment: .topLeading) {
            HStack {
                Text("Boutons retirés").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if bar != StreamBar() {
                    Button { withAnimation(motion) { bar = StreamBar() } } label: { Label("Remettre la barre d'origine", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(PillStyle()).controlSize(.small).transition(.opacity)
                }
            }
            .frame(width: plan.tray.width, height: 34).offset(y: Plan.screenHeight + 10)
            RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(isTarget ? 0.12 : 0.05))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(isTarget ? 0.6 : 0.16), style: StrokeStyle(lineWidth: 1, dash: bar.hidden.isEmpty ? [5, 4] : [])))
                .overlay {
                    Text("Faites glisser ici les boutons qui ne vous servent pas").font(.callout).foregroundStyle(.secondary)
                        .opacity(bar.hidden.isEmpty ? 1 : 0)
                }
                .frame(width: plan.tray.width, height: plan.tray.height).offset(y: plan.tray.minY)
        }
    }

    /// The others make room while it passes over them; over the tray it leaves the panel.
    private func drag(_ button: StreamButton, _ value: DragGesture.Value, _ plan: Plan) {
        if dragged != button {
            let from = plan.places[button] ?? value.startLocation
            grab = CGSize(width: from.x - value.startLocation.x, height: from.y - value.startLocation.y)
            dragged = button
        }
        centre = CGPoint(x: value.location.x + grab.width, y: value.location.y + grab.height)
        var next = bar
        if value.location.y > Plan.screenHeight + 20 {
            if !bar.hidden.contains(button) { next.toggle(button) }
        } else {
            if bar.hidden.contains(button) { next.toggle(button) }
            let places = Plan(bar: next, width: plan.tray.width).places
            func distance(_ b: StreamButton) -> CGFloat { places[b].map { hypot($0.x - centre.x, $0.y - centre.y) } ?? .infinity }
            if let target = next.shown.min(by: { distance($0) < distance($1) }) { next.move(button, to: target) }
        }
        if next != bar { withAnimation(motion) { bar = next } }
    }

    /// Not a `Button`: on the Mac it keeps the drags for itself.
    private func chip(_ button: StreamButton, width: CGFloat) -> some View {
        let isShown = !bar.hidden.contains(button), isHeld = button == dragged, isOver = hovered == button && dragged == nil
        return VStack(spacing: 3) {
            Image(systemName: button.icon).font(.system(size: 13, weight: .medium)).foregroundStyle(isOver && button != .quit ? .black : .white)
                .frame(width: 28, height: 28)
                .background(button == .quit ? Color.red.opacity(isOver ? 1 : 0.8) : .white.opacity(isOver ? 0.95 : 0.18), in: Circle())
                .overlay(alignment: .topTrailing) {
                    // In the panel, only under the pointer: it stays as it is in the game.
                    Image(systemName: isShown ? "minus.circle.fill" : "plus.circle.fill")
                        .symbolRenderingMode(.palette).foregroundStyle(.white, isShown ? Color.red : Color.appAccent)
                        .font(.system(size: 13)).offset(x: 5, y: -4)
                        .opacity(button == .quit || isHeld || (isShown && !isOver) ? 0 : 1)
                }
            Text(L(button.label)).font(.system(size: width < 46 ? 7.5 : 9, weight: .medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(width: width, height: 45)
        .contentShape(Rectangle())
        .scaleEffect(isHeld ? 1.25 : 1)
        .shadow(color: .black.opacity(isHeld ? 0.6 : 0), radius: 8, y: 4)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: isHeld)
        .animation(.easeOut(duration: 0.12), value: isOver)
        .onHover { if $0 { hovered = button } else if hovered == button { hovered = nil } }
        .onTapGesture { withAnimation(motion) { bar.toggle(button) } }
        .contextMenu {
            Button("Vers l'avant") { withAnimation(motion) { bar.shift(button, by: -1) } }
            Button("Vers l'arrière") { withAnimation(motion) { bar.shift(button, by: 1) } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(button.label))
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isShown ? .isSelected : [])
        .accessibilityAction { bar.toggle(button) }
        .accessibilityAction(named: Text("Vers l'avant")) { bar.shift(button, by: -1) }
        .accessibilityAction(named: Text("Vers l'arrière")) { bar.shift(button, by: 1) }
    }
}

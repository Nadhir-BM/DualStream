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
private final class StreamFullScreenButton: NSObject {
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
        window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone])
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.standardWindowButton(.zoomButton)?.isEnabled = true
    }
}

public struct StreamStageView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var languageManager = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showHUD: Bool = true
    @State private var hideHUDWorkItem: DispatchWorkItem?
    @State private var passcodeDraft: String = ""
    @State private var keyboardDraft: String = ""
    /// The cursor is over the bar (top strip of the picture).
    @State private var pointerOverHUD = false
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
                    Text(L("%@ Réglages actuels : %@p %@ à %ld Mb/s. Annulable dans Général › Revenir à la configuration précédente.",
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

            ScreenshotFlash(tick: appState.screenshotFlashTick)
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

            if let notice = appState.streamNotice, appState.isStreaming {
                VStack {
                    StreamNoticePill(notice: notice)
                        .padding(.top, 70)
                    Spacer()
                }
                .id(notice.id)
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            if showHUD || !appState.isStreaming {
                VStack {
                    floatingHUD
                        .padding(.top, 14)
                        .padding(.horizontal, 18)
                    Spacer()
                }
                .transition(.opacity)
            }

            if appState.isStreaming && appState.settings.preferences.showVideoDiagnostics {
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
        .background(
            StreamWindowReader { win in
                streamWindow = win
                StreamFullScreenButton.shared.attach(win)
            }
        )
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                hudPointer(over: location.y <= Self.hudRevealHeight)
                pointerMoved(to: location)
            case .ended:
                hudPointer(over: false)
                pointerLocation = nil
                PointerFadeOverlay.shared.cancel()
            }
        }
        .onValueChange(of: showHUD) { visible in appState.setStreamHUDVisible(visible) }
        .onAppear {
            appState.setStreamHUDVisible(showHUD)
            // Shown when the stream opens, then it fades out unless the cursor goes over it.
            scheduleHUDHide()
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
            hideHUDWorkItem?.cancel()
            hideHUDWorkItem = nil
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
        guard appState.isStreaming, !appState.isMouseCaptured, !appState.showPasscodePrompt,
              let window = streamWindow, window.isKeyWindow, NSApp.isActive,
              window.frame.contains(NSEvent.mouseLocation) else { return }
        if fade, pointerLocation != nil {
            PointerFadeOverlay.shared.fadeOut()
        } else {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    // MARK: - Floating Translucent HUD Pill

    private var floatingHUD: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(appState.isStreaming ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(appState.activeConsoleName.isEmpty ? "DualStream" : appState.activeConsoleName)
                    .font(.headline)
                    .foregroundStyle(.white)
            }

            if appState.settings.preferences.showHUDStats && appState.isStreaming {
                Divider().frame(height: 16).overlay(.white.opacity(0.25))
                HStack(spacing: 10) {
                    let streamFPS = Int(appState.videoStats.fps.rounded())
                    if appState.usesEnhancedPresentation && appState.generatedFPS > 0 {
                        // Frame generation: the game rate stays the console's; the rest is interpolated.
                        statChip(L("%ld FPS jeu • %ld affichés", streamFPS, appState.displayedFPS), color: .green)
                            .help(L("%ld images générées par seconde (interpolation) : elles ne sont pas des images du jeu.", appState.generatedFPS))
                    } else {
                        statChip("\(streamFPS) FPS", color: .green)
                    }
                    let quality = appState.settings.preferences.resolvedQuality
                    if appState.usesEnhancedPresentation && quality.upscaler != .off {
                        statChip(quality.upscaler == .fsr1 ? "FSR" : "MetalFX", color: .orange)
                    }
                    if appState.videoStats.width > 0 {
                        statChip("\(appState.videoStats.width)×\(appState.videoStats.height)", color: .white.opacity(0.85))
                    }
                    statChip(appState.videoStats.codecName + (appState.videoStats.isHardwareAccelerated ? " HW" : ""), color: .cyan)
                    statChip(String(format: "%.1f ms", appState.videoStats.decodeTimeMs), color: .white.opacity(0.85))
                    if appState.streamBitrateMbps > 0 {
                        statChip(String(format: "%.1f Mbps", appState.streamBitrateMbps), color: .white.opacity(0.85))
                    }
                    statChip(
                        L("Perte %.1f%%", appState.packetLossPercent),
                        color: appState.packetLossPercent < 1 ? .green : (appState.packetLossPercent < 3 ? .yellow : .orange)
                    )
                    if appState.fecRecoveredFrames > 0 {
                        statChip(L("Réparées %ld", Int(appState.fecRecoveredFrames)), color: .mint)
                    }
                    if appState.framesLostTotal > 0 {
                        statChip(L("Images perdues %ld", Int(appState.framesLostTotal)), color: .orange)
                    }
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                hudButton(icon: appState.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", help: "Son") {
                    appState.toggleAudioMute()
                }
                hudButton(icon: (appState.isMicEnabled && !appState.isMicMuted) ? "mic.fill" : "mic.slash.fill", help: "Microphone") {
                    appState.toggleMicrophone()
                }
                hudButton(icon: "arrow.clockwise", help: "Image clé IDR") {
                    appState.requestIDRKeyframe()
                }
                hudButton(icon: "camera.fill", help: "Capture d'écran") {
                    appState.takeScreenshot()
                }
                hudButton(icon: "playstation.logo", help: "Bouton PS") {
                    appState.sendPSButton()
                }
                hudButton(icon: "arrow.up.left.and.arrow.down.right", help: "Plein écran") {
                    StreamFullScreenButton.shared.attach(streamWindow ?? NSApp.keyWindow)
                    StreamFullScreenButton.shared.toggle()
                }

                Divider().frame(height: 16).overlay(.white.opacity(0.25))

                hudButton(icon: "moon.zzz.fill", help: "Mettre la console en repos et quitter") {
                    appState.disconnect(enterStandby: true)
                    dismiss()
                }
                Button {
                    appState.disconnect(enterStandby: false)
                    dismiss()
                } label: {
                    Label("Quitter", systemImage: "xmark.circle.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        // Plain translucent fill instead of a live blur: blurring the video costs GPU time every frame.
        .background(Color.black.opacity(0.62), in: Capsule())
        .environment(\.colorScheme, .dark)
        .overlay(
            Capsule()
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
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

    private func statChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced).weight(.semibold))
            .foregroundStyle(color)
    }

    private func hudButton(icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.12), in: Circle())
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .help(L(help))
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
            Text("La PlayStation masque temporairement l'affichage vidéo sur cet écran.")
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
                Text("Code incorrect, veuillez réessayer.")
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

    /// Height of the top strip that brings the bar back (the bar and a little margin under it).
    private static let hudRevealHeight: CGFloat = 90

    /// The bar shows while the cursor is over it and fades out 3 seconds after the cursor leaves it.
    /// Moving the mouse elsewhere on the picture neither shows it nor keeps it on screen.
    private func hudPointer(over: Bool) {
        guard over != pointerOverHUD else { return }
        pointerOverHUD = over
        if over {
            hideHUDWorkItem?.cancel()
            hideHUDWorkItem = nil
            if !showHUD { withAnimation(.easeOut(duration: 0.2)) { showHUD = true } }
        } else if showHUD {
            scheduleHUDHide()
        }
    }

    private func scheduleHUDHide() {
        hideHUDWorkItem?.cancel()
        let item = DispatchWorkItem {
            hideHUDWorkItem = nil
            guard !pointerOverHUD, appState.isStreaming, !appState.settings.preferences.keepHUDVisible else { return }
            withAnimation(.easeInOut(duration: 0.6)) { showHUD = false }
        }
        hideHUDWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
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
        Label(notice.text, systemImage: notice.systemImage)
            .font(.callout.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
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

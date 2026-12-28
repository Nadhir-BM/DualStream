import AppKit
import SwiftUI

/// Turns the game's window into a small one that stays above the others, and back.
@MainActor
final class MiniWindow {
    static let shared = MiniWindow()
    nonisolated static let size = NSSize(width: 480, height: 270)
    nonisolated static let smallest = NSSize(width: 320, height: 180)

    private weak var window: NSWindow?
    private var frameBefore = NSRect.zero
    private var minimumBefore = NSSize.zero
    private var levelBefore = NSWindow.Level.normal
    private var behaviorBefore: NSWindow.CollectionBehavior = []
    private var leavingFullScreen: Task<Void, Never>?
    private(set) var isActive = false

    /// Bottom right corner of the screen, above the Dock.
    nonisolated static func frame(in visible: NSRect, size: NSSize = size, margin: CGFloat = 20) -> NSRect {
        NSRect(x: visible.maxX - size.width - margin, y: visible.minY + margin, width: size.width, height: size.height)
    }

    func toggle(_ window: NSWindow?, appState: AppState) {
        if isActive { leave(appState: appState) } else if let window { enter(window, appState: appState) }
    }

    private func enter(_ window: NSWindow, appState: AppState) {
        guard leavingFullScreen == nil else { return }
        if window.styleMask.contains(.fullScreen) {
            // The window has to come back from full screen first. Through the full-screen button: SwiftUI
            // forbids full screen on this window after each change, and the request alone can be ignored.
            StreamFullScreenButton.shared.attach(window)
            StreamFullScreenButton.shared.toggle()
            leavingFullScreen = Task { @MainActor [weak self, weak window] in
                defer { self?.leavingFullScreen = nil }
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard let window, appState.isStreaming else { return }
                    if !window.styleMask.contains(.fullScreen) { break }
                }
                // The end of the movement, and what SwiftUI sets again after it.
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, let window, appState.isStreaming, !window.styleMask.contains(.fullScreen) else { return }
                self.leavingFullScreen = nil
                self.enter(window, appState: appState)
            }
            return
        }
        self.window = window
        frameBefore = window.frame
        minimumBefore = window.contentMinSize
        levelBefore = window.level
        behaviorBefore = window.collectionBehavior
        isActive = true
        appState.setMiniWindow(true)
        // The view's smaller minimum size reaches the window on the next pass.
        DispatchQueue.main.async { [self] in
            guard isActive else { return }
            keepAbove(window)
            for button in Self.buttons { window.standardWindowButton(button)?.isHidden = true }
            window.contentMinSize = Self.smallest
            window.contentAspectRatio = NSSize(width: 16, height: 9)
            window.setFrame(Self.frame(in: (window.screen ?? NSScreen.main)?.visibleFrame ?? frameBefore), display: true, animate: true)
            // SwiftUI may set its own values again after the change of size.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak window] in
                guard let self, let window, self.isActive, self.window === window else { return }
                self.keepAbove(window)
            }
        }
    }

    private func keepAbove(_ window: NSWindow) {
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    /// Also called when the game ends, so that the next one opens at its normal size.
    func leave(appState: AppState) {
        guard isActive else { return }
        isActive = false
        if let window {
            window.level = levelBefore
            window.collectionBehavior = behaviorBefore
            for button in Self.buttons { window.standardWindowButton(button)?.isHidden = false }
            window.contentResizeIncrements = NSSize(width: 1, height: 1) // drops the fixed proportions
            window.contentMinSize = minimumBefore
            window.setFrame(frameBefore, display: true, animate: appState.isStreaming)
        }
        window = nil
        appState.setMiniWindow(false)
    }

    private static let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
}

extension AppState {
    func setMiniWindow(_ on: Bool) {
        guard on != isMiniWindow else { return }
        isMiniWindow = on
        applyPicture(settings.preferences)
    }
}

/// What is over the picture in the mini window: it moves with the mouse, and shows its buttons under the pointer.
struct MiniWindowControls: View {
    let isMuted: Bool
    let onSound: () -> Void, onEnlarge: () -> Void, onQuit: () -> Void
    @State private var isOver = false

    var body: some View {
        ZStack {
            WindowMover(onDoubleClick: onEnlarge)
            HStack(spacing: 14) {
                button(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", L("Son"), onSound)
                button("arrow.up.left.and.arrow.down.right", L("Agrandir"), onEnlarge)
                button("xmark", L("Quitter"), onQuit)
            }
            .opacity(isOver ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: isOver)
        }
        .onHover { isOver = $0 }
    }

    private func button(_ icon: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(Color.black.opacity(0.65), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
    }

    /// Clicks here move the window instead of pressing the console's touchpad.
    private struct WindowMover: NSViewRepresentable {
        let onDoubleClick: () -> Void
        func makeNSView(context: Context) -> Mover { Mover() }
        func updateNSView(_ view: Mover, context: Context) { view.onDoubleClick = onDoubleClick }

        final class Mover: NSView {
            var onDoubleClick: () -> Void = {}
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func mouseDown(with event: NSEvent) {
                if event.clickCount == 2 { onDoubleClick() } else { window?.performDrag(with: event) }
            }
        }
    }
}

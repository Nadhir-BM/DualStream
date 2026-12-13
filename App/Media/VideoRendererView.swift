import SwiftUI
import AVFoundation
import AppKit
import QuartzCore

public struct VideoRendererView: NSViewRepresentable {
    public let renderer: VideoToolboxRenderer
    public let displayMode: VideoDisplayMode
    /// Non-nil when frames are presented through Metal (upscaling / frame generation).
    public let presenter: MetalVideoPresenter?
    public let onMouseDown: (NSEvent, CGSize) -> Void
    public let onMouseUp: (NSEvent, CGSize) -> Void
    public let onMouseDragged: (NSEvent, CGSize) -> Void
    public let onScroll: (NSEvent) -> Void

    public init(
        renderer: VideoToolboxRenderer,
        displayMode: VideoDisplayMode,
        presenter: MetalVideoPresenter? = nil,
        onMouseDown: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseUp: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseDragged: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onScroll: @escaping (NSEvent) -> Void = { _ in }
    ) {
        self.renderer = renderer
        self.displayMode = displayMode
        self.presenter = presenter
        self.onMouseDown = onMouseDown
        self.onMouseUp = onMouseUp
        self.onMouseDragged = onMouseDragged
        self.onScroll = onScroll
    }

    public func makeNSView(context: Context) -> VideoContainerNSView {
        let view = VideoContainerNSView()
        renderer.displayLayer = view.displayLayer
        view.onMouseDown = onMouseDown
        view.onMouseUp = onMouseUp
        view.onMouseDragged = onMouseDragged
        view.onScroll = onScroll
        applyDisplayMode(displayMode, to: view.displayLayer)
        view.setPresenter(presenter, displayMode: displayMode)
        return view
    }

    public func updateNSView(_ nsView: VideoContainerNSView, context: Context) {
        // Only touch the layer when something actually changed: SwiftUI calls this often
        // and re-setting layer properties can trigger implicit layout work mid-stream.
        if renderer.displayLayer !== nsView.displayLayer {
            renderer.displayLayer = nsView.displayLayer
        }
        nsView.onMouseDown = onMouseDown
        nsView.onMouseUp = onMouseUp
        nsView.onMouseDragged = onMouseDragged
        nsView.onScroll = onScroll
        applyDisplayMode(displayMode, to: nsView.displayLayer)
        nsView.setPresenter(presenter, displayMode: displayMode)
    }

    private func applyDisplayMode(_ mode: VideoDisplayMode, to layer: AVSampleBufferDisplayLayer) {
        let gravity: AVLayerVideoGravity
        switch mode {
        case .fit: gravity = .resizeAspect
        case .fill: gravity = .resizeAspectFill
        case .stretch: gravity = .resize
        }
        if layer.videoGravity != gravity {
            layer.videoGravity = gravity
        }
    }
}

public final class VideoContainerNSView: NSView {
    public let displayLayer = AVSampleBufferDisplayLayer()
    /// Metal output used for FSR / MetalFX upscaling and frame generation.
    public let metalLayer = CAMetalLayer()
    private weak var presenter: MetalVideoPresenter?
    private var screenObserver: NSObjectProtocol?
    public var onMouseDown: ((NSEvent, CGSize) -> Void)?
    public var onMouseUp: ((NSEvent, CGSize) -> Void)?
    public var onMouseDragged: ((NSEvent, CGSize) -> Void)?
    public var onScroll: ((NSEvent) -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.isOpaque = true
        displayLayer.drawsAsynchronously = true
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
        layer?.addSublayer(displayLayer)
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.isHidden = true
        layer?.addSublayer(metalLayer)
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func setPresenter(_ newPresenter: MetalVideoPresenter?, displayMode: VideoDisplayMode) {
        if let newPresenter {
            newPresenter.displayMode = displayMode
            if presenter !== newPresenter {
                presenter = newPresenter
                updateScreenRefreshRate()
                updateDrawableSize()
                if window != nil {
                    newPresenter.attach(layer: metalLayer, view: self)
                }
            } else if window != nil {
                newPresenter.attach(layer: metalLayer, view: self)
            }
            if metalLayer.isHidden || !displayLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metalLayer.isHidden = false
                displayLayer.isHidden = true
                CATransaction.commit()
            }
        } else {
            if let oldPresenter = presenter {
                oldPresenter.stopDisplayLink()
                presenter = nil
            }
            if !metalLayer.isHidden || displayLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metalLayer.isHidden = true
                displayLayer.isHidden = false
                CATransaction.commit()
            }
        }
    }

    private func updateScreenRefreshRate() {
        let maxFPS = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        if maxFPS > 0 {
            presenter?.screenMaxFPS = maxFPS
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let window {
            updateScreenRefreshRate()
            updateDrawableSize()
            if let presenter {
                presenter.attach(layer: metalLayer, view: self)
            }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.updateScreenRefreshRate()
                self?.presenter?.followScreen(self?.window?.screen)
                self?.updateDrawableSize()
            }
        } else {
            presenter?.stopDisplayLink()
        }
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            presenter?.setNeedsRedraw()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isOpaque: Bool { true }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        metalLayer.frame = bounds
        updateDrawableSize()
        CATransaction.commit()
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func mouseDown(with event: NSEvent) {
        onMouseDown?(event, bounds.size)
    }

    public override func rightMouseDown(with event: NSEvent) {
        onMouseDown?(event, bounds.size)
    }

    public override func mouseUp(with event: NSEvent) {
        onMouseUp?(event, bounds.size)
    }

    public override func rightMouseUp(with event: NSEvent) {
        onMouseUp?(event, bounds.size)
    }

    public override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(event, bounds.size)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        onMouseDragged?(event, bounds.size)
    }

    /// Middle and side buttons (3, 4…) go through the same path; the button number tells them apart.
    public override func otherMouseDown(with event: NSEvent) {
        onMouseDown?(event, bounds.size)
    }

    public override func otherMouseUp(with event: NSEvent) {
        onMouseUp?(event, bounds.size)
    }

    public override func scrollWheel(with event: NSEvent) {
        // Trackpad momentum would fire many extra notches after the fingers lift.
        guard event.momentumPhase.isEmpty else { return }
        onScroll?(event)
    }
}

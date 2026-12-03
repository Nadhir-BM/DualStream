import SwiftUI
import AVFoundation
import AppKit

public struct VideoRendererView: NSViewRepresentable {
    public let renderer: VideoToolboxRenderer
    public let displayMode: VideoDisplayMode
    public let onMouseDown: (NSEvent, CGSize) -> Void
    public let onMouseUp: (NSEvent, CGSize) -> Void
    public let onMouseDragged: (NSEvent, CGSize) -> Void

    public init(
        renderer: VideoToolboxRenderer,
        displayMode: VideoDisplayMode,
        onMouseDown: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseUp: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseDragged: @escaping (NSEvent, CGSize) -> Void = { _, _ in }
    ) {
        self.renderer = renderer
        self.displayMode = displayMode
        self.onMouseDown = onMouseDown
        self.onMouseUp = onMouseUp
        self.onMouseDragged = onMouseDragged
    }

    public func makeNSView(context: Context) -> VideoContainerNSView {
        let view = VideoContainerNSView()
        renderer.displayLayer = view.displayLayer
        view.onMouseDown = onMouseDown
        view.onMouseUp = onMouseUp
        view.onMouseDragged = onMouseDragged
        applyDisplayMode(displayMode, to: view.displayLayer)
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
        applyDisplayMode(displayMode, to: nsView.displayLayer)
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
    public var onMouseDown: ((NSEvent, CGSize) -> Void)?
    public var onMouseUp: ((NSEvent, CGSize) -> Void)?
    public var onMouseDragged: ((NSEvent, CGSize) -> Void)?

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
}

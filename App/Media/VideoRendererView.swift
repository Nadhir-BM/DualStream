import SwiftUI
import AVFoundation
import AppKit

public struct VideoRendererView: NSViewRepresentable {
    public let renderer: VideoToolboxRenderer
    public let aspectMode: StreamAspectMode
    public let onMouseDown: (NSEvent, CGSize) -> Void
    public let onMouseUp: (NSEvent, CGSize) -> Void
    public let onMouseDragged: (NSEvent, CGSize) -> Void

    public init(
        renderer: VideoToolboxRenderer,
        aspectMode: StreamAspectMode,
        onMouseDown: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseUp: @escaping (NSEvent, CGSize) -> Void = { _, _ in },
        onMouseDragged: @escaping (NSEvent, CGSize) -> Void = { _, _ in }
    ) {
        self.renderer = renderer
        self.aspectMode = aspectMode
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
        applyAspectMode(aspectMode, to: view.displayLayer)
        return view
    }

    public func updateNSView(_ nsView: VideoContainerNSView, context: Context) {
        renderer.displayLayer = nsView.displayLayer
        nsView.onMouseDown = onMouseDown
        nsView.onMouseUp = onMouseUp
        nsView.onMouseDragged = onMouseDragged
        applyAspectMode(aspectMode, to: nsView.displayLayer)
    }

    private func applyAspectMode(_ mode: StreamAspectMode, to layer: AVSampleBufferDisplayLayer) {
        switch mode {
        case .fit:
            layer.videoGravity = .resizeAspect
        case .zoom:
            layer.videoGravity = .resizeAspectFill
        case .stretch:
            layer.videoGravity = .resize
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
        layer?.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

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

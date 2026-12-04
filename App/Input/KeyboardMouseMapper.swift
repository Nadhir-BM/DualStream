import Foundation
import AppKit
import DualStreamKit

@MainActor
public final class KeyboardMouseMapper {
    public var keyMap: [UInt16: String]
    private var pressedKeyCodes: Set<UInt16> = []
    private var virtualButtons: DSGamepadButtons = []
    private var state = DSGamepadState()

    private var mouseTouchID: Int8 = -1
    private var keyDownMonitor: Any?
    private var keyUpMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    public var onStateChanged: (() -> Void)?
    public var onEscapePressed: (() -> Void)?

    public init(keyMap: [UInt16: String]) {
        self.keyMap = keyMap
    }

    public func startMonitoring() {
        stopMonitoring()

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }
            if event.keyCode == 53 && event.modifierFlags.contains(.command) {
                self.onEscapePressed?()
                return nil
            }
            if self.keyMap[event.keyCode] != nil {
                if !event.isARepeat {
                    self.pressedKeyCodes.insert(event.keyCode)
                    self.rebuildState()
                    self.onStateChanged?()
                }
                return nil
            }
            return event
        }

        // Switching app (⌘-Tab, notification…) swallows the key-up: release everything so no
        // button stays stuck on the console.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.pressedKeyCodes.isEmpty || self.mouseTouchID >= 0 else { return }
                self.pressedKeyCodes.removeAll()
                if self.mouseTouchID >= 0 {
                    self.state.endTouch(id: self.mouseTouchID)
                    self.mouseTouchID = -1
                }
                self.state.buttons.remove(.touchpad)
                self.rebuildState()
                self.onStateChanged?()
            }
        }

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self else { return event }
            if self.pressedKeyCodes.remove(event.keyCode) != nil {
                self.rebuildState()
                self.onStateChanged?()
                return nil
            }
            return event
        }
    }

    public func stopMonitoring() {
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
        if let m = keyUpMonitor { NSEvent.removeMonitor(m) }
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        keyDownMonitor = nil
        keyUpMonitor = nil
        pressedKeyCodes.removeAll()
        virtualButtons = []
        mouseTouchID = -1
        state = DSGamepadState()
    }

    public func currentState() -> DSGamepadState {
        state
    }

    public func handleTouchpadMouseDown(normalizedX: CGFloat, normalizedY: CGFloat, clickButton: Bool) {
        let psX = UInt16(max(0, min(1920, normalizedX * 1920.0)))
        let psY = UInt16(max(0, min(1079, normalizedY * 1079.0)))
        if mouseTouchID >= 0 {
            state.endTouch(id: mouseTouchID)
        }
        mouseTouchID = state.beginTouch(x: psX, y: psY)
        if clickButton {
            state.buttons.insert(.touchpad)
        }
        onStateChanged?()
    }

    public func handleTouchpadMouseUp() {
        if mouseTouchID >= 0 {
            state.endTouch(id: mouseTouchID)
            mouseTouchID = -1
        }
        state.buttons.remove(.touchpad)
        onStateChanged?()
    }

    public func handleTouchpadMouseMoved(normalizedX: CGFloat, normalizedY: CGFloat) {
        let psX = UInt16(max(0, min(1920, normalizedX * 1920.0)))
        let psY = UInt16(max(0, min(1079, normalizedY * 1079.0)))
        if mouseTouchID >= 0 {
            state.updateTouch(id: mouseTouchID, x: psX, y: psY)
        } else {
            mouseTouchID = state.beginTouch(x: psX, y: psY)
        }
        onStateChanged?()
    }

    public func setVirtualButton(_ button: DSGamepadButtons, pressed: Bool) {
        if pressed {
            virtualButtons.insert(button)
        } else {
            virtualButtons.remove(button)
        }
        rebuildState()
        onStateChanged?()
    }

    private func rebuildState() {
        let activeActions = Set(pressedKeyCodes.compactMap { keyMap[$0] })
        let touchButtonActive = state.buttons.contains(.touchpad)
        let savedTouch0 = state.touch0
        let savedTouch1 = state.touch1
        let savedNextTouch = state.nextTouchID

        state = DSGamepadState()
        state.touch0 = savedTouch0
        state.touch1 = savedTouch1
        state.nextTouchID = savedNextTouch

        var buttons = virtualButtons
        if touchButtonActive { buttons.insert(.touchpad) }

        if activeActions.contains("cross") { buttons.insert(.cross) }
        if activeActions.contains("circle") { buttons.insert(.circle) }
        if activeActions.contains("square") { buttons.insert(.square) }
        if activeActions.contains("triangle") { buttons.insert(.triangle) }
        if activeActions.contains("dpad_up") { buttons.insert(.dpadUp) }
        if activeActions.contains("dpad_down") { buttons.insert(.dpadDown) }
        if activeActions.contains("dpad_left") { buttons.insert(.dpadLeft) }
        if activeActions.contains("dpad_right") { buttons.insert(.dpadRight) }
        if activeActions.contains("l1") { buttons.insert(.l1) }
        if activeActions.contains("r1") { buttons.insert(.r1) }
        if activeActions.contains("l3") { buttons.insert(.l3) }
        if activeActions.contains("r3") { buttons.insert(.r3) }
        if activeActions.contains("options") { buttons.insert(.options) }
        if activeActions.contains("share") { buttons.insert(.share) }
        if activeActions.contains("ps") { buttons.insert(.psHome) }
        if activeActions.contains("touchpad") { buttons.insert(.touchpad) }

        state.buttons = buttons
        state.l2Analog = activeActions.contains("l2") ? 255 : 0
        state.r2Analog = activeActions.contains("r2") ? 255 : 0

        var lx: Int32 = 0
        var ly: Int32 = 0
        if activeActions.contains("left_stick_left") { lx -= 32767 }
        if activeActions.contains("left_stick_right") { lx += 32767 }
        if activeActions.contains("left_stick_up") { ly -= 32767 }
        if activeActions.contains("left_stick_down") { ly += 32767 }
        state.leftStickX = Int16(clamping: lx)
        state.leftStickY = Int16(clamping: ly)

        var rx: Int32 = 0
        var ry: Int32 = 0
        if activeActions.contains("right_stick_left") { rx -= 32767 }
        if activeActions.contains("right_stick_right") { rx += 32767 }
        if activeActions.contains("right_stick_up") { ry -= 32767 }
        if activeActions.contains("right_stick_down") { ry += 32767 }
        state.rightStickX = Int16(clamping: rx)
        state.rightStickY = Int16(clamping: ry)
    }
}

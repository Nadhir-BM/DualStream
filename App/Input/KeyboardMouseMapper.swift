import Foundation
import AppKit
import ChiakiCore
import CChiaki

@MainActor
public final class KeyboardMouseMapper {
    private var state = ChiakiControllerState()
    private var pressedKeyCodes = Set<UInt16>()
    private var mouseTouchID: Int8 = -1
    private var isPS5: Bool = true
    private var keyMonitor: Any?

    public var keyboardEnabled: Bool = true
    public var mouseTouchEnabled: Bool = true
    public var keyMappings: [String: UInt16] = SettingsStore.defaultKeyMappings()
    public var onStateChanged: (() -> Void)?
    public var onToggleStreamMenu: (() -> Void)?

    public init() {
        chiaki_controller_state_set_idle(&state)
    }

    public func configure(isPS5: Bool, keyboardEnabled: Bool, mouseTouchEnabled: Bool, keyMappings: [String: UInt16]) {
        self.isPS5 = isPS5
        self.keyboardEnabled = keyboardEnabled
        self.mouseTouchEnabled = mouseTouchEnabled
        self.keyMappings = keyMappings
        reset()
    }

    public func startMonitoringKeys() {
        stopMonitoringKeys()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            if event.modifierFlags.contains(.control), event.charactersIgnoringModifiers?.lowercased() == "o" {
                if event.type == .keyDown && !event.isARepeat {
                    self.onToggleStreamMenu?()
                }
                return nil
            }
            guard self.keyboardEnabled else { return event }
            if event.isARepeat { return nil }
            let handled = self.handleKeyEvent(keyCode: event.keyCode, isPressed: event.type == .keyDown)
            return handled ? nil : event
        }
    }

    public func stopMonitoringKeys() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    public func reset() {
        pressedKeyCodes.removeAll()
        mouseTouchID = -1
        chiaki_controller_state_set_idle(&state)
    }

    public func currentState() -> ChiakiControllerState {
        state
    }

    @discardableResult
    public func handleKeyEvent(keyCode: UInt16, isPressed: Bool) -> Bool {
        guard keyMappings.values.contains(keyCode) else {
            return false
        }
        if isPressed {
            pressedKeyCodes.insert(keyCode)
        } else {
            pressedKeyCodes.remove(keyCode)
        }
        recomputeKeyboardState()
        onStateChanged?()
        return true
    }

    public func handleMouseDown(event: NSEvent) {
        guard mouseTouchEnabled else { return }
        if event.buttonNumber != 0 {
            state.buttons |= ChiakiControllerButtons.touchpad.rawValue
            onStateChanged?()
        }
    }

    public func handleMouseUp(event: NSEvent) {
        guard mouseTouchEnabled else { return }
        if event.buttonNumber == 0, mouseTouchID >= 0 {
            chiaki_controller_state_stop_touch(&state, UInt8(mouseTouchID))
            mouseTouchID = -1
        }
        state.buttons &= ~ChiakiControllerButtons.touchpad.rawValue
        onStateChanged?()
    }

    public func handleMouseDragged(event: NSEvent, viewSize: CGSize) {
        guard mouseTouchEnabled, viewSize.width > 0, viewSize.height > 0 else { return }
        let loc = event.locationInWindow
        let normX = max(0, min(1, loc.x / viewSize.width))
        let normY = max(0, min(1, 1.0 - (loc.y / viewSize.height)))
        let maxX: Double = isPS5 ? 1919.0 : 1920.0
        let maxY: Double = isPS5 ? 1079.0 : 942.0
        let psX = UInt16(normX * maxX)
        let psY = UInt16(normY * maxY)

        if mouseTouchID >= 0 {
            chiaki_controller_state_set_touch_pos(&state, UInt8(mouseTouchID), psX, psY)
        } else {
            mouseTouchID = chiaki_controller_state_start_touch(&state, psX, psY)
        }
        onStateChanged?()
    }

    public func setVirtualButton(_ button: ChiakiControllerButtons, pressed: Bool) {
        if pressed {
            state.buttons |= button.rawValue
        } else {
            state.buttons &= ~button.rawValue
        }
        onStateChanged?()
    }

    private func recomputeKeyboardState() {
        let savedTouch = state.touches
        let savedTouchNext = state.touch_id_next
        let touchButton = state.buttons & ChiakiControllerButtons.touchpad.rawValue
        chiaki_controller_state_set_idle(&state)
        state.touches = savedTouch
        state.touch_id_next = savedTouchNext

        func isActive(_ action: String) -> Bool {
            guard let code = keyMappings[action] else { return false }
            return pressedKeyCodes.contains(code)
        }

        var buttons: UInt32 = touchButton
        if isActive("cross") { buttons |= ChiakiControllerButtons.cross.rawValue }
        if isActive("circle") { buttons |= ChiakiControllerButtons.circle.rawValue }
        if isActive("square") { buttons |= ChiakiControllerButtons.square.rawValue }
        if isActive("triangle") { buttons |= ChiakiControllerButtons.triangle.rawValue }
        if isActive("dpadUp") { buttons |= ChiakiControllerButtons.dpadUp.rawValue }
        if isActive("dpadDown") { buttons |= ChiakiControllerButtons.dpadDown.rawValue }
        if isActive("dpadLeft") { buttons |= ChiakiControllerButtons.dpadLeft.rawValue }
        if isActive("dpadRight") { buttons |= ChiakiControllerButtons.dpadRight.rawValue }
        if isActive("l1") { buttons |= ChiakiControllerButtons.l1.rawValue }
        if isActive("r1") { buttons |= ChiakiControllerButtons.r1.rawValue }
        if isActive("l3") { buttons |= ChiakiControllerButtons.l3.rawValue }
        if isActive("r3") { buttons |= ChiakiControllerButtons.r3.rawValue }
        if isActive("options") { buttons |= ChiakiControllerButtons.options.rawValue }
        if isActive("share") { buttons |= ChiakiControllerButtons.share.rawValue }
        if isActive("touchpad") { buttons |= ChiakiControllerButtons.touchpad.rawValue }
        if isActive("ps") { buttons |= ChiakiControllerButtons.ps.rawValue }

        state.buttons = buttons
        state.l2_state = isActive("l2") ? 255 : 0
        state.r2_state = isActive("r2") ? 255 : 0

        var lx: Int32 = 0
        var ly: Int32 = 0
        if isActive("leftStickLeft") { lx -= 32767 }
        if isActive("leftStickRight") { lx += 32767 }
        if isActive("leftStickUp") { ly -= 32767 }
        if isActive("leftStickDown") { ly += 32767 }
        state.left_x = Int16(max(-32767, min(32767, lx)))
        state.left_y = Int16(max(-32767, min(32767, ly)))

        var rx: Int32 = 0
        var ry: Int32 = 0
        if isActive("rightStickLeft") { rx -= 32767 }
        if isActive("rightStickRight") { rx += 32767 }
        if isActive("rightStickUp") { ry -= 32767 }
        if isActive("rightStickDown") { ry += 32767 }
        state.right_x = Int16(max(-32767, min(32767, rx)))
        state.right_y = Int16(max(-32767, min(32767, ry)))
    }
}

import Foundation
import AppKit
import DualStreamKit

/// Turns keyboard keys, mouse buttons, the scroll wheel and mouse movement into a PlayStation
/// controller state, following the active `ControlProfile`.
@MainActor
public final class KeyboardMouseMapper {
    /// Set while the bindings screen is capturing a key so already-bound keys are not swallowed.
    public static var isCapturingKeyRebind = false

    public private(set) var profile: ControlProfile
    private var table: [InputTrigger: PSAction]

    private var pressedKeyCodes: Set<UInt16> = []
    private var pressedMouseButtons: Set<Int> = []
    private var scrollPulseUntil: [InputTrigger: CFAbsoluteTime] = [:]
    private var state = DSGamepadState()

    private var mouseTouchID: Int8 = -1
    private var mouseFilter: MouseStickFilter
    private var mouseStick: (x: Double, y: Double) = (0, 0)
    private var sampleTimer: Timer?
    private var lastSample: CFAbsoluteTime = 0
    private weak var streamWindow: NSWindow?

    private var keyDownMonitor: Any?
    /// Screenshot shortcut (Réglages › Captures), checked before any key goes to the console.
    public var captureShortcut: CaptureShortcut = .default
    public var onCaptureShortcut: (() -> Void)?
    private var keyUpMonitor: Any?
    private var flagsMonitor: Any?
    private var moveMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    /// True while the cursor is hidden and locked so the mouse drives a stick.
    public private(set) var isCursorCaptured = false

    public var onStateChanged: (() -> Void)?
    public var onEscapePressed: (() -> Void)?
    public var onCaptureChanged: ((Bool) -> Void)?

    public init(profile: ControlProfile) {
        self.profile = profile
        self.table = profile.triggerTable
        self.mouseFilter = MouseStickFilter(settings: profile.mouse)
    }

    public func setProfile(_ profile: ControlProfile) {
        guard profile != self.profile else { return }
        self.profile = profile
        table = profile.triggerTable
        mouseFilter.settings = profile.mouse
        if !mouseDrivesStick { releaseCursor() }
        rebuildState()
        onStateChanged?()
    }

    /// Mouse movement goes to a stick (not the touchpad) in this profile.
    public var mouseDrivesStick: Bool {
        profile.mouse.moveTarget == .leftStick || profile.mouse.moveTarget == .rightStick
    }

    /// A click on the picture should first lock the cursor rather than press a button.
    public var wantsCursorCapture: Bool { mouseDrivesStick && profile.mouse.captureCursor && !isCursorCaptured }

    public func startMonitoring() {
        stopMonitoring()

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if Self.isCapturingKeyRebind { return event }
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }
            if self.captureShortcut.matches(event) {
                if !event.isARepeat { self.onCaptureShortcut?() }
                return nil
            }
            if event.keyCode == 53 && event.modifierFlags.contains(.command) {
                self.releaseCursor()
                self.onEscapePressed?()
                return nil
            }
            // Never swallow macOS ⌘ shortcuts (⌘Q, ⌘W, ⌘H, ⌘M, ⌘Tab…)
            if event.modifierFlags.contains(.command) { return event }
            if self.table[.key(event.keyCode)] != nil {
                if !event.isARepeat {
                    self.pressedKeyCodes.insert(event.keyCode)
                    self.rebuildState()
                    self.onStateChanged?()
                }
                return nil
            }
            return event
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

        // Modifier keys (⇧, ctrl, ⌥) arrive as flagsChanged. ⌘ always frees the cursor.
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            if event.modifierFlags.contains(.command) { self.releaseCursor() }
            guard !Self.isCapturingKeyRebind, let flag = Self.modifierFlag(for: event.keyCode) else { return event }
            guard self.table[.key(event.keyCode)] != nil else { return event }
            let down = event.modifierFlags.contains(flag)
            let changed = down ? self.pressedKeyCodes.insert(event.keyCode).inserted : self.pressedKeyCodes.remove(event.keyCode) != nil
            if changed {
                self.rebuildState()
                self.onStateChanged?()
            }
            return event
        }

        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] event in
            guard let self, self.mouseDrivesStick else { return event }
            let inGame = self.isCursorCaptured
                || (!self.profile.mouse.captureCursor && event.window != nil && event.window === self.streamWindow)
            if inGame {
                self.mouseFilter.feed(dx: Double(event.deltaX), dy: Double(event.deltaY))
                self.ensureSampling()
            }
            return event
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseEverything() }
        }
    }

    public func stopMonitoring() {
        for m in [keyDownMonitor, keyUpMonitor, flagsMonitor, moveMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(m) }
        keyDownMonitor = nil; keyUpMonitor = nil; flagsMonitor = nil; moveMonitor = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        releaseCursor()
        sampleTimer?.invalidate()
        sampleTimer = nil
        pressedKeyCodes.removeAll()
        pressedMouseButtons.removeAll()
        scrollPulseUntil.removeAll()
        mouseFilter.reset()
        mouseStick = (0, 0)
        mouseTouchID = -1
        state = DSGamepadState()
    }

    public func currentState() -> DSGamepadState { state }

    // MARK: Cursor capture

    public func captureCursor(in window: NSWindow?) {
        streamWindow = window ?? streamWindow
        guard mouseDrivesStick, profile.mouse.captureCursor, !isCursorCaptured else { return }
        isCursorCaptured = true
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        onCaptureChanged?(true)
    }

    public func releaseCursor() {
        guard isCursorCaptured else { return }
        isCursorCaptured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        mouseFilter.reset()
        mouseStick = (0, 0)
        rebuildState()
        onStateChanged?()
        onCaptureChanged?(false)
    }

    private func releaseEverything() {
        releaseCursor()
        let hadInput = !pressedKeyCodes.isEmpty || !pressedMouseButtons.isEmpty || mouseTouchID >= 0
        pressedKeyCodes.removeAll()
        pressedMouseButtons.removeAll()
        scrollPulseUntil.removeAll()
        if mouseTouchID >= 0 {
            state.endTouch(id: mouseTouchID)
            mouseTouchID = -1
        }
        guard hadInput else { return }
        rebuildState()
        onStateChanged?()
    }

    // MARK: Mouse buttons and wheel

    /// Returns true when the profile binds this mouse button (the event is then consumed).
    @discardableResult
    public func handleMouseButton(_ button: Int, down: Bool, window: NSWindow?) -> Bool {
        if window != nil { streamWindow = window }
        guard table[.mouse(button)] != nil else { return false }
        let changed = down ? pressedMouseButtons.insert(button).inserted : pressedMouseButtons.remove(button) != nil
        if changed {
            rebuildState()
            onStateChanged?()
        }
        return true
    }

    public func handleScroll(deltaY: CGFloat) {
        guard abs(deltaY) > 0.1 else { return }
        let trigger: InputTrigger = deltaY > 0 ? .scrollUp : .scrollDown
        guard table[trigger] != nil else { return }
        // A notch presses the button for 90 ms: long enough for every game to see it.
        let now = CFAbsoluteTimeGetCurrent()
        let wasDown = (scrollPulseUntil[trigger] ?? 0) > now
        scrollPulseUntil[trigger] = now + 0.09
        if !wasDown {
            rebuildState()
            onStateChanged?()
        }
        ensureSampling()
    }

    // MARK: Touchpad (mouse drag on the picture)

    public func handleTouchpadMouseDown(normalizedX: CGFloat, normalizedY: CGFloat, clickButton: Bool) {
        let psX = UInt16(max(0, min(1920, normalizedX * 1920.0)))
        let psY = UInt16(max(0, min(1079, normalizedY * 1079.0)))
        if mouseTouchID >= 0 { state.endTouch(id: mouseTouchID) }
        mouseTouchID = state.beginTouch(x: psX, y: psY)
        if clickButton { state.buttons.insert(.touchpad) }
        onStateChanged?()
    }

    public func handleTouchpadMouseUp() {
        if mouseTouchID >= 0 {
            state.endTouch(id: mouseTouchID)
            mouseTouchID = -1
        }
        rebuildState()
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

    // MARK: Sampling (mouse → stick, wheel pulses)

    private func ensureSampling() {
        guard sampleTimer == nil else { return }
        lastSample = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 1.0 / 125.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sampleTimer = timer
    }

    private func sampleTick() {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = max(0.001, now - lastSample)
        lastSample = now
        var changed = false

        let expired = scrollPulseUntil.filter { $0.value <= now }.map(\.key)
        for t in expired { scrollPulseUntil.removeValue(forKey: t) }
        if !expired.isEmpty { changed = true }

        let stick: (x: Double, y: Double) = mouseDrivesStick ? mouseFilter.sample(dt: dt) : (0, 0)
        if stick.x != mouseStick.x || stick.y != mouseStick.y {
            mouseStick = stick
            changed = true
        }
        if changed {
            rebuildState()
            onStateChanged?()
        }
        // Stop the timer when nothing moves: no idle wake-ups during a session.
        if scrollPulseUntil.isEmpty, mouseStick.x == 0, mouseStick.y == 0 {
            sampleTimer?.invalidate()
            sampleTimer = nil
        }
    }

    // MARK: State

    /// Actions held right now by any key, mouse button or wheel pulse.
    var activeActions: Set<PSAction> {
        var set = Set<PSAction>()
        for code in pressedKeyCodes { if let a = table[.key(code)] { set.insert(a) } }
        for b in pressedMouseButtons { if let a = table[.mouse(b)] { set.insert(a) } }
        let now = CFAbsoluteTimeGetCurrent()
        for (t, until) in scrollPulseUntil where until > now { if let a = table[t] { set.insert(a) } }
        return set
    }

    private func rebuildState() {
        var next = Self.makeState(actions: activeActions, sticks: profile.sticks,
                                  mouseTarget: profile.mouse.moveTarget, mouseStick: mouseStick)
        next.touch0 = state.touch0
        next.touch1 = state.touch1
        next.nextTouchID = state.nextTouchID
        if mouseTouchID >= 0, state.buttons.contains(.touchpad) { next.buttons.insert(.touchpad) }
        state = next
    }

    /// Pure: the controller state for a set of held actions plus the mouse stick (-1 … 1).
    nonisolated static func makeState(actions: Set<PSAction>, sticks: StickTuning,
                                      mouseTarget: MouseMoveTarget, mouseStick: (x: Double, y: Double)) -> DSGamepadState {
        var s = DSGamepadState()
        var buttons: DSGamepadButtons = []
        for a in actions { if let b = a.button { buttons.insert(b) } }
        s.buttons = buttons
        let pressure = UInt8((max(0.1, min(1, sticks.keyTriggerPressure)) * 255).rounded())
        s.l2Analog = actions.contains(.l2) ? pressure : 0
        s.r2Analog = actions.contains(.r2) ? pressure : 0

        let amount = max(0.1, min(1, sticks.keyStickAmount))
        func axis(_ neg: PSAction, _ pos: PSAction) -> Double {
            (actions.contains(pos) ? 1.0 : 0) - (actions.contains(neg) ? 1.0 : 0)
        }
        var lx = axis(.leftStickLeft, .leftStickRight), ly = axis(.leftStickUp, .leftStickDown)
        var rx = axis(.rightStickLeft, .rightStickRight), ry = axis(.rightStickUp, .rightStickDown)
        // Diagonals keep the same speed as straight lines (a real stick stays in a circle).
        func norm(_ x: inout Double, _ y: inout Double) {
            let m = (x * x + y * y).squareRoot()
            if m > 1 { x /= m; y /= m }
            x *= amount; y *= amount
        }
        norm(&lx, &ly)
        norm(&rx, &ry)
        if sticks.invertLeftY { ly = -ly }
        if sticks.invertRightY { ry = -ry }
        if sticks.invertRightX { rx = -rx }

        // The mouse takes over its stick while it moves; keys still work when it is still.
        if mouseStick.x != 0 || mouseStick.y != 0 {
            switch mouseTarget {
            case .rightStick: rx = mouseStick.x; ry = mouseStick.y
            case .leftStick: lx = mouseStick.x; ly = mouseStick.y
            case .touchpad, .none: break
            }
        }
        func i16(_ v: Double) -> Int16 { Int16((max(-1, min(1, v)) * 32767).rounded()) }
        s.leftStickX = i16(lx); s.leftStickY = i16(ly)
        s.rightStickX = i16(rx); s.rightStickY = i16(ry)
        return s
    }

    /// Modifier keys report through flagsChanged; this is the flag each one sets.
    nonisolated static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 56, 60: return .shift
        case 59, 62: return .control
        case 58, 61: return .option
        case 57: return .capsLock
        default: return nil
        }
    }
}

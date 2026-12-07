import Foundation
import os
import DualStreamKit

/// A PlayStation input that a controller button or a keyboard key can trigger.
public enum PSAction: String, CaseIterable, Identifiable, Sendable {
    case cross, circle, square, triangle
    case l1, r1, l2, r2, l3, r3
    case dpadUp = "dpad_up", dpadDown = "dpad_down", dpadLeft = "dpad_left", dpadRight = "dpad_right"
    case options, share, ps, touchpad
    case leftStickUp = "left_stick_up", leftStickDown = "left_stick_down"
    case leftStickLeft = "left_stick_left", leftStickRight = "left_stick_right"
    case rightStickUp = "right_stick_up", rightStickDown = "right_stick_down"
    case rightStickLeft = "right_stick_left", rightStickRight = "right_stick_right"

    public var id: String { rawValue }

    /// Short symbol drawn in the button badge.
    public var glyph: String {
        switch self {
        case .cross: return "✕"
        case .circle: return "○"
        case .square: return "□"
        case .triangle: return "△"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return "L2"
        case .r2: return "R2"
        case .l3: return "L3"
        case .r3: return "R3"
        case .dpadUp: return "↑"
        case .dpadDown: return "↓"
        case .dpadLeft: return "←"
        case .dpadRight: return "→"
        case .options: return "≡"
        case .share: return "⇪"
        case .ps: return "PS"
        case .touchpad: return "▭"
        case .leftStickUp: return "L↑"
        case .leftStickDown: return "L↓"
        case .leftStickLeft: return "L←"
        case .leftStickRight: return "L→"
        case .rightStickUp: return "R↑"
        case .rightStickDown: return "R↓"
        case .rightStickLeft: return "R←"
        case .rightStickRight: return "R→"
        }
    }

    public var label: String {
        switch self {
        case .cross: return L("Croix")
        case .circle: return L("Rond")
        case .square: return L("Carré")
        case .triangle: return "Triangle"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return L("L2 (gâchette)")
        case .r2: return L("R2 (gâchette)")
        case .l3: return L("L3 (clic stick gauche)")
        case .r3: return L("R3 (clic stick droit)")
        case .dpadUp: return L("Croix directionnelle haut")
        case .dpadDown: return L("Croix directionnelle bas")
        case .dpadLeft: return L("Croix directionnelle gauche")
        case .dpadRight: return L("Croix directionnelle droite")
        case .options: return "Options"
        case .share: return "Create / Share"
        case .ps: return L("Bouton PS")
        case .touchpad: return L("Clic pavé tactile")
        case .leftStickUp: return L("Stick gauche haut")
        case .leftStickDown: return L("Stick gauche bas")
        case .leftStickLeft: return L("Stick gauche gauche")
        case .leftStickRight: return L("Stick gauche droite")
        case .rightStickUp: return L("Stick droit haut")
        case .rightStickDown: return L("Stick droit bas")
        case .rightStickLeft: return L("Stick droit gauche")
        case .rightStickRight: return L("Stick droit droite")
        }
    }

    /// Badge colour family (face buttons use the PlayStation colours).
    public var tint: (r: Double, g: Double, b: Double)? {
        switch self {
        case .cross: return (0.45, 0.62, 1.0)
        case .circle: return (1.0, 0.36, 0.40)
        case .square: return (0.93, 0.52, 0.86)
        case .triangle: return (0.25, 0.85, 0.70)
        default: return nil
        }
    }

    /// Physical controller buttons that can be remapped (sticks stay analog).
    public static let remappableButtons: [PSAction] = [
        .cross, .circle, .square, .triangle,
        .l1, .r1, .l2, .r2, .l3, .r3,
        .dpadUp, .dpadDown, .dpadLeft, .dpadRight,
        .options, .share, .touchpad, .ps
    ]

    var button: DSGamepadButtons? {
        switch self {
        case .cross: return .cross
        case .circle: return .circle
        case .square: return .square
        case .triangle: return .triangle
        case .l1: return .l1
        case .r1: return .r1
        case .l3: return .l3
        case .r3: return .r3
        case .dpadUp: return .dpadUp
        case .dpadDown: return .dpadDown
        case .dpadLeft: return .dpadLeft
        case .dpadRight: return .dpadRight
        case .options: return .options
        case .share: return .share
        case .ps: return .psHome
        case .touchpad: return .touchpad
        default: return nil
        }
    }
}

/// Special target meaning "this button does nothing".
public let PSActionDisabledID = "none"

public enum ControllerRemapper {
    /// Value (0…255) of a physical button in a state read from the controller.
    static func value(of action: PSAction, in state: DSGamepadState) -> UInt8 {
        switch action {
        case .l2: return state.l2Analog
        case .r2: return state.r2Analog
        default:
            guard let b = action.button else { return 0 }
            return state.buttons.contains(b) ? 255 : 0
        }
    }

    /// Applies `map` (physical action id → target action id) to the buttons and triggers of `state`.
    /// Sticks, touch and motion are left as they are. An empty map returns the state unchanged.
    public static func apply(_ map: [String: String], to state: DSGamepadState) -> DSGamepadState {
        guard !map.isEmpty else { return state }
        var out = state
        out.buttons = []
        out.l2Analog = 0
        out.r2Analog = 0
        // Buttons the map does not mention keep their own meaning (touchpad click etc. included).
        let mappedButtons = PSAction.remappableButtons.compactMap { $0.button }
            .reduce(into: DSGamepadButtons()) { $0.insert($1) }
        out.buttons = state.buttons.subtracting(mappedButtons)

        for physical in PSAction.remappableButtons {
            let v = value(of: physical, in: state)
            guard v > 0 else { continue }
            let targetID = map[physical.rawValue] ?? physical.rawValue
            guard targetID != PSActionDisabledID, let target = PSAction(rawValue: targetID) else { continue }
            switch target {
            case .l2: out.l2Analog = max(out.l2Analog, v)
            case .r2: out.r2Analog = max(out.r2Analog, v)
            case .leftStickUp: out.leftStickY = -32767
            case .leftStickDown: out.leftStickY = 32767
            case .leftStickLeft: out.leftStickX = -32767
            case .leftStickRight: out.leftStickX = 32767
            case .rightStickUp: out.rightStickY = -32767
            case .rightStickDown: out.rightStickY = 32767
            case .rightStickLeft: out.rightStickX = -32767
            case .rightStickRight: out.rightStickX = 32767
            default:
                // An analog trigger used as a button: pressed past ~30 %.
                if v >= 77, let b = target.button { out.buttons.insert(b) }
            }
        }
        return out
    }
}

/// Collects controller and keyboard input from any thread and forwards the merged state straight to
/// the session, without going through the main thread (which is busy drawing the interface).
public final class InputRouter: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var controllerStates: [ObjectIdentifier: DSGamepadState] = [:]
    private var physicalStates: [ObjectIdentifier: DSGamepadState] = [:]
    private var keyboardState = DSGamepadState()
    private var controllerMap: [String: String] = [:]
    private weak var session: DSRemotePlaySession?

    public init() {}

    public func setSession(_ session: DSRemotePlaySession?) {
        os_unfair_lock_lock(&lock)
        self.session = session
        if session == nil { keyboardState = DSGamepadState() }
        os_unfair_lock_unlock(&lock)
        publish()
    }

    public func setControllerMap(_ map: [String: String]) {
        os_unfair_lock_lock(&lock)
        controllerMap = map
        // Re-map what is currently held so a change applies immediately.
        for (id, physical) in physicalStates {
            controllerStates[id] = ControllerRemapper.apply(map, to: physical)
        }
        os_unfair_lock_unlock(&lock)
        publish()
    }

    /// Called on the controller input queue with the raw state read from the device.
    public func controllerChanged(_ id: ObjectIdentifier, physical: DSGamepadState) {
        os_unfair_lock_lock(&lock)
        physicalStates[id] = physical
        controllerStates[id] = ControllerRemapper.apply(controllerMap, to: physical)
        os_unfair_lock_unlock(&lock)
        publish()
    }

    public func controllerRemoved(_ id: ObjectIdentifier) {
        os_unfair_lock_lock(&lock)
        physicalStates.removeValue(forKey: id)
        controllerStates.removeValue(forKey: id)
        os_unfair_lock_unlock(&lock)
        publish()
    }

    public func keyboardChanged(_ state: DSGamepadState) {
        os_unfair_lock_lock(&lock)
        keyboardState = state
        os_unfair_lock_unlock(&lock)
        publish()
    }

    /// Raw buttons pressed on the controllers right now (for the mapping screen).
    public func physicalSnapshot() -> DSGamepadState {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return physicalStates.values.reduce(DSGamepadState()) { DSGamepadState.merged($0, $1) }
    }

    /// What is sent to the console right now (after remapping).
    public func mappedSnapshot() -> DSGamepadState {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let pads = controllerStates.values.reduce(DSGamepadState()) { DSGamepadState.merged($0, $1) }
        return DSGamepadState.merged(pads, keyboardState)
    }

    private func publish() {
        os_unfair_lock_lock(&lock)
        let target = session
        let pads = controllerStates.values.reduce(DSGamepadState()) { DSGamepadState.merged($0, $1) }
        let combined = DSGamepadState.merged(pads, keyboardState)
        os_unfair_lock_unlock(&lock)
        target?.updateGamepadState(combined)
    }
}

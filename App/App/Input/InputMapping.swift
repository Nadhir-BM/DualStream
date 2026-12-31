import Foundation
import os
import QuartzCore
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
    public static func apply(_ map: [String: String], to state: DSGamepadState) -> DSGamepadState {
        CompiledControllerMap(map).apply(to: state)
    }
}

/// A controller map resolved once (text ids → actions) so each controller report is remapped
/// without string lookups or allocations. Same result as the text map it comes from.
public struct CompiledControllerMap: Sendable {
    /// Buttons that a binding can move elsewhere; everything else passes through untouched.
    static let remappableMask: DSGamepadButtons = PSAction.remappableButtons.compactMap(\.button)
        .reduce(into: DSGamepadButtons()) { $0.insert($1) }

    /// One entry per remappable physical control, in `PSAction.remappableButtons` order; nil target = disabled.
    private let routes: [(physical: PSAction, target: PSAction?)]
    public let isIdentity: Bool

    public init(_ map: [String: String] = [:]) {
        isIdentity = map.isEmpty
        routes = PSAction.remappableButtons.map { physical in
            let targetID = map[physical.rawValue] ?? physical.rawValue
            return (physical, targetID == PSActionDisabledID ? nil : PSAction(rawValue: targetID))
        }
    }

    public func apply(to state: DSGamepadState) -> DSGamepadState {
        guard !isIdentity else { return state }
        var out = state
        out.l2Analog = 0
        out.r2Analog = 0
        out.buttons = state.buttons.subtracting(Self.remappableMask)

        for route in routes {
            let v = ControllerRemapper.value(of: route.physical, in: state)
            guard v > 0, let target = route.target else { continue }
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
                if v >= 77, let b = target.button { out.buttons.insert(b) }
            }
        }
        return out
    }
}

/// What the PS and Share buttons mean to the Mac: PS outside a stream starts a game; during a
/// stream a short Share press is a screenshot and only a held Share reaches the console.
struct ControllerButtonEvents: Equatable {
    enum Event: Equatable { case none, shortShare, idleHome, shareDown(CFAbsoluteTime) }

    /// When Share went down during a stream; nil while it is up.
    private(set) var shareDownAt: CFAbsoluteTime?
    /// Share held past the long-press delay: it now reaches the console (its Create menu).
    private(set) var shareForwarded = false
    /// PS was down at the last report.
    private(set) var homeDown = false

    mutating func update(buttons: DSGamepadButtons, inSession: Bool, now: CFAbsoluteTime) -> Event {
        var event = Event.none
        let homeNow = buttons.contains(.psHome)
        if homeNow && !homeDown && !inSession { event = .idleHome }
        homeDown = homeNow

        guard inSession else { return event }
        let shareNow = buttons.contains(.share)
        if shareNow, shareDownAt == nil {
            shareDownAt = now
            event = .shareDown(now)
        } else if !shareNow, shareDownAt != nil {
            if !shareForwarded { event = .shortShare }
            shareDownAt = nil
            shareForwarded = false
        }
        return event
    }

    /// The long-press delay is over for the press that started at `since`: true if Share now goes to the console.
    mutating func holdElapsed(since: CFAbsoluteTime) -> Bool {
        guard shareDownAt == since, !shareForwarded else { return false }
        shareForwarded = true
        return true
    }

    /// A stream starts or ends: forget Share, and treat a PS still held as already handled.
    mutating func reset(held: DSGamepadButtons) {
        shareDownAt = nil
        shareForwarded = false
        homeDown = held.contains(.psHome)
    }

    mutating func controllerLeft(remaining: DSGamepadButtons) {
        if !remaining.contains(.share) {
            shareDownAt = nil
            shareForwarded = false
        }
        homeDown = remaining.contains(.psHome)
    }
}

/// Stick positions of a DualSense input report, on the scale of the console (right and down are positive).
struct DirectSticks: Equatable, Sendable {
    var leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16

    /// Nil for a report that does not carry the full state (see `DualSenseMuteButtonMonitor.muteButtonState`).
    init?(reportID: UInt32, report: UnsafeBufferPointer<UInt8>) {
        let start = (report.count > 0 && UInt32(report[0]) == reportID) ? 1 : 0
        let payload = report.count - start
        let first: Int
        switch reportID {
        case 0x01 where payload >= 63: first = start
        case 0x31 where payload >= 77: first = start + 1
        default: return nil
        }
        func axis(_ i: Int) -> Int16 { Int16(max(-32_767, Int(report[first + i]) * 257 - 32_768)) }
        leftX = axis(0); leftY = axis(1); rightX = axis(2); rightY = axis(3)
    }

    func write(to state: inout DSGamepadState) {
        state.leftStickX = leftX; state.leftStickY = leftY
        state.rightStickX = rightX; state.rightStickY = rightY
    }
}

/// Collects controller and keyboard input from any thread and forwards the merged state straight to
/// the session without main-thread hops. Uses heap-allocated `OSAllocatedUnfairLock` so concurrent
/// calls never violate Swift dynamic `inout` exclusivity.
public final class InputRouter: @unchecked Sendable {
    private struct State {
        var controllerStates: [ObjectIdentifier: DSGamepadState] = [:]
        var physicalStates: [ObjectIdentifier: DSGamepadState] = [:]
        /// Sticks read in the controller's own reports: they replace the ones of GameController while they keep coming.
        var directSticks: [ObjectIdentifier: (sticks: DirectSticks, at: CFTimeInterval)] = [:]
        /// Disconnected controllers: a report of theirs still queued on the input queue must not
        /// bring their buttons back (they would stay held on the console).
        var removedControllers = Set<ObjectIdentifier>()
        var keyboardState = DSGamepadState()
        /// Pressed by the app itself, for a moment.
        var ownButtons = DSGamepadButtons()
        var controllerMap = CompiledControllerMap()
        var stickTuning = StickTuning()
        weak var session: DSRemotePlaySession?
        var buttonEvents = ControllerButtonEvents()

        /// Merges every source and hands the result to the session. Runs inside the lock: the
        /// controller queue and the keyboard (main thread) can publish at the same time, and an older
        /// merged state delivered last would undo a newer press or release until the next change.
        func publish() {
            guard let session else { return }
            session.updateGamepadState(merged())
        }

        func merged() -> DSGamepadState {
            var pads = controllerStates.values.reduce(DSGamepadState()) { DSGamepadState.merged($0, $1) }
            // A short Share press is a screenshot on the Mac: the console only gets a held Share.
            if !buttonEvents.shareForwarded { pads.buttons.remove(.share) }
            var all = DSGamepadState.merged(pads, keyboardState)
            all.buttons.formUnion(ownButtons)
            return all
        }

        var physicalButtons: DSGamepadButtons {
            physicalStates.values.reduce(DSGamepadButtons()) { $0.union($1.buttons) }
        }
    }

    /// Share held this long goes to the console instead of taking a screenshot.
    public static let shareLongPress: CFTimeInterval = 0.5
    /// Short Share press during a stream (called on the controller queue).
    public var onShortSharePress: (@Sendable () -> Void)? {
        get { callbacks.withLock { $0.share } }
        set { callbacks.withLock { $0.share = newValue } }
    }
    /// PS pressed while no stream runs (called on the controller queue).
    public var onIdleHomePress: (@Sendable () -> Void)? {
        get { callbacks.withLock { $0.home } }
        set { callbacks.withLock { $0.home = newValue } }
    }
    private struct Callbacks {
        var share: (@Sendable () -> Void)?
        var home: (@Sendable () -> Void)?
    }
    private let callbacks = OSAllocatedUnfairLock(initialState: Callbacks())

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    /// Read without the lock by the motion handler (gyro only matters while streaming).
    private let sessionAttached = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    /// True while a session receives the input.
    public var hasSession: Bool { sessionAttached.withLock { $0 } }

    public func setSession(_ session: DSRemotePlaySession?) {
        stateLock.withLock { s in
            s.session = session
            if session == nil { s.keyboardState = DSGamepadState() }
            s.ownButtons = []
            // A PS press that is still held when the stream starts or ends must not start a new one.
            s.buttonEvents.reset(held: s.physicalButtons)
            s.publish()
        }
        sessionAttached.withLock { $0 = session != nil }
    }

    /// A short press made by the app, added to what the player holds.
    public func press(_ button: DSGamepadButtons, for seconds: Double = 0.12) {
        stateLock.withLock { $0.ownButtons.insert(button); $0.publish() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.stateLock.withLock { $0.ownButtons.remove(button); $0.publish() }
        }
    }

    public func setControllerMap(_ map: [String: String]) {
        let compiled = CompiledControllerMap(map)
        stateLock.withLock { s in
            s.controllerMap = compiled
            for (id, physical) in s.physicalStates {
                s.controllerStates[id] = s.stickTuning.apply(to: compiled.apply(to: physical))
            }
            s.publish()
        }
    }

    /// Sensitivity, dead zones, curve and trigger threshold applied to physical controllers.
    public func setStickTuning(_ tuning: StickTuning) {
        stateLock.withLock { s in
            guard s.stickTuning != tuning else { return }
            s.stickTuning = tuning
            for (id, physical) in s.physicalStates {
                s.controllerStates[id] = tuning.apply(to: s.controllerMap.apply(to: physical))
            }
            s.publish()
        }
    }

    public func controllerChanged(_ id: ObjectIdentifier, physical: DSGamepadState) {
        let event: ControllerButtonEvents.Event = stateLock.withLock { s in
            guard !s.removedControllers.contains(id) else { return .none }
            var physical = physical
            if let direct = s.directSticks[id] {
                if CACurrentMediaTime() - direct.at < Self.directSticksLife {
                    direct.sticks.write(to: &physical)
                } else {
                    s.directSticks.removeValue(forKey: id)
                }
            }
            s.physicalStates[id] = physical
            s.controllerStates[id] = s.stickTuning.apply(to: s.controllerMap.apply(to: physical))
            let event = s.buttonEvents.update(buttons: s.physicalButtons, inSession: s.session != nil, now: CFAbsoluteTimeGetCurrent())
            s.publish()
            return event
        }
        switch event {
        case .none: break
        case .shortShare: onShortSharePress?()
        case .idleHome: onIdleHomePress?()
        case .shareDown(let since):
            // Still held after the delay: let the console have it (no report comes while it is held still).
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.shareLongPress) { [weak self] in
                self?.shareHoldElapsed(since: since)
            }
        }
    }

    /// Without a report for this long, the sticks of GameController are used again.
    static let directSticksLife: CFTimeInterval = 0.25

    /// Sticks as the controller sent them, called for every report of a DualSense during a game.
    func directSticksChanged(_ id: ObjectIdentifier, _ sticks: DirectSticks, now: CFTimeInterval = CACurrentMediaTime()) {
        stateLock.withLock { s in
            // The buttons come from GameController: wait for its first state.
            guard !s.removedControllers.contains(id), var physical = s.physicalStates[id] else { return }
            s.directSticks[id] = (sticks, now)
            let before = physical
            sticks.write(to: &physical)
            guard physical != before else { return }
            s.physicalStates[id] = physical
            s.controllerStates[id] = s.stickTuning.apply(to: s.controllerMap.apply(to: physical))
            s.publish()
        }
    }

    private func shareHoldElapsed(since: CFAbsoluteTime) {
        stateLock.withLock { s in
            guard s.buttonEvents.holdElapsed(since: since) else { return }
            s.publish()
        }
    }

    /// A controller is (again) connected under this id: its reports are taken.
    public func controllerAdded(_ id: ObjectIdentifier) {
        stateLock.withLock { s in
            _ = s.removedControllers.remove(id)
        }
    }

    public func controllerRemoved(_ id: ObjectIdentifier) {
        stateLock.withLock { s in
            s.removedControllers.insert(id)
            s.physicalStates.removeValue(forKey: id)
            s.controllerStates.removeValue(forKey: id)
            s.directSticks.removeValue(forKey: id)
            // Share was held on the controller that left: no screenshot when it "comes up".
            s.buttonEvents.controllerLeft(remaining: s.physicalButtons)
            s.publish()
        }
    }

    public func keyboardChanged(_ state: DSGamepadState) {
        stateLock.withLock { s in
            s.keyboardState = state
            s.publish()
        }
    }

    /// What the session receives right now: every controller (remapped and tuned) plus the keyboard.
    public func mergedState() -> DSGamepadState {
        stateLock.withLock { s in s.merged() }
    }

    /// Raw buttons pressed on the controllers right now (for the mapping screen).
    public func physicalSnapshot() -> DSGamepadState {
        stateLock.withLock { s in
            s.physicalStates.values.reduce(DSGamepadState()) { DSGamepadState.merged($0, $1) }
        }
    }
}

// MARK: - Keyboard / mouse control profiles

/// A keyboard key, a mouse button or a scroll direction that can drive a PlayStation action.
/// Stored as a short string ("key:13", "mouse:0", "scroll:up") so profiles stay readable when exported.
public struct InputTrigger: Hashable, Codable, Sendable, Identifiable, RawRepresentable {
    public enum Kind: Hashable, Sendable {
        case key(UInt16)
        /// 0 left, 1 right, 2 middle, 3 and 4 side buttons (as NSEvent.buttonNumber).
        case mouse(Int)
        case scrollUp, scrollDown
    }

    public let kind: Kind
    public var id: String { rawValue }

    public init(_ kind: Kind) { self.kind = kind }
    public static func key(_ code: UInt16) -> InputTrigger { InputTrigger(.key(code)) }
    public static func mouse(_ button: Int) -> InputTrigger { InputTrigger(.mouse(button)) }
    public static let scrollUp = InputTrigger(.scrollUp)
    public static let scrollDown = InputTrigger(.scrollDown)

    public var rawValue: String {
        switch kind {
        case .key(let c): return "key:\(c)"
        case .mouse(let b): return "mouse:\(b)"
        case .scrollUp: return "scroll:up"
        case .scrollDown: return "scroll:down"
        }
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "key": guard let c = UInt16(parts[1]) else { return nil }; kind = .key(c)
        case "mouse": guard let b = Int(parts[1]), (0...31).contains(b) else { return nil }; kind = .mouse(b)
        case "scroll":
            switch parts[1] { case "up": kind = .scrollUp; case "down": kind = .scrollDown; default: return nil }
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let t = InputTrigger(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad trigger \(raw)"))
        }
        self = t
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// What mouse movement drives during a session.
public enum MouseMoveTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Clicking and dragging on the picture moves a finger on the touchpad (previous behaviour).
    case touchpad
    case rightStick
    case leftStick
    case none

    public var id: String { rawValue }
}

/// Response curve applied to analog values (sticks, mouse → stick).
public enum ResponseCurve: String, Codable, CaseIterable, Identifiable, Sendable {
    case linear, smooth, aggressive
    public var id: String { rawValue }
    /// Exponent applied to the magnitude: > 1 gives finer control near the centre, < 1 a faster start.
    public var exponent: Double {
        switch self {
        case .linear: return 1.0
        case .smooth: return 1.6
        case .aggressive: return 0.7
        }
    }
}

public struct MouseSettings: Codable, Equatable, Sendable {
    public var moveTarget: MouseMoveTarget = .touchpad
    /// Hide and lock the cursor in the game window while the mouse drives a stick (⌘ releases it).
    public var captureCursor: Bool = true
    /// 0.1 … 5: how far the stick goes for a given mouse speed.
    public var sensitivity: Double = 1.0
    public var invertX: Bool = false
    public var invertY: Bool = false
    /// 0 … 0.4: smallest stick deflection sent as soon as the mouse moves (jumps over the game's own dead zone).
    public var deadZone: Double = 0.12
    /// 1 = none; above 1, fast movements turn the camera proportionally faster.
    public var acceleration: Double = 1.0
    /// 0 … 0.9: smoothing between successive samples (higher = smoother, slightly more delay).
    public var smoothing: Double = 0.35

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MouseSettings()
        moveTarget = (try? c.decodeIfPresent(MouseMoveTarget.self, forKey: .moveTarget)) ?? d.moveTarget
        captureCursor = (try? c.decodeIfPresent(Bool.self, forKey: .captureCursor)) ?? d.captureCursor
        sensitivity = (try? c.decodeIfPresent(Double.self, forKey: .sensitivity)) ?? d.sensitivity
        invertX = (try? c.decodeIfPresent(Bool.self, forKey: .invertX)) ?? d.invertX
        invertY = (try? c.decodeIfPresent(Bool.self, forKey: .invertY)) ?? d.invertY
        deadZone = (try? c.decodeIfPresent(Double.self, forKey: .deadZone)) ?? d.deadZone
        acceleration = (try? c.decodeIfPresent(Double.self, forKey: .acceleration)) ?? d.acceleration
        smoothing = (try? c.decodeIfPresent(Double.self, forKey: .smoothing)) ?? d.smoothing
    }
}

/// Sticks and triggers: applied to physical controllers and to keyboard-driven values.
public struct StickTuning: Codable, Equatable, Sendable {
    public var leftSensitivity: Double = 1.0
    public var rightSensitivity: Double = 1.0
    /// 0 … 0.4: physical stick values under this are sent as centred.
    public var leftDeadZone: Double = 0.0
    public var rightDeadZone: Double = 0.0
    public var invertLeftY: Bool = false
    public var invertRightY: Bool = false
    public var invertRightX: Bool = false
    public var curve: ResponseCurve = .linear
    /// 0 … 0.9: physical trigger travel ignored before L2 / R2 start to register.
    public var triggerThreshold: Double = 0.0
    /// 0.1 … 1: how far L2 / R2 are pressed when driven by a key or a mouse button.
    public var keyTriggerPressure: Double = 1.0
    /// 0.1 … 1: stick deflection when driven by keys (e.g. 0.5 to walk).
    public var keyStickAmount: Double = 1.0

    public init() {}

    /// True when it changes nothing (physical values pass through untouched).
    public var isIdentity: Bool {
        leftSensitivity == 1 && rightSensitivity == 1 && leftDeadZone == 0 && rightDeadZone == 0
            && !invertLeftY && !invertRightY && !invertRightX && curve == .linear && triggerThreshold == 0
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StickTuning()
        leftSensitivity = (try? c.decodeIfPresent(Double.self, forKey: .leftSensitivity)) ?? d.leftSensitivity
        rightSensitivity = (try? c.decodeIfPresent(Double.self, forKey: .rightSensitivity)) ?? d.rightSensitivity
        leftDeadZone = (try? c.decodeIfPresent(Double.self, forKey: .leftDeadZone)) ?? d.leftDeadZone
        rightDeadZone = (try? c.decodeIfPresent(Double.self, forKey: .rightDeadZone)) ?? d.rightDeadZone
        invertLeftY = (try? c.decodeIfPresent(Bool.self, forKey: .invertLeftY)) ?? d.invertLeftY
        invertRightY = (try? c.decodeIfPresent(Bool.self, forKey: .invertRightY)) ?? d.invertRightY
        invertRightX = (try? c.decodeIfPresent(Bool.self, forKey: .invertRightX)) ?? d.invertRightX
        curve = (try? c.decodeIfPresent(ResponseCurve.self, forKey: .curve)) ?? d.curve
        triggerThreshold = (try? c.decodeIfPresent(Double.self, forKey: .triggerThreshold)) ?? d.triggerThreshold
        keyTriggerPressure = (try? c.decodeIfPresent(Double.self, forKey: .keyTriggerPressure)) ?? d.keyTriggerPressure
        keyStickAmount = (try? c.decodeIfPresent(Double.self, forKey: .keyStickAmount)) ?? d.keyStickAmount
    }

    /// Shapes one stick: dead zone, response curve, sensitivity, inversion.
    static func shape(x: Int16, y: Int16, deadZone: Double, sensitivity: Double, curve: ResponseCurve,
                      invertX: Bool, invertY: Bool) -> (Int16, Int16) {
        var fx = Double(x) / 32767, fy = Double(y) / 32767
        if invertX { fx = -fx }
        if invertY { fy = -fy }
        let m = min(1, (fx * fx + fy * fy).squareRoot())
        guard m > deadZone, m > 0 else { return (0, 0) }
        var out = (m - deadZone) / max(0.0001, 1 - deadZone)
        out = pow(out, curve.exponent) * sensitivity
        let scale = min(out, 1) / m
        fx *= scale; fy *= scale
        let cx = max(-1, min(1, fx)), cy = max(-1, min(1, fy))
        return (Int16((cx * 32767).rounded()), Int16((cy * 32767).rounded()))
    }

    /// Applies the tuning to a physical controller state (sticks and triggers only).
    public func apply(to state: DSGamepadState) -> DSGamepadState {
        guard !isIdentity else { return state }
        var s = state
        (s.leftStickX, s.leftStickY) = Self.shape(x: state.leftStickX, y: state.leftStickY, deadZone: leftDeadZone,
                                                  sensitivity: leftSensitivity, curve: curve, invertX: false, invertY: invertLeftY)
        (s.rightStickX, s.rightStickY) = Self.shape(x: state.rightStickX, y: state.rightStickY, deadZone: rightDeadZone,
                                                    sensitivity: rightSensitivity, curve: curve, invertX: invertRightX, invertY: invertRightY)
        func trig(_ v: UInt8) -> UInt8 {
            let f = Double(v) / 255
            guard f > triggerThreshold else { return 0 }
            return UInt8((min(1, (f - triggerThreshold) / max(0.0001, 1 - triggerThreshold)) * 255).rounded())
        }
        s.l2Analog = trig(state.l2Analog)
        s.r2Analog = trig(state.r2Analog)
        return s
    }
}

public enum ControlProfileKind: String, Codable, CaseIterable, Sendable {
    case standard, keyboardMouse, fps, gta6, custom, user
}

/// A named set of keyboard / mouse bindings plus mouse and stick settings.
public struct ControlProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: ControlProfileKind
    /// PlayStation action (PSAction raw value) → up to two triggers.
    public var bindings: [String: [InputTrigger]]
    public var mouse: MouseSettings
    public var sticks: StickTuning

    public static let maxTriggersPerAction = 2

    public init(id: UUID = UUID(), name: String, kind: ControlProfileKind, bindings: [String: [InputTrigger]] = [:],
                mouse: MouseSettings = MouseSettings(), sticks: StickTuning = StickTuning()) {
        self.id = id
        self.name = name
        self.kind = kind
        self.bindings = bindings
        self.mouse = mouse
        self.sticks = sticks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? "Profil"
        kind = (try? c.decodeIfPresent(ControlProfileKind.self, forKey: .kind)) ?? .user
        let raw = (try? c.decodeIfPresent([String: [String]].self, forKey: .bindings)) ?? [:]
        bindings = raw.reduce(into: [:]) { acc, item in
            guard PSAction(rawValue: item.key) != nil else { return }
            let triggers = item.value.compactMap(InputTrigger.init(rawValue:))
            if !triggers.isEmpty { acc[item.key] = Array(triggers.prefix(Self.maxTriggersPerAction)) }
        }
        mouse = (try? c.decodeIfPresent(MouseSettings.self, forKey: .mouse)) ?? MouseSettings()
        sticks = (try? c.decodeIfPresent(StickTuning.self, forKey: .sticks)) ?? StickTuning()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(bindings.mapValues { $0.map(\.rawValue) }, forKey: .bindings)
        try c.encode(mouse, forKey: .mouse)
        try c.encode(sticks, forKey: .sticks)
    }

    private enum CodingKeys: String, CodingKey { case id, name, kind, bindings, mouse, sticks }

    public func triggers(for action: PSAction) -> [InputTrigger] { bindings[action.rawValue] ?? [] }

    /// Action currently driven by `trigger`, if any.
    public func action(for trigger: InputTrigger) -> PSAction? {
        for (action, triggers) in bindings where triggers.contains(trigger) {
            return PSAction(rawValue: action)
        }
        return nil
    }

    /// Trigger → action table used during a session.
    public var triggerTable: [InputTrigger: PSAction] {
        var table: [InputTrigger: PSAction] = [:]
        for (raw, triggers) in bindings {
            guard let action = PSAction(rawValue: raw) else { continue }
            for t in triggers { table[t] = action }
        }
        return table
    }

    public enum ConflictResolution: Sendable { case replace, swap }

    /// Binds `trigger` to `action` in slot `slot` (0 primary, 1 secondary). A trigger drives one action
    /// only: if another action uses it, `resolution` either takes it away from that action (replace) or
    /// gives that action this slot's previous trigger (swap).
    public mutating func bind(_ trigger: InputTrigger, to action: PSAction, slot: Int = 0, resolution: ConflictResolution = .replace) {
        let slot = max(0, min(Self.maxTriggersPerAction - 1, slot))
        var current = triggers(for: action)
        let previous: InputTrigger? = slot < current.count ? current[slot] : nil
        if previous == trigger { return }

        if let other = self.action(for: trigger), other != action {
            var otherTriggers = triggers(for: other)
            if let index = otherTriggers.firstIndex(of: trigger) {
                if resolution == .swap, let previous {
                    otherTriggers[index] = previous
                } else {
                    otherTriggers.remove(at: index)
                }
            }
            set(otherTriggers, for: other)
            current = triggers(for: action)
        } else if let dup = current.firstIndex(of: trigger) {
            // Same action, other slot: the two slots trade places.
            if let previous { current[dup] = previous } else { current.remove(at: dup) }
        }
        if slot < current.count {
            current[slot] = trigger
        } else {
            current.append(trigger)
        }
        set(Array(current.prefix(Self.maxTriggersPerAction)), for: action)
    }

    public mutating func unbind(_ action: PSAction, slot: Int? = nil) {
        guard let slot else { set([], for: action); return }
        var current = triggers(for: action)
        if slot < current.count { current.remove(at: slot) }
        set(current, for: action)
    }

    private mutating func set(_ triggers: [InputTrigger], for action: PSAction) {
        if triggers.isEmpty { bindings.removeValue(forKey: action.rawValue) } else { bindings[action.rawValue] = triggers }
    }

    // MARK: Built-in profiles

    /// Profiles available from the first launch. "GTA 6" has no binding at all: the player sets them.
    public static func builtIns(standardKeyMap: [UInt16: String]) -> [ControlProfile] {
        [standard(from: standardKeyMap), keyboardMouse(), fps(), gta6(), custom(from: standardKeyMap)]
    }

    static func bindings(from keyMap: [UInt16: String]) -> [String: [InputTrigger]] {
        var out: [String: [InputTrigger]] = [:]
        for (code, action) in keyMap.sorted(by: { $0.key < $1.key }) where PSAction(rawValue: action) != nil {
            var list = out[action] ?? []
            if list.count < maxTriggersPerAction { list.append(.key(code)) }
            out[action] = list
        }
        return out
    }

    public static func standard(from keyMap: [UInt16: String]) -> ControlProfile {
        ControlProfile(id: UUID(uuidString: "D5000000-0000-0000-0000-000000000001")!, name: "Par défaut", kind: .standard,
                       bindings: bindings(from: keyMap))
    }

    public static func custom(from keyMap: [UInt16: String]) -> ControlProfile {
        ControlProfile(id: UUID(uuidString: "D5000000-0000-0000-0000-000000000005")!, name: "Personnalisé", kind: .custom,
                       bindings: bindings(from: keyMap))
    }

    public static func gta6() -> ControlProfile {
        var mouse = MouseSettings()
        mouse.moveTarget = .none
        return ControlProfile(id: UUID(uuidString: "D5000000-0000-0000-0000-000000000004")!, name: "GTA 6", kind: .gta6,
                              bindings: [:], mouse: mouse)
    }

    /// Key codes are physical positions (ANSI): W A S D are under the same fingers on AZERTY (Z Q S D).
    static let keyboardMouseBindings: [String: [InputTrigger]] = [
        "left_stick_up": [.key(13)], "left_stick_left": [.key(0)], "left_stick_down": [.key(1)], "left_stick_right": [.key(2)],
        "r2": [.mouse(0)], "l2": [.mouse(1)], "r3": [.mouse(2)],
        "cross": [.key(49)], "circle": [.key(8)], "square": [.key(15)], "triangle": [.key(14)],
        "l1": [.key(12), .mouse(3)], "r1": [.key(3), .mouse(4)], "l3": [.key(56)],
        "dpad_up": [.scrollUp, .key(18)], "dpad_down": [.scrollDown, .key(19)], "dpad_left": [.key(20)], "dpad_right": [.key(21)],
        "options": [.key(53)], "share": [.key(46)], "touchpad": [.key(48)], "ps": [.key(122)],
    ]

    public static func keyboardMouse() -> ControlProfile {
        var mouse = MouseSettings()
        mouse.moveTarget = .rightStick
        return ControlProfile(id: UUID(uuidString: "D5000000-0000-0000-0000-000000000002")!, name: "Clavier + souris", kind: .keyboardMouse,
                              bindings: keyboardMouseBindings, mouse: mouse)
    }

    public static func fps() -> ControlProfile {
        var b = keyboardMouseBindings
        b["r3"] = [.key(9)]               // V: melee
        b["circle"] = [.key(59), .key(8)] // ctrl / C: crouch
        b["l3"] = [.key(56)]              // shift: sprint
        b["dpad_up"] = [.key(18)]
        b["dpad_down"] = [.key(19)]
        b["triangle"] = [.scrollUp, .scrollDown]   // weapon switch
        var mouse = MouseSettings()
        mouse.moveTarget = .rightStick
        mouse.sensitivity = 1.4
        mouse.deadZone = 0.18
        mouse.smoothing = 0.2
        return ControlProfile(id: UUID(uuidString: "D5000000-0000-0000-0000-000000000003")!, name: "FPS", kind: .fps,
                              bindings: b, mouse: mouse)
    }

    /// Fresh copy of a built-in profile (for "reset this profile"); nil for the user's own profiles.
    public func factoryReset(standardKeyMap: [UInt16: String]) -> ControlProfile? {
        var fresh: ControlProfile
        switch kind {
        case .standard: fresh = Self.standard(from: standardKeyMap)
        case .keyboardMouse: fresh = Self.keyboardMouse()
        case .fps: fresh = Self.fps()
        case .gta6: fresh = Self.gta6()
        case .custom: fresh = Self.custom(from: standardKeyMap)
        case .user:
            var copy = self
            copy.bindings = [:]
            copy.mouse = MouseSettings()
            copy.sticks = StickTuning()
            return copy
        }
        fresh.name = name
        return fresh
    }

    // MARK: Import / export

    public struct ExportFile: Codable {
        public var format = "dualstream-control-profile"
        public var version = 1
        public var profile: ControlProfile
    }

    public func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ExportFile(profile: self))
    }

    /// Reads an exported profile; it gets a new identity so it never overwrites an existing one.
    public static func importing(_ data: Data) throws -> ControlProfile {
        let file = try JSONDecoder().decode(ExportFile.self, from: data)
        guard file.format == "dualstream-control-profile" else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not a DualStream profile"))
        }
        var p = file.profile
        p.id = UUID()
        p.kind = .user
        return p
    }
}

// MARK: - Mouse → stick

/// Turns mouse movement into a stick position, sampled at a fixed rate. Pure and deterministic so it
/// can be tested: feed raw deltas (points), call `sample(dt:)` every tick.
public struct MouseStickFilter: Sendable {
    public var settings: MouseSettings
    private var pendingX = 0.0, pendingY = 0.0
    private var outX = 0.0, outY = 0.0
    private var idleTicks = 0

    /// Mouse speed (points per second) that pushes the stick fully at sensitivity 1.
    public static let fullSpeed = 1800.0

    public init(settings: MouseSettings) { self.settings = settings }

    public mutating func feed(dx: Double, dy: Double) {
        pendingX += dx
        pendingY += dy
    }

    public mutating func reset() {
        pendingX = 0; pendingY = 0; outX = 0; outY = 0; idleTicks = 0
    }

    /// Stick position in -1 … 1 (y down positive, as the PlayStation expects).
    public mutating func sample(dt: Double) -> (x: Double, y: Double) {
        let dx = pendingX, dy = pendingY
        pendingX = 0; pendingY = 0
        var tx = 0.0, ty = 0.0
        if dx != 0 || dy != 0, dt > 0 {
            idleTicks = 0
            let vx = dx / dt, vy = dy / dt
            let speed = (vx * vx + vy * vy).squareRoot()
            var m = speed * settings.sensitivity / Self.fullSpeed
            // Acceleration: fast flicks gain extra travel, slow aiming stays as is.
            if settings.acceleration > 1 { m *= 1 + (settings.acceleration - 1) * min(1, m) }
            m = min(1, m)
            let mag = settings.deadZone + (1 - settings.deadZone) * m
            tx = vx / speed * mag
            ty = vy / speed * mag
            if settings.invertX { tx = -tx }
            if settings.invertY { ty = -ty }
        } else {
            idleTicks += 1
        }
        if idleTicks >= 2 {
            outX = 0; outY = 0          // stop at once when the mouse stops
        } else if idleTicks == 0 {
            let a = max(0, min(0.9, settings.smoothing))
            outX = outX * a + tx * (1 - a)
            outY = outY * a + ty * (1 - a)
        }
        return (max(-1, min(1, outX)), max(-1, min(1, outY)))
    }
}

// MARK: - Controller models

/// The controller family drawn in the bindings screen.
public enum ControllerModel: String, Codable, CaseIterable, Identifiable, Sendable {
    case dualSense, dualShock4, xbox

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dualSense: return "DualSense (PS5)"
        case .dualShock4: return "DualShock 4 (PS4)"
        case .xbox: return L("Manette Xbox")
        }
    }

    /// Detection from the GameController product category / vendor name.
    public static func detect(productCategory: String, vendorName: String?) -> ControllerModel? {
        let text = (productCategory + " " + (vendorName ?? "")).lowercased()
        if text.contains("dualsense") { return .dualSense }
        if text.contains("dualshock") || text.contains("ps4") { return .dualShock4 }
        if text.contains("xbox") { return .xbox }
        return nil
    }

    /// Name of a PlayStation action on this controller. Xbox buttons are matched by function (the
    /// bottom face button confirms on both), as Sony's own Xbox support does, not by position.
    public func buttonName(_ action: PSAction) -> String {
        guard self == .xbox else {
            switch action {
            case .share: return self == .dualSense ? "Create" : "Share"
            case .touchpad: return L("Pavé tactile")
            case .options: return "Options"
            case .ps: return "PS"
            case .l3, .r3, .l1, .r1, .l2, .r2: return action.glyph
            default: return action.glyph
            }
        }
        switch action {
        case .cross: return "A"
        case .circle: return "B"
        case .square: return "X"
        case .triangle: return "Y"
        case .l1: return "LB"
        case .r1: return "RB"
        case .l2: return "LT"
        case .r2: return "RT"
        case .l3: return "LS"
        case .r3: return "RS"
        case .share: return "View"
        case .options: return "Menu"
        case .ps: return "Xbox"
        case .touchpad: return "—"
        default: return action.glyph
        }
    }

    /// Actions with no button of their own on this controller (still reachable from the keyboard).
    public func missingActions() -> [PSAction] {
        self == .xbox ? [.touchpad] : []
    }
}

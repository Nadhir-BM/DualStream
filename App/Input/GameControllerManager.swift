import Foundation
@preconcurrency import GameController
import CoreHaptics
import AppKit
import DualStreamKit

@MainActor
public final class GameControllerManager: ObservableObject {
    public struct ConnectedGamepad: Identifiable {
        public let id: ObjectIdentifier
        public let controller: GCController
        public var name: String { controller.vendorName ?? "Manette" }
        public var isDualSense: Bool { controller.physicalInputProfile is GCDualSenseGamepad }
        public var isDualShock: Bool { controller.physicalInputProfile is GCDualShockGamepad }
    }

    @Published public private(set) var connectedGamepads: [ConnectedGamepad] = []
    public var onStateChanged: (() -> Void)?
    /// Receives every controller change directly on the input queue (not the main thread).
    public nonisolated let router = InputRouter()
    /// Controller events are handled here, at the highest priority, so drawing the interface never
    /// delays a button press.
    private nonisolated static let inputQueue = DispatchQueue(label: "com.nadhir.dualstream.controller-input", qos: .userInteractive)
    public var onStreamMenuShortcut: (() -> Void)?

    private var hapticEngines: [ObjectIdentifier: CHHapticEngine] = [:]
    private var hapticPlayers: [ObjectIdentifier: CHHapticAdvancedPatternPlayer] = [:]
    private var lastRumbleTime: CFAbsoluteTime = 0
    private var lastRumbleValues: (left: UInt8, right: UInt8, multiplier: Float)?
    private var lastLEDColor: (r: UInt8, g: UInt8, b: UInt8)?
    private var lastTriggerLeft: (type: UInt8, data: [UInt8])?
    private var lastTriggerRight: (type: UInt8, data: [UInt8])?
    private var knownControllerIDs = Set<ObjectIdentifier>()

    public init() {
        GCController.shouldMonitorBackgroundEvents = true
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshControllers() }
        }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshControllers() }
        }
        refreshControllers()
    }

    public func refreshControllers() {
        let controllers = GCController.controllers()
        var activeIDs = Set<ObjectIdentifier>()

        connectedGamepads = controllers.map { controller in
            let oid = ObjectIdentifier(controller)
            activeIDs.insert(oid)
            configureCallbacks(for: controller)
            return ConnectedGamepad(id: oid, controller: controller)
        }

        for key in knownControllerIDs where !activeIDs.contains(key) {
            router.controllerRemoved(key)
        }
        let newPads = !activeIDs.subtracting(knownControllerIDs).isEmpty
        knownControllerIDs = activeIDs
        if newPads, let c = lightBarOverride {
            lastLEDColor = nil
            setLight(r: c.r, g: c.g, b: c.b)
        }

        for key in Array(hapticEngines.keys) where !activeIDs.contains(key) {
            try? hapticPlayers[key]?.stop(atTime: CHHapticTimeImmediate)
            hapticPlayers.removeValue(forKey: key)
            hapticEngines[key]?.stop(completionHandler: nil)
            hapticEngines.removeValue(forKey: key)
        }
        onStateChanged?()
    }

    public func combinedControllerState() -> DSGamepadState {
        var combined = DSGamepadState()

        for item in connectedGamepads {
            let single = Self.readState(from: item.controller)
            combined = DSGamepadState.merged(combined, single)
        }
        return combined
    }

    public func applyRumble(left: UInt8, right: UInt8, multiplier: Float) {
        if let prev = lastRumbleValues,
           prev.left == left && prev.right == right && abs(prev.multiplier - multiplier) < 0.01 {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if (left > 0 || right > 0) && (now - lastRumbleTime) < 0.015 {
            return
        }
        lastRumbleTime = now
        lastRumbleValues = (left, right, multiplier)

        let lowFreq = min(1.0, (Float(left) / 255.0) * multiplier)
        let highFreq = min(1.0, (Float(right) / 255.0) * multiplier)
        let targetIntensity = max(lowFreq, highFreq)
        let targetSharpness: Float = highFreq > lowFreq ? 0.75 : 0.25

        for item in connectedGamepads {
            guard let engine = ensureHapticEngine(for: item.controller, locality: .default) else { continue }
            if targetIntensity <= 0.001 {
                if let player = hapticPlayers[item.id] {
                    try? player.pause(atTime: CHHapticTimeImmediate)
                } else {
                    engine.stop(completionHandler: nil)
                }
                continue
            }

            if let player = ensureHapticPlayer(for: item.id, engine: engine) {
                try? engine.start()
                let params = [
                    CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: targetIntensity, relativeTime: 0),
                    CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: targetSharpness, relativeTime: 0)
                ]
                try? player.sendParameters(params, atTime: CHHapticTimeImmediate)
                try? player.start(atTime: CHHapticTimeImmediate)
            }
        }
    }

    public func applyTriggerEffects(typeLeft: UInt8, left: [UInt8], typeRight: UInt8, right: [UInt8]) {
        let leftChanged = lastTriggerLeft?.type != typeLeft || lastTriggerLeft?.data != left
        let rightChanged = lastTriggerRight?.type != typeRight || lastTriggerRight?.data != right
        guard leftChanged || rightChanged else { return }
        lastTriggerLeft = (typeLeft, left)
        lastTriggerRight = (typeRight, right)

        for item in connectedGamepads {
            guard let dualSense = item.controller.physicalInputProfile as? GCDualSenseGamepad else { continue }
            if leftChanged {
                applyAdaptiveTrigger(dualSense.leftTrigger, type: typeLeft, data: left)
            }
            if rightChanged {
                applyAdaptiveTrigger(dualSense.rightTrigger, type: typeRight, data: right)
            }
        }
    }

    /// Colour chosen in the settings: wins over the colour the game asks for.
    public var lightBarOverride: LightBarColor? {
        didSet {
            guard oldValue != lightBarOverride else { return }
            lastLEDColor = nil
            if let c = lightBarOverride {
                setLight(r: c.r, g: c.g, b: c.b)
            } else if let game = lastGameLEDColor {
                setLight(r: game.r, g: game.g, b: game.b)
            } else {
                setLight(r: 0, g: 0, b: 64) // PlayStation blue
            }
        }
    }
    private var lastGameLEDColor: (r: UInt8, g: UInt8, b: UInt8)?

    public func applyLEDColor(r: UInt8, g: UInt8, b: UInt8) {
        lastGameLEDColor = (r, g, b)
        if let c = lightBarOverride {
            setLight(r: c.r, g: c.g, b: c.b)
        } else {
            setLight(r: r, g: g, b: b)
        }
    }

    private func setLight(r: UInt8, g: UInt8, b: UInt8) {
        if let prev = lastLEDColor, prev.r == r && prev.g == g && prev.b == b {
            return
        }
        lastLEDColor = (r, g, b)
        for item in connectedGamepads {
            if let light = item.controller.light {
                light.color = GCColor(red: Float(r) / 255.0, green: Float(g) / 255.0, blue: Float(b) / 255.0)
            }
        }
    }

    public func resetAllFeedback() {
        lastRumbleValues = nil
        lastLEDColor = nil
        lastTriggerLeft = nil
        lastTriggerRight = nil
        for item in connectedGamepads {
            if let dualSense = item.controller.physicalInputProfile as? GCDualSenseGamepad {
                dualSense.leftTrigger.setModeOff()
                dualSense.rightTrigger.setModeOff()
            }
        }
        for player in hapticPlayers.values {
            try? player.stop(atTime: CHHapticTimeImmediate)
        }
        for engine in hapticEngines.values {
            engine.stop(completionHandler: nil)
        }
        if let c = lightBarOverride { setLight(r: c.r, g: c.g, b: c.b) }
    }

    private func configureCallbacks(for controller: GCController) {
        let router = self.router
        let oid = ObjectIdentifier(controller)
        let motionGate = MotionGate()
        controller.handlerQueue = Self.inputQueue

        if let extended = controller.extendedGamepad {
            extended.valueChangedHandler = { [weak controller] _, _ in
                guard let controller else { return }
                router.controllerChanged(oid, physical: Self.readState(from: controller))
            }
        }
        if let motion = controller.motion {
            motion.sensorsActive = true
            motion.valueChangedHandler = { [weak controller] _ in
                guard let controller else { return }
                // Motion fires up to ~1 kHz: 125 Hz is what the console samples.
                let now = CFAbsoluteTimeGetCurrent()
                guard now - motionGate.last >= 0.008 else { return }
                motionGate.last = now
                router.controllerChanged(oid, physical: Self.readState(from: controller))
            }
        }
        // Publish the resting state right away (a newly connected pad releases everything).
        Self.inputQueue.async { [weak controller] in
            guard let controller else { return }
            router.controllerChanged(oid, physical: Self.readState(from: controller))
        }
    }

    private func ensureHapticEngine(for controller: GCController, locality: GCHapticsLocality) -> CHHapticEngine? {
        let oid = ObjectIdentifier(controller)
        if let existing = hapticEngines[oid] {
            return existing
        }
        guard let engine = controller.haptics?.createEngine(withLocality: locality) else {
            return nil
        }
        try? engine.start()
        hapticEngines[oid] = engine
        return engine
    }

    private func ensureHapticPlayer(for oid: ObjectIdentifier, engine: CHHapticEngine) -> CHHapticAdvancedPatternPlayer? {
        if let existing = hapticPlayers[oid] {
            return existing
        }
        let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0)
        let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5)
        let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [intensity, sharpness], relativeTime: 0, duration: 10.0)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []),
              let player = try? engine.makeAdvancedPlayer(with: pattern) else {
            return nil
        }
        player.loopEnabled = true
        hapticPlayers[oid] = player
        return player
    }

    private func applyAdaptiveTrigger(_ trigger: GCDualSenseAdaptiveTrigger, type: UInt8, data: [UInt8]) {
        guard data.count >= 10 else {
            trigger.setModeOff()
            return
        }
        switch type {
        case 0x01: // Feedback / Continuous resistance
            let startPos = Float(data[0]) / 255.0
            let strength = Float(data[1]) / 255.0
            trigger.setModeFeedbackWithStartPosition(startPos, resistiveStrength: strength)
        case 0x02: // Weapon / Section resistance
            let startPos = Float(data[0]) / 255.0
            let endPos = Float(max(data[1], data[0])) / 255.0
            let strength = Float(data[2]) / 255.0
            trigger.setModeWeaponWithStartPosition(startPos, endPosition: endPos, resistiveStrength: strength)
        case 0x06: // Vibration
            let startPos = Float(data[0]) / 255.0
            let amp = Float(data[1]) / 255.0
            let freq = Float(data[2]) / 255.0
            trigger.setModeVibrationWithStartPosition(startPos, amplitude: amp, frequency: freq)
        default:
            trigger.setModeOff()
        }
    }

    nonisolated static func readState(from controller: GCController) -> DSGamepadState {
        var state = DSGamepadState()

        guard let gp = controller.extendedGamepad else { return state }
        var buttons: DSGamepadButtons = []

        if gp.buttonA.isPressed { buttons.insert(.cross) }
        if gp.buttonB.isPressed { buttons.insert(.circle) }
        if gp.buttonX.isPressed { buttons.insert(.square) }
        if gp.buttonY.isPressed { buttons.insert(.triangle) }
        if gp.dpad.up.isPressed { buttons.insert(.dpadUp) }
        if gp.dpad.down.isPressed { buttons.insert(.dpadDown) }
        if gp.dpad.left.isPressed { buttons.insert(.dpadLeft) }
        if gp.dpad.right.isPressed { buttons.insert(.dpadRight) }
        if gp.leftShoulder.isPressed { buttons.insert(.l1) }
        if gp.rightShoulder.isPressed { buttons.insert(.r1) }
        if gp.leftThumbstickButton?.isPressed == true { buttons.insert(.l3) }
        if gp.rightThumbstickButton?.isPressed == true { buttons.insert(.r3) }
        if gp.buttonMenu.isPressed { buttons.insert(.options) }
        if gp.buttonOptions?.isPressed == true { buttons.insert(.share) }
        if gp.buttonHome?.isPressed == true { buttons.insert(.psHome) }

        if let dualSense = gp as? GCDualSenseGamepad {
            if dualSense.touchpadButton.isPressed {
                buttons.insert(.touchpad)
            }
            if dualSense.touchpadPrimary.xAxis.value != 0 || dualSense.touchpadPrimary.yAxis.value != 0 {
                let px = UInt16(max(0, min(1920, (dualSense.touchpadPrimary.xAxis.value + 1.0) * 0.5 * 1920.0)))
                let py = UInt16(max(0, min(1079, (1.0 - (dualSense.touchpadPrimary.yAxis.value + 1.0) * 0.5) * 1079.0)))
                _ = state.beginTouch(x: px, y: py)
            }
        } else if let dualShock = gp as? GCDualShockGamepad {
            if dualShock.touchpadButton.isPressed {
                buttons.insert(.touchpad)
            }
        }

        state.buttons = buttons
        state.l2Analog = UInt8(max(0, min(255, gp.leftTrigger.value * 255.0)))
        state.r2Analog = UInt8(max(0, min(255, gp.rightTrigger.value * 255.0)))

        state.leftStickX = Int16(max(-32767, min(32767, gp.leftThumbstick.xAxis.value * 32767.0)))
        state.leftStickY = Int16(max(-32767, min(32767, -gp.leftThumbstick.yAxis.value * 32767.0)))
        state.rightStickX = Int16(max(-32767, min(32767, gp.rightThumbstick.xAxis.value * 32767.0)))
        state.rightStickY = Int16(max(-32767, min(32767, -gp.rightThumbstick.yAxis.value * 32767.0)))

        if let motion = controller.motion, motion.hasGravityAndUserAcceleration {
            state.gyroX = Float(motion.rotationRate.x)
            state.gyroY = Float(motion.rotationRate.y)
            state.gyroZ = Float(motion.rotationRate.z)
            state.accelX = Float(motion.acceleration.x)
            state.accelY = Float(motion.acceleration.y)
            state.accelZ = Float(motion.acceleration.z)
            if motion.hasAttitude {
                state.orientX = Float(motion.attitude.x)
                state.orientY = Float(motion.attitude.y)
                state.orientZ = Float(motion.attitude.z)
                state.orientW = Float(motion.attitude.w)
            }
        }

        return state
    }
}

/// Last motion forward time of one controller (only touched on the controller input queue).
private final class MotionGate: @unchecked Sendable {
    var last: CFAbsoluteTime = 0
}

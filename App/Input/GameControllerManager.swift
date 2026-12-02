import Foundation
import GameController
import CoreHaptics
import AppKit
import ChiakiCore
import CChiaki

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
    public var onStreamMenuShortcut: (() -> Void)?

    private var hapticEngines: [ObjectIdentifier: CHHapticEngine] = [:]
    private var lastRumbleTime: CFAbsoluteTime = 0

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

        for key in Array(hapticEngines.keys) where !activeIDs.contains(key) {
            hapticEngines[key]?.stop(completionHandler: nil)
            hapticEngines.removeValue(forKey: key)
        }
        onStateChanged?()
    }

    public func combinedControllerState() -> ChiakiControllerState {
        var combined = ChiakiControllerState()
        chiaki_controller_state_set_idle(&combined)

        for item in connectedGamepads {
            var single = readState(from: item.controller)
            var prev = combined
            chiaki_controller_state_or(&combined, &prev, &single)
        }
        return combined
    }

    public func applyRumble(left: UInt8, right: UInt8, multiplier: Float) {
        let now = CFAbsoluteTimeGetCurrent()
        if (left > 0 || right > 0) && (now - lastRumbleTime) < 0.015 {
            return
        }
        lastRumbleTime = now

        let lowFreq = min(1.0, (Float(left) / 255.0) * multiplier)
        let highFreq = min(1.0, (Float(right) / 255.0) * multiplier)

        for item in connectedGamepads {
            guard let engine = ensureHapticEngine(for: item.controller, locality: .default) else { continue }
            if lowFreq <= 0.001 && highFreq <= 0.001 {
                engine.stop()
                continue
            }
            let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: max(lowFreq, highFreq))
            let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: highFreq > lowFreq ? 0.75 : 0.25)
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [intensity, sharpness], relativeTime: 0, duration: 0.25)
            if let pattern = try? CHHapticPattern(events: [event], parameters: []),
               let player = try? engine.makePlayer(with: pattern) {
                try? engine.start()
                try? player.start(atTime: CHHapticTimeImmediate)
            }
        }
    }

    public func applyTriggerEffects(typeLeft: UInt8, left: [UInt8], typeRight: UInt8, right: [UInt8]) {
        for item in connectedGamepads {
            guard let dualSense = item.controller.physicalInputProfile as? GCDualSenseGamepad else { continue }
            applyAdaptiveTrigger(dualSense.leftTrigger, type: typeLeft, data: left)
            applyAdaptiveTrigger(dualSense.rightTrigger, type: typeRight, data: right)
        }
    }

    public func applyLEDColor(r: UInt8, g: UInt8, b: UInt8) {
        for item in connectedGamepads {
            if let light = item.controller.light {
                light.color = GCColor(red: Float(r) / 255.0, green: Float(g) / 255.0, blue: Float(b) / 255.0)
            }
        }
    }

    public func resetAllFeedback() {
        for item in connectedGamepads {
            if let dualSense = item.controller.physicalInputProfile as? GCDualSenseGamepad {
                dualSense.leftTrigger.setModeOff()
                dualSense.rightTrigger.setModeOff()
            }
        }
        for engine in hapticEngines.values {
            engine.stop(completionHandler: nil)
        }
    }

    private func configureCallbacks(for controller: GCController) {
        if let extended = controller.extendedGamepad {
            extended.valueChangedHandler = { [weak self] _, _ in
                Task { @MainActor in self?.onStateChanged?() }
            }
        }
        if let motion = controller.motion {
            motion.sensorsActive = true
            motion.valueChangedHandler = { [weak self] _ in
                Task { @MainActor in self?.onStateChanged?() }
            }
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

    private func readState(from controller: GCController) -> ChiakiControllerState {
        var state = ChiakiControllerState()
        chiaki_controller_state_set_idle(&state)

        guard let gp = controller.extendedGamepad else { return state }
        var buttons: UInt32 = 0

        if gp.buttonA.isPressed { buttons |= ChiakiControllerButtons.cross.rawValue }
        if gp.buttonB.isPressed { buttons |= ChiakiControllerButtons.circle.rawValue }
        if gp.buttonX.isPressed { buttons |= ChiakiControllerButtons.square.rawValue }
        if gp.buttonY.isPressed { buttons |= ChiakiControllerButtons.triangle.rawValue }
        if gp.dpad.up.isPressed { buttons |= ChiakiControllerButtons.dpadUp.rawValue }
        if gp.dpad.down.isPressed { buttons |= ChiakiControllerButtons.dpadDown.rawValue }
        if gp.dpad.left.isPressed { buttons |= ChiakiControllerButtons.dpadLeft.rawValue }
        if gp.dpad.right.isPressed { buttons |= ChiakiControllerButtons.dpadRight.rawValue }
        if gp.leftShoulder.isPressed { buttons |= ChiakiControllerButtons.l1.rawValue }
        if gp.rightShoulder.isPressed { buttons |= ChiakiControllerButtons.r1.rawValue }
        if gp.leftThumbstickButton?.isPressed == true { buttons |= ChiakiControllerButtons.l3.rawValue }
        if gp.rightThumbstickButton?.isPressed == true { buttons |= ChiakiControllerButtons.r3.rawValue }
        if gp.buttonMenu.isPressed { buttons |= ChiakiControllerButtons.options.rawValue }
        if gp.buttonOptions?.isPressed == true { buttons |= ChiakiControllerButtons.share.rawValue }
        if gp.buttonHome?.isPressed == true { buttons |= ChiakiControllerButtons.ps.rawValue }

        if let dualSense = gp as? GCDualSenseGamepad {
            if dualSense.touchpadButton.isPressed {
                buttons |= ChiakiControllerButtons.touchpad.rawValue
            }
            if dualSense.touchpadPrimary.xAxis.value != 0 || dualSense.touchpadPrimary.yAxis.value != 0 {
                let px = UInt16(max(0, min(1920, (dualSense.touchpadPrimary.xAxis.value + 1.0) * 0.5 * 1920.0)))
                let py = UInt16(max(0, min(1079, (1.0 - (dualSense.touchpadPrimary.yAxis.value + 1.0) * 0.5) * 1079.0)))
                _ = chiaki_controller_state_start_touch(&state, px, py)
            }
        } else if let dualShock = gp as? GCDualShockGamepad {
            if dualShock.touchpadButton.isPressed {
                buttons |= ChiakiControllerButtons.touchpad.rawValue
            }
        }

        state.buttons = buttons
        state.l2_state = UInt8(max(0, min(255, gp.leftTrigger.value * 255.0)))
        state.r2_state = UInt8(max(0, min(255, gp.rightTrigger.value * 255.0)))

        state.left_x = Int16(max(-32767, min(32767, gp.leftThumbstick.xAxis.value * 32767.0)))
        state.left_y = Int16(max(-32767, min(32767, -gp.leftThumbstick.yAxis.value * 32767.0)))
        state.right_x = Int16(max(-32767, min(32767, gp.rightThumbstick.xAxis.value * 32767.0)))
        state.right_y = Int16(max(-32767, min(32767, -gp.rightThumbstick.yAxis.value * 32767.0)))

        if let motion = controller.motion, motion.hasGravityAndUserAcceleration {
            state.gyro_x = Float(motion.rotationRate.x)
            state.gyro_y = Float(motion.rotationRate.y)
            state.gyro_z = Float(motion.rotationRate.z)
            state.accel_x = Float(motion.acceleration.x)
            state.accel_y = Float(motion.acceleration.y)
            state.accel_z = Float(motion.acceleration.z)
            if motion.hasAttitude {
                state.orient_x = Float(motion.attitude.x)
                state.orient_y = Float(motion.attitude.y)
                state.orient_z = Float(motion.attitude.z)
                state.orient_w = Float(motion.attitude.w)
            }
        }

        return state
    }
}

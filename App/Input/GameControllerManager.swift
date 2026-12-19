import Foundation
@preconcurrency import GameController
import CoreHaptics
import QuartzCore
import os
import DualStreamKit

@MainActor
public final class GameControllerManager: ObservableObject {
    public struct ConnectedGamepad: Identifiable {
        public let id: ObjectIdentifier
        public let controller: GCController
        public let model: ControllerModel?
        public var name: String { controller.vendorName ?? model?.displayName ?? L("Manette") }
    }

    /// Model of a connected controller: the GameController profile class first, then its product category.
    public nonisolated static func model(of controller: GCController) -> ControllerModel? {
        switch controller.physicalInputProfile {
        case is GCDualSenseGamepad: return .dualSense
        case is GCDualShockGamepad: return .dualShock4
        case is GCXboxGamepad: return .xbox
        default: return ControllerModel.detect(productCategory: controller.productCategory, vendorName: controller.vendorName)
        }
    }

    /// Last controller model seen, kept so the bindings screen shows it when none is connected.
    @Published public private(set) var lastSeenModel: ControllerModel? =
        UserDefaults.standard.string(forKey: "DualStreamLastControllerModel").flatMap(ControllerModel.init(rawValue:))

    @Published public private(set) var connectedGamepads: [ConnectedGamepad] = []
    /// Receives every controller change directly on the input queue (not the main thread).
    public nonisolated let router = InputRouter()
    private nonisolated static let inputQueue = DispatchQueue(label: "com.nadhir.dualstream.controller-input", qos: .userInteractive)

    private var connectObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    private var hapticEngines: [ObjectIdentifier: CHHapticEngine] = [:]
    private var hapticPlayers: [ObjectIdentifier: CHHapticAdvancedPatternPlayer] = [:]
    private var lastRumbleTime: CFAbsoluteTime = 0
    private var lastRumbleValues: (left: UInt8, right: UInt8, multiplier: Float)?
    /// Last rumble asked while throttled: applied once the 15 ms window ends, so a final value is never lost.
    private var pendingRumble: (left: UInt8, right: UInt8, multiplier: Float)?
    private var pendingRumbleTask: Task<Void, Never>?
    /// Age of controller reports when DualStream receives them (HID event → our callback).
    public nonisolated let inputProbe = ControllerInputProbe()
    private var lastLEDColor: (r: UInt8, g: UInt8, b: UInt8)?
    private var lastTriggerLeft: (type: UInt8, data: [UInt8])?
    private var lastTriggerRight: (type: UInt8, data: [UInt8])?
    private var knownControllerIDs = Set<ObjectIdentifier>()

    public init() {
        GCController.shouldMonitorBackgroundEvents = true
        connectObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshControllers() }
        }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshControllers() }
        }
        refreshControllers()
    }

    deinit {
        if let connectObserver { NotificationCenter.default.removeObserver(connectObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
    }

    public func refreshControllers() {
        let controllers = GCController.controllers()
        var activeIDs = Set<ObjectIdentifier>()

        connectedGamepads = controllers.map { controller in
            let oid = ObjectIdentifier(controller)
            activeIDs.insert(oid)
            configureCallbacks(for: controller)
            return ConnectedGamepad(id: oid, controller: controller, model: Self.model(of: controller))
        }
        if let model = connectedGamepads.compactMap(\.model).first, model != lastSeenModel {
            lastSeenModel = model
            UserDefaults.standard.set(model.rawValue, forKey: "DualStreamLastControllerModel")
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
    }

    public func applyRumble(left: UInt8, right: UInt8, multiplier: Float) {
        if let prev = lastRumbleValues,
           prev.left == left && prev.right == right && abs(prev.multiplier - multiplier) < 0.01 {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastRumbleTime
        if (left > 0 || right > 0) && elapsed < 0.015 {
            // Haptic engines can't follow faster than this; keep the latest value and play it at the end of the window.
            pendingRumble = (left, right, multiplier)
            if pendingRumbleTask == nil {
                let delayNs = UInt64(max(0, 0.015 - elapsed) * 1_000_000_000)
                pendingRumbleTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard let self else { return }
                    self.pendingRumbleTask = nil
                    if let p = self.pendingRumble {
                        self.pendingRumble = nil
                        self.applyRumble(left: p.left, right: p.right, multiplier: p.multiplier)
                    }
                }
            }
            return
        }
        pendingRumble = nil
        lastRumbleTime = now
        lastRumbleValues = (left, right, multiplier)

        let lowFreq = min(1.0, max(0.0, (Float(left) / 255.0) * multiplier))
        let highFreq = min(1.0, max(0.0, (Float(right) / 255.0) * multiplier))
        let targetIntensity = max(lowFreq, highFreq)
        let targetSharpness: Float = highFreq > lowFreq ? 0.75 : 0.25

        for item in connectedGamepads {
            if targetIntensity <= 0.001 {
                // Pause active continuous player without stopping CHHapticEngine (stopping invalidates the player!)
                if let player = hapticPlayers[item.id] {
                    try? player.pause(atTime: CHHapticTimeImmediate)
                }
                continue
            }

            guard let engine = ensureHapticEngine(for: item.controller, locality: .default) else { continue }
            try? engine.start()
            if let player = ensureHapticPlayer(for: item.id, engine: engine) {
                let params = [
                    CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: targetIntensity, relativeTime: 0),
                    CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: targetSharpness, relativeTime: 0)
                ]
                try? player.sendParameters(params, atTime: CHHapticTimeImmediate)
                do {
                    try player.start(atTime: CHHapticTimeImmediate)
                } catch {
                    // Engine reset invalidated the player: rebuild once seamlessly.
                    hapticPlayers.removeValue(forKey: item.id)
                    if let fresh = ensureHapticPlayer(for: item.id, engine: engine) {
                        try? fresh.sendParameters(params, atTime: CHHapticTimeImmediate)
                        try? fresh.start(atTime: CHHapticTimeImmediate)
                    }
                }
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
                setLight(r: 0, g: 0, b: 64)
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
        pendingRumbleTask?.cancel()
        pendingRumbleTask = nil
        pendingRumble = nil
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
        // Always purge cached players before stopping engines so subsequent streams recreate valid players!
        hapticPlayers.removeAll()
        for engine in hapticEngines.values {
            engine.stop(completionHandler: nil)
        }
        if let c = lightBarOverride { setLight(r: c.r, g: c.g, b: c.b) }
    }

    private func configureCallbacks(for controller: GCController) {
        let router = self.router
        let probe = self.inputProbe
        let oid = ObjectIdentifier(controller)
        let motionGate = MotionGate()
        router.controllerAdded(oid)
        controller.handlerQueue = Self.inputQueue

        if let extended = controller.extendedGamepad {
            // PS and Share belong to DualStream (start a game, screenshot), not to macOS's own
            // controller gestures (Launchpad / Games, system screenshot).
            extended.buttonHome?.preferredSystemGestureState = .disabled
            extended.buttonOptions?.preferredSystemGestureState = .disabled
            extended.valueChangedHandler = { [weak controller] gamepad, _ in
                guard let controller else { return }
                probe.record(eventTimestamp: gamepad.lastEventTimestamp, now: CACurrentMediaTime())
                router.controllerChanged(oid, physical: Self.readState(from: controller))
            }
        }
        if let motion = controller.motion {
            motion.sensorsActive = true
            motion.valueChangedHandler = { [weak controller] _ in
                // Gyro and accelerometer only feed a stream: outside one, skip the ~125 reads a second.
                guard let controller, router.hasSession else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard now - motionGate.last >= 0.008 else { return }
                motionGate.last = now
                router.controllerChanged(oid, physical: Self.readState(from: controller))
            }
        }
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
        engine.resetHandler = { [weak self] in
            Task { @MainActor in
                self?.hapticPlayers.removeValue(forKey: oid)
            }
        }
        engine.stoppedHandler = { [weak self] _ in
            Task { @MainActor in
                self?.hapticPlayers.removeValue(forKey: oid)
            }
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
        @inline(__always) func norm(_ b: UInt8) -> Float {
            min(max(Float(b) / 255.0, 0.0), 1.0)
        }
        switch type {
        case 0x01: // Feedback / Continuous resistance
            let startPos = min(norm(data[0]), 0.95)
            let strength = norm(data[1])
            if strength <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeFeedbackWithStartPosition(startPos, resistiveStrength: strength)
            }
        case 0x02: // Weapon / Section resistance (`endPosition` MUST strictly exceed `startPosition`)
            let startPos = min(norm(data[0]), 0.85)
            let rawEnd = norm(data[1])
            let strength = norm(data[2])
            if strength <= 0.001 {
                trigger.setModeOff()
            } else if rawEnd > startPos + 0.02 {
                trigger.setModeWeaponWithStartPosition(startPos, endPosition: rawEnd, resistiveStrength: strength)
            } else {
                // Safe fallback when raw HID zone payload has `data[1] <= data[0]`
                let safeEnd = min(startPos + 0.15, 1.0)
                if safeEnd > startPos + 0.02 {
                    trigger.setModeWeaponWithStartPosition(startPos, endPosition: safeEnd, resistiveStrength: strength)
                } else {
                    trigger.setModeFeedbackWithStartPosition(startPos, resistiveStrength: strength)
                }
            }
        case 0x06: // Vibration
            let startPos = min(norm(data[0]), 0.95)
            let amp = norm(data[1])
            let freq = norm(data[2])
            if amp <= 0.001 || freq <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeVibrationWithStartPosition(startPos, amplitude: amp, frequency: freq)
            }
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
            if dualShock.touchpadPrimary.xAxis.value != 0 || dualShock.touchpadPrimary.yAxis.value != 0 {
                let px = UInt16(max(0, min(1920, (dualShock.touchpadPrimary.xAxis.value + 1.0) * 0.5 * 1920.0)))
                let py = UInt16(max(0, min(1079, (1.0 - (dualShock.touchpadPrimary.yAxis.value + 1.0) * 0.5) * 1079.0)))
                _ = state.beginTouch(x: px, y: py)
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

private final class MotionGate: @unchecked Sendable {
    var last: CFAbsoluteTime = 0
}

/// Measures how old each controller report is when its callback runs (HID timestamp → callback).
/// Only samples on the same clock as `CACurrentMediaTime` and below 250 ms are kept; otherwise the
/// figure is reported as unavailable instead of guessed.
public final class ControllerInputProbe: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        /// Report age in milliseconds, smoothed (nil when the timestamps are not comparable).
        public var reportAgeMs: Double?
        public var reportsPerSecond: Double = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: (ema: 0.0, valid: 0, count: 0, windowStart: 0.0, rate: 0.0))

    public init() {}

    public func record(eventTimestamp: TimeInterval, now: CFTimeInterval) {
        lock.withLock { s in
            let age = now - eventTimestamp
            if eventTimestamp > 0, age >= 0, age < 0.25 {
                let ms = age * 1000
                s.ema = s.valid == 0 ? ms : s.ema * 0.9 + ms * 0.1
                s.valid += 1
            }
            s.count += 1
            if s.windowStart == 0 { s.windowStart = now }
            if now - s.windowStart >= 1 {
                s.rate = Double(s.count) / (now - s.windowStart)
                s.count = 0
                s.windowStart = now
            }
        }
    }

    public func snapshot() -> Snapshot {
        lock.withLock { s in
            let idle = s.windowStart == 0 || CACurrentMediaTime() - s.windowStart > 2
            return Snapshot(reportAgeMs: s.valid >= 10 ? s.ema : nil, reportsPerSecond: idle ? 0 : s.rate)
        }
    }
}

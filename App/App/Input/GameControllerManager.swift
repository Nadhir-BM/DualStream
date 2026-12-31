import Foundation
@preconcurrency import GameController
import CoreHaptics
import IOKit.hid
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
    /// One motor of one controller: left and right have their own engine when the controller allows it.
    private struct HapticMotor: Hashable {
        let pad: ObjectIdentifier
        let locality: String
    }
    private var hapticEngines: [HapticMotor: CHHapticEngine] = [:]
    private var hapticPlayers: [HapticMotor: CHHapticAdvancedPatternPlayer] = [:]
    /// Motors whose player is running: it only has to be started again after a pause.
    private var runningMotors = Set<HapticMotor>()
    /// Direct output to the DualSense controllers during a game (haptic audio, exact triggers).
    private var dualSenseOutput: DualSenseOutput?
    /// Sticks of the DualSense during a game, read without the correction of macOS.
    private var stickReader: DualSenseStickReader?
    /// Strength set on the PS5, for the controllers DualStream does not drive directly.
    private var consoleIntensity: (haptics: DSEffectIntensity, triggers: DSEffectIntensity) = (.strong, .strong)
    private var lastRumbleRequest: (left: UInt8, right: UInt8, multiplier: Float)?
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
        // A controller that joins or comes back during a game gets the effects already running.
        if newPads { reapplyFeedback() }
        updateStickReader()

        for key in Array(hapticEngines.keys) where !activeIDs.contains(key.pad) {
            try? hapticPlayers[key]?.stop(atTime: CHHapticTimeImmediate)
            hapticPlayers.removeValue(forKey: key)
            runningMotors.remove(key)
            hapticEngines[key]?.stop(completionHandler: nil)
            hapticEngines.removeValue(forKey: key)
        }
    }

    // MARK: Direct DualSense output

    /// A game starts. Returns the receiver of the haptic audio, called from the network thread.
    func beginFeedback(intensity: Float, logger: DSTelemetryLogger) -> (UnsafeRawBufferPointer) -> Bool {
        dualSenseOutput?.finish(wait: false)
        let output = DualSenseOutput(logger: logger) { [weak self] _ in
            // Taken over by the direct output, or given back to macOS: the other side starts from the current state.
            self?.reapplyFeedback()
        }
        output.setGain(intensity)
        dualSenseOutput = output
        output.start()
        if stickReader == nil {
            let reader = DualSenseStickReader(router: router, queue: Self.inputQueue)
            stickReader = reader
            updateStickReader()
            reader.start()
        }
        return { [weak output] frame in output?.playHaptics(frame) ?? false }
    }

    /// A report does not tell which `GCController` it belongs to: with two DualSense, both keep the sticks of macOS.
    private func updateStickReader() {
        let pads = connectedGamepads.filter { $0.controller.physicalInputProfile is GCDualSenseGamepad }
        stickReader?.setTarget(pads.count == 1 ? pads[0].id : nil)
    }

    /// The slider of the settings moved during a game.
    func setHapticStrength(_ value: Float) { dualSenseOutput?.setGain(value) }

    /// Strength of the effects chosen on the PS5.
    func applyIntensity(haptics: DSEffectIntensity, triggers: DSEffectIntensity) {
        consoleIntensity = (haptics, triggers)
        dualSenseOutput?.setIntensity(haptics: haptics, triggers: triggers)
        reapplyFeedback()
    }

    /// DualSense driven directly: macOS must not play its own version of the effects on it.
    private func isDrivenDirectly(_ item: ConnectedGamepad) -> Bool {
        item.controller.physicalInputProfile is GCDualSenseGamepad && dualSenseOutput?.isActive == true
    }

    private func reapplyFeedback() {
        if let left = lastTriggerLeft, let right = lastTriggerRight {
            lastTriggerLeft = nil
            lastTriggerRight = nil
            applyTriggerEffects(typeLeft: left.type, left: left.data, typeRight: right.type, right: right.data)
        }
        for item in connectedGamepads where isDrivenDirectly(item) {
            for motor in hapticPlayers.keys where motor.pad == item.id {
                try? hapticPlayers[motor]?.stop(atTime: CHHapticTimeImmediate)
                hapticPlayers.removeValue(forKey: motor)
                runningMotors.remove(motor)
                hapticEngines.removeValue(forKey: motor)?.stop(completionHandler: nil)
            }
        }
        if let r = lastRumbleRequest {
            lastRumbleValues = nil
            applyRumble(left: r.left, right: r.right, multiplier: r.multiplier)
        }
        if dualSenseOutput != nil, lightBarOverride == nil, let game = lastGameLEDColor {
            lastLEDColor = nil
            setLight(r: game.r, g: game.g, b: game.b)
        }
    }

    public func applyRumble(left: UInt8, right: UInt8, multiplier: Float) {
        lastRumbleRequest = (left, right, multiplier)
        // The DualSense controllers have their own thread: no need to wait for the window below.
        dualSenseOutput?.setRumble(left: Self.scaled(left, by: multiplier), right: Self.scaled(right, by: multiplier))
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

        let strength = multiplier * consoleIntensity.haptics.multiplier
        let lowFreq = min(1.0, max(0.0, (Float(left) / 255.0) * strength))
        let highFreq = min(1.0, max(0.0, (Float(right) / 255.0) * strength))
        let targetIntensity = max(lowFreq, highFreq)
        let targetSharpness: Float = highFreq > lowFreq ? 0.75 : 0.25

        for item in connectedGamepads where !isDrivenDirectly(item) {
            let sides = item.controller.haptics?.supportedLocalities ?? []
            if sides.contains(.leftHandle), sides.contains(.rightHandle),
               play(lowFreq, sharpness: 0.25, on: .leftHandle, of: item),
               play(highFreq, sharpness: 0.75, on: .rightHandle, of: item) {
                continue
            }
            _ = play(targetIntensity, sharpness: targetSharpness, on: .default, of: item)
        }
    }

    private static func scaled(_ value: UInt8, by multiplier: Float) -> UInt8 {
        UInt8(max(0, min(255, (Float(value) * multiplier).rounded())))
    }

    /// Sets one motor of one controller. False when that motor cannot be driven.
    private func play(_ intensity: Float, sharpness: Float, on locality: GCHapticsLocality, of item: ConnectedGamepad) -> Bool {
        let motor = HapticMotor(pad: item.id, locality: locality.rawValue)
        if intensity <= 0.001 {
            // Pause active continuous player without stopping CHHapticEngine (stopping invalidates the player!)
            if runningMotors.remove(motor) != nil, let player = hapticPlayers[motor] {
                try? player.pause(atTime: CHHapticTimeImmediate)
            }
            return true
        }

        guard let engine = ensureHapticEngine(for: item.controller, motor: motor, locality: locality) else { return false }
        let running = runningMotors.contains(motor) && hapticPlayers[motor] != nil
        if !running { try? engine.start() }
        guard let player = ensureHapticPlayer(for: motor, engine: engine) else { return false }
        let params = [
            CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
            CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness, relativeTime: 0)
        ]
        do {
            try player.sendParameters(params, atTime: CHHapticTimeImmediate)
            // Already vibrating: the new strength is enough, starting again would cut the vibration.
            if !running { try player.start(atTime: CHHapticTimeImmediate) }
            runningMotors.insert(motor)
        } catch {
            // Engine reset invalidated the player: rebuild once seamlessly.
            hapticPlayers.removeValue(forKey: motor)
            runningMotors.remove(motor)
            try? engine.start()
            if let fresh = ensureHapticPlayer(for: motor, engine: engine) {
                try? fresh.sendParameters(params, atTime: CHHapticTimeImmediate)
                if (try? fresh.start(atTime: CHHapticTimeImmediate)) != nil { runningMotors.insert(motor) }
            }
        }
        return true
    }

    public func applyTriggerEffects(typeLeft: UInt8, left: [UInt8], typeRight: UInt8, right: [UInt8]) {
        let leftChanged = lastTriggerLeft?.type != typeLeft || lastTriggerLeft?.data != left
        let rightChanged = lastTriggerRight?.type != typeRight || lastTriggerRight?.data != right
        guard leftChanged || rightChanged else { return }
        lastTriggerLeft = (typeLeft, left)
        lastTriggerRight = (typeRight, right)
        dualSenseOutput?.setTriggers(left: DSRawTriggerEffect(mode: typeLeft, params: left),
                                     right: DSRawTriggerEffect(mode: typeRight, params: right))

        for item in connectedGamepads where !isDrivenDirectly(item) {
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

    /// End of a game. `wait`: the app is quitting or the Mac is going to sleep, the controller must be
    /// released before this returns.
    public func resetAllFeedback(wait: Bool = false) {
        dualSenseOutput?.finish(wait: wait)
        dualSenseOutput = nil
        stickReader?.stop()
        stickReader = nil
        consoleIntensity = (.strong, .strong)
        lastRumbleRequest = nil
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
        runningMotors.removeAll()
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
                guard now - motionGate.last >= MotionGate.interval else { return }
                motionGate.last = now
                router.controllerChanged(oid, physical: Self.readState(from: controller))
            }
        }
        Self.inputQueue.async { [weak controller] in
            guard let controller else { return }
            router.controllerChanged(oid, physical: Self.readState(from: controller))
        }
    }

    private func ensureHapticEngine(for controller: GCController, motor: HapticMotor, locality: GCHapticsLocality) -> CHHapticEngine? {
        if let existing = hapticEngines[motor] {
            return existing
        }
        guard let engine = controller.haptics?.createEngine(withLocality: locality) else {
            return nil
        }
        engine.resetHandler = { [weak self] in
            Task { @MainActor in
                self?.hapticPlayers.removeValue(forKey: motor)
                self?.runningMotors.remove(motor)
            }
        }
        engine.stoppedHandler = { [weak self] _ in
            Task { @MainActor in
                self?.hapticPlayers.removeValue(forKey: motor)
                self?.runningMotors.remove(motor)
            }
        }
        try? engine.start()
        hapticEngines[motor] = engine
        return engine
    }

    private func ensureHapticPlayer(for motor: HapticMotor, engine: CHHapticEngine) -> CHHapticAdvancedPatternPlayer? {
        if let existing = hapticPlayers[motor] {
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
        hapticPlayers[motor] = player
        return player
    }

    private func applyAdaptiveTrigger(_ trigger: GCDualSenseAdaptiveTrigger, type: UInt8, data: [UInt8]) {
        (consoleIntensity.triggers == .off ? .off : DualSenseTriggerEffect(mode: type, data: data)).apply(to: trigger)
    }

    /// Trigger travel (0…1) as sent to the console. A released trigger can rest slightly above 0:
    /// under 3 % of the travel it counts as fully released.
    nonisolated static func triggerByte(_ value: Float) -> UInt8 {
        let byte = UInt8(max(0, min(255, value * 255.0)))
        return byte < 8 ? 0 : byte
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
        state.l2Analog = triggerByte(gp.leftTrigger.value)
        state.r2Analog = triggerByte(gp.rightTrigger.value)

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

/// Reads the sticks in the input reports of a DualSense, next to GameController (the device is opened shared).
///
/// GameController holds a stick at 0 around its centre. Measured on a DualSense (128 = centre, 255 = end): moves of
/// 3 to 10 steps never came out, and a large move started 8 to 30 ms late, with a jump. The console applies no such
/// correction: games have their own dead zone, and that one came on top. The dead zones of the settings still apply.
final class DualSenseStickReader: @unchecked Sendable {
    private let router: InputRouter
    private let queue: DispatchQueue
    private var manager: IOHIDManager?
    private let target = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)

    init(router: InputRouter, queue: DispatchQueue) {
        self.router = router
        self.queue = queue
    }

    func setTarget(_ id: ObjectIdentifier?) { target.withLock { $0 = id } }

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching = DualSenseMuteButtonMonitor.productIDs.map {
            [kIOHIDVendorIDKey as String: DualSenseMuteButtonMonitor.vendorID, kIOHIDProductIDKey as String: $0]
        }
        IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(m, { context, _, _, _, reportID, report, length in
            guard let context else { return }
            Unmanaged<DualSenseStickReader>.fromOpaque(context).takeUnretainedValue()
                .handle(reportID: reportID, report: UnsafeBufferPointer(start: report, count: length))
        }, context)
        IOHIDManagerSetDispatchQueue(m, queue)
        // Keeps the reader alive until its last callback.
        IOHIDManagerSetCancelHandler(m) { withExtendedLifetime(self) {} }
        // Open before activating, as in `DualSenseMuteButtonMonitor`.
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerActivate(m)
        manager = m
    }

    func stop() {
        guard let m = manager else { return }
        manager = nil
        setTarget(nil)
        IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerCancel(m)
    }

    private func handle(reportID: UInt32, report: UnsafeBufferPointer<UInt8>) {
        guard let id = target.withLock({ $0 }), let sticks = DirectSticks(reportID: reportID, report: report) else { return }
        router.directSticksChanged(id, sticks)
    }
}

final class MotionGate: @unchecked Sendable {
    /// Just under the shortest time between two reports (4 ms on USB, 7.5 ms on Bluetooth): every report passes.
    /// With 8 ms, 45 % of the Bluetooth ones were dropped (measured on a DualSense) and the gyro moved every 15 ms.
    static let interval: CFTimeInterval = 0.003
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

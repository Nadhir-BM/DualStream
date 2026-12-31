import Foundation
import IOKit.ps

/// Charge and power source of the Mac, as macOS reports them.
struct PowerStatus: Equatable, Sendable {
    /// Running on the battery (unplugged).
    var onBattery: Bool
    /// 0...100; nil on a Mac without a battery.
    var percent: Int?
    /// The battery is filling up: false when unplugged, and when plugged in but full.
    var isCharging = false

    /// The picture is lightened only when the Mac is unplugged and nearly empty.
    static let lowCharge = 20
    var needsSaving: Bool { onBattery && isLow }
    /// Nearly empty, plugged in or not. macOS then slows the GPU down (12 ms per picture instead of 3 to 4, measured
    /// at 7 % while charging): a speed measured now says nothing about the Mac.
    var isLow: Bool { percent.map { $0 <= Self.lowCharge } ?? false }

    /// Charging heats a Mac on top of the game. Unplugged, 40 % leaves about 50 minutes before `lowCharge` (measured
    /// on a MacBook Air M3: 6.5 % in 17 minutes): below that, it is better left plugged in.
    static let enoughToPlay = 40
    var shouldUnplugWhenHot: Bool { isCharging && percent.map { $0 >= Self.enoughToPlay } ?? false }

    static var current: PowerStatus {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return PowerStatus(onBattery: false, percent: nil)
        }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let status = from(d) else { continue }
            return status
        }
        return PowerStatus(onBattery: false, percent: nil)
    }

    /// Only the Mac's own battery counts: a UPS is listed here too.
    static func from(_ description: [String: Any]) -> PowerStatus? {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let charge = description[kIOPSCurrentCapacityKey] as? Int,
              let full = description[kIOPSMaxCapacityKey] as? Int, full > 0 else { return nil }
        return PowerStatus(onBattery: description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                           percent: min(100, max(0, charge * 100 / full)),
                           isCharging: description[kIOPSIsChargingKey] as? Bool ?? false)
    }
}

/// Calls back when the charge or the power source changes. macOS sends the event: nothing is polled.
@MainActor
final class BatteryMonitor {
    private(set) var status = PowerStatus.current
    var onChange: ((PowerStatus) -> Void)?
    private var source: CFRunLoopSource?

    func start() {
        guard source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<BatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.read() }
        }, context)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    private func read() { take(PowerStatus.current) }

    func take(_ new: PowerStatus) {
        guard new != status else { return }
        status = new
        onChange?(new)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

/// What is taken off a hot Mac, one step at a time: the most expensive first. Measured on a MacBook Air M3, 1080p
/// 30 FPS to 1440p: the added frames use about 4 W, the upscaling and its clean-up 1.3 W.
enum HeatStep: Int, Comparable, Sendable {
    case none, noAddedFrames, plainPicture
    static func < (a: HeatStep, b: HeatStep) -> Bool { a.rawValue < b.rawValue }
}

/// Decides what is taken off the picture because of the heat, and when it comes back.
struct HeatGuard: Equatable, Sendable {
    /// Without a fan, macOS slows the Mac down from the first level (`fair`). With one, the fans first deal with it.
    var hasFan: Bool
    private(set) var step = HeatStep.none
    var isCooling: Bool { step != .none }
    /// Since when the Mac has been hot at this step.
    private var hotSince: TimeInterval?
    /// Since when the Mac is no longer hot, while the picture is still light.
    private var coolSince: TimeInterval?
    private var lastEnd: TimeInterval?
    /// How long it has to stay cool first.
    private var wait = Self.shortestWait

    static let shortestWait: TimeInterval = 60, longestWait: TimeInterval = 480
    /// Hot again this soon after the effects came back: they are the cause, the next wait is longer.
    static let tooSoon: TimeInterval = 300
    /// Still hot this long after the added frames went: they were not enough. A Mac takes a few minutes to cool down.
    static let patience: TimeInterval = 240

    init(hasFan: Bool) { self.hasFan = hasFan }

    /// Returns when to look again, if nothing changes before.
    mutating func update(_ state: ProcessInfo.ThermalState, now: TimeInterval) -> TimeInterval? {
        let limit = hasFan ? ProcessInfo.ThermalState.serious : .fair
        if state.rawValue >= limit.rawValue {
            coolSince = nil
            if !isCooling {
                wait = lastEnd.map { now - $0 < Self.tooSoon } ?? false ? min(wait * 2, Self.longestWait) : Self.shortestWait
                (step, hotSince) = (.noAddedFrames, now)
            }
            // Hotter than the first alert: no time to wait and see.
            if state.rawValue > limit.rawValue { step = .plainPicture }
            guard step < .plainPicture else { return nil }
            let since = hotSince ?? now
            hotSince = since
            guard now - since >= Self.patience else { return since + Self.patience - now }
            step = .plainPicture
            return nil
        }
        hotSince = nil
        guard isCooling else { return nil }
        let since = coolSince ?? now
        coolSince = since
        guard now - since >= wait else { return since + wait - now }
        // Back one step at a time too: the picture first, the added frames after another wait.
        if step == .plainPicture {
            (step, coolSince) = (.noAddedFrames, now)
            return wait
        }
        (step, coolSince, lastEnd) = (.none, nil, now)
        return nil
    }
}

/// Follows the heat of the Mac. macOS sends the event: nothing is polled.
@MainActor
final class HeatMonitor {
    private(set) var guardian = HeatGuard(hasFan: !MacVideoCapabilities.current.isMacBookAir)
    var onChange: (() -> Void)?
    private var observer: NSObjectProtocol?
    private var nextLook: Task<Void, Never>?

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        // Read once first: macOS sends no event otherwise.
        look()
    }

    private func look() { look(ProcessInfo.processInfo.thermalState, now: ProcessInfo.processInfo.systemUptime) }

    func look(_ state: ProcessInfo.ThermalState, now: TimeInterval) {
        nextLook?.cancel()
        nextLook = nil
        let before = guardian.step
        if let delay = guardian.update(state, now: now) {
            nextLook = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((delay + 0.1) * 1_000_000_000))
                if !Task.isCancelled { self?.look() }
            }
        }
        if guardian.step != before { onChange?() }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

extension FrameEnhancementSettings {
    func cooled(_ step: HeatStep) -> FrameEnhancementSettings {
        switch step {
        case .none: return self
        case .noAddedFrames:
            var s = self
            s.frameGeneration = .off
            return s
        case .plainPicture: return lightened
        }
    }

    /// The received picture shown as it is: no enlargement filter, no clean-up, no generated frames.
    /// Pacing, latency and the accessibility colours stay the same.
    var lightened: FrameEnhancementSettings {
        var s = self
        s.upscaler = .off
        s.detail = 0
        s.edges = 0
        s.frameGeneration = .off
        s.artifactReduction = .off
        s.denoise = .off
        s.temporalDenoise = false
        return s
    }
}

import Foundation
import IOKit.ps

/// Charge and power source of the Mac, as macOS reports them.
struct PowerStatus: Equatable, Sendable {
    /// Running on the battery (unplugged).
    var onBattery: Bool
    /// 0...100; nil on a Mac without a battery.
    var percent: Int?

    /// The picture is lightened only when the Mac is unplugged and nearly empty.
    static let lowCharge = 20
    var needsSaving: Bool { onBattery && (percent.map { $0 <= Self.lowCharge } ?? false) }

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
                           percent: min(100, max(0, charge * 100 / full)))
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

    private func read() {
        let new = PowerStatus.current
        guard new != status else { return }
        status = new
        onChange?(new)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

extension FrameEnhancementSettings {
    /// The received picture shown as it is: no enlargement filter, no clean-up, no generated frames.
    /// Pacing, latency and the accessibility colours stay the same.
    var lightened: FrameEnhancementSettings {
        var s = self
        s.upscaler = .off
        s.frameGeneration = .off
        s.artifactReduction = .off
        s.denoise = .off
        s.temporalDenoise = false
        return s
    }
}

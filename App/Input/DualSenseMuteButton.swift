import Foundation
import IOKit.hid

/// Watches the microphone (mute) button of DualSense controllers.
///
/// GameController does not expose that button (macOS 27 SDK: no mute element in `GCDualSenseGamepad` nor in
/// the input names), so the controller's raw HID input reports are read alongside it. The devices are opened
/// shared (never seized): GameController keeps receiving everything, and nothing is sent to the controller.
/// Gamepads need no Input Monitoring permission.
final class DualSenseMuteButtonMonitor: @unchecked Sendable {
    /// Sony DualSense and DualSense Edge.
    static let vendorID = 0x054C
    static let productIDs = [0x0CE6, 0x0DF2]

    private let queue = DispatchQueue(label: "com.nadhir.dualstream.dualsense-mute", qos: .userInteractive)
    private var manager: IOHIDManager?
    /// Button state per device (key: the device reference), touched on `queue` only.
    private var pressed: [Int: Bool] = [:]
    /// Called on the main thread when the button goes down.
    private let onPress: @MainActor () -> Void
    /// Devices watched: DualSense controllers (tests use another device, the setup is the same).
    private let matching: [[String: Any]]

    init(matching: [[String: Any]]? = nil, onPress: @escaping @MainActor () -> Void) {
        self.onPress = onPress
        self.matching = matching ?? Self.productIDs.map {
            [kIOHIDVendorIDKey as String: Self.vendorID, kIOHIDProductIDKey as String: $0]
        }
    }

    /// Devices currently matched (for tests).
    var matchedDeviceCount: Int {
        guard let manager else { return 0 }
        return (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.count ?? 0
    }

    deinit { stop() }

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(m, { context, _, sender, _, reportID, report, length in
            guard let context else { return }
            let monitor = Unmanaged<DualSenseMuteButtonMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.handle(device: Int(bitPattern: sender), reportID: reportID, report: report, length: length)
        }, context)
        IOHIDManagerSetDispatchQueue(m, queue)
        // Open before activating: opening registers the report callback on each device already connected,
        // which IOKit refuses (assertion, the app stops) on a device the manager has already activated.
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerActivate(m)
        manager = m
    }

    func stop() {
        guard let m = manager else { return }
        manager = nil
        IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerCancel(m)
        queue.async { [weak self] in self?.pressed.removeAll() }
    }

    private func handle(device: Int, reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard let down = Self.muteButtonState(reportID: reportID, report: UnsafeBufferPointer(start: report, count: length)) else { return }
        let was = pressed[device] ?? false
        pressed[device] = down
        if down && !was {
            let action = onPress
            DispatchQueue.main.async { MainActor.assumeIsolated { action() } }
        }
    }

    /// State of the mute button in a DualSense input report, nil for a report that does not carry it.
    ///
    /// Layout (after the report ID): USB report 0x01 starts with the sticks and triggers, the button bytes are
    /// at 7…10 and the mute button is bit 2 of byte 9; Bluetooth report 0x31 has one more byte first. The
    /// reduced Bluetooth report 0x01 (10 bytes, before the full mode is enabled) has no mute button.
    static func muteButtonState(reportID: UInt32, report: UnsafeBufferPointer<UInt8>) -> Bool? {
        // IOKit includes the report ID as the first byte for devices that use report IDs.
        let start = (report.count > 0 && UInt32(report[0]) == reportID) ? 1 : 0
        let payload = report.count - start
        let index: Int
        switch reportID {
        case 0x01 where payload >= 63: index = start + 9
        case 0x31 where payload >= 77: index = start + 10
        default: return nil
        }
        return report[index] & 0x04 != 0
    }
}

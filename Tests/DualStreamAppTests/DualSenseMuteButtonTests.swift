import XCTest
import IOKit.hid
@testable import DualStream

final class DualSenseMuteButtonTests: XCTestCase {
    private func state(_ id: UInt8, length: Int, set index: Int?, includeID: Bool = true) -> Bool? {
        var bytes = [UInt8](repeating: 0x80, count: length)
        if includeID { bytes[0] = id }
        if let index { bytes[index] |= 0x04 }
        return bytes.withUnsafeBufferPointer { DualSenseMuteButtonMonitor.muteButtonState(reportID: UInt32(id), report: $0) }
    }

    func testUSBReport() {
        // USB report 0x01: 64 bytes with the ID, mute = bit 2 of byte 10 (byte 9 after the ID).
        XCTAssertEqual(state(0x01, length: 64, set: 10), true)
        XCTAssertEqual(state(0x01, length: 64, set: nil), false)
        XCTAssertEqual(state(0x01, length: 64, set: 9), false)
    }

    func testBluetoothReport() {
        // Bluetooth report 0x31: 78 bytes with the ID, one extra byte before the sticks.
        XCTAssertEqual(state(0x31, length: 78, set: 11), true)
        XCTAssertEqual(state(0x31, length: 78, set: 10), false)
    }

    func testReportsWithoutTheButtonAreIgnored() {
        XCTAssertNil(state(0x01, length: 10, set: nil))   // reduced Bluetooth report
        XCTAssertNil(state(0x05, length: 64, set: 10))   // other report
    }

    /// Starting with a matching device already connected used to stop the app (IOKit assertion: the report
    /// callback was registered after the device was activated). A built-in sensor stands in for the controller.
    func testStartsAndStopsWithADeviceAlreadyConnected() throws {
        let monitor = DualSenseMuteButtonMonitor(matching: [[kIOHIDProductKey as String: "accel"]]) {}
        monitor.start()
        guard monitor.matchedDeviceCount > 0 else {
            monitor.stop()
            throw XCTSkip("No built-in accelerometer HID device on this Mac")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        monitor.stop()
        monitor.start()   // next game
        monitor.stop()
    }
}

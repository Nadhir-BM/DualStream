import Foundation
import AppKit
import IOKit.pwr_mgt

@MainActor
public final class MacPowerManager {
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasAssertion = false

    public var onSystemWillSleep: (() -> Void)?
    public var onSystemDidWake: (() -> Void)?

    public init() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onSystemWillSleep?() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onSystemDidWake?() }
        }
    }

    deinit {
        if hasAssertion {
            IOPMAssertionRelease(sleepAssertionID)
        }
    }

    public func setPreventDisplaySleep(_ prevent: Bool) {
        if prevent && !hasAssertion {
            let reason = "Chiaki Remote Play streaming active" as CFString
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &sleepAssertionID
            )
            hasAssertion = (result == kIOReturnSuccess)
        } else if !prevent && hasAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasAssertion = false
        }
    }
}

import Foundation
import AppKit
import IOKit.pwr_mgt

@MainActor
public final class MacPowerManager {
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var realtimeActivity: NSObjectProtocol?
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []

    public var onSystemWillSleep: (() -> Void)?
    public var onSystemDidWake: (() -> Void)?

    public init() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleepObs = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // Delivered on the main queue: run now, so the session is closed before the Mac sleeps.
            MainActor.assumeIsolated { self?.onSystemWillSleep?() }
        }
        let wakeObs = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onSystemDidWake?() }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        if hasAssertion {
            IOPMAssertionRelease(sleepAssertionID)
        }
        if let activity = realtimeActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    public func setPreventDisplaySleep(_ prevent: Bool) {
        if prevent {
            if !hasAssertion {
                let reason = "DualStream Remote Play streaming active" as CFString
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason,
                    &sleepAssertionID
                )
                hasAssertion = (result == kIOReturnSuccess)
            }
            if realtimeActivity == nil {
                realtimeActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInteractive, .latencyCritical, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                    reason: "DualStream Low-Latency Remote Play"
                )
            }
        } else {
            if hasAssertion {
                IOPMAssertionRelease(sleepAssertionID)
                sleepAssertionID = 0
                hasAssertion = false
            }
            if let activity = realtimeActivity {
                ProcessInfo.processInfo.endActivity(activity)
                realtimeActivity = nil
            }
        }
    }
}

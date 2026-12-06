import Foundation

/// Hosts reached through shifted external ports.
///
/// Some boxes (Freebox in shared-IPv4 mode) can only forward external ports 49152-65535, so a
/// PS4's Remote Play ports are published as 49295/49296/49297/49987 instead of 9295/9296/9297/987.
/// The app registers those hosts here; every socket that talks to a console asks for its port.
public enum DSRemotePortMap {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var shiftedHosts = Set<String>()

    /// External port used for `internalPort` when ports are shifted.
    public static func shifted(_ internalPort: UInt16) -> UInt16 {
        internalPort == 987 ? 49987 : internalPort &+ 40000
    }

    public static func setShiftedHosts(_ hosts: Set<String>) {
        lock.lock(); shiftedHosts = hosts; lock.unlock()
    }

    public static func port(_ internalPort: UInt16, host: String) -> UInt16 {
        lock.lock(); let isShifted = shiftedHosts.contains(host); lock.unlock()
        return isShifted ? shifted(internalPort) : internalPort
    }
}

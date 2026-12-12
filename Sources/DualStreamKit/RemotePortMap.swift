import Foundation

/// Hosts reached through shifted external ports.
///
/// Routers with shared IPv4 / CGNAT (such as Freebox full-stack/shared ranges) restrict forwardable
/// external ports to a specific 16k range (e.g. 16384..32767, 32768..49151, or 49152..65535).
/// The app registers shifted hosts (and optional custom port offsets) here so every UDP/TCP socket
/// talking to a remote console maps internal ports (987, 9295, 9296, 9297) consistently.
public enum DSRemotePortMap {
    public static let defaultOffset: UInt16 = 40_000
    private static let lock = DSUnfairLock()
    nonisolated(unsafe) private static var hostOffsets: [String: UInt16] = [:]

    private static func normalize(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// External port used for `internalPort` when ports are shifted by `offset` (default `+40000`,
    /// or `49987` for legacy port `987` when `offset == 40000`). Guards against `UInt16` overflow.
    public static func shifted(_ internalPort: UInt16, offset: UInt16 = 40_000) -> UInt16 {
        if internalPort == 987 {
            let base987 = Int(offset) + 9_987
            if base987 <= Int(UInt16.max) {
                return UInt16(base987)
            }
        }
        let candidate = Int(internalPort) + Int(offset)
        guard candidate <= Int(UInt16.max) else {
            return internalPort
        }
        return UInt16(candidate)
    }

    /// Picks a clean decimal offset (`10000`, `20000`, `30000`, `40000`, `50000`) such that
    /// `[9295 + offset ... 9987 + offset]` fits inside `[minPort ... maxPort]`.
    public static func recommendedOffset(minExternalPort: Int, maxExternalPort: Int) -> UInt16? {
        for candidate in [40_000, 30_000, 20_000, 10_000, 50_000] {
            if (9295 + candidate) >= minExternalPort && (9987 + candidate) <= maxExternalPort {
                return UInt16(candidate)
            }
        }
        // Lowest slice of a shared address (1...16383): the console's own ports fit, unshifted.
        if minExternalPort <= 987 && maxExternalPort >= 9297 { return 0 }
        return nil
    }

    public static func setShiftedHosts(_ hosts: Set<String>) {
        lock.withLock {
            var next: [String: UInt16] = [:]
            for h in hosts {
                let key = normalize(h)
                guard !key.isEmpty else { continue }
                next[key] = hostOffsets[key] ?? 40_000
            }
            hostOffsets = next
        }
    }

    public static func setHostOffset(_ offset: UInt16?, for host: String) {
        let key = normalize(host)
        guard !key.isEmpty else { return }
        lock.withLock {
            hostOffsets[key] = offset
        }
    }

    public static func port(_ internalPort: UInt16, host: String) -> UInt16 {
        let key = normalize(host)
        guard let offset = lock.withLock({ hostOffsets[key] }) else {
            return internalPort
        }
        return shifted(internalPort, offset: offset)
    }
}

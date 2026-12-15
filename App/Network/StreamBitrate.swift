import Foundation
import DualStreamKit

/// How the stream reaches the Mac: it decides the starting point of the automatic bitrate.
public struct StreamRoute: Equatable, Sendable {
    public var wired: Bool
    public var overInternet: Bool
    /// Phone hotspot or other metered connection: the bitrate never climbs there.
    public var metered: Bool

    public init(wired: Bool, overInternet: Bool, metered: Bool) {
        self.wired = wired
        self.overInternet = overInternet
        self.metered = metered
    }
}

/// What past games showed on one network, for one kind of console.
public struct LearnedBitrate: Codable, Equatable, Sendable {
    public var kbps: Int
    /// Rate that lost too many packets: not tried again before `retryAfter`.
    public var failedKbps: Int?
    public var retryAfter: Date?
    public var updated: Date
}

/// Automatic bitrate: starts from the kind of connection, then follows what each network really carried.
/// The bitrate is fixed when the stream starts (protocol), so a change applies to the next game.
public enum AutomaticBitrate {
    static let minimumSeconds: Double = 60
    static let retryDelay: TimeInterval = 14 * 86_400

    /// Starting point on a network never used: `base` is the value for the connection type.
    public static func start(base: Int, isPS5: Bool, route: StreamRoute) -> Int {
        guard route.overInternet || route.metered else { return base }
        return min(base, isPS5 ? 14_000 : 10_000)
    }

    /// Highest bitrate the automatic mode asks for by itself.
    public static func ceiling(isPS5: Bool, start: Int, route: StreamRoute) -> Int {
        route.metered ? start : max(start, isPS5 ? 40_000 : 22_000)
    }

    /// The bitrate for the next game after this one, or nil when the game taught nothing.
    public static func learn(from q: DSStreamQuality, previous: LearnedBitrate?, isPS5: Bool, start: Int,
                             route: StreamRoute, now: Date = Date()) -> LearnedBitrate? {
        let requested = Int(q.requestedKbps)
        guard q.seconds >= minimumSeconds, requested > 0 else { return nil }
        var result = previous ?? LearnedBitrate(kbps: requested, failedKbps: nil, retryAfter: nil, updated: now)
        result.kbps = requested
        result.updated = now
        if let retry = result.retryAfter, retry <= now {
            result.failedKbps = nil
            result.retryAfter = nil
        }

        let tooMuch = q.lossRatio >= 0.02 || (q.lossRatio >= 0.01 && q.lostFramesPerMinute >= 6)
        if tooMuch {
            result.kbps = max(min(5_000, requested), requested * 3 / 4)
            result.failedKbps = requested
            result.retryAfter = now.addingTimeInterval(retryDelay)
            return result
        }
        // A still picture uses little data: it says nothing about what the network can carry.
        let wasUsed = q.sustainedPeakMbps * 1000 >= Double(requested) * 0.6
        guard q.lossRatio < 0.002, q.lostFramesPerMinute < 2, wasUsed else { return result }
        var next = min(requested * 5 / 4, ceiling(isPS5: isPS5, start: start, route: route))
        if let failed = result.failedKbps { next = min(next, failed * 9 / 10) }
        result.kbps = max(requested, next)
        return result
    }
}

/// Learned bitrates, kept apart from the preferences: they are measurements of this Mac, not choices.
public final class BitrateMemory {
    private static let key = "automaticBitrateByNetwork"
    private static let maximumEntries = 64
    private let defaults: UserDefaults
    private var entries: [String: LearnedBitrate]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: LearnedBitrate].self, from: $0) } ?? [:]
    }

    /// `network` is the hash from `NetworkFingerprint` (no name or address is stored).
    public static func id(network: String, isPS5: Bool, route: StreamRoute) -> String {
        "\(network)|\(isPS5 ? "ps5" : "ps4")|\(route.overInternet ? "internet" : "local")"
    }

    public subscript(id: String) -> LearnedBitrate? {
        get { entries[id] }
        set {
            entries[id] = newValue
            if entries.count > Self.maximumEntries,
               let oldest = entries.min(by: { $0.value.updated < $1.value.updated })?.key {
                entries[oldest] = nil
            }
            defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key)
        }
    }
}

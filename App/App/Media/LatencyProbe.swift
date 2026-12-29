import Foundation
import os

/// Parts of the way a game frame takes through this Mac, in order.
public enum LatencyStage: Int, CaseIterable, Sendable {
    /// First packet of the frame received → frame complete (rest of its packets, repair, frames before it).
    case reception
    /// Frame complete → decoded picture (wait for the decoder included).
    case decode
    /// Decoded → in the jitter buffer (frame generation works here; about 0 without it).
    case generation
    /// In the jitter buffer → picked for a screen refresh.
    case buffer
    /// Picked → drawn by the GPU (conversion, filters, upscaling).
    case render
    /// Drawn → on screen (wait for the refresh, compositor).
    case display
    /// First packet → on screen.
    case total

    /// Name in the log, which stays in French whatever the language of the app.
    var logName: String {
        switch self {
        case .reception: return "réception"
        case .decode: return "décodage"
        case .generation: return "génération"
        case .buffer: return "tampon"
        case .render: return "rendu"
        case .display: return "écran"
        case .total: return "total"
        }
    }
}

/// Times of one game frame, all on the Mac's host clock (`CACurrentMediaTime`), in seconds. 0 = unknown.
struct FrameTimes {
    var firstPacket: CFTimeInterval = 0
    var complete: CFTimeInterval = 0
    var decoded: CFTimeInterval = 0
    var ready: CFTimeInterval = 0
    var picked: CFTimeInterval = 0
    var drawn: CFTimeInterval = 0
    var shown: CFTimeInterval = 0

    /// Duration of a stage in milliseconds, nil when one of its two ends is unknown or they are out of order.
    func milliseconds(_ stage: LatencyStage) -> Double? {
        let (from, to): (CFTimeInterval, CFTimeInterval)
        switch stage {
        case .reception: (from, to) = (firstPacket, complete)
        case .decode: (from, to) = (complete, decoded)
        case .generation: (from, to) = (decoded, ready)
        case .buffer: (from, to) = (ready, picked)
        case .render: (from, to) = (picked, drawn)
        case .display: (from, to) = (drawn, shown)
        case .total: (from, to) = (firstPacket, shown)
        }
        guard from > 0, to >= from else { return nil }
        return (to - from) * 1000
    }
}

/// Average, percentiles and worst value of one stage, in milliseconds.
public struct LatencyFigures: Sendable, Equatable {
    public var mean = 0.0
    public var p95 = 0.0
    public var p99 = 0.0
    public var max = 0.0
    public var count = 0
}

public struct LatencyReport: Sendable, Equatable {
    public var stages: [LatencyStage: LatencyFigures] = [:]
    /// Game frames measured.
    public var frames: Int { stages[.total]?.count ?? 0 }
    public subscript(_ stage: LatencyStage) -> LatencyFigures? { stages[stage] }
    /// The stage that takes longest on slow frames (p95), `total` aside.
    public var slowest: LatencyStage? {
        stages.filter { $0.key != .total }.max { $0.value.p95 < $1.value.p95 }?.key
    }
}

/// Records how long every game frame spends in each stage.
///
/// Recording is a few additions under a short lock, so it stays on during the whole stream; percentiles are only
/// worked out when a report is asked for. Memory is fixed: the last `windowSize` frames for the live figures, and
/// a histogram for the whole session.
final class LatencyProbe: @unchecked Sendable {
    /// About ten seconds at 60 FPS.
    static let windowSize = 600
    /// Session histogram: steps of 0.25 ms up to 250 ms; longer values are counted in the last step.
    static let binWidth = 0.25
    static let binCount = 1000

    private struct Track {
        var recent: [Float] = []
        var next = 0
        var bins = [UInt32](repeating: 0, count: LatencyProbe.binCount)
        var count = 0
        var sum = 0.0
        var max = 0.0

        mutating func add(_ ms: Double) {
            if recent.count < LatencyProbe.windowSize {
                recent.append(Float(ms))
            } else {
                recent[next] = Float(ms)
                next = (next + 1) % LatencyProbe.windowSize
            }
            bins[min(LatencyProbe.binCount - 1, Int(ms / LatencyProbe.binWidth))] += 1
            count += 1
            sum += ms
            max = Swift.max(max, ms)
        }
    }

    private let tracks: OSAllocatedUnfairLock<[Track]>

    init() {
        tracks = OSAllocatedUnfairLock(initialState: Self.emptyTracks())
    }

    private static func emptyTracks() -> [Track] { LatencyStage.allCases.map { _ in Track() } }

    func reset() {
        let empty = Self.emptyTracks()
        tracks.withLock { $0 = empty }
    }

    func record(_ times: FrameTimes) {
        tracks.withLock { tracks in
            for stage in LatencyStage.allCases {
                // Over two seconds: the Mac slept or the stream stopped, not a latency.
                guard let ms = times.milliseconds(stage), ms < 2000 else { continue }
                tracks[stage.rawValue].add(ms)
            }
        }
    }

    /// Figures over the last `windowSize` frames.
    func recentReport() -> LatencyReport {
        let recent = tracks.withLock { $0.map(\.recent) }
        var report = LatencyReport()
        for stage in LatencyStage.allCases {
            let values = recent[stage.rawValue].sorted()
            guard let last = values.last else { continue }
            let sum = values.reduce(0.0) { $0 + Double($1) }
            report.stages[stage] = LatencyFigures(mean: sum / Double(values.count),
                                                  p95: Double(values[Self.rank(0.95, of: values.count)]),
                                                  p99: Double(values[Self.rank(0.99, of: values.count)]),
                                                  max: Double(last), count: values.count)
        }
        return report
    }

    /// Figures since the last reset. Percentiles are exact to a quarter of a millisecond.
    func sessionReport() -> LatencyReport {
        let all = tracks.withLock { $0 }
        var report = LatencyReport()
        for stage in LatencyStage.allCases {
            let track = all[stage.rawValue]
            guard track.count > 0 else { continue }
            report.stages[stage] = LatencyFigures(mean: track.sum / Double(track.count),
                                                  p95: Self.percentile(0.95, track), p99: Self.percentile(0.99, track),
                                                  max: track.max, count: track.count)
        }
        return report
    }

    /// Index of a percentile in `count` sorted values (nearest rank).
    private static func rank(_ p: Double, of count: Int) -> Int {
        Swift.max(0, Swift.min(count - 1, Int((Double(count) * p).rounded(.up)) - 1))
    }

    private static func percentile(_ p: Double, _ track: Track) -> Double {
        let wanted = rank(p, of: track.count)
        var seen = 0
        for (i, n) in track.bins.enumerated() {
            seen += Int(n)
            guard seen > wanted else { continue }
            // The last step has no upper end: only the worst value is known there.
            return i == binCount - 1 ? track.max : Swift.min(track.max, Double(i + 1) * binWidth)
        }
        return track.max
    }
}

/// How regularly pictures reach the screen: average rate and the slowest moments ("1 % low").
public struct FrameTimeReport: Sendable, Equatable {
    public var averageFPS: Double?
    /// Rate during the slowest 1 % and 0.1 % of the pictures (nil until there are enough of them).
    public var low1FPS: Double?
    public var low01FPS: Double?
}

/// Times between the new pictures put on screen, generated ones included. Fixed memory, a few additions per picture.
final class FrameTimeLog: Sendable {
    /// One minute at 60 FPS.
    static let windowSize = 3600
    static let graphSize = 120

    private struct State {
        var last: CFTimeInterval = 0
        var times: [Float] = []
        var next = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func reset() { state.withLock { $0 = State() } }

    func record(presentedAt time: CFTimeInterval) {
        state.withLock { s in
            // The system may report two pictures in the wrong order.
            guard time > s.last else { return }
            let ms = (time - s.last) * 1000
            let isFirst = s.last == 0
            s.last = time
            // Over two seconds: the Mac slept or the stream stopped, not a slow picture.
            guard !isFirst, ms < 2000 else { return }
            if s.times.count < Self.windowSize {
                s.times.append(Float(ms))
            } else {
                s.times[s.next] = Float(ms)
                s.next = (s.next + 1) % Self.windowSize
            }
        }
    }

    func report() -> FrameTimeReport {
        let times = state.withLock { $0.times }
        guard !times.isEmpty else { return FrameTimeReport() }
        let slowest = times.sorted(by: >)
        func fps(slowestOneIn n: Int) -> Double? {
            let count = slowest.count / n
            return count > 0 ? 1000 * Double(count) / slowest.prefix(count).reduce(0.0) { $0 + Double($1) } : nil
        }
        return FrameTimeReport(averageFPS: fps(slowestOneIn: 1), low1FPS: fps(slowestOneIn: 100), low01FPS: fps(slowestOneIn: 1000))
    }

    /// Last times between two pictures, oldest first (ms). Read at every refresh by the graph: copies only those.
    func recent() -> [Double] {
        state.withLock { s in
            let count = min(s.times.count, Self.graphSize)
            // Not full yet: `next` is 0 and the newest is at the end, which is also just before index 0.
            return (0..<count).map { Double(s.times[(s.next + s.times.count - count + $0) % s.times.count]) }
        }
    }
}

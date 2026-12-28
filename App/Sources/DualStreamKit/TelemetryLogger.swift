import Foundation
import os

public enum DSLogSeverity: UInt32, Sendable {
    case debug   = 1
    case info    = 4
    case warning = 8
    case error   = 16

    public var badge: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERREUR"
        }
    }
}

public struct DSLogRecord: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let severity: DSLogSeverity
    public let subsystem: String
    public let message: String

    public init(timestamp: Date = Date(), severity: DSLogSeverity, subsystem: String = "Engine", message: String) {
        self.timestamp = timestamp
        self.severity = severity
        self.subsystem = subsystem
        self.message = message
    }
}

/// Lock-minimal structured telemetry logger for DualStream.
public final class DSTelemetryLogger: @unchecked Sendable {
    public static let standardMask: UInt32 = DSLogSeverity.info.rawValue | DSLogSeverity.warning.rawValue | DSLogSeverity.error.rawValue
    public static let verboseMask: UInt32 = standardMask | DSLogSeverity.debug.rawValue

    private let lock = DSUnfairLock()
    private var activeMask: UInt32
    private var sink: (@Sendable (DSLogRecord) -> Void)?

    public init(severityMask: UInt32 = DSTelemetryLogger.standardMask) {
        self.activeMask = severityMask
    }

    public var severityMask: UInt32 {
        get { lock.withLock { activeMask } }
        set { lock.withLock { activeMask = newValue } }
    }

    public func setSink(_ handler: (@Sendable (DSLogRecord) -> Void)?) {
        lock.withLock { sink = handler }
    }

    @inline(__always)
    public func log(_ severity: DSLogSeverity, category: String = "Engine", _ message: @autoclosure () -> String) {
        let (enabled, currentSink) = lock.withLock {
            ((activeMask & severity.rawValue) != 0, sink)
        }
        guard enabled else { return }
        let text = message()
        if severity.rawValue >= DSLogSeverity.info.rawValue {
            let osLog = Logger(subsystem: "com.nadhir.dualstream", category: category)
            switch severity {
            case .error: osLog.error("\(text, privacy: .public)")
            case .warning: osLog.warning("\(text, privacy: .public)")
            default: osLog.notice("\(text, privacy: .public)")
            }
        }
        currentSink?(DSLogRecord(severity: severity, subsystem: category, message: text))
    }

    public func info(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        log(.info, category: subsystem, message())
    }

    public func warning(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        log(.warning, category: subsystem, message())
    }

    public func error(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        log(.error, category: subsystem, message())
    }

    public func debug(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        log(.debug, category: subsystem, message())
    }
}

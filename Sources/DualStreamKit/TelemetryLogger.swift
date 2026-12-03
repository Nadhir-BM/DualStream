import Foundation
import os

public enum DSLogSeverity: UInt32, CaseIterable, Sendable {
    case debug   = 1
    case verbose = 2
    case info    = 4
    case warning = 8
    case error   = 16

    public var badge: String {
        switch self {
        case .debug: return "DEBUG"
        case .verbose: return "TRACE"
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
    public static let verboseMask: UInt32 = standardMask | DSLogSeverity.debug.rawValue | DSLogSeverity.verbose.rawValue

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var activeMask: UInt32
    private var sink: (@Sendable (DSLogRecord) -> Void)?

    public init(severityMask: UInt32 = DSTelemetryLogger.standardMask) {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.activeMask = severityMask
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    public var severityMask: UInt32 {
        get {
            os_unfair_lock_lock(lock)
            defer { os_unfair_lock_unlock(lock) }
            return activeMask
        }
        set {
            os_unfair_lock_lock(lock)
            activeMask = newValue
            os_unfair_lock_unlock(lock)
        }
    }

    public func setSink(_ handler: (@Sendable (DSLogRecord) -> Void)?) {
        os_unfair_lock_lock(lock)
        sink = handler
        os_unfair_lock_unlock(lock)
    }

    @inline(__always)
    public func log(_ severity: DSLogSeverity, category: String = "Engine", _ message: @autoclosure () -> String) {
        emit(severity, subsystem: category, message())
    }

    @inline(__always)
    public func emit(_ severity: DSLogSeverity, subsystem: String = "Engine", _ message: @autoclosure () -> String) {
        os_unfair_lock_lock(lock)
        let enabled = (activeMask & severity.rawValue) != 0
        let currentSink = sink
        os_unfair_lock_unlock(lock)

        guard enabled else { return }
        let text = message()
        // Mirror warnings and errors to the macOS unified log so a failed session can be diagnosed
        // afterwards (`log show --predicate 'subsystem == "com.nadhir.dualstream"'`).
        if severity.rawValue >= DSLogSeverity.info.rawValue {
            let osLog = Logger(subsystem: "com.nadhir.dualstream", category: subsystem)
            switch severity {
            case .error: osLog.error("\(text, privacy: .public)")
            case .warning: osLog.warning("\(text, privacy: .public)")
            default: osLog.notice("\(text, privacy: .public)")
            }
        }
        currentSink?(DSLogRecord(severity: severity, subsystem: subsystem, message: text))
    }

    public func info(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        emit(.info, subsystem: subsystem, message())
    }

    public func warning(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        emit(.warning, subsystem: subsystem, message())
    }

    public func error(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        emit(.error, subsystem: subsystem, message())
    }

    public func debug(_ message: @autoclosure () -> String, subsystem: String = "Engine") {
        emit(.debug, subsystem: subsystem, message())
    }
}

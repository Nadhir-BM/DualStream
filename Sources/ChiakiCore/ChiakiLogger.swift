import Foundation
import os
import CChiaki

public struct ChiakiLogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: Level
    public let message: String

    public enum Level: UInt32, Sendable {
        case error = 1
        case warning = 2
        case info = 4
        case verbose = 8
        case debug = 16

        public var symbol: String {
            switch self {
            case .error: return "E"
            case .warning: return "W"
            case .info: return "I"
            case .verbose: return "V"
            case .debug: return "D"
            }
        }
    }
}

public final class ChiakiLogger: @unchecked Sendable {
    private let lock = NSLock()
    private var logStruct = ChiakiLog()
    private var entries: [ChiakiLogEntry] = []
    private let maxEntries: Int
    private let osLog = Logger(subsystem: "com.chiaki.swift", category: "libchiaki")
    public var onLog: ((ChiakiLogEntry) -> Void)?

    public static let allLevelsMask: UInt32 =
        CHIAKI_LOG_ERROR.rawValue |
        CHIAKI_LOG_WARNING.rawValue |
        CHIAKI_LOG_INFO.rawValue |
        CHIAKI_LOG_VERBOSE.rawValue |
        CHIAKI_LOG_DEBUG.rawValue

    public init(levelMask: UInt32 = ChiakiLogger.allLevelsMask & ~CHIAKI_LOG_VERBOSE.rawValue, maxEntries: Int = 1000) {
        self.maxEntries = maxEntries
        let userPtr = Unmanaged.passUnretained(self).toOpaque()
        chiaki_log_init(&logStruct, levelMask, { level, msgPtr, user in
            guard let user, let msgPtr else { return }
            let logger = Unmanaged<ChiakiLogger>.fromOpaque(user).takeUnretainedValue()
            let message = String(cString: msgPtr)
            logger.record(level: level, message: message)
        }, userPtr)
    }

    public func setLevelMask(_ mask: UInt32) {
        chiaki_log_set_level(&logStruct, mask)
    }

    public var unsafePointer: UnsafeMutablePointer<ChiakiLog> {
        withUnsafeMutablePointer(to: &logStruct) { $0 }
    }

    public func withCLog<R>(_ body: (UnsafeMutablePointer<ChiakiLog>) throws -> R) rethrows -> R {
        try body(&logStruct)
    }

    public func recentEntries() -> [ChiakiLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public func logInfo(_ message: String) {
        record(level: CHIAKI_LOG_INFO, message: message)
    }

    public func logError(_ message: String) {
        record(level: CHIAKI_LOG_ERROR, message: message)
    }

    private func record(level: ChiakiLogLevel, message: String) {
        let swiftLevel = ChiakiLogEntry.Level(rawValue: level.rawValue) ?? .info
        let entry = ChiakiLogEntry(timestamp: Date(), level: swiftLevel, message: message)

        switch swiftLevel {
        case .error: osLog.error("\(message, privacy: .public)")
        case .warning: osLog.warning("\(message, privacy: .public)")
        case .info: osLog.info("\(message, privacy: .public)")
        case .verbose, .debug: osLog.debug("\(message, privacy: .public)")
        }

        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        let callback = onLog
        lock.unlock()

        callback?(entry)
    }
}

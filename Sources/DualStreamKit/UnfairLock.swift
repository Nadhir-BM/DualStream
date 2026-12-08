import os

/// `os_unfair_lock` with a stable heap address.
///
/// Passing a Swift `var os_unfair_lock_s` property with `&` is undefined behaviour: the compiler may
/// lock a temporary copy, which silently breaks mutual exclusion or deadlocks.
public final class DSUnfairLock: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<os_unfair_lock_s>

    public init() {
        storage = .allocate(capacity: 1)
        storage.initialize(to: os_unfair_lock_s())
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    @inline(__always) public func lock() { os_unfair_lock_lock(storage) }
    @inline(__always) public func unlock() { os_unfair_lock_unlock(storage) }

    @inline(__always)
    public func withLock<R>(_ body: () throws -> R) rethrows -> R {
        os_unfair_lock_lock(storage)
        defer { os_unfair_lock_unlock(storage) }
        return try body()
    }
}

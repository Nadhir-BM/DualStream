import Foundation
import CChiaki

public final class ChiakiDiscoveryManager: @unchecked Sendable {
    private let logger: ChiakiLogger
    private let lock = NSLock()

    private var ipv4Service = ChiakiDiscoveryService()
    private var ipv4Active = false

    private var ipv6Service = ChiakiDiscoveryService()
    private var ipv6Active = false

    private final class ManualServiceBox {
        let host: String
        var service = ChiakiDiscoveryService()
        var discoveredHost: ChiakiDiscoveredHost?
        weak var owner: ChiakiDiscoveryManager?

        init(host: String, owner: ChiakiDiscoveryManager) {
            self.host = host
            self.owner = owner
        }
    }

    private var broadcastHosts: [ChiakiDiscoveredHost] = []
    private var ipv6Hosts: [ChiakiDiscoveredHost] = []
    private var manualServices: [String: ManualServiceBox] = [:]

    public var onHostsUpdated: (([ChiakiDiscoveredHost]) -> Void)?

    public init(logger: ChiakiLogger) {
        self.logger = logger
    }

    deinit {
        stop()
    }

    public func start(pingMs: UInt64 = 500, hostsMax: Int = 16, dropPings: UInt64 = 3) {
        _ = try? ChiakiLibrary.initialize()
        lock.lock()
        defer { lock.unlock() }

        let userPtr = Unmanaged.passUnretained(self).toOpaque()

        if !ipv4Active {
            let err = logger.withCLog { logPtr in
                chiaki_swift_discovery_start_ipv4(&ipv4Service, logPtr, pingMs, hostsMax, dropPings, { hostsPtr, count, user in
                    guard let user else { return }
                    let manager = Unmanaged<ChiakiDiscoveryManager>.fromOpaque(user).takeUnretainedValue()
                    manager.handleDiscoveryUpdate(hostsPtr: hostsPtr, count: count, isIPv6: false)
                }, userPtr)
            }
            if err == CHIAKI_ERR_SUCCESS {
                ipv4Active = true
            } else {
                logger.logError("Échec démarrage découverte IPv4: \(ChiakiCoreError(cError: err).localizedDescription)")
            }
        }

        if !ipv6Active {
            let err = logger.withCLog { logPtr in
                chiaki_swift_discovery_start_ipv6(&ipv6Service, logPtr, pingMs, hostsMax, dropPings, { hostsPtr, count, user in
                    guard let user else { return }
                    let manager = Unmanaged<ChiakiDiscoveryManager>.fromOpaque(user).takeUnretainedValue()
                    manager.handleDiscoveryUpdate(hostsPtr: hostsPtr, count: count, isIPv6: true)
                }, userPtr)
            }
            if err == CHIAKI_ERR_SUCCESS {
                ipv6Active = true
            }
        }
    }

    public func stop() {
        lock.lock()
        let v4 = ipv4Active
        let v6 = ipv6Active
        ipv4Active = false
        ipv6Active = false
        let boxes = Array(manualServices.values)
        manualServices.removeAll()
        broadcastHosts.removeAll()
        ipv6Hosts.removeAll()
        lock.unlock()

        if v4 { chiaki_discovery_service_fini(&ipv4Service) }
        if v6 { chiaki_discovery_service_fini(&ipv6Service) }
        for box in boxes {
            chiaki_discovery_service_fini(&box.service)
        }
        onHostsUpdated?([])
    }

    public func setManualHosts(_ hosts: [String], pingMs: UInt64 = 500, dropPings: UInt64 = 3) {
        let wanted = Set(hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })

        lock.lock()
        let existingKeys = Set(manualServices.keys)
        var toStop: [ManualServiceBox] = []
        for key in existingKeys where !wanted.contains(key) {
            if let removed = manualServices.removeValue(forKey: key) {
                toStop.append(removed)
            }
        }

        for host in wanted where manualServices[host] == nil {
            let box = ManualServiceBox(host: host, owner: self)
            let boxPtr = Unmanaged.passUnretained(box).toOpaque()
            let err = host.withCString { cHost in
                logger.withCLog { logPtr in
                    chiaki_swift_discovery_start_host(&box.service, logPtr, cHost, pingMs, dropPings, { hostsPtr, count, user in
                        guard let user else { return }
                        let box = Unmanaged<ManualServiceBox>.fromOpaque(user).takeUnretainedValue()
                        if count > 0, let hostsPtr {
                            box.discoveredHost = ChiakiDiscoveredHost(cHost: hostsPtr)
                        } else {
                            box.discoveredHost = nil
                        }
                        box.owner?.emitMergedHosts()
                    }, boxPtr)
                }
            }
            if err == CHIAKI_ERR_SUCCESS {
                manualServices[host] = box
            }
        }
        lock.unlock()

        for box in toStop {
            chiaki_discovery_service_fini(&box.service)
        }
        emitMergedHosts()
    }

    public func currentHosts() -> [ChiakiDiscoveredHost] {
        lock.lock()
        defer { lock.unlock() }
        return mergedHostsLocked()
    }

    public func sendWakeup(host: String, registKey: Data, isPS5: Bool) throws {
        try ChiakiLibrary.initialize()
        // Regist key is ASCII hex (up to 8 chars, null-padded to 16 bytes)
        let trimmedBytes = registKey.prefix { $0 != 0 }
        guard let hexStr = String(data: trimmedBytes, encoding: .utf8),
              hexStr.count <= 8,
              let credential = UInt64(hexStr, radix: 16) else {
            throw ChiakiCoreError.invalidInput("Clé d'enregistrement invalide pour Wake-on-LAN")
        }

        let isIPv6 = host.contains(":")
        let err: ChiakiErrorCode = host.withCString { cHost in
            logger.withCLog { logPtr in
                if isIPv6 && ipv6Active {
                    return withUnsafeMutablePointer(to: &ipv6Service.discovery) { discPtr in
                        chiaki_discovery_wakeup(logPtr, discPtr, cHost, credential, isPS5)
                    }
                } else if !isIPv6 && ipv4Active {
                    return withUnsafeMutablePointer(to: &ipv4Service.discovery) { discPtr in
                        chiaki_discovery_wakeup(logPtr, discPtr, cHost, credential, isPS5)
                    }
                } else {
                    return chiaki_discovery_wakeup(logPtr, nil, cHost, credential, isPS5)
                }
            }
        }

        if err != CHIAKI_ERR_SUCCESS {
            throw ChiakiCoreError(cError: err, context: "Wakeup")
        }
    }

    private func handleDiscoveryUpdate(hostsPtr: UnsafeMutablePointer<ChiakiDiscoveryHost>?, count: Int, isIPv6: Bool) {
        var parsed: [ChiakiDiscoveredHost] = []
        if let hostsPtr, count > 0 {
            parsed.reserveCapacity(count)
            for i in 0..<count {
                parsed.append(ChiakiDiscoveredHost(cHost: hostsPtr.advanced(by: i)))
            }
        }

        lock.lock()
        if isIPv6 {
            ipv6Hosts = parsed
        } else {
            broadcastHosts = parsed
        }
        let merged = mergedHostsLocked()
        let callback = onHostsUpdated
        lock.unlock()

        callback?(merged)
    }

    private func emitMergedHosts() {
        lock.lock()
        let merged = mergedHostsLocked()
        let callback = onHostsUpdated
        lock.unlock()
        callback?(merged)
    }

    private func mergedHostsLocked() -> [ChiakiDiscoveredHost] {
        var result: [ChiakiDiscoveredHost] = []
        var seenAddrs = Set<String>()
        for h in broadcastHosts {
            if seenAddrs.insert(h.hostAddr).inserted {
                result.append(h)
            }
        }
        for h in ipv6Hosts {
            if seenAddrs.insert(h.hostAddr).inserted {
                result.append(h)
            }
        }
        for box in manualServices.values {
            if let h = box.discoveredHost, seenAddrs.insert(h.hostAddr).inserted {
                result.append(h)
            }
        }
        return result
    }
}

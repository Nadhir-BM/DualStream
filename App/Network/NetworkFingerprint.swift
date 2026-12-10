import Foundation
import CoreWLAN
import CryptoKit
import SystemConfiguration

/// Recognises the network the Mac is on, to run the connection test only on networks not tested yet.
///
/// The Wi-Fi name (SSID) is used when macOS lets the app read it. Since macOS 14 it only does so for apps
/// the user allowed to use Location Services: without that, CoreWLAN returns nil (checked on macOS 27), and
/// the ARP table is hidden from apps too. The network is then recognised by the signature macOS itself keeps
/// for it (configd, `NetworkSignature`: the router's IP and hardware address), readable without any
/// permission, on Wi-Fi and Ethernet alike. Only a hash is stored (no name or address in the settings file).
public enum NetworkFingerprint {
    /// Identity of the network carrying the traffic to `host` (or the primary network), nil when unknown.
    public static func current(toward host: String? = nil) -> String? {
        let interface = host.flatMap { ConnectionQualityTester.interfaceName(toward: $0) }
        if let ssid = wifiName(interface: interface) {
            return hash("ssid:" + ssid)
        }
        guard let signature = networkSignature(interface: interface) else { return nil }
        return hash("signature:" + signature)
    }

    /// The Wi-Fi network name, when macOS gives it to the app (Location Services allowed).
    static func wifiName(interface: String?) -> String? {
        let client = CWWiFiClient.shared()
        let wifi = interface.flatMap { client.interface(withName: $0) } ?? client.interface()
        guard let ssid = wifi?.ssid(), !ssid.isEmpty else { return nil }
        return ssid
    }

    /// macOS's own identity of the IPv4 network on `interface` (or the primary one), e.g.
    /// "IPv4.Router=192.168.1.1;IPv4.RouterHardwareAddress=aa:bb:cc:dd:ee:ff".
    static func networkSignature(interface: String?) -> String? {
        guard let store = SCDynamicStoreCreate(nil, "DualStream" as CFString, nil, nil) else { return nil }
        var candidates: [[String: Any]] = []
        if let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] {
            for key in keys {
                if let v = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] { candidates.append(v) }
            }
        }
        let primary = (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["PrimaryInterface"] as? String
        let wanted = interface ?? primary
        let chosen = candidates.first { ($0["InterfaceName"] as? String) == wanted }
            ?? candidates.first { ($0["InterfaceName"] as? String) == primary }
        guard let signature = chosen?["NetworkSignature"] as? String, !signature.isEmpty else { return nil }
        return signature
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

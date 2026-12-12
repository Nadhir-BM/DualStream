import Foundation
import Darwin
import DualStreamKit

/// Makes a PS4 reachable from the Internet without touching the router by hand.
///
/// Sony's PSN service no longer lists PS4 consoles for remote play, so a PS4 can only be reached
/// directly at its home public address. While the Mac is on the same network as the PS4,
/// DualStream asks the router (UPnP IGD, like the PS4 and most games do) to forward the Remote
/// Play ports to the console, and remembers the network's public address.
enum RemoteAccessHelper {
    struct Result: Sendable {
        var publicAddress: String?
        var forwardedPorts: [String] = []
        var routerName: String?
        var failure: String?
        /// Ports published shifted (e.g. 49295/49296/49297/49987) when box is limited to high external ports.
        var portsShifted = false
        var portOffset: UInt16 = 0
    }

    private static let socketQueue = DispatchQueue(label: "com.nadhir.dualstream.upnp-stun", qos: .utility, attributes: .concurrent)

    /// Ports PS4 Remote Play needs: control (TCP 9295), stream (UDP 9296/9297, 9295) and wake (UDP 987).
    static let ps4Ports: [(port: UInt16, proto: String)] = [
        (9295, "TCP"), (9295, "UDP"), (9296, "UDP"), (9297, "UDP"), (987, "UDP")
    ]

    static func setUp(consoleAddress: String, label: String) async -> Result {
        var result = Result()
        if let gateway = await discoverGateway() {
            result.routerName = gateway.name
            // Every port is needed (wake, control, stream). Boxes that keep the low ports for themselves, or
            // already use them for another console, get a second try with the ports shifted.
            for offset in [UInt16(0), DSRemotePortMap.defaultOffset] {
                var opened: [(label: String, port: UInt16, proto: String)] = []
                for item in ps4Ports {
                    let wan = offset == 0 ? item.port : DSRemotePortMap.shifted(item.port, offset: offset)
                    guard await addPortMapping(gateway: gateway, port: item.port, externalPort: wan, proto: item.proto,
                                               internalClient: consoleAddress, description: "DualStream \(label)") else { break }
                    opened.append((offset == 0 ? "\(item.proto) \(item.port)" : "\(item.proto) \(wan)→\(item.port)", wan, item.proto))
                }
                if opened.count == ps4Ports.count {
                    result.forwardedPorts = opened.map(\.label)
                    result.portsShifted = offset > 0
                    result.portOffset = offset
                    break
                }
                for item in opened { await deletePortMapping(gateway: gateway, externalPort: item.port, proto: item.proto) }
            }
            result.publicAddress = await externalAddress(gateway: gateway)
            if result.forwardedPorts.isEmpty { result.failure = L("la box a refusé l'ouverture des ports") }
        } else {
            result.failure = L("UPnP désactivé ou absent sur la box")
        }
        if let pub = result.publicAddress, !isPrivateOrCGNAT(pub) {
            // Keep valid public IPv4 reported by UPnP
        } else {
            result.publicAddress = await stunPublicAddressAsync()
        }
        return result
    }

    static func isPrivateOrCGNAT(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return true }
        return p[0] == 10 || p[0] == 127 || (p[0] == 172 && (16...31).contains(p[1]))
            || (p[0] == 192 && p[1] == 168) || (p[0] == 100 && (64...127).contains(p[1])) || p[0] == 0
    }

    // MARK: UPnP IGD

    struct Gateway: Sendable {
        let controlURL: URL
        let serviceType: String
        let name: String?
    }

    static func discoverGateway() async -> Gateway? {
        let location: URL? = await withCheckedContinuation { continuation in
            socketQueue.async {
                continuation.resume(returning: ssdpSearch())
            }
        }
        guard let location else { return nil }
        let req = URLRequest(url: location, timeoutInterval: 5)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let xml = String(data: data, encoding: .utf8) else { return nil }
        let name = firstMatch(#"<friendlyName>(.*?)</friendlyName>"#, in: xml)
        // Look for a WANIPConnection / WANPPPConnection service and its control URL.
        let servicePattern = #"<service>(.*?)</service>"#
        guard let regex = try? NSRegularExpression(pattern: servicePattern, options: [.dotMatchesLineSeparators]) else { return nil }
        let ns = xml as NSString
        for m in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let block = ns.substring(with: m.range(at: 1))
            guard let type = firstMatch(#"<serviceType>(urn:schemas-upnp-org:service:WAN(?:IP|PPP)Connection:\d)</serviceType>"#, in: block),
                  let control = firstMatch(#"<controlURL>(.*?)</controlURL>"#, in: block),
                  let url = URL(string: control.trimmingCharacters(in: .whitespaces), relativeTo: location)?.absoluteURL
            else { continue }
            return Gateway(controlURL: url, serviceType: type, name: name)
        }
        return nil
    }

    private static func ssdpSearch() -> URL? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &addr.sin_addr)
        let targets = ["urn:schemas-upnp-org:device:InternetGatewayDevice:1",
                       "urn:schemas-upnp-org:device:InternetGatewayDevice:2",
                       "urn:schemas-upnp-org:service:WANIPConnection:1"]
        let deadline = Date().addingTimeInterval(3)
        var round = 0
        while Date() < deadline {
            if round < 3 {
                for st in targets {
                    let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n"
                    _ = msg.withCString { ptr in
                        withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, ptr, strlen(ptr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
                round += 1
            }
            var buf = [UInt8](repeating: 0, count: 2048)
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0, let text = String(bytes: buf[0..<n], encoding: .utf8) else { continue }
            if let loc = firstMatch(#"(?im)^location:\s*(\S+)"#, in: text), let url = URL(string: loc) {
                return url
            }
        }
        return nil
    }

    private static func soap(_ gateway: Gateway, action: String, args: String) async -> String? {
        var req = URLRequest(url: gateway.controlURL, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(gateway.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let body = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body><u:\(action) xmlns:u="\(gateway.serviceType)">\(args)</u:\(action)></s:Body></s:Envelope>
        """
        req.httpBody = body.data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func addPortMapping(gateway: Gateway, port: UInt16, externalPort: UInt16, proto: String, internalClient: String, description: String) async -> Bool {
        let safeProto = xmlEscape(proto)
        let safeClient = xmlEscape(internalClient)
        let safeDesc = xmlEscape(description)
        let args = "<NewRemoteHost></NewRemoteHost><NewExternalPort>\(externalPort)</NewExternalPort><NewProtocol>\(safeProto)</NewProtocol>"
            + "<NewInternalPort>\(port)</NewInternalPort><NewInternalClient>\(safeClient)</NewInternalClient>"
            + "<NewEnabled>1</NewEnabled><NewPortMappingDescription>\(safeDesc)</NewPortMappingDescription>"
        // Permanent first; some boxes only accept a limited duration (one week, renewed at each launch).
        for lease in [0, 604_800] {
            if await soap(gateway, action: "AddPortMapping", args: args + "<NewLeaseDuration>\(lease)</NewLeaseDuration>") != nil { return true }
        }
        return false
    }

    private static func deletePortMapping(gateway: Gateway, externalPort: UInt16, proto: String) async {
        _ = await soap(gateway, action: "DeletePortMapping",
                       args: "<NewRemoteHost></NewRemoteHost><NewExternalPort>\(externalPort)</NewExternalPort><NewProtocol>\(xmlEscape(proto))</NewProtocol>")
    }

    static func externalAddress(gateway: Gateway) async -> String? {
        guard let xml = await soap(gateway, action: "GetExternalIPAddress", args: "") else { return nil }
        return firstMatch(#"<NewExternalIPAddress>(.*?)</NewExternalIPAddress>"#, in: xml)
    }

    // MARK: STUN (public address when UPnP is unavailable)

    static func stunPublicAddressAsync() async -> String? {
        await withCheckedContinuation { continuation in
            socketQueue.async {
                continuation.resume(returning: stunPublicAddress())
            }
        }
    }

    static func stunPublicAddress() -> String? {
        for (host, port) in [("stun.l.google.com", "19302"), ("stun1.l.google.com", "19302")] {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM, ai_protocol: IPPROTO_UDP,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, port, &hints, &res) == 0, let ai = res else { continue }
            defer { freeaddrinfo(res) }
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var req = [UInt8](repeating: 0, count: 20)
            req[1] = 0x01 // Binding request
            req[4] = 0x21; req[5] = 0x12; req[6] = 0xA4; req[7] = 0x42 // magic cookie
            for i in 8..<20 { req[i] = UInt8.random(in: 0...255) }
            guard sendto(fd, req, req.count, 0, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == req.count else { continue }
            var buf = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &buf, buf.count, 0)
            guard n >= 20 else { continue }
            var off = 20
            while off + 4 <= n {
                let type = UInt16(buf[off]) << 8 | UInt16(buf[off + 1])
                let len = Int(UInt16(buf[off + 2]) << 8 | UInt16(buf[off + 3]))
                let v = off + 4
                if type == 0x0020, len >= 8, v + 8 <= n, buf[v + 1] == 0x01 { // XOR-MAPPED-ADDRESS, IPv4
                    let ip = [buf[v + 4] ^ 0x21, buf[v + 5] ^ 0x12, buf[v + 6] ^ 0xA4, buf[v + 7] ^ 0x42]
                    return ip.map(String.init).joined(separator: ".")
                }
                off = v + ((len + 3) & ~3)
            }
        }
        return nil
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

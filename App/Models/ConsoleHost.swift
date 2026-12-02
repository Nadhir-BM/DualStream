import Foundation
import ChiakiCore

public struct ManualHostConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var host: String
    public var registeredMAC: Data?

    public init(id: UUID = UUID(), host: String, registeredMAC: Data? = nil) {
        self.id = id
        self.host = host
        self.registeredMAC = registeredMAC
    }
}

public struct HiddenHostConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: String { serverMACString }
    public var serverMAC: Data
    public var serverNickname: String

    public var serverMACString: String {
        serverMAC.map { String(format: "%02x", $0) }.joined()
    }

    public init(serverMAC: Data, serverNickname: String) {
        self.serverMAC = serverMAC
        self.serverNickname = serverNickname
    }
}

public struct ConsoleDisplayItem: Identifiable, Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        case discoveredLAN
        case manual
        case psnRemote
    }

    public let id: String
    public let source: Source
    public let name: String
    public let hostAddress: String
    public let isPS5: Bool
    public let target: ChiakiConsoleTarget
    public let state: ChiakiHostState
    public let runningAppName: String
    public let runningAppTitleID: String
    public let systemVersion: String
    public let macAddressHex: String
    public let registeredConsole: ChiakiRegisteredConsole?
    public let manualHost: ManualHostConfig?
    public let psnConsole: PSNRemoteConsole?

    public var isRegistered: Bool {
        registeredConsole != nil
    }

    public var canWakeUp: Bool {
        registeredConsole != nil && source != .psnRemote && (state == .standby || source == .manual)
    }
}

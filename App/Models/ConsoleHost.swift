import Foundation
import DualStreamKit

public struct ManualConsoleEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var hostAddress: String
    public var registeredMAC: Data?
    public var displayName: String?
    /// Remote Play ports published shifted (49295…) because the box cannot forward 9295 & co.
    public var portsShifted: Bool?
    /// Exact external port offset when shifted (defaults to 40000 when nil and `portsShifted == true`).
    public var portOffset: UInt16?

    public init(
        id: UUID = UUID(),
        hostAddress: String,
        registeredMAC: Data? = nil,
        displayName: String? = nil,
        portsShifted: Bool? = nil,
        portOffset: UInt16? = nil
    ) {
        self.id = id
        self.hostAddress = hostAddress
        self.registeredMAC = registeredMAC
        self.displayName = displayName
        self.portsShifted = portsShifted
        self.portOffset = portOffset
    }
}

public struct ConsoleCardModel: Identifiable, Hashable, Sendable {
    public let id: String
    public var hostAddress: String
    public var name: String
    public var isPS5: Bool
    public var platform: DSConsolePlatform
    public var state: DSConsolePowerState
    public var runningAppTitle: String?
    public var runningAppTitleID: String?
    public var hostID: String?
    public var macAddress: Data?
    public var pairedConsole: DSPairedConsole?
    public var isManual: Bool
    public var manualEntryID: UUID?
    public var isAvailableOnLAN: Bool
    public var isCloudLinked: Bool
    /// Off this network, but it accepts Remote Play at its public address: it is on.
    public var isOnRemotely = false
    /// Name chosen by the user, shown instead of `name` (which stays the console's own name, used
    /// to match it with PSN).
    public var customName: String?

    public init(
        id: String,
        hostAddress: String,
        name: String,
        isPS5: Bool,
        platform: DSConsolePlatform,
        state: DSConsolePowerState,
        runningAppTitle: String? = nil,
        runningAppTitleID: String? = nil,
        hostID: String? = nil,
        macAddress: Data? = nil,
        pairedConsole: DSPairedConsole? = nil,
        isManual: Bool = false,
        manualEntryID: UUID? = nil,
        isAvailableOnLAN: Bool = false,
        isCloudLinked: Bool = false
    ) {
        self.id = id
        self.hostAddress = hostAddress
        self.name = name
        self.isPS5 = isPS5
        self.platform = platform
        self.state = state
        self.runningAppTitle = runningAppTitle
        self.runningAppTitleID = runningAppTitleID
        self.hostID = hostID
        self.macAddress = macAddress
        self.pairedConsole = pairedConsole
        self.isManual = isManual
        self.manualEntryID = manualEntryID
        self.isAvailableOnLAN = isAvailableOnLAN
        self.isCloudLinked = isCloudLinked
    }

    public var isPaired: Bool {
        pairedConsole != nil
    }

    /// Name shown everywhere in the app.
    public var title: String { customName ?? name }

    /// Key the custom name is saved under: the console's MAC, or its address when it has none.
    public var nameKey: String {
        if let mac = pairedConsole?.serverMAC ?? macAddress { return "mac:" + mac.map { String(format: "%02x", $0) }.joined() }
        return "host:" + hostAddress.lowercased()
    }

    public var hasReachableHost: Bool {
        !hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var statusLabel: String {
        switch state {
        case .ready:
            if let app = runningAppTitle, !app.isEmpty {
                return L("En jeu • %@", app)
            }
            return isAvailableOnLAN ? L("Allumée • Prête (LAN)") : L("En ligne • Compte PSN")
        case .standby:
            return isAvailableOnLAN ? L("Mode repos (LAN)") : L("Mode repos • Compte PSN")
        case .unknown:
            if isOnRemotely { return L("Allumée • À distance") }
            if isCloudLinked {
                return L("Compte PSN • Jeu à distance")
            }
            if isManual {
                return L("Ajoutée par adresse IP")
            }
            return isPaired ? L("Enregistrée • Hors réseau local") : L("Hors ligne")
        }
    }
}

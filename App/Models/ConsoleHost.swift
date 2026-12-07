import Foundation
import DualStreamKit

public struct ManualConsoleEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var hostAddress: String
    public var registeredMAC: Data?
    public var displayName: String?
    /// Remote Play ports published shifted (49295…) because the box cannot forward 9295 & co.
    public var portsShifted: Bool?

    public init(
        id: UUID = UUID(),
        hostAddress: String,
        registeredMAC: Data? = nil,
        displayName: String? = nil
    ) {
        self.id = id
        self.hostAddress = hostAddress
        self.registeredMAC = registeredMAC
        self.displayName = displayName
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
    public var hostID: String?
    public var macAddress: Data?
    public var pairedConsole: DSPairedConsole?
    public var isManual: Bool
    public var manualEntryID: UUID?
    public var isAvailableOnLAN: Bool
    public var isCloudLinked: Bool
    public var cloudStatus: String?

    public init(
        id: String,
        hostAddress: String,
        name: String,
        isPS5: Bool,
        platform: DSConsolePlatform,
        state: DSConsolePowerState,
        runningAppTitle: String? = nil,
        hostID: String? = nil,
        macAddress: Data? = nil,
        pairedConsole: DSPairedConsole? = nil,
        isManual: Bool = false,
        manualEntryID: UUID? = nil,
        isAvailableOnLAN: Bool = false,
        isCloudLinked: Bool = false,
        cloudStatus: String? = nil
    ) {
        self.id = id
        self.hostAddress = hostAddress
        self.name = name
        self.isPS5 = isPS5
        self.platform = platform
        self.state = state
        self.runningAppTitle = runningAppTitle
        self.hostID = hostID
        self.macAddress = macAddress
        self.pairedConsole = pairedConsole
        self.isManual = isManual
        self.manualEntryID = manualEntryID
        self.isAvailableOnLAN = isAvailableOnLAN
        self.isCloudLinked = isCloudLinked
        self.cloudStatus = cloudStatus
    }

    public var isPaired: Bool {
        pairedConsole != nil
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
            if isCloudLinked {
                return L("Compte PSN • Jeu à distance")
            }
            if isManual {
                return L("Hôte manuel")
            }
            return isPaired ? L("Enregistrée • Hors réseau local") : L("Hors ligne")
        }
    }
}

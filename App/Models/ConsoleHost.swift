import Foundation
import DualStreamKit

public struct ManualConsoleEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var hostAddress: String
    public var registeredMAC: Data?
    public var displayName: String?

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

    public var isPaired: Bool {
        pairedConsole != nil
    }

    public var statusLabel: String {
        switch state {
        case .ready:
            if let app = runningAppTitle, !app.isEmpty {
                return "En jeu • \(app)"
            }
            return "Allumée • Prête"
        case .standby:
            return "Mode repos"
        case .unknown:
            return isManual ? "Hôte manuel" : "Hors ligne"
        }
    }
}

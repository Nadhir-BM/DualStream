import AppKit
import UniformTypeIdentifiers

/// The settings in one file, to keep them or take them to another Mac. Never in it: consoles, pairing
/// keys, PSN account, tokens, networks.
struct SettingsBackup: Codable {
    static let formatName = "dualstream-settings"
    static let currentVersion = 1
    static let fileExtension = "dualstream"
    /// Far above a real file (a few hundred KB): a wrong file is refused before it is read.
    static let maximumSize = 10_000_000

    var format = Self.formatName
    var version = Self.currentVersion
    var date = Date()
    var settings: SettingsStore.StoredPreferences
    var savedConfigurations: [SavedConfiguration]

    enum Failure: Error, LocalizedError, Equatable {
        case notABackup, tooRecent
        var errorDescription: String? {
            switch self {
            case .notABackup: return L("Ce fichier n'est pas une sauvegarde de DualStream.")
            case .tooRecent: return L("Cette sauvegarde vient d'une version plus récente de DualStream. Mettez l'app à jour, puis réessayez.")
            }
        }
    }

    private struct Header: Decodable { let format: String; let version: Int }

    static func decode(_ data: Data) throws -> SettingsBackup {
        guard data.count <= maximumSize, let header = try? JSONDecoder().decode(Header.self, from: data),
              header.format == formatName else { throw Failure.notABackup }
        guard header.version <= currentVersion else { throw Failure.tooRecent }
        guard let backup = try? JSONDecoder().decode(SettingsBackup.self, from: data) else { throw Failure.notABackup }
        return backup
    }
}

extension SettingsStore {
    func backupData() throws -> Data {
        // A saved configuration is cleaned again: one made by an old version could hold more.
        let configurations = preferences.savedConfigurations.compactMap { saved -> SavedConfiguration? in
            guard let values = try? JSONDecoder().decode(StoredPreferences.self, from: saved.values),
                  let clean = try? JSONEncoder().encode(Self.scrubbed(values)) else { return nil }
            var copy = saved
            copy.values = clean
            return copy
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(SettingsBackup(settings: Self.scrubbed(preferences), savedConfigurations: configurations))
    }

    /// Takes the settings of a backup. Consoles and account stay; "Revenir à la configuration précédente" undoes it.
    func restoreBackup(_ data: Data, folderExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) throws {
        let backup = try SettingsBackup.decode(data)
        let mine = preferences
        applyConfigurationChange { p in
            Self.copySettings(Set(SettingsCategory.allCases), from: backup.settings, into: &p)
            // These two belong to the other Mac: a folder missing here would make every capture fail.
            if let path = p.screenshotFolderPath, !folderExists((path as NSString).expandingTildeInPath) {
                p.screenshotFolderPath = mine.screenshotFolderPath
            }
            p.microphoneDeviceUID = mine.microphoneDeviceUID
            // The file may have been edited by hand.
            p.audioVolume = min(max(p.audioVolume, 0), 1.5)
            p.rumbleIntensity = min(max(p.rumbleIntensity, 0), 1)
            p.upscalerSharpness = min(max(p.upscalerSharpness, 0), 1)
            p.upscalerDetail = min(max(p.upscalerDetail, 0), 1)
            for saved in backup.savedConfigurations {
                if let i = p.savedConfigurations.firstIndex(where: { $0.name == saved.name }) {
                    // The most recent of the two is kept.
                    if saved.date > p.savedConfigurations[i].date { p.savedConfigurations[i] = saved }
                } else {
                    p.savedConfigurations.append(saved)
                }
            }
        }
        flushPendingPersistence()
    }
}

/// The two windows of Réglages › Général. Each returns the message to show, nil when the user cancelled.
@MainActor
enum SettingsBackupPanels {
    static var fileType: UTType { UTType(filenameExtension: SettingsBackup.fileExtension, conformingTo: .json) ?? .json }

    static func save(_ store: SettingsStore) -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [fileType]
        panel.nameFieldStringValue = L("Réglages DualStream") + "." + SettingsBackup.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try store.backupData().write(to: url, options: .atomic)
            return L("Sauvegarde enregistrée.")
        } catch {
            return L("Sauvegarde impossible : %@", error.localizedDescription)
        }
    }

    static func open(_ store: SettingsStore) -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [fileType, .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= SettingsBackup.maximumSize else { throw SettingsBackup.Failure.notABackup }
            try store.restoreBackup(Data(contentsOf: url))
            return L("Réglages repris. « Revenir à la configuration précédente » annule ce changement.")
        } catch {
            return L("Impossible de reprendre la sauvegarde : %@", error.localizedDescription)
        }
    }
}

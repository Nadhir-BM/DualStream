import Foundation
import Combine
import DualStreamKit

/// Languages offered in the app. French is the source language: its strings are the keys
/// of `Localizable.strings`, and `en.lproj` holds the English translations.
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case french = "fr"
    case english = "en"

    public var id: String { rawValue }

    /// Each language is named in its own language, so it can be found whatever is displayed.
    public var label: String {
        switch self {
        case .system: return L("Langue du système")
        case .french: return "Français"
        case .english: return "English"
        }
    }

    /// The language actually used: `.system` follows macOS (French if the Mac is in French,
    /// English otherwise).
    public var resolvedCode: String {
        switch self {
        case .french: return "fr"
        case .english: return "en"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "fr"
            return preferred.hasPrefix("fr") ? "fr" : "en"
        }
    }
}

/// Holds the chosen language and switches the whole interface live, without a restart.
@MainActor
public final class LanguageManager: ObservableObject {
    public static let shared = LanguageManager()
    private static let defaultsKey = "DualStreamAppLanguage"

    @Published public var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            UserDefaults.standard.set(language.rawValue, forKey: Self.defaultsKey)
            // System menus (Quit, Edit…) follow AppleLanguages at the next launch.
            if language == .system {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
            }
            LocalizationTable.setLanguage(code: language.resolvedCode)
        }
    }

    public var locale: Locale { Locale(identifier: language.resolvedCode) }

    private init() {
        let stored = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppLanguage.system.rawValue
        language = AppLanguage(rawValue: stored) ?? .system
        LocalizationTable.setLanguage(code: language.resolvedCode)
    }
}

/// Lookup used by `L()`. Kept outside the main actor so models and background code can use it.
public enum LocalizationTable {
    nonisolated(unsafe) private static var bundle: Bundle?
    nonisolated(unsafe) public private(set) static var code: String = "fr"

    public static func setLanguage(code newCode: String) {
        code = newCode
        if newCode == "fr" {
            bundle = nil
        } else if let path = Bundle.main.path(forResource: newCode, ofType: "lproj") {
            bundle = Bundle(path: path)
        } else {
            bundle = nil
        }
        // Strings built inside DualStreamKit (console states, errors) go through the same table.
        DSLocalizer.translate = { LocalizationTable.lookup($0) }
    }

    public static func lookup(_ key: String) -> String {
        guard let bundle else { return key }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

/// Translates a French source string into the language chosen in DualStream.
public func L(_ key: String) -> String {
    LocalizationTable.lookup(key)
}

/// Translates a French format string (`%@`, `%d`…) and fills it in.
public func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: LocalizationTable.lookup(key), locale: Locale(identifier: LocalizationTable.code), arguments: args)
}

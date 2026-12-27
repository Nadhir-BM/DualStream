import AppIntents

/// Actions offered to the Raccourcis app, Spotlight and Siri (macOS 13+).
enum ConsoleChoice: String, AppEnum {
    case ps5, ps4, last

    static var typeDisplayRepresentation: TypeDisplayRepresentation { TypeDisplayRepresentation(name: "Console") }
    static var caseDisplayRepresentations: [ConsoleChoice: DisplayRepresentation] {
        [.ps5: "PS5", .ps4: "PS4", .last: "Dernière console"]
    }

    var request: ConsoleRequest {
        switch self {
        case .ps5: return .ps5
        case .ps4: return .ps4
        case .last: return .last
        }
    }
}

enum ShortcutFailure: Error, CustomLocalizedStringResourceConvertible {
    case noConsole, unreachable, busy, other(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noConsole: return "Aucune console de ce type n'est associée à DualStream."
        case .unreachable: return "Console introuvable sur ce réseau. Vérifiez qu'elle est allumée."
        case .busy: return "DualStream est déjà connecté à une console."
        case .other(let text): return "\(text)"
        }
    }
}

struct PlayConsoleIntent: AppIntent {
    static var title: LocalizedStringResource { "Lancer la console" }
    static var description: IntentDescription { IntentDescription("Allume la console si besoin et ouvre le jeu dans DualStream.") }
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Console", default: .last) var console: ConsoleChoice
    static var parameterSummary: some ParameterSummary { Summary("Lancer \(\.$console)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await ShortcutActions.play(console.request)
        return .result()
    }
}

/// The same without a question about the console: Siri understands short phrases only this way.
struct PlayPS5Intent: AppIntent {
    static var title: LocalizedStringResource { "Lancer la PS5" }
    static var description: IntentDescription { IntentDescription("Allume la PS5 si besoin et ouvre le jeu dans DualStream.") }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await ShortcutActions.play(.ps5)
        return .result()
    }
}

@MainActor
private enum ShortcutActions {
    static func play(_ request: ConsoleRequest) async throws {
        let app = SharedAppState.instance
        guard let card = await app.findConsole(request) else { throw ShortcutFailure.noConsole }
        app.playFromMenuBar(card)
    }

    static func standby(_ request: ConsoleRequest) async throws -> IntentDialog {
        let app = SharedAppState.instance
        guard let card = await app.findConsole(request) else { throw ShortcutFailure.noConsole }
        switch await app.putInStandby(card) {
        case .done: return "La console passe en veille."
        case .alreadyAsleep: return "La console est déjà en veille."
        case .unreachable: throw ShortcutFailure.unreachable
        case .busy: throw ShortcutFailure.busy
        case .failed(let text): throw ShortcutFailure.other(text)
        }
    }
}

struct StandbyConsoleIntent: AppIntent {
    static var title: LocalizedStringResource { "Mettre la console en veille" }
    static var description: IntentDescription {
        IntentDescription("Met la console en mode repos. Si vous n'êtes pas en train de jouer dans DualStream, l'app se connecte à la console pendant quelques secondes pour le faire.")
    }

    @Parameter(title: "Console", default: .last) var console: ConsoleChoice
    static var parameterSummary: some ParameterSummary { Summary("Mettre \(\.$console) en veille") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await ShortcutActions.standby(console.request))
    }
}

struct StandbyPS5Intent: AppIntent {
    static var title: LocalizedStringResource { "Éteindre la PS5" }
    static var description: IntentDescription {
        IntentDescription("Met la PS5 en mode repos. Si vous n'êtes pas en train de jouer dans DualStream, l'app se connecte à la PS5 pendant quelques secondes pour le faire.")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await ShortcutActions.standby(.ps5))
    }
}

/// Phrases known to Siri. Apple requires the app's name in each of them. Info.plist gives DualStream a second
/// name, "PS5" (INAlternativeAppNames): « Éteins la PS5 » is then a complete phrase.
struct DualStreamShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StandbyPS5Intent(), phrases: [
            "Éteins la \(.applicationName)",
            "Éteins ma \(.applicationName)",
            "Éteindre la \(.applicationName)",
            "Mets la \(.applicationName) en veille",
            "Mets ma \(.applicationName) en veille",
            "Turn off my \(.applicationName)",
            "Turn off the \(.applicationName)",
            "Put my \(.applicationName) to sleep"
        ], shortTitle: "Éteindre la PS5", systemImageName: "moon.zzz.fill")
        AppShortcut(intent: PlayPS5Intent(), phrases: [
            "Lance la \(.applicationName)",
            "Lance ma \(.applicationName)",
            "Allume la \(.applicationName)",
            "Allume ma \(.applicationName)",
            "Start my \(.applicationName)",
            "Turn on my \(.applicationName)"
        ], shortTitle: "Lancer la PS5", systemImageName: "gamecontroller.fill")
        AppShortcut(intent: StandbyConsoleIntent(), phrases: [
            "Éteins la \(\.$console) avec \(.applicationName)",
            "Éteins ma \(\.$console) avec \(.applicationName)",
            "Mets la \(\.$console) en veille avec \(.applicationName)",
            "Mets ma \(\.$console) en veille avec \(.applicationName)",
            "Put my \(\.$console) to sleep with \(.applicationName)"
        ], shortTitle: "Mettre la console en veille", systemImageName: "moon.zzz.fill")
        AppShortcut(intent: PlayConsoleIntent(), phrases: [
            "Lance ma \(\.$console) avec \(.applicationName)",
            "Lance la \(\.$console) avec \(.applicationName)",
            "Allume la \(\.$console) avec \(.applicationName)",
            "Start my \(\.$console) with \(.applicationName)"
        ], shortTitle: "Lancer la console", systemImageName: "gamecontroller.fill")
    }
}

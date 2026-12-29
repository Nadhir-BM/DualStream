import AppIntents
import AppKit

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

// MARK: - Terminal

/// `dualstream play ps5`: what the command understands.
enum TerminalCommand: Equatable {
    case play(ConsoleChoice), standby(ConsoleChoice), help

    /// First argument given by the installed command to the app's own program.
    static let flag = "--terminal"

    /// Nil: not understood.
    init?(_ words: [String]) {
        let words = words.map { $0.lowercased() }
        guard let verb = words.first else { self = .help; return }
        if ["help", "-h", "--help"].contains(verb) { self = .help; return }
        guard words.count <= 2, let console = words.count == 1 ? .last : ConsoleChoice(rawValue: words[1]) else { return nil }
        switch verb {
        case "play": self = .play(console)
        case "standby": self = .standby(console)
        default: return nil
        }
    }

    var words: [String] {
        switch self {
        case .play(let console): return ["play", console.rawValue]
        case .standby(let console): return ["standby", console.rawValue]
        case .help: return ["help"]
        }
    }

    static var usage: String {
        L("Commandes :") + "\n"
            + "  dualstream play [ps5|ps4|last]     " + L("allume la console et lance le jeu") + "\n"
            + "  dualstream standby [ps5|ps4|last]  " + L("met la console en mode repos") + "\n"
            + L("Sans nom de console, DualStream prend la dernière utilisée.")
    }
}

/// The command and the app talk through macOS: the command asks, the app answers "received", then the result.
/// macOS does not let a sandboxed app or a web page send such a message with its content.
enum TerminalLink {
    static func name(_ kind: String) -> Notification.Name { Notification.Name("\(Bundle.main.bundleIdentifier ?? "com.nadhir.dualstream").terminal.\(kind)") }

    @MainActor private static var known = Set<String>()

    /// In the app.
    @MainActor
    static func listen() {
        DistributedNotificationCenter.default().addObserver(forName: name("request"), object: nil, queue: .main) { note in
            guard let id = note.object as? String, let words = note.userInfo?["words"] as? [String], let command = TerminalCommand(words) else { return }
            MainActor.assumeIsolated {
                func answer(_ info: [String: String]) {
                    DistributedNotificationCenter.default().postNotificationName(name("answer"), object: id, userInfo: info, deliverImmediately: true)
                }
                answer(["state": "received"])
                // Asked again until it is answered: done once.
                guard known.insert(id).inserted else { return }
                Task {
                    let (ok, text) = await run(command)
                    answer(["state": "done", "ok": ok ? "yes" : "no", "text": text])
                }
            }
        }
    }

    @MainActor
    static func run(_ command: TerminalCommand) async -> (ok: Bool, text: String) {
        let app = SharedAppState.instance
        let none = L("Aucune console de ce type n'est associée à DualStream.")
        switch command {
        case .help: return (true, TerminalCommand.usage)
        case .play(let choice):
            guard !app.isStreaming, !app.isConnecting else { return (false, L("DualStream est déjà connecté à une console.")) }
            guard let card = await app.findConsole(choice.request) else { return (false, none) }
            app.playFromMenuBar(card)
            return (true, L("Connexion à %@…", card.title))
        case .standby(let choice):
            guard let card = await app.findConsole(choice.request) else { return (false, none) }
            switch await app.putInStandby(card) {
            case .done: return (true, L("La console passe en veille."))
            case .alreadyAsleep: return (true, L("La console est déjà en veille."))
            case .unreachable: return (false, L("Console introuvable sur ce réseau. Vérifiez qu'elle est allumée."))
            case .busy: return (false, L("DualStream est déjà connecté à une console."))
            case .failed(let text): return (false, text)
            }
        }
    }

    /// In the command: a second, short-lived copy of the program that never shows anything. Never returns.
    @MainActor
    static func runCommand(_ words: [String]) -> Never {
        func say(_ text: String, code: Int32) -> Never {
            (code == 0 ? FileHandle.standardOutput : .standardError).write(Data((text + "\n").utf8))
            exit(code)
        }
        guard let command = TerminalCommand(words) else { say(TerminalCommand.usage, code: 2) }
        if command == .help { say(TerminalCommand.usage, code: 0) }

        let id = UUID().uuidString, center = DistributedNotificationCenter.default()
        var isReceived = false
        center.addObserver(forName: name("answer"), object: id, queue: .main) { note in
            isReceived = true
            guard note.userInfo?["state"] as? String == "done" else { return }
            say(note.userInfo?["text"] as? String ?? "", code: note.userInfo?["ok"] as? String == "yes" ? 0 : 1)
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").contains { $0.processIdentifier != me && !$0.isTerminated }
        var isPlay = false
        if case .play = command { isPlay = true }
        if !isRunning || isPlay {
            let how = NSWorkspace.OpenConfiguration()
            how.activates = isPlay
            // Trials with their own settings.
            if let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"] { how.environment = ["DS_SETTINGS_DIR": folder] }
            // For the standby alone, no window.
            if !isPlay { how.arguments = [hiddenFlag] }
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how) { _, error in
                if let error { DispatchQueue.main.async { MainActor.assumeIsolated { say(error.localizedDescription, code: 1) } } }
            }
        }
        let start = Date()
        while Date().timeIntervalSince(start) < (isReceived ? 90 : 20) {
            if !isReceived { center.postNotificationName(name("request"), object: id, userInfo: ["words": command.words], deliverImmediately: true) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        }
        say(L("DualStream n'a pas répondu."), code: 1)
    }

    /// Opened by the command for something that needs no window.
    static let hiddenFlag = "--without-window"
}

/// Puts the `dualstream` command where Terminal looks for commands.
@MainActor
enum TerminalInstaller {
    static let path = "/usr/local/bin/dualstream"
    private static let mark = "# DualStream"

    static var isInstalled: Bool { (try? String(contentsOfFile: path, encoding: .utf8))?.contains(mark) == true }

    private static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func script(program: String) -> String { "#!/bin/sh\n\(mark)\nexec \(quoted(program)) \(TerminalCommand.flag) \"$@\"\n" }

    /// Nil when it worked, else what to show.
    static func install() -> String? {
        guard let program = Bundle.main.executablePath else { return nil }
        guard isInstalled || !FileManager.default.fileExists(atPath: path) else { return L("Une autre commande porte déjà le nom dualstream sur ce Mac.") }
        return administrator("/bin/mkdir -p /usr/local/bin && /bin/rm -f \(path) && /usr/bin/printf '%s' \(quoted(script(program: program))) > \(path) && /bin/chmod 755 \(path)",
                             prompt: L("DualStream veut installer la commande « dualstream » pour le Terminal."))
    }

    static func remove() -> String? {
        guard isInstalled else { return nil }
        return administrator("/bin/rm -f \(path)", prompt: L("DualStream veut retirer la commande « dualstream » du Terminal."))
    }

    private static func administrator(_ shell: String, prompt: String) -> String? {
        func escape(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") }
        var failure: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escape(shell))\" with administrator privileges with prompt \"\(escape(prompt))\"")?.executeAndReturnError(&failure)
        guard let failure else { return nil }
        if failure[NSAppleScript.errorNumber] as? Int == -128 { return L("Opération annulée.") }
        return failure[NSAppleScript.errorMessage] as? String ?? L("Impossible d'installer la commande.")
    }
}

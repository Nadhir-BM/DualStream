import Foundation
import DualStreamKit

/// Friends and chats of the PlayStation account. Off until the user turns it on and signs in
/// a second time. Only the sign-in token is saved (its own owner-only file); friends and messages stay
/// in memory and are never logged.
@MainActor
final class SocialStore: ObservableObject {
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var friends: [DSPSNFriend] = []
    @Published private(set) var chats: [DSPSNChat] = []
    @Published private(set) var messages: [DSPSNMessage] = []
    @Published private(set) var openChatID: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMessages = false
    /// Friends and chats fail separately: one can work without the other.
    @Published private(set) var friendsError: String?
    @Published private(set) var chatsError: String?
    @Published private(set) var messagesError: String?
    @Published private(set) var isSending = false
    @Published private(set) var sendError: String?
    @Published private(set) var myID = ""
    /// Game this account is playing now, on any console.
    @Published private(set) var myGame: DSPSNCurrentGame?
    /// The first answer about that game has come (or has been waited for long enough). Until then the home page
    /// does not show its consoles: they would change places a moment later.
    @Published private(set) var knowsMyGame = false
    /// Play time and trophies, by `RunningGame.key`.
    @Published private(set) var gameStats: [String: DSPSNGameStats] = [:]

    /// Friends already shown on the home page since the app opened: they arrive with an animation only once.
    var greetedFriends: Set<String> = []
    /// Consoles whose game card is on the home page now: a card opens by itself only when it is new.
    var shownGameCards: Set<String> = []

    /// Messages sent a moment ago, which PlayStation may not list yet.
    private var justSent: [(chatID: String, message: DSPSNMessage)] = []
    private var token: DSPSNSocialToken?
    private var renewal: Task<DSPSNSocialToken, Error>?
    private var profilesLoadedAt: Date?
    private var refreshedAt = Date.distantPast
    private var myGameReadAt = Date.distantPast
    private var isReadingMyGame = false
    private var statsLoadedAt: [String: Date] = [:]
    private let file: URL
    private let log: (String) -> Void

    init(directory: URL, log: @escaping (String) -> Void = { _ in }) {
        file = directory.appendingPathComponent("psn-social.json")
        self.log = log
        token = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(DSPSNSocialToken.self, from: $0) }
        isSignedIn = token != nil
    }

    /// Development only: a filled page without an account (snapshots).
    init(previewFriends: [DSPSNFriend], chats: [DSPSNChat], messages: [DSPSNMessage], openChatID: String?, myID: String,
         myGame: DSPSNCurrentGame? = nil, gameStats: [String: DSPSNGameStats] = [:], knowsMyGame: Bool = true) {
        self.knowsMyGame = knowsMyGame
        file = URL(fileURLWithPath: "/dev/null")
        log = { _ in }
        isSignedIn = true
        friends = previewFriends
        self.chats = chats
        self.messages = messages
        self.openChatID = openChatID
        self.myID = myID
        self.myGame = myGame
        self.gameStats = gameStats
    }

    // MARK: Account

    func signIn(code: String) async throws {
        let new = try await DSPSNSocialService.exchange(code: code)
        clear()
        store(new)
        log("Amis et chats PlayStation : compte connecté")
    }

    func signOut() {
        clear()
        try? FileManager.default.removeItem(at: file)
    }

    private func clear() {
        renewal?.cancel()
        renewal = nil
        token = nil
        isSignedIn = false
        friends = []
        greetedFriends = []
        watchedProfiles = [:]
        chats = []
        messages = []
        openChatID = nil
        myID = ""
        myGame = nil
        gameStats = [:]
        statsLoadedAt = [:]
        profilesLoadedAt = nil
        refreshedAt = .distantPast
        friendsError = nil
        chatsError = nil
        messagesError = nil
        sendError = nil
        justSent = []
    }

    private func store(_ new: DSPSNSocialToken) {
        token = new
        isSignedIn = true
        guard let data = try? JSONEncoder().encode(new) else { return }
        // Created owner-only from the start: the token never exists on disk with wider rights.
        let temporary = file.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, file.path) == 0 else {
            log("Amis et chats PlayStation : connexion non enregistrée sur le disque")
            return
        }
    }

    /// A valid access token. Parallel callers share one renewal (Sony replaces the refresh token).
    private func accessToken() async throws -> String {
        guard let current = token else { throw CancellationError() }
        guard current.isExpired else { return current.accessToken }
        if let renewal { return try await renewal.value.accessToken }
        let task = Task { try await DSPSNSocialService.refresh(current) }
        renewal = task
        defer { if renewal == task { renewal = nil } }
        let new = try await task.value
        guard token == current else { throw CancellationError() }
        store(new)
        return new.accessToken
    }

    // MARK: Reading

    /// Friends and chats. Names and avatars are asked again only every 10 minutes.
    func refresh() async {
        guard isSignedIn, !isRefreshing else { return }
        isRefreshing = true
        refreshedAt = Date()
        defer { isRefreshing = false }
        do {
            let access = try await accessToken()
            guard await loadMyID(access) else { return }
            await refreshFriends(access)
            await refreshChats(access)
        } catch is CancellationError {
        } catch {
            friendsError = error.localizedDescription
            chatsError = error.localizedDescription
        }
    }

    /// False when the account changed meanwhile.
    private func loadMyID(_ access: String) async -> Bool {
        guard myID.isEmpty else { return true }
        let id = try? await DSPSNSocialService.myAccountID(accessToken: access)
        guard token?.accessToken == access else { return false }
        if let id { myID = id }
        return true
    }

    func stopWaitingForMyGame() {
        if !knowsMyGame { knowsMyGame = true }
    }

    /// The account's current game. Apart from friends and chats, which take longer, so a change of game shows fast.
    func refreshMyGame() async {
        guard isSignedIn, token != nil, !isReadingMyGame else { return }
        isReadingMyGame = true
        defer {
            isReadingMyGame = false
            if !knowsMyGame { knowsMyGame = true }
        }
        guard let access = try? await accessToken(), await loadMyID(access), !myID.isEmpty else { return }
        do {
            let game = try await DSPSNSocialService.currentGame(accountID: myID, accessToken: access)
            guard token?.accessToken == access else { return }
            myGameReadAt = Date()
            if myGame != game {
                myGame = game
                log("Jeu en cours du compte PlayStation : \(game == nil ? "aucun" : "changé")")
            }
        } catch {
            guard token?.accessToken == access, !Self.isCancellation(error) else { return }
            // One failed read changes nothing; an old answer is not shown as the current game.
            if myGame != nil, Date().timeIntervalSince(myGameReadAt) > 180 { myGame = nil }
            log("Jeu en cours du compte PlayStation : \(error.localizedDescription)")
        }
    }

    /// Reads the figures of a game shown on the home page, at most every 5 minutes.
    func loadStats(for game: RunningGame) async {
        guard isSignedIn, statsLoadedAt[game.key].map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        do {
            let access = try await accessToken()
            let stats = try await DSPSNSocialService.gameStats(name: game.name, titleID: game.titleID,
                                                               language: LocalizationTable.code, accessToken: access)
            guard token?.accessToken == access, !Task.isCancelled else { return }
            statsLoadedAt[game.key] = Date()
            gameStats[game.key] = stats
        } catch {
            guard !Self.isCancellation(error) else { return }
            log("Statistiques de jeu PlayStation : \(error.localizedDescription)")
        }
    }

    enum LastGame { case game(DSPSNLastGame), none, unread }

    /// For the desktop widget. `unread`: nothing is known this time, what was shown stays.
    func lastGame() async -> LastGame {
        await refreshMyGame()
        do {
            let access = try await accessToken()
            let game = try await DSPSNSocialService.lastGame(current: myGame, accessToken: access)
            guard token?.accessToken == access else { return .unread }
            return game.map(LastGame.game) ?? .none
        } catch {
            if !Self.isCancellation(error) { log("Widget, dernier jeu : \(error.localizedDescription)") }
            return .unread
        }
    }

    /// For the desktop widgets; nil when it could not be read this time.
    func recentGames(_ limit: Int) async -> [DSPSNLastGame]? {
        await refreshMyGame()
        do {
            let access = try await accessToken()
            let games = try await DSPSNSocialService.recentGames(current: myGame, limit: limit, accessToken: access)
            return token?.accessToken == access ? games : nil
        } catch {
            if !Self.isCancellation(error) { log("Widget, jeux récents : \(error.localizedDescription)") }
            return nil
        }
    }

    func lastTrophies() async -> (game: String, stats: DSPSNGameStats)? {
        guard let game = await recentGames(1)?.first else { return nil }
        do {
            let access = try await accessToken()
            let stats = try await DSPSNSocialService.gameStats(name: game.name, titleID: game.titleID, language: LocalizationTable.code, accessToken: access)
            return token?.accessToken == access ? (game.name, stats) : nil
        } catch {
            if !Self.isCancellation(error) { log("Widget, trophées : \(error.localizedDescription)") }
            return nil
        }
    }

    /// The page refreshes friends by itself while it is open; this is for the widget when it is not.
    func refreshIfOld(_ seconds: TimeInterval) async {
        guard Date().timeIntervalSince(refreshedAt) > seconds else { return }
        await refresh()
    }

    private func refreshFriends(_ access: String) async {
        do {
            var list = friends
            if list.isEmpty || profilesLoadedAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                let ids = try await DSPSNSocialService.friendIDs(accessToken: access)
                list = try await DSPSNSocialService.profiles(ids: ids, accessToken: access)
                guard token?.accessToken == access else { return }
                profilesLoadedAt = Date()
                log("Amis PlayStation : \(list.count) sur \(ids.count) lus")
            }
            let updated = try await DSPSNSocialService.presences(of: list, accessToken: access)
            guard token?.accessToken == access else { return }
            friends = Self.sorted(updated)
            friendsError = nil
        } catch {
            guard token?.accessToken == access, !Self.isCancellation(error) else { return }
            friendsError = error.localizedDescription
            log("Amis PlayStation : \(error.localizedDescription)")
        }
    }

    private var watchedProfiles: [String: DSPSNFriend] = [:]

    /// What the friends chosen for alerts are doing now; nil when it could not be read.
    func presences(ofFriends ids: Set<String>) async -> [DSPSNFriend]? {
        guard isSignedIn, let access = try? await accessToken() else { return nil }
        for friend in friends where ids.contains(friend.id) { watchedProfiles[friend.id] = friend }
        let missing = ids.filter { watchedProfiles[$0] == nil }
        do {
            if !missing.isEmpty {
                for friend in try await DSPSNSocialService.profiles(ids: missing.sorted(), accessToken: access) { watchedProfiles[friend.id] = friend }
            }
            let list = try await DSPSNSocialService.presences(of: ids.compactMap { watchedProfiles[$0] }, accessToken: access)
            return token?.accessToken == access ? list : nil
        } catch {
            if !Self.isCancellation(error) { log("Alertes d'amis PlayStation : \(error.localizedDescription)") }
            return nil
        }
    }

    private func refreshChats(_ access: String) async {
        do {
            let list = try await DSPSNSocialService.chats(accessToken: access)
            guard token?.accessToken == access else { return }
            if chats.isEmpty { log("Chats PlayStation : \(list.count) lus") }
            let openBefore = chats.first { $0.id == openChatID }?.lastMessage?.id
            chats = list
            chatsError = nil
            if let open = list.first(where: { $0.id == openChatID }), open.lastMessage?.id != openBefore {
                await loadMessages(of: open)
            }
        } catch {
            guard token?.accessToken == access, !Self.isCancellation(error) else { return }
            chatsError = error.localizedDescription
            log("Chats PlayStation : \(error.localizedDescription)")
        }
    }

    func open(_ chat: DSPSNChat) async {
        // Choosing the same chat again retries after a failure.
        guard openChatID != chat.id || messagesError != nil else { return }
        openChatID = chat.id
        sendError = nil
        messages = []
        messagesError = nil
        await loadMessages(of: chat)
    }

    func directChat(with friendID: String) -> DSPSNChat? {
        chats.first { c in c.isDirect(myID: myID) && c.members.contains { $0.id == friendID } }
    }

    /// Back to the list.
    func closeChat() {
        openChatID = nil
        messages = []
        messagesError = nil
        isLoadingMessages = false
    }

    /// Opens the one-to-one chat with a friend. False when there is none.
    func openDirectChat(with friendID: String) -> Bool {
        guard let chat = directChat(with: friendID) else { closeChat(); return false }
        Task { await open(chat) }
        return true
    }

    private func loadMessages(of chat: DSPSNChat) async {
        isLoadingMessages = true
        do {
            let list = try await DSPSNSocialService.messages(in: chat, accessToken: try await accessToken())
            // Another chat was opened meanwhile: its own load owns the page.
            guard openChatID == chat.id else { return }
            let merged = Self.merged(list, sent: justSent.filter { $0.chatID == chat.id }.map(\.message))
            if messages != merged { messages = merged }
            messagesError = nil
        } catch {
            guard openChatID == chat.id else { return }
            if !Self.isCancellation(error) { messagesError = error.localizedDescription }
        }
        isLoadingMessages = false
    }

    /// New messages of the open chat, while it is on screen.
    func reloadOpenChat() async {
        guard let chat = chats.first(where: { $0.id == openChatID }), !isLoadingMessages, token != nil else { return }
        await loadMessages(of: chat)
    }

    nonisolated static func merged(_ list: [DSPSNMessage], sent: [DSPSNMessage], now: Date = Date()) -> [DSPSNMessage] {
        let known = Set(list.map(\.id))
        let waiting = sent.filter { !known.contains($0.id) && now.timeIntervalSince($0.date) < 120 }
        return waiting.isEmpty ? list : (list + waiting).sorted { $0.date < $1.date }
    }

    /// True once PlayStation has accepted the message. Never sent again by itself.
    func send(_ text: String, to chat: DSPSNChat) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return false }
        isSending = true
        sendError = nil
        defer { isSending = false }
        do {
            let access = try await accessToken()
            let sent = try await DSPSNSocialService.send(text, to: chat, accessToken: access)
            guard token?.accessToken == access else { return true }
            // Without an identifier from PlayStation the message could show twice: the next reading brings it.
            if let id = sent.id {
                let message = DSPSNMessage(id: id, kind: .text, body: text, date: sent.date, senderID: myID, senderName: "")
                justSent = justSent.filter { Date().timeIntervalSince($0.message.date) < 120 } + [(chat.id, message)]
                if openChatID == chat.id { messages = Self.merged(messages, sent: [message]) }
            } else if openChatID == chat.id {
                await loadMessages(of: chat)
            }
            log("Chats PlayStation : message envoyé")
            return true
        } catch {
            guard !Self.isCancellation(error) else { return false }
            log("Chats PlayStation : envoi impossible, \(error.localizedDescription)")
            if openChatID == chat.id {
                let unsure = [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
                sendError = unsure ? L("PlayStation n'a pas confirmé l'envoi. Vérifiez le chat avant de renvoyer.") : L("Message non envoyé : %@", error.localizedDescription)
            }
            return false
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// In a game first, then online, then by name.
    nonisolated static func sorted(_ friends: [DSPSNFriend]) -> [DSPSNFriend] {
        func rank(_ f: DSPSNFriend) -> Int { f.isOnline ? (f.game != nil ? 0 : 1) : 2 }
        return friends.sorted {
            rank($0) != rank($1) ? rank($0) < rank($1)
                : $0.onlineID.localizedCaseInsensitiveCompare($1.onlineID) == .orderedAscending
        }
    }
}

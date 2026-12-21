import Foundation
import DualStreamKit

/// Friends and chats of the PlayStation account, read-only. Off until the user turns it on and signs in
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
    @Published private(set) var myID = ""

    private var token: DSPSNSocialToken?
    private var renewal: Task<DSPSNSocialToken, Error>?
    private var profilesLoadedAt: Date?
    private let file: URL
    private let log: (String) -> Void

    init(directory: URL, log: @escaping (String) -> Void = { _ in }) {
        file = directory.appendingPathComponent("psn-social.json")
        self.log = log
        token = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(DSPSNSocialToken.self, from: $0) }
        isSignedIn = token != nil
    }

    /// Development only: a filled page without an account (snapshots).
    init(previewFriends: [DSPSNFriend], chats: [DSPSNChat], messages: [DSPSNMessage], openChatID: String?, myID: String) {
        file = URL(fileURLWithPath: "/dev/null")
        log = { _ in }
        isSignedIn = true
        friends = previewFriends
        self.chats = chats
        self.messages = messages
        self.openChatID = openChatID
        self.myID = myID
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
        chats = []
        messages = []
        openChatID = nil
        myID = ""
        profilesLoadedAt = nil
        friendsError = nil
        chatsError = nil
        messagesError = nil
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
        defer { isRefreshing = false }
        do {
            let access = try await accessToken()
            if myID.isEmpty {
                let id = try? await DSPSNSocialService.myAccountID(accessToken: access)
                guard token?.accessToken == access else { return }
                myID = id ?? ""
            }
            await refreshFriends(access)
            await refreshChats(access)
        } catch is CancellationError {
        } catch {
            friendsError = error.localizedDescription
            chatsError = error.localizedDescription
        }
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
            messages = list
            messagesError = nil
        } catch {
            guard openChatID == chat.id else { return }
            if !Self.isCancellation(error) { messagesError = error.localizedDescription }
        }
        isLoadingMessages = false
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

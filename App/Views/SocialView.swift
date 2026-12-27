import SwiftUI
import ImageIO
import DualStreamKit

/// Side panel: friends and chats of the PlayStation account.
struct SocialView: View {
    @ObservedObject var social: SocialStore
    @ObservedObject private var languageManager = LanguageManager.shared
    @Binding var showsFriends: Bool
    /// Friends whose games are announced, and the bell that changes it.
    var watchedFriends: Set<String> = []
    var onWatchFriend: (String) -> Void = { _ in }
    var onClose: () -> Void = {}
    @State private var showsSignIn = false
    /// Text being written, by chat.
    @State private var drafts: [String: String] = [:]

    static let width: CGFloat = 380
    /// Eight chats, then the list scrolls: 51 for the top bar, 54 a row, 14 around the list.
    static let height: CGFloat = 51 + 8 * 54 + 14
    private static let background = Color(red: 0.075, green: 0.08, blue: 0.12)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var slide: Animation? { reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9) }

    /// Chats and friends side by side; a conversation slides over them. Both lists stay alive, so
    /// they keep their scroll position.
    private var pages: some View {
        let covered = openChat != nil
        return ZStack {
            HStack(spacing: 0) {
                chatList.frame(width: Self.width).allowsHitTesting(!showsFriends && !covered).accessibilityHidden(showsFriends || covered)
                friendList.frame(width: Self.width).allowsHitTesting(showsFriends && !covered).accessibilityHidden(!showsFriends || covered)
            }
            .frame(width: Self.width, alignment: .leading)
            .offset(x: (showsFriends ? -Self.width : 0) - (covered ? Self.width * 0.25 : 0))
            .opacity(covered ? 0.3 : 1)
            if let chat = openChat {
                conversation(chat)
                    .frame(width: Self.width)
                    .background(Self.background)
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .frame(maxHeight: .infinity)
        .clipped()
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if social.isSignedIn { pages } else { invitation }
        }
        .frame(width: Self.width)
        .frame(maxHeight: Self.height)
        .animation(slide, value: social.openChatID)
        .animation(slide, value: showsFriends)
        .background(Self.background, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.5), radius: 24, x: -6)
        .sheet(isPresented: $showsSignIn) { SocialSignInSheet(social: social) }
    }

    private var openChat: DSPSNChat? { social.chats.first { $0.id == social.openChatID } }

    private var topBar: some View {
        HStack(spacing: 10) {
            if !social.isSignedIn {
                Text("Chat").font(.headline)
                Spacer()
            } else if let chat = openChat {
                Button { social.closeChat() } label: { Image(systemName: "chevron.left").frame(width: 24, height: 28).contentShape(Rectangle()) }
                    .accessibilityLabel(L("Retour"))
                Text(chat.title(myID: social.myID)).font(.headline).lineLimit(1)
                Spacer()
            } else {
                Picker("Section", selection: $showsFriends) {
                    Text("Chats").tag(false)
                    Text("Amis").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if social.isRefreshing { ProgressView().controlSize(.small) }
                Menu {
                    Button("Actualiser") { Task { await social.refresh() } }
                    Divider()
                    Button("Se déconnecter des chats") { social.signOut() }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24)
                    .accessibilityLabel(L("Plus d'actions"))
            }
            Button(action: onClose) { Image(systemName: "xmark").frame(width: 24, height: 28).contentShape(Rectangle()) }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("Fermer"))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    private var invitation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Amis et chats PlayStation").font(.title2.weight(.bold))
            Text("Voyez quels amis sont connectés et à quoi ils jouent, lisez vos chats et répondez-y. Cet accès n'est pas officiel : Sony peut le couper à tout moment.")
            Text("Le jeu à distance continue de marcher sans cette connexion.").foregroundStyle(.secondary)
            Button("Se connecter aux chats") { showsSignIn = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 460, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: Friends

    private var friendList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if let error = social.friendsError { errorRow(error) }
                let online = social.friends.filter(\.isOnline), offline = social.friends.filter { !$0.isOnline }
                if social.friends.isEmpty, social.friendsError == nil {
                    emptyRow(social.isRefreshing ? L("Chargement des amis…") : L("Aucun ami sur ce compte."))
                }
                if !online.isEmpty { header(L("En ligne (%d)", online.count)) }
                ForEach(online) { friendButton($0) }
                if !offline.isEmpty { header(L("Hors ligne (%d)", offline.count)) }
                ForEach(offline) { friendButton($0) }
            }
            .padding(12)
        }
    }

    private func friendRow(_ f: DSPSNFriend) -> some View {
        HStack(spacing: 11) {
            SocialAvatar(name: f.onlineID, url: f.avatarURL, isOnline: f.isOnline)
            VStack(alignment: .leading, spacing: 1) {
                Text(f.onlineID).font(.body.weight(.semibold))
                Text(status(f)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// Clickable when a chat with this friend exists.
    private func friendButton(_ f: DSPSNFriend) -> some View {
        HStack(spacing: 0) {
            if let chat = social.directChat(with: f.id) {
                Button { Task { await social.open(chat) } } label: { friendRow(f) }.buttonStyle(SocialRowStyle()).help(L("Ouvrir le chat"))
            } else {
                friendRow(f)
            }
            FriendAlertButton(isOn: watchedFriends.contains(f.id)) { onWatchFriend(f.id) }
        }
    }

    private func status(_ f: DSPSNFriend) -> String {
        if let game = f.game { return L("Joue à %@", game) }
        if f.isOnline { return L("En ligne") }
        guard let last = f.lastOnline else { return L("Hors ligne") }
        return L("Vu %@", last.formatted(.relative(presentation: .named).locale(languageManager.locale)))
    }

    // MARK: Chats

    private var chatList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if let error = social.chatsError { errorRow(error) }
                if social.chats.isEmpty, social.chatsError == nil {
                    emptyRow(social.isRefreshing ? L("Chargement des chats…") : L("Aucun chat sur ce compte."))
                }
                ForEach(social.chats) { chatRow($0) }
            }
            .padding(8)
        }
    }

    private func chatRow(_ chat: DSPSNChat) -> some View {
        let friend = friend(of: chat)
        return Button { Task { await social.open(chat) } } label: {
            HStack(spacing: 10) {
                SocialAvatar(name: chat.title(myID: social.myID), url: friend?.avatarURL, isOnline: friend?.isOnline ?? false)
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text(chat.title(myID: social.myID)).font(.body.weight(chat.hasUnread ? .bold : .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        if chat.modified > .distantPast {
                            Text(shortDate(chat.modified)).font(.caption).opacity(0.7)
                        }
                    }
                    HStack {
                        Text(chat.lastMessage.map(text) ?? "").font(.caption).opacity(0.8).lineLimit(1)
                        Spacer(minLength: 4)
                        if chat.hasUnread {
                            Circle().fill(Color.appAccent).frame(width: 8, height: 8)
                                .accessibilityLabel(L("Non lu"))
                        }
                    }
                }
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(SocialRowStyle())
    }

    private func conversation(_ chat: DSPSNChat) -> some View {
        VStack(spacing: 0) {
            if let error = social.messagesError { errorRow(error).padding(12) }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 6) {
                        if social.isLoadingMessages && social.messages.isEmpty { ProgressView().padding() }
                        ForEach(social.messages) { bubble($0, showsName: !chat.isDirect(myID: social.myID)).id($0.id) }
                    }
                    .padding(14)
                    .opacity(social.messages.isEmpty && !social.isLoadingMessages ? 0 : 1)
                    .animation(.easeOut(duration: 0.2), value: social.messages.isEmpty)
                }
                .onAppear { proxy.scrollTo(social.messages.last?.id, anchor: .bottom) }
                .onValueChange(of: social.messages.last?.id) { id in proxy.scrollTo(id, anchor: .bottom) }
            }
            Divider()
            composer(chat)
        }
        .task(id: chat.id) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                await social.reloadOpenChat()
            }
        }
    }

    private func composer(_ chat: DSPSNChat) -> some View {
        let draft = Binding(get: { drafts[chat.id] ?? "" }, set: { drafts[chat.id] = $0 })
        let isEmpty = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            if let error = social.sendError { Text(verbatim: error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Votre message", text: draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 15))
                    .onSubmit { send(to: chat) }
                Button { send(to: chat) } label: {
                    Group { if social.isSending { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 24)) } }
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.appAccent))
                .disabled(isEmpty || social.isSending)
                .help(L("Envoyer"))
                .accessibilityLabel(L("Envoyer"))
            }
        }
        .padding(10)
    }

    private func send(to chat: DSPSNChat) {
        let text = drafts[chat.id] ?? ""
        Task {
            // Kept when it fails, or when something else was written meanwhile.
            if await social.send(text, to: chat), drafts[chat.id] == text { drafts[chat.id] = nil }
        }
    }

    private func bubble(_ m: DSPSNMessage, showsName: Bool) -> some View {
        let mine = !social.myID.isEmpty && m.senderID == social.myID
        return HStack {
            if mine { Spacer(minLength: 44) }
            VStack(alignment: .leading, spacing: 2) {
                if showsName && !mine { Text(m.senderName).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                Text(verbatim: text(m)).textSelection(.enabled).italic(m.kind != .text && m.body.isEmpty)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 12)
            .foregroundStyle(mine ? Color.white : Color.primary)
            .background(mine ? AnyShapeStyle(Color.appAccent) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 15))
            .help(m.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(languageManager.locale)))
            if !mine { Spacer(minLength: 44) }
        }
    }

    // MARK: Pieces

    private func text(_ m: DSPSNMessage) -> String {
        switch m.kind {
        case .image: return L("Photo")
        case .video: return L("Vidéo")
        case .audio: return L("Message vocal")
        case .sticker: return L("Autocollant")
        case .text, .other: return m.body.isEmpty ? L("Message non pris en charge") : m.body
        }
    }

    private func friend(of chat: DSPSNChat) -> DSPSNFriend? {
        guard chat.isDirect(myID: social.myID), let other = chat.members.first(where: { $0.id != social.myID }) else { return nil }
        return social.friends.first { $0.id == other.id }
    }

    private func shortDate(_ date: Date) -> String {
        let day = Date.FormatStyle.dateTime.day(.twoDigits).month(.twoDigits)
        let style: Date.FormatStyle = Calendar.current.isDateInToday(date) ? .dateTime.hour().minute()
            : (Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? day : day.year(.twoDigits))
        return date.formatted(style.locale(languageManager.locale))
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.headline).padding(.top, 10).padding(.bottom, 4).padding(.horizontal, 8)
    }

    private func errorRow(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
    }

    private func emptyRow(_ message: String) -> some View {
        Text(message).foregroundStyle(.secondary).padding(8)
    }
}

/// A row lights up under the pointer and when pressed.
struct SocialRowStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.white.opacity(configuration.isPressed ? 0.14 : (hovered ? 0.07 : 0)), in: RoundedRectangle(cornerRadius: 10))
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.15), value: hovered)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Round avatar with the friend's initials until the picture arrives.
struct SocialAvatar: View {
    let name: String
    var url: URL?
    var isOnline = false
    var size: CGFloat = 36
    /// The picture fades in over the initials instead of replacing them at once.
    var fadesIn = false

    /// Same colour for the same name, on every launch.
    static func color(for name: String, brightness: Double = 0.6) -> Color {
        Color(hue: Double(name.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 } % 360) / 360, saturation: 0.45, brightness: brightness)
    }

    var body: some View {
        RemoteImage(url: url, fade: fadesIn ? 0.25 : nil) {
            ZStack {
                Self.color(for: name)
                Text(name.prefix(2).uppercased()).font(.system(size: size * 0.31, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if isOnline {
                Circle().fill(.green).frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A picture from the network, kept in memory once loaded: a page shown again has it from its first frame,
/// where `AsyncImage` starts over from the placeholder every time.
struct RemoteImage<Placeholder: View>: View {
    let url: URL?
    /// Seconds to fade in when it had to be loaded; nil = at once.
    var fade: Double?
    @ViewBuilder var placeholder: Placeholder
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        ZStack {
            if let url, let image = loaded?.url == url ? loaded?.image : RemoteImageMemory.image(for: url) {
                Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
            } else {
                placeholder
            }
        }
        .task(id: url) {
            guard let url, loaded?.url != url else { return }
            if let known = RemoteImageMemory.image(for: url) { loaded = (url, known); return }
            guard let image = await RemoteImageMemory.load(url), !Task.isCancelled else { return }
            withAnimation(fade.map { .easeOut(duration: $0) }) { loaded = (url, image) }
        }
    }
}

/// Pictures already loaded since the app opened. The system empties it when memory runs short.
@MainActor
enum RemoteImageMemory {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    static func image(for url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    static func load(_ url: URL) async -> NSImage? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true,
              let image = NSImage(data: data), image.isValid else { return nil }
        let ready = await Task.detached(priority: .userInitiated) { decoded(data) }.value.map { NSImage(cgImage: $0, size: image.size) } ?? image
        cache.setObject(ready, forKey: url as NSURL)
        return ready
    }

    /// The same pixels, unpacked here instead of on the main thread at the first drawing (a late frame for a
    /// 1024-pixel cover). nil for the files AppKit reads in its own way (several images, rotated or unusual
    /// colours): those are used as they are.
    nonisolated static func decoded(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard (properties?[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let packed = CGImageSourceCreateImageAtIndex(source, 0, nil), packed.bitsPerComponent == 8,
              let space = packed.colorSpace, space.model == .rgb else { return nil }
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(packed.alphaInfo)
        // The layout the screen uses: nothing is left to convert.
        guard let context = CGContext(data: nil, width: packed.width, height: packed.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipFirst : .premultipliedFirst).rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(packed, in: CGRect(x: 0, y: 0, width: packed.width, height: packed.height))
        return context.makeImage()
    }
}

/// Sony's own sign-in page, for the friends and chats access.
struct SocialSignInSheet: View {
    @ObservedObject var social: SocialStore
    @Environment(\.dismiss) private var dismiss
    @State private var isExchanging = false
    @State private var errorMessage: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connexion aux amis et chats PlayStation").font(.title3.weight(.semibold))
            if isExchanging {
                ProgressView().frame(maxWidth: .infinity, minHeight: 520)
            } else if let errorMessage {
                VStack(spacing: 14) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Button("Réessayer") { self.errorMessage = nil; attempt += 1 }
                }
                .frame(maxWidth: .infinity, minHeight: 520)
            } else {
                PSNLoginWebView(service: .social) { code in
                    isExchanging = true
                    Task {
                        do {
                            try await social.signIn(code: code)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        isExchanging = false
                    }
                } onRefused: {
                    errorMessage = L("Sony a refusé cette connexion.")
                }
                .id(attempt)
                .frame(height: 520)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Text("Votre mot de passe est saisi sur la page de Sony : DualStream ne le voit pas.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Fermer") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}

/// Bell: tells when this friend starts a game.
struct FriendAlertButton: View {
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isOn ? "bell.fill" : "bell")
                .foregroundStyle(isOn ? AnyShapeStyle(Color.appAccent) : AnyShapeStyle(.tertiary))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOn ? L("Ne plus me prévenir") : L("Me prévenir quand cet ami lance un jeu"))
        .accessibilityLabel(isOn ? L("Ne plus me prévenir") : L("Me prévenir quand cet ami lance un jeu"))
    }
}

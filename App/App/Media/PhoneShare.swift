import CoreImage.CIFilterBuiltins
import DualStreamKit
import DualStreamCrypto
import Network
import os
import SwiftUI
import UniformTypeIdentifiers

/// Gives a few captures to a phone on the same network: a very small web server, open only while its window is, at an
/// address nobody can guess. Nothing goes through the Internet.
final class PhoneServer: @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case ready(port: UInt16), failed
        /// The phone has opened the page.
        case opened
        /// Share of the file already sent, 0...1.
        case progress(file: Int, Double)
    }

    /// What the page says, already in the player's language.
    struct Texts: Sendable {
        struct Card: Sendable, Equatable { var title, detail: String }
        var save, sending, sent, hintVideo, hintPhoto, language: String
        var cards: [Card] = []
        /// Colour of the app, and its icon (PNG in base 64).
        var accent = "#a75bb0", icon = ""
    }

    let files: [URL]
    /// 128 random bits.
    let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    private let texts: Texts
    private let onEvent: @Sendable (Event) -> Void
    private let queue = DispatchQueue(label: "com.nadhir.dualstream.phone", qos: .userInitiated)
    // On `queue`.
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// Share of each file sent by its button, shown on it.
    private lazy var sent = [Double](repeating: 0, count: files.count)

    init(files: [URL], texts: Texts, onEvent: @escaping @Sendable (Event) -> Void) {
        (self.files, self.texts, self.onEvent) = (files, texts, onEvent)
    }

    func start() {
        queue.async { [self] in
            let options = NWParameters.tcp
            // Only the home network: a Mac can have an IPv6 address the whole Internet can reach.
            (options.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
            guard let listener = try? NWListener(using: options) else { return onEvent(.failed) }
            self.listener = listener
            listener.newConnectionLimit = NWListener.InfiniteConnectionLimit
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready: if let port = listener?.port?.rawValue { self?.onEvent(.ready(port: port)) }
                case .failed: self?.onEvent(.failed)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            connections.values.forEach { $0.cancel() }
            connections = [:]
        }
    }

    // MARK: Requests

    private func accept(_ connection: NWConnection) {
        guard listener != nil, connections.count < 24 else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil; connection?.stateUpdateHandler = nil
            default: break
            }
        }
        connection.start(queue: queue)
        let request = OSAllocatedUnfairLock(initialState: false)
        queue.asyncAfter(deadline: .now() + 15) { [weak connection] in if !request.withLock({ $0 }) { connection?.cancel() } }
        receive(connection, Data()) { request.withLock { $0 = true } }
    }

    private func receive(_ connection: NWConnection, _ before: Data, whenRead: @escaping @Sendable () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, isOver, error in
            guard let self else { return connection.cancel() }
            let all = before + (data ?? Data())
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                whenRead()
                self.answer(connection, Request(String(decoding: all[..<end.lowerBound], as: UTF8.self)))
            } else if error != nil || isOver || all.count > 16_384 {
                connection.cancel()
            } else {
                self.receive(connection, all, whenRead: whenRead)
            }
        }
    }

    struct Request: Equatable {
        var method = "", path = "", query = "", range: String?

        init(_ text: String) {
            let lines = text.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
            guard first.count == 3 else { return }
            method = String(first[0])
            let target = first[1].split(separator: "?", maxSplits: 1)
            path = target.first.map(String.init) ?? ""
            query = target.count > 1 ? String(target[1]) : ""
            range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }.map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Part asked for: `bytes=0-1`, `bytes=100-`, `bytes=-100`. Nil: nothing of the kind, the whole file. Empty: outside of it.
    static func part(_ header: String?, size: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let ends = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty { return Int(ends[1]).map { max(0, size - max(0, $0))..<size } }
        guard let from = Int(ends[0]), from >= 0, ends[1].isEmpty || Int(ends[1]) != nil else { return nil }
        let to = min(size, (Int(ends[1]) ?? size - 1).addingReportingOverflow(1).partialValue)
        return from < size && to > from ? from..<to : 0..<0
    }

    private func answer(_ connection: NWConnection, _ request: Request) {
        let steps = request.path.split(separator: "/")
        guard request.method == "GET" || request.method == "HEAD" else { return send(connection, "405 Method Not Allowed") }
        guard steps.first.map(String.init) == token else { return send(connection, "404 Not Found") }
        if steps.count == 1 {
            if request.method == "GET" { onEvent(.opened) }
            return send(connection, "200 OK", ["Content-Type": "text/html; charset=utf-8"], request.method == "GET" ? Data(page.utf8) : Data(), size: page.utf8.count)
        }
        if steps.count == 2, steps[1] == "state" {
            return send(connection, "200 OK", ["Content-Type": "application/json"], (try? JSONEncoder().encode(sent)) ?? Data())
        }
        guard steps.count == 2, let i = Int(steps[1]), files.indices.contains(i), let file = try? FileHandle(forReadingFrom: files[i]),
              let size = (try? file.seekToEnd()).map(Int.init) else { return send(connection, "404 Not Found") }
        let url = files[i], part = Self.part(request.range, size: size)
        if part?.isEmpty == true { return send(connection, "416 Range Not Satisfiable", ["Content-Range": "bytes */\(size)"]) }
        let wanted = part ?? 0..<size, saves = request.query == "save"
        var headers = ["Content-Type": UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream", "Accept-Ranges": "bytes"]
        if part != nil { headers["Content-Range"] = "bytes \(wanted.lowerBound)-\(wanted.upperBound - 1)/\(size)" }
        if saves {
            let name = url.lastPathComponent, plain = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7f}")).union(CharacterSet(charactersIn: "-_."))
            headers["Content-Disposition"] = "attachment; filename=\"DualStream.\(url.pathExtension)\"; filename*=UTF-8''\(name.addingPercentEncoding(withAllowedCharacters: plain) ?? "")"
        }
        send(connection, part == nil ? "200 OK" : "206 Partial Content", headers, size: wanted.count, isLast: request.method == "HEAD")
        guard request.method == "GET" else { return }
        try? file.seek(toOffset: UInt64(wanted.lowerBound))
        if saves { sent[i] = 0 }
        stream(connection, file, wanted.lowerBound, wanted.upperBound, size, file: saves ? i : nil)
    }

    /// One piece after the other: a video of several gigabytes never fills the memory.
    private func stream(_ connection: NWConnection, _ handle: FileHandle, _ at: Int, _ end: Int, _ size: Int, file: Int?) {
        guard at < end else { return connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() }) }
        guard let data = try? handle.read(upToCount: min(524_288, end - at)), !data.isEmpty else { return connection.cancel() }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return connection.cancel() }
            if let file {
                self.sent[file] = Double(at + data.count) / Double(size)
                self.onEvent(.progress(file: file, self.sent[file]))
            }
            self.stream(connection, handle, at + data.count, end, size, file: file)
        })
    }

    private func send(_ connection: NWConnection, _ status: String, _ more: [String: String] = [:], _ body: Data = Data(), size: Int? = nil, isLast: Bool = true) {
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(size ?? body.count)\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
        for (name, value) in more { head += "\(name): \(value)\r\n" }
        let data = Data((head + "\r\n").utf8) + body
        guard isLast else { return connection.send(content: data, completion: .contentProcessed { if $0 != nil { connection.cancel() } }) }
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: Page

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// One card per capture. The button is a plain download link: it still works if the script does not.
    private var page: String {
        let blocks = files.indices.map { i -> String in
            let isVideo = UTType(filenameExtension: files[i].pathExtension)?.conforms(to: .movie) == true, link = "/\(token)/\(i)"
            let size = (try? files[i].resourceValues(forKeys: [.fileSizeKey]).fileSize).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            let card = texts.cards.indices.contains(i) ? texts.cards[i] : Texts.Card(title: files[i].lastPathComponent, detail: "")
            let detail = [card.detail, size].filter { !$0.isEmpty }.joined(separator: " · ")
            return "<section>" + (isVideo ? "<video src=\"\(link)#t=0.1\" controls playsinline preload=\"metadata\"></video>" : "<img src=\"\(link)\" alt=\"\">")
                + "<div><h2>\(Self.escaped(card.title))</h2><p>\(Self.escaped(detail))</p><a href=\"\(link)?save\" download data-i=\"\(i)\"><i></i><span>\(Self.escaped(texts.save))</span></a>"
                + "<p class=\"tip\">\(Self.escaped(isVideo ? texts.hintVideo : texts.hintPhoto))</p></div></section>"
        }
        let words = (try? JSONEncoder().encode([texts.save, texts.sending, texts.sent])).map { String(decoding: $0, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c") } ?? "[]"
        return """
        <!doctype html><html lang="\(texts.language)"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><meta name="robots" content="noindex"><meta name="theme-color" content="#0d1019"><title>DualStream</title>
        <style>:root{--a:\(texts.accent)}*{box-sizing:border-box}body{margin:0;background:#0d1019;color:#fff;font:17px/1.4 -apple-system,system-ui,sans-serif;padding:max(18px,env(safe-area-inset-top)) 16px calc(32px + env(safe-area-inset-bottom));-webkit-text-size-adjust:100%}
        main{max-width:520px;margin:auto}header{display:flex;align-items:center;gap:10px;font-weight:600;margin:0 4px 18px}header img{width:32px;height:32px}
        section{background:#1b1e2a;border-radius:24px;overflow:hidden;margin-bottom:20px;animation:in .45s cubic-bezier(.2,.8,.2,1) both}section>video,section>img{width:100%;max-height:62vh;object-fit:contain;display:block;background:#000}section>div{padding:18px}
        h2{font-size:21px;margin:0;letter-spacing:-.01em}p{margin:3px 0 0;color:#a6abb8;font-size:15px}
        a{position:relative;overflow:hidden;display:block;margin-top:16px;padding:16px;border-radius:99px;background:#fff;color:#000;text-align:center;text-decoration:none;font-weight:600;transition:transform .15s;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;user-select:none}a:active{transform:scale(.97)}
        a i{position:absolute;inset:0;background:color-mix(in srgb,var(--a) 55%,#fff);transform:scaleX(0);transform-origin:left;transition:transform .35s ease-out,background-color .35s}a span{position:relative}a.ok i{background:#6fdc7c;transform:none}
        .tip{max-height:0;opacity:0;overflow:hidden;margin:0;transition:max-height .4s,opacity .4s,margin .4s}.tip.on{max-height:160px;opacity:1;margin-top:14px}
        @keyframes in{from{opacity:0;transform:translateY(14px)}}@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}</style>
        <main><header>\(texts.icon.isEmpty ? "" : "<img src=\"data:image/png;base64,\(texts.icon)\" alt=\"\">")DualStream</header>\(blocks.joined())</main>
        <script>
        const words=\(words),apple=/iPhone|iPad|iPod/.test(navigator.userAgent)||(/Macintosh/.test(navigator.userAgent)&&navigator.maxTouchPoints>1);
        document.querySelectorAll('a[data-i]').forEach(a=>{const bar=a.querySelector('i'),text=a.querySelector('span'),tip=a.parentNode.querySelector('.tip');let timer,since;
        const show=(w,part,ok)=>{text.textContent=w;bar.style.transform=ok?'':'scaleX('+part+')';a.classList.toggle('ok',!!ok)};
        a.addEventListener('click',()=>{clearInterval(timer);since=Date.now();show(words[1],0);if(apple)tip.classList.add('on');
        timer=setInterval(async()=>{let part=0;try{part=(await(await fetch('/\(token)/state',{cache:'no-store'})).json())[a.dataset.i]}catch(e){}
        if(part>=1){clearInterval(timer);show(words[2],1,true);setTimeout(()=>show(words[0],0),6000)}
        else if(part>0){since=Date.now();show(words[1],part)}else if(Date.now()-since>20000){clearInterval(timer);show(words[0],0)}},400)})});
        </script></html>
        """
    }

    // MARK: Address

    /// Address of this Mac on its network, Wi-Fi or cable; nil without one. VPNs and virtual machines are left out.
    static func localAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry, entry.pointee.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard name.hasPrefix("en"), getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(cString: text)
            if !value.hasPrefix("169.254.") { found.append((name, value)) }
        }
        return found.min { $0.name.localizedStandardCompare($1.name) == .orderedAscending }?.address
    }
}

// MARK: - AirDrop

/// AirDrop links the two devices directly, whatever the box does. DualStream keeps it off while it is open on Wi-Fi:
/// it is given back for the time of the sending, then taken away again.
@MainActor
final class AirDropSender: NSObject, NSSharingServiceDelegate {
    static let shared = AirDropSender()
    /// Replaceable in tests.
    var isKeptOff: () -> Bool = { let s = AWDLSuppressor(); return s.isInstalled && !s.isPaused }
    var turnOn: () -> Void = { AWDLSuppressor().pause() }
    var turnOff: () -> Void = { AWDLSuppressor().resume() }
    var isRunning: () -> Bool = { ds_is_awdl_interface_running() }
    private(set) var hasTurnedOn = false
    private var service: NSSharingService?

    static func canSend(_ files: [URL]) -> Bool { NSSharingService(named: .sendViaAirDrop)?.canPerform(withItems: files) == true }

    func send(_ files: [URL]) async {
        await prepare()
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: files) else { return finish() }
        self.service = service
        service.delegate = self
        service.perform(withItems: files)
    }

    /// The service that keeps AirDrop off looks every half second.
    func prepare() async {
        guard isKeptOff() else { return }
        hasTurnedOn = true
        turnOn()
        for _ in 0..<30 where !isRunning() { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    func finish() {
        service = nil
        guard hasTurnedOn else { return }
        hasTurnedOn = false
        turnOff()
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { Task { @MainActor in self.finish() } }
    /// Also when the player closes the AirDrop window.
    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) { Task { @MainActor in self.finish() } }
}

// MARK: - Window

@MainActor
final class PhoneShare: ObservableObject {
    enum State: Equatable { case starting, noNetwork, failed, waiting, opened, sending(Double), sent }
    @Published private(set) var state = State.starting
    @Published private(set) var address: String?
    /// Nobody has opened the page for a while: some boxes keep the devices of a Wi-Fi from talking to each other.
    @Published private(set) var isLate = false
    /// Time to take out the phone and scan the code.
    var patience: UInt64 = 20_000_000_000
    private var server: PhoneServer?
    private var shares: [Int: Double] = [:]
    /// Files the phone has whole.
    var received: Int { shares.values.filter { $0 >= 1 }.count }

    func start(_ files: [URL], cards: [PhoneServer.Texts.Card] = [], host: String? = PhoneServer.localAddress()) {
        guard server == nil else { return }
        guard let host else { state = .noNetwork; return }
        let language = LanguageManager.shared.locale.identifier.prefix(2)
        let texts = PhoneServer.Texts(save: L("Enregistrer"), sending: L("Téléchargement…"), sent: L("Envoyé"),
                                      hintVideo: L("Touchez « Télécharger » si l'iPhone le demande. La vidéo arrive dans Fichiers. Pour la mettre dans Photos, ouvrez-la, touchez Partager, puis « Enregistrer la vidéo »."),
                                      hintPhoto: L("Touchez « Télécharger » si l'iPhone le demande. L'image arrive dans Fichiers. Pour la mettre directement dans Photos, laissez le doigt dessus, puis touchez « Ajouter à Photos »."),
                                      language: String(language), cards: cards, accent: Self.hex(AppIconStyle.applied.accentRGB), icon: Self.icon())
        let server = PhoneServer(files: files, texts: texts) { [weak self] event in Task { @MainActor in self?.note(event, host: host) } }
        self.server = server
        server.start()
    }

    func note(_ event: PhoneServer.Event, host: String) {
        guard let server else { return }
        switch event {
        case .ready(let port):
            address = "http://\(host):\(port)/\(server.token)"
            state = .waiting
            Task { [weak self, patience] in
                try? await Task.sleep(nanoseconds: patience)
                if let self, self.server != nil, self.state == .waiting { self.isLate = true }
            }
        case .failed: state = .failed
        case .opened:
            isLate = false
            if state == .waiting { state = .opened }
        case .progress(let file, let share):
            shares[file] = max(shares[file] ?? 0, share)
            state = share < 1 ? .sending(share) : .sent
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    private static func hex(_ c: ArtRGB) -> String {
        "#" + [c.r, c.g, c.b].map { String(format: "%02x", Int((max(0, min(1, $0)) * 255).rounded())) }.joined()
    }

    /// The app's icon, small enough for the page.
    private static func icon() -> String {
        guard let app = NSApp?.applicationIconImage,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return "" }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        app.draw(in: NSRect(x: 0, y: 0, width: 96, height: 96))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])?.base64EncodedString() ?? ""
    }

    /// "Vidéo PS5", "19 décembre 2026 à 10:41".
    static func card(_ item: CaptureItem) -> PhoneServer.Texts.Card {
        let title = switch item.kind { case .photo: L("Photo %@", item.console); case .video: L("Vidéo %@", item.console); default: L("Clip %@", item.console) }
        let date = DateFormatter()
        date.locale = LanguageManager.shared.locale; date.dateStyle = .long; date.timeStyle = .short
        return .init(title: title, detail: date.string(from: item.date))
    }

    static func code(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 16, y: 16)), let picture = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: picture, size: image.extent.size)
    }
}

/// The three steps, ticked one after the other: scan, save, received.
struct PhoneShareView: View {
    let files: [URL]
    var cards: [PhoneServer.Texts.Card] = []
    let onClose: () -> Void
    @StateObject private var share: PhoneShare
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    init(files: [URL], cards: [PhoneServer.Texts.Card] = [], share: PhoneShare? = nil, onClose: @escaping () -> Void) {
        (self.files, self.cards, self.onClose) = (files, cards, onClose)
        _share = StateObject(wrappedValue: share ?? PhoneShare())
    }

    /// Steps already done.
    private var done: Int {
        switch share.state {
        case .starting, .noNetwork, .failed, .waiting: return 0
        case .opened, .sending: return 1
        case .sent: return share.received < files.count ? 1 : 3
        }
    }
    private var isOver: Bool { done == 3 }

    private var problem: String? {
        switch share.state {
        case .noNetwork: return L("Ce Mac n'est connecté à aucun réseau.")
        case .failed: return L("L'envoi n'a pas pu démarrer. Fermez cette fenêtre et réessayez.")
        default: return nil
        }
    }

    private var line: String {
        switch share.state {
        case .sending(let part): return L("Envoi : %ld %%", Int((part * 100).rounded()))
        case .sent: return isOver ? L("Vous pouvez fermer cette fenêtre.") : L("%ld sur %ld reçues", share.received, files.count)
        default: return L("Même Wi-Fi que ce Mac. Rien ne passe par Internet.")
        }
    }

    var body: some View {
        VStack(spacing: 22) {
            Text(files.count > 1 ? L("Envoyer %ld captures au téléphone", files.count) : L("Envoyer au téléphone")).font(.title2.weight(.semibold))
            if let problem {
                Label(problem, systemImage: share.state == .noNetwork ? "wifi.slash" : "exclamationmark.triangle")
                    .font(.headline).fixedSize(horizontal: false, vertical: true).frame(minHeight: 120)
            } else {
                HStack(spacing: 26) {
                    code
                    VStack(alignment: .leading, spacing: 20) {
                        step(1, L("Scannez le code avec l'appareil photo"))
                        step(2, L("Touchez « Enregistrer »"))
                        step(3, L("C'est reçu"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(spacing: 10) {
                    Capsule().fill(Color.white.opacity(0.12)).frame(height: 5)
                        .overlay(alignment: .leading) {
                            GeometryReader { area in
                                Capsule().fill(isOver ? Color.green : .appAccent).frame(width: area.size.width * progress)
                            }
                        }
                        .accessibilityHidden(true)
                    Text(line).font(.callout).monospacedDigit().foregroundStyle(.secondary).contentTransition(.opacity)
                }
            }
            if share.isLate {
                Text("Rien ne s'ouvre sur le téléphone ? Votre box l'empêche peut-être de joindre ce Mac. Vérifiez qu'il n'est pas sur le Wi-Fi invité, ou passez par AirDrop si c'est un iPhone.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 12)).transition(.opacity)
            }
            HStack(spacing: 10) {
                if AirDropSender.canSend(files) {
                    Button { Task { await AirDropSender.shared.send(files) } } label: { Label("AirDrop", systemImage: "dot.radiowaves.left.and.right") }
                        .help(L("Envoyer directement à un iPhone, sans passer par le Wi-Fi"))
                }
                Button("Fermer", action: onClose).keyboardShortcut(.cancelAction)
            }
            .buttonStyle(PillStyle())
        }
        .padding(28)
        .frame(width: 500)
        .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: share.state)
        .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: share.isLate)
        .onAppear { share.start(files, cards: cards) }
        .onDisappear { share.stop() }
    }

    private var code: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white).opacity(isOver ? 0.1 : 1)
            if let address = share.address, let code = PhoneShare.code(address) {
                Image(nsImage: code).interpolation(.none).resizable().padding(10).opacity(isOver ? 0 : 1).transition(.opacity)
                    .accessibilityLabel(L("Code QR à scanner avec le téléphone"))
            }
            Image(systemName: "checkmark").font(.system(size: 64, weight: .bold)).foregroundStyle(.green)
                .scaleEffect(isOver || reduceMotion ? 1 : 0.5).opacity(isOver ? 1 : 0).accessibilityHidden(true)
        }
        .frame(width: 190, height: 190)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        let isDone = number <= done, isNow = number == done + 1
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(isDone ? Color.green : isNow ? .appAccent : .white.opacity(0.14))
                Text(verbatim: "\(number)").opacity(isDone ? 0 : 1)
                Image(systemName: "checkmark").scaleEffect(isDone || reduceMotion ? 1 : 0.4).opacity(isDone ? 1 : 0)
            }
            .font(.callout.weight(.bold)).foregroundStyle(.white).frame(width: 28, height: 28)
            Text(text).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
        .opacity(isDone || isNow ? 1 : 0.45)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isDone ? .isSelected : [])
    }

    private var progress: Double {
        switch share.state { case .sending(let part): return part; case .sent: return 1; default: return 0 }
    }
}

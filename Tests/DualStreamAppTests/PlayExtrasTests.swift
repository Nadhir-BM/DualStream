import IOKit.ps
import SwiftUI
import WidgetKit
import XCTest
import DualStreamKit
@testable import DualStream

/// Low battery, settings file, connection verdict, shortcuts, mini window and widget.
@MainActor
final class PlayExtrasTests: XCTestCase {
    private var dir: URL!
    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-extras-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func store(_ name: String) -> SettingsStore { SettingsStore(directory: dir.appendingPathComponent(name), useUserDefaults: false) }

    private func card(_ id: String, ps5: Bool = true, state: DSConsolePowerState = .ready, lan: Bool = true, paired: Bool = true, mac: UInt8 = 1) -> ConsoleCardModel {
        var c = ConsoleCardModel(id: id, hostAddress: "192.0.2.1", name: id, isPS5: ps5, platform: ps5 ? .ps5 : .ps4Modern, state: state, isAvailableOnLAN: lan)
        let address = Data([mac, 2, 3, 4, 5, 6])
        c.macAddress = address
        if paired { c.pairedConsole = DSPairedConsole(platform: ps5 ? .ps5 : .ps4Modern, serverMAC: address, serverNickname: id, registKey: Data([1]), morningKey: Data([2])) }
        return c
    }

    // MARK: Battery

    func testOnlyANearlyEmptyUnpluggedMacSaves() {
        func power(_ percent: Int, _ state: String, _ type: String = kIOPSInternalBatteryType) -> PowerStatus? {
            PowerStatus.from([kIOPSTypeKey: type, kIOPSCurrentCapacityKey: percent, kIOPSMaxCapacityKey: 100, kIOPSPowerSourceStateKey: state])
        }
        XCTAssertEqual(power(20, kIOPSBatteryPowerValue)?.needsSaving, true)
        XCTAssertEqual(power(1, kIOPSBatteryPowerValue)?.needsSaving, true)
        XCTAssertEqual(power(21, kIOPSBatteryPowerValue)?.needsSaving, false)
        XCTAssertEqual(power(5, kIOPSACPowerValue)?.needsSaving, false, "plugged in")
        XCTAssertNil(power(5, kIOPSBatteryPowerValue, kIOPSUPSType), "a UPS is not the Mac's battery")
        XCTAssertFalse(PowerStatus(onBattery: true, percent: nil).needsSaving)
    }

    func testLightenedPictureKeepsPacingAndColours() {
        var s = FrameEnhancementSettings()
        s.upscaler = .fsr1
        let light = s.lightened
        XCTAssertEqual(light.upscaler, .off)
        XCTAssertEqual(light.frameGeneration, .off)
        s.upscaler = light.upscaler; s.frameGeneration = light.frameGeneration; s.artifactReduction = light.artifactReduction
        s.denoise = light.denoise; s.temporalDenoise = light.temporalDenoise
        XCTAssertEqual(s, light, "nothing else changes")
    }

    func testNewPreferencesDefaultForExistingUsers() throws {
        let old = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data("{}".utf8))
        XCTAssertTrue(old.batterySaver)
        XCTAssertFalse(old.keepReplay)
    }

    // MARK: Settings file

    func testSettingsMoveToAnotherMacWithoutPersonalData() throws {
        let a = store("a"), b = store("b")
        a.preferences.audioVolume = 0.4
        a.preferences.keepReplay = true
        a.preferences.screenshotFolderPath = "/Volumes/Absent/Captures"
        a.preferences.lastConsoleMAC = Data([9, 9, 9])
        b.preferences.screenshotFolderPath = "/tmp"
        b.preferences.lastConsoleMAC = Data([7])
        let data = try a.backupData()
        XCTAssertNil(try SettingsBackup.decode(data).settings.lastConsoleMAC)
        XCTAssertNil(try SettingsBackup.decode(data).settings.psnCredentials)
        try b.restoreBackup(data) { $0 == "/tmp" }
        XCTAssertEqual(b.preferences.audioVolume, 0.4)
        XCTAssertTrue(b.preferences.keepReplay)
        XCTAssertEqual(b.preferences.screenshotFolderPath, "/tmp", "a folder of the other Mac is not taken")
        XCTAssertEqual(b.preferences.lastConsoleMAC, Data([7]), "this Mac keeps its console")
    }

    func testWrongFilesAreRefused() {
        let s = store("c")
        let before = s.preferences.audioVolume
        for (text, expected) in [("hello", SettingsBackup.Failure.notABackup), ("{\"format\":\"other\",\"version\":1}", .notABackup),
                                 ("{\"format\":\"dualstream-settings\",\"version\":99}", .tooRecent), ("{\"format\":\"dualstream-settings\",\"version\":1}", .notABackup)] {
            XCTAssertThrowsError(try s.restoreBackup(Data(text.utf8))) { XCTAssertEqual($0 as? SettingsBackup.Failure, expected, text) }
        }
        XCTAssertEqual(s.preferences.audioVolume, before)
    }

    func testAnEditedFileCannotGiveAbsurdValues() throws {
        let s = store("d")
        s.preferences.audioVolume = 90
        let data = try s.backupData(), other = store("e")
        try other.restoreBackup(data)
        XCTAssertEqual(other.preferences.audioVolume, 1.5)
    }

    // MARK: Connection verdict

    func testVerdictSaysWhatToDo() throws {
        let steady = ConsoleProbeResult(sent: 20, roundTripsMs: Array(repeating: 3, count: 20))
        let shaky = ConsoleProbeResult(sent: 20, roundTripsMs: (0..<18).map { $0 % 2 == 0 ? 4 : 40 })
        func verdict(_ link: LocalLinkInfo, _ probe: ConsoleProbeResult) throws -> String {
            try XCTUnwrap(StreamRecommender.recommend(isPS5: true, overInternet: false, link: link, console: probe, internet: nil)).headline
        }
        let cable = LocalLinkInfo(kind: .ethernet, interfaceName: "en5", linkRateMbps: 1000)
        let far = LocalLinkInfo(kind: .wifi, interfaceName: "en0", linkRateMbps: 60, rssiDBm: -80)
        XCTAssertEqual(try verdict(cable, steady), L("%@ conseillé", "1080p 60 FPS"))
        XCTAssertEqual(try verdict(far, steady), L("Wi-Fi trop faible : rapprochez-vous de la box"))
        XCTAssertFalse(try verdict(cable, shaky).contains("Wi-Fi"), "a cable is never told to come closer")
    }

    // MARK: Shortcuts

    func testShortcutPicksTheRightConsole() {
        let ps5 = card("PS5", mac: 1), ps4 = card("PS4", ps5: false, mac: 2), asleep = card("PS5 B", state: .standby, mac: 3)
        func pick(_ r: ConsoleRequest, last: UInt8? = nil, _ cards: [ConsoleCardModel]) -> String? {
            AppState.console(for: r, in: cards, lastMAC: last.map { Data([$0, 2, 3, 4, 5, 6]) }) { $0.isPaired }?.id
        }
        XCTAssertEqual(pick(.ps4, last: 1, [ps5, ps4]), "PS4")
        XCTAssertEqual(pick(.last, last: 2, [ps5, ps4]), "PS4")
        XCTAssertEqual(pick(.ps5, last: 3, [ps5, asleep]), "PS5 B", "the last one played, even asleep")
        XCTAssertEqual(pick(.ps5, [asleep, ps5]), "PS5", "else the one that is on")
        XCTAssertNil(pick(.ps4, [ps5]))
        XCTAssertNil(pick(.ps5, [card("x", paired: false)]))
    }

    func testStandbyNeverWakesAConsole() {
        func refusal(_ c: ConsoleCardModel, inSession: Bool = false, active: Bool = false, streaming: Bool = false) -> StandbyOutcome? {
            AppState.standbyRefusal(c, inSession: inSession, isActive: active, isStreaming: streaming)
        }
        XCTAssertNil(refusal(card("a")))
        XCTAssertEqual(refusal(card("a", state: .standby)), .alreadyAsleep)
        XCTAssertEqual(refusal(card("a", lan: false)), .unreachable)
        XCTAssertEqual(refusal(card("a", paired: false)), .unreachable)
        XCTAssertNil(refusal(card("a"), inSession: true, active: true, streaming: true), "the game being played")
        XCTAssertEqual(refusal(card("a"), inSession: true, active: false, streaming: true), .busy)
        XCTAssertEqual(refusal(card("a"), inSession: true, active: true, streaming: false), .busy)
    }

    // MARK: Mini window, video time

    func testMiniWindowSitsInTheCorner() {
        let f = MiniWindow.frame(in: NSRect(x: 0, y: 80, width: 1440, height: 800))
        XCTAssertEqual(f, NSRect(x: 940, y: 100, width: 480, height: 270))
    }

    /// DS_SETTINGS_DIR (an empty folder) keeps the user's own settings out of it.
    func testMiniWindowGoesAndComesBack() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState()
        XCTAssertTrue(app.settings.directory.path.hasPrefix(folder))
        let mine = app.settings.preferences.frameEnhancement
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 540), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = window.frame
        MiniWindow.shared.toggle(window, appState: app)
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertTrue(app.isMiniWindow)
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.frame.width, 480, accuracy: 1)
        XCTAssertEqual(app.appliedEnhancement(app.settings.preferences), mine.lightened)
        XCTAssertEqual(app.settings.preferences.frameEnhancement, mine, "the user's own setting is not written")
        MiniWindow.shared.toggle(window, appState: app)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(app.isMiniWindow)
        XCTAssertEqual(window.frame, before)
        XCTAssertEqual(window.level, .normal)
    }

    /// Full screen as on the game's window: refused while SwiftUI's own setting is there, and set again after each change.
    private final class FullScreenWindow: NSWindow {
        var isFull = true
        override var styleMask: NSWindow.StyleMask {
            get { isFull ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
        override func toggleFullScreen(_ sender: Any?) {
            guard collectionBehavior.contains(.fullScreenPrimary) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.isFull = false; self.collectionBehavior = .fullScreenNone }
        }
    }

    /// DS_SETTINGS_DIR (an empty folder) keeps the user's own settings out of it.
    func testMiniFromFullScreenLeavesItFirst() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState()
        app.isStreaming = true
        let window = FullScreenWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 540), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = .fullScreenNone
        defer { window.close() }
        MiniWindow.shared.toggle(window, appState: app)
        XCTAssertFalse(app.isMiniWindow, "not before the window has left full screen")
        try await Task.sleep(nanoseconds: 2_200_000_000)
        XCTAssertFalse(window.isFull)
        XCTAssertTrue(app.isMiniWindow)
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.frame.width, 480, accuracy: 1)
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
        app.isStreaming = false
        MiniWindow.shared.leave(appState: app)
        XCTAssertFalse(app.isMiniWindow)
    }

    func testEachKindHasItsFolder() {
        let base = URL(fileURLWithPath: "/tmp/x")
        let folders = [ScreenshotWriter.Kind.photo, .video, .clip].map { ScreenshotWriter.folder(for: $0, in: base, console: "PS5") }
        XCTAssertEqual(folders.map(\.lastPathComponent), [L("Photos"), L("Vidéos"), L("Clips")])
        XCTAssertTrue(folders.allSatisfy { $0.deletingLastPathComponent().lastPathComponent == "PS5" })
    }

    func testRecordingTime() {
        XCTAssertEqual(RecordingBadge.text(5), "0:05")
        XCTAssertEqual(RecordingBadge.text(3_725), "1:02:05")
        XCTAssertNotNil(AppState.freeSpace(at: dir.appendingPathComponent("not/yet/there")))
    }

    // MARK: Alerts

    func testControllerIsAnnouncedOnce() {
        let pad = NSObject(), id = ObjectIdentifier(pad)
        var w = ControllerBatteryWatch()
        XCTAssertNil(w.observe([(id, 30, false)]))
        XCTAssertEqual(w.observe([(id, 20, false)]), 20)
        XCTAssertNil(w.observe([(id, 10, false)]), "already said")
        XCTAssertNil(w.observe([(id, 10, true)]), "charging")
        XCTAssertEqual(w.observe([(id, 15, false)]), 15, "unplugged again, still low")
    }

    func testOnlyAFriendWhoStartsPlayingIsAnnounced() {
        func friend(_ id: String, online: Bool = true, game: String? = nil) -> DSPSNFriend {
            var f = DSPSNFriend(id: id, onlineID: id); f.isOnline = online; f.game = game; return f
        }
        var w = FriendGameWatch()
        let t = Date()
        XCTAssertTrue(w.observe([friend("a", game: "Orbite"), friend("b", online: false)], now: t).isEmpty, "already playing when the app opens")
        XCTAssertTrue(w.observe([friend("a", game: "Orbite"), friend("b")], now: t + 60).isEmpty, "online without a game")
        XCTAssertEqual(w.observe([friend("a", game: "Orbite"), friend("b", game: "Orbite")], now: t + 120).map(\.id), ["b"])
        XCTAssertTrue(w.observe([friend("b", game: "Orbite")], now: t + 180).isEmpty, "once")
        _ = w.observe([friend("b")], now: t + 240)
        XCTAssertTrue(w.observe([friend("b", game: "Orbite")], now: t + 300).isEmpty, "same game a moment later")
        _ = w.observe([friend("b")], now: t + 360)
        XCTAssertEqual(w.observe([friend("b", game: "Comète")], now: t + 420).count, 1)
        XCTAssertTrue(w.observe([friend("b", game: "Autre")], now: t + 5_000).isEmpty, "the Mac was asleep")
    }

    func testFriendsStayOutOfTheBackup() throws {
        let s = store("amis")
        s.preferences.friendAlertIDs = ["123456789"]
        XCTAssertFalse(String(decoding: try s.backupData(), as: UTF8.self).contains("123456789"))
    }

    // MARK: Settings of the running game

    func testKnownGamesAreRecognised() {
        func match(_ name: String, _ id: String? = nil) -> String? { PictureGame.matching(RunningGame(name: name, titleID: id))?.name }
        XCTAssertEqual(match("Grand Theft Auto VI"), "GTA VI")
        XCTAssertEqual(match("Call of Duty®: Black Ops 7"), "Call of Duty")
        XCTAssertEqual(match("The Sims™ 4"), "Les Sims 4")
        XCTAssertEqual(match("LES SIMS 4"), "Les Sims 4")
        XCTAssertEqual(match("?", "PPSA01649_00"), "Call of Duty")
        XCTAssertNil(match("Grand Theft Auto: Vice City"))
        XCTAssertNil(match("Orbite"))
    }

    func testGameSettingsComeAndGo() throws {
        let s = store("jeu"), cod = try XCTUnwrap(PictureGame.all.first { $0.choice == .responsive }), sims = try XCTUnwrap(PictureGame.all.first { $0.choice == .beautiful })
        s.choosePicture(.automatic)
        XCTAssertTrue(s.applyGamePicture(cod))
        XCTAssertEqual(s.pictureChoice, .responsive)
        XCTAssertTrue(s.applyGamePicture(sims), "another game in the same session")
        XCTAssertTrue(s.restorePictureBeforeGame())
        XCTAssertEqual(s.pictureChoice, .automatic, "back to the user's own choice, not the first game's")
        XCTAssertFalse(s.restorePictureBeforeGame())

        // Changed by hand during the game: kept.
        s.applyGamePicture(cod)
        s.choosePicture(.beautiful)
        s.restorePictureBeforeGame()
        XCTAssertEqual(s.pictureChoice, .beautiful)

        // Hand-made settings are never replaced.
        s.preferences.targetDisplayFPS = 47
        XCTAssertNil(s.pictureChoice)
        XCTAssertFalse(s.applyGamePicture(cod))
        XCTAssertEqual(s.preferences.targetDisplayFPS, 47)

        s.choosePicture(.automatic)
        s.preferences.autoPictureByGame = false
        XCTAssertFalse(s.applyGamePicture(cod))
    }

    func testGameIsFollowedOnce() throws {
        let cod = RunningGame(name: "Call of Duty"), other = RunningGame(name: "Orbite")
        var w = PictureGameSwitcher()
        XCTAssertEqual(w.observe(cod), .nothing, "one report is not enough")
        XCTAssertEqual(w.observe(cod), .apply(try XCTUnwrap(PictureGame.matching(cod))))
        XCTAssertEqual(w.observe(cod), .nothing)
        XCTAssertEqual(w.observe(nil), .nothing, "home screen")
        _ = w.observe(other)
        XCTAssertEqual(w.observe(other), .restore)
    }

    // MARK: Widget

    func testWidgetContent() throws {
        var a = DSPSNFriend(id: "1", onlineID: "Kaori_77"); a.isOnline = true
        let b = DSPSNFriend(id: "2", onlineID: "Otto-K")
        var on = card("PS5 du salon"); on.runningAppTitle = "Orbite"
        let s = WidgetFeed.snapshot(consoles: [card("PS4", ps5: false, state: .standby, mac: 2), on], playing: nil, accountGame: nil, friends: [a, b])
        XCTAssertEqual(s.main?.name, "PS5 du salon")
        XCTAssertEqual(s.main?.game, "Orbite")
        XCTAssertEqual(s.consoles.first { $0.name == "PS4" }?.power, .standby)
        XCTAssertEqual(s.friends.map(\.name), ["Kaori_77"], "only friends online")
        XCTAssertEqual(s.friendsTitle, L("1 ami en ligne"))
        XCTAssertNil(WidgetFeed.snapshot(consoles: [], playing: nil, accountGame: nil, friends: nil).friendsTitle)

        let url = dir.appendingPathComponent("w.json")
        try JSONEncoder().encode(s).write(to: url)
        let read = try XCTUnwrap(WidgetSnapshot.read(from: url))
        XCTAssertTrue(s.shows(read))
        var later = s; later.updatedAt = Date(timeIntervalSinceNow: 60)
        XCTAssertTrue(later.shows(s), "the time alone does not refresh the widget")
        later.friends = []
        XCTAssertFalse(later.shows(s))
    }

    func testLastGameWidget() throws {
        let now = Date()
        var s = LastGameSnapshot(name: "Orbite", lastPlayed: now.addingTimeInterval(-5 * 86_400), nowText: "En ce moment")
        XCTAssertEqual(s.when(now: now), "il y a 5 jours")
        s.language = "en"
        XCTAssertEqual(s.when(now: now), "5 days ago")
        s.isPlaying = true
        XCTAssertEqual(s.when(now: now), "En ce moment")
        XCTAssertNil(LastGameSnapshot().when(now: now))

        XCTAssertEqual(LastGameFeed.state(of: card("PS5 du salon")).1, .on)
        let asleep = LastGameFeed.state(of: card("PS4", ps5: false, state: .standby, mac: 2))
        XCTAssertEqual(asleep.0, "PS4 • \(L("En veille"))")
        XCTAssertEqual(asleep.1, .standby)

        XCTAssertEqual(AppLink(LastGameSnapshot.playLink), .play(console: nil))
        for other in ["dualstream://autre", "https://play", "dualstream:play", "dualstream://standby?console=a", "dualstream://capture?name=a", "dualstream://chat"] {
            XCTAssertNil(AppLink(try XCTUnwrap(URL(string: other))), other)
        }

        let cover = try XCTUnwrap(Self.cover(1200))
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: cover).representation(using: .png, properties: [:]))
        let small = try XCTUnwrap(LastGameFeed.jpeg(data).flatMap { NSBitmapImageRep(data: $0) })
        XCTAssertEqual(small.pixelsWide, 720)
        XCTAssertNil(LastGameFeed.jpeg(Data("pas une image".utf8)))
    }

    func testThePresentationComesOnceAfterAnUpdate() throws {
        XCTAssertTrue(WhatsNew.isDue(hadSettings: true, presented: nil, installed: ("1.0.9", 2)), "from 1.0.8, which noted nothing")
        XCTAssertTrue(WhatsNew.isDue(hadSettings: true, presented: ("1.0.9", 1), installed: ("1.0.9", 2)), "from the first build, already presented")
        XCTAssertFalse(WhatsNew.isDue(hadSettings: true, presented: ("1.0.9", 2), installed: ("1.0.9", 2)), "once")
        XCTAssertFalse(WhatsNew.isDue(hadSettings: true, presented: ("1.0.9", 2), installed: ("1.0.10", 1)), "seen in the version before")
        XCTAssertFalse(WhatsNew.isDue(hadSettings: false, presented: nil, installed: ("1.0.9", 2)), "new user")
        XCTAssertFalse(WhatsNew.isDue(hadSettings: true, presented: nil, installed: ("1.0.8", 3)))
        XCTAssertFalse(WhatsNew.isDue(hadSettings: true, presented: nil, installed: ("1.0.9", 1)))
        XCTAssertTrue(WhatsNew.isDue(hadSettings: true, presented: nil, installed: ("1.0.10", 1)), "a version was skipped")
        XCTAssertEqual(WhatsNew.Page.allCases.prefix(2), [.editPhoto, .editVideo], "the newest first")
        let folder = dir.appendingPathComponent("neuf")
        XCTAssertFalse(SettingsStore(directory: folder, useUserDefaults: false).hadSettings)
        XCTAssertTrue(SettingsStore(directory: folder, useUserDefaults: false).hadSettings)
    }

    /// In the smallest window, the longest page must stay under the top edge and above the buttons.
    func testThePresentationFits() throws {
        let width: CGFloat = 960, stage = NewsStage<EmptyView, EmptyView>.self
        for page in WhatsNew.Page.allCases {
            let words = NSHostingView(rootView: WhatsNewWords(page: page, titleSize: stage.titleSize(width), photoShortcut: "⌃⌥⇧⌘S", keepsReplay: .constant(false))
                .frame(width: stage.wordsWidth(width)).fixedSize(horizontal: false, vertical: true))
            // 620 points high, centred: 230 for the words and 126 for the buttons.
            XCTAssertLessThanOrEqual(words.fittingSize.height, 230 + (620 - 356) / 2 - 20, page.title)
        }
        for name in ["photo", "video", "replay", "walk", "car", "road"] { XCTAssertNotNil(WhatsNew.resource("News-\(name)", "jpg"), name) }
        for name in ["photo", "walk", "drive"] { XCTAssertNotNil(WhatsNew.resource("News-\(name)", "mp4"), name) }
    }

    func testWidgetLinks() throws {
        for link in [AppLink.play(console: nil), .play(console: "ab12"), .standby(console: "ab12", key: "k-1"), .chat(friend: "123"),
                     .capture(console: "PS5 du salon & co", name: "PS5 du salon 2026-12-20 à 18.22.10 (vertical).mp4"), .home] {
            XCTAssertEqual(AppLink(try XCTUnwrap(link.url)), link)
        }
    }

    func testWidgetBoards() throws {
        let on = card("PS5 du salon"), asleep = card("PS4", ps5: false, state: .standby, mac: 2)
        let consoles = WidgetBoardFeed.consoles([on, asleep], key: "clé") { _ in true }
        XCTAssertEqual(consoles.items.map(\.power), [.on, .standby])
        XCTAssertNil(consoles.items[1].secondLink, "already asleep")
        XCTAssertNotEqual(AppLink.id(of: on), AppLink.id(of: asleep))
        XCTAssertEqual(consoles.items[0].link.flatMap { AppLink($0) }, .play(console: AppLink.id(of: on)))
        if on.isAvailableOnLAN && on.isPaired { XCTAssertEqual(consoles.items[0].secondLink.flatMap { AppLink($0) }, .standby(console: AppLink.id(of: on), key: "clé")) }
        XCTAssertNil(WidgetBoardFeed.consoles([on], key: "k") { _ in false }.items[0].link)
        XCTAssertNotNil(WidgetBoardFeed.consoles([], key: "k") { _ in true }.message)

        var a = DSPSNFriend(id: "1", onlineID: "Kaori_77"); a.isOnline = true
        let friends = WidgetBoardFeed.friends([DSPSNFriend(id: "2", onlineID: "Otto-K"), a])
        XCTAssertEqual(friends.items.map(\.text), ["Kaori_77"])
        XCTAssertEqual(friends.title, L("1 ami en ligne"))
        XCTAssertNotNil(WidgetBoardFeed.friends([]).message)

        XCTAssertEqual(WidgetBoardFeed.pad([("A", 80, false), ("B", 30, false), ("C", 5, true)]).percent, 30, "the one that stops first")
        XCTAssertEqual(WidgetBoardFeed.pad([("C", 5, true)]).isCharging, true)
        XCTAssertNotNil(WidgetBoardFeed.pad([("X", nil, false)]).message)
        XCTAssertNotEqual(WidgetBoardFeed.pad([("X", nil, false)]).message, WidgetBoardFeed.pad([]).message)

        var stats = DSPSNGameStats()
        XCTAssertNotNil(WidgetBoardFeed.trophies("Orbite", stats).message, "no trophies")
        stats.progress = 62; stats.earned = [.gold: 2, .bronze: 19]
        XCTAssertEqual(WidgetBoardFeed.trophies("Orbite", stats).trophies, [0, 2, 0, 19])

        // Every place is used once, whatever the number of captures.
        for tall in [false, true] {
            for n in 1...4 {
                let m = WidgetBoardView.mosaic(count: n, isTall: tall)
                XCTAssertEqual(m.count, n)
                XCTAssertEqual(m.map { $0.width * $0.height }.reduce(0, +), 1, accuracy: 0.0001)
            }
        }
        let copy = try JSONDecoder().decode(WidgetBoard.self, from: JSONEncoder().encode(consoles))
        XCTAssertEqual(copy, consoles)
    }

    /// Invented cover: sky, sun and hills.
    private static func cover(_ side: Int) -> CGImage? {
        guard let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let u = CGFloat(side) / 100
        c.setFillColor(CGColor(srgbRed: 0.93, green: 0.55, blue: 0.4, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 100 * u, height: 100 * u))
        c.setFillColor(CGColor(srgbRed: 1, green: 0.88, blue: 0.65, alpha: 1)); c.fillEllipse(in: CGRect(x: 48 * u, y: 45 * u, width: 34 * u, height: 34 * u))
        c.setFillColor(CGColor(srgbRed: 0.95, green: 0.93, blue: 0.9, alpha: 1)); c.addLines(between: [(0, 0), (0, 40), (30, 60), (60, 35), (100, 50), (100, 0)].map { CGPoint(x: $0.0 * u, y: $0.1 * u) }); c.fillPath()
        return c.makeImage()
    }

    /// Needs DS_SETTINGS_DIR (empty folder): AppState reads the settings.
    func testAGameCutByTheNetworkIsTakenUpAgain() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState()
        XCTAssertTrue(app.settings.directory.path.hasPrefix(folder))
        // Local to the cable: nothing answers there. (On 127.0.0.1 the false consoles of other tests can.)
        var console = card("PS5 test"); console.hostAddress = "169.254.255.254"
        func playing() { app.streamCard = (console, true); app.activeConsoleName = console.title; app.isConnecting = false; app.isStreaming = true }

        playing()
        XCTAssertFalse(app.startReconnection(after: .closedByConsole, detail: nil), "the console's own decision")
        XCTAssertTrue(app.startReconnection(after: .streamTransportDisconnected, detail: "test"))
        XCTAssertTrue(app.isConnecting && !app.isStreaming, "the game window stays open")
        XCTAssertNil(app.lastError)
        app.reconnectionAttemptFailed("test")
        XCTAssertTrue(app.isConnecting); XCTAssertNotNil(app.reconnection)
        try await Task.sleep(nanoseconds: 3_500_000_000)
        XCTAssertTrue(app.isConnecting, "still waiting for the console; \(app.statusMessage) \(app.lastError ?? "-")")

        app.disconnect() // "Annuler"
        XCTAssertNil(app.reconnection); XCTAssertFalse(app.isConnecting)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertFalse(app.isConnecting, "nothing starts again after the user's choice")

        playing()
        app.settings.preferences.autoReconnect = false
        XCTAssertFalse(app.startReconnection(after: .streamTransportDisconnected, detail: "test"))
        app.disconnect()
    }

    /// DS_SNAPSHOT_DIR=…, DS_SETTINGS_DIR=… (an empty folder) and DS_INITIAL_SECTION=… to run: a real page of the app.
    func testRenderPage() async throws {
        let e = ProcessInfo.processInfo.environment
        guard let out = e["DS_SNAPSHOT_DIR"], let folder = e["DS_SETTINGS_DIR"], !folder.isEmpty, let section = e["DS_INITIAL_SECTION"] else { throw XCTSkip("set DS_SNAPSHOT_DIR, DS_SETTINGS_DIR and DS_INITIAL_SECTION") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState()
        XCTAssertTrue(app.settings.directory.path.hasPrefix(folder))
        let probe = ConsoleProbeResult(sent: 20, roundTripsMs: Array(repeating: 3, count: 20))
        let far = LocalLinkInfo(kind: .wifi, interfaceName: "en0", linkRateMbps: 60, rssiDBm: -80)
        app.connectionTestReport = ConnectionTestReport(consoleName: "PS5 du salon", isPS5: true, overInternet: false, link: far, console: probe, internet: nil,
                                                        recommendation: StreamRecommender.recommend(isPS5: true, overInternet: false, link: far, console: probe, internet: nil))
        let views: [(String, AnyView, NSSize)] = [
            ("page-\(section)", AnyView(StudioWorkspaceView().environmentObject(app)), NSSize(width: 1080, height: 1500)),
            ("verdict", AnyView(ConnectionVerdictView(card: card("PS5 du salon")).environmentObject(app)), NSSize(width: 440, height: 260))]
        for (name, view, size) in views {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
            window.close()
        }
    }

    /// DS_SNAPSHOT_DIR=… to run.
    func testRender() throws {
        guard let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        var full = WidgetSnapshot(consoles: [.init(name: "PS5 du salon", status: "Allumée", power: .on, game: "Les Chroniques de la Grande Orbite"),
                                             .init(name: "PS4 chambre", status: "En veille", power: .standby, game: nil)],
                                  friends: [.init(name: "Kaori_77", game: "Orbite"), .init(name: "MaxLeRenard", game: nil), .init(name: "Lune_Bleue", game: "Un jeu au nom vraiment très long")],
                                  friendsTitle: "3 amis en ligne")
        func tile(_ s: WidgetSnapshot?, _ family: WidgetFamily) -> some View {
            StatusView(snapshot: s, forcedFamily: family).padding(16).frame(width: family == .systemSmall ? 164 : 344, height: 164)
                .background(Color(red: 0.06, green: 0.06, blue: 0.12), in: RoundedRectangle(cornerRadius: 22))
        }
        // Every window is open at the same time: the scenes play once for all.
        var windows: [(String, NSWindow)] = []
        func shoot<V: View>(_ name: String, _ size: CGSize, _ view: V) {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(red: 0.1, green: 0.08, blue: 0.16)))
            window.orderFrontRegardless()
            windows.append((name, window))
        }
        for page in WhatsNew.Page.allCases {
            shoot("visite-\(page.rawValue)", CGSize(width: 1180, height: 760), WhatsNewView(photoShortcut: "⇧⌘S", keepsReplay: .constant(page == .replay), onClose: {}, page: page))
        }
        shoot("visite-petite", CGSize(width: 960, height: 620), WhatsNewView(photoShortcut: "⇧⌘S", keepsReplay: .constant(false), onClose: {}, page: .replay))
        let available = UpdateState.updateAvailable(version: "1.1.0", notes: "## Captures\n- Une note", downloadUrl: nil)
        shoot("maj-dispo", CGSize(width: 1180, height: 760), UpdatePromptView(state: available, installed: "1.0.9 - Build 1", installedBuild: 1))
        shoot("maj-notes", CGSize(width: 960, height: 620), UpdatePromptView(state: available, installed: "1.0.9 - Build 1", installedBuild: 1, showsNotes: true))
        shoot("maj-telechargement", CGSize(width: 1180, height: 760), UpdatePromptView(state: .downloading(progress: 0.4), installed: "1.0.9 - Build 1", installedBuild: 1))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 5))
        for (name, window) in windows {
            let host = try XCTUnwrap(window.contentView), rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
            window.close()
        }
        let art = Self.cover(720)
        func game(_ s: LastGameSnapshot?, _ family: WidgetFamily, _ cover: CGImage?) -> some View {
            LastGameView(snapshot: s, cover: cover, forcedFamily: family)
                .frame(width: family == .systemSmall ? 164 : 344, height: family == .systemLarge ? 344 : 164)
                .background(Color(red: 0.06, green: 0.06, blue: 0.12)).clipShape(RoundedRectangle(cornerRadius: 22))
        }
        let long = LastGameSnapshot(name: "Les Chroniques de la Grande Orbite", lastPlayed: Date(timeIntervalSinceNow: -5 * 86_400), playTime: "128 h 40 min",
                                    console: "PS5 du salon • Allumée", power: .on, playText: "Jouer", nowText: "En ce moment")
        var closed = long; closed.name = "Orbite"; closed.console = nil
        let games = NSHostingView(rootView: VStack(spacing: 14) {
            HStack(spacing: 14) { game(long, .systemSmall, art); game(long, .systemMedium, art) }
            HStack(alignment: .top, spacing: 14) {
                game(long, .systemLarge, art)
                VStack(spacing: 14) { game(closed, .systemSmall, nil); game(nil, .systemSmall, nil) }
                VStack(spacing: 14) { game(closed, .systemMedium, nil); game(LastGameSnapshot(message: "Connectez votre compte PlayStation dans DualStream, page Chat."), .systemMedium, nil) }
            }
        }.padding(20).background(Color.gray))
        games.frame = NSRect(origin: .zero, size: games.fittingSize)
        games.layoutSubtreeIfNeeded()
        let shot = try XCTUnwrap(games.bitmapImageRepForCachingDisplay(in: games.bounds))
        games.cacheDisplay(in: games.bounds, to: shot)
        try XCTUnwrap(shot.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent("widget-jeu.png"))
        let day = Date(timeIntervalSinceNow: -86_400)
        func items(_ names: [String]) -> [WidgetBoard.Item] {
            names.enumerated().map { .init(text: $1, detail: $0 == 0 ? "En ce moment" : nil, date: day.addingTimeInterval(Double(-$0) * 259_200), image: $0 == 3 ? nil : "a") }
        }
        func board(_ b: WidgetBoard, _ family: WidgetFamily) -> some View {
            WidgetBoardView(board: b, pictures: art.map { ["a": $0] } ?? [:], forcedFamily: family)
                .frame(width: family == .systemSmall ? 164 : 344, height: family == .systemLarge ? 344 : 164)
                .background(Color(red: 0.06, green: 0.06, blue: 0.12)).clipShape(RoundedRectangle(cornerRadius: 22))
        }
        var stats = DSPSNGameStats()
        stats.progress = 62; stats.earned = [.gold: 2, .silver: 7, .bronze: 19]; stats.lastTrophyName = "Première étoile au bout du voyage"
        var pals = ["Kaori_77", "MaxLeRenard", "Lune_Bleue", "UnPseudoVraimentLong"].enumerated().map { i, n -> DSPSNFriend in
            var f = DSPSNFriend(id: "\(i)", onlineID: n); f.isOnline = true; f.game = i == 1 ? nil : i == 3 ? "Les Chroniques de la Grande Orbite" : "Orbite"; return f
        }
        let friends = WidgetBoardFeed.friends(pals); pals = []
        let trophies = WidgetBoardFeed.trophies("Les Chroniques de la Grande Orbite", stats)
        let captures = WidgetBoard(kind: .captures, items: items(["PS5 du salon", "b", "c", "d"]).enumerated().map { var i = $1; i.isVideo = $0 != 2; i.detail = nil; i.image = "a"; return i })
        let link = AppLink.play(console: "a").url
        func console(_ n: String, _ d: String, _ p: WidgetSnapshot.Power) -> WidgetBoard.Item {
            .init(text: n, detail: d, power: p, link: link, action: "Jouer", secondLink: p == .on ? link : nil, secondAction: "Veille")
        }
        let two = WidgetBoard(kind: .consoles, items: [console("PS5 du salon", "Orbite", .on), console("PS4 chambre", "En veille", .standby)])
        var three = two; three.items.append(console("PS5 du bureau au premier étage", "Hors du réseau", .away))
        let pad = WidgetBoardFeed.pad([("DualSense", 75, false)]), low = WidgetBoardFeed.pad([("DualSense", 12, true)])
        let boards = NSHostingView(rootView: HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 14) { board(WidgetBoard(kind: .games, title: "Jeux récents", items: items(["Orbite", "Les Chroniques", "Brume", "Virage"])), .systemMedium); board(trophies, .systemMedium); board(friends, .systemMedium); board(captures, .systemMedium) }
            VStack(spacing: 14) { board(two, .systemMedium); board(three, .systemMedium); HStack(spacing: 16) { board(pad, .systemSmall); board(low, .systemSmall) }; HStack(spacing: 16) { board(trophies, .systemSmall); board(captures, .systemSmall) } }
            VStack(spacing: 14) { board(captures, .systemLarge); board(friends, .systemLarge) }
            VStack(spacing: 14) { board(three, .systemLarge); board(WidgetBoardFeed.friends([]), .systemMedium); board(WidgetBoardFeed.pad([]), .systemSmall) }
        }.padding(20).background(Color.gray))
        boards.frame = NSRect(origin: .zero, size: boards.fittingSize)
        boards.layoutSubtreeIfNeeded()
        let picture = try XCTUnwrap(boards.bitmapImageRepForCachingDisplay(in: boards.bounds))
        boards.cacheDisplay(in: boards.bounds, to: picture)
        try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent("widgets-six.png"))
        let open = full
        full.closedText = "App fermée"
        let view = VStack(spacing: 14) {
            HStack(spacing: 14) { tile(open, .systemSmall); tile(open, .systemMedium) }
            HStack(spacing: 14) { tile(full, .systemSmall); tile(nil, .systemMedium) }
            RecordingBadge(start: Date(timeIntervalSinceNow: -83))
        }.padding(20).background(Color.gray)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent("widget.png"))
    }

    /// "Jouer" pressed during the connection test of Réglages › Réseau: the test stops, and its button works again.
    /// DS_SETTINGS_DIR (an empty folder) keeps the user's own settings out of it.
    func testPlayingEndsTheConnectionTest() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState(), card = card("127.0.0.1")
        app.runConnectionTest(card: card, includeInternet: false)
        XCTAssertTrue(app.isTestingConnection)
        app.play(card)
        XCTAssertFalse(app.isTestingConnection)
        app.disconnect()
    }

    /// A second screenshot soon after the first one has its own 1.5 s to get a picture.
    /// DS_SETTINGS_DIR (an empty folder) keeps the user's own settings out of it.
    func testScreenshotsCloseTogether() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DS_SETTINGS_DIR"], !folder.isEmpty else { throw XCTSkip("set DS_SETTINGS_DIR") }
        UserDefaults.standard.register(defaults: ["DualStreamAutoCheckUpdates": false])
        let app = AppState()
        app.isStreaming = true
        app.takeScreenshot()
        app.screenshotInFlight = false // the first one is saved
        try await Task.sleep(nanoseconds: 1_200_000_000)
        app.takeScreenshot()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(app.screenshotInFlight, "still waiting for its picture")
        XCTAssertNil(app.streamNotice)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertFalse(app.screenshotInFlight, "no picture came")
        XCTAssertNotNil(app.streamNotice)
        app.isStreaming = false
    }
}

import XCTest
import SwiftUI
@testable import DualStream

final class GameProfilePresetTests: XCTestCase {
    func testEachProfileIsRecognisedAfterApplying() {
        for profile in GameProfile.allCases {
            var p = SettingsStore.StoredPreferences()
            profile.apply(to: &p)
            XCTAssertEqual(GameProfile.active(in: p), profile, "\(profile)")
        }
        XCTAssertNil(GameProfile.active(in: SettingsStore.StoredPreferences()), "default settings are no game profile")
    }

    func testCallOfDutyIsTheLowLatencySetup() {
        var p = SettingsStore.StoredPreferences()
        p.frameGeneration = .motionPredict
        p.streamFrameRate = .fps30
        GameProfile.callOfDuty.apply(to: &p)
        XCTAssertEqual(p.streamFrameRate, .fps60)
        XCTAssertTrue(p.lowLatencyMode)
        XCTAssertFalse(p.pacingFollowsNetwork, "minimum buffer on Wi-Fi too")
        XCTAssertEqual(p.frameGeneration, .off)
        XCTAssertEqual(p.videoQualityProfile, .performance)
    }

    func testSimsFavoursPicture() {
        var p = SettingsStore.StoredPreferences()
        GameProfile.sims.apply(to: &p)
        XCTAssertFalse(p.lowLatencyMode)
        XCTAssertTrue(p.strongFramePacing)
        XCTAssertFalse(p.allowOutputStepDown)
        XCTAssertEqual(p.videoQualityProfile, .highQuality)
        XCTAssertEqual(p.frameGeneration, .off)
    }

    func testEachCardGivesTheSameResultWhateverWasChosenBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for choice in PictureChoice.allCases {
            var fresh = SettingsStore.StoredPreferences()
            choice.apply(to: &fresh)
            XCTAssertEqual(PictureChoice.matching(fresh), choice)
            for before in PictureChoice.allCases {
                var p = SettingsStore.StoredPreferences()
                before.apply(to: &p)
                choice.apply(to: &p)
                XCTAssertEqual(try encoder.encode(p), try encoder.encode(fresh), "\(before) then \(choice)")
            }
        }
    }

    /// Trying the cards must never lose settings made by hand.
    @MainActor func testHandMadeSettingsComeBackAfterTryingCards() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir, useUserDefaults: false)
        store.preferences.outputResolution = .native
        store.preferences.videoQualityProfile = .custom
        store.preferences.upscalerSharpness = 0.35
        XCTAssertNil(store.pictureChoice)
        store.choosePicture(.responsive)
        store.choosePicture(.beautiful)
        store.preferences.highContrastDisplay = true
        store.preferences.audioVolume = 0.4
        XCTAssertEqual(store.pictureChoice, .beautiful)
        store.restoreCustomPicture()
        XCTAssertNil(store.pictureChoice)
        XCTAssertEqual(store.preferences.outputResolution, .native)
        XCTAssertEqual(store.preferences.upscalerSharpness, 0.35)
        XCTAssertTrue(store.preferences.highContrastDisplay, "accessibility is not part of the cards")
        XCTAssertEqual(store.preferences.audioVolume, 0.4, "nor is the sound")
    }

    /// Longer texts must not make one card bigger than the others, whatever the window width.
    @MainActor func testEveryCardHasTheSameSize() throws {
        final class Sizes { var all: [Int: CGSize] = [:] }
        for width in [300.0, 640, 816, 1000, 1160, 1500] {
            let sizes = Sizes()
            let cards = EqualCardsLayout(minimumWidth: 270, spacing: 14) {
                ForEach(Array(PictureChoice.cards.enumerated()), id: \.offset) { i, choice in
                    PictureCard(title: choice.label, summary: choice.summary, icon: choice.iconName,
                                badge: i == 0 ? "Recommandé" : nil, isSelected: i == 0) {}
                        .background(GeometryReader { g in Color.clear.onAppear { sizes.all[i] = g.size } })
                }
            }
            .frame(width: width)
            .padding(20)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: cards)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(sizes.all.count, 3, "width \(width)")
            let first = try XCTUnwrap(sizes.all[0])
            for size in sizes.all.values {
                XCTAssertEqual(size.height, first.height, accuracy: 0.5, "width \(width)")
                XCTAssertEqual(size.width, first.width, accuracy: 0.5, "width \(width)")
            }
            if let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"],
               let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cartes-\(Int(width)).png"))
            }
        }
    }

    @MainActor func testPickingAGamePicksItsCard() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir, useUserDefaults: false)
        XCTAssertEqual(Set(PictureGame.all.map(\.id)).count, PictureGame.all.count)
        for game in PictureGame.all {
            store.choosePicture(game.choice, game: game)
            XCTAssertEqual(store.pictureGame, game)
            XCTAssertEqual(store.pictureChoice, game.choice)
        }
        store.choosePicture(.beautiful)
        XCTAssertNil(store.pictureGame, "a card picked directly is no game")
        store.choosePicture(.responsive, game: PictureGame.all[1])
        store.preferences.streamFrameRate = .fps30
        XCTAssertNil(store.pictureGame, "changed by hand")
    }

    func testCoversUseTheSmallImage() {
        XCTAssertEqual(PlayStationArtworkLookup.thumbnail("https://vulcan.dl.playstation.net/ap/rnd/1/a.png")?.absoluteString,
                       "https://image.api.playstation.com/vulcan/ap/rnd/1/a.png?w=440")
        XCTAssertEqual(PlayStationArtworkLookup.thumbnail("https://example.com/a.png")?.absoluteString, "https://example.com/a.png")
    }
}

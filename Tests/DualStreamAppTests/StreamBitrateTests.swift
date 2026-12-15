import XCTest
import DualStreamKit
@testable import DualStream

final class StreamBitrateTests: XCTestCase {
    private let internet = StreamRoute(wired: false, overInternet: true, metered: false)

    private func quality(kbps: UInt32, seconds: Double = 300, loss: Double = 0, lostFrames: UInt64 = 0,
                         peakMbps: Double? = nil) -> DSStreamQuality {
        var q = DSStreamQuality()
        q.seconds = seconds
        q.requestedKbps = kbps
        q.lostPackets = UInt64(100_000 * loss)
        q.receivedPackets = 100_000 - q.lostPackets
        q.lostFrames = lostFrames
        q.sustainedPeakMbps = peakMbps ?? Double(kbps) / 1000
        return q
    }

    private func learn(_ q: DSStreamQuality, _ previous: LearnedBitrate? = nil, route: StreamRoute? = nil,
                       now: Date = Date()) -> LearnedBitrate? {
        AutomaticBitrate.learn(from: q, previous: previous, isPS5: true, start: 14_000, route: route ?? internet, now: now)
    }

    func testUnknownInternetStartsLowAndLocalKeepsItsValue() {
        XCTAssertEqual(AutomaticBitrate.start(base: 18_000, isPS5: true, route: internet), 14_000)
        XCTAssertEqual(AutomaticBitrate.start(base: 12_000, isPS5: false, route: internet), 10_000)
        XCTAssertEqual(AutomaticBitrate.start(base: 18_000, isPS5: true,
                                              route: StreamRoute(wired: false, overInternet: false, metered: false)), 18_000)
    }

    func testCleanNetworkClimbsToTheCeilingAndStops() {
        var learned: LearnedBitrate?
        var kbps = 14_000
        for _ in 0..<12 {
            learned = learn(quality(kbps: UInt32(kbps)), learned)
            kbps = learned!.kbps
        }
        XCTAssertEqual(kbps, 40_000)
    }

    func testLossLowersAndTheFailedRateIsNotTriedAgainForTwoWeeks() {
        let now = Date()
        var learned = learn(quality(kbps: 20_000, loss: 0.03), now: now)
        XCTAssertEqual(learned?.kbps, 15_000)
        for _ in 0..<6 { learned = learn(quality(kbps: UInt32(learned!.kbps)), learned, now: now) }
        XCTAssertEqual(learned?.kbps, 18_000)
        learned = learn(quality(kbps: 18_000), learned, now: now.addingTimeInterval(15 * 86_400))
        XCTAssertEqual(learned?.kbps, 22_500)
    }

    func testShortOrStillGamesTeachNothing() {
        XCTAssertNil(learn(quality(kbps: 14_000, seconds: 20, loss: 0.5)))
        XCTAssertEqual(learn(quality(kbps: 14_000, peakMbps: 3))?.kbps, 14_000)
    }

    func testMeteredConnectionNeverClimbsButStillLowers() {
        let hotspot = StreamRoute(wired: false, overInternet: true, metered: true)
        XCTAssertEqual(learn(quality(kbps: 14_000), route: hotspot)?.kbps, 14_000)
        XCTAssertEqual(learn(quality(kbps: 14_000, loss: 0.05), route: hotspot)?.kbps, 10_500)
    }

    func testVeryLowBitrateIsNotRaisedByLoss() {
        XCTAssertEqual(learn(quality(kbps: 4_000, loss: 0.1))?.kbps, 4_000)
    }

    func testMemorySurvivesRelaunchAndStaysBounded() throws {
        let name = "StreamBitrateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let memory = BitrateMemory(defaults: defaults)
        for i in 0..<70 {
            memory["n\(i)"] = LearnedBitrate(kbps: 10_000 + i, updated: Date(timeIntervalSince1970: Double(i)))
        }
        let reopened = BitrateMemory(defaults: defaults)
        XCTAssertNil(reopened["n0"])
        XCTAssertEqual(reopened["n69"]?.kbps, 10_069)
        XCTAssertNotEqual(BitrateMemory.id(network: "a", isPS5: true, route: internet),
                          BitrateMemory.id(network: "a", isPS5: false, route: internet))
    }

    func testNetworkLookupIsQuickEnoughForTheStartOfAGame() {
        let start = Date()
        _ = NetworkFingerprint.current()
        let ms = Date().timeIntervalSince(start) * 1000
        print("NetworkFingerprint: \(ms) ms")
        XCTAssertLessThan(ms, 500)
    }

    func testOutputLimitBelowTheStreamIsForgotten() throws {
        var p = SettingsStore.StoredPreferences()
        p.measuredOutputCeiling = 720
        let back = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.measuredOutputCeiling, 0)
    }

    func testPerformanceProfileDoesNotSinkBelowAMeasuredLimit() {
        var p = SettingsStore.StoredPreferences()
        p.outputResolution = .automatic
        p.videoQualityProfile = .performance
        p.measuredOutputCeiling = 1080
        let height = p.effectiveOutputResolution.pictureSize?.height ?? .max
        XCTAssertGreaterThanOrEqual(height, min(1080, DisplayInfo.primary.panelHeight))
    }
}

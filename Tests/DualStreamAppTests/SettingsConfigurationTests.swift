import XCTest
@testable import DualStream

/// Settings overhaul: what a change re-applies, performance priority, configurations, resets, migration.
@MainActor
final class SettingsConfigurationTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-settings-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() -> SettingsStore {
        SettingsStore(directory: dir, useUserDefaults: false)
    }

    // MARK: Only what changed is re-applied

    func testFirstValueAppliesEverything() {
        let c = PreferenceChanges(old: nil, new: .init())
        XCTAssertTrue(c.logging && c.audio && c.input && c.consoles && c.appIcon && c.sleep && c.presentation)
    }

    func testVolumeChangeOnlyTouchesAudio() {
        let old = SettingsStore.StoredPreferences()
        var new = old
        new.audioVolume = 0.4
        let c = PreferenceChanges(old: old, new: new)
        XCTAssertTrue(c.audio)
        // Before: every change rebuilt the console list, re-sent a discovery burst and redrew the video.
        XCTAssertFalse(c.consoles || c.presentation || c.input || c.appIcon || c.logging || c.sleep)
    }

    func testInGameMeasurementDoesNotReapplyAnything() {
        let old = SettingsStore.StoredPreferences()
        var new = old
        new.measuredOutputCeiling = 1440
        new.advancedSettings = true
        let c = PreferenceChanges(old: old, new: new)
        XCTAssertFalse(c.audio || c.consoles || c.input || c.appIcon || c.logging || c.sleep)
        // The measured ceiling can change the automatic output only when it is below the recommendation.
        XCTAssertEqual(c.presentation, old.frameEnhancement != new.frameEnhancement)
    }

    func testConsoleAndImageChangesAreDetected() {
        let old = SettingsStore.StoredPreferences()
        var new = old
        new.manualEntries = [ManualConsoleEntry(hostAddress: "192.0.2.10")]
        XCTAssertTrue(PreferenceChanges(old: old, new: new).consoles)
        new = old
        new.videoQualityProfile = .custom
        new.upscaler = .off
        new.artifactReduction = .high
        XCTAssertTrue(PreferenceChanges(old: old, new: new).presentation)
        new = old
        new.keyMap[36] = "circle"
        XCTAssertTrue(PreferenceChanges(old: old, new: new).input)
    }

    // MARK: Automatic profile

    func testAutomaticProfileFollowsRecommendation() {
        var p = SettingsStore.StoredPreferences()
        XCTAssertEqual(p.videoQualityProfile, .automatic)
        let recommended = p.recommendation.profile
        XCTAssertNotEqual(recommended, .automatic)
        let auto = p.resolvedQuality
        p.videoQualityProfile = recommended
        XCTAssertEqual(auto, p.resolvedQuality)
    }

    func testLegacyAutomaticProfileDecodesAsAutomatic() throws {
        let json = #"{"videoQualityProfile":"automatic"}"#.data(using: .utf8)!
        let p = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: json)
        XCTAssertEqual(p.videoQualityProfile, .automatic)
        XCTAssertTrue(p.allowOutputStepDown)
        XCTAssertFalse(p.advancedSettings)
        XCTAssertTrue(p.savedConfigurations.isEmpty)
    }

    // MARK: Performance priority writes real settings

    func testPerformancePriorityWritesAndMatches() {
        for priority in PerformancePriority.allCases {
            var p = SettingsStore.StoredPreferences()
            p.lowLatencyMode = !p.lowLatencyMode
            priority.apply(to: &p)
            XCTAssertEqual(PerformancePriority.matching(p), priority)
        }
        var p = SettingsStore.StoredPreferences()
        PerformancePriority.smoothness.apply(to: &p)
        XCTAssertFalse(p.lowLatencyMode)
        XCTAssertTrue(p.strongFramePacing)
        XCTAssertTrue(p.frameEnhancement.strongPacing)
        PerformancePriority.automatic.apply(to: &p)
        let saved = SettingsStore.StoredPreferences.networkIsWired
        SettingsStore.StoredPreferences.networkIsWired = true
        XCTAssertTrue(p.frameEnhancement.lowLatency, "automatic on Ethernet: low latency")
        SettingsStore.StoredPreferences.networkIsWired = saved
        PerformancePriority.quality.apply(to: &p)
        XCTAssertFalse(p.allowOutputStepDown)
        p.streamFrameRate = .fps30
        XCTAssertNil(PerformancePriority.matching(p), "hand-made settings show as Personnalisé")
    }

    // MARK: Configurations

    func testScrubbedConfigurationHasNoPersonalData() {
        var p = SettingsStore.StoredPreferences()
        p.manualEntries = [ManualConsoleEntry(hostAddress: "192.0.2.10")]
        p.manualPSNAccountIDBase64 = "AAAA"
        p.freeboxAppToken = "token"
        p.lastConsoleMAC = Data([1, 2, 3, 4, 5, 6])
        p.audioVolume = 0.3
        let values = SettingsStore.scrubbed(p)
        XCTAssertTrue(values.manualEntries.isEmpty)
        XCTAssertTrue(values.pairedConsoles.isEmpty)
        XCTAssertNil(values.psnCredentials)
        XCTAssertEqual(values.manualPSNAccountIDBase64, "")
        XCTAssertNil(values.freeboxAppToken)
        XCTAssertNil(values.lastConsoleMAC)
        XCTAssertEqual(values.audioVolume, 0.3)
    }

    func testSaveApplyAndRestorePrevious() {
        let store = makeStore()
        store.preferences.manualEntries = [ManualConsoleEntry(hostAddress: "192.0.2.10")]
        store.preferences.audioVolume = 0.5
        store.preferences.videoQualityProfile = .maximumQuality
        store.saveConfiguration(named: "Salon")
        XCTAssertEqual(store.preferences.savedConfigurations.map(\.name), ["Salon"])

        store.preferences.audioVolume = 1.2
        store.preferences.videoQualityProfile = .performance
        store.applySavedConfiguration(store.preferences.savedConfigurations[0])
        XCTAssertEqual(store.preferences.audioVolume, 0.5)
        XCTAssertEqual(store.preferences.videoQualityProfile, .maximumQuality)
        XCTAssertEqual(store.preferences.manualEntries.count, 1, "consoles are never replaced by a configuration")

        store.restorePreviousConfiguration()
        XCTAssertEqual(store.preferences.audioVolume, 1.2)
        XCTAssertEqual(store.preferences.videoQualityProfile, .performance)

        store.deleteSavedConfiguration(store.preferences.savedConfigurations[0])
        XCTAssertTrue(store.preferences.savedConfigurations.isEmpty)
    }

    func testRecommendedConfigurationAndUndo() {
        let store = makeStore()
        store.preferences.videoQualityProfile = .performance
        store.preferences.outputResolution = .p720
        store.preferences.lowLatencyMode = false
        XCTAssertFalse(store.isRecommendedConfiguration)
        store.applyRecommendedConfiguration()
        XCTAssertTrue(store.isRecommendedConfiguration)
        XCTAssertEqual(store.preferences.videoQualityProfile, .automatic)
        XCTAssertEqual(store.preferences.outputResolution, .automatic)
        XCTAssertTrue(store.canRestorePreviousConfiguration)
        store.restorePreviousConfiguration()
        XCTAssertEqual(store.preferences.videoQualityProfile, .performance)
        XCTAssertEqual(store.preferences.outputResolution, .p720)
        XCTAssertFalse(store.preferences.lowLatencyMode)
    }

    func testCategoryResetOnlyTouchesItsCategory() {
        let store = makeStore()
        store.preferences.audioVolume = 0.2
        store.preferences.rumbleIntensity = 0.3
        store.preferences.autoSuppressAWDL = false
        store.restoreDefaults([.audio])
        XCTAssertEqual(store.preferences.audioVolume, 1.0)
        XCTAssertEqual(store.preferences.rumbleIntensity, 0.3)
        XCTAssertFalse(store.preferences.autoSuppressAWDL)
        store.restoreDefaults(Set(SettingsCategory.allCases))
        XCTAssertEqual(store.preferences.rumbleIntensity, 1.0)
        XCTAssertTrue(store.preferences.autoSuppressAWDL)
    }

    func testSettingsPersistAcrossLaunches() {
        let store = makeStore()
        store.preferences.advancedSettings = true
        store.preferences.allowOutputStepDown = false
        store.saveConfiguration(named: "Bureau")
        store.flushPendingPersistence()
        let reopened = makeStore()
        XCTAssertTrue(reopened.preferences.advancedSettings)
        XCTAssertFalse(reopened.preferences.allowOutputStepDown)
        XCTAssertEqual(reopened.preferences.savedConfigurations.map(\.name), ["Bureau"])
    }

    // MARK: Game profile (30 → 60 FPS)

    func testThirtyToSixtyProfileWritesRealSettings() {
        let store = makeStore()
        XCTAssertNil(store.activeGameProfile)
        store.applyGameProfile(.thirtyToSixty)
        let p = store.preferences
        XCTAssertEqual(store.activeGameProfile, .thirtyToSixty)
        XCTAssertFalse(p.lowLatencyMode)
        XCTAssertEqual(p.frameGeneration, .motionFlow)
        // The console is asked for 30 FPS (60 is forced only in low-latency mode).
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: true, wiredNetwork: false).frameRate, .fps30)
        // ×2 on a 60 Hz screen, and still ×2 (60 FPS) on a 120 Hz screen.
        XCTAssertEqual(p.frameEnhancement.frameMultiplier(streamFPS: 30, screenMaxFPS: 60), 2)
        XCTAssertEqual(p.frameEnhancement.frameMultiplier(streamFPS: 30, screenMaxFPS: 120), 2)
        XCTAssertTrue(p.frameEnhancement.strongPacing)
        XCTAssertFalse(p.frameEnhancement.lowLatency)

        store.disableGameProfile()
        XCTAssertNil(store.activeGameProfile)
        XCTAssertEqual(store.preferences.frameGeneration, .off)
        store.restorePreviousConfiguration()
        XCTAssertEqual(store.activeGameProfile, .thirtyToSixty)
    }

    // MARK: Bitrate choice

    func testChosenBitrateAppliesInAutomaticAndManualModes() {
        let store = makeStore()
        XCTAssertTrue(store.preferences.useAutomaticQuality)
        let auto5 = store.effectiveVideoProfile(isPS5: true, wiredNetwork: false).bitrateKbps
        XCTAssertEqual(auto5, SettingsStore.automaticProfile(isPS5: true, wiredNetwork: false,
                                                             highBitrate: store.preferences.resolvedQuality.highBitrate).bitrateKbps)
        store.preferences.ps5BitrateKbps = 35_000
        store.preferences.ps4BitrateKbps = 8_000
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: true, wiredNetwork: false).bitrateKbps, 35_000)
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: false, wiredNetwork: true).bitrateKbps, 8_000)
        store.applyPerformancePreset(.unstableWiFi)
        XCTAssertFalse(store.preferences.useAutomaticQuality)
        XCTAssertEqual(store.matchingPreset, .unstableWiFi)
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: true, wiredNetwork: true).bitrateKbps, 12_000)
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: false, wiredNetwork: true).resolution, .p720)
        store.preferences.ps5BitrateKbps = 25_000
        XCTAssertNil(store.matchingPreset)
        XCTAssertEqual(store.effectiveVideoProfile(isPS5: true, wiredNetwork: true).bitrateKbps, 25_000)
    }

    func testOldManualBitrateIsKeptOnUpgrade() throws {
        var old = SettingsStore.StoredPreferences()
        old.useAutomaticQuality = false
        old.localPS5Profile.bitrateKbps = 27_000
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json.removeValue(forKey: "ps5BitrateKbps")
        json.removeValue(forKey: "ps4BitrateKbps")
        let decoded = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.ps5BitrateKbps, 27_000)
    }

    // MARK: CPU sampler

    func testCPUSamplerUsesDeltas() {
        var sampler = AppState.ProcessCPUSampler()
        XCTAssertNil(sampler.sample(cpu: 10, wall: 100))
        XCTAssertEqual(sampler.sample(cpu: 10.5, wall: 101), 50)
        XCTAssertEqual(sampler.sample(cpu: 12.5, wall: 102), 200)
    }
}

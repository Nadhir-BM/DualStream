import os
import XCTest
import Metal
import simd
import DualStreamKit
@testable import DualStream

/// Connection test, control profile per game, accessibility filters, headphone crossfeed and microphone.
@MainActor
final class NewFeaturesTests: XCTestCase {

    // MARK: Accessibility filters

    func testFiltersKeepNeutralGreysAndOffIsIdentity() {
        XCTAssertNil(ColorVisionFilter.off.linearMatrix)
        XCTAssertTrue(DisplayAccessibility().isIdentity)
        for filter in ColorVisionFilter.allCases where filter != .off {
            for g: Float in [0, 0.2, 0.5, 0.8, 1] {
                let out = DisplayAccessibility(colorFilter: filter).apply(toGammaRGB: SIMD3(repeating: g))
                XCTAssertEqual(out.x, g, accuracy: 0.01, "\(filter) must keep greys grey")
                XCTAssertEqual(out.y, g, accuracy: 0.01, "\(filter)")
                XCTAssertEqual(out.z, g, accuracy: 0.01, "\(filter)")
            }
        }
        let grey = DisplayAccessibility(colorFilter: .grayscale).apply(toGammaRGB: SIMD3(0.9, 0.2, 0.1))
        XCTAssertEqual(grey.x, grey.y, accuracy: 1e-5)
        XCTAssertEqual(grey.y, grey.z, accuracy: 1e-5)
    }

    /// The point of a correction: colours a viewer confuses become distinguishable for that viewer.
    func testCorrectionSeparatesConfusedColours() {
        let pairs: [(ColorVisionFilter, SIMD3<Float>, SIMD3<Float>)] = [
            (.protanopia, SIMD3(0.8, 0.25, 0.2), SIMD3(0.45, 0.5, 0.15)),   // red vs olive green
            (.deuteranopia, SIMD3(0.8, 0.25, 0.2), SIMD3(0.45, 0.5, 0.15)),
            (.tritanopia, SIMD3(0.2, 0.4, 0.85), SIMD3(0.2, 0.55, 0.45))    // blue vs teal
        ]
        func linear(_ c: SIMD3<Float>) -> SIMD3<Float> { SIMD3(powf(c.x, 2.2), powf(c.y, 2.2), powf(c.z, 2.2)) }
        for (filter, a, b) in pairs {
            let sim = ColorVisionFilter.simulation(filter)!
            let seenBefore = simd_distance(sim * linear(a), sim * linear(b))
            let fa = DisplayAccessibility(colorFilter: filter).apply(toGammaRGB: a)
            let fb = DisplayAccessibility(colorFilter: filter).apply(toGammaRGB: b)
            let seenAfter = simd_distance(sim * linear(fa), sim * linear(fb))
            XCTAssertGreaterThan(seenAfter, seenBefore * 1.15, "\(filter): \(seenBefore) → \(seenAfter)")
        }
    }

    func testHighContrastKeepsBlackAndWhiteAndIsMonotonic() {
        let hc = DisplayAccessibility(highContrast: true)
        XCTAssertEqual(hc.apply(toGammaRGB: SIMD3(repeating: 0)), SIMD3(repeating: 0))
        XCTAssertEqual(hc.apply(toGammaRGB: SIMD3(repeating: 1)).x, 1, accuracy: 1e-5)
        var previous: Float = -1
        for i in 0...100 {
            let v = hc.apply(toGammaRGB: SIMD3(repeating: Float(i) / 100)).x
            XCTAssertGreaterThanOrEqual(v, previous)
            previous = v
        }
        // Mid-tones spread apart.
        let a = hc.apply(toGammaRGB: SIMD3(repeating: 0.4)).x, b = hc.apply(toGammaRGB: SIMD3(repeating: 0.6)).x
        XCTAssertGreaterThan(b - a, 0.2 * 1.2)
    }

    /// The Metal final draw gives the same colours as the CPU reference, for every mode.
    func testMetalDrawMatchesReference() throws {
        guard let pipeline = MetalImagePipeline() else { throw XCTSkip("Metal unavailable") }
        let colours: [SIMD3<Float>] = [SIMD3(0.8, 0.25, 0.2), SIMD3(0.45, 0.5, 0.15), SIMD3(0.2, 0.4, 0.85),
                                       SIMD3(0.5, 0.5, 0.5), SIMD3(0.05, 0.9, 0.6), SIMD3(1, 1, 1), SIMD3(0, 0, 0), SIMD3(0.7, 0.1, 0.9)]
        let w = colours.count, h = 4
        let sd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        sd.storageMode = .shared
        sd.usage = [.shaderRead]
        let src = try XCTUnwrap(pipeline.device.makeTexture(descriptor: sd))
        let stored = HalfFloat.encode((0..<h).flatMap { _ in colours.flatMap { [$0.x, $0.y, $0.z, 1] } })
        let exact = HalfFloat.decode(stored)
        stored.withUnsafeBytes { src.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }
        let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: w, height: h, mipmapped: false)
        od.storageMode = .shared
        od.usage = [.renderTarget, .shaderRead]

        let modes = ColorVisionFilter.allCases.map { DisplayAccessibility(colorFilter: $0) }
            + [DisplayAccessibility(highContrast: true), DisplayAccessibility(colorFilter: .deuteranopia, highContrast: true)]
        for mode in modes {
            let out = try XCTUnwrap(pipeline.device.makeTexture(descriptor: od))
            let cb = try XCTUnwrap(pipeline.queue.makeCommandBuffer())
            pipeline.encodeDraw(src, to: out, viewport: MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1),
                                commandBuffer: cb, accessibility: mode)
            cb.commit(); cb.waitUntilCompleted()
            var px = [UInt32](repeating: 0, count: w * h)
            px.withUnsafeMutableBytes { out.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
            for (i, c) in colours.enumerated() {
                let v = px[w + i]
                let got = SIMD3<Float>(Float((v >> 20) & 0x3FF), Float((v >> 10) & 0x3FF), Float(v & 0x3FF)) / 1023 // BGR10A2: R in high bits
                let want = mode.apply(toGammaRGB: SIMD3(exact[i * 4], exact[i * 4 + 1], exact[i * 4 + 2]))
                XCTAssertLessThan(simd_reduce_max(simd_abs(got - want)), 6e-3, "\(mode) colour \(c): \(got) vs \(want)")
            }
        }
    }

    // MARK: Headphone crossfeed

    func testCrossfeedKeepsCentreAndWidensHardPan() {
        func run(_ l: Float, _ r: Float, frames: Int = 48_000) -> (Float, Float) {
            var cf = HeadphoneCrossfeed()
            var left = [Float](repeating: l, count: frames), right = [Float](repeating: r, count: frames)
            left.withUnsafeMutableBufferPointer { lp in right.withUnsafeMutableBufferPointer { rp in
                cf.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, sampleRate: 48_000)
            } }
            return (left[frames - 1], right[frames - 1])
        }
        // Steady centred signal: same level in both ears, within +1 dB.
        let centre = run(0.5, 0.5)
        XCTAssertEqual(centre.0, centre.1, accuracy: 1e-6)
        XCTAssertLessThan(20 * log10(centre.0 / 0.5), 1.1)
        // Hard left: the right ear gets about −11 dB of it (low frequencies), the left keeps most of it.
        let left = run(0.5, 0)
        XCTAssertGreaterThan(left.1, 0)
        XCTAssertEqual(20 * log10(left.1 / left.0), 20 * log10(HeadphoneCrossfeed.crossGain), accuracy: 0.5)
        // High frequencies (Nyquist square wave) barely leak.
        var cf = HeadphoneCrossfeed()
        var l = (0..<4_800).map { $0 % 2 == 0 ? Float(0.5) : -0.5 }, r = [Float](repeating: 0, count: 4_800)
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
            cf.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 4_800, sampleRate: 48_000)
        } }
        XCTAssertLessThan(r.suffix(100).map(abs).max()!, 0.02)
    }

    // MARK: Microphone

    func testMicrophoneGainClipsAndMeasuresPeak() {
        var frame: [Int16] = [0, 1_000, -1_000, 20_000, -20_000]
        XCTAssertEqual(MicrophoneCaptureEngine.applyGain(&frame, gain: 1), 20_000 / 32_767, accuracy: 1e-4)
        XCTAssertEqual(frame, [0, 1_000, -1_000, 20_000, -20_000])
        let peak = MicrophoneCaptureEngine.applyGain(&frame, gain: 2)
        XCTAssertEqual(frame, [0, 2_000, -2_000, Int16.max, Int16.min])
        XCTAssertEqual(peak, 1, accuracy: 1e-4)
        var quiet: [Int16] = [100, -100]
        _ = MicrophoneCaptureEngine.applyGain(&quiet, gain: 0)
        XCTAssertEqual(quiet, [0, 0])
    }

    func testMicrophoneListOnlyHasInputs() {
        // Whatever this Mac has: every entry has a UID and a name, no duplicates.
        let mics = MicrophoneCaptureEngine.availableInputDevices()
        XCTAssertEqual(Set(mics.map(\.uid)).count, mics.count)
        for mic in mics {
            XCTAssertFalse(mic.uid.isEmpty)
            XCTAssertEqual(MicrophoneCaptureEngine.deviceID(forUID: mic.uid).map { _ in true }, true)
        }
        XCTAssertNil(MicrophoneCaptureEngine.deviceID(forUID: "no-such-device"))
    }

    // MARK: Control profile per game

    func testGameNameMatching() {
        XCTAssertEqual(GameProfileMatcher.normalize("Grand Theft Auto VI™"), "grand theft auto vi")
        XCTAssertEqual(GameProfileMatcher.normalize("  FORTNITE  "), "fortnite")
        XCTAssertEqual(GameProfileMatcher.normalize("Marvel’s Spider-Man 2"), "marvel s spider man 2")
        XCTAssertEqual(GameProfileMatcher.normalize("Pokémon"), "pokemon")

        let profiles = ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap)
        let fps = profiles.first { $0.kind == .fps }!, gta = profiles.first { $0.kind == .gta6 }!
        let links = [GameControlProfileLink(gameName: "Fortnite", titleID: "PPSA01234", profileID: fps.id),
                     GameControlProfileLink(gameName: "Grand Theft Auto VI", profileID: gta.id),
                     GameControlProfileLink(gameName: "Deleted", profileID: UUID())]
        XCTAssertEqual(GameProfileMatcher.link(for: RunningGame(name: "FORTNITE"), in: links, profiles: profiles)?.profileID, fps.id)
        XCTAssertEqual(GameProfileMatcher.link(for: RunningGame(name: "Fortnite (FR)", titleID: "ppsa01234"), in: links, profiles: profiles)?.profileID,
                       fps.id, "title ID wins over a different name")
        XCTAssertEqual(GameProfileMatcher.link(for: RunningGame(name: "Grand Theft Auto VI™"), in: links, profiles: profiles)?.profileID, gta.id)
        XCTAssertNil(GameProfileMatcher.link(for: RunningGame(name: "Minecraft"), in: links, profiles: profiles))
        XCTAssertNil(GameProfileMatcher.link(for: RunningGame(name: "Deleted"), in: links, profiles: profiles), "link to a deleted profile is ignored")
    }

    func testSwitcherWaitsRespectsManualChoiceAndKeepsProfileWithoutGame() {
        let profiles = ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap)
        let standard = profiles[0].id, fps = profiles.first { $0.kind == .fps }!.id
        let links = [GameControlProfileLink(gameName: "Fortnite", profileID: fps)]
        let fortnite = RunningGame(name: "Fortnite")
        var sw = GameProfileSwitcher()
        var active = standard
        func feed(_ g: RunningGame?, enabled: Bool = true) -> UUID? {
            let r = sw.observe(g, links: links, profiles: profiles, activeProfileID: active, enabled: enabled)
            if let r { active = r }
            return r
        }
        XCTAssertNil(feed(fortnite), "one report is not enough")
        XCTAssertEqual(feed(fortnite), fps)
        // The user picks another profile during the game: never overridden for that game.
        active = standard
        XCTAssertNil(feed(fortnite))
        XCTAssertNil(feed(fortnite))
        // Home screen / unknown: nothing changes.
        XCTAssertNil(feed(nil))
        XCTAssertNil(feed(RunningGame(name: "")))
        XCTAssertEqual(active, standard)
        // A flicker (one report of another game) does not switch.
        XCTAssertNil(feed(RunningGame(name: "Minecraft")))
        // Back to Fortnite later in a new session.
        sw.reset()
        XCTAssertNil(feed(fortnite))
        XCTAssertEqual(feed(fortnite), fps)
        // Disabled: never switches.
        sw.reset(); active = standard
        XCTAssertNil(feed(fortnite, enabled: false))
        XCTAssertNil(feed(fortnite, enabled: false))
        XCTAssertEqual(active, standard)
    }

    func testNewPreferencesDecodeFromOlderFilesAndRoundTrip() throws {
        let old = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(old.colorVisionFilter, .off)
        XCTAssertFalse(old.highContrastDisplay)
        XCTAssertFalse(old.headphoneCrossfeed)
        XCTAssertEqual(old.microphoneDeviceUID, "")
        XCTAssertEqual(old.microphoneGain, 1)
        XCTAssertTrue(old.autoSwitchControlProfileByGame)
        XCTAssertFalse(old.testConnectionBeforePlay)
        XCTAssertEqual(old.gameControlProfileLinks, [])

        var p = SettingsStore.StoredPreferences()
        p.colorVisionFilter = .tritanopia
        p.highContrastDisplay = true
        p.headphoneCrossfeed = true
        p.microphoneDeviceUID = "BuiltInMicrophoneDevice"
        p.microphoneGain = 1.5
        p.autoSwitchControlProfileByGame = false
        p.testConnectionBeforePlay = true
        p.gameControlProfileLinks = [GameControlProfileLink(gameName: "Fortnite", titleID: "PPSA01234", profileID: p.activeControlProfileID)]
        let back = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.colorVisionFilter, .tritanopia)
        XCTAssertTrue(back.highContrastDisplay)
        XCTAssertTrue(back.headphoneCrossfeed)
        XCTAssertEqual(back.microphoneDeviceUID, "BuiltInMicrophoneDevice")
        XCTAssertEqual(back.microphoneGain, 1.5)
        XCTAssertFalse(back.autoSwitchControlProfileByGame)
        XCTAssertTrue(back.testConnectionBeforePlay)
        XCTAssertEqual(back.gameControlProfileLinks, p.gameControlProfileLinks)
        XCTAssertEqual(back.frameEnhancement.accessibility, DisplayAccessibility(colorFilter: .tritanopia, highContrast: true))
    }

    // MARK: Connection test

    func testRecommendations() {
        let goodProbe = ConsoleProbeResult(sent: 20, roundTripsMs: Array(repeating: 3, count: 20))
        let ethernet = LocalLinkInfo(kind: .ethernet, interfaceName: "en5", linkRateMbps: 1000)
        let wired = StreamRecommender.recommend(isPS5: true, overInternet: false, link: ethernet, console: goodProbe, internet: nil)!
        XCTAssertEqual(wired.tier, .excellent)
        XCTAssertEqual(wired.resolution, .p1080)
        XCTAssertEqual(wired.frameRate, .fps60)
        XCTAssertEqual(wired.bitrateKbps, 40_000)

        let fastWiFi = LocalLinkInfo(kind: .wifi, interfaceName: "en0", linkRateMbps: 866, rssiDBm: -55)
        XCTAssertEqual(StreamRecommender.recommend(isPS5: true, overInternet: false, link: fastWiFi, console: goodProbe, internet: nil)?.resolution, .p1080)

        let jittery = ConsoleProbeResult(sent: 20, roundTripsMs: (0..<18).map { $0 % 2 == 0 ? 4 : 30 })
        let weak = LocalLinkInfo(kind: .wifi, interfaceName: "en0", linkRateMbps: 72, rssiDBm: -78)
        let poor = StreamRecommender.recommend(isPS5: true, overInternet: false, link: weak, console: jittery, internet: nil)!
        XCTAssertEqual(poor.tier, .limited)
        XCTAssertLessThan(poor.resolution.rawValue, DSResolutionPreset.p1080.rawValue)
        XCTAssertEqual(poor.frameRate, .fps30)
        XCTAssertGreaterThan(poor.reasons.count, 1)
        XCTAssertTrue(poor.isBelow(SettingsStore.automaticProfile(isPS5: true, wiredNetwork: false)))
        XCTAssertFalse(wired.isBelow(SettingsStore.automaticProfile(isPS5: true, wiredNetwork: true)))

        // Not enough replies, or nothing measured over the Internet: no recommendation at all.
        XCTAssertNil(StreamRecommender.recommend(isPS5: true, overInternet: false, link: ethernet,
                                                 console: ConsoleProbeResult(sent: 20, roundTripsMs: [3, 3]), internet: nil))
        XCTAssertNil(StreamRecommender.recommend(isPS5: true, overInternet: true, link: ethernet, console: nil, internet: nil))

        let remote = StreamRecommender.recommend(isPS5: false, overInternet: true, link: fastWiFi, console: nil,
                                                 internet: InternetQualityResult(downloadMbps: 20, uploadMbps: 5, baseRTTMs: 25))!
        XCTAssertEqual(remote.bitrateKbps, 10_000, "half of a 20 Mb/s download")
        XCTAssertEqual(remote.resolution, .p1080)
    }

    func testProbeStatistics() {
        let r = ConsoleProbeResult(sent: 10, roundTripsMs: [2, 4, 2, 4, 2, 4, 2, 4])
        XCTAssertEqual(r.lossRatio, 0.2, accuracy: 1e-9)
        XCTAssertEqual(r.jitterMs!, 2, accuracy: 1e-9)
        XCTAssertTrue(r.isReliable)
        XCTAssertFalse(ConsoleProbeResult(sent: 10, roundTripsMs: [1, 1, 1]).isReliable)
    }

    func testNetworkQualityOutputParsing() {
        let json = #"{"base_rtt": 20.5, "dl_throughput": 86383152, "ul_throughput": 108277096, "responsiveness": 545.9, "interface_name": "en0"}"#
        let r = ConnectionQualityTester.parseNetworkQuality(Data(json.utf8))!
        XCTAssertEqual(r.downloadMbps, 86.383152, accuracy: 1e-6)
        XCTAssertEqual(r.uploadMbps, 108.277096, accuracy: 1e-6)
        XCTAssertEqual(r.baseRTTMs, 20.5)
        XCTAssertNil(ConnectionQualityTester.parseNetworkQuality(Data("error".utf8)))
    }

    /// Real UDP exchange with a stand-in console on this Mac answering like a PS5 in rest mode, dropping
    /// one request in five: round trips are measured, and losses counted, not invented.
    func testProbeAgainstLocalResponder() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = ConnectionQualityTester.ps5Port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { throw XCTSkip("UDP 9302 busy on this Mac") }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let reply = Array("HTTP/1.1 620 Server Standby\nhost-id:0123456789AB\nhost-type:PS5\nhost-name:Test\n".utf8)
        let done = OSAllocatedUnfairLock(initialState: false)
        let finished = DispatchSemaphore(value: 0)
        let responder = Thread {
            defer { finished.signal() }
            var buf = [UInt8](repeating: 0, count: 2048)
            var count = 0
            while !done.withLock({ $0 }) {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
                guard n > 0, String(decoding: buf.prefix(4), as: UTF8.self) == "SRCH" else { continue }
                count += 1
                if count % 5 == 0 { continue } // lost
                _ = reply.withUnsafeBytes { raw in
                    withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, raw.baseAddress, reply.count, 0, $0, len) } }
                }
            }
        }
        responder.start()
        let result = try XCTUnwrap(ConnectionQualityTester.probeConsole(host: "127.0.0.1", isPS5: true, count: 20, interval: 0.02, timeout: 0.15))
        done.withLock { $0 = true }
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(result.sent, 20)
        XCTAssertEqual(result.received, 16)
        XCTAssertEqual(result.lossRatio, 0.2, accuracy: 1e-9)
        XCTAssertTrue(result.isReliable)
        XCTAssertLessThan(result.medianMs!, 20)
    }
}

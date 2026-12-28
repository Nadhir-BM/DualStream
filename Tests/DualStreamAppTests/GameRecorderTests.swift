import XCTest
import AVFoundation
import CoreVideo
@testable import DualStream

final class GameRecorderTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-rec-\(UUID().uuidString)", isDirectory: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// A grey picture with a bright bar whose place tells the frame number.
    private func frame(_ i: Int, hdr: Bool = false, width: Int = 1280, height: Int = 720) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let format = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &out)
        let b = out!
        CVPixelBufferLockBaseAddress(b, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(b, plane) {
                let row = base + y * stride
                if hdr {
                    let p = row.assumingMemoryBound(to: UInt16.self)
                    for x in 0..<width { p[x] = UInt16(plane == 1 ? 512 : ((x / 16) == i % 80 ? 800 : 300)) << 6 }
                } else {
                    let p = row.assumingMemoryBound(to: UInt8.self)
                    for x in 0..<width { p[x] = plane == 1 ? 128 : ((x / 16) == i % 80 ? 220 : 90) }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    /// Feeds `seconds` of game faster than real time, with uneven arrivals as on a network.
    private func play(_ recorder: GameRecorder, seconds: Double, from t0: Double = 1000, hdr: Bool = false, pace: UInt32 = 5_000) {
        let pictures = (0..<8).map { frame($0 * 10, hdr: hdr) }
        let tone = (0..<480).flatMap { i -> [Int16] in let s = Int16(9000 * sin(Double(i) * 2 * .pi * 500 / 48_000)); return [s, s] }
        for i in 0..<Int(seconds * 60) {
            let t = t0 + Double(i) / 60
            recorder.appendVideo(pictures[i % 8], receivedAt: t + (i % 3 == 0 ? 0.004 : 0), slots: 1, isHDR: hdr)
            usleep(pace)
            for k in 0..<100 where Int(Double(i) / 60 * 100) + k < Int(Double(i + 1) / 60 * 100) {
                recorder.appendAudio(tone, frames: 480, channels: 2, sampleRate: 48_000, receivedAt: t + Double(k) * 0.01)
            }
        }
    }

    private func check(_ url: URL, seconds: ClosedRange<Double>, codec: FourCharCode, line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        XCTAssertTrue(seconds.contains(duration), "\(duration) s", line: line)
        let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1, line: line); XCTAssertEqual(audio.count, 1, line: line)
        let format = try await video[0].load(.formatDescriptions)[0]
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), codec, line: line)
        let v = try await video[0].load(.timeRange), a = try await audio[0].load(.timeRange)
        XCTAssertEqual(v.duration.seconds, a.duration.seconds, accuracy: 0.15, "sound and picture have the same length", line: line)
        XCTAssertEqual(v.start.seconds, a.start.seconds, accuracy: 0.1, line: line)
        // Read back from start to end: every frame decodes.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() { if sample.numSamples > 0 { times.append(sample.presentationTimeStamp.seconds) } }
        XCTAssertEqual(reader.status, .completed, line: line)
        XCTAssertGreaterThan(Double(times.count), duration * 60 * 0.97, "frames missing: \(times.count)", line: line)
        XCTAssertLessThan(zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 1, 0.05, line: line)
    }

    private func stop(_ r: GameRecorder) async -> Result<URL, Error> { await withCheckedContinuation { c in r.stop { c.resume(returning: $0) } } }

    func testARecordingPlaysBackWithItsSound() async throws {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("PS5/partie.mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        recorder.start(to: url)
        play(recorder, seconds: 4, pace: 15_000) // about real time
        let result = await stop(recorder)
        XCTAssertEqual(try result.get(), url)
        XCTAssertLessThanOrEqual(recorder.droppedFrames, 10, "only while the encoder starts")
        try await check(url, seconds: 3.8...4.2, codec: kCMVideoCodecType_H264)
    }

    func testHDRKeepsItsColours() async throws {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("hdr.mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        recorder.start(to: url)
        play(recorder, seconds: 2, hdr: true)
        _ = try await stop(recorder).get()
        try await check(url, seconds: 1.8...2.2, codec: kCMVideoCodecType_HEVC)
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let format = try await track.load(.formatDescriptions)[0]
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    func testReplayKeepsTheLastSecondsAndTheRecordingGoesOn() async throws {
        let recorder = GameRecorder(replaySeconds: 6), url = dir.appendingPathComponent("replay.mp4"), full = dir.appendingPathComponent("full.mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: true)
        recorder.start(to: full)
        play(recorder, seconds: 9)
        let saved: Result<URL, Error> = await withCheckedContinuation { c in recorder.saveReplay(to: url) { c.resume(returning: $0) } }
        _ = try saved.get()
        play(recorder, seconds: 1, from: 1009)
        _ = try await stop(recorder).get()
        try await check(url, seconds: 5.8...7.3, codec: kCMVideoCodecType_H264)
        try await check(full, seconds: 9.7...10.3, codec: kCMVideoCodecType_H264)
    }

    func testNothingIsKeptWhenOff() async {
        let recorder = GameRecorder()
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        play(recorder, seconds: 0.2)
        let saved: Result<URL, Error> = await withCheckedContinuation { c in recorder.saveReplay(to: dir.appendingPathComponent("x.mp4")) { c.resume(returning: $0) } }
        XCTAssertThrowsError(try saved.get())
        let stopped = await stop(recorder)
        XCTAssertThrowsError(try stopped.get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// End of the stream while recording: the file is closed properly, without a stop from the user.
    func testTheEndOfTheStreamClosesTheFile() async throws {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("fin.mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: true)
        recorder.start(to: url)
        play(recorder, seconds: 2)
        let result: Result<URL, Error>? = await withCheckedContinuation { c in recorder.finish { c.resume(returning: $0) } }
        XCTAssertEqual(try result?.get(), url)
        try await check(url, seconds: 1.8...2.2, codec: kCMVideoCodecType_H264)
        let none: Result<URL, Error>? = await withCheckedContinuation { c in recorder.finish { c.resume(returning: $0) } }
        XCTAssertNil(none)
    }

    func testMissingSoundBecomesSilence() {
        var clock = AudioClock()
        let pcm = Data(count: 480 * 4)
        func add(_ t: Double) -> [CMSampleBuffer] { clock.chunks(pcm, frames: 480, sampleRate: 48_000, arrival: t) }
        XCTAssertEqual(add(10).count, 1)
        XCTAssertEqual(add(10.03)[0].presentationTimeStamp.seconds, 10.01, accuracy: 0.0001, "a late packet follows the previous one")
        let gap = add(10.52)
        XCTAssertEqual(gap.count, 2)
        XCTAssertEqual(gap[1].presentationTimeStamp.seconds, 10.52, accuracy: 0.001)
        XCTAssertEqual(gap[0].numSamples, 24_000, accuracy: 5)
        for _ in 0..<30 { _ = add(10.52) }
        XCTAssertTrue(add(10.52 - 0.01).isEmpty, "sound far ahead of the picture is dropped")
    }

    func testVoiceJoinsTheGameSound() {
        func values(_ d: Data) -> [Int16] { d.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } }
        let game = [Int16](repeating: 1_000, count: 960).withUnsafeBytes { Data($0) }
        var m = VoiceMixer(), out = game
        m.add([Int16](repeating: 500, count: 480)); m.mix(into: &out)
        XCTAssertEqual(out, game, "waits for a short reserve")
        for _ in 0..<3 { m.add([Int16](repeating: 500, count: 480)) }
        m.mix(into: &out)
        XCTAssertEqual(Set(values(out)), [1_500], "both ears")
        for _ in 0..<3 { out = game; m.mix(into: &out) }
        out = game; m.mix(into: &out)
        XCTAssertEqual(out, game, "no voice left")
        m.add([Int16](repeating: 32_000, count: 1_920)); out = game; m.mix(into: &out)
        XCTAssertEqual(values(out).max(), 32_767, "loud sounds do not wrap round")
        // A microphone running ahead never puts the voice more than 200 ms late.
        for _ in 0..<100 { m.add([Int16](repeating: 1, count: 480)) }
        var voiced = 0
        for _ in 0..<100 { out = game; m.mix(into: &out); if out != game { voiced += 1 } }
        XCTAssertLessThanOrEqual(voiced, 20)
    }

    func testStereoFromOtherLayouts() {
        XCTAssertEqual(GameRecorder.stereo([5, 6], frames: 2, channels: 1).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }, [5, 5, 6, 6])
        XCTAssertEqual(GameRecorder.stereo([1, 2, 3, 4, 5, 6, 7, 8], frames: 2, channels: 4).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }, [1, 2, 5, 6])
    }

    /// DS_BENCH=1: processor time and fidelity of a 1080p60 recording, in real time.
    func testCostOfRecording() async throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] != nil else { throw XCTSkip("set DS_BENCH") }
        func cpu() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r); return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6 }
        // Fine texture that slides, harder to encode than flat colours.
        let pictures: [CVPixelBuffer] = (0..<24).map { k in
            let b = frame(k, width: 1920, height: 1080)
            CVPixelBufferLockBaseAddress(b, [])
            let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
            for y in 0..<1080 { for x in 0..<1920 {
                let u = x + k * 6
                base[y * stride + x] = UInt8(clamping: 125 + Int(45 * sin(Double(u) / 9) * cos(Double(y) / 13)) + ((u &* 2654435761 ^ y &* 40503) >> 7 & 15))
            } }
            CVPixelBufferUnlockBaseAddress(b, [])
            return b
        }
        func run(_ recorder: GameRecorder?) -> Double {
            let start = CACurrentMediaTime(), before = cpu()
            for i in 0..<600 {
                let due = start + Double(i) / 60
                let wait = due - CACurrentMediaTime(); if wait > 0 { usleep(UInt32(wait * 1e6)) }
                recorder?.appendVideo(pictures[i % 24], receivedAt: due, slots: 1, isHDR: false)
            }
            return (cpu() - before) / (CACurrentMediaTime() - start) * 100
        }
        let idle = run(nil), recorder = GameRecorder(), url = dir.appendingPathComponent("bench.mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: true)
        let replay = run(recorder)
        recorder.start(to: url)
        let both = run(recorder)
        _ = try await stop(recorder).get()
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let asset = AVURLAsset(url: url), track = try await asset.loadTracks(withMediaType: .video)[0], reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output); reader.startReading()
        var psnr: [Double] = [], n = 0
        while let sample = output.copyNextSampleBuffer(), n < 200 {
            guard let image = sample.imageBuffer else { continue }
            n += 1
            guard n % 40 == 0 else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            let a = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self), sa = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let best = pictures.map { p -> Double in
                CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
                let b = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), sb = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
                var sum = 0, c = 0
                for y in stride(from: 0, to: 1080, by: 9) { for x in stride(from: 0, to: 1920, by: 5) { let d = Int(a[y * sa + x]) - Int(b[y * sb + x]); sum += d * d; c += 1 } }
                return 10 * log10(65025 / max(Double(sum) / Double(c), 0.001))
            }.max()!
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            psnr.append(best)
        }
        print(String(format: "BENCH cpu: %.1f %% seul, %.1f %% avec 30 s, %.1f %% avec 30 s + vidéo • perdues %ld • %.1f Mb/s • PSNR %.1f dB",
                     idle, replay, both, recorder.droppedFrames, Double(size) * 8 / 10 / 1e6, psnr.reduce(0, +) / Double(max(psnr.count, 1))))
    }

    /// The option turned off and on again while frames are still in the encoder: recording must go on working.
    func testRecordingSurvivesManyInterruptions() async throws {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("suite.mp4"), pictures = (0..<4).map { frame($0 * 10) }
        for round in 0..<30 {
            recorder.prepare(streamFPS: 60, keepsReplay: true)
            for i in 0..<5 { recorder.appendVideo(pictures[i % 4], receivedAt: Double(round * 10) + Double(i) / 60, slots: 1, isHDR: false) }
            if round % 2 == 0 { usleep(2_000) }
            recorder.setKeepsReplay(false)
            usleep(20_000)
        }
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(recorder.waitingFrames, 0, "every frame handed over has come back")
        recorder.start(to: url)
        play(recorder, seconds: 1)
        let saved = await stop(recorder)
        XCTAssertEqual(try saved.get(), url)
        let length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertGreaterThan(length, 0.7)
    }
}

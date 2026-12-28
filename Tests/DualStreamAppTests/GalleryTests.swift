import XCTest
import AVFoundation
import AVKit
import CoreImage
import SwiftUI
import DualStreamKit
@testable import DualStream

@MainActor
final class GalleryTests: XCTestCase {
    private var dir: URL!
    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-gal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: Files

    private func touch(_ path: String) throws {
        let url = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
    }

    func testOnlyCapturesAreListedNewestFirst() throws {
        for path in ["PS5 salon/Photos/PS5 salon 2026-12-19 à 10.41.32.png", "PS5 salon/Vidéos/PS5 salon 2026-12-20 à 09.00.00.mp4",
                     "PS5 salon/Clips/PS5 salon 2026-12-21 à 09.00.00 (2).mp4", "PS4/Videos/PS4 2026-12-18 at 08.00.00.mp4",
                     "PS5 salon/PS5 salon 2026-12-01 à 10.00.00.png", // saved before the three folders existed
                     "PS5 salon/Photos/notes.txt", "PS5 salon/vacances.png", "Vacances/plage.png", "seule.png", "PS4/Photos/.cachee.png"] { try touch(path) }
        let items = CaptureLibrary.scan(dir)
        XCTAssertEqual(items.map(\.kind), [.clip, .video, .photo, .video, .photo])
        XCTAssertEqual(items.map(\.console), ["PS5 salon", "PS5 salon", "PS5 salon", "PS4", "PS5 salon"])
        XCTAssertEqual(GalleryView.shown(items, console: "PS4", kind: nil).count, 1)
        XCTAssertEqual(GalleryView.shown(items, console: "PS5 salon", kind: .photo).count, 2)
        XCTAssertTrue(CaptureLibrary.scan(dir.appendingPathComponent("absent")).isEmpty)
        // The video being written now cannot be opened yet.
        let start = try XCTUnwrap(CaptureLibrary.dateInName(items[1].url))
        XCTAssertFalse(CaptureLibrary.scan(dir, recordingSince: start.addingTimeInterval(0.4)).contains { $0.url.lastPathComponent == items[1].url.lastPathComponent })
    }

    func testEveryNameDualStreamWritesIsUnderstood() {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        for name in [ScreenshotWriter.fileName(console: "PS5 2", date: date, isHDR: true), "PS5 2 " + ScreenshotWriter.fileName(console: "x", date: date, isHDR: false)] {
            XCTAssertEqual(CaptureLibrary.dateInName(URL(fileURLWithPath: "/" + name)), date, name)
        }
    }

    func testTheNextCaptureIsShownAfterADeletion() {
        let all = (0..<4).map { CaptureItem(url: URL(fileURLWithPath: "/\($0)"), kind: .photo, console: "x", date: .distantPast) }
        XCTAssertEqual(GalleryView.selection(nil, before: [], after: all), all[0], "page opened")
        XCTAssertEqual(GalleryView.selection(all[2], before: all, after: [all[0], all[2]]), all[2], "still there")
        XCTAssertEqual(GalleryView.selection(all[1], before: all, after: [all[0], all[2], all[3]]), all[2])
        XCTAssertEqual(GalleryView.selection(all[3], before: all, after: [all[0], all[1]]), all[1], "it was the last one")
        XCTAssertNil(GalleryView.selection(all[0], before: [all[0]], after: []))
    }

    func testTheMosaicHasNoHole() {
        let all = (0..<40).map { CaptureItem(url: URL(fileURLWithPath: "/\($0)"), kind: .photo, console: "x", date: .distantPast) }
        func shape(_ n: Int) -> [Int] { MosaicRow.rows(of: Array(all.prefix(n))).map(\.items.count) }
        XCTAssertEqual([0, 1, 2, 3, 4, 5, 6, 7, 8].map(shape), [[], [1], [2], [3], [2, 2], [3, 2], [3, 3], [3, 2, 2], [3, 3, 2]])
        for n in 0...40 {
            let rows = MosaicRow.rows(of: Array(all.prefix(n)))
            XCTAssertEqual(rows.flatMap(\.items), Array(all.prefix(n)), "all of them, in order")
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
            XCTAssertTrue(rows.dropFirst().allSatisfy { !$0.isLarge && $0.items.count > 1 })
        }
    }

    func testTrimRangeKeepsASecond() {
        var r = TrimRange(start: 0, end: 10)
        r.moveStart(to: 12); XCTAssertEqual(r.start, 9)
        r.moveStart(to: -3); XCTAssertEqual(r.start, 0)
        r.moveStart(to: 4); r.moveEnd(to: 2, duration: 10); XCTAssertEqual(r.end, 5)
        r.moveEnd(to: 40, duration: 10); XCTAssertEqual(r.end, 10)
        var short = TrimRange(start: 0, end: 0.5)
        short.moveStart(to: 0.4); short.moveEnd(to: 0.1, duration: 0.5)
        XCTAssertEqual(short, TrimRange(start: 0, end: 0.5))
    }

    // MARK: Cutting

    /// Brightness tells the second; the left third is dark and the right one bright.
    private func frame(second: Int, hdr: Bool) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let w = 1280, h = 720
        CVPixelBufferCreate(nil, w, h, hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &out)
        let b = out!
        CVPixelBufferLockBaseAddress(b, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(b, plane) {
                for x in 0..<w {
                    let v = plane == 1 ? 128 : (x < w / 3 ? 20 : x > w * 2 / 3 ? 230 : 60 + second * 20)
                    if hdr { (base + y * stride).assumingMemoryBound(to: UInt16.self)[x] = UInt16(v * 4) << 6 }
                    else { (base + y * stride).assumingMemoryBound(to: UInt8.self)[x] = UInt8(v) }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    private func movie(seconds: Int, hdr: Bool = false) async throws -> URL {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("PS5/Vidéos/PS5 2026-12-20 à 09.00.0\(hdr ? 1 : 0).mp4")
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        recorder.start(to: url)
        let pictures = (0..<seconds).map { frame(second: $0, hdr: hdr) }
        let tone = [Int16](repeating: 500, count: 1600)
        for i in 0..<seconds * 60 {
            recorder.appendVideo(pictures[i / 60], receivedAt: 1000 + Double(i) / 60, slots: 1, isHDR: hdr)
            recorder.appendAudio(tone, frames: 800, channels: 2, sampleRate: 48_000, receivedAt: 1000 + Double(i) / 60)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let result: Result<URL, Error> = await withCheckedContinuation { c in recorder.stop { c.resume(returning: $0) } }
        return try result.get()
    }

    /// Brightness 0...255 at a place of the picture shown at `seconds`.
    private func brightness(_ url: URL, at seconds: Double, x: Double, y: Double = 0.5) async throws -> (Int, CGSize) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let color = try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: Int(Double(image.width) * x), y: Int(Double(image.height) * y))?.usingColorSpace(.sRGB))
        return (Int(color.greenComponent * 255), CGSize(width: image.width, height: image.height))
    }

    private func edit(_ start: Double, _ end: Double, _ format: VideoEdit.Format, _ framing: VerticalFraming = .init()) -> VideoEdit {
        var edit = VideoEdit(duration: end)
        edit.pieces[0].start = start
        (edit.format, edit.framing) = (format, framing)
        return edit
    }

    func testACutStartsAndEndsWhereItWasShown() async throws {
        let source = try await movie(seconds: 5), asset = AVURLAsset(url: source)
        let before = try Data(contentsOf: source)
        let tracks = try await asset.loadTracks(withMediaType: .video), track = try XCTUnwrap(tracks.first)
        let start = VideoEditor.keyframe(before: 2.6, in: track)
        XCTAssertLessThanOrEqual(start, 2.6); XCTAssertGreaterThan(start, 1.5)
        let output = CaptureLibrary.copyURL(of: source, suffix: "(coupé)")
        try await VideoEditor.export(source, edit(start, 4, .original), as: output)
        let copy = AVURLAsset(url: output), duration = try await copy.load(.duration).seconds
        XCTAssertEqual(duration, 4 - start, accuracy: 0.1)
        let audio = try await copy.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
        for t in [0.05, duration - 0.1] {
            let kept = try await brightness(output, at: t, x: 0.5).0, original = try await brightness(source, at: start + t, x: 0.5).0
            XCTAssertEqual(kept, original, accuracy: 2, "at \(t)")
        }
        XCTAssertEqual(try Data(contentsOf: source), before, "the original is untouched")
        XCTAssertNotEqual(CaptureLibrary.copyURL(of: source, suffix: "(coupé)"), output)
        XCTAssertEqual(CaptureLibrary.scan(dir).count, 2, "the copy joins the gallery")
    }

    func testVerticalCopy() async throws {
        let source = try await movie(seconds: 3)
        var framing = VerticalFraming()
        for (position, low, high) in [(0.0, 0, 45), (1.0, 205, 255)] {
            framing.position = position
            let output = CaptureLibrary.copyURL(of: source, suffix: "(vertical)")
            try await VideoEditor.export(source, edit(0, 2, .vertical, framing), as: output)
            let (value, size) = try await brightness(output, at: 0.5, x: 0.5)
            XCTAssertEqual(size, VerticalFraming.size)
            XCTAssertTrue((low...high).contains(value), "\(position): \(value)")
            let copy = AVURLAsset(url: output), video = try await copy.loadTracks(withMediaType: .video)[0]
            let format = try await video.load(.formatDescriptions)[0], fps = try await video.load(.nominalFrameRate), rate = try await video.load(.estimatedDataRate)
            print("MESURE vertical", CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 ? "H264" : "autre", fps, "i/s", Int(rate / 1000), "kb/s")
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_H264)
            XCTAssertEqual(fps, 60, accuracy: 2)
        }
        framing.style = .whole
        let output = CaptureLibrary.copyURL(of: source, suffix: "(vertical)")
        try await VideoEditor.export(source, edit(0, 2, .vertical, framing), as: output)
        let left = try await brightness(output, at: 0.5, x: 0.1).0, right = try await brightness(output, at: 0.5, x: 0.9).0
        XCTAssertLessThan(left, 45); XCTAssertGreaterThan(right, 205)
    }

    /// The blurred background of the preview follows the video: paused, moved by hand and playing, as in the copy.
    func testTheBlurredBackgroundMovesWithTheVideo() async throws {
        for hdr in [false, true] {
            let source = try await movie(seconds: 3, hdr: hdr), copy = CaptureLibrary.copyURL(of: source, suffix: "(fond)")
            try await VideoEditor.export(source, edit(0, 3, .vertical, VerticalFraming(style: .whole)), as: copy)
            let player = AVPlayer(url: source)
            player.isMuted = true
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ZStack { LiveBackdrop(player: player); VideoSurface(player: player) })
            window.orderFrontRegardless()
            func find(_ v: NSView) -> LiveBackdrop.Surface? { (v as? LiveBackdrop.Surface) ?? v.subviews.lazy.compactMap(find).first }
            func middle() throws -> Int {
                let image = try XCTUnwrap(find(window.contentView!)?.layer?.contents) as! CGImage
                return Int((try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 10)?.usingColorSpace(.sRGB))).greenComponent * 255)
            }
            try await Task.sleep(nanoseconds: 700_000_000)
            var seen = [try middle()]
            for t in [1.5, 2.5, 0.5] {
                await player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                try await Task.sleep(nanoseconds: 300_000_000)
                seen.append(try middle())
                let exported = try await brightness(copy, at: t, x: 0.5, y: 0.1).0
                XCTAssertEqual(Double(seen.last!), Double(exported), accuracy: hdr ? 12 : 8, "hdr \(hdr), \(t) s")
            }
            let surface = try XCTUnwrap(find(window.contentView!)), before = surface.drawn
            // From the dark second one into the brighter second two.
            await player.seek(to: CMTime(seconds: 1.6, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
            // One second of the video, not of the clock: after many videos the player can take a while to start.
            for _ in 0..<400 where player.currentTime().seconds < 2.6 { try await Task.sleep(nanoseconds: 10_000_000) }
            player.pause()
            XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 2.6, "the video plays")
            print("FOND hdr", hdr, seen, "images en 1 s :", surface.drawn - before)
            XCTAssertGreaterThan(surface.drawn - before, 10)
            XCTAssertEqual(Double(try middle()), Double(seen[2]), accuracy: 8)
            window.close()
        }
    }

    func testVerticalCopyOfAnHDRGameHasOrdinaryColours() async throws {
        let source = try await movie(seconds: 2, hdr: true), output = CaptureLibrary.copyURL(of: source, suffix: "(vertical)")
        try await VideoEditor.export(source, edit(0, 2, .vertical), as: output)
        let track = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)[0], format = try await track.load(.formatDescriptions)[0]
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
        print("MESURE HDR vertical codec", CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 ? "H264" : "HEVC")
    }

    // MARK: Editing

    func testPiecesAreCutAndRemoved() {
        var e = VideoEdit(duration: 10)
        XCTAssertFalse(e.isChanged(duration: 10))
        XCTAssertFalse(e.canCut(at: 0.5)); XCTAssertFalse(e.canCut(at: 9.5))
        e.cut(at: 4); e.cut(at: 6)
        XCTAssertEqual(e.pieces, [.init(start: 0, end: 4), .init(start: 4, end: 6), .init(start: 6, end: 10)])
        XCTAssertFalse(e.isChanged(duration: 10), "a cut alone removes nothing")
        XCTAssertEqual(e.kept, [.init(start: 0, end: 10)])
        XCTAssertEqual(e.piece(at: 5), 1); XCTAssertEqual(e.piece(at: 10), 2)
        e.remove(1)
        XCTAssertTrue(e.isChanged(duration: 10))
        XCTAssertEqual(e.length, 8); XCTAssertEqual(e.piece(at: 4.2), 0); XCTAssertEqual(e.piece(at: 5.8), 1)
        e.moveEnd(0, to: 9, duration: 10); XCTAssertEqual(e.pieces[0].end, 6, "not over the next piece")
        e.moveStart(1, to: 0); XCTAssertEqual(e.pieces[1].start, 6)
        e.speed = 2; XCTAssertEqual(e.length, 5)
        e.remove(0); e.remove(0); XCTAssertEqual(e.pieces.count, 1, "never empty")
    }

    private func loudness(_ url: URL, from: Double, to: Double) async throws -> Double {
        let asset = AVURLAsset(url: url), track = try await asset.loadTracks(withMediaType: .audio)[0], reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600))
        reader.startReading()
        var sum = 0.0, count = 0.0
        while let buffer = output.copyNextSampleBuffer(), let block = buffer.dataBuffer {
            for sample in try block.dataBytes().withUnsafeBytes({ Array($0.bindMemory(to: Int16.self)) }) { sum += abs(Double(sample)); count += 1 }
        }
        return count > 0 ? sum / count : 0
    }

    func testTheMiddleIsRemoved() async throws {
        for hdr in [false, true] {
            let source = try await movie(seconds: 6, hdr: hdr), track = try await AVURLAsset(url: source).loadTracks(withMediaType: .video)[0]
            var e = VideoEdit(duration: 6)
            let a = VideoEditor.keyframe(before: 2.1, in: track), b = VideoEditor.keyframe(before: 4.1, in: track)
            e.cut(at: a); e.cut(at: b); e.remove(1)
            let output = CaptureLibrary.copyURL(of: source, suffix: "(coupé)")
            try await VideoEditor.export(source, e, as: output)
            let copy = AVURLAsset(url: output), duration = try await copy.load(.duration).seconds, video = try await copy.loadTracks(withMediaType: .video)[0]
            XCTAssertEqual(duration, e.length, accuracy: 0.1)
            let format = try await video.load(.formatDescriptions)[0], original = try await track.load(.formatDescriptions)[0]
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), CMFormatDescriptionGetMediaSubType(original), "the same kind of video")
            for (t, from) in [(a - 0.3, a - 0.3), (a + 0.3, b + 0.3), (duration - 0.3, b + duration - 0.3 - a)] {
                let kept = try await brightness(output, at: t, x: 0.5).0, shown = try await brightness(source, at: from, x: 0.5).0
                XCTAssertEqual(Double(kept), Double(shown), accuracy: 3, "hdr \(hdr), \(t)")
            }
            let sound = try await loudness(output, from: a + 0.2, to: a + 0.8)
            XCTAssertGreaterThan(sound, 300)
        }
    }

    /// The badge is on what was changed, whatever was changed, and never on a capture nor on an untouched copy.
    func testOnlyAChangedVideoHasTheBadge() async throws {
        /// The background of the badge, on a picture that is white there.
        func isBadged(_ image: CGImage) throws -> Bool {
            let f = Watermark.frame(in: CGSize(width: image.width, height: image.height)), picture = NSBitmapImageRep(cgImage: image)
            let c = try XCTUnwrap(picture.colorAt(x: Int(f.maxX - f.height * 0.25), y: Int(f.midY))?.usingColorSpace(.sRGB))
            return c.greenComponent < 0.7
        }
        func first(_ url: URL) async throws -> CGImage {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            return try await g.image(at: CMTime(seconds: 0.4, preferredTimescale: 600)).image
        }
        for hdr in [false, true] {
            let source = try await movie(seconds: 3, hdr: hdr), track = try await AVURLAsset(url: source).loadTracks(withMediaType: .video)[0]
            let recorded = try await first(source)
            XCTAssertFalse(try isBadged(recorded), "a recording has none")
            func copy(_ change: (inout VideoEdit) -> Void) async throws -> URL {
                var e = VideoEdit(duration: 3)
                change(&e)
                let url = CaptureLibrary.copyURL(of: source, suffix: "(essai)")
                try await VideoEditor.export(source, e, as: url)
                return url
            }
            let changes: [(String, (inout VideoEdit) -> Void)] = [("cut", { $0.pieces[0].end = 2 }), ("muted", { $0.isMuted = true }), ("filter", { $0.filter = .vivid }), ("vertical", { $0.format = .vertical; $0.framing.position = 1 }), ("light", { $0.pieces[0].end = 2; $0.output = .light })]
            for (name, change) in changes {
                let url = try await copy(change), picture = try await first(url)
                XCTAssertTrue(try isBadged(picture), "\(name), hdr \(hdr)")
                if let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] { try NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/badge-video-\(name)-\(hdr).png")) }
                if name == "cut" {
                    let now = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0].load(.formatDescriptions)[0], old = try await track.load(.formatDescriptions)[0]
                    for key in [kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_ColorPrimaries] {
                        XCTAssertEqual(CMFormatDescriptionGetExtension(now, extensionKey: key) as? String, CMFormatDescriptionGetExtension(old, extensionKey: key) as? String, "hdr \(hdr)")
                    }
                }
            }
            let light = try await first(try await copy { $0.output = .light })
            XCTAssertFalse(try isBadged(light), "another kind of file is not a change")
            let frame = try await VideoEditor.picture(of: source, VideoEdit(duration: 3), at: 0.4)
            XCTAssertFalse(try isBadged(frame), "a photo taken from an untouched video")
        }
    }

    func testSpeed() async throws {
        let source = try await movie(seconds: 4)
        for speed in [0.5, 2, 4] {
            var e = VideoEdit(duration: 4)
            e.speed = speed
            let output = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
            try await VideoEditor.export(source, e, as: output)
            let copy = AVURLAsset(url: output), duration = try await copy.load(.duration).seconds
            let fps = try await copy.loadTracks(withMediaType: .video)[0].load(.nominalFrameRate)
            XCTAssertEqual(duration, 4 / speed, accuracy: 0.15)
            XCTAssertLessThanOrEqual(fps, 61, "\(speed)")
            for t in [0.5, 2.5, 3.5] {
                let kept = try await brightness(output, at: t / speed, x: 0.5).0, shown = try await brightness(source, at: t, x: 0.5).0
                XCTAssertEqual(Double(kept), Double(shown), accuracy: 6, "\(speed), \(t)")
            }
            let sound = try await loudness(output, from: 0.3 / speed, to: 3.5 / speed)
            print("MESURE vitesse", speed, duration, fps, "son", sound)
            XCTAssertGreaterThan(sound, 100, "the sound is still there")
        }
    }

    func testSound() async throws {
        let source = try await movie(seconds: 4), original = try await loudness(source, from: 1.5, to: 2.5)
        for volume in [0.5, 2] {
            var e = VideoEdit(duration: 4)
            (e.volume, e.fades) = (volume, true)
            let output = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
            try await VideoEditor.export(source, e, as: output)
            let middle = try await loudness(output, from: 1.5, to: 2.5), start = try await loudness(output, from: 0, to: 0.2), end = try await loudness(output, from: 3.75, to: 3.9)
            print("MESURE son", original, volume, middle, start, end)
            XCTAssertEqual(middle / original, volume, accuracy: 0.1)
            XCTAssertLessThan(start, middle * 0.3); XCTAssertLessThan(end, middle * 0.4)
        }
        var e = VideoEdit(duration: 4)
        e.isMuted = true
        let output = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        try await VideoEditor.export(source, e, as: output)
        let sounds = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
        XCTAssertTrue(sounds.isEmpty)
    }

    func testAnHDRGameKeepsItsColoursWhenOnlyTheSoundChanges() async throws {
        let source = try await movie(seconds: 2, hdr: true), output = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        var e = VideoEdit(duration: 2)
        e.volume = 0.5
        try await VideoEditor.export(source, e, as: output)
        var transfers: [String?] = []
        for url in [source, output] {
            let format = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0].load(.formatDescriptions)[0]
            transfers.append(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String)
        }
        XCTAssertNotNil(transfers[0]); XCTAssertEqual(transfers[0], transfers[1])
    }

    func testPictureSquareAndTitle() async throws {
        let source = try await movie(seconds: 2), before = try await brightness(source, at: 0.5, x: 0.5).0
        func copy(_ change: (inout VideoEdit) -> Void) async throws -> URL {
            var e = VideoEdit(duration: 2)
            change(&e)
            let output = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
            try await VideoEditor.export(source, e, as: output)
            return output
        }
        let same = try await brightness(try await copy { $0.look.color = 0.99 }, at: 0.5, x: 0.5).0
        XCTAssertEqual(Double(same), Double(before), accuracy: 6)
        let lighter = try await brightness(try await copy { $0.look.light = 1.3 }, at: 0.5, x: 0.5).0
        print("MESURE lumière", before, same, lighter)
        XCTAssertGreaterThan(lighter, before + 20)
        let square = try await brightness(try await copy { $0.format = .square }, at: 0.5, x: 0.5).1
        XCTAssertEqual(square, VerticalFraming.square)

        for place in VideoText.Place.allCases {
            let titled = try await copy { $0.texts = [VideoText(start: 0, end: 2, text: "HHHHHHHHHH", place: place)]; $0.look.light = 0.5 }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: titled))
            let image = NSBitmapImageRep(cgImage: try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image)
            // White letters on the dark left side, by thirds from the top.
            let white = (0..<3).map { third in
                stride(from: image.pixelsHigh * third / 3, to: image.pixelsHigh * (third + 1) / 3, by: 3).reduce(0) { sum, y in
                    sum + stride(from: image.pixelsWide / 4, to: image.pixelsWide / 2, by: 3).filter { (image.colorAt(x: $0, y: y)?.greenComponent ?? 0) > 0.9 }.count
                }
            }
            let expected = place == .top ? 0 : place == .middle ? 1 : 2
            XCTAssertGreaterThan(white[expected], 20, "\(place) \(white)")
            for third in 0..<3 where third != expected { XCTAssertEqual(white[third], 0, "\(place) \(white)") }
        }
    }

    // MARK: Zoom, texts, filters, hidden parts

    private func export(_ source: URL, _ seconds: Double, _ change: (inout VideoEdit) -> Void) async throws -> URL {
        var e = VideoEdit(duration: seconds)
        change(&e)
        let output = e.output == .gif ? try CaptureLibrary.pictureURL(of: source, at: 0, type: "gif") : CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        try await VideoEditor.export(source, e, as: output)
        return output
    }

    private func image(_ url: URL, at seconds: Double) async throws -> NSBitmapImageRep {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        return NSBitmapImageRep(cgImage: try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image)
    }
    /// Red, green and blue 0...255; `x`, `y`: 0...1 from the top left corner.
    private func colour(_ image: NSBitmapImageRep, _ x: Double, _ y: Double) -> [Double] {
        let c = image.colorAt(x: Int(x * Double(image.pixelsWide - 1)), y: Int(y * Double(image.pixelsHigh - 1)))?.usingColorSpace(.sRGB)
        return [c?.redComponent, c?.greenComponent, c?.blueComponent].map { Double($0 ?? 0) * 255 }
    }

    func testTimesGoFromTheOriginalToTheCopyAndBack() {
        var e = VideoEdit(duration: 10)
        (e.pieces, e.speed) = ([.init(start: 1, end: 3), .init(start: 6, end: 8)], 2)
        XCTAssertEqual([0, 1, 2, 3, 5, 6, 7, 9].map(e.copyTime), [0, 0, 0.5, 1, 1, 1, 1.5, 2])
        XCTAssertEqual([0, 0.5, 1, 1.5, 2].map(e.originalTime), [1, 2, 6, 7, 8])
        XCTAssertEqual(e.length, 2)
    }

    func testMomentsComeAndGoSmoothly() {
        let zoom = VideoZoom(start: 2, end: 5)
        XCTAssertEqual([1.9, 2, 3, 4, 5, 5.1].map { zoom.presence(at: $0, ramp: 0.7, duration: 10) }, [0, 0, 1, 1, 0, 0])
        let steps = stride(from: 2.0, through: 2.7, by: 1 / 60).map { zoom.presence(at: $0, ramp: 0.7, duration: 10) }
        let moves = zip(steps.dropFirst(), steps).map { $0 - $1 }
        XCTAssertTrue(moves.allSatisfy { $0 >= 0 && $0 < 0.05 }, "\(moves)")
        XCTAssertLessThan(moves[0], 0.002, "no jolt"); XCTAssertLessThan(moves.last!, 0.01)
        let all = VideoText(start: 0, end: 10)
        XCTAssertEqual([0, 5, 10, 10.02].map { all.presence(at: $0, ramp: 0.3, duration: 10) }, [1, 1, 1, 1], "nothing at the two ends of the video")
        let blur = VideoBlur(start: 2, end: 5)
        XCTAssertEqual([2, 3, 5].map { blur.strength(at: $0, ramp: 0.25, duration: 10) }, [1, 1, 1], "hidden during the whole moment")
    }

    func testZoomsNeverOverlap() throws {
        var e = VideoEdit(duration: 10)
        let a = try XCTUnwrap(e.addZoom(at: 2, length: 3)), b = try XCTUnwrap(e.addZoom(at: 6, length: 3))
        XCTAssertFalse(e.canZoom(at: 3)); XCTAssertNil(e.addZoom(at: 7, length: 1))
        var first = e.zooms[0]
        first.move(to: 5, duration: 10); e.place(first)
        XCTAssertEqual(e.zooms[0].start, 3, accuracy: 0.001); XCTAssertEqual(e.zooms[0].end, 6, accuracy: 0.001)
        first = e.zooms[0]; first.moveEnd(to: 9, duration: 10); e.place(first)
        XCTAssertEqual(e.zooms[0].end, 6, accuracy: 0.001)
        XCTAssertEqual(e.zooms.map(\.id), [a, b])
        let c = e.addZoom(at: 9.2, length: 3)
        XCTAssertNotNil(c); XCTAssertEqual(e.zooms.last?.end, 10)
        XCTAssertGreaterThanOrEqual(e.zooms[2].start, e.zooms[1].end - 0.001)
        e.zooms = [VideoZoom(start: 0, end: 10, x: 0, y: 1, scale: 4)]
        XCTAssertEqual(e.view(at: 5), CGRect(x: 0, y: 0.75, width: 0.25, height: 0.25), "never outside of the picture")
    }

    func testZoom() async throws {
        let source = try await movie(seconds: 4)
        let copy = try await export(source, 4) { $0.zooms = [VideoZoom(start: 1, end: 3, x: 0.1, y: 0.5, scale: 3)] }
        // The dark left third fills the picture while it is close.
        for (t, isClose) in [(0.5, false), (2.0, true), (3.5, false)] {
            let edited = try await image(copy, at: t), original = try await image(source, at: t)
            XCTAssertEqual(edited.pixelsWide, original.pixelsWide)
            if isClose { XCTAssertLessThan(colour(edited, 0.9, 0.5)[1], 45, "\(t)") } else { XCTAssertEqual(colour(edited, 0.9, 0.5)[1], colour(original, 0.9, 0.5)[1], accuracy: 6, "\(t)") }
        }
        // The dark edge goes to the right without a jump.
        var edges: [Int] = []
        for i in 0..<14 {
            let line = try await image(copy, at: 1 + Double(i) * 0.05)
            edges.append((0..<line.pixelsWide).first { (line.colorAt(x: $0, y: line.pixelsHigh / 2)?.greenComponent ?? 0) > 0.2 } ?? line.pixelsWide)
        }
        print("MESURE zoom", edges)
        XCTAssertTrue(zip(edges.dropFirst(), edges).allSatisfy { $0 >= $1 - 2 }); XCTAssertGreaterThan(Set(edges).count, 7)
    }

    func testAHiddenPartIsBlurredWhereAndWhenItWasAsked() async throws {
        let source = try await movie(seconds: 4)
        for style in VideoBlur.Style.allCases {
            // Over the edge between the dark third and the middle, in the upper half.
            let copy = try await export(source, 4) { $0.blurs = [VideoBlur(start: 1, end: 3, frame: CGRect(x: 0.23, y: 0.1, width: 0.2, height: 0.3), style: style)] }
            /// Difference between the two sides of the edge.
            func step(_ url: URL, _ t: Double, _ y: Double) async throws -> Double { let i = try await image(url, at: t); return abs(colour(i, 0.34, y)[1] - colour(i, 0.325, y)[1]) }
            let hidden = try await step(copy, 2, 0.25), under = try await step(copy, 2, 0.7), before = try await step(copy, 0.4, 0.25), original = try await step(source, 2, 0.25), first = try await step(copy, 1.02, 0.25)
            print("MESURE flou", style, hidden, first, "dessous", under, "avant", before, "original", original)
            XCTAssertEqual(under, original, accuracy: 6); XCTAssertGreaterThan(before, 20)
            if style == .blur { XCTAssertLessThan(hidden, original * 0.5); XCTAssertLessThan(first, before * 0.5, "hidden from the very first image") } else {
                // The square takes the mean of what it covers, on both sides of the edge.
                let square = colour(try await image(copy, at: 2), 0.331, 0.25)[1], dark = colour(try await image(source, at: 2), 0.331, 0.25)[1]
                XCTAssertGreaterThan(square, dark + 20)
            }
        }
    }

    func testTextsHaveTheirOwnMomentAndColour() async throws {
        let source = try await movie(seconds: 4)
        let copy = try await export(source, 4) {
            $0.look.light = 0.6
            $0.texts = [VideoText(start: 0, end: 1.5, text: "HHHHHH", place: .top, color: .red), VideoText(start: 2, end: 4, text: "HHHHHH", place: nil, x: 0.2, y: 0.8, size: .large, color: .green)]
        }
        func count(_ t: Double, _ part: ClosedRange<Double>, _ test: ([Double]) -> Bool) async throws -> Int {
            let i = try await image(copy, at: t)
            return stride(from: part.lowerBound, through: part.upperBound, by: 0.01).reduce(0) { sum, y in sum + stride(from: 0.0, through: 1, by: 0.004).filter { test(colour(i, $0, y)) }.count }
        }
        let isRed: ([Double]) -> Bool = { $0[0] > 180 && $0[1] < 120 }, isGreen: ([Double]) -> Bool = { $0[1] > 150 && $0[0] < 130 }
        let red = [try await count(0.7, 0...0.3, isRed), try await count(1.8, 0...0.3, isRed), try await count(3, 0...0.3, isRed)]
        let green = [try await count(0.7, 0.6...1, isGreen), try await count(1.8, 0.6...1, isGreen), try await count(3, 0.6...1, isGreen)]
        print("MESURE textes", red, green)
        XCTAssertGreaterThan(red[0], 30); XCTAssertEqual(red[1], 0); XCTAssertEqual(red[2], 0)
        XCTAssertEqual(green[0], 0); XCTAssertEqual(green[1], 0); XCTAssertGreaterThan(green[2], 60)
    }

    func testFilters() async throws {
        let source = try await movie(seconds: 2), before = colour(try await image(source, at: 0.5), 0.5, 0.5)
        var seen: [VideoFilter: [Double]] = [:]
        for filter in VideoFilter.allCases where filter != .none { seen[filter] = colour(try await image(try await export(source, 2) { $0.filter = filter }, at: 0.5), 0.5, 0.5) }
        print("MESURE filtres", before, seen)
        XCTAssertGreaterThan(seen[.warm]![0], seen[.warm]![2] + 8); XCTAssertGreaterThan(seen[.cold]![2], seen[.cold]![0] + 5)
        let half = colour(try await image(try await export(source, 2) { $0.filter = .warm; $0.filterAmount = 0.5 }, at: 0.5), 0.5, 0.5)
        XCTAssertLessThan(half[0] - half[2], seen[.warm]![0] - seen[.warm]![2]); XCTAssertGreaterThan(half[0] - half[2], 2)
        XCTAssertEqual(seen.count, 19); XCTAssertEqual(Set(seen.values.map { $0.map { Int($0) } }).count, 19, "each has its own colours")
        // From one to the other in small steps, never from one image to the next.
        let picture = CIImage(color: CIColor(red: 0.5, green: 0.3, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8)), live = LivePaint()
        var e = VideoEdit(duration: 1)
        e.filter = .noir
        live.show(VideoPaint(e), isSmooth: true)
        var reds: [Double] = []
        for _ in 0..<32 {
            reds.append(colour(NSBitmapImageRep(ciImage: live.apply(to: picture, at: 0)), 0.5, 0.5)[0])
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        print("MESURE fondu de filtre", reds.map { Int($0) })
        XCTAssertFalse(live.isMoving); XCTAssertGreaterThan(Set(reds.map { Int($0) }).count, 6)
        XCTAssertLessThan(zip(reds.dropFirst(), reds).map { abs($0 - $1) }.max()!, abs(reds[0] - reds.last!) * 0.45)
    }

    /// Each setting does what its name says, on known colours.
    func testLookSettings() {
        func paint(_ red: Double, _ green: Double, _ blue: Double, x: Double = 0.5, _ change: (inout VideoLook) -> Void) -> [Double] {
            var e = VideoEdit(duration: 1)
            change(&e.look)
            let picture = CIImage(color: CIColor(red: red, green: green, blue: blue, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 90))
            let out = VideoPaint(e).apply(to: picture, at: 0)
            XCTAssertEqual(out.extent, picture.extent)
            let made = CIContext().createCGImage(out, from: picture.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
            let bytes = made.dataProvider!.data! as Data, at = Int(x * 90) * made.bytesPerRow + Int(x * 160) * 4
            return (0..<3).map { Double(bytes[at + $0]) }
        }
        let dark = paint(0.2, 0.2, 0.2) { _ in }[0], bright = paint(0.8, 0.8, 0.8) { _ in }[0], black = paint(0, 0, 0) { _ in }[0]
        XCTAssertEqual(dark, 51, accuracy: 2); XCTAssertEqual(bright, 204, accuracy: 2)
        // Shadows move the dark, hardly the bright; highlights the opposite.
        XCTAssertGreaterThan(paint(0.2, 0.2, 0.2) { $0.shadows = 1 }[0], dark + 25); XCTAssertEqual(paint(0.8, 0.8, 0.8) { $0.shadows = 1 }[0], bright, accuracy: 14)
        XCTAssertLessThan(paint(0.8, 0.8, 0.8) { $0.highlights = -1 }[0], bright - 25); XCTAssertEqual(paint(0.2, 0.2, 0.2) { $0.highlights = -1 }[0], dark, accuracy: 14)
        XCTAssertGreaterThan(paint(0, 0, 0) { $0.blacks = 1 }[0], black + 20); XCTAssertLessThan(paint(0.2, 0.2, 0.2) { $0.blacks = -1 }[0], dark - 5)
        XCTAssertGreaterThan(paint(0.4, 0.4, 0.4) { $0.exposure = 1 }[0], 140); XCTAssertLessThan(paint(0.4, 0.4, 0.4) { $0.exposure = -1 }[0], 75)
        let warm = paint(0.5, 0.5, 0.5) { $0.warmth = 1 }, cold = paint(0.5, 0.5, 0.5) { $0.warmth = -1 }, pink = paint(0.5, 0.5, 0.5) { $0.tint = 1 }
        XCTAssertGreaterThan(warm[0], warm[2] + 30); XCTAssertGreaterThan(cold[2], cold[0] + 30); XCTAssertLessThan(pink[1], pink[0] - 10)
        XCTAssertLessThan(paint(0.8, 0.8, 0.8, x: 0.03) { $0.vignette = 1 }[0], bright - 60); XCTAssertEqual(paint(0.8, 0.8, 0.8) { $0.vignette = 1 }[0], bright, accuracy: 3)
        let dull = paint(0.5, 0.4, 0.4) { $0.vibrance = 1 }
        XCTAssertGreaterThan(dull[0] - dull[1], 27)
        // The mixer changes one family and leaves the others, and grey, as they were.
        func blues(_ look: inout VideoLook) { look.shades[VideoShade.Family.blue.rawValue] = VideoShade(hue: 0, color: -1, light: 0) }
        let blue = paint(0.1, 0.35, 0.8, blues), red = paint(0.8, 0.15, 0.1, blues), grey = paint(0.5, 0.5, 0.5, blues)
        print("MESURE réglages", warm, cold, pink, dull, "bleu", blue, "rouge", red, "gris", grey)
        XCTAssertLessThan(blue.max()! - blue.min()!, 40); XCTAssertGreaterThan(red[0] - red[2], 165); XCTAssertEqual(grey[0], 127.5, accuracy: 3); XCTAssertEqual(grey[0], grey[2], accuracy: 2)
        let green = paint(0.8, 0.15, 0.1) { $0.shades[VideoShade.Family.red.rawValue].hue = 1 }
        XCTAssertGreaterThan(green[1], red[1] + 40)
        // Every curve goes up all the way: no dark part brighter than a lighter one.
        for (s, h, b) in [(1.0, -1.0, 1.0), (-1, 1, -1), (1, 1, 1), (-1, -1, -1), (1, -1, -1), (-1, 1, 1)] {
            let line = stride(from: 0.0, through: 1, by: 0.1).map { v in paint(v, v, v) { $0.shadows = s; $0.highlights = h; $0.blacks = b }[0] }
            XCTAssertTrue(zip(line.dropFirst(), line).allSatisfy { $0 >= $1 - 1 }, "\(s) \(h) \(b): \(line)")
        }
    }

    // MARK: A hidden part that follows

    /// Where the label of `movingMovie` is, from the top left corner.
    private func label(at t: Double) -> CGRect { CGRect(x: 0.15 + 0.5 * eased(t / 3), y: 0.3 + 0.2 * sin(t * 2), width: 0.16, height: 0.12) }

    /// A label that travels over a varied picture. `hiddenFrom`: it is no longer there.
    private func movingMovie(hiddenFrom: Double = 99) async throws -> URL {
        let recorder = GameRecorder(), url = dir.appendingPathComponent("PS5/Vidéos/PS5 2026-12-21 à 09.00.0\(hiddenFrom < 9 ? 1 : 0).mp4"), all = CGRect(x: 0, y: 0, width: 1280, height: 720), context = CIContext()
        recorder.prepare(streamFPS: 60, keepsReplay: false)
        recorder.start(to: url)
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!.transformed(by: CGAffineTransform(scaleX: 50, y: 50)).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.6, kCIInputContrastKey: 0.35]).applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        let back = CIImage(cgImage: context.createCGImage(noise, from: all)!)
        let name = NSImage(size: NSSize(width: 205, height: 86), flipped: false) { r in
            NSColor.white.setFill(); r.fill()
            ("Nadou" as NSString).draw(at: NSPoint(x: 12, y: 10), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 54), .foregroundColor: NSColor.red]); return true
        }
        let label = CIImage(cgImage: name.cgImage(forProposedRect: nil, context: nil, hints: nil)!), scale = 205 / label.extent.width
        for i in 0..<180 {
            let t = Double(i) / 60, f = self.label(at: t)
            let picture = t >= hiddenFrom ? back : label.transformed(by: CGAffineTransform(scaleX: scale, y: scale)).transformed(by: CGAffineTransform(translationX: f.minX * 1280, y: (1 - f.maxY) * 720)).composited(over: back)
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
            context.render(picture, to: buffer!, bounds: all, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
            recorder.appendVideo(buffer!, receivedAt: 1000 + t, slots: 1, isHDR: false)
            recorder.appendAudio([Int16](repeating: 500, count: 1600), frames: 800, channels: 2, sampleRate: 48_000, receivedAt: 1000 + t)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let result: Result<URL, Error> = await withCheckedContinuation { c in recorder.stop { c.resume(returning: $0) } }
        return try result.get()
    }

    func testTheHiddenPartFollows() async throws {
        let source = try await movingMovie(), clock = Date()
        let after = try await VideoTracker.follow(source, label(at: 1.5), from: 1.5, to: 3) { _ in }, before = try await VideoTracker.follow(source, label(at: 1.5), from: 1.5, to: 0) { _ in }
        let spent = Date().timeIntervalSince(clock)
        XCTAssertNil(after.lostAt); XCTAssertNil(before.lostAt)
        var blur = VideoBlur(start: 0, end: 3, frame: label(at: 1.5))
        blur.follow(after.points); blur.follow(before.points)
        XCTAssertTrue(zip(blur.path.dropFirst(), blur.path).allSatisfy { $0.time > $1.time })
        let gaps = stride(from: 0.05, through: 2.9, by: 0.05).map { t in let a = blur.frame(at: t), b = label(at: t); return max(abs(a.midX - b.midX), abs(a.midY - b.midY)) }
        print("MESURE suivi", "écart max", gaps.max()!, "points", blur.path.count, "secondes", spent, [0.1, 1.5, 2.2, 2.8].map { t in let a = blur.frame(at: t), b = label(at: t); return [a.minX - b.minX, a.maxX - b.maxX, a.minY - b.minY, a.maxY - b.maxY].map { ($0 * 1000).rounded() / 10 } })
        XCTAssertLessThan(gaps.max()!, 0.04)
        // The copy hides it everywhere it goes.
        let copy = try await export(source, 3) { $0.blurs = [blur] }
        func reds(_ url: URL, _ t: Double) async throws -> Int {
            let i = try await image(url, at: t), f = label(at: t)
            return (0..<60).reduce(0) { sum, x in sum + (0..<20).filter { y in let c = colour(i, f.minX + f.width * Double(x) / 60, f.minY + f.height * Double(y) / 20); return c[0] > 200 && c[1] < 80 }.count }
        }
        for t in [0.1, 0.8, 1.5, 2.2, 2.8] {
            let hidden = try await reds(copy, t), shown = try await reds(source, t)
            XCTAssertGreaterThan(shown, 40); XCTAssertLessThan(hidden, shown / 20, "at \(t)")
        }
    }

    func testAThingThatGoesAwayIsNotInvented() async throws {
        let source = try await movingMovie(hiddenFrom: 1.5), result = try await VideoTracker.follow(source, label(at: 0), from: 0, to: 3) { _ in }
        print("MESURE perdu", result.lostAt ?? -1)
        XCTAssertEqual(try XCTUnwrap(result.lostAt), 1.5, accuracy: 0.25)
        // Asked to stop, it stops.
        let work = Task { try await VideoTracker.follow(source, self.label(at: 0), from: 0, to: 3) { _ in } }
        try await Task.sleep(nanoseconds: 100_000_000)
        work.cancel()
        do { _ = try await work.value; XCTFail("stopped") } catch is CancellationError {}
    }

    func testAFrameThatFollowsCanBePlacedByHand() {
        var blur = VideoBlur(start: 0, end: 2, frame: CGRect(x: 0, y: 0, width: 0.2, height: 0.2))
        blur.path = (0...2).map { .init(time: Double($0), frame: CGRect(x: Double($0) * 0.2, y: 0.1, width: 0.2, height: 0.2)) }
        XCTAssertEqual(blur.frame(at: 0.5).minX, 0.1, accuracy: 0.0001); XCTAssertEqual(blur.frame(at: 9).minX, 0.4, accuracy: 0.0001); XCTAssertEqual(blur.frame(at: -1).minX, 0, accuracy: 0.0001)
        blur.place(blur.frame(at: 1).offsetBy(dx: 0, dy: 0.3), at: 1)
        XCTAssertEqual(blur.frame(at: 0).minY, 0.1, accuracy: 0.0001); XCTAssertEqual(blur.frame(at: 1).minY, 0.4, accuracy: 0.0001); XCTAssertEqual(blur.frame(at: 2).minY, 0.4, accuracy: 0.0001)
        blur.follow([.init(time: 1, frame: .zero), .init(time: 1.5, frame: .zero)])
        XCTAssertEqual(blur.path.map(\.time), [0, 1, 1.5, 2])
    }

    // MARK: Music and voice

    /// An even sound; `isRising`: louder and louder.
    private func tone(_ name: String, seconds: Double, level: Double = 8000, isRising: Bool = false) throws -> URL {
        let url = dir.appendingPathComponent(name + ".wav"), format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        let count = Int(seconds * 44_100), buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.06) * level / 32768 * (isRising ? Double(i) / Double(count) : 1)) }
        try file.write(from: buffer)
        return url
    }

    func testMusic() async throws {
        let source = try await movie(seconds: 6), song = try tone("chanson", seconds: 3)
        let (music, levels) = try await SongPicture.open(song)
        XCTAssertEqual(music.title, "chanson"); XCTAssertEqual(music.length, 3, accuracy: 0.05); XCTAssertEqual(levels.count, SongPicture.bars); XCTAssertGreaterThan(levels.min()!, 0.8)
        let rising = try await SongPicture.open(try tone("monte", seconds: 3, isRising: true)).1
        XCTAssertGreaterThan(rising[80], rising[20] + 0.5)
        let copy = try await export(source, 6) { $0.isMuted = true; $0.music = VideoMusic(url: song, title: "", length: 3, from: 1, volume: 1) }
        let length = try await AVURLAsset(url: copy).load(.duration).seconds
        var heard: [Int] = []
        for t in [0.02, 0.4, 1, 2, 3, 4, 4.6, 5.2, 5.8] { heard.append(Int(try await loudness(copy, from: t, to: t + 0.15))) }
        print("MESURE musique", length, heard)
        XCTAssertEqual(length, 6, accuracy: 0.1, "as long as the video")
        XCTAssertEqual(Double(heard[3]), 8000 * 2 / .pi, accuracy: 700)
        XCTAssertLessThan(heard[0], heard[2] / 4); XCTAssertLessThan(heard[1], heard[2]); XCTAssertLessThan(heard[8], heard[2] / 4); XCTAssertLessThan(heard[7], heard[6])
        XCTAssertGreaterThan(heard[4], heard[2] / 2, "it starts again when it is too short")
        do { _ = try await SongPicture.open(source.deletingLastPathComponent().appendingPathComponent("absent.mp3")); XCTFail("absent") } catch {}
    }

    func testVoice() async throws {
        let source = try await movie(seconds: 6), speech = try tone("voix", seconds: 1)
        // Two seconds removed before it, twice as fast: said at 4 s, heard at 1 s.
        let copy = try await export(source, 6) {
            $0.pieces = [.init(start: 0, end: 1), .init(start: 3, end: 6)]
            $0.speed = 2
            $0.isMuted = true
            $0.voices = [VideoVoice(url: speech, start: 4, length: 0.8)]
        }
        let before = try await loudness(copy, from: 0.3, to: 0.9), during = try await loudness(copy, from: 1.1, to: 1.7), after = try await loudness(copy, from: 1.86, to: 1.96)
        print("MESURE voix", before, during, after)
        XCTAssertLessThan(before, 50); XCTAssertGreaterThan(during, 3500); XCTAssertLessThan(after, 300)
        // The game goes down while someone speaks, and comes back.
        var e = VideoEdit(duration: 6)
        e.voices = [VideoVoice(url: speech, start: 2, length: 1)]
        XCTAssertEqual([1, 1.85, 2, 2.5, 3, 3.15, 4].map { (e.gameLevel($0) * 100).rounded() / 100 }, [1, 0.65, 0.3, 0.3, 0.3, 0.65, 1])
        e.voiceVolume = 0
        let low = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        try await VideoEditor.export(source, e, as: low)
        let game = try await loudness(low, from: 0.5, to: 1.5), lowered = try await loudness(low, from: 2.2, to: 2.8), back = try await loudness(low, from: 3.6, to: 4.6)
        print("MESURE jeu baissé", game, lowered, back)
        XCTAssertEqual(lowered / game, 0.3, accuracy: 0.06); XCTAssertEqual(back / game, 1, accuracy: 0.06)
        e.underVoice = 0.6
        XCTAssertEqual(e.gameLevel(2.5), 0.6, accuracy: 0.001)
        e.underVoice = 1
        XCTAssertEqual(e.gameLevel(2.5), 1)
    }

    // MARK: Files made to be sent

    func testLightCopy() async throws {
        for (length, side) in [(5.0, 720.0), (30, 720), (60, 540), (200, 360)] { XCTAssertEqual(LightPlan(length: length).side, side, "\(length)"); XCTAssertTrue(LightPlan(length: length).isUnderLimit) }
        XCTAssertFalse(LightPlan(length: 900).isUnderLimit)
        for hdr in [false, true] {
            let source = try await movie(seconds: 4, hdr: hdr), asked = VideoText(start: 0, end: 4, text: "Salut")
            for format in [VideoEdit.Format.original, .vertical] {
                let copy = try await export(source, 4) { $0.output = .light; $0.texts = [asked]; $0.format = format; $0.speed = format == .vertical ? 2 : 1 }
                let asset = AVURLAsset(url: copy), video = try await asset.loadTracks(withMediaType: .video)[0], (size, fps) = try await video.load(.naturalSize, .nominalFrameRate), length = try await asset.load(.duration).seconds
                let bytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int), sound = try await loudness(copy, from: 0.5, to: 1.5)
                print("MESURE léger", hdr, format, size, fps, length, bytes, sound)
                XCTAssertEqual(size, format == .vertical ? CGSize(width: 720, height: 1280) : CGSize(width: 1280, height: 720))
                XCTAssertEqual(fps, 30, accuracy: 1); XCTAssertEqual(length, format == .vertical ? 2 : 4, accuracy: 0.15); XCTAssertGreaterThan(sound, 200)
                XCTAssertLessThan(Double(bytes), LightPlan(length: length).bytes * 1.15)
                let shown = colour(try await image(copy, at: 0.2), 0.5, 0.2)[1], original = colour(try await image(source, at: 0.2), 0.5, 0.2)[1]
                XCTAssertEqual(shown, original, accuracy: hdr ? 25 : 8)
            }
        }
    }

    func testGIF() async throws {
        let source = try await movie(seconds: 3)
        let copy = try await export(source, 3) { $0.output = .gif; $0.pieces = [.init(start: 0, end: 2)] }
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil)), count = CGImageSourceGetCount(file), first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil)), last = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, count - 1, nil))
        let gif = (CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any], delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        print("MESURE GIF", count, delay, first.width, first.height, try FileManager.default.attributesOfItem(atPath: copy.path)[.size] ?? 0)
        XCTAssertEqual(Double(count) * delay, 2, accuracy: 0.15); XCTAssertEqual(first.width, 480); XCTAssertEqual(first.height, 270)
        XCTAssertGreaterThan(colour(NSBitmapImageRep(cgImage: last), 0.5, 0.5)[1], colour(NSBitmapImageRep(cgImage: first), 0.5, 0.5)[1] + 8, "it moves")
        XCTAssertTrue(CaptureLibrary.scan(dir).contains { $0.url.lastPathComponent == copy.lastPathComponent && $0.kind == .photo }, "it is in the gallery")
    }

    func testAPictureIsTheOneOfTheCopy() async throws {
        let source = try await movie(seconds: 4)
        var e = VideoEdit(duration: 4)
        (e.format, e.filter, e.zooms) = (.square, .warm, [VideoZoom(start: 1, end: 3, x: 0.8, y: 0.5, scale: 2)])
        e.pieces = [.init(start: 1, end: 4)]
        let copy = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        try await VideoEditor.export(source, e, as: copy)
        let (url, _) = try await VideoEditor.savePicture(of: source, e, at: 2), kept = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: url))), shown = try await image(copy, at: 1)
        XCTAssertEqual([kept.pixelsWide, kept.pixelsHigh], [1080, 1080])
        for x in [0.1, 0.5, 0.9] { for (a, b) in zip(colour(kept, x, 0.5), colour(shown, x, 0.5)) { XCTAssertEqual(a, b, accuracy: 8, "\(x)") } }
        let item = try XCTUnwrap(CaptureLibrary.scan(dir).first { $0.kind == .photo })
        XCTAssertEqual(item.console, "PS5"); XCTAssertEqual(item.date, try XCTUnwrap(CaptureLibrary.dateInName(source)).addingTimeInterval(2))
        let (again, _) = try await VideoEditor.savePicture(of: source, VideoEdit(duration: 4), at: 4)
        XCTAssertNotEqual(again, url)
    }

    func testAStoppedCopyLeavesNothing() async throws {
        let source = try await movie(seconds: 5)
        for output in VideoEdit.Output.allCases {
            var e = VideoEdit(duration: 5)
            (e.output, e.look.light, e.speed) = (output, 1.1, 0.25)
            let url = dir.appendingPathComponent("arret-\(output).\(output == .gif ? "gif" : "mp4")"), edit = e
            let task = Task { try await VideoEditor.export(source, edit, as: url) }
            try await Task.sleep(nanoseconds: 250_000_000)
            task.cancel()
            do { try await task.value; XCTFail("\(output): it was stopped") } catch { XCTAssertTrue(error is CancellationError, "\(output) \(error)") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(output)")
        }
    }

    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    /// What the system really shows of a window, videos included.
    private func capturer() throws -> Capture { unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self) }
    private func onScreen(_ window: NSWindow, _ x: Double, _ y: Double) throws -> [Double] {
        colour(NSBitmapImageRep(cgImage: try XCTUnwrap(try capturer()(.null, 8, UInt32(window.windowNumber), 17)).takeRetainedValue()), x, y)
    }

    func testTheMusicOfThePreviewFollowsTheVideo() async throws {
        let band = EditorBand()
        var e = VideoEdit(duration: 10)
        band.player.isMuted = true
        band.follow(e) { 0 }
        XCTAssertNil(band.player.currentItem)
        e.music = VideoMusic(url: try tone("chanson", seconds: 3), title: "", length: 3)
        band.play(at: 0) // the song comes while the video already plays
        band.follow(e) { 2 }
        try await Task.sleep(nanoseconds: 900_000_000)
        let item = try XCTUnwrap(band.player.currentItem)
        XCTAssertEqual(item.asset.duration.seconds, 10, accuracy: 0.05); XCTAssertGreaterThan(band.player.currentTime().seconds, 2); XCTAssertLessThan(band.player.currentTime().seconds, 3)
        e.music?.volume = 0.2
        band.follow(e) { 0 }
        XCTAssertTrue(band.player.currentItem === item, "only louder or lower: no cut")
        band.keepUp(with: 7)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(band.player.currentTime().seconds, 7.2, accuracy: 0.4)
        band.pause(); XCTAssertEqual(band.player.rate, 0)
        e.music = nil
        band.follow(e) { 0 }
        XCTAssertNil(band.player.currentItem)
    }

    /// A real click on play: what was removed is not shown, the speed and the light are those of the copy.
    func testThePreviewShowsTheCopy() async throws {
        let source = try await movie(seconds: 4)
        var e = VideoEdit(duration: 4)
        (e.pieces, e.speed) = ([.init(start: 0, end: 1), .init(start: 2.5, end: 3.5)], 0.5)
        e.look.light = 1.3
        e.isMuted = true
        let copy = CaptureLibrary.copyURL(of: source, suffix: "(modifié)")
        try await VideoEditor.export(source, e, as: copy)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: VideoEditorView(url: source, edit: e, onCancel: {}, onSaved: { _ in }).frame(width: 1100, height: 700))
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func surface(_ v: NSView) -> VideoSurface.Surface? { (v as? VideoSurface.Surface) ?? v.subviews.lazy.compactMap(surface).first }
        let player = try XCTUnwrap(surface(window.contentView!)?.video.player), item = try XCTUnwrap(player.currentItem)
        XCTAssertNotNil(item.audioMix)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 78, y: 700 - 591), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        var times: [Double] = [], rates: Set<Float> = []
        for _ in 0..<230 {
            try await Task.sleep(nanoseconds: 20_000_000)
            times.append(player.currentTime().seconds); rates.insert(player.rate)
        }
        print("MESURE aperçu", rates, times.map { ($0 * 100).rounded() / 100 }.reduce(into: [Double]()) { if $0.last != $1 { $0.append($1) } }.filter { $0 > 0.9 && $0 < 2.7 })
        XCTAssertTrue(rates.contains(0.5)); XCTAssertFalse(rates.contains(1))
        XCTAssertTrue(times.allSatisfy { $0 < 1.1 || $0 > 2.45 }, "the removed part is not played")
        XCTAssertEqual(try XCTUnwrap(times.last), 3.5, accuracy: 0.1); XCTAssertEqual(player.rate, 0)
        // On screen, side by side with the copy itself.
        let shown = try onScreen(window, 0.5, 0.35)
        window.contentView = NSHostingView(rootView: VideoSurface(player: { let p = AVPlayer(url: copy); p.seek(to: CMTime(seconds: 3.9, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); return p }()))
        try await Task.sleep(nanoseconds: 700_000_000)
        let expected = try onScreen(window, 0.5, 0.35)
        print("MESURE à l'écran", shown, expected)
        for (a, b) in zip(shown, expected) { XCTAssertEqual(a, b, accuracy: 5) }
    }

    func testAFailedCopyLeavesNothing() async throws {
        try touch("PS5/Vidéos/PS5 2026-12-20 à 09.00.00.mp4")
        let source = dir.appendingPathComponent("PS5/Vidéos/PS5 2026-12-20 à 09.00.00.mp4"), output = CaptureLibrary.copyURL(of: source, suffix: "(coupé)")
        do { try await VideoEditor.export(source, edit(0, 1, .original), as: output); XCTFail("unreadable") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: Reconnection

    func testOnlyANetworkCutIsFollowedByAReconnection() {
        XCTAssertTrue(Reconnection.follows(.streamTransportDisconnected, isDirect: false))
        XCTAssertTrue(Reconnection.follows(.controlChannelFailed, isDirect: true))
        XCTAssertFalse(Reconnection.follows(.controlChannelFailed, isDirect: false), "connecting through PSN would wake the console")
        for reason in [DSSessionTerminationReason.closedByConsole, .consoleEnteredSleep, .userStopped, .remotePlayAlreadyInUse] {
            XCTAssertFalse(Reconnection.follows(reason, isDirect: true))
        }
        XCTAssertFalse(Reconnection.isFinal(.remotePlayAlreadyInUse), "the console may still hold the previous session")
    }

    // MARK: Chats

    func testASentMessageStaysUntilPlayStationListsIt() {
        let now = Date()
        func message(_ id: String, _ ago: Double) -> DSPSNMessage { .init(id: id, kind: .text, body: id, date: now - ago, senderID: "9", senderName: "") }
        let list = [message("a", 60), message("b", 5)]
        XCTAssertEqual(SocialStore.merged(list, sent: [message("c", 10)], now: now).map(\.id), ["a", "c", "b"])
        XCTAssertEqual(SocialStore.merged(list, sent: [message("b", 5)], now: now), list, "never twice")
        XCTAssertEqual(SocialStore.merged(list, sent: [message("c", 500)], now: now), list, "deleted from another device")
    }

    // MARK: Pictures

    /// DS_SNAPSHOT_DIR=… to run.
    func testRender() async throws {
        guard let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let video = try await movie(seconds: 3)
        for (i, name) in ["PS5 salon/Clips/PS5 salon 2026-12-20 à 18.22.10.mp4", "PS4/Vidéos/PS4 2026-12-18 à 21.05.00.mp4"].enumerated() {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: video, to: url); _ = i
        }
        _ = try ScreenshotWriter.write(frame(second: 1, hdr: false), isHDR: false, console: "PS5 salon", folder: dir)
        let items = CaptureLibrary.scan(dir)
        let many = dir.appendingPathComponent("beaucoup")
        for (i, name) in ["2026-12-19 à 10.35.0", "2026-12-18 à 19.29.0", "2026-12-17 à 08.00.0"].enumerated() {
            for n in 0..<[8, 2, 5][i] {
                let url = many.appendingPathComponent("PS5 salon/Photos/PS5 salon \(name)\(n).png")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let picture = CIImage(color: CIColor(red: Double((n * 3 + i) % 8) / 8, green: 0.45, blue: Double((n * 5 + 2) % 8) / 8)).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360))
                try CIContext().writePNGRepresentation(of: picture, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            }
        }
        func editor(_ tool: VideoEditorView.Tool, _ item: UUID? = nil, _ change: (inout VideoEdit) -> Void) -> AnyView {
            var e = VideoEdit(duration: 0)
            change(&e)
            return AnyView(VideoEditorView(url: video, edit: e, tool: tool, item: item, onCancel: {}, onSaved: { _ in }))
        }
        let pieces = [TrimRange(start: 0, end: 1), TrimRange(start: 2, end: 3)], text = VideoText(start: 0, end: 2, text: "Quelle action !", place: .top, size: .large, color: .yellow)
        let zoom = VideoZoom(start: 0, end: 2, x: 0.7, y: 0.4), blur = VideoBlur(start: 0, end: 3), song = VideoMusic(url: try tone("Ma chanson", seconds: 9), title: "Ma chanson", length: 9, from: 2)
        let voice = VideoVoice(url: song.url, start: 1, length: 1)
        let views: [(String, AnyView)] = [
            ("galerie-mosaique", AnyView(GalleryView(folder: many).tint(.appAccent))),
            ("galerie", AnyView(GalleryView(folder: dir).tint(.appAccent))), ("galerie-vide", AnyView(GalleryView(folder: dir.appendingPathComponent("x")))),
            ("galerie-photo", AnyView(GalleryView(folder: dir, preview: (items, items.first { !$0.isVideo })))),
            ("galerie-video", AnyView(GalleryView(folder: dir, preview: (items, items.first { $0.isVideo })))),
            ("galerie-couper", editor(.cut) { _ in }), ("galerie-couper-morceaux", editor(.cut) { $0.pieces = pieces }),
            ("galerie-couper-vertical", editor(.format) { $0.format = .vertical }), ("galerie-couper-carre", editor(.format) { $0.format = .square; $0.framing.style = .whole; $0.texts = [text] }),
            ("galerie-couper-vitesse", editor(.speed) { $0.speed = 2 }), ("galerie-couper-son", editor(.sound) { $0.volume = 1.5; $0.fades = true }),
            ("galerie-couper-texte", editor(.title, text.id) { $0.texts = [text] }), ("galerie-couper-zoom", editor(.zoom, zoom.id) { $0.zooms = [zoom] }), ("galerie-couper-flou", editor(.blur, blur.id) { $0.blurs = [blur] }), ("galerie-couper-flou-vide", editor(.blur) { _ in }),
            ("galerie-couper-musique", editor(.music) { $0.music = song }), ("galerie-couper-musique-vide", editor(.music) { _ in }), ("galerie-couper-voix", editor(.voice, voice.id) { $0.voices = [voice] }),
            ("galerie-couper-filtres", editor(.filter) { $0.filter = .cinema }), ("galerie-couper-export", editor(.output) { $0.output = .light }),
            ("galerie-couper-texte-petit", editor(.title, text.id) { $0.texts = [text]; $0.format = .vertical }), ("galerie-couper-musique-petit", editor(.music) { $0.music = song }),
            ("galerie-couper-image", editor(.look) { $0.look.light = 1.2 }), ("galerie-couper-image-petit", editor(.look) { $0.look.light = 1.2 }), ("galerie-couper-filtres-petit", editor(.filter) { $0.filter = .neon }),
            ("galerie-couper-voix-petit", editor(.voice, voice.id) { $0.voices = [voice] }), ("galerie-couper-suivi-petit", editor(.blur, blur.id) { var b = blur; b.path = [.init(time: 0, frame: b.frame)]; $0.blurs = [b] }),
            ("galerie-couper-grand", editor(.format) { $0.format = .vertical }),
            ("galerie-couper-petit", editor(.format) { $0.format = .vertical; $0.pieces = pieces })]
        for (name, view) in views {
            let size = name.hasSuffix("petit") ? NSSize(width: 900, height: 540) : name.hasSuffix("grand") ? NSSize(width: 1800, height: 1050) : NSSize(width: 1100, height: 700)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(red: 0.05, green: 0.06, blue: 0.1)).environment(\.colorScheme, .dark))
            host.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            func all<V: NSView>(_ v: NSView, _: V.Type) -> [V] { (v as? V).map { [$0] } ?? v.subviews.flatMap { all($0, V.self) } }
            // The picture of a video is drawn by the system and is not in the snapshot.
            if name == "galerie-video" { XCTAssertEqual(all(host, AVPlayerView.self).map(\.isReadyForDisplay), [true], name) }
            if name.hasPrefix("galerie-couper") { XCTAssertEqual(all(host, VideoSurface.Surface.self).map(\.video.isReadyForDisplay), [true], name) }
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
            window.close()
        }
        try await capsuleSlides(to: out)
        try await opensInPlace(dir, to: out)
        try await formatChanges(video, to: out)
        try await cuttingOpens(dir, items, to: out)
        try await pushes(many.appendingPathComponent("PS5 salon/Photos/PS5 salon 2026-12-19 à 10.35.00.png"), many.appendingPathComponent("PS5 salon/Photos/PS5 salon 2026-12-19 à 10.35.05.png"), to: out)
    }

    /// What is really on screen while each tool is used, video included: real clicks, then pictures of the window taken from
    /// another thread. DS_SNAPSHOT_DIR=… to run.
    func testMotion() async throws {
        guard let out = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        let capture = try capturer()
        let source = try await movie(seconds: 4), song = VideoMusic(url: try tone("Ma chanson", seconds: 9, isRising: true), title: "Ma chanson", length: 9)
        var e = VideoEdit(duration: 0)
        e.music = song
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: VideoEditorView(url: source, edit: e, tool: .cut, onCancel: {}, onSaved: { _ in }).frame(width: 1100, height: 700)
            .background(Color(red: 0.05, green: 0.06, blue: 0.1)).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 1_800_000_000)
        func click(_ x: Double, _ y: Double) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 700 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
        }
        let number = UInt32(window.windowNumber)
        /// `area`: of the page, in points from the top left corner. Difference from each picture to the next.
        func watch(_ name: String, _ area: CGRect, seconds: Double = 0.8, _ action: () throws -> Void) async throws -> [Double] {
            let shots = Task.detached(priority: .userInitiated) { () -> [(Double, CGImage)] in
                var all: [(Double, CGImage)] = []
                let start = CACurrentMediaTime()
                while CACurrentMediaTime() - start < seconds {
                    if let image = capture(.null, 8, number, 17)?.takeRetainedValue() { all.append((CACurrentMediaTime() - start, image)) }
                    try? await Task.sleep(nanoseconds: 6_000_000)
                }
                return all
            }
            try await Task.sleep(nanoseconds: 60_000_000)
            try action()
            // The main thread must stay free: a picture is only drawn from there.
            var last = CACurrentMediaTime(), pause = 0.0
            let end = last + seconds - 0.08
            while last < end { try await Task.sleep(nanoseconds: 2_000_000); let now = CACurrentMediaTime(); pause = max(pause, now - last); last = now }
            let taken = await shots.value
            XCTAssertLessThan(pause, 0.15, "\(name): the page freezes")
            func small(_ image: CGImage) -> [UInt8] {
                let w = 160, h = 100
                var bytes = [UInt8](repeating: 0, count: w * h)
                bytes.withUnsafeMutableBytes {
                    let c = CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                    c.interpolationQuality = .medium
                    let scale = Double(w) / area.width, tall = Double(h) / area.height
                    c.draw(image, in: CGRect(x: -area.minX * scale, y: -(700 - area.maxY) * tall, width: 1100 * scale, height: 700 * tall))
                }
                return bytes
            }
            let seen = taken.map { small($0.1) }
            func gap(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }
            let steps = zip(seen.dropFirst(), seen).map { gap($0, $1) }, total = seen.count > 1 ? gap(seen[0], seen[seen.count - 1]) : 0
            let moving = steps.filter { $0 > 0.05 }
            print("MOUVEMENT", name, "vues", taken.count, "différentes", moving.count, "plus grand pas", String(format: "%.0f %%", 100 * (moving.max() ?? 0) / max(moving.reduce(0, +), 0.001)), "total", String(format: "%.1f", total), "pause", Int(pause * 1000), "ms")
            // Six moments of it, side by side.
            let first = steps.firstIndex { $0 > 0.05 } ?? 0, end2 = min(taken.count - 1, (steps.lastIndex { $0 > 0.05 } ?? 0) + 1), sheet = CGContext(data: nil, width: 3 * 550, height: 2 * 350, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<6 { sheet.draw(taken[first + (end2 - first) * i / 5].1, in: CGRect(x: (i % 3) * 550, y: (1 - i / 3) * 350, width: 545, height: 346)) }
            try NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out).appendingPathComponent("mouvement-\(name).png"))
            return moving
        }
        let all = CGRect(x: 0, y: 0, width: 1100, height: 700), options = CGRect(x: 40, y: 512, width: 1020, height: 50), video = CGRect(x: 155, y: 50, width: 790, height: 440)
        func smooth(_ steps: [Double], _ name: String, least: Int = 6, most: Double = 0.45) {
            XCTAssertGreaterThanOrEqual(steps.count, least, "\(name): it jumps")
            XCTAssertLessThan((steps.max() ?? 0) / max(steps.reduce(0, +), 0.001), most, "\(name): one step is most of the movement")
        }
        smooth(try await watch("onglet-musique", all) { try click(509, 645) }, "tab")
        smooth(try await watch("musique-onde", options, seconds: 1.2) { try click(673, 645) }, "options")
        smooth(try await watch("retour-musique", options, seconds: 1.2) { try click(509, 645) }, "waveform")
        _ = try await watch("onglet-filtres", all) { try click(755, 645) }
        smooth(try await watch("filtre-delave", video) { try click(410, 537) }, "filter", most: 0.25)
        smooth(try await watch("filtre-aucun", video) { try click(100, 537) }, "filter back")
        smooth(try await watch("onglet-vitesse", all) { try click(263, 645) }, "speed tab")
        smooth(try await watch("vitesse-double", options, seconds: 1) { try click(622, 537) }, "speed")
        _ = try await watch("vitesse-normale", options, seconds: 1) { try click(535, 537) }
        _ = try await watch("onglet-image", options, seconds: 1.2) { try click(837, 645) }
        smooth(try await watch("image-tons", options, seconds: 1.2) { try click(167, 537) }, "settings")
        smooth(try await watch("image-curseur", video) { try click(1000, 546) }, "slider that glides", least: 5)
        smooth(try await watch("image-nuances", options, seconds: 1.2) { try click(340, 537) }, "shades")
        _ = try await watch("onglet-zoom", all) { try click(345, 645) }
        smooth(try await watch("zoom-ajoute", video) { try click(117, 537) }, "zoom frame")
        // The zoom begins at the start of the video: the camera goes there from the whole picture.
        smooth(try await watch("zoom-lecture", video, seconds: 1) { try click(78, 591) }, "zoom")
        _ = try await watch("arret", video) { try click(78, 591) }
        _ = try await watch("onglet-flou", all) { try click(919, 645) }
        smooth(try await watch("flou-ajoute", video) { try click(133, 537) }, "blur")
        // Followed by itself: the button changes, the frame is searched for, and all comes back.
        smooth(try await watch("suivi-lance", options, seconds: 1.6) { try click(455, 537) }, "following")
        _ = try await watch("suivi-fini", options, seconds: 1.4) {}
        // A text: written, sent to the top, larger, red, then taken elsewhere with the mouse.
        _ = try await watch("onglet-texte", all) { try click(673, 645) }
        try click(110, 537)
        try await Task.sleep(nanoseconds: 700_000_000)
        let field = try XCTUnwrap(window.firstResponder as? NSTextView, "the field is ready to be written in")
        for letter in "Bravo" { field.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        smooth(try await watch("texte-haut", video) { try click(428, 537) }, "text to the top")
        smooth(try await watch("texte-grand", video) { try click(673, 537) }, "larger text")
        smooth(try await watch("texte-rouge", video, seconds: 0.6) { try click(769, 537) }, "red text", least: 4)
        func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 700 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        try mouse(.leftMouseDown, 550, 100)
        for i in 1...10 { try mouse(.leftMouseDragged, 550 - Double(i) * 20, 100 + Double(i) * 25); try await Task.sleep(nanoseconds: 16_000_000) }
        try mouse(.leftMouseUp, 350, 350)
        _ = try await watch("texte-deplace", video, seconds: 0.4) {}
        let reds = try (0..<40).map { try onScreen(window, 0.22 + Double($0) * 0.005, 0.5) }.filter { $0[0] > 180 && $0[1] < 120 }.count
        XCTAssertGreaterThan(reds, 3, "the red text is where the mouse left it")
        _ = try await watch("onglet-export", all) { try click(999, 645) }
        smooth(try await watch("photo", all, seconds: 1.6) { try click(892, 19) }, "photo")
        XCTAssertTrue(CaptureLibrary.scan(dir).contains { $0.kind == .photo })
        smooth(try await watch("retablir", all) { try click(150, 19) }, "reset")
    }

    /// The white capsule of the filters goes through the places in between, as the one of the menu.
    private func capsuleSlides(to out: String) async throws {
        func view(_ kind: ScreenshotWriter.Kind?) -> AnyView {
            AnyView(KindPills(kind: .constant(kind)).fixedSize().frame(width: 300, height: 40, alignment: .leading).background(Color.black).environment(\.colorScheme, .dark))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(nil))
        window.contentView = host
        window.orderFrontRegardless()
        func picture() throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        /// Left edge of the white, just under the top of the capsules, where there is no text.
        func edge(_ rep: NSBitmapImageRep) -> Int? {
            (0..<rep.pixelsWide).first { (rep.colorAt(x: $0, y: Int(Double(rep.pixelsHigh) * 8 / 40))?.redComponent ?? 0) > 0.9 }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let first = try XCTUnwrap(edge(try picture()))
        host.rootView = view(.clip)
        var seen: [Int] = [], frames: [NSBitmapImageRep] = []
        for _ in 0..<50 { try await Task.sleep(nanoseconds: 16_000_000); let p = try picture(); frames.append(p); if let e = edge(p) { seen.append(e) } }
        let last = try XCTUnwrap(seen.last), between = Set(seen.filter { $0 > first + 4 && $0 < last - 4 })
        print("CAPSULE", first, last, between.count)
        XCTAssertGreaterThan(last, first + 100)
        XCTAssertGreaterThan(between.count, 1, "it slides, it does not jump: \(seen)")
        let middle = zip(frames, frames.map(edge)).first { $0.1.map { $0 > (first + last) / 2 } ?? false }?.0
        for (name, rep) in [("pastilles-milieu", middle), ("pastilles-fin", frames.last)] {
            try XCTUnwrap(rep?.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
        }
    }

    /// Nothing moves in the filters while the page opens, from the first frame where they can be seen.
    private func opensInPlace(_ folder: URL, to out: String) async throws {
        await GalleryView.warm(folder, recordingSince: nil)
        func view(_ tab: MainTab) -> AnyView {
            AnyView(PageSwitcher(tab: tab) { page in
                if page == .gallery { GalleryView(folder: folder) } else { Color.black }
            }.frame(width: 1100, height: 700).background(Color.black).environment(\.colorScheme, .dark))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(.consoles))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 400_000_000)
        host.rootView = view(.gallery)
        // Filters and menu of the consoles: where each line of points turns from dark to light.
        let area = NSRect(x: 0, y: host.isFlipped ? 0 : 610, width: 300, height: 90)
        var seen: [[Int]] = []
        for _ in 0..<45 {
            try await Task.sleep(nanoseconds: 16_000_000)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
            host.cacheDisplay(in: area, to: rep)
            func light(_ x: Int, _ y: Int) -> Double { Double(rep.colorAt(x: x, y: y)?.redComponent ?? 0) }
            let scale = Double(rep.pixelsHigh) / 90, line = Int(20 * scale)
            let row = (0..<rep.pixelsWide).map { light($0, line) }, top = row.max() ?? 0
            guard top > 0.15 else { continue } // still invisible
            let white = row.indices.filter { row[$0] > top * 0.6 }
            // The text of the menu is the last thing down the page.
            let texts = (Int(56 * scale)..<Int(80 * scale)).filter { y in (Int(16 * scale)..<Int(140 * scale)).contains { light($0, y) > top * 0.5 } }
            seen.append([white.first ?? -1, white.last ?? -1, texts.first ?? -1, texts.last ?? -1])
            if seen.count == 1 { try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent("ouverture.png")) }
        }
        print("OPEN", seen.count, seen.first ?? [], seen.last ?? [])
        XCTAssertGreaterThan(seen.count, 5)
        for (i, name) in ["left of the white one", "right of the white one", "top of the menu", "bottom of the menu"].enumerated() {
            let values = seen.map { $0[i] }
            XCTAssertLessThanOrEqual((values.max() ?? 0) - (values.min() ?? 0), 2, "\(name): \(values)")
        }
    }

    /// A real click on "Vertical 9:16", then back: the window around the video closes and opens in one movement.
    private func formatChanges(_ url: URL, to out: String) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: VideoEditorView(url: url, tool: .format, onCancel: {}, onSaved: { _ in }).frame(width: 1100, height: 700).background(Color.white).environment(\.colorScheme, .dark))
        window.contentView = host
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func surface(_ v: NSView) -> VideoSurface.Surface? { (v as? VideoSurface.Surface) ?? v.subviews.lazy.compactMap(surface).first }
        for (name, x, y) in [("vertical", 236.0, 541.0), ("origine", 122, 541)] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 700 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            var edges: [Int] = [], heights: [Double] = [], bars: [Int] = [], middle: NSBitmapImageRep?
            for i in 0..<45 {
                try await Task.sleep(nanoseconds: 16_000_000)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let scale = Double(rep.pixelsWide) / 1100
                let edge = (0..<550).first { (rep.colorAt(x: Int(Double($0) * scale), y: rep.pixelsHigh / 2)?.redComponent ?? 1) < 0.3 } ?? -1
                edges.append(edge)
                // Lower yellow line of the bar, from the bottom up.
                bars.append((0..<200).first { y in
                    guard let c = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh - 1 - Int(Double(y) * scale)) else { return false }
                    return c.redComponent > 0.8 && c.greenComponent > 0.6 && c.blueComponent < 0.5
                } ?? -1)
                if [3, 7, 11, 16, 22].contains(i) { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("barre-\(name)-\(i).png")) }
                if middle == nil, edge > 60, edge < 380 { middle = rep }
                heights.append(Double(surface(host)?.video.frame.height ?? 0))
            }
            print("FORMAT", name, edges, heights.map { Int($0) })
            print("BARRE", name, bars)
            XCTAssertGreaterThan(bars[0], 0)
            XCTAssertLessThanOrEqual((bars.max() ?? 0) - (bars.min() ?? 0), 1, "the handles do not move: \(bars)")
            let steps = zip(edges.dropFirst(), edges).map { $0 - $1 }
            XCTAssertTrue(name == "vertical" ? steps.allSatisfy { $0 >= -1 } : steps.allSatisfy { $0 <= 1 }, "never back: \(edges)")
            XCTAssertGreaterThan(Set(edges).count, 5, "\(edges)")
            XCTAssertGreaterThan(abs(edges[44] - (name == "vertical" ? 20 : 400)), 200, "\(edges)")
            try middle?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("format-\(name).png"))
        }
    }

    /// Real clicks on "Modifier", then on the cross: the video grows from its place in the gallery and goes back to it.
    private func cuttingOpens(_ folder: URL, _ items: [CaptureItem], to out: String) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: GalleryView(folder: folder, preview: (items, items.first { $0.isVideo })).frame(width: 1100, height: 700)
            .background(Color(red: 0.05, green: 0.06, blue: 0.1)).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func all<V: NSView>(_ v: NSView, _: V.Type) -> [V] { (v as? V).map { [$0] } ?? v.subviews.flatMap { all($0, V.self) } }
        func place(_ v: NSView) -> [Int] { let f = v.convert(v.bounds, to: nil); return [f.minX, f.minY, f.width].map { Int($0.rounded()) } }
        let gallery = try XCTUnwrap(all(host, AVPlayerView.self).first), home = place(gallery)
        await gallery.player?.seek(to: CMTime(seconds: 1.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        // Taking a picture of the page stops everything for a moment: one is taken per opening, after the measured one.
        for (name, x, y, shot) in [("ouvre", 905.0, 640.0, 0), ("ferme", 39, 19, 0)] + [4, 9, 14, 20].flatMap({ [("ouvre", 905.0, 640.0, $0), ("ferme", 39, 19, $0)] }) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 700 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            var seen: [[Int]] = [], times: [Double] = []
            let start = ProcessInfo.processInfo.systemUptime
            for i in 1..<60 {
                try await Task.sleep(nanoseconds: 16_000_000)
                if let v = all(host, VideoSurface.Surface.self).first { seen.append(place(v)); times.append(ProcessInfo.processInfo.systemUptime - start) }
                if i == shot {
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("raccourcir-\(name)-\(i).png"))
                }
            }
            guard shot == 0 else { continue }
            print("PAUSE", name, zip(times.dropFirst(), times).map { Int(($0 - $1) * 1000) }.max() ?? 0, "ms")
            let widths = seen.map { $0[2] }
            print("RACCOURCIR", name, home, seen.first ?? [], seen.last ?? [], widths)
            let edge = try XCTUnwrap(name == "ouvre" ? seen.first : seen.last)
            for (a, b) in zip(edge, home) { XCTAssertLessThanOrEqual(abs(a - b), 2, "at the place of the gallery: \(edge) \(home)") }
            XCTAssertGreaterThan(Set(widths).count, 5, "\(widths)")
            let steps = zip(widths.dropFirst(), widths).map { $0 - $1 }
            XCTAssertTrue(steps.allSatisfy { name == "ouvre" ? $0 >= -1 : $0 <= 1 }, "never back: \(widths)")
        }
        XCTAssertTrue(all(host, VideoSurface.Surface.self).isEmpty, "the cutting page is gone")
        XCTAssertEqual(gallery.player?.currentTime().seconds ?? 0, 1.5, accuracy: 0.05, "at the same image")
        XCTAssertTrue(gallery.player != nil && gallery.isReadyForDisplay)
    }

    /// One picture pushes the other: the next one comes from the right, the one before from the left.
    private func pushes(_ a: URL, _ b: URL, to out: String) async throws {
        func view(_ url: URL, _ place: Int) -> AnyView {
            AnyView(CapturePreview(item: CaptureItem(url: url, kind: .photo, console: "x", date: .distantPast), place: place).frame(width: 680, height: 360).background(Color.black))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(a, 0))
        window.contentView = host
        window.orderFrontRegardless()
        func picture() throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        func red(_ rep: NSBitmapImageRep, _ x: Double) -> Double { Double(rep.colorAt(x: Int(x * Double(rep.pixelsWide - 1)), y: rep.pixelsHigh / 2)?.redComponent ?? 0) }
        try await Task.sleep(nanoseconds: 800_000_000)
        for (url, place, fromRight) in [(b, 1, true), (a, 0, false)] {
            let old = red(try picture(), 0.5)
            host.rootView = view(url, place)
            var frames: [NSBitmapImageRep] = []
            for _ in 0..<45 { try await Task.sleep(nanoseconds: 16_000_000); frames.append(try picture()) }
            let new = red(try XCTUnwrap(frames.last), 0.5)
            XCTAssertGreaterThan(abs(new - old), 0.2, "the next picture is in place")
            let moving = frames.filter { f in
                let l = red(f, 0.06), r = red(f, 0.94)
                return fromRight ? abs(l - old) < 0.03 && abs(r - new) < 0.03 : abs(l - new) < 0.03 && abs(r - old) < 0.03
            }
            print("PUSH", place, moving.count)
            XCTAssertGreaterThan(moving.count, 0, "both on screen, side by side")
            if let m = moving.first { try XCTUnwrap(m.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appendingPathComponent("defile-\(place).png")) }
        }
    }
}

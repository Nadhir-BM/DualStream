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
            try await Task.sleep(nanoseconds: 1_000_000_000)
            player.pause()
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

    func testTheMiddleIsRemovedWithoutEncoding() async throws {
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
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), CMFormatDescriptionGetMediaSubType(original), "copied as it was")
            for (t, from) in [(a - 0.3, a - 0.3), (a + 0.3, b + 0.3), (duration - 0.3, b + duration - 0.3 - a)] {
                let kept = try await brightness(output, at: t, x: 0.5).0, shown = try await brightness(source, at: from, x: 0.5).0
                XCTAssertEqual(Double(kept), Double(shown), accuracy: 3, "hdr \(hdr), \(t)")
            }
            let sound = try await loudness(output, from: a + 0.2, to: a + 0.8)
            XCTAssertGreaterThan(sound, 300)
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

        for place in VideoEdit.Place.allCases {
            let titled = try await copy { $0.title = "HHHHHHHHHH"; $0.place = place; $0.look.light = 0.5 }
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
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 78, y: 700 - 591), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        var times: [Double] = [], rates: Set<Float> = [], light: Int?
        for _ in 0..<230 {
            try await Task.sleep(nanoseconds: 20_000_000)
            times.append(player.currentTime().seconds); rates.insert(player.rate)
            let time = player.currentTime()
            if light == nil, time.seconds > 0.4, let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                let image = CIImage(cvPixelBuffer: buffer), drawn = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
                light = Int((try XCTUnwrap(NSBitmapImageRep(cgImage: drawn).colorAt(x: drawn.width / 2, y: drawn.height / 2)?.usingColorSpace(.sRGB))).greenComponent * 255)
            }
        }
        print("MESURE aperçu", rates, light ?? -1, times.map { ($0 * 100).rounded() / 100 }.reduce(into: [Double]()) { if $0.last != $1 { $0.append($1) } }.filter { $0 > 0.9 && $0 < 2.7 })
        XCTAssertTrue(rates.contains(0.5)); XCTAssertFalse(rates.contains(1))
        XCTAssertTrue(times.allSatisfy { $0 < 1.1 || $0 > 2.45 }, "the removed part is not played")
        XCTAssertEqual(try XCTUnwrap(times.last), 3.5, accuracy: 0.1); XCTAssertEqual(player.rate, 0)
        let exported = try await brightness(copy, at: 1, x: 0.5).0
        XCTAssertEqual(Double(try XCTUnwrap(light)), Double(exported), accuracy: 8)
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
        func editor(_ tool: VideoEditorView.Tool, _ change: (inout VideoEdit) -> Void) -> AnyView {
            var e = VideoEdit(duration: 0)
            change(&e)
            return AnyView(VideoEditorView(url: video, edit: e, tool: tool, onCancel: {}, onSaved: { _ in }))
        }
        let pieces = [TrimRange(start: 0, end: 1), TrimRange(start: 2, end: 3)]
        let views: [(String, AnyView)] = [
            ("galerie-mosaique", AnyView(GalleryView(folder: many).tint(.appAccent))),
            ("galerie", AnyView(GalleryView(folder: dir).tint(.appAccent))), ("galerie-vide", AnyView(GalleryView(folder: dir.appendingPathComponent("x")))),
            ("galerie-photo", AnyView(GalleryView(folder: dir, preview: (items, items.first { !$0.isVideo })))),
            ("galerie-video", AnyView(GalleryView(folder: dir, preview: (items, items.first { $0.isVideo })))),
            ("galerie-couper", editor(.cut) { _ in }), ("galerie-couper-morceaux", editor(.cut) { $0.pieces = pieces }),
            ("galerie-couper-vertical", editor(.format) { $0.format = .vertical }), ("galerie-couper-carre", editor(.format) { $0.format = .square; $0.framing.style = .whole; $0.title = "Quelle action !" }),
            ("galerie-couper-vitesse", editor(.speed) { $0.speed = 2 }), ("galerie-couper-son", editor(.sound) { $0.volume = 1.5; $0.fades = true }),
            ("galerie-couper-texte", editor(.title) { $0.title = "Quelle action !"; $0.place = .top }), ("galerie-couper-image", editor(.look) { $0.look.light = 1.2 }),
            ("galerie-couper-petit", editor(.format) { $0.format = .vertical; $0.pieces = pieces })]
        for (name, view) in views {
            let size = name.hasSuffix("petit") ? NSSize(width: 900, height: 540) : NSSize(width: 1100, height: 700)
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
        for (name, x, y, shot) in [("ouvre", 905.0, 640.0, 0), ("ferme", 69, 19, 0)] + [4, 9, 14, 20].flatMap({ [("ouvre", 905.0, 640.0, $0), ("ferme", 69, 19, $0)] }) {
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

import AppKit
import AVFoundation
import CoreImage

extension Notification.Name {
    /// A picture or a video has just been written.
    static let captureSaved = Notification.Name("DualStreamCaptureSaved")
}

/// One picture or video of the gallery.
struct CaptureItem: Identifiable, Hashable, Sendable {
    let url: URL
    let kind: ScreenshotWriter.Kind
    /// Name of the console's folder.
    let console: String
    let date: Date
    var id: URL { url }
    var isVideo: Bool { kind != .photo }
}

/// Reads the capture folder: <folder>/<console>/Photos|Vidéos|Clips.
enum CaptureLibrary {
    /// Both languages: the folders keep the name they had when they were created.
    private static let folders: [String: ScreenshotWriter.Kind] = ["Photos": .photo, "Vidéos": .video, "Videos": .video, "Clips": .clip]
    private static let pictures: Set<String> = ["png", "heic"], videos: Set<String> = ["mp4"]

    /// Newest first. `recordingSince`: the video being written now cannot be opened yet and is left out.
    static func scan(_ folder: URL, recordingSince: Date? = nil) -> [CaptureItem] {
        var items: [CaptureItem] = []
        for console in contents(of: folder) where isFolder(console) {
            let name = console.lastPathComponent
            for entry in contents(of: console) {
                if let kind = folders[entry.lastPathComponent.precomposedStringWithCanonicalMapping], isFolder(entry) {
                    for file in contents(of: entry) where (kind == .photo ? pictures : videos).contains(file.pathExtension.lowercased()) {
                        items.append(CaptureItem(url: file, kind: kind, console: name, date: date(of: file)))
                    }
                } else if pictures.contains(entry.pathExtension.lowercased()), entry.lastPathComponent.hasPrefix(name + " "), dateInName(entry) != nil {
                    // Before the three folders, pictures were saved here. The user may have chosen a folder that
                    // holds other things: only files named by DualStream are taken.
                    items.append(CaptureItem(url: entry, kind: .photo, console: name, date: date(of: entry)))
                }
            }
        }
        if let recordingSince { items.removeAll { $0.kind == .video && $0.date >= recordingSince.addingTimeInterval(-2) } }
        return items.sorted { $0.date != $1.date ? $0.date > $1.date : $0.url.lastPathComponent > $1.url.lastPathComponent }
    }

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func date(of file: URL) -> Date {
        dateInName(file) ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    /// "PS5 2026-12-19 à 10.41.32.png": still right after a copy to another disk.
    static func dateInName(_ file: URL) -> Date? {
        guard let match = file.lastPathComponent.firstMatch(of: #/(\d{4})-(\d{2})-(\d{2}) \D{1,4} (\d{2})\.(\d{2})\.(\d{2})/#) else { return nil }
        let o = match.output
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: Int(o.1), month: Int(o.2), day: Int(o.3),
                                                                         hour: Int(o.4), minute: Int(o.5), second: Int(o.6)))
    }

    /// New file next to the original, which is never changed.
    static func copyURL(of url: URL, suffix: String) -> URL {
        ScreenshotWriter.uniqueURL(in: url.deletingLastPathComponent(),
                                   name: url.deletingPathExtension().lastPathComponent + " " + suffix + ".mp4")
    }
}

// MARK: - Editing a video

/// Another shape than the one of the game: 9:16 for phones, or a square.
struct VerticalFraming: Equatable, Sendable {
    enum Style: String, CaseIterable, Sendable { case fill, whole }
    /// `fill`: the game fills the height, its sides are cut. `whole`: the whole picture over a blurred background.
    var style: Style = .fill
    /// Part kept with `fill`: 0 = left edge, 1 = right edge.
    var position: Double = 0.5

    static let size = CGSize(width: 1080, height: 1920), square = CGSize(width: 1080, height: 1080)
    var canvas = VerticalFraming.size

    func apply(to source: CIImage) -> CIImage {
        let picture = source.transformed(by: .init(translationX: -source.extent.minX, y: -source.extent.minY))
        let size = canvas, canvas = CGRect(origin: .zero, size: size)
        let width = picture.extent.width, height = picture.extent.height
        guard width > 0, height > 0 else { return source }
        func scaled(_ s: CGFloat, along x: CGFloat) -> CIImage {
            picture.samplingLinear()
                .transformed(by: .init(scaleX: s, y: s))
                .transformed(by: .init(translationX: (size.width - width * s) * x, y: (size.height - height * s) / 2))
        }
        let cover = max(size.height / height, size.width / width)
        guard style == .whole else { return scaled(cover, along: min(max(position, 0), 1)).cropped(to: canvas) }
        let back = Self.blurred(scaled(cover, along: 0.5), height: size.height).cropped(to: canvas)
        return scaled(min(size.width / width, size.height / height), along: 0.5).composited(over: back).cropped(to: canvas)
    }

    /// `height`: of the whole picture, so that a small one gets the same blur.
    private static func blurred(_ picture: CIImage, height: CGFloat) -> CIImage {
        picture.clampedToExtent().applyingGaussianBlur(sigma: 40 * height / size.height)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.12])
    }

    /// The same background for the preview, from a small image of the video.
    static func backdrop(_ small: CIImage, context: CIContext) -> CGImage? {
        context.createCGImage(blurred(small, height: small.extent.height), from: small.extent)
    }
}

/// Light, contrast and colour; 1 changes nothing.
struct VideoLook: Equatable, Sendable {
    var light = 1.0, contrast = 1.0, color = 1.0

    func apply(to picture: CIImage) -> CIImage {
        guard self != VideoLook() else { return picture }
        // On the values as they are shown: on linear light, a little contrast would already crush the dark parts.
        return picture.applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: (light - 1) * 0.5, kCIInputContrastKey: contrast, kCIInputSaturationKey: color])
            .applyingFilter("CISRGBToneCurveToLinear")
    }
}

/// What the player shows while the sliders move: read by the player on its own thread.
final class LiveLook: @unchecked Sendable {
    private let lock = NSLock()
    private var value = VideoLook()
    var look: VideoLook {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Everything chosen for a copy. Times are those of the original video, in seconds.
struct VideoEdit: Equatable, Sendable {
    enum Format: CaseIterable, Sendable {
        case original, vertical, square
        var canvas: CGSize? { self == .original ? nil : self == .vertical ? VerticalFraming.size : VerticalFraming.square }
    }
    enum Place: CaseIterable, Sendable { case top, middle, bottom }
    static let speeds = [0.25, 0.5, 1, 1.5, 2, 4]
    static let longestTitle = 80

    /// Parts kept, in order. Two neighbours that touch are only separated by a cut.
    var pieces: [TrimRange]
    var format = Format.original
    var framing = VerticalFraming()
    var speed = 1.0
    /// 0...2
    var volume = 1.0
    var isMuted = false
    var fades = false
    var title = ""
    var place = Place.bottom
    var look = VideoLook()

    init(duration: Double) { pieces = [TrimRange(start: 0, end: duration)] }

    /// The pieces without the cuts that remove nothing.
    var kept: [TrimRange] {
        pieces.reduce(into: []) { list, piece in
            if let last = list.last, piece.start - last.end < 0.001 { list[list.count - 1].end = piece.end } else { list.append(piece) }
        }
    }
    /// Length of the copy.
    var length: Double { pieces.reduce(0) { $0 + $1.end - $1.start } / speed }
    var words: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var changesPicture: Bool { format != .original || speed != 1 || !words.isEmpty || look != VideoLook() }
    /// A muted copy has no sound at all: nothing to compute.
    var changesSound: Bool { !isMuted && (volume != 1 || fades) }

    func isChanged(duration: Double) -> Bool {
        let kept = kept
        return changesPicture || changesSound || isMuted || kept.count != 1 || kept[0].start > 0.01 || kept[0].end < duration - 0.01
    }

    // MARK: Pieces

    /// The piece at `seconds`, or the nearest one.
    func piece(at seconds: Double) -> Int {
        pieces.firstIndex { seconds >= $0.start && seconds < $0.end }
            ?? pieces.indices.min { distance(pieces[$0], seconds) < distance(pieces[$1], seconds) } ?? 0
    }
    private func distance(_ p: TrimRange, _ t: Double) -> Double { max(p.start - t, t - p.end, 0) }

    func canCut(at seconds: Double) -> Bool {
        pieces.contains { seconds - $0.start >= TrimRange.shortest && $0.end - seconds >= TrimRange.shortest }
    }

    mutating func cut(at seconds: Double) {
        guard canCut(at: seconds) else { return }
        let i = piece(at: seconds), end = pieces[i].end
        pieces[i].end = seconds
        pieces.insert(TrimRange(start: seconds, end: end), at: i + 1)
    }

    mutating func remove(_ i: Int) { if pieces.count > 1, pieces.indices.contains(i) { pieces.remove(at: i) } }

    /// An end never goes over the piece next to it.
    mutating func moveStart(_ i: Int, to seconds: Double) { pieces[i].moveStart(to: max(seconds, i > 0 ? pieces[i - 1].end : 0)) }
    mutating func moveEnd(_ i: Int, to seconds: Double, duration: Double) {
        pieces[i].moveEnd(to: seconds, duration: i + 1 < pieces.count ? pieces[i + 1].start : duration)
    }

    // MARK: Sound

    /// `first` and `last`: first and last pieces, on the time of these tracks, where a second heard lasts `second`.
    func mix(_ tracks: [AVAssetTrack], first: TrimRange, last: TrimRange, second: Double) -> AVAudioMix? {
        guard isMuted || changesSound || speed != 1, !tracks.isEmpty else { return nil }
        let level = Float(isMuted ? 0 : volume)
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { track in
            let sound = AVMutableAudioMixInputParameters(track: track)
            sound.audioTimePitchAlgorithm = .spectral // voices keep their pitch
            sound.setVolume(level, at: .zero)
            if fades, !isMuted {
                let opening = min(second, (first.end - first.start) / 2), closing = min(second, (last.end - last.start) / 2)
                sound.setVolumeRamp(fromStartVolume: 0, toEndVolume: level, timeRange: CMTimeRange(start: time(first.start), duration: time(opening)))
                sound.setVolumeRamp(fromStartVolume: level, toEndVolume: 0, timeRange: CMTimeRange(start: time(last.end - closing), duration: time(closing)))
            }
            return sound
        }
        return mix
    }

    // MARK: Title

    /// The title alone on a clear picture: the same one is laid over the preview and over the copy.
    func titlePicture(_ canvas: CGSize) -> CGImage? {
        let words = words, width = Int(canvas.width), height = Int(canvas.height)
        guard !words.isEmpty, width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let unit = min(canvas.width, canvas.height), style = NSMutableParagraphStyle(), shadow = NSShadow()
        style.alignment = .center
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.75)
        shadow.shadowBlurRadius = unit * 0.014
        shadow.shadowOffset = NSSize(width: 0, height: -unit * 0.003)
        let text = NSAttributedString(string: words, attributes: [.font: NSFont.systemFont(ofSize: unit * 0.07, weight: .bold), .foregroundColor: NSColor.white,
                                                                  .paragraphStyle: style, .shadow: shadow])
        let room = canvas.width * 0.88, options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let tall = text.boundingRect(with: CGSize(width: room, height: .greatestFiniteMagnitude), options: options).height.rounded(.up)
        // On a phone, the buttons of the applications cover the top and the bottom.
        let margin = canvas.height * (canvas.height > canvas.width ? 0.14 : 0.07)
        let y = place == .top ? canvas.height - margin - tall : place == .middle ? (canvas.height - tall) / 2 : margin
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(with: CGRect(x: (canvas.width - room) / 2, y: y, width: room, height: tall), options: options)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// `size`: of the original video. `fps`: of the original video, only needed when the speed changes.
    func composition(for asset: AVAsset, size: CGSize, fps: Float) async throws -> AVVideoComposition {
        var framing = format == .original ? nil : framing
        if let canvas = format.canvas { framing?.canvas = canvas }
        let title = titlePicture(format.canvas ?? size).map { CIImage(cgImage: $0) }, look = look, shape = framing
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let game = look.apply(to: request.sourceImage), picture = shape?.apply(to: game) ?? game
            request.finish(with: title?.composited(over: picture).cropped(to: picture.extent) ?? picture, context: nil)
        }
        if let canvas = format.canvas { composition.renderSize = canvas }
        // A fast copy would keep every image, up to 240 per second.
        if speed != 1 {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid // else the duration below is ignored
            composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(min(60, max(24, fps.rounded()))))
        }
        // Phones and social networks: ordinary colours, also from an HDR game.
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return composition
    }
}

enum VideoEditor {
    enum Failure: Error, LocalizedError {
        case unreadable
        var errorDescription: String? { L("cette vidéo ne peut pas être lue") }
    }

    /// Last complete picture at or before `seconds`. A copy without encoding can only start there; DualStream writes
    /// one per second.
    static func keyframe(before seconds: Double, in track: AVAssetTrack) -> Double {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 60_000)) else { return seconds }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            guard cursor.stepInDecodeOrder(byCount: -1) == -1 else { break }
        }
        return max(0, cursor.presentationTimeStamp.seconds)
    }

    /// When only pieces are removed, the pictures are copied as they are: nothing is lost and it takes a moment.
    static func export(_ source: URL, _ edit: VideoEdit, as url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let asset = AVURLAsset(url: source), pieces = edit.kept
        guard let video = try await asset.loadTracks(withMediaType: .video).first, let first = pieces.first, let last = pieces.last else { throw Failure.unreadable }
        let (size, turn, fps, formats) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }

        let movie = AVMutableComposition()
        for piece in pieces { try await movie.insertTimeRange(CMTimeRange(start: time(piece.start), end: time(piece.end)), of: asset, at: movie.duration) }
        if edit.isMuted { movie.tracks(withMediaType: .audio).forEach(movie.removeTrack) }
        if edit.speed != 1 {
            movie.scaleTimeRange(CMTimeRange(start: .zero, duration: movie.duration), toDuration: CMTimeMultiplyByFloat64(movie.duration, multiplier: 1 / edit.speed))
        }
        movie.tracks(withMediaType: .video).first?.preferredTransform = turn

        let isHDR = formats.contains { $0.extensions[.transferFunction] == .transferFunction(.itu_R_2100_HLG) || $0.extensions[.transferFunction] == .transferFunction(.smpte_ST_2084_PQ) }
        let preset = !edit.changesPicture && !edit.changesSound ? AVAssetExportPresetPassthrough
            : isHDR && !edit.changesPicture ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: movie, presetName: preset) else { throw Failure.unreadable }
        session.outputURL = url
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        if edit.changesPicture {
            let shown = size.applying(turn)
            session.videoComposition = try await edit.composition(for: movie, size: CGSize(width: abs(shown.width), height: abs(shown.height)), fps: fps)
        }
        if edit.changesSound || edit.speed != 1 {
            let opening = (first.end - first.start) / edit.speed, closing = (last.end - last.start) / edit.speed, end = movie.duration.seconds
            session.audioTimePitchAlgorithm = .spectral
            session.audioMix = edit.mix(movie.tracks(withMediaType: .audio), first: TrimRange(start: 0, end: opening), last: TrimRange(start: end - closing, end: end), second: 1)
        }
        let running = Running(session: session)
        let watch = Task {
            while !Task.isCancelled {
                progress(Double(running.session.progress))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await withTaskCancellationHandler { await session.export() } onCancel: { running.session.cancelExport() }
        watch.cancel()
        guard session.status == .completed else {
            // Only what this export wrote: the name was free before it.
            try? FileManager.default.removeItem(at: url)
            if session.status == .cancelled { throw CancellationError() }
            throw session.error ?? Failure.unreadable
        }
    }

    /// Reading the progress and cancelling are allowed from any thread.
    private struct Running: @unchecked Sendable { let session: AVAssetExportSession }
}

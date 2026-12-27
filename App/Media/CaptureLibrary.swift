import Foundation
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

// MARK: - Cutting and vertical videos

/// 9:16 for phones.
struct VerticalFraming: Equatable, Sendable {
    enum Style: String, CaseIterable, Sendable { case fill, whole }
    /// `fill`: the game fills the height, its sides are cut. `whole`: the whole picture over a blurred background.
    var style: Style = .fill
    /// Part kept with `fill`: 0 = left edge, 1 = right edge.
    var position: Double = 0.5

    static let size = CGSize(width: 1080, height: 1920)

    func apply(to source: CIImage) -> CIImage {
        let picture = source.transformed(by: .init(translationX: -source.extent.minX, y: -source.extent.minY))
        let size = Self.size, canvas = CGRect(origin: .zero, size: size)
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

    func composition(for asset: AVAsset) async throws -> AVVideoComposition {
        let framing = self
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            request.finish(with: framing.apply(to: request.sourceImage), context: nil)
        }
        composition.renderSize = Self.size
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

    /// Without `vertical`, the pictures are copied as they are: nothing is lost and it takes a moment.
    static func export(_ source: URL, from start: Double, to end: Double, vertical: VerticalFraming?, as url: URL,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let asset = AVURLAsset(url: source)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty,
              let session = AVAssetExportSession(asset: asset, presetName: vertical == nil ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality)
        else { throw Failure.unreadable }
        session.outputURL = url
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60_000), end: CMTime(seconds: end, preferredTimescale: 60_000))
        if let vertical { session.videoComposition = try await vertical.composition(for: asset) }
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

import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Size and quality of a copy made to be sent: under 10 MB whenever its length allows it.
struct LightPlan: Equatable {
    static let limit = 9_300_000.0, sound = 96_000.0
    /// Bits per second of the pictures.
    let rate: Double
    /// Short side of the picture.
    let side: CGFloat
    let bytes: Double

    init(length: Double) {
        let length = max(length, 0.1)
        rate = min(4_000_000, max(250_000, Self.limit * 8 / length * 0.95 - Self.sound))
        side = rate > 1_800_000 ? 720 : rate > 800_000 ? 540 : 360
        bytes = (rate + Self.sound) * length / 8
    }
    var isUnderLimit: Bool { bytes < 10_000_000 }
}

enum VideoEditor {
    enum Failure: Error, LocalizedError {
        case unreadable
        var errorDescription: String? { L("cette vidéo ne peut pas être lue") }
    }

    /// A longer animation would weigh more than the video.
    static let longestGIF = 15.0
    private static let gifStep = 0.07, gifSide: CGFloat = 480

    /// Last complete picture at or before `seconds`. A copy without encoding can only start there; DualStream writes
    /// one per second.
    static func keyframe(before seconds: Double, in track: AVAssetTrack) -> Double {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 60_000)) else { return seconds }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            guard cursor.stepInDecodeOrder(byCount: -1) == -1 else { break }
        }
        return max(0, cursor.presentationTimeStamp.seconds)
    }

    /// The pieces one after the other, at their speed, with the music and the voices.
    private struct Montage {
        let movie: AVMutableComposition, sound: AVAudioMix?
        /// Of the original, as shown.
        let size: CGSize
        let fps: Float
        /// The light curve of an HDR game.
        let hdr: String?, isHEVC: Bool

        init(_ source: URL, _ edit: VideoEdit) async throws {
            let asset = AVURLAsset(url: source)
            guard let video = try await asset.loadTracks(withMediaType: .video).first, !edit.pieces.isEmpty else { throw Failure.unreadable }
            let (size, turn, fps, formats) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
            func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
            movie = AVMutableComposition()
            for piece in edit.kept { try await movie.insertTimeRange(CMTimeRange(start: time(piece.start), end: time(piece.end)), of: asset, at: movie.duration) }
            if edit.isMuted { movie.tracks(withMediaType: .audio).forEach(movie.removeTrack) }
            if edit.speed != 1 {
                movie.scaleTimeRange(CMTimeRange(start: .zero, duration: movie.duration), toDuration: CMTimeMultiplyByFloat64(movie.duration, multiplier: 1 / edit.speed))
            }
            movie.tracks(withMediaType: .video).first?.preferredTransform = turn
            var levels = edit.gameMix(movie.tracks(withMediaType: .audio), isCopy: true)
            levels += edit.bandMix(try await edit.addBand(to: movie))
            if edit.changesSound || edit.speed != 1 {
                let mix = AVMutableAudioMix()
                mix.inputParameters = levels
                sound = mix
            } else { sound = nil }
            let shown = size.applying(turn)
            (self.size, self.fps) = (CGSize(width: abs(shown.width), height: abs(shown.height)), fps)
            isHEVC = formats.contains { $0.mediaSubType == .hevc }
            hdr = formats.contains { $0.extensions[.transferFunction] == .transferFunction(.itu_R_2100_HLG) } ? AVVideoTransferFunction_ITU_R_2100_HLG
                : formats.contains { $0.extensions[.transferFunction] == .transferFunction(.smpte_ST_2084_PQ) } ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : nil
        }
    }

    /// Writes what `edit.output` asks for. Nothing is left behind by a copy that fails or is stopped.
    static func export(_ source: URL, _ edit: VideoEdit, as url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let montage = try await Montage(source, edit)
        do {
            switch edit.output {
            case .full: try await full(montage, edit, as: url, progress: progress)
            case .light: try await light(montage, edit, as: url, progress: progress)
            case .gif: try await gif(montage, edit, as: url, progress: progress)
            }
        } catch {
            // Only what this export wrote: the name was free before it.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// A copy where nothing is changed has the pictures as they are. With only pieces removed or another sound, they are
    /// drawn again for the badge, in the same kind of video: an HDR game keeps its colours.
    private static func full(_ montage: Montage, _ edit: VideoEdit, as url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let isDrawn = edit.changesPicture || edit.isMarked, hdr = edit.changesPicture ? nil : montage.hdr
        let preset = !isDrawn && !edit.changesSound ? AVAssetExportPresetPassthrough
            : !edit.changesPicture && (montage.isHEVC || hdr != nil) ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: montage.movie, presetName: preset) else { throw Failure.unreadable }
        session.outputURL = url
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        if isDrawn {
            // A fast copy would keep every image, up to 240 per second.
            let frame = edit.speed == 1 ? nil : CMTime(value: 1, timescale: CMTimeScale(min(60, max(24, montage.fps.rounded()))))
            session.videoComposition = try await edit.composition(for: montage.movie, size: montage.size, isCopy: true, frame: frame, hdr: hdr)
        }
        session.audioTimePitchAlgorithm = .spectral
        session.audioMix = montage.sound
        let running = Running(session: session)
        let watch = Task {
            while !Task.isCancelled {
                progress(Double(running.session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await withTaskCancellationHandler { await session.export() } onCancel: { running.session.cancelExport() }
        watch.cancel()
        guard session.status == .completed else {
            if session.status == .cancelled { throw CancellationError() }
            throw session.error ?? Failure.unreadable
        }
    }

    /// Reading the progress and cancelling are allowed from any thread.
    private struct Running: @unchecked Sendable { let session: AVAssetExportSession }

    private static func pictures(_ montage: Montage, _ edit: VideoEdit, scale: CGFloat, frame: CMTime, format: OSType) async throws -> AVAssetReaderVideoCompositionOutput {
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: montage.movie.tracks(withMediaType: .video), videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        // Never exactly 1: the pictures are then always put on an even size.
        output.videoComposition = try await edit.composition(for: montage.movie, size: montage.size, isCopy: true, frame: frame, scale: min(scale, 0.9999))
        output.alwaysCopiesSampleData = false
        return output
    }

    // MARK: Light copy

    private static func light(_ montage: Montage, _ edit: VideoEdit, as url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let plan = LightPlan(length: edit.length), canvas = edit.format.canvas ?? montage.size
        let reader = try AVAssetReader(asset: montage.movie), writer = try AVAssetWriter(url: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let shown = try await pictures(montage, edit, scale: plan.side / min(canvas.width, canvas.height), frame: CMTime(value: 1, timescale: 30), format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let size = shown.videoComposition?.renderSize ?? canvas
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: plan.rate, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoExpectedSourceFrameRateKey: 30, AVVideoMaxKeyFrameIntervalDurationKey: 2]])
        var lines = [Line(output: shown, input: video, reader: reader)]
        let tracks = montage.movie.tracks(withMediaType: .audio)
        if !tracks.isEmpty {
            let heard = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                                                                                         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
            heard.audioMix = montage.sound
            heard.audioTimePitchAlgorithm = .spectral
            lines.append(Line(output: heard, input: AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: LightPlan.sound]), reader: reader))
        }
        for line in lines {
            line.input.expectsMediaDataInRealTime = false
            guard reader.canAdd(line.output), writer.canAdd(line.input) else { throw Failure.unreadable }
            reader.add(line.output)
            writer.add(line.input)
        }
        guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? Failure.unreadable }
        writer.startSession(atSourceTime: .zero)
        let length = max(edit.length, 0.1)
        await withTaskGroup(of: Void.self) { group in
            for (i, line) in lines.enumerated() { group.addTask { await line.run { if i == 0 { progress(min(1, $0 / length)) } } } }
        }
        if Task.isCancelled { writer.cancelWriting(); throw CancellationError() }
        guard reader.status != .failed, writer.status == .writing else { writer.cancelWriting(); throw reader.error ?? writer.error ?? Failure.unreadable }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.unreadable }
    }

    /// One line, pictures or sound, from the reader to the file. Each is used from its own queue only.
    private struct Line: @unchecked Sendable {
        let output: AVAssetReaderOutput, input: AVAssetWriterInput
        let reader: AVAssetReader

        func run(_ at: @escaping @Sendable (Double) -> Void) async {
            let stop = StopSignal()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    let ended = StopSignal()
                    input.requestMediaDataWhenReady(on: DispatchQueue(label: "com.nadhir.dualstream.light", qos: .userInitiated)) {
                        while input.isReadyForMoreMediaData, !ended.isSet {
                            if !stop.isSet, let sample = output.copyNextSampleBuffer(), input.append(sample) {
                                at(sample.presentationTimeStamp.seconds)
                            } else {
                                ended.set()
                                input.markAsFinished()
                                done.resume()
                            }
                        }
                    }
                }
            } onCancel: { stop.set() }
        }
    }

    final class StopSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    // MARK: Animation

    private static func gif(_ montage: Montage, _ edit: VideoEdit, as url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let canvas = edit.format.canvas ?? montage.size, reader = try AVAssetReader(asset: montage.movie), length = min(edit.length, longestGIF)
        let output = try await pictures(montage, edit, scale: gifSide / max(canvas.width, canvas.height), frame: CMTime(seconds: gifStep, preferredTimescale: 600), format: kCVPixelFormatType_32BGRA)
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 600))
        guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
        let work = Animation(reader: reader, output: output)
        try await Task.detached(priority: .userInitiated) {
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, Int((length / gifStep).rounded(.up)), nil) else { throw Failure.unreadable }
            CGImageDestinationSetProperties(file, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            let context = CIContext(options: [.cacheIntermediates: false]), space = CGColorSpace(name: CGColorSpace.sRGB)!
            var count = 0
            while let sample = work.output.copyNextSampleBuffer(), let buffer = sample.imageBuffer {
                if work.stop.isSet { work.reader.cancelReading(); throw CancellationError() }
                try autoreleasepool {
                    let image = CIImage(cvPixelBuffer: buffer)
                    guard let drawn = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space) else { throw Failure.unreadable }
                    CGImageDestinationAddImage(file, drawn, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: gifStep]] as CFDictionary)
                }
                count += 1
                progress(min(0.9, Double(count) * gifStep / length * 0.9))
            }
            guard work.reader.status == .completed, count > 0, CGImageDestinationFinalize(file) else { throw work.reader.error ?? Failure.unreadable }
            progress(1)
        }.cancelled(by: work.stop)
    }

    private struct Animation: @unchecked Sendable {
        let reader: AVAssetReader, output: AVAssetReaderVideoCompositionOutput
        let stop = StopSignal()
    }

    // MARK: One picture

    /// The picture of the copy at `seconds` in the original.
    static func picture(of source: URL, _ edit: VideoEdit, at seconds: Double) async throws -> CGImage {
        let asset = AVURLAsset(url: source), generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if edit.changesPicture || edit.isMarked {
            guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
            let (size, turn) = try await video.load(.naturalSize, .preferredTransform), shown = size.applying(turn)
            generator.videoComposition = try await edit.composition(for: asset, size: CGSize(width: abs(shown.width), height: abs(shown.height)), isCopy: false)
        }
        return try await generator.image(at: CMTime(seconds: min(seconds, max(0, edit.duration - 0.02)), preferredTimescale: 60_000)).image
    }

    static func savePicture(of source: URL, _ edit: VideoEdit, at seconds: Double) async throws -> (URL, CGImage) {
        let image = try await picture(of: source, edit, at: seconds), url = try CaptureLibrary.pictureURL(of: source, at: seconds, type: "png")
        try await Task.detached(priority: .userInitiated) {
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw ScreenshotWriter.Failure.encode }
            CGImageDestinationAddImage(file, image, nil)
            guard CGImageDestinationFinalize(file) else { throw ScreenshotWriter.Failure.encode }
        }.value
        return (url, image)
    }
}

private extension Task where Failure == Error {
    /// Its value; cancelling the caller raises `stop`.
    func cancelled(by stop: VideoEditor.StopSignal) async throws -> Success {
        try await withTaskCancellationHandler { try await value } onCancel: { stop.set() }
    }
}

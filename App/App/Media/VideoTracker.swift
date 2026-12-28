import AVFoundation
import Vision

/// Finds again, image after image, what was in a frame: a name over a character, a message, a face.
enum VideoTracker {
    struct Result: Sendable {
        /// In the order of the video.
        var points: [VideoBlur.Point]
        /// Where it was lost; nil when it was followed to the end.
        var lostAt: Double?
    }

    /// Images looked at per second.
    private static let pace = 30.0
    /// Under this, what is found is no longer what was asked for.
    private static let least: Float = 0.3

    /// Follows what is in `frame` at `start` up to `end`, which may be before. `found`: as it goes.
    static func follow(_ url: URL, _ frame: CGRect, from start: Double, to end: Double, found: @escaping @Sendable (VideoBlur.Point) -> Void) async throws -> Result {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoEditor.Failure.unreadable }
        let size = try await track.load(.naturalSize)
        let film = Film(asset: asset, track: track, size: size)
        let work = Task.detached(priority: .userInitiated) { try search(film, frame, from: start, to: end, found: found) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private struct Film: @unchecked Sendable { let asset: AVAsset, track: AVAssetTrack, size: CGSize }

    private static func search(_ film: Film, _ frame: CGRect, from start: Double, to end: Double, found: (VideoBlur.Point) -> Void) throws -> Result {
        let handler = VNSequenceRequestHandler()
        // From the bottom left corner for Vision.
        var seen = VNDetectedObjectObservation(boundingBox: CGRect(x: frame.minX, y: 1 - frame.maxY, width: frame.width, height: frame.height))
        var points = [VideoBlur.Point(time: start, frame: frame)], lostAt: Double?
        let isForward = end >= start
        var weak = 0

        /// False when it is lost.
        func look(_ picture: CVPixelBuffer, _ time: Double) throws -> Bool {
            let request = VNTrackObjectRequest(detectedObjectObservation: seen)
            request.trackingLevel = .accurate
            try handler.perform([request], on: picture)
            guard let next = request.results?.first as? VNDetectedObjectObservation else { return false }
            // One doubtful image is a flash or an effect of the game; several are a loss.
            weak = next.confidence < least ? weak + 1 : 0
            guard weak < 4 else { points.removeLast(min(3, points.count - 1)); return false }
            seen = next
            // Never smaller than what was asked: the box found shrinks little by little, and would let an edge out.
            let box = next.boundingBox, width = min(1, max(frame.width, box.width)), height = min(1, max(frame.height, box.height))
            let point = VideoBlur.Point(time: time, frame: CGRect(x: min(max(0, box.midX - width / 2), 1 - width), y: min(max(0, 1 - box.midY - height / 2), 1 - height), width: width, height: height))
            points.append(point)
            found(point)
            return true
        }

        // A second at a time: going back needs the images of each second in the other order.
        var from = start
        search: while isForward ? from < end - 0.01 : from > end + 0.01 {
            try Task.checkCancellation()
            let to = isForward ? min(from + 1, end) : max(from - 1, end)
            var images = try images(film, min(from, to), max(from, to))
            if !isForward { images.reverse() }
            for (time, picture) in images where isForward ? time > from + 0.001 : time < from - 0.001 {
                try Task.checkCancellation()
                let isThere = try autoreleasepool { try look(picture, time) }
                if !isThere { lostAt = points.last?.time ?? time; break search }
            }
            from = to
        }
        if !isForward { points.reverse() }
        return Result(points: steady(points), lostAt: lostAt)
    }

    private static func images(_ film: Film, _ from: Double, _ to: Double) throws -> [(Double, CVPixelBuffer)] {
        let reader = try AVAssetReader(asset: film.asset), height = min(720, film.size.height), width = (film.size.width * height / max(film.size.height, 1) / 2).rounded() * 2
        let output = AVAssetReaderTrackOutput(track: film.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoEditor.Failure.unreadable }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 60_000), end: CMTime(seconds: to, preferredTimescale: 60_000))
        guard reader.startReading() else { throw reader.error ?? VideoEditor.Failure.unreadable }
        var images: [(Double, CVPixelBuffer)] = [], next = from
        while let sample = output.copyNextSampleBuffer() {
            let time = sample.presentationTimeStamp.seconds
            guard time >= next - 0.004, let picture = sample.imageBuffer else { continue }
            images.append((time, picture))
            next = max(next, time - 0.004) + 1 / pace
        }
        return images
    }

    /// Without the small shakes from one image to the next.
    static func steady(_ points: [VideoBlur.Point]) -> [VideoBlur.Point] {
        points.indices.map { i in
            let reach = min(2, i, points.count - 1 - i), near = points[(i - reach)...(i + reach)], n = Double(near.count)
            func mean(_ value: (CGRect) -> CGFloat) -> CGFloat { near.reduce(0) { $0 + value($1.frame) } / n }
            return VideoBlur.Point(time: points[i].time, frame: CGRect(x: mean(\.minX), y: mean(\.minY), width: mean(\.width), height: mean(\.height)))
        }
    }
}

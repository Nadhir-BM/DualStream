import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
import os

/// Records the game: a video started by the user, and the last 30 seconds kept in memory.
///
/// The frames are the decoded ones, as the console sent them. They are encoded again by the Mac's video
/// engine: the received stream cannot be cut as it is, because the console sends almost no complete picture
/// after the first one. Everything runs on its own queue, and frames are dropped here rather than making
/// the game wait.
final class GameRecorder: @unchecked Sendable {
    static let replaySeconds: Double = 30
    /// Decoded frames waiting for the encoder. More would take buffers away from the decoder.
    static let maximumWaitingFrames = 6

    enum Failure: Error, LocalizedError {
        case noFrames, encoder(OSStatus), writer(String)
        var errorDescription: String? {
            switch self {
            case .noFrames: return L("aucune image reçue de la console")
            case .encoder(let code): return L("l'encodeur vidéo du Mac a refusé (code %ld)", Int(code))
            case .writer(let text): return text
            }
        }
    }

    /// Recording stopped by itself (disk full, encoder lost). Called on a background queue.
    var onFailure: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "com.nadhir.dualstream.recorder", qos: .userInitiated)

    // Read by the decoding and network threads.
    private struct Gate { var isOpen = false; var voice = false; var waiting = 0; var dropped = 0 }
    private let gate = OSAllocatedUnfairLock(initialState: Gate())

    // Everything below is only used on `queue`.
    private var streamFPS = 60
    private var keepsReplay = false
    private var session: VTCompressionSession?
    private var clock = SampleBufferTimeline()
    private var audioClock = AudioClock()
    private var voice = VoiceMixer()
    private var replay: ReplayBuffer
    private var movie: MovieWriter?
    private var pendingURL: URL?
    private var needsKeyframe = false
    /// Encoded frames of a session that has been closed meanwhile are ignored.
    private var epoch = 0
    /// Files being closed, so that quitting the app can wait for them.
    private let closing = DispatchGroup()
    private var stream = 0

    init(replaySeconds: Double = GameRecorder.replaySeconds) {
        replay = ReplayBuffer(seconds: replaySeconds)
    }

    // MARK: Control

    /// Start of a stream: forgets the previous one.
    func prepare(streamFPS: Int, keepsReplay: Bool) {
        queue.async { [self] in
            stream += 1
            closeEncoder()
            self.streamFPS = max(streamFPS, 1)
            self.keepsReplay = keepsReplay
            clock = SampleBufferTimeline(streamFPS: self.streamFPS)
            audioClock = AudioClock()
            voice = VoiceMixer()
            replay.removeAll()
            updateGate()
        }
    }

    func setKeepsReplay(_ on: Bool) {
        queue.async { [self] in
            guard keepsReplay != on else { return }
            keepsReplay = on
            if !on { replay.removeAll() }
            closeEncoderIfUnused()
            updateGate()
        }
    }

    func setRecordsVoice(_ on: Bool) { gate.withLock { $0.voice = on } }

    /// The video starts with the next frame.
    func start(to url: URL) {
        queue.async { [self] in
            guard movie == nil, pendingURL == nil else { return }
            pendingURL = url
            needsKeyframe = true
            updateGate()
        }
    }

    func waitForFiles(until deadline: DispatchTime) { _ = closing.wait(timeout: deadline) }

    func stop(_ done: @escaping @Sendable (Result<URL, Error>) -> Void) {
        closing.enter()
        let completion: @Sendable (Result<URL, Error>) -> Void = { [closing] in done($0); closing.leave() }
        queue.async { [self] in
            // Frames already in the encoder come back on this queue, before the block below.
            if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
            queue.async { [self] in
                let done = movie
                movie = nil
                pendingURL = nil
                closeEncoderIfUnused()
                updateGate()
                guard let done else { return completion(.failure(Failure.noFrames)) }
                done.finish(completion)
            }
        }
    }

    /// Writes the last seconds to `url`; the buffer goes on.
    func saveReplay(to url: URL, _ done: @escaping @Sendable (Result<URL, Error>) -> Void) {
        closing.enter()
        let completion: @Sendable (Result<URL, Error>) -> Void = { [closing] in done($0); closing.leave() }
        queue.async { [self] in
            guard let first = replay.video.first else { return completion(.failure(Failure.noFrames)) }
            let video = replay.video, audio = replay.audio
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let writer = try MovieWriter(url: url, firstFrame: first, isLive: false)
                    try writer.write(video: video, audio: audio)
                    writer.finish(completion)
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    /// End of the stream. `completion` gets the video being recorded, if any.
    func finish(_ completion: @escaping @Sendable (Result<URL, Error>?) -> Void) {
        queue.async { [self] in
            let isRecording = movie != nil, stream = self.stream
            stop { completion(isRecording ? $0 : nil) }
            // `stop` has two steps on this queue: this one comes after them.
            queue.async { [self] in queue.async { [self] in
                guard stream == self.stream else { return } // another stream has already started
                keepsReplay = false
                replay.removeAll()
                closeEncoder()
                updateGate()
            } }
        }
    }

    // MARK: Frames and sound

    /// From the decoding thread, for every decoded frame. Costs one lock when nothing records.
    func appendVideo(_ buffer: CVPixelBuffer, receivedAt: CFTimeInterval, slots: Int, isHDR: Bool) {
        let accepted = gate.withLock { g -> Bool in
            guard g.isOpen else { return false }
            guard g.waiting < Self.maximumWaitingFrames else { g.dropped += 1; return false }
            g.waiting += 1
            return true
        }
        guard accepted else { return }
        queue.async { [self] in
            encode(buffer, receivedAt: receivedAt, slots: slots, isHDR: isHDR)
        }
    }

    /// From the network thread: interleaved 16-bit samples.
    func appendAudio(_ samples: UnsafePointer<Int16>, frames: Int, channels: Int, sampleRate: Double, receivedAt: CFTimeInterval) {
        guard frames > 0, channels > 0, sampleRate > 0, gate.withLock({ $0.isOpen }) else { return }
        let game = Self.stereo(samples, frames: frames, channels: channels)
        queue.async { [self] in
            var stereo = game
            if sampleRate == MicrophoneCaptureEngine.targetSampleRate { voice.mix(into: &stereo) }
            for chunk in audioClock.chunks(stereo, frames: frames, sampleRate: sampleRate, arrival: receivedAt) {
                if keepsReplay { replay.append(audio: chunk) }
                movie?.append(audio: chunk)
            }
        }
    }

    /// From the microphone: 48 kHz, one channel. Nothing comes here while it is muted in the game.
    func appendMicrophone(_ samples: UnsafeBufferPointer<Int16>) {
        guard gate.withLock({ $0.isOpen && $0.voice }) else { return }
        let copy = Array(samples)
        queue.async { [self] in voice.add(copy) }
    }

    /// The movie is always stereo: a single channel is doubled, only the front pair of more is kept.
    static func stereo(_ samples: UnsafePointer<Int16>, frames: Int, channels: Int) -> Data {
        guard channels != 2 else { return Data(bytes: samples, count: frames * 4) }
        var out = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            out[i * 2] = samples[i * channels]
            out[i * 2 + 1] = samples[i * channels + (channels > 1 ? 1 : 0)]
        }
        return out.withUnsafeBytes { Data($0) }
    }

    /// Frames not recorded because the encoder was late, since the start.
    var droppedFrames: Int { gate.withLock { $0.dropped } }

    /// Frames handed over and not yet back from the encoder.
    var waitingFrames: Int { gate.withLock { $0.waiting } }

    private func updateGate() {
        let open = keepsReplay || movie != nil || pendingURL != nil
        gate.withLock { $0.isOpen = open }
    }

    // MARK: Encoder

    /// 24 Mb/s for 1080p at 60 pictures per second, above what the console usually sends.
    static func bitrate(width: Int, height: Int, fps: Int) -> Int {
        let pixels = Double(width * height) / Double(1920 * 1080)
        return max(4_000_000, Int(24_000_000 * pixels * (fps >= 50 ? 1 : 0.65)))
    }

    private func encode(_ buffer: CVPixelBuffer, receivedAt: CFTimeInterval, slots: Int, isHDR: Bool) {
        var submitted = false
        defer { if !submitted { gate.withLock { $0.waiting -= 1 } } }
        guard keepsReplay || movie != nil || pendingURL != nil else { return }
        if session == nil {
            let status = openEncoder(for: buffer, isHDR: isHDR)
            guard status == noErr else { return fail(Failure.encoder(status)) }
        }
        guard let session else { return }
        let time = CMTime(seconds: clock.presentationTime(arrival: receivedAt, slots: slots), preferredTimescale: 1_000_000)
        var properties: CFDictionary?
        if needsKeyframe {
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            needsKeyframe = false
        }
        let epoch = self.epoch
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: time, duration: .invalid,
                                                     frameProperties: properties, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.gate.withLock { $0.waiting -= 1 }
            guard status == noErr, let sample else { return }
            self.queue.async { self.encoded(sample, epoch: epoch) }
        }
        submitted = status == noErr
        if status == kVTInvalidSessionErr {
            // Lost with the Mac's sleep or a graphics change: the next frame opens another one. A movie cannot
            // go on with another encoder: it is closed with what it holds.
            closeEncoder()
            if movie != nil { fail(Failure.encoder(status)) }
        }
    }

    private func encoded(_ sample: CMSampleBuffer, epoch: Int) {
        guard epoch == self.epoch else { return }
        if keepsReplay { replay.append(video: sample) }
        if let url = pendingURL, sample.isKeyframe {
            pendingURL = nil
            do {
                movie = try MovieWriter(url: url, firstFrame: sample, isLive: true)
            } catch {
                return fail(error)
            }
        }
        guard let movie else { return }
        movie.append(video: sample)
        if let error = movie.error { fail(error) }
    }

    private func fail(_ error: Error) {
        let wasRecording = movie != nil || pendingURL != nil
        // What was written before stays readable when the file can still be closed.
        movie?.finish { _ in }
        movie = nil
        pendingURL = nil
        closeEncoderIfUnused()
        updateGate()
        if wasRecording { onFailure?(error) }
    }

    private func openEncoder(for buffer: CVPixelBuffer, isHDR: Bool) -> OSStatus {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var created: VTCompressionSession?
        // H.264 opens everywhere (Discord, phones, Windows); HDR only exists in HEVC.
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: isHDR ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { return status == noErr ? -1 : status }
        func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(created, key: key, value: value) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, isHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, streamFPS as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, Self.bitrate(width: width, height: height, fps: streamFPS) as CFNumber)
        // One complete picture per second: the last 30 seconds can start on any of them.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, streamFPS as CFNumber)
        func color(_ key: CFString, _ sdr: CFString, _ hdr: CFString) -> CFTypeRef {
            isHDR ? hdr : (CVBufferCopyAttachment(buffer, key, nil) ?? sdr)
        }
        set(kVTCompressionPropertyKey_ColorPrimaries, color(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferColorPrimaries_ITU_R_2020))
        set(kVTCompressionPropertyKey_TransferFunction, color(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ))
        set(kVTCompressionPropertyKey_YCbCrMatrix, color(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVImageBufferYCbCrMatrix_ITU_R_2020))
        VTCompressionSessionPrepareToEncodeFrames(created)
        session = created
        epoch += 1
        replay.removeAll()
        return noErr
    }

    private func closeEncoder() {
        guard let session else { return }
        epoch += 1
        self.session = nil
        VTCompressionSessionInvalidate(session)
    }

    private func closeEncoderIfUnused() {
        if !keepsReplay, movie == nil, pendingURL == nil { closeEncoder() }
    }
}

extension CMSampleBuffer {
    /// A picture complete in itself: a video can start there.
    var isKeyframe: Bool {
        guard let list = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) as? [[CFString: Any]],
              let first = list.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }
}

// MARK: - Last seconds

/// Encoded frames and sound of the last seconds, always starting with a complete picture.
struct ReplayBuffer {
    let seconds: Double
    private(set) var video: [CMSampleBuffer] = []
    private(set) var audio: [CMSampleBuffer] = []

    init(seconds: Double) { self.seconds = seconds }

    var duration: Double {
        guard let first = video.first, let last = video.last else { return 0 }
        return (last.presentationTimeStamp - first.presentationTimeStamp).seconds
    }

    mutating func removeAll() {
        video.removeAll()
        audio.removeAll()
    }

    mutating func append(video sample: CMSampleBuffer) {
        let isKeyframe = sample.isKeyframe
        guard isKeyframe || !video.isEmpty else { return }
        video.append(sample)
        guard isKeyframe else { return }
        // The start moves on to the last complete picture that still leaves the whole length behind it.
        let limit = sample.presentationTimeStamp.seconds - seconds + 0.05 // a few ms of uneven arrival are not a second more
        guard let start = video.lastIndex(where: { $0.presentationTimeStamp.seconds <= limit && $0.isKeyframe }), start > 0 else { return }
        video.removeFirst(start)
        let from = video[0].presentationTimeStamp
        audio.removeFirst(audio.firstIndex { $0.presentationTimeStamp >= from } ?? audio.count)
    }

    mutating func append(audio sample: CMSampleBuffer) {
        guard !video.isEmpty else { return }
        audio.append(sample)
    }
}

// MARK: - Voice

/// Adds the voice to the game's sound. The two arrive on their own clocks: a short reserve absorbs the
/// difference, and what is too old is dropped so the voice never falls behind the picture.
struct VoiceMixer {
    static let reserve = 1_920 // 40 ms
    static let maximum = 9_600 // 200 ms
    private var waiting: [Int16] = []
    private var isPlaying = false

    mutating func add(_ samples: [Int16]) {
        waiting += samples
        if waiting.count > Self.maximum { waiting.removeFirst(waiting.count - Self.reserve) }
    }

    /// `stereo`: 16-bit stereo samples at 48 kHz.
    mutating func mix(into stereo: inout Data) {
        if !isPlaying { isPlaying = waiting.count >= Self.reserve }
        guard isPlaying else { return }
        let count = min(waiting.count, stereo.count / 4)
        stereo.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                out[i * 2] = Int16(clamping: Int32(out[i * 2]) + Int32(waiting[i]))
                out[i * 2 + 1] = Int16(clamping: Int32(out[i * 2 + 1]) + Int32(waiting[i]))
            }
        }
        waiting.removeFirst(count)
        if waiting.isEmpty { isPlaying = false }
    }
}

// MARK: - Sound times

/// Gives each piece of sound its time in the movie: one after the other without a gap, whatever the
/// network does to their arrival. Missing sound is replaced with silence, so it stays with the picture.
struct AudioClock {
    private var next: CFTimeInterval?
    private var rate: Double = 0
    static let largestGap = 0.12, largestLead = 0.3

    /// `pcm`: 16-bit stereo samples.
    mutating func chunks(_ pcm: Data, frames: Int, sampleRate: Double, arrival: CFTimeInterval) -> [CMSampleBuffer] {
        if rate != sampleRate { rate = sampleRate; next = nil }
        var start = next ?? arrival
        var out: [CMSampleBuffer] = []
        let late = arrival - start
        if late > 5 {
            start = arrival // the stream had stopped: nothing to fill
        } else if late > Self.largestGap {
            let missing = Int(late * sampleRate)
            if let silence = Self.sample(Data(count: missing * 4), frames: missing, sampleRate: sampleRate, at: start) { out.append(silence) }
            start += Double(missing) / sampleRate
        } else if late < -Self.largestLead {
            return [] // sound piled up after a stall: dropped until the times meet again
        }
        if let sample = Self.sample(pcm, frames: frames, sampleRate: sampleRate, at: start) { out.append(sample) }
        next = start + Double(frames) / sampleRate
        return out
    }

    static func sample(_ pcm: Data, frames: Int, sampleRate: Double, at time: CFTimeInterval) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &format) == noErr, let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: pcm.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: pcm.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block,
              pcm.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: pcm.count) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
                                                             presentationTimeStamp: CMTime(seconds: time, preferredTimescale: CMTimeScale(sampleRate)),
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return sample
    }
}

// MARK: - File

/// Writes encoded frames as they are, and the sound in AAC, to an MP4 file. Used from one queue at a time.
final class MovieWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let start: CMTime
    /// Samples the file is not ready for yet. A frame is never skipped: the following ones need it.
    private var waitingVideo: [CMSampleBuffer] = []
    private var waitingAudio: [CMSampleBuffer] = []

    var error: Error? { writer.status == .failed ? (writer.error ?? GameRecorder.Failure.writer(L("écriture du fichier impossible"))) : nil }

    init(url: URL, firstFrame: CMSampleBuffer, isLive: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: firstFrame.formatDescription)
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
        ])
        video.expectsMediaDataInRealTime = isLive
        audio.expectsMediaDataInRealTime = isLive
        start = firstFrame.presentationTimeStamp
        guard writer.canAdd(video), writer.canAdd(audio) else { throw GameRecorder.Failure.writer(L("écriture du fichier impossible")) }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? GameRecorder.Failure.writer(L("écriture du fichier impossible")) }
        writer.startSession(atSourceTime: start)
    }

    func append(video sample: CMSampleBuffer) {
        waitingVideo.append(sample)
        drain()
    }

    func append(audio sample: CMSampleBuffer) {
        guard sample.presentationTimeStamp >= start else { return }
        waitingAudio.append(sample)
        drain()
    }

    private func drain() {
        guard writer.status == .writing else { return }
        Self.drain(&waitingVideo, into: video)
        Self.drain(&waitingAudio, into: audio)
    }

    private static func drain(_ samples: inout [CMSampleBuffer], into input: AVAssetWriterInput) {
        var written = 0
        while written < samples.count, input.isReadyForMoreMediaData, input.append(samples[written]) { written += 1 }
        if written > 0 { samples.removeFirst(written) }
    }

    /// Everything at once (last seconds). Blocks until it is handed over.
    func write(video samples: [CMSampleBuffer], audio sound: [CMSampleBuffer]) throws {
        waitingVideo = samples
        waitingAudio = sound.filter { $0.presentationTimeStamp >= start }
        try flush(timeout: 30)
    }

    private func flush(timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(waitingVideo.isEmpty && waitingAudio.isEmpty) {
            drain()
            if let error { throw error }
            // A finished track no longer makes the other one wait for it.
            if waitingVideo.isEmpty { finishVideo() }
            if waitingAudio.isEmpty { finishAudio() }
            guard Date() < deadline else { throw GameRecorder.Failure.writer(L("le disque est trop lent")) }
            if !(waitingVideo.isEmpty && waitingAudio.isEmpty) { usleep(1_000) }
        }
    }

    private var videoFinished = false, audioFinished = false
    private func finishVideo() { if !videoFinished { videoFinished = true; video.markAsFinished() } }
    private func finishAudio() { if !audioFinished { audioFinished = true; audio.markAsFinished() } }

    func finish(_ completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        let url = writer.outputURL
        do { try flush(timeout: 5) } catch {
            // Closed all the same: what is written so far may be readable.
            if writer.status != .writing { return completion(.failure(error)) }
        }
        guard writer.status == .writing else { return completion(.failure(error ?? GameRecorder.Failure.writer(L("écriture du fichier impossible")))) }
        finishVideo()
        finishAudio()
        writer.finishWriting { [self] in
            if writer.status == .completed { completion(.success(url)) } else {
                completion(.failure(writer.error ?? GameRecorder.Failure.writer(L("écriture du fichier impossible"))))
            }
        }
    }
}

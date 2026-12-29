import Foundation
import AVFoundation
import QuartzCore
import os
import AudioToolbox
import CoreAudio

/// Low-latency PCM renderer (`AVAudioEngine` + `AVAudioSourceNode`) with an adaptive jitter buffer
/// and automatic CoreAudio output-device hot-swap recovery.
public final class AudioOutputEngine: @unchecked Sendable {
    // MARK: Real-time ring state (guarded by `lock`)
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var configuredBufferFrames: Int = 960
    private var isActive = false

    private var ring: [Int16] = []
    private var capacityFrames = 0
    private var channels = 2
    private var sampleRate: Double = 48_000
    private var writeFrame = 0
    private var readFrame = 0
    private var readFrac: Double = 0
    private var fillFrames = 0
    private var volume: Float = 1.0
    private var isMuted = false
    /// Headphone crossfeed (stereo only) and its low-pass state.
    private var crossfeedEnabled = false
    private var crossfeed = HeadphoneCrossfeed()

    private var playing = false
    private var fadeInRemaining = 0
    private var minimumBufferFrames = 960
    private var jitterTargetFrames = 1_440
    private var underrunBoostFrames = 0
    private var lastRenderFrames = 512
    private var rate: Double = 1.0
    private var pendingSkipFrames = 0
    private var boostDecayAccumulator = 0

    // Render-side control window
    private var windowMinLevel = Int.max
    private var windowRenderedFrames = 0
    private var windowLevelSum: Double = 0

    // A/V sync (guarded by `lock`)
    /// Complete video frame received → on screen, measured by the Metal presenter (0 = unknown).
    private var videoLatency: Double = 0
    private var videoLatencyUpdatedAt: CFTimeInterval = 0
    /// Output device latency reported by macOS (device + safety offset + stream), plus our I/O buffer.
    private var devicePresentationLatency: Double = 0
    private var ioBufferFrames = 0
    /// Silence still to play (frames) to delay audio that runs ahead of the picture.
    private var holdRemainingFrames = 0
    private var pendingHoldFrames = 0
    private var stats = AudioDiagnostics()

    /// What is played, for the microphone, which hears it too.
    let echoReference = EchoReference()

    // MARK: Producer jitter estimator state (guarded by `jitterLock` so `configure` and `enqueuePCM` never race)
    private struct JitterEstimatorState {
        var firstArrival: CFTimeInterval = 0
        var mediaFramesReceived: Double = 0
        var offsetBucketMins: [Double] = []
        var currentBucketStart: CFTimeInterval = 0
        var currentBucketMin: Double = .greatestFiniteMagnitude
        var latenessRing: [Double] = [Double](repeating: 0, count: 1_000)
        var latenessCount: Int = 0
        var latenessWrite: Int = 0
        var packetsSinceEstimate: Int = 0
    }
    private let jitterLock = OSAllocatedUnfairLock(initialState: JitterEstimatorState())

    private static let fadeFrames = 64
    private static let maxRateDeviation = 0.006
    private static let maxDelaySeconds = 0.30

    // MARK: Output device tracking
    /// macOS's default output device (replaceable in tests).
    private let outputDevice: @Sendable () -> AudioDeviceID?
    /// Restarts of the audio graph run one at a time, here.
    private let graphQueue = DispatchQueue(label: "com.nadhir.dualstream.audio-graph", qos: .userInteractive)
    private let restartToken = OSAllocatedUnfairLock(initialState: 0)
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    public convenience init() {
        self.init(outputDevice: { AudioOutputDeviceInfo.defaultDeviceID() })
    }

    init(outputDevice: @escaping @Sendable () -> AudioDeviceID?) {
        self.outputDevice = outputDevice
        lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        // `AVAudioEngineConfigurationChange` does not tell about every change of the default output: follow it.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.defaultOutputChanged() }
        var address = Self.defaultOutputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, graphQueue, listener) == noErr {
            defaultDeviceListener = listener
        }
    }

    deinit {
        if let defaultDeviceListener {
            var address = Self.defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, graphQueue, defaultDeviceListener)
        }
        stop()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: Public API

    public func setVolume(_ volume: Float) {
        os_unfair_lock_lock(lock)
        self.volume = max(0, min(1.5, volume))
        os_unfair_lock_unlock(lock)
    }

    /// Headphone crossfeed: removes the "inside the head", hard-panned feeling of stereo on headphones
    /// without delay or reverb. No effect on speakers' content other than a slight channel blend.
    public func setCrossfeed(_ enabled: Bool) {
        os_unfair_lock_lock(lock)
        if enabled != crossfeedEnabled { crossfeed.reset() }
        crossfeedEnabled = enabled
        os_unfair_lock_unlock(lock)
    }

    public func setMuted(_ muted: Bool) {
        os_unfair_lock_lock(lock)
        isMuted = muted
        os_unfair_lock_unlock(lock)
    }

    /// - Parameter bufferFrames: minimum playout buffer (the adaptive target never goes below it).
    public func configure(channels: UInt32, sampleRate: UInt32, bufferFrames: Int = 960) {
        stop()

        let ch = max(1, min(8, Int(channels)))
        let sr = Double(max(8_000, min(96_000, Int(sampleRate))))

        os_unfair_lock_lock(lock)
        self.channels = ch
        self.sampleRate = sr
        self.configuredBufferFrames = bufferFrames
        self.isActive = true
        capacityFrames = Int(sr) // 1 s of audio
        ring = [Int16](repeating: 0, count: capacityFrames * ch)
        writeFrame = 0
        readFrame = 0
        readFrac = 0
        fillFrames = 0
        playing = false
        fadeInRemaining = 0
        minimumBufferFrames = max(Int(sr * 0.005), min(bufferFrames, Int(sr * 0.1)))
        jitterTargetFrames = max(minimumBufferFrames, Int(sr * 0.03))
        underrunBoostFrames = 0
        rate = 1.0
        pendingSkipFrames = 0
        windowMinLevel = Int.max
        windowRenderedFrames = 0
        windowLevelSum = 0
        holdRemainingFrames = 0
        pendingHoldFrames = 0
        stats = AudioDiagnostics()
        os_unfair_lock_unlock(lock)

        jitterLock.withLock { state in
            state = JitterEstimatorState()
        }

        if !startAudioGraph(channels: ch, sampleRate: sr) { scheduleRestart(attempt: 1) }
    }

    private func startAudioGraph(channels ch: Int, sampleRate sr: Double) -> Bool {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr,
            channels: AVAudioChannelCount(ch),
            interleaved: false
        ) else { return false }

        let audioEngine = AVAudioEngine()
        // Play on the device that is the default one right now.
        if var device = outputDevice(), let unit = audioEngine.outputNode.audioUnit, Self.device(of: audioEngine) != device {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let node = AVAudioSourceNode(format: format) { [weak self] _, timestamp, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList), frames = Int(frameCount)
            self.render(into: buffers, frames: frames)
            if sr == EchoReference.sampleRate, timestamp.pointee.mFlags.contains(.hostTimeValid) {
                os_unfair_lock_lock(self.lock)
                let latency = self.devicePresentationLatency
                os_unfair_lock_unlock(self.lock)
                self.echoReference.write(buffers, frames: frames, time: AVAudioTime.seconds(forHostTime: timestamp.pointee.mHostTime) + latency)
            }
            return noErr
        }
        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
        Self.requestSmallIOBuffer(for: audioEngine, sampleRate: sr)

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRestart()
        }

        do {
            try audioEngine.start()
            let presentation = audioEngine.outputNode.presentationLatency
            var staleEngine: AVAudioEngine?
            var staleObserver: NSObjectProtocol?
            os_unfair_lock_lock(lock)
            devicePresentationLatency = presentation.isFinite ? max(0, presentation) : 0
            if isActive {
                staleEngine = engine
                staleObserver = configObserver
                engine = audioEngine
                sourceNode = node
                configObserver = observer
            } else {
                staleEngine = audioEngine
                staleObserver = observer
            }
            os_unfair_lock_unlock(lock)

            if let staleObserver { NotificationCenter.default.removeObserver(staleObserver) }
            if let staleEngine, staleEngine !== audioEngine { staleEngine.stop() }
            if staleEngine === audioEngine { audioEngine.stop() }
            return true
        } catch {
            NotificationCenter.default.removeObserver(observer)
            return false
        }
    }

    private static func device(of engine: AVAudioEngine) -> AudioDeviceID? {
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size) == noErr,
              device != 0 else { return nil }
        return device
    }

    /// Device the game sound is being played on (nil: not playing).
    var activeDevice: AudioDeviceID? {
        os_unfair_lock_lock(lock)
        let current = engine
        os_unfair_lock_unlock(lock)
        guard let current, current.isRunning else { return nil }
        return Self.device(of: current)
    }

    /// macOS's default output changed (menu bar, System Settings, headphones plugged in or disconnected…).
    func defaultOutputChanged() {
        NotificationCenter.default.post(name: .defaultAudioOutputChanged, object: nil)
        os_unfair_lock_lock(lock)
        let active = isActive
        os_unfair_lock_unlock(lock)
        guard active, let wanted = outputDevice(), activeDevice != wanted else { return }
        scheduleRestart()
    }

    /// One change sends several notifications: only the last one restarts the sound. A device that has just
    /// been connected may not be ready yet: try again for about 10 s.
    private func scheduleRestart(attempt: Int = 0) {
        let token = restartToken.withLock { $0 += 1; return $0 }
        let delay = attempt == 0 ? 0.1 : min(2, 0.25 * Double(attempt))
        graphQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.restartToken.withLock({ $0 == token }) else { return }
            if !self.restartAudioGraph(), attempt < 10 { self.scheduleRestart(attempt: attempt + 1) }
        }
    }

    /// False when the sound should be playing but could not be started.
    private func restartAudioGraph() -> Bool {
        os_unfair_lock_lock(lock)
        let active = isActive
        let ch = channels
        let sr = sampleRate
        let oldEng = engine
        let oldObs = configObserver
        engine = nil
        sourceNode = nil
        configObserver = nil
        os_unfair_lock_unlock(lock)

        if let oldObs { NotificationCenter.default.removeObserver(oldObs) }
        oldEng?.stop()
        guard active else { return true }

        // Drop what queued up meanwhile: the new device starts in sync with the picture.
        os_unfair_lock_lock(lock)
        readFrame = writeFrame
        readFrac = 0
        fillFrames = 0
        playing = false
        os_unfair_lock_unlock(lock)
        return startAudioGraph(channels: ch, sampleRate: sr)
    }

    public func enqueuePCM(samples: UnsafePointer<Int16>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(lock)
        let ch = channels
        let sr = sampleRate
        let cap = capacityFrames
        guard isActive, cap > 0, ch > 0 else {
            os_unfair_lock_unlock(lock)
            return
        }
        var frames = sampleCount / ch
        guard frames > 0 else {
            os_unfair_lock_unlock(lock)
            return
        }
        var src = samples
        if frames > cap / 2 {
            src = samples.advanced(by: (frames - cap / 2) * ch)
            frames = cap / 2
        }
        let overflow = fillFrames + frames - (cap - 2)
        if overflow > 0 {
            readFrame = (readFrame + overflow) % cap
            fillFrames -= overflow
        }
        ring.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            let first = min(frames, cap - writeFrame)
            base.advanced(by: writeFrame * ch).update(from: src, count: first * ch)
            if frames > first {
                base.update(from: src.advanced(by: first * ch), count: (frames - first) * ch)
            }
        }
        writeFrame = (writeFrame + frames) % cap
        fillFrames += frames
        os_unfair_lock_unlock(lock)

        updateJitterEstimate(arrival: now, frames: frames, sampleRate: sr)
    }

    /// Feeds the measured video latency (complete frame received → on screen), in seconds.
    /// Audio is then played with the same delay after arrival, so sound and picture line up.
    public func setVideoLatency(_ seconds: Double) {
        os_unfair_lock_lock(lock)
        if seconds > 0.001, seconds < 1 {
            videoLatency = seconds
            videoLatencyUpdatedAt = CACurrentMediaTime()
        } else {
            videoLatency = 0
        }
        os_unfair_lock_unlock(lock)
    }

    public func diagnostics() -> AudioDiagnostics {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        var d = stats
        d.jitterTargetMs = Double(jitterTargetFrames) / sampleRate * 1000
        d.deviceLatencyMs = devicePresentationLatency * 1000
        d.ioBufferMs = Double(ioBufferFrames) / sampleRate * 1000
        d.sampleRate = sampleRate
        return d
    }

    /// Asks the output device for a 256-frame I/O buffer (≈5 ms at 48 kHz) when it allows it.
    /// macOS keeps the smallest size any app asked for; Bluetooth outputs keep their own.
    private static func requestSmallIOBuffer(for engine: AVAudioEngine, sampleRate: Double) {
        guard let unit = engine.outputNode.audioUnit else { return }
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size) == noErr,
              device != 0 else { return }
        var rangeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var range = AudioValueRange()
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(device, &rangeAddress, 0, nil, &rangeSize, &range) == noErr else { return }
        let wanted = UInt32(max(256, Int(range.mMinimum.rounded(.up))))
        guard Double(wanted) <= range.mMaximum else { return }
        var current = UInt32(0)
        var currentSize = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(device, &address, 0, nil, &currentSize, &current) == noErr, current <= wanted { return }
        var value = wanted
        _ = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    public func stop() {
        os_unfair_lock_lock(lock)
        isActive = false
        let eng = engine
        let obs = configObserver
        engine = nil
        sourceNode = nil
        configObserver = nil
        fillFrames = 0
        readFrame = 0
        readFrac = 0
        writeFrame = 0
        playing = false
        os_unfair_lock_unlock(lock)

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        eng?.stop()
    }

    // MARK: Jitter estimation

    private func updateJitterEstimate(arrival now: CFTimeInterval, frames: Int, sampleRate sr: Double) {
        guard sr > 0 else { return }
        let p99Opt: Double? = jitterLock.withLock { state in
            if state.firstArrival == 0 {
                state.firstArrival = now
                state.currentBucketStart = now
            }
            let offset = (now - state.firstArrival) - state.mediaFramesReceived / sr
            state.mediaFramesReceived += Double(frames)

            state.currentBucketMin = min(state.currentBucketMin, offset)
            if now - state.currentBucketStart >= 0.5 {
                state.offsetBucketMins.append(state.currentBucketMin)
                if state.offsetBucketMins.count > 8 { state.offsetBucketMins.removeFirst() }
                state.currentBucketMin = .greatestFiniteMagnitude
                state.currentBucketStart = now
            }
            let base = min(state.offsetBucketMins.min() ?? state.currentBucketMin, state.currentBucketMin)
            let lateness = max(0, offset - base)

            state.latenessRing[state.latenessWrite] = lateness
            state.latenessWrite = (state.latenessWrite + 1) % state.latenessRing.count
            state.latenessCount = min(state.latenessCount + 1, state.latenessRing.count)
            state.packetsSinceEstimate += 1
            guard state.packetsSinceEstimate >= 25 || state.latenessCount < 25 else { return nil }
            state.packetsSinceEstimate = 0

            var sorted = Array(state.latenessRing.prefix(state.latenessCount))
            sorted.sort()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        }

        guard let p99 = p99Opt else { return }

        os_unfair_lock_lock(lock)
        let wanted = Int((p99 + 0.003) * sr) + lastRenderFrames
        jitterTargetFrames = min(Int(sr * Self.maxDelaySeconds), max(minimumBufferFrames, wanted))
        os_unfair_lock_unlock(lock)
    }

    // MARK: Render (real-time CoreAudio thread)

    private func render(into abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        for c in 0..<abl.count {
            abl[c].mData?.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: frames)
        }

        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        let ch = channels
        let cap = capacityFrames
        guard cap > 0, ch > 0, frames > 0 else { return }
        lastRenderFrames = frames
        let sr = sampleRate

        ioBufferFrames = frames
        // Silence that delays audio running ahead of the picture: nothing is consumed meanwhile.
        if holdRemainingFrames > 0 {
            holdRemainingFrames = max(0, holdRemainingFrames - frames)
            if holdRemainingFrames == 0 { fadeInRemaining = Self.fadeFrames }
            return
        }

        if underrunBoostFrames > 0 {
            boostDecayAccumulator += frames
            // An underrun adds 8 ms of margin, given back over ~3 s (was ~40 s per 8 ms, up to 5 min).
            let renderedPerReleasedFrame = 400
            if boostDecayAccumulator >= renderedPerReleasedFrame {
                let released = boostDecayAccumulator / renderedPerReleasedFrame
                underrunBoostFrames = max(0, underrunBoostFrames - released)
                boostDecayAccumulator -= released * renderedPerReleasedFrame
            }
        }

        let videoKnown = videoLatency > 0 && CACurrentMediaTime() - videoLatencyUpdatedAt < 3
        let deviceLatency = devicePresentationLatency + Double(frames) / sr
        var startThreshold = min(cap / 2, jitterTargetFrames + underrunBoostFrames)
        if videoKnown {
            // Start with as much audio queued as the picture is delayed (never less than the jitter margin).
            let syncFrames = Int((videoLatency - deviceLatency) * sr)
            startThreshold = min(Int(sr * Self.maxDelaySeconds), max(startThreshold, syncFrames))
        }
        if !playing {
            guard fillFrames >= startThreshold else { return }
            let excess = fillFrames - startThreshold
            if excess > 0 {
                readFrame = (readFrame + excess) % cap
                fillFrames -= excess
            }
            readFrac = 0
            rate = 1.0
            pendingSkipFrames = 0
            windowMinLevel = Int.max
            windowRenderedFrames = 0
            windowLevelSum = 0
            playing = true
            fadeInRemaining = Self.fadeFrames
        }

        windowMinLevel = min(windowMinLevel, fillFrames)
        windowRenderedFrames += frames
        windowLevelSum += Double(fillFrames) * Double(frames)
        if windowRenderedFrames >= Int(sr) {
            let desiredLow = frames + max(Int(sr * 0.006), jitterTargetFrames / 6) + underrunBoostFrames
            let averageLevel = windowLevelSum / Double(windowRenderedFrames)
            let decision = AudioDriftCorrector.decide(
                sampleRate: sr,
                minLevel: windowMinLevel,
                averageLevel: averageLevel,
                floorLevel: desiredLow,
                maxLevel: min(cap / 2, Int(sr * Self.maxDelaySeconds)),
                deviceLatency: deviceLatency,
                videoLatency: videoKnown ? videoLatency : nil,
                maxRateDeviation: Self.maxRateDeviation)
            switch decision.action {
            case .none: rate = 1.0
            case .rate(let r): rate = r
            case .skip(let n): pendingSkipFrames = n; rate = 1.0; stats.corrections += 1
            case .hold(let n): pendingHoldFrames = n; rate = 1.0; stats.corrections += 1
            }
            stats.bufferedMs = averageLevel / sr * 1000
            stats.avDriftMs = decision.driftSeconds.map { $0 * 1000 }
            stats.videoLatencyMs = videoKnown ? videoLatency * 1000 : nil
            stats.playbackRate = rate
            windowMinLevel = Int.max
            windowRenderedFrames = 0
            windowLevelSum = 0
        }

        let gain = isMuted ? Float(0) : volume
        let scale = gain / 32_768

        ring.withUnsafeBufferPointer { buf in
            guard let src = buf.baseAddress else { return }

            @inline(__always) func sample(_ frame: Int, _ c: Int) -> Float {
                Float(src[((readFrame + frame) % cap) * ch + c])
            }

            var skip = 0
            if pendingSkipFrames > 0, fillFrames >= pendingSkipFrames + frames + Self.fadeFrames + 1 {
                skip = pendingSkipFrames
            }
            pendingSkipFrames = 0
            // Starting a hold: fade the next few samples out, then play silence (see top of render).
            let startingHold = pendingHoldFrames > 0 && skip == 0
            let limit = startingHold ? min(frames, Self.fadeFrames) : frames

            var produced = 0
            var position = readFrac
            let step = skip > 0 ? 1.0 : rate
            while produced < limit {
                let i = Int(position)
                let frac = Float(position - Double(i))
                let needed = skip > 0 ? i + skip + 1 : i + 1
                if needed >= fillFrames { break }

                var envelope: Float = 1
                if startingHold {
                    envelope = Float(limit - produced) / Float(limit + 1)
                } else if fadeInRemaining > 0 {
                    envelope = Float(Self.fadeFrames - fadeInRemaining + 1) / Float(Self.fadeFrames)
                    fadeInRemaining -= 1
                }
                for c in 0..<min(ch, abl.count) {
                    guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    var value = sample(i, c) * (1 - frac) + sample(i + 1, c) * frac
                    if skip > 0 {
                        if produced < Self.fadeFrames {
                            let w = Float(produced + 1) / Float(Self.fadeFrames)
                            value = value * (1 - w) + sample(i + skip, c) * w
                        } else {
                            value = sample(i + skip, c)
                        }
                    }
                    dst[produced] = value * scale * envelope
                }
                produced += 1
                position += step
            }

            let consumed = Int(position) + skip
            readFrac = position - Double(Int(position))
            let used = min(consumed, fillFrames)
            readFrame = (readFrame + used) % cap
            fillFrames -= used

            if startingHold && produced == limit {
                holdRemainingFrames = max(0, pendingHoldFrames - (frames - produced))
                pendingHoldFrames = 0
                if holdRemainingFrames == 0 { fadeInRemaining = Self.fadeFrames }
            } else if produced < frames {
                stats.underruns += 1
                let fade = min(Self.fadeFrames, produced)
                for c in 0..<min(ch, abl.count) {
                    guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for k in 0..<fade {
                        dst[produced - fade + k] *= Float(fade - k) / Float(fade + 1)
                    }
                }
                playing = false
                readFrac = 0
                underrunBoostFrames = min(Int(sr * 0.08), underrunBoostFrames + Int(sr * 0.008))
            }
        }

        if crossfeedEnabled, ch == 2, abl.count >= 2,
           let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
           let right = abl[1].mData?.assumingMemoryBound(to: Float.self) {
            crossfeed.process(left: left, right: right, frames: frames, sampleRate: sr)
        }
    }
}

/// Gentle headphone crossfeed (in the spirit of Bauer's stereophonic-to-binaural filter): each ear also
/// gets the other channel low-passed at 700 Hz and 10.5 dB lower, as it would from speakers in a room.
/// No delay line and no reverb: zero added latency, the game's mix is otherwise unchanged.
public struct HeadphoneCrossfeed: Sendable {
    public static let cutoffHz: Double = 700
    public static let crossGain: Float = 0.3
    /// Keeps a centred (mono) sound at about the same loudness (+1 dB in the bass, −1.2 dB in the treble).
    public static let normalisation: Float = 1 / (1 + crossGain * 0.5)

    private var lowLeft: Float = 0
    private var lowRight: Float = 0

    public init() {}

    public mutating func reset() {
        lowLeft = 0
        lowRight = 0
    }

    public mutating func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        let a = Float(exp(-2 * Double.pi * Self.cutoffHz / max(8_000, sampleRate)))
        let b = 1 - a
        let g = Self.crossGain, n = Self.normalisation
        var ll = lowLeft, lr = lowRight
        for i in 0..<frames {
            let l = left[i], r = right[i]
            ll = b * l + a * ll
            lr = b * r + a * lr
            left[i] = (l + g * lr) * n
            right[i] = (r + g * ll) * n
        }
        // Denormal guard after silence.
        lowLeft = abs(ll) < 1e-20 ? 0 : ll
        lowRight = abs(lr) < 1e-20 ? 0 : lr
    }
}

extension Notification.Name {
    /// macOS's default audio output changed. Posted on a background queue.
    static let defaultAudioOutputChanged = Notification.Name("com.nadhir.dualstream.defaultAudioOutputChanged")
}

/// Current macOS output device, for the Audio settings page.
public struct AudioOutputDeviceInfo: Equatable, Sendable {
    public var name: String
    public var isBluetooth: Bool
    public var isHeadphoneLike: Bool
    /// Output latency macOS reports for it (device + safety offset), in milliseconds.
    public var reportedLatencyMs: Double

    static func defaultDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }
        return device
    }

    public static func current() -> AudioOutputDeviceInfo? {
        guard let device = defaultDeviceID() else { return nil }

        var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, &cfName) == noErr, let cfName else { return nil }
        let name = cfName.takeRetainedValue() as String

        func u32(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
            var a = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(device, &a, 0, nil, &s, &v) == noErr ? v : 0
        }
        let transport = u32(kAudioDevicePropertyTransportType)
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        // Data source of the built-in output: 'hdpn' when headphones are plugged into the jack.
        let source = u32(kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput)
        let headphoneLike = bluetooth || source == 0x6864_706E /* 'hdpn' */
        var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        var nominal: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(device, &rateAddress, 0, nil, &rateSize, &nominal)
        let rate = nominal > 0 ? nominal : 48_000
        let frames = Double(u32(kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput))
            + Double(u32(kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput))
        return AudioOutputDeviceInfo(name: name, isBluetooth: bluetooth, isHeadphoneLike: headphoneLike,
                                     reportedLatencyMs: frames / rate * 1000)
    }
}

/// Tells when the headphones go away or come back: unplugged, disconnected, or taken off when macOS then moves the
/// sound to another output. `onChange` is called at once, on its own queue, before the sound starts elsewhere.
final class HeadphoneWatch: @unchecked Sendable {
    enum Kind: Equatable { case headphones, usb, other }
    struct Output: Equatable { var device: AudioDeviceID?; var kind: Kind }

    /// USB: a headset or not, macOS does not say. Losing it counts, moving to it does not make up for lost headphones.
    static func isLost(from old: Output, to new: Output) -> Bool { old != new && old.kind != .other && new.kind != .headphones }

    static func current() -> Output {
        guard let device = AudioOutputDeviceInfo.defaultDeviceID() else { return Output(device: nil, kind: .other) }
        if AudioOutputDeviceInfo.current()?.isHeadphoneLike == true { return Output(device: device, kind: .headphones) }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        let known = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr
        return Output(device: device, kind: known && transport == kAudioDeviceTransportTypeUSB ? .usb : .other)
    }

    private let queue = DispatchQueue(label: "com.nadhir.dualstream.headphones", qos: .userInteractive)
    private let read: @Sendable () -> Output
    private let onChange: @Sendable (_ isLost: Bool) -> Void
    // On `queue`.
    private var output: Output
    private var isLost = false
    private var watched: AudioDeviceID?
    private var listener: AudioObjectPropertyListenerBlock?
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let defaultOutput = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    /// On some Macs the jack and the speakers are the same device: only its source changes.
    private static let source = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    init(read: @escaping @Sendable () -> Output = { HeadphoneWatch.current() }, onChange: @escaping @Sendable (_ isLost: Bool) -> Void) {
        (self.read, self.onChange, output) = (read, onChange, read())
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.update() }
        self.listener = listener
        var address = Self.defaultOutput
        AudioObjectAddPropertyListenerBlock(Self.system, &address, queue, listener)
        queue.sync { follow(output.device) }
    }

    deinit {
        guard let listener else { return }
        var address = Self.defaultOutput
        AudioObjectRemovePropertyListenerBlock(Self.system, &address, queue, listener)
        if let watched { address = Self.source; AudioObjectRemovePropertyListenerBlock(watched, &address, queue, listener) }
    }

    private func follow(_ device: AudioDeviceID?) {
        guard device != watched, let listener else { return }
        var address = Self.source
        if let watched { AudioObjectRemovePropertyListenerBlock(watched, &address, queue, listener) }
        watched = device
        if let device { AudioObjectAddPropertyListenerBlock(device, &address, queue, listener) }
    }

    /// On `queue`.
    private func update() {
        let new = read(), old = output
        guard new != old else { return }
        output = new
        follow(new.device)
        if Self.isLost(from: old, to: new) { isLost = true; onChange(true) } else if isLost, new.kind != .other { isLost = false; onChange(false) }
    }

    /// Tests only.
    func updateNow() { queue.sync { update() } }
}

/// Live audio figures for the diagnostics overlay.
public struct AudioDiagnostics: Sendable, Equatable {
    /// Average audio queued in the jitter buffer over the last second (measured).
    public var bufferedMs: Double = 0
    /// Jitter margin wanted from the measured packet arrival spread.
    public var jitterTargetMs: Double = 0
    /// Output latency reported by macOS for the current device (Bluetooth outputs are high).
    public var deviceLatencyMs: Double = 0
    /// Size of one render cycle of the output device.
    public var ioBufferMs: Double = 0
    public var sampleRate: Double = 0
    /// Video latency the audio is aligned on (nil while it is unknown, e.g. HDR10 path).
    public var videoLatencyMs: Double?
    /// Audio delay − video delay after arrival (positive: sound late). Estimated: assumes the console
    /// sends sound and picture of the same instant together (the stream carries no shared clock).
    public var avDriftMs: Double?
    /// Playback speed used to catch up drift (1 = normal, max ±0.6 %).
    public var playbackRate: Double = 1
    /// Times the buffer ran dry (each one is an audible gap).
    public var underruns = 0
    /// Large corrections (skip of late audio or short silence to wait for the picture).
    public var corrections = 0

    public init() {}
}

/// Decides, once per second, how the audio queue should move: keep sound aligned with the picture
/// (both delayed by the same amount after arrival) without letting the queue drop under the jitter margin.
public enum AudioDriftCorrector {
    public enum Action: Equatable {
        case none
        /// Play slightly faster (> 1) or slower (< 1).
        case rate(Double)
        /// Drop this many frames at once (cross-faded): audio far behind.
        case skip(Int)
        /// Insert this many frames of silence (faded): audio far ahead of the picture.
        case hold(Int)
    }

    /// Sound is allowed to trail the picture by up to this much (it is far less noticeable than leading).
    static let lateTolerance = 0.030
    static let earlyTolerance = 0.015
    /// Where corrections aim: sound a hair behind the picture.
    static let driftTarget = 0.005
    static let bigStep = 0.060

    public static func decide(
        sampleRate sr: Double,
        minLevel: Int,
        averageLevel: Double,
        floorLevel: Int,
        maxLevel: Int,
        deviceLatency: Double,
        videoLatency: Double?,
        maxRateDeviation: Double
    ) -> (action: Action, driftSeconds: Double?) {
        let removable = minLevel - floorLevel // frames that can go without risking a gap
        let big = Int(sr * bigStep)

        func speedUp(_ frames: Int) -> Action {
            if frames > big { return .skip(frames - Int(sr * 0.010)) }
            if frames > Int(sr * 0.004) { return .rate(1.0 + min(maxRateDeviation, Double(frames) / sr * 0.15)) }
            return .none
        }
        func protectFloor() -> Action? {
            guard removable < Int(sr * 0.001) else { return nil }
            return .rate(1.0 - min(maxRateDeviation, Double(-removable) / sr * 0.3 + 0.002))
        }

        guard let video = videoLatency else {
            // No picture timing: keep the queue as short as the jitter allows (lowest latency).
            if let p = protectFloor() { return (p, nil) }
            if removable > big { return (.skip(removable - Int(sr * 0.020)), nil) }
            return (speedUp(removable), nil)
        }

        let audioLatency = averageLevel / sr + deviceLatency
        let drift = audioLatency - video
        if let p = protectFloor() { return (p, drift) }
        if drift > lateTolerance {
            let wanted = Int((drift - driftTarget) * sr)
            return (speedUp(min(wanted, removable)), drift)
        }
        if drift < -earlyTolerance {
            let room = max(0, maxLevel - Int(averageLevel.rounded()))
            let wanted = min(Int((driftTarget - drift) * sr), room)
            if wanted > big { return (.hold(wanted), drift) }
            if wanted > Int(sr * 0.002) {
                return (.rate(1.0 - min(maxRateDeviation, Double(wanted) / sr * 0.3 + 0.002)), drift)
            }
        }
        return (.none, drift)
    }
}

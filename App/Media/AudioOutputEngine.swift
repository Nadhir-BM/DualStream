import Foundation
import AVFoundation
import QuartzCore
import os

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

    public init() {
        lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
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
        os_unfair_lock_unlock(lock)

        jitterLock.withLock { state in
            state = JitterEstimatorState()
        }

        startAudioGraph(channels: ch, sampleRate: sr)
    }

    private func startAudioGraph(channels ch: Int, sampleRate sr: Double) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr,
            channels: AVAudioChannelCount(ch),
            interleaved: false
        ) else { return }

        let audioEngine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            self.render(into: UnsafeMutableAudioBufferListPointer(audioBufferList), frames: Int(frameCount))
            return noErr
        }
        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleAudioDeviceChange()
        }

        do {
            try audioEngine.start()
            var staleEngine: AVAudioEngine?
            var staleObserver: NSObjectProtocol?
            os_unfair_lock_lock(lock)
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
        } catch {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func handleAudioDeviceChange() {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(self.lock)
            let active = self.isActive
            let ch = self.channels
            let sr = self.sampleRate
            let oldEng = self.engine
            let oldObs = self.configObserver
            self.engine = nil
            self.sourceNode = nil
            self.configObserver = nil
            os_unfair_lock_unlock(self.lock)

            if let oldObs { NotificationCenter.default.removeObserver(oldObs) }
            oldEng?.stop()
            guard active else { return }
            self.startAudioGraph(channels: ch, sampleRate: sr)
        }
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

        if underrunBoostFrames > 0 {
            boostDecayAccumulator += frames
            let renderedPerReleasedFrame = 4_000
            if boostDecayAccumulator >= renderedPerReleasedFrame {
                let released = boostDecayAccumulator / renderedPerReleasedFrame
                underrunBoostFrames = max(0, underrunBoostFrames - released)
                boostDecayAccumulator -= released * renderedPerReleasedFrame
            }
        }

        let startThreshold = min(cap / 2, jitterTargetFrames + underrunBoostFrames)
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
            playing = true
            fadeInRemaining = Self.fadeFrames
        }

        windowMinLevel = min(windowMinLevel, fillFrames)
        windowRenderedFrames += frames
        if windowRenderedFrames >= Int(sr) {
            let desiredLow = frames + max(Int(sr * 0.006), jitterTargetFrames / 6) + underrunBoostFrames
            let error = windowMinLevel - desiredLow
            if error > Int(sr * 0.06) {
                pendingSkipFrames = error - Int(sr * 0.02)
                rate = 1.0
            } else if error > Int(sr * 0.004) {
                rate = 1.0 + min(Self.maxRateDeviation, Double(error) / sr * 0.15)
            } else if error < Int(sr * 0.001) {
                rate = 1.0 - min(Self.maxRateDeviation, Double(-error) / sr * 0.3 + 0.002)
            } else {
                rate = 1.0
            }
            windowMinLevel = Int.max
            windowRenderedFrames = 0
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

            var produced = 0
            var position = readFrac
            let step = skip > 0 ? 1.0 : rate
            while produced < frames {
                let i = Int(position)
                let frac = Float(position - Double(i))
                let needed = skip > 0 ? i + skip + 1 : i + 1
                if needed >= fillFrames { break }

                var envelope: Float = 1
                if fadeInRemaining > 0 {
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

            if produced < frames {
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
    }
}

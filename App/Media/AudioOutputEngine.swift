import Foundation
import AVFoundation
import QuartzCore
import os

/// Low-latency PCM renderer (AVAudioEngine + AVAudioSourceNode) with an adaptive jitter buffer.
///
/// Remote Play audio does not arrive at a steady 10 ms rhythm: on Wi-Fi (and especially when
/// AWDL / AirDrop makes the radio hop channels) packets stall for ~100 ms and then arrive in a
/// burst. A fixed small buffer underruns at every stall and the old hard trim then threw the
/// burst away, which is what made the sound stutter.
///
/// - The **playout delay** is measured, not guessed: every packet's lateness against the media
///   clock is recorded and the start threshold covers the 99th percentile of the last ~10 s.
/// - **Drift / excess latency** is removed smoothly: playback speed is nudged by at most ±0.6 %
///   (inaudible), and large excesses are skipped with a short crossfade instead of a hard cut.
/// - **Underruns** fade out instead of clicking, re-buffer, and temporarily raise the margin.
public final class AudioOutputEngine: @unchecked Sendable {
    // MARK: Shared state (guarded by `lock`)
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var ring: [Int16] = []
    private var capacityFrames = 0
    private var channels = 2
    private var sampleRate: Double = 48_000
    private var writeFrame = 0          // next frame slot to write
    private var readFrame = 0           // integer part of the read position
    private var readFrac: Double = 0    // fractional part (for the ±0.6 % resampler)
    private var fillFrames = 0          // frames available from readFrame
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

    // Statistics
    private var underruns = 0

    // MARK: Producer-only state (touched only by enqueuePCM's thread)
    private var firstArrival: CFTimeInterval = 0
    private var mediaFramesReceived: Double = 0
    private var offsetBucketMins: [Double] = []
    private var currentBucketStart: CFTimeInterval = 0
    private var currentBucketMin = Double.greatestFiniteMagnitude
    private var latenessRing = [Double](repeating: 0, count: 1_000)
    private var latenessCount = 0
    private var latenessWrite = 0
    private var packetsSinceEstimate = 0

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

    /// Current playout delay held in the buffer, in milliseconds.
    public var bufferedMilliseconds: Double {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return sampleRate > 0 ? Double(fillFrames) * 1000 / sampleRate : 0
    }

    /// Number of times the buffer ran dry since `configure`.
    public var underrunCount: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return underruns
    }

    /// - Parameter bufferFrames: minimum playout buffer (the adaptive target never goes below it).
    public func configure(channels: UInt32, sampleRate: UInt32, bufferFrames: Int = 960) {
        stop()

        let ch = max(1, Int(channels))
        let sr = Double(max(8_000, Int(sampleRate)))

        os_unfair_lock_lock(lock)
        self.channels = ch
        self.sampleRate = sr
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
        underruns = 0
        firstArrival = 0
        mediaFramesReceived = 0
        offsetBucketMins.removeAll()
        currentBucketStart = 0
        currentBucketMin = .greatestFiniteMagnitude
        latenessCount = 0
        latenessWrite = 0
        packetsSinceEstimate = 0
        os_unfair_lock_unlock(lock)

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

        do {
            try audioEngine.start()
            os_unfair_lock_lock(lock)
            engine = audioEngine
            sourceNode = node
            os_unfair_lock_unlock(lock)
        } catch {
            // Audio device unavailable or failed to start
        }
    }

    public func enqueuePCM(samples: UnsafePointer<Int16>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(lock)
        let ch = channels
        let sr = sampleRate
        let cap = capacityFrames
        guard cap > 0, ch > 0 else {
            os_unfair_lock_unlock(lock)
            return
        }
        var frames = sampleCount / ch
        var src = samples
        if frames > cap / 2 {
            src = samples.advanced(by: (frames - cap / 2) * ch)
            frames = cap / 2
        }
        // Never overwrite unread audio: if the buffer is pathologically full, drop the oldest.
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
        let eng = engine
        engine = nil
        sourceNode = nil
        fillFrames = 0
        readFrame = 0
        readFrac = 0
        writeFrame = 0
        playing = false
        os_unfair_lock_unlock(lock)
        eng?.stop()
    }

    // MARK: Jitter estimation (producer thread)

    private func updateJitterEstimate(arrival now: CFTimeInterval, frames: Int, sampleRate sr: Double) {
        if firstArrival == 0 {
            firstArrival = now
            currentBucketStart = now
        }
        // Arrival time relative to when this packet's audio is due on the media clock.
        let offset = (now - firstArrival) - mediaFramesReceived / sr
        mediaFramesReceived += Double(frames)

        // Earliest-arrival baseline over the last ~4 s (follows slow clock drift).
        currentBucketMin = min(currentBucketMin, offset)
        if now - currentBucketStart >= 0.5 {
            offsetBucketMins.append(currentBucketMin)
            if offsetBucketMins.count > 8 { offsetBucketMins.removeFirst() }
            currentBucketMin = .greatestFiniteMagnitude
            currentBucketStart = now
        }
        let base = min(offsetBucketMins.min() ?? currentBucketMin, currentBucketMin)
        let lateness = max(0, offset - base)

        latenessRing[latenessWrite] = lateness
        latenessWrite = (latenessWrite + 1) % latenessRing.count
        latenessCount = min(latenessCount + 1, latenessRing.count)
        packetsSinceEstimate += 1
        guard packetsSinceEstimate >= 25 || latenessCount < 25 else { return }
        packetsSinceEstimate = 0

        var sorted = Array(latenessRing.prefix(latenessCount))
        sorted.sort()
        let p99 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]

        os_unfair_lock_lock(lock)
        // Cover the late packets plus one render quantum and a 3 ms guard.
        let wanted = Int((p99 + 0.003) * sr) + lastRenderFrames
        jitterTargetFrames = min(Int(sr * Self.maxDelaySeconds), max(minimumBufferFrames, wanted))
        os_unfair_lock_unlock(lock)
    }

    // MARK: Render (real-time thread)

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

        // Very slowly release the extra margin added after underruns (~0.25 ms per second),
        // so the same stall pattern does not drain the buffer again a few seconds later.
        if underrunBoostFrames > 0 {
            boostDecayAccumulator += frames
            let renderedPerReleasedFrame = 4_000 // 4 s rendered -> 1 ms released
            if boostDecayAccumulator >= renderedPerReleasedFrame {
                let released = boostDecayAccumulator / renderedPerReleasedFrame
                underrunBoostFrames = max(0, underrunBoostFrames - released)
                boostDecayAccumulator -= released * renderedPerReleasedFrame
            }
        }

        let startThreshold = min(cap / 2, jitterTargetFrames + underrunBoostFrames)
        if !playing {
            guard fillFrames >= startThreshold else { return }
            // Start (or resume) exactly at the target delay: discard any excess burst.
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

        // Steady-state control: the buffer low point (just before a late burst) should sit at
        // one render quantum + a small guard. Evaluated once per second.
        windowMinLevel = min(windowMinLevel, fillFrames)
        windowRenderedFrames += frames
        if windowRenderedFrames >= Int(sr) {
            let desiredLow = frames + max(Int(sr * 0.006), jitterTargetFrames / 6) + underrunBoostFrames
            let error = windowMinLevel - desiredLow
            if error > Int(sr * 0.06) {
                // Far too much delay (e.g. after a long stall): skip most of it with a crossfade.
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

            // Crossfaded skip of excess delay.
            var skip = 0
            if pendingSkipFrames > 0, fillFrames >= pendingSkipFrames + frames + Self.fadeFrames + 1 {
                skip = pendingSkipFrames
            }
            pendingSkipFrames = 0

            var produced = 0
            var position = readFrac // fractional read position relative to readFrame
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
                // Underrun: fade out what was written, then re-buffer with a larger margin.
                let fade = min(Self.fadeFrames, produced)
                for c in 0..<min(ch, abl.count) {
                    guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for k in 0..<fade {
                        dst[produced - fade + k] *= Float(fade - k) / Float(fade + 1)
                    }
                }
                playing = false
                readFrac = 0
                underruns += 1
                underrunBoostFrames = min(Int(sr * 0.08), underrunBoostFrames + Int(sr * 0.008))
            }
        }
    }
}

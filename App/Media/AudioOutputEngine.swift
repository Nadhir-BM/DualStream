import Foundation
import AVFoundation
import os

/// Low-latency PCM audio renderer using AVAudioEngine + AVAudioSourceNode,
/// an os_unfair_lock real-time-safe ring buffer, anti-drift trimming, and smooth underrun recovery.
public final class AudioOutputEngine: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var ringBuffer: [Int16] = []
    private var readIndex = 0
    private var writeIndex = 0
    private var filledCount = 0
    private var capacity = 0
    private var maxFillSamples = 0
    private var targetFillAfterTrim = 0
    private var channels: Int = 2
    private var sampleRate: Double = 48000
    private var volume: Float = 1.0
    private var isMuted: Bool = false
    private var hadUnderrun: Bool = true

    public init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        stop()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    public func setVolume(_ volume: Float) {
        os_unfair_lock_lock(lock)
        self.volume = max(0, min(1.5, volume))
        os_unfair_lock_unlock(lock)
    }

    public func setMuted(_ muted: Bool) {
        os_unfair_lock_lock(lock)
        self.isMuted = muted
        os_unfair_lock_unlock(lock)
    }

    public func configure(channels: UInt32, sampleRate: UInt32, bufferFrames: Int = 960) {
        stop()

        let ch = max(1, Int(channels))
        let sr = Double(max(8000, Int(sampleRate)))
        let effectiveFrames = max(240, bufferFrames)
        let ringSamples = max(effectiveFrames * ch * 8, Int(sr) * ch / 2)
        let maxFill = max(effectiveFrames * ch * 3, 1920 * ch)
        let trimTarget = min(maxFill, effectiveFrames * ch * 2)

        os_unfair_lock_lock(lock)
        self.channels = ch
        self.sampleRate = sr
        self.capacity = ringSamples
        self.maxFillSamples = maxFill
        self.targetFillAfterTrim = trimTarget
        self.ringBuffer = [Int16](repeating: 0, count: ringSamples)
        self.readIndex = 0
        self.writeIndex = 0
        self.filledCount = 0
        self.hadUnderrun = true
        os_unfair_lock_unlock(lock)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr,
            channels: AVAudioChannelCount(ch),
            interleaved: false
        ) else {
            return
        }

        let audioEngine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            self.fillAudioBuffers(abl: abl, frames: Int(frameCount))
            return noErr
        }

        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)

        do {
            try audioEngine.start()
            os_unfair_lock_lock(lock)
            self.engine = audioEngine
            self.sourceNode = node
            os_unfair_lock_unlock(lock)
        } catch {
            // Audio device unavailable or failed to start
        }
    }

    public func enqueuePCM(samples: UnsafePointer<Int16>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        guard capacity > 0 else { return }

        var srcOffset = 0
        var countToWrite = sampleCount
        if countToWrite >= capacity {
            srcOffset = countToWrite - capacity
            countToWrite = capacity
            readIndex = 0
            writeIndex = 0
            filledCount = 0
        } else if countToWrite > capacity - filledCount {
            let drop = countToWrite - (capacity - filledCount)
            readIndex = (readIndex + drop) % capacity
            filledCount -= drop
        }

        let firstChunk = min(countToWrite, capacity - writeIndex)
        let secondChunk = countToWrite - firstChunk
        ringBuffer.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            dstBase.advanced(by: writeIndex).update(from: samples.advanced(by: srcOffset), count: firstChunk)
            if secondChunk > 0 {
                dstBase.update(from: samples.advanced(by: srcOffset + firstChunk), count: secondChunk)
            }
        }
        writeIndex = (writeIndex + countToWrite) % capacity
        filledCount += countToWrite

        // Anti-drift latency cap: drop oldest samples if audio queues past maxFillSamples
        if maxFillSamples > 0 && filledCount > maxFillSamples {
            let alignedTarget = channels > 0 ? (targetFillAfterTrim / channels) * channels : targetFillAfterTrim
            let rawDrop = filledCount - alignedTarget
            let alignedDrop = channels > 0 ? (rawDrop / channels) * channels : rawDrop
            if alignedDrop > 0 {
                readIndex = (readIndex + alignedDrop) % capacity
                filledCount -= alignedDrop
                hadUnderrun = true
            }
        }
    }

    public func stop() {
        os_unfair_lock_lock(lock)
        let eng = engine
        engine = nil
        sourceNode = nil
        filledCount = 0
        readIndex = 0
        writeIndex = 0
        hadUnderrun = true
        os_unfair_lock_unlock(lock)

        eng?.stop()
    }

    private func fillAudioBuffers(abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        os_unfair_lock_lock(lock)
        let ch = channels
        let cap = capacity
        let availableFrames = ch > 0 ? (filledCount / ch) : 0
        let framesToRead = min(frames, availableFrames)
        let gain = isMuted ? Float(0) : volume
        let shouldFadeIn = hadUnderrun && framesToRead > 0

        for c in 0..<min(ch, abl.count) {
            if let ptr = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                ptr.initialize(repeating: 0, count: frames)
            }
        }

        if framesToRead > 0 && cap > 0 {
            let scale = gain / 32768.0
            let fadeFrames = shouldFadeIn ? min(32, framesToRead) : 0
            let samplesToRead = framesToRead * ch
            let firstSamples = min(samplesToRead, cap - readIndex)
            let secondSamples = samplesToRead - firstSamples

            ringBuffer.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress else { return }
                if ch == 2,
                   abl.count >= 2,
                   let dst0 = abl[0].mData?.assumingMemoryBound(to: Float.self),
                   let dst1 = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                    var f = 0
                    var i = 0
                    while i + 1 < firstSamples {
                        let ramp = (f < fadeFrames) ? (Float(f + 1) / Float(fadeFrames)) : 1.0
                        let s = scale * ramp
                        dst0[f] = Float(srcBase[readIndex + i]) * s
                        dst1[f] = Float(srcBase[readIndex + i + 1]) * s
                        f += 1
                        i += 2
                    }
                    var j = 0
                    while j + 1 < secondSamples {
                        let ramp = (f < fadeFrames) ? (Float(f + 1) / Float(fadeFrames)) : 1.0
                        let s = scale * ramp
                        dst0[f] = Float(srcBase[j]) * s
                        dst1[f] = Float(srcBase[j + 1]) * s
                        f += 1
                        j += 2
                    }
                } else {
                    var r = readIndex
                    for f in 0..<framesToRead {
                        let ramp = (f < fadeFrames) ? (Float(f + 1) / Float(fadeFrames)) : 1.0
                        let s = scale * ramp
                        for c in 0..<ch {
                            let sample = Float(srcBase[r]) * s
                            r += 1
                            if r == cap { r = 0 }
                            if c < abl.count, let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                                dst[f] = sample
                            }
                        }
                    }
                }
            }

            readIndex = (readIndex + samplesToRead) % cap
            filledCount -= samplesToRead
            hadUnderrun = (framesToRead < frames)
        } else {
            hadUnderrun = true
        }
        os_unfair_lock_unlock(lock)
    }
}

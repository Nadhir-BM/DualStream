import Foundation
import AVFoundation

/// Low-latency PCM audio renderer using AVAudioEngine + AVAudioSourceNode and a ring buffer.
public final class AudioOutputEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var ringBuffer: [Int16] = []
    private var readIndex = 0
    private var writeIndex = 0
    private var filledCount = 0
    private var capacity = 0
    private var channels: Int = 2
    private var sampleRate: Double = 48000
    private var volume: Float = 1.0
    private var isMuted: Bool = false

    public init() {}

    deinit {
        stop()
    }

    public func setVolume(_ volume: Float) {
        lock.lock()
        self.volume = max(0, min(1.5, volume))
        lock.unlock()
    }

    public func setMuted(_ muted: Bool) {
        lock.lock()
        self.isMuted = muted
        lock.unlock()
    }

    public func configure(channels: UInt32, sampleRate: UInt32, bufferFrames: Int = 1920) {
        stop()

        let ch = max(1, Int(channels))
        let sr = Double(max(8000, Int(sampleRate)))
        let ringSamples = max(bufferFrames * ch * 8, Int(sr) * ch / 2)

        lock.lock()
        self.channels = ch
        self.sampleRate = sr
        self.capacity = ringSamples
        self.ringBuffer = [Int16](repeating: 0, count: ringSamples)
        self.readIndex = 0
        self.writeIndex = 0
        self.filledCount = 0
        lock.unlock()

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
            let frames = Int(frameCount)
            self.fillAudioBuffers(abl: abl, frames: frames)
            return noErr
        }

        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)

        do {
            try audioEngine.start()
            lock.lock()
            self.engine = audioEngine
            self.sourceNode = node
            lock.unlock()
        } catch {
            // Audio device unavailable or failed to start
        }
    }

    public func enqueuePCM(samples: UnsafePointer<Int16>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard capacity > 0 else { return }

        let totalSamples = sampleCount
        var srcOffset = 0
        var countToWrite = totalSamples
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

        for i in 0..<countToWrite {
            ringBuffer[writeIndex] = samples[srcOffset + i]
            writeIndex = (writeIndex + 1) % capacity
        }
        filledCount += countToWrite
    }

    public func stop() {
        lock.lock()
        let eng = engine
        engine = nil
        sourceNode = nil
        filledCount = 0
        readIndex = 0
        writeIndex = 0
        lock.unlock()

        eng?.stop()
    }

    private func fillAudioBuffers(abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        lock.lock()
        let ch = channels
        let cap = capacity
        let availableFrames = ch > 0 ? (filledCount / ch) : 0
        let framesToRead = min(frames, availableFrames)
        let gain = isMuted ? Float(0) : volume

        for c in 0..<min(ch, abl.count) {
            if let ptr = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                ptr.initialize(repeating: 0, count: frames)
            }
        }

        if framesToRead > 0 && cap > 0 {
            let scale = gain / 32768.0
            for f in 0..<framesToRead {
                for c in 0..<ch {
                    let s = Float(ringBuffer[readIndex]) * scale
                    readIndex = (readIndex + 1) % cap
                    if c < abl.count, let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                        dst[f] = s
                    }
                }
            }
            filledCount -= framesToRead * ch
        }
        lock.unlock()
    }
}

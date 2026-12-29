import Accelerate
import AudioToolbox
import Foundation
import os

// MARK: - What the speakers play

/// The game's sound as it is played, with its time: what the microphone hears back from the speakers.
/// Written by the output's real-time thread, read by the microphone's.
final class EchoReference: @unchecked Sendable {
    static let sampleRate = 48_000.0
    private static let size = 1 << 16 // 1.4 s
    private let lock = OSAllocatedUnfairLock()
    private let ring = UnsafeMutablePointer<Float>.allocate(capacity: size)
    /// Samples written since the start, and when the next one is heard.
    private var written = 0
    private var nextTime = 0.0

    init() { ring.initialize(repeating: 0, count: Self.size) }
    deinit { ring.deallocate() }

    /// `time`: when the first sample leaves the speakers, in seconds of the host clock.
    func write(_ channels: UnsafeMutableAudioBufferListPointer, frames: Int, time: Double) {
        guard frames > 0, frames < Self.size / 4 else { return }
        lock.withLockUnchecked {
            let count = min(2, channels.count), gain = 1 / Float(max(1, count))
            for i in 0..<frames { ring[(written + i) & (Self.size - 1)] = 0 }
            for c in 0..<count {
                guard let data = channels[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<frames { ring[(written + i) & (Self.size - 1)] += data[i] * gain }
            }
            written += frames
            nextTime = time + Double(frames) / Self.sampleRate
        }
    }

    /// Number of the sample heard at `time`; nil when nothing has been played lately.
    func position(at time: Double) -> Double? {
        lock.withLockUnchecked {
            guard written > 0, abs(time - nextTime) < 1 else { return nil }
            return Double(written) + (time - nextTime) * Self.sampleRate
        }
    }

    func read(from start: Int, into out: inout [Float]) {
        lock.withLockUnchecked {
            for i in out.indices {
                let n = start + i
                out[i] = n >= 0 && n < written && n > written - Self.size ? ring[n & (Self.size - 1)] : 0
            }
        }
    }
}

// MARK: - Echo

/// Learns how the room sends the speakers back to the microphone, and takes that away. Adds no delay.
/// Works on pieces of 10 ms, in frequencies (partitioned adaptive filter). Two filters: one always learns, the other,
/// which is heard, only takes its place once it is clearly better. A voice that upsets the first is then never heard.
final class EchoCanceller {
    static let block = 480
    private static let size = 960
    private static let bins = size
    /// 200 ms of room.
    private static let parts = 20

    private struct Spectrum {
        var re = [Float](repeating: 0, count: EchoCanceller.bins), im = [Float](repeating: 0, count: EchoCanceller.bins)
        mutating func clear() { for i in re.indices { re[i] = 0; im[i] = 0 } }
    }

    private let forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
    private let inverse = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .INVERSE)!
    /// Last pieces played, the newest at `head`.
    private var played = [Spectrum](repeating: Spectrum(), count: parts)
    private var powers = [Float](repeating: 0, count: bins)
    private var head = 0
    private var learning = [Spectrum](repeating: Spectrum(), count: parts)
    private var heard = [Spectrum](repeating: Spectrum(), count: parts)
    private var before = [Float](repeating: 0, count: block)
    private var turn = 0
    private var levels = (mic: Float(0), learning: Float(0), heard: Float(0))
    private var better = 0
    private var gain: Float = 1
    private var zeros = [Float](repeating: 0, count: size)

    deinit {
        vDSP_DFT_DestroySetup(forward)
        vDSP_DFT_DestroySetup(inverse)
    }

    func reset() {
        for k in 0..<Self.parts { played[k].clear(); learning[k].clear(); heard[k].clear() }
        for i in before.indices { before[i] = 0 }
        levels = (0, 0, 0); better = 0; gain = 1
    }

    private func transform(_ x: [Float]) -> Spectrum {
        var out = Spectrum()
        vDSP_DFT_Execute(forward, x, zeros, &out.re, &out.im)
        return out
    }

    private func real(_ s: Spectrum) -> [Float] {
        var re = [Float](repeating: 0, count: Self.size), im = re
        vDSP_DFT_Execute(inverse, s.re, s.im, &re, &im)
        return vDSP.multiply(1 / Float(Self.size), re)
    }

    private func echo(_ filter: [Spectrum]) -> ArraySlice<Float> {
        var sum = Spectrum()
        for k in 0..<Self.parts {
            let x = played[(head + k) % Self.parts], w = filter[k]
            x.re.withUnsafeBufferPointer { xr in x.im.withUnsafeBufferPointer { xi in w.re.withUnsafeBufferPointer { wr in w.im.withUnsafeBufferPointer { wi in
                sum.re.withUnsafeMutableBufferPointer { sr in sum.im.withUnsafeMutableBufferPointer { si in
                    for i in 0..<Self.bins {
                        sr[i] += xr[i] * wr[i] - xi[i] * wi[i]
                        si[i] += xr[i] * wi[i] + xi[i] * wr[i]
                    }
                } }
            } } } }
        }
        return real(sum)[Self.block...]
    }

    /// `mic` and `reference`: 480 samples each.
    func process(_ mic: inout [Float], reference: [Float]) {
        head = (head + Self.parts - 1) % Self.parts
        played[head] = transform(before + reference)
        before = reference

        for i in powers.indices { powers[i] = 0 }
        for x in played { for i in 0..<Self.bins { powers[i] += x.re[i] * x.re[i] + x.im[i] * x.im[i] } }
        // Nothing has been played for 200 ms: nothing to take away, nothing to learn.
        let loudest = vDSP.maximum(powers)
        guard loudest > 1e-3 else { gain += (1 - gain) * 0.5; return }

        let guess = Array(echo(learning)), known = Array(echo(heard))
        let rest = vDSP.subtract(mic, guess)
        var out = vDSP.subtract(mic, known)

        // Learn from what is left, as fast as each frequency is loud.
        let error = transform([Float](repeating: 0, count: Self.block) + rest)
        let floor = loudest * 1e-4 + 1e-3
        for k in 0..<Self.parts {
            let x = played[(head + k) % Self.parts]
            learning[k].re.withUnsafeMutableBufferPointer { wr in
                x.re.withUnsafeBufferPointer { xr in x.im.withUnsafeBufferPointer { xi in error.re.withUnsafeBufferPointer { er in error.im.withUnsafeBufferPointer { ei in
                    for i in 0..<Self.bins { wr[i] += 0.5 * (xr[i] * er[i] + xi[i] * ei[i]) / (powers[i] + floor) }
                } } } }
            }
            learning[k].im.withUnsafeMutableBufferPointer { wi in
                x.re.withUnsafeBufferPointer { xr in x.im.withUnsafeBufferPointer { xi in error.re.withUnsafeBufferPointer { er in error.im.withUnsafeBufferPointer { ei in
                    for i in 0..<Self.bins { wi[i] += 0.5 * (xr[i] * ei[i] - xi[i] * er[i]) / (powers[i] + floor) }
                } } } }
            }
        }
        // Each part only describes its own 10 ms: what spills over is removed, a few parts at a time.
        for _ in 0..<4 {
            var w = real(learning[turn])
            for i in Self.block..<Self.size { w[i] = 0 }
            learning[turn] = transform(w)
            turn = (turn + 1) % Self.parts
        }

        let now = (mic: vDSP.sumOfSquares(mic), learning: vDSP.sumOfSquares(rest), heard: vDSP.sumOfSquares(out))
        levels.mic = 0.85 * levels.mic + 0.15 * now.mic
        levels.learning = 0.85 * levels.learning + 0.15 * now.learning
        levels.heard = 0.85 * levels.heard + 0.15 * now.heard
        better = levels.learning < 0.8 * levels.heard && levels.learning < 0.9 * levels.mic ? better + 1 : 0
        if better >= 6 {
            // One goes into the other over 10 ms: no click.
            for i in 0..<Self.block { let t = Float(i) / Float(Self.block); out[i] = (1 - t) * out[i] + t * rest[i] }
            heard = learning
            levels.heard = levels.learning
            better = 0
        } else if levels.learning > 4 * levels.heard || !levels.learning.isFinite {
            learning = heard
            levels.learning = levels.heard
        }
        // The room has changed (another device…): better the sound as it was than an echo made up.
        if levels.heard > 1.5 * levels.mic || !levels.heard.isFinite {
            reset()
            return
        }

        // Almost nothing left of a loud echo: nobody is speaking, and the rest goes too.
        let left = vDSP.sumOfSquares(out), removed = vDSP.sumOfSquares(known)
        let target: Float = left < 0.03 * removed ? 0.1 : 1, start = gain
        gain += (target - gain) * (target > gain ? 0.7 : 0.25)
        for i in 0..<Self.block { out[i] *= start + (gain - start) * Float(i) / Float(Self.block) }
        mic = out
    }
}

// MARK: - Fan and keyboard

/// macOS's own voice isolation. Measured on this kind of noise: 22 dB less, 56 ms later. Its "high quality" model
/// takes 92 ms, too long to talk with someone.
final class VoiceIsolation {
    private var unit: AudioUnit?
    private let input = UnsafeMutablePointer<Float>.allocate(capacity: EchoCanceller.block)
    private var time = 0.0
    /// Delay it adds, in seconds.
    private(set) var latency = 0.0

    init?() {
        input.initialize(repeating: 0, count: EchoCanceller.block)
        var wanted = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                               componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &wanted), AudioComponentInstanceNew(component, &unit) == noErr, let unit else { return nil }
        var format = AudioStreamBasicDescription(mSampleRate: EchoReference.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var frames = UInt32(EchoCanceller.block)
        var source = AURenderCallbackStruct(inputProc: { context, _, _, _, frames, list in
            guard let list, let out = UnsafeMutableAudioBufferListPointer(list)[0].mData, frames <= EchoCanceller.block else { return kAudioUnitErr_NoConnection }
            memcpy(out, context, Int(frames) * 4)
            return noErr
        }, inputProcRefCon: UnsafeMutableRawPointer(input))
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, formatSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, formatSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, 4) == noErr,
              AudioUnitSetParameter(unit, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0, 1 /* standard voice */, 0) == noErr,
              AudioUnitSetParameter(unit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, 100, 0) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &source, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else { return nil }
        var size = UInt32(MemoryLayout<Double>.size)
        AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size)
    }

    deinit {
        if let unit { AudioComponentInstanceDispose(unit) }
        input.deallocate()
    }

    func process(_ samples: inout [Float]) {
        guard let unit, samples.count == EchoCanceller.block else { return }
        input.update(from: samples, count: samples.count)
        var stamp = AudioTimeStamp()
        stamp.mFlags = .sampleTimeValid
        stamp.mSampleTime = time
        time += Double(samples.count)
        var flags = AudioUnitRenderActionFlags()
        var out = samples
        let result = out.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(buffer.count * 4), mData: buffer.baseAddress))
            return AudioUnitRender(unit, &flags, &stamp, 0, UInt32(buffer.count), &list)
        }
        if result == noErr { samples = out }
    }
}

// MARK: - Both

/// The microphone without the game coming back from the speakers, then without the fan and the keyboard.
/// Used by one thread at a time.
final class VoiceCleaner: @unchecked Sendable {
    private let reference: EchoReference?
    private let echo = EchoCanceller()
    private let isolation = VoiceIsolation()
    /// Where the game's sound is read, and how far that is from its clock.
    private var position: Int?
    private var drift = 0.0
    private var played = [Float](repeating: 0, count: EchoCanceller.block)
    /// The times macOS gives are not exact: the filter may find the echo up to this much before it is due.
    static let margin = 0.03

    var latency: Double { isolation?.latency ?? 0 }

    init(reference: EchoReference?) { self.reference = reference }

    /// `time`: when the first of the 480 samples was heard, in seconds of the host clock.
    func process(_ samples: inout [Int16], time: Double?) {
        guard samples.count == EchoCanceller.block else { return }
        var voice = samples.map { Float($0) / 32_768 }
        if follow(time) { echo.process(&voice, reference: played) }
        isolation?.process(&voice)
        for i in samples.indices { samples[i] = Int16(clamping: Int((voice[i] * 32_768).rounded())) }
    }

    /// Reads the game's sound of the same moment. The two devices do not count time exactly alike: one sample is
    /// skipped or repeated now and then, which the filter does not notice.
    private func follow(_ time: Double?) -> Bool {
        guard let reference, let time, let target = reference.position(at: time + Self.margin) else {
            position = nil
            return false
        }
        if let current = position {
            let error = target - Double(current)
            drift += (error - drift) * 0.02
            if abs(error) > 960 {
                position = Int(target)
                drift = 0
            } else if abs(drift) >= 1 {
                position = current + (drift > 0 ? 1 : -1)
                drift += drift > 0 ? -1 : 1
            }
        } else {
            position = Int(target)
            drift = 0
            echo.reset()
        }
        reference.read(from: position!, into: &played)
        position! += EchoCanceller.block
        return true
    }
}

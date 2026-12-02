import Foundation
import AVFoundation

/// Captures microphone audio on macOS, resamples to 48kHz stereo Int16,
/// and invokes onFrame with 480 stereo frames (960 Int16 samples) for Opus encoding.
public final class MicrophoneCaptureEngine: @unchecked Sendable {
    public static let samplesPerFrame = 480
    public static let targetSampleRate: Double = 48000
    public static let targetChannels: AVAudioChannelCount = 2

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var pendingSamples: [Int16] = []
    private let lock = NSLock()
    private var isCapturing = false

    public init() {}

    deinit {
        stop()
    }

    public func requestPermissionAndStart(onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void) async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let granted: Bool
        switch status {
        case .authorized:
            granted = true
        case .notDetermined:
            granted = await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }

        guard granted else { return false }
        return startCapture(onFrame: onFrame)
    }

    private func startCapture(onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void) -> Bool {
        stop()

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            return false
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            interleaved: true
        ) else {
            return false
        }

        guard let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            return false
        }

        lock.lock()
        self.engine = audioEngine
        self.converter = conv
        self.pendingSamples.removeAll()
        self.isCapturing = true
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, targetFormat: targetFormat, onFrame: onFrame)
        }

        do {
            try audioEngine.start()
            return true
        } catch {
            stop()
            return false
        }
    }

    public func stop() {
        lock.lock()
        let eng = engine
        engine = nil
        converter = nil
        isCapturing = false
        pendingSamples.removeAll()
        lock.unlock()

        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
    }

    private func processInputBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat,
        onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void
    ) {
        lock.lock()
        guard isCapturing, let conv = converter else {
            lock.unlock()
            return
        }
        lock.unlock()

        let ratio = Self.targetSampleRate / inputBuffer.format.sampleRate
        let outFrameCap = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 64)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrameCap) else {
            return
        }

        var error: NSError?
        var inputConsumed = false
        conv.convert(to: outputBuffer, error: &error) { _, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard error == nil, outputBuffer.frameLength > 0,
              let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return
        }

        let totalSamples = Int(outputBuffer.frameLength) * Int(Self.targetChannels)
        let chunkSize = Self.samplesPerFrame * Int(Self.targetChannels)

        var framesToEmit: [[Int16]] = []
        lock.lock()
        pendingSamples.append(contentsOf: UnsafeBufferPointer(start: int16Ptr, count: totalSamples))
        while pendingSamples.count >= chunkSize {
            let chunk = Array(pendingSamples.prefix(chunkSize))
            pendingSamples.removeFirst(chunkSize)
            framesToEmit.append(chunk)
        }
        lock.unlock()

        for var frame in framesToEmit {
            frame.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    onFrame(base)
                }
            }
        }
    }
}

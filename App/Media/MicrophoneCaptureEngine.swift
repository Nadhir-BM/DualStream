import Foundation
import AVFoundation

/// Captures microphone audio on macOS, resamples to 48 kHz mono Int16,
/// and invokes `onFrame` with 480 samples for native Opus encoding.
public final class MicrophoneCaptureEngine: @unchecked Sendable {
    public enum StartOutcome: Sendable {
        case started
        case permissionDenied
        case hardwareUnavailable
    }

    public static let samplesPerFrame = 480
    public static let targetSampleRate: Double = 48_000
    public static let targetChannels: AVAudioChannelCount = 1

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var converterInputSampleRate: Double = 0
    private var converterInputChannels: AVAudioChannelCount = 0
    private var configObserver: NSObjectProtocol?
    private var pendingSamples: [Int16] = []
    private var isCapturing = false

    public init() {}

    deinit {
        stop()
    }

    public func requestPermissionAndStart(
        onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void
    ) async -> StartOutcome {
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

        guard granted else { return .permissionDenied }
        return startCapture(onFrame: onFrame) ? .started : .hardwareUnavailable
    }

    private func startCapture(onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void) -> Bool {
        stop()

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            interleaved: true
        ) else {
            return false
        }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            return false
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange(onFrame: onFrame)
        }

        lock.lock()
        self.engine = audioEngine
        self.converter = nil
        self.converterInputSampleRate = 0
        self.converterInputChannels = 0
        self.configObserver = observer
        self.pendingSamples.removeAll()
        self.isCapturing = true
        lock.unlock()

        // Pass `format: nil` so AVAudioInputNode uses its native bus format; passing a cached
        // outputFormat throws an uncatchable NSException when Bluetooth/AirPods switch to HFP (16/24 kHz).
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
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

    private func handleConfigurationChange(onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void) {
        let shouldRestart = lock.withLock { isCapturing }
        guard shouldRestart else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, self.lock.withLock({ self.isCapturing }) else { return }
            _ = self.startCapture(onFrame: onFrame)
        }
    }

    public func stop() {
        lock.lock()
        let eng = engine
        let obs = configObserver
        engine = nil
        converter = nil
        converterInputSampleRate = 0
        converterInputChannels = 0
        configObserver = nil
        isCapturing = false
        pendingSamples.removeAll()
        lock.unlock()

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
    }

    private func processInputBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat,
        onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void
    ) {
        let inFormat = inputBuffer.format
        let inRate = inFormat.sampleRate
        let inChannels = inFormat.channelCount
        guard inRate > 0, inChannels > 0, inputBuffer.frameLength > 0 else { return }

        let conv: AVAudioConverter? = lock.withLock {
            guard isCapturing else { return nil }
            if let existing = converter,
               converterInputSampleRate == inRate,
               converterInputChannels == inChannels {
                return existing
            }
            guard let rebuilt = AVAudioConverter(from: inFormat, to: targetFormat) else {
                return nil
            }
            converter = rebuilt
            converterInputSampleRate = inRate
            converterInputChannels = inChannels
            return rebuilt
        }
        guard let conv else { return }

        let ratio = Self.targetSampleRate / inRate
        let estimatedFrames = Double(inputBuffer.frameLength) * ratio + 64.0
        guard estimatedFrames.isFinite, estimatedFrames > 0, estimatedFrames < 65_536 else { return }
        let outFrameCap = AVAudioFrameCount(estimatedFrames)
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
        if isCapturing {
            pendingSamples.append(contentsOf: UnsafeBufferPointer(start: int16Ptr, count: totalSamples))
            while pendingSamples.count >= chunkSize {
                let chunk = Array(pendingSamples.prefix(chunkSize))
                pendingSamples.removeFirst(chunkSize)
                framesToEmit.append(chunk)
            }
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

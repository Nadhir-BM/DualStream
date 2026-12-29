import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox

/// A microphone macOS offers (built-in, USB, headset, AirPods…).
public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let isBluetooth: Bool
}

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
    private var preferredDeviceUID = ""
    private var gain: Float = 1
    private var muted = false
    /// Takes the echo, the fan and the keyboard away; nil when the player does not want it.
    private var cleaner: VoiceCleaner?
    private var cleans = false
    private var echoReference: EchoReference?
    /// Highest sample level since the last `takePeakLevel()` (0...1).
    private var peakLevel: Float = 0
    /// UID of the device actually captured (nil = the macOS default input).
    private var activeDeviceUID: String?
    private var lastOnFrame: (@Sendable (UnsafeMutablePointer<Int16>) -> Void)?
    /// The user wants the microphone on (stays true while a device that just changed is being reopened).
    private var isWanted = false
    /// Bumped by every start, restart and stop: an older attempt must not turn the microphone back on.
    private var generation = 0
    private let startLock = NSLock()
    private let restartQueue = DispatchQueue(label: "com.nadhir.dualstream.microphone-restart", qos: .userInitiated)

    public init() {}

    // MARK: Options (safe to change while capturing)

    /// Microphone to capture ("" = the macOS default input). Takes effect at the next start.
    public func setPreferredDevice(uid: String) {
        lock.withLock { preferredDeviceUID = uid }
    }

    /// Linear gain applied before encoding (clipped to Int16).
    public func setGain(_ value: Float) {
        lock.withLock { gain = max(0, min(4, value)) }
    }

    /// Cleans the voice before it is sent and recorded. `reference`: what the speakers play.
    public func setCleaning(_ on: Bool) { setCleaning(on, reference: nil) }

    func setCleaning(_ on: Bool, reference: EchoReference?) {
        let needed = lock.withLock { () -> Bool in
            if let reference { echoReference = reference }
            cleans = on
            if !on { cleaner = nil }
            return on && isCapturing && cleaner == nil
        }
        if needed { prepareCleaner() }
    }

    /// Loading macOS's model takes a moment: never on the microphone's own thread.
    private func prepareCleaner() {
        let (wanted, reference) = lock.withLock { (cleans, echoReference) }
        guard wanted else { return }
        let new = VoiceCleaner(reference: reference)
        lock.withLock { if cleans { cleaner = new } }
    }

    /// Delay added by the cleaning, in seconds (nil: off).
    public var cleaningDelay: Double? { lock.withLock { cleaner?.latency } }

    /// Muted: nothing is handed to the encoder (the level meter keeps working so the user can check the mic).
    public func setMuted(_ value: Bool) {
        lock.withLock { muted = value }
    }

    /// Peak level since the previous call, 0...1, after the gain.
    public func takePeakLevel() -> Float {
        lock.withLock {
            let p = peakLevel
            peakLevel = 0
            return p
        }
    }

    /// True when the chosen microphone is missing and the default input is captured instead.
    public var isUsingFallbackDevice: Bool {
        lock.withLock { !preferredDeviceUID.isEmpty && activeDeviceUID != preferredDeviceUID }
    }

    // MARK: Devices

    /// Input devices macOS currently offers.
    public static func availableInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannelCount(id) > 0,
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            var tAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(id, &tAddress, 0, nil, &tSize, &transport)
            let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
            return AudioInputDevice(uid: uid, name: name, isBluetooth: bluetooth)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { inputChannelCount($0) > 0 && stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// Gain, clipping and peak measurement of one 48 kHz frame (pure, for tests).
    static func applyGain(_ samples: inout [Int16], gain: Float) -> Float {
        var peak: Int32 = 0
        if gain == 1 {
            for s in samples { peak = max(peak, abs(Int32(s))) }
        } else {
            for i in samples.indices {
                let v = Int32((Float(samples[i]) * gain).rounded())
                let clipped = Int16(clamping: v)
                samples[i] = clipped
                peak = max(peak, abs(Int32(clipped)))
            }
        }
        return min(1, Float(peak) / 32_767)
    }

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
        let current = lock.withLock { () -> Int in
            lastOnFrame = onFrame
            isWanted = true
            generation += 1
            return generation
        }
        if startCapture(onFrame: onFrame, generation: current) { return .started }
        lock.withLock { if generation == current { isWanted = false } }
        return .hardwareUnavailable
    }

    /// Captures again with the current options (another microphone chosen). False if it could not start.
    @discardableResult
    public func restartIfCapturing() -> Bool {
        let (wanted, onFrame, current) = lock.withLock { () -> (Bool, (@Sendable (UnsafeMutablePointer<Int16>) -> Void)?, Int) in
            if isWanted { generation += 1 }
            return (isWanted, lastOnFrame, generation)
        }
        guard wanted, let onFrame else { return false }
        return startCapture(onFrame: onFrame, generation: current)
    }

    private func startCapture(onFrame: @escaping @Sendable (UnsafeMutablePointer<Int16>) -> Void, generation current: Int) -> Bool {
        startLock.lock()
        defer { startLock.unlock() }
        teardown()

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
        // Chosen microphone: point the input unit at it before reading its format. Missing (unplugged,
        // AirPods put away): the macOS default input is used and `isUsingFallbackDevice` says so.
        let wantedUID = lock.withLock { preferredDeviceUID }
        var capturedUID: String? = nil
        if !wantedUID.isEmpty, let unit = inputNode.audioUnit, var device = Self.deviceID(forUID: wantedUID) {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &device, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status == noErr { capturedUID = wantedUID }
        }
        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            return false
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRestart()
        }

        // A new one each time: what the last one knew of the room is no longer true.
        prepareCleaner()

        lock.lock()
        guard generation == current else { // stopped or restarted meanwhile
            lock.unlock()
            NotificationCenter.default.removeObserver(observer)
            return false
        }
        self.engine = audioEngine
        self.converter = nil
        self.converterInputSampleRate = 0
        self.converterInputChannels = 0
        self.configObserver = observer
        self.pendingSamples.removeAll()
        self.isCapturing = true
        self.activeDeviceUID = capturedUID
        lock.unlock()

        // Pass `format: nil` so AVAudioInputNode uses its native bus format; passing a cached
        // outputFormat throws an uncatchable NSException when Bluetooth/AirPods switch to HFP (16/24 kHz).
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, when in
            self?.processInputBuffer(buffer, time: when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil, targetFormat: targetFormat, onFrame: onFrame)
        }

        do {
            try audioEngine.start()
            // Stopped while it was starting: nothing may be captured.
            if lock.withLock({ generation != current }) { teardown(); return false }
            return true
        } catch {
            teardown()
            return false
        }
    }

    /// The input device changed (headset connected, unplugged…). It may not be ready at once: try for about 10 s.
    func scheduleRestart(attempt: Int = 0) {
        let current = lock.withLock { () -> Int? in
            guard isWanted else { return nil }
            generation += 1
            return generation
        }
        guard let current else { return }
        let delay = attempt == 0 ? 0.1 : min(2, 0.25 * Double(attempt))
        restartQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let onFrame = self.lock.withLock { self.generation == current && self.isWanted ? self.lastOnFrame : nil }
            guard let onFrame else { return }
            if !self.startCapture(onFrame: onFrame, generation: current), attempt < 10,
               self.lock.withLock({ self.generation == current }) {
                self.scheduleRestart(attempt: attempt + 1)
            }
        }
    }

    public func stop() {
        lock.withLock {
            isWanted = false
            generation += 1
        }
        teardown()
    }

    private func teardown() {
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
        cleaner = nil
        activeDeviceUID = nil
        peakLevel = 0
        lock.unlock()

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
    }

    private func processInputBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        time: Double?,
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
        let frameGain = gain
        let isMuted = muted
        let cleaner = cleaner
        // The first piece starts with what was left of the buffer before.
        let start = time.map { $0 - Double(pendingSamples.count) / Self.targetSampleRate }
        if isCapturing {
            pendingSamples.append(contentsOf: UnsafeBufferPointer(start: int16Ptr, count: totalSamples))
            while pendingSamples.count >= chunkSize {
                framesToEmit.append(Array(pendingSamples.prefix(chunkSize)))
                pendingSamples.removeFirst(chunkSize)
            }
        }
        lock.unlock()
        var peak: Float = 0
        for i in framesToEmit.indices {
            cleaner?.process(&framesToEmit[i], time: start.map { $0 + Double(i * chunkSize) / Self.targetSampleRate })
            peak = max(peak, Self.applyGain(&framesToEmit[i], gain: frameGain))
        }
        lock.withLock { if isCapturing { peakLevel = max(peakLevel, peak) } }
        // Muted: the voice never leaves the Mac (the console is also told the mic is muted).
        if isMuted { return }

        for var frame in framesToEmit {
            frame.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    onFrame(base)
                }
            }
        }
    }
}

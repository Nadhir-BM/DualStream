import CoreAudio
import os
import XCTest
@testable import DualStream

/// The game sound follows macOS's default output without restarting the app. The "default" device is simulated
/// (the Mac's own setting is not touched), but the audio engine really runs on the real devices, muted.
final class AudioOutputSwitchTests: XCTestCase {
    private func outputDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                     mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr && bytes > 0
        }
    }

    private func waitForDevice(_ device: AudioDeviceID?, _ engine: AudioOutputEngine, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if engine.activeDevice == device { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func testSoundMovesToTheNewDefaultOutput() throws {
        guard let first = AudioOutputDeviceInfo.defaultDeviceID(), let second = outputDevices().first(where: { $0 != first }) else {
            throw XCTSkip("needs two audio outputs")
        }
        let current = OSAllocatedUnfairLock(initialState: first)
        let engine = AudioOutputEngine(outputDevice: { current.withLock { $0 } })
        defer { engine.stop() }
        engine.setMuted(true)
        engine.configure(channels: 2, sampleRate: 48_000)
        try XCTSkipUnless(waitForDevice(first, engine), "no usable audio output here")

        for target in [second, first, second] {
            current.withLock { $0 = target }
            let start = Date()
            engine.defaultOutputChanged()
            XCTAssertTrue(waitForDevice(target, engine), "sound did not follow the output")
            print(String(format: "AUDIO moved to device %d in %.2f s", target, Date().timeIntervalSince(start)))
        }
    }

    func testStoppedEngineStaysStopped() {
        let engine = AudioOutputEngine()
        engine.setMuted(true)
        engine.configure(channels: 2, sampleRate: 48_000)
        engine.stop()
        engine.defaultOutputChanged()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertNil(engine.activeDevice)
    }
}

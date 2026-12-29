import CoreAudio
import AudioToolbox
import DualStreamKit
import Foundation
import IOKit.hid

/// Plays the feedback of a PS5 on the DualSense controllers themselves: haptic audio on the two actuators,
/// adaptive triggers with the exact parameters of the game, classic rumble and the strength set on the PS5.
///
/// GameController offers none of that as the console sends it (no haptic audio, triggers rounded to its own
/// effects), so the controllers are written to directly, beside it: they are opened shared, never seized, and
/// GameController keeps the buttons, the light bar and the battery.
/// - Bluetooth: the haptic audio goes in output report 0x32, the rest in report 0x31.
/// - USB: the rest goes in output report 0x02, the haptic audio to channels 3 and 4 of the controller's sound card.
///
/// One instance serves one game: `start` when it begins, `finish` when it ends. Each controller has its own thread,
/// because writing over Bluetooth can block for tens of milliseconds: neither the main thread nor the network
/// thread ever waits for a controller.
final class DualSenseOutput: @unchecked Sendable {
    private let logger: DSTelemetryLogger
    private let queue = DispatchQueue(label: "com.nadhir.dualstream.dualsense-output", qos: .userInitiated)
    private let matching: [[String: Any]]
    /// Called on the main thread when the first controller becomes usable or the last one is lost.
    private let onAvailability: @MainActor (Bool) -> Void

    private let lock = DSUnfairLock()
    // Under `lock`.
    private var pads: [DualSensePad] = []
    private var wanted = DSPadFeedback.released
    private var gain: Float = 1
    private var finished = false
    private var announced = false

    // On `queue`.
    private var manager: IOHIDManager?
    private let writers = DispatchGroup()

    init(logger: DSTelemetryLogger, matching: [[String: Any]]? = nil, onAvailability: @escaping @MainActor (Bool) -> Void) {
        self.logger = logger
        self.onAvailability = onAvailability
        self.matching = matching ?? DualSenseMuteButtonMonitor.productIDs.map {
            [kIOHIDVendorIDKey as String: DualSenseMuteButtonMonitor.vendorID, kIOHIDProductIDKey as String: $0]
        }
    }

    /// A DualSense is being driven directly.
    var isActive: Bool { lock.withLock { pads.contains { $0.isUsable } } }

    func start() {
        // Kept alive by the manager's callbacks until `finish`.
        queue.async { [self] in
            guard manager == nil, !lock.withLock({ finished }) else { return }
            let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
            let context = Unmanaged.passRetained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(m, { context, _, _, device in
                guard let context else { return }
                Unmanaged<DualSenseOutput>.fromOpaque(context).takeUnretainedValue().added(device)
            }, context)
            IOHIDManagerRegisterDeviceRemovalCallback(m, { context, _, _, device in
                guard let context else { return }
                Unmanaged<DualSenseOutput>.fromOpaque(context).takeUnretainedValue().removed(device)
            }, context)
            IOHIDManagerSetDispatchQueue(m, queue)
            IOHIDManagerSetCancelHandler(m) { Unmanaged<DualSenseOutput>.fromOpaque(context).release() }
            // Open before activating, like the mute button monitor.
            let result = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
            if result != kIOReturnSuccess {
                logger.warning("Accès direct à la manette refusé (\(Self.hex(result))) : retour aux effets de macOS", subsystem: "Manette")
            }
            IOHIDManagerActivate(m)
            manager = m
        }
    }

    /// Releases the triggers and stops the vibrations, then lets go of the controllers.
    /// `wait`: the app is quitting or the Mac is going to sleep, so the last report must leave before this returns.
    func finish(wait: Bool) {
        let leaving = lock.withLock { () -> [DualSensePad] in
            finished = true
            return pads
        }
        leaving.forEach { $0.finish() }
        queue.async { [self] in
            // A controller matched just before `finished` was set is in the list by now.
            lock.withLock { pads }.forEach { $0.finish() }
            writers.notify(queue: queue) { [self] in
                lock.withLock { pads.removeAll() }
                guard let m = manager else { return }
                manager = nil
                IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
                IOHIDManagerCancel(m)
            }
        }
        if wait { _ = writers.wait(timeout: .now() + 0.4) }
    }

    // MARK: Feedback

    /// One haptic frame of the console, from the network thread. True when a controller plays it.
    func playHaptics(_ frame: UnsafeRawBufferPointer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var played = false
        for pad in pads where pad.playHaptics(frame, gain: gain) { played = true }
        return played
    }

    func setTriggers(left: DSRawTriggerEffect, right: DSRawTriggerEffect) {
        logger.debug("Gâchettes reçues : L2 \(Self.describe(left)), R2 \(Self.describe(right))", subsystem: "Manette")
        update { $0.leftTrigger = left; $0.rightTrigger = right }
    }

    func setRumble(left: UInt8, right: UInt8) {
        logger.debug("Vibration simple reçue : gauche \(left), droite \(right)", subsystem: "Manette")
        update { $0.rumbleLeft = left; $0.rumbleRight = right }
    }

    func setIntensity(haptics: DSEffectIntensity, triggers: DSEffectIntensity) {
        update { $0.hapticIntensity = haptics; $0.triggerIntensity = triggers }
    }

    /// Strength of the vibrations chosen in DualStream (0…1).
    func setGain(_ value: Float) { lock.withLock { gain = max(0, min(1, value)) } }

    private func update(_ change: (inout DSPadFeedback) -> Void) {
        let (all, state) = lock.withLock { () -> ([DualSensePad], DSPadFeedback) in
            change(&wanted)
            return (pads, wanted)
        }
        all.forEach { $0.apply(state) }
    }

    // MARK: Controllers (on `queue`)

    private func added(_ device: IOHIDDevice) {
        let pad = DualSensePad(device: device, logger: logger) { [weak self] in
            guard let self else { return }
            queue.async { self.announce() }
        }
        let accepted = lock.withLock { () -> Bool in
            guard !finished, !pads.contains(where: { $0.device === device }) else { return false }
            pads.append(pad)
            // The effects already running apply to a controller that joins or comes back during the game.
            pad.apply(wanted)
            return true
        }
        guard accepted else { return }
        logger.info("DualSense connectée (\(pad.isBluetooth ? "Bluetooth" : "USB")) : vibrations et gâchettes envoyées directement", subsystem: "Manette")
        writers.enter()
        pad.run { [writers] in writers.leave() }
        announce()
    }

    private func removed(_ device: IOHIDDevice) {
        let pad = lock.withLock { () -> DualSensePad? in
            guard let i = pads.firstIndex(where: { $0.device === device }) else { return nil }
            return pads.remove(at: i)
        }
        guard let pad else { return }
        pad.lost()
        logger.info("DualSense déconnectée", subsystem: "Manette")
        announce()
    }

    private func announce() {
        let change = lock.withLock { () -> Bool? in
            let now = !finished && pads.contains { $0.isUsable }
            guard now != announced else { return nil }
            announced = now
            return now
        }
        guard let change else { return }
        let tell = onAvailability
        DispatchQueue.main.async { MainActor.assumeIsolated { tell(change) } }
    }

    static func hex(_ code: IOReturn) -> String { "0x" + String(UInt32(bitPattern: code), radix: 16) }
    private static func describe(_ e: DSRawTriggerEffect) -> String {
        ([e.mode] + e.params).map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

/// One DualSense and the thread that writes to it.
private final class DualSensePad: @unchecked Sendable {
    let device: IOHIDDevice
    let isBluetooth: Bool
    private let logger: DSTelemetryLogger
    private let onFailure: () -> Void
    private let speaker: DualSenseUSBHaptics?

    /// Frames gathered before an effect starts: just over one report, so the first one is full.
    private static let prefill = 66
    /// An effect shorter than that starts anyway after this delay.
    private static let prefillDelay = 0.024
    /// Rumble messages are ignored while haptic audio was felt this recently: the actuators can only do one of them.
    private static let hapticsHold = 0.15
    private static let maxFailures = 10

    private let condition = NSCondition()
    // Under `condition`.
    private var wanted = DSPadFeedback.released
    private var queue = DSHapticQueue()
    private var firstFrameAt = 0.0
    private var lastFeltAt = -1.0
    private var stopping = false
    private var gone = false
    private var failed = false
    private var received = 0
    private var peak: Int32 = 0

    // Writer thread only.
    private var sequence: UInt8 = 0
    private var counter: UInt8 = 0
    private var improvedRumble = true
    private var report = [UInt8](repeating: 0, count: DSDualSenseReport.bluetoothHapticsSize)
    private var failures = 0
    private var pacer = DSBluetoothPacer()
    /// The last report did not end where the next one starts.
    private var brokenWave = false
    private var stats = Stats()

    private struct Stats {
        var since = 0.0
        var reports = 0, states = 0, gaps = 0, dropped = 0
        var slowest = 0.0, total = 0.0
    }

    init(device: IOHIDDevice, logger: DSTelemetryLogger, onFailure: @escaping () -> Void) {
        self.device = device
        self.logger = logger
        self.onFailure = onFailure
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        isBluetooth = transport.localizedCaseInsensitiveContains("bluetooth")
        speaker = isBluetooth ? nil : DualSenseUSBHaptics(logger: logger)
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    var isUsable: Bool { condition.withLock { !failed && !gone } }

    func apply(_ state: DSPadFeedback) {
        condition.withLock {
            guard wanted != state else { return }
            wanted = state
            condition.signal()
        }
    }

    /// Queues one haptic frame. False when this controller cannot play it.
    func playHaptics(_ frame: UnsafeRawBufferPointer, gain: Float) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !failed, !gone, !stopping else { return false }
        self.gain = gain
        let muted = wanted.hapticIntensity == .off || gain <= 0
        var level: Int32 = 0
        if let speaker {
            guard speaker.isRunning else { return false }
            level = speaker.push(frame, gain: muted ? 0 : gain)
        } else if muted {
            queue.clear()
        } else {
            if queue.count == 0 { firstFrameAt = Self.now() }
            level = queue.push(frame)
            condition.signal()
        }
        received += 1
        peak = max(peak, level)
        // Under one step of the 8-bit samples nothing is felt.
        if level >= 128 {
            // Gives the actuators back to the haptic audio if a rumble held them.
            if wanted.rumbleLeft > 0 || wanted.rumbleRight > 0 { condition.signal() }
            lastFeltAt = Self.now()
        }
        return true
    }
    private var gain: Float = 1

    func finish() {
        condition.withLock { stopping = true; condition.signal() }
    }

    func lost() {
        condition.withLock { gone = true; condition.signal() }
    }

    func run(completion: @escaping () -> Void) {
        let thread = Thread { [self] in
            speaker?.start()
            prepare()
            loop()
            speaker?.stop()
            completion()
        }
        thread.name = "DualStream DualSense"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Reads the firmware version: it decides how rumble is asked for.
    private func prepare() {
        var info = [UInt8](repeating: 0, count: 64)
        var size = info.count
        let edge = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int == 0x0DF2
        info[0] = 0x20
        if !edge, IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x20, &info, &size) == kIOReturnSuccess, size >= 46 {
            let version = UInt16(info[44]) | UInt16(info[45]) << 8
            improvedRumble = version == 0 || version >= 0x0224
            logger.debug("Micrologiciel de la manette : 0x\(String(version, radix: 16))", subsystem: "Manette")
        }
    }

    private func loop() {
        var sent: DSPadFeedback?
        var playing = false
        var next = 0.0
        let period = Double(DSDualSenseReport.hapticFramesPerReport) / DSDualSenseReport.hapticSampleRate
        stats.since = Self.now()

        condition.lock()
        while !stopping, !gone, !failed {
            let now = Self.now()
            if now - stats.since >= 1 { summarize(now) }

            var target = wanted
            let holding = now - lastFeltAt < Self.hapticsHold
            if holding { target.rumbleLeft = 0; target.rumbleRight = 0 }
            if target != sent {
                condition.unlock()
                let bytes = DSDualSenseReport.state(target, bluetooth: isBluetooth, sequence: nextSequence(), improvedRumble: improvedRumble)
                if write(bytes, size: 0.5) { sent = target; stats.states += 1 }
                condition.lock()
                continue
            }

            if !playing, queue.count > 0, queue.count >= Self.prefill || now - firstFrameAt >= Self.prefillDelay {
                playing = true
                next = now
            }
            if playing, now >= next {
                if queue.count == 0 {
                    playing = false
                    stats.gaps += 1
                    continue
                }
                let pause = pacer.delay(now: now)
                if pause > 0.0005 {
                    // The link is behind: this report would only wait in the Mac's queue and be felt late.
                    condition.wait(until: Date(timeIntervalSinceNow: pause))
                    next = now
                    continue
                }
                fillReport()
                condition.unlock()
                DSDualSenseReport.sealHaptics(&report, sequence: nextSequence(), counter: counter)
                counter &+= 2
                if write(report) { stats.reports += 1 }
                condition.lock()
                next += period
                // Far behind (the link was blocked): start again from now rather than sending a burst.
                if Self.now() > next + period * 4 { next = Self.now() }
                continue
            }

            var deadline = Double.infinity
            if playing { deadline = next } else if queue.count > 0 { deadline = firstFrameAt + Self.prefillDelay }
            if holding, wanted.rumbleLeft > 0 || wanted.rumbleRight > 0 { deadline = min(deadline, lastFeltAt + Self.hapticsHold) }
            if deadline.isFinite {
                condition.wait(until: Date(timeIntervalSinceNow: max(0.0005, deadline - Self.now())))
            } else {
                condition.wait()
            }
        }
        let reachable = !gone
        summarize(Self.now())
        condition.unlock()

        // Whatever ended the game, the triggers must not stay stiff and the motors must not keep turning.
        if reachable {
            let bytes = DSDualSenseReport.state(.released, bluetooth: isBluetooth, sequence: nextSequence(), improvedRumble: improvedRumble)
            let result = send(bytes)
            logger.debug("Gâchettes et vibrations relâchées (\(DualSenseOutput.hex(result)))", subsystem: "Manette")
        }
    }

    /// Next 64 samples of the queue, completed with silence at the end of an effect (under `condition`).
    private func fillReport() {
        // On a slow link, what the game asks for now comes before what it asked for a moment ago.
        let skipped = pacer.rate != nil && queue.keepNewest(Self.paced)
        let fadeIn = skipped || brokenWave
        brokenWave = skipped
        var offset = DSDualSenseReport.hapticSamplesOffset
        for _ in 0..<DSDualSenseReport.hapticFramesPerReport {
            let s = queue.pop() ?? (0, 0)
            report[offset] = UInt8(bitPattern: DSDualSenseReport.hapticSample(s.left, gain: gain))
            report[offset + 1] = UInt8(bitPattern: DSDualSenseReport.hapticSample(s.right, gain: gain))
            offset += 2
        }
        // Short ramps where a piece of the wave is missing, otherwise the cut is felt as a click.
        guard fadeIn || skipped else { return }
        let start = DSDualSenseReport.hapticSamplesOffset, last = start + 2 * (DSDualSenseReport.hapticFramesPerReport - 1)
        for i in 0..<Self.ramp {
            for side in 0..<2 {
                for at in [fadeIn ? start + 2 * i + side : nil, skipped ? last - 2 * i + side : nil] {
                    guard let at else { continue }
                    report[at] = UInt8(bitPattern: Int8(Int(Int8(bitPattern: report[at])) * (i + 1) / (Self.ramp + 1)))
                }
            }
        }
    }
    private static let ramp = 6
    /// Frames kept when the link is slow: one report and a little margin.
    private static let paced = 80

    private func nextSequence() -> UInt8 {
        defer { sequence = (sequence + 1) & 0x0F }
        return sequence
    }

    private func send(_ bytes: [UInt8]) -> IOReturn {
        bytes.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex($0[0]), $0.baseAddress!, $0.count)
        }
    }

    private func write(_ bytes: [UInt8], size: Double = 1) -> Bool {
        let start = Self.now()
        let result = send(bytes)
        let took = Self.now() - start
        stats.total += took
        stats.slowest = max(stats.slowest, took)
        if isBluetooth {
            let before = pacer.rate
            pacer.sent(now: start + took, took: took, size: size)
            if before == nil, pacer.rate != nil {
                logger.debug("Liaison Bluetooth chargée : envois espacés pour éviter tout retard", subsystem: "Manette")
            }
        }
        if result == kIOReturnSuccess {
            failures = 0
            return true
        }
        failures += 1
        if failures == 1 {
            logger.warning("Envoi à la manette refusé (\(DualSenseOutput.hex(result)))", subsystem: "Manette")
        }
        if failures >= Self.maxFailures {
            condition.withLock { failed = true }
            logger.error("La manette n'accepte plus les effets : retour aux effets de macOS", subsystem: "Manette")
            onFailure()
        } else {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// One line a second at most, in the detailed log only (under `condition`).
    private func summarize(_ now: Double) {
        let writes = stats.reports + stats.states
        if received > 0 || writes > 0 {
            let line = "Vibrations HD : \(received) trames reçues, niveau max \(peak * 100 / 32767) %, \(stats.reports) envois, "
                + "\(queue.dropped - stats.dropped) échantillons perdus, \(stats.gaps) fins d'effet, écriture "
                + String(format: "%.1f ms en moyenne, %.1f ms au pire", writes > 0 ? stats.total / Double(writes) * 1000 : 0, stats.slowest * 1000)
            logger.debug(line, subsystem: "Manette")
        }
        received = 0
        peak = 0
        stats = Stats(since: now, dropped: queue.dropped)
    }
}

/// Haptic audio of a DualSense plugged in by USB: its sound card has 4 output channels, and the last two are the
/// left and right actuators. The channels are addressed directly, so the "quadraphonic" setting of
/// Audio MIDI Setup is not needed, and the headphone channels (1 and 2) stay silent.
final class DualSenseUSBHaptics: @unchecked Sendable {
    private let logger: DSTelemetryLogger
    private let lock = DSUnfairLock()
    // Under `lock`.
    private var queue = DSHapticQueue(limit: 240, target: 60)
    private var upsampler = DSHapticUpsampler()
    private var gain: Float = 1
    private var primed = false
    private var running = false
    private var stopped = false

    // Setup queue only.
    private let setup = DispatchQueue(label: "com.nadhir.dualstream.dualsense-usb", qos: .userInitiated)
    private var unit: AudioUnit?

    init(logger: DSTelemetryLogger) { self.logger = logger }

    var isRunning: Bool { lock.withLock { running } }

    /// The sound card appears a moment after the controller itself.
    func start() { attempt(0) }

    private func attempt(_ count: Int) {
        setup.asyncAfter(deadline: .now() + (count == 0 ? 0 : 0.7)) { [weak self] in
            guard let self, !lock.withLock({ self.stopped }) else { return }
            if let id = Self.device() {
                open(id)
            } else if count < 6 {
                attempt(count + 1)
            } else {
                logger.warning("Carte son de la manette USB introuvable : vibrations simples", subsystem: "Manette")
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true; running = false }
        setup.sync {
            guard let unit else { return }
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            self.unit = nil
        }
    }

    func push(_ frame: UnsafeRawBufferPointer, gain: Float) -> Int32 {
        lock.withLock {
            self.gain = gain
            return queue.push(frame)
        }
    }

    private func open(_ id: AudioDeviceID) {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return }
        var created: AudioUnit?
        guard AudioComponentInstanceNew(component, &created) == noErr, let au = created else { return }
        var device = id
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 4, mBitsPerChannel: 32, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: { context, _, _, _, frames, buffers in
            guard let buffers else { return noErr }
            Unmanaged<DualSenseUSBHaptics>.fromOpaque(context).takeUnretainedValue()
                .render(UnsafeMutableAudioBufferListPointer(buffers), frames: Int(frames))
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        // One client channel for each channel of the card, in order.
        var map: [Int32] = [0, 1, 2, 3]
        let steps: [() -> OSStatus] = [
            { AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)) },
            { AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) },
            { AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, &map, UInt32(MemoryLayout<Int32>.size * 4)) },
            { AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) },
            { AudioUnitInitialize(au) },
            { AudioOutputUnitStart(au) }
        ]
        for step in steps {
            let status = step()
            guard status == noErr else {
                AudioComponentInstanceDispose(au)
                logger.warning("Carte son de la manette USB inutilisable (\(status)) : vibrations simples", subsystem: "Manette")
                return
            }
        }
        unit = au
        lock.withLock { running = !stopped }
        logger.info("Vibrations HD par USB prêtes", subsystem: "Manette")
    }

    /// Real-time thread: no allocation, and the lock is only ever held for a few samples elsewhere.
    func render(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        for b in buffers { if let data = b.mData { memset(data, 0, Int(b.mDataByteSize)) } }
        guard buffers.count >= 4,
              let left = buffers[2].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[3].mData?.assumingMemoryBound(to: Float.self) else { return }
        lock.lock()
        defer { lock.unlock() }
        if !primed {
            // Two frames of the console (20 ms) in hand before starting, against the irregular arrival of packets.
            guard queue.count >= 60 || (queue.count > 0 && waited >= 1200) else {
                waited = queue.count > 0 ? waited + frames : 0
                return
            }
            primed = true
            waited = 0
        }
        let scale = gain / 32768
        for i in 0..<frames {
            let s = upsampler.sample {
                guard let v = queue.pop() else { return (0, 0) }
                return (Float(v.left) * scale, Float(v.right) * scale)
            }
            left[i] = s.left
            right[i] = s.right
        }
        if queue.count == 0, upsampler.isSilent { primed = false }
    }
    private var waited = 0

    /// Sound card of the controller: USB, named after it, 4 output channels.
    static func device() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { id in
            var transport: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr, transport == kAudioDeviceTransportTypeUSB else { return false }
            var name: Unmanaged<CFString>?
            size = UInt32(MemoryLayout<CFString?>.size)
            address.mSelector = kAudioObjectPropertyName
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr,
                  let text = name?.takeRetainedValue() as String?, text.localizedCaseInsensitiveContains("DualSense") else { return false }
            return outputChannels(id) >= 4
        }
    }

    static func outputChannels(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

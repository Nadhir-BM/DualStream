import Foundation

/// How strongly the PS5 wants the controller to vibrate or resist (console setting, sent in the pad info).
public enum DSEffectIntensity: UInt8, Sendable {
    case off = 0, strong = 1, medium = 2, weak = 3

    /// Unknown values keep the full effect.
    public init(console value: UInt8) { self = DSEffectIntensity(rawValue: value) ?? .strong }

    /// Same setting for controllers that have no power setting of their own.
    public var multiplier: Float {
        switch self {
        case .off: return 0
        case .weak: return 0.33
        case .medium: return 0.5
        case .strong: return 1
        }
    }
}

/// State of the controller the console asks for (light bar, strength of the effects).
public struct DSPadInfo: Equatable, Sendable {
    public var red: UInt8, green: UInt8, blue: UInt8
    /// nil when the message is too short to carry it.
    public var haptics: DSEffectIntensity?
    public var triggers: DSEffectIntensity?

    /// The console sends two forms: 25 bytes (answer to a controller packet, 8 more bytes first) and 17 bytes.
    public init?(payload: Data) {
        let b = payload.startIndex
        switch payload.count {
        case 17:
            (red, green, blue) = (payload[b + 1], payload[b + 2], payload[b + 3])
            haptics = DSEffectIntensity(console: payload[b + 12])
            triggers = DSEffectIntensity(console: payload[b + 13])
        case 13...:
            (red, green, blue) = (payload[b + 9], payload[b + 10], payload[b + 11])
            haptics = payload.count >= 25 ? DSEffectIntensity(console: payload[b + 20]) : nil
            triggers = payload.count >= 25 ? DSEffectIntensity(console: payload[b + 21]) : nil
        default:
            return nil
        }
    }
}

/// One adaptive trigger effect exactly as the console sends it: a mode byte and 10 parameter bytes.
public struct DSRawTriggerEffect: Equatable, Sendable {
    public static let off = DSRawTriggerEffect(mode: 0x05, params: [])

    public let mode: UInt8
    public let params: [UInt8]

    /// Effects the controller's firmware knows. Anything else releases the trigger: the calibration modes
    /// (0xFC…0xFE) would leave it in a bad state until the controller is reset with a pin.
    static let knownModes: Set<UInt8> = [0x01, 0x02, 0x06, 0x11, 0x12, 0x21, 0x22, 0x23, 0x25, 0x26, 0x27]

    public init(mode: UInt8, params: [UInt8]) {
        let known = Self.knownModes.contains(mode) && params.count >= 10
        self.mode = known ? mode : 0x05
        self.params = known ? Array(params.prefix(10)) : [UInt8](repeating: 0, count: 10)
    }
}

/// What the controller should be doing, apart from the haptic audio.
public struct DSPadFeedback: Equatable, Sendable {
    public var leftTrigger = DSRawTriggerEffect.off
    public var rightTrigger = DSRawTriggerEffect.off
    /// Classic rumble: left = heavy motor, right = light motor.
    public var rumbleLeft: UInt8 = 0
    public var rumbleRight: UInt8 = 0
    public var hapticIntensity = DSEffectIntensity.strong
    public var triggerIntensity = DSEffectIntensity.strong

    public init() {}

    /// Everything released.
    public static let released = DSPadFeedback()
}

/// Output reports of the DualSense (USB 0x02, Bluetooth 0x31 and 0x32).
public enum DSDualSenseReport {
    public static let usbStateSize = 48
    public static let bluetoothStateSize = 78
    public static let bluetoothHapticsSize = 142
    /// Stereo samples in one haptics report: two blocks of 32, so one report every 21.3 ms at 3 kHz.
    public static let hapticFramesPerReport = 64
    public static let hapticSampleRate = 3000.0

    /// Triggers, rumble and strength of the motors. Light bar, volumes and microphone are left alone:
    /// only the parts named by the flag bits are read by the controller.
    ///
    /// `improvedRumble`: firmware 0x0224 and later has its own flag for rumble at full scale; older ones
    /// need the values halved.
    public static func state(_ f: DSPadFeedback, bluetooth: Bool, sequence: UInt8, improvedRumble: Bool) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: bluetooth ? bluetoothStateSize : usbStateSize)
        let s: Int
        if bluetooth {
            r[0] = 0x31
            r[1] = sequence << 4
            r[2] = 0x10
            s = 3
        } else {
            r[0] = 0x02
            s = 1
        }
        r[s] = 0x04 | 0x08              // right trigger, left trigger
        r[s + 1] = 0x40                 // motor power
        // With the rumble bits off the actuators belong to the haptic audio again. Setting them with
        // both motors at 0 would keep the haptic audio silent.
        if f.hapticIntensity != .off, f.rumbleLeft > 0 || f.rumbleRight > 0 {
            r[s] |= 0x02
            if improvedRumble {
                r[s + 38] = 0x04
                r[s + 2] = f.rumbleRight
                r[s + 3] = f.rumbleLeft
            } else {
                r[s] |= 0x01
                r[s + 2] = f.rumbleRight > 0 ? max(f.rumbleRight >> 1, 1) : 0
                r[s + 3] = f.rumbleLeft > 0 ? max(f.rumbleLeft >> 1, 1) : 0
            }
        }
        let released = f.triggerIntensity == .off
        write(released ? .off : f.rightTrigger, into: &r, at: s + 10)
        write(released ? .off : f.leftTrigger, into: &r, at: s + 21)
        r[s + 36] = motorPower(haptics: f.hapticIntensity, triggers: f.triggerIntensity)
        if bluetooth { seal(&r) }
        return r
    }

    private static func write(_ effect: DSRawTriggerEffect, into r: inout [UInt8], at offset: Int) {
        r[offset] = effect.mode
        for i in 0..<10 { r[offset + 1 + i] = effect.params[i] }
    }

    /// Reduction applied by the controller itself: haptics in the low half, triggers in the high half.
    static func motorPower(haptics: DSEffectIntensity, triggers: DSEffectIntensity) -> UInt8 {
        let low: UInt8, high: UInt8
        switch haptics {
        case .strong: low = 0x00
        case .medium: low = 0x02
        case .weak: low = 0x03
        case .off: low = 0x0F
        }
        switch triggers {
        case .strong: high = 0x00
        case .medium: high = 0x60
        case .weak: high = 0x90
        case .off: high = 0xF0
        }
        return low | high
    }

    /// Haptic audio over Bluetooth, written into `r` (142 bytes, reused from one report to the next).
    /// The samples (interleaved left/right, signed 8 bits) must already be at `hapticSamplesOffset`.
    public static let hapticSamplesOffset = 10
    public static func sealHaptics(_ r: inout [UInt8], sequence: UInt8, counter: UInt8) {
        r[0] = 0x32
        r[1] = sequence << 4
        r[2] = 0x91                     // settings block, 4 bytes
        r[3] = 4
        r[4] = 0x66                     // microphone off, buffer length applied
        r[5] = 48                       // buffer kept by the controller
        r[6] = 48
        r[7] = counter
        r[8] = 0xD2                     // haptics, two blocks of 64 bytes
        r[9] = 64
        seal(&r)
    }

    /// 16-bit sample of the console to the 8 bits of the Bluetooth report, rounded so weak effects are not cut.
    @inline(__always)
    public static func hapticSample(_ value: Int16, gain: Float) -> Int8 {
        Int8(max(-127, min(127, (Float(value) * gain / 256).rounded())))
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 != 0 ? (c >> 1) ^ 0xEDB88320 : c >> 1 }
    }

    /// CRC-32 in the last 4 bytes. It also covers the Bluetooth header (0xA2) the system adds in front.
    static func seal(_ r: inout [UInt8]) {
        let end = r.count - 4
        var c: UInt32 = 0xFFFF_FFFF
        c = crcTable[Int((c ^ 0xA2) & 0xFF)] ^ (c >> 8)
        for i in 0..<end { c = crcTable[Int((c ^ UInt32(r[i])) & 0xFF)] ^ (c >> 8) }
        c = ~c
        for i in 0..<4 { r[end + i] = UInt8(truncatingIfNeeded: c >> (8 * UInt32(i))) }
    }
}

/// Haptic audio waiting for the controller: a fixed ring, so nothing is allocated while playing.
/// Not thread-safe: the owner locks around it.
public struct DSHapticQueue {
    public static let capacity = 1024
    private var left = [Int16](repeating: 0, count: capacity)
    private var right = [Int16](repeating: 0, count: capacity)
    private var head = 0
    public private(set) var count = 0
    /// Frames thrown away because the controller did not follow.
    public private(set) var dropped = 0
    private let limit: Int
    private let target: Int

    /// Above `limit` frames waiting, the oldest go until `target` remain: late vibrations are worse than lost ones.
    public init(limit: Int = 288, target: Int = 66) {
        self.limit = min(limit, Self.capacity)
        self.target = min(target, limit)
    }

    /// Adds one frame of the console (16-bit little-endian stereo). Returns its peak.
    @discardableResult
    public mutating func push(_ pcm: UnsafeRawBufferPointer) -> Int32 {
        var peak: Int32 = 0
        for i in 0..<(pcm.count / 4) {
            let l = Int16(littleEndian: pcm.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))
            let r = Int16(littleEndian: pcm.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))
            if count == Self.capacity { discard(1) }
            let slot = (head + count) % Self.capacity
            left[slot] = l
            right[slot] = r
            count += 1
            peak = max(peak, abs(Int32(l)), abs(Int32(r)))
        }
        if count > limit { discard(count - target) }
        return peak
    }

    public mutating func pop() -> (left: Int16, right: Int16)? {
        guard count > 0 else { return nil }
        let value = (left[head], right[head])
        head = (head + 1) % Self.capacity
        count -= 1
        return value
    }

    /// Keeps only the newest `n` frames. True when some were thrown away.
    @discardableResult
    public mutating func keepNewest(_ n: Int) -> Bool {
        guard count > n else { return false }
        discard(count - n)
        return true
    }

    public mutating func clear() {
        head = 0
        count = 0
    }

    private mutating func discard(_ n: Int) {
        head = (head + n) % Self.capacity
        count -= n
        dropped += n
    }
}

/// Keeps the vibrations in step with the game on a slow Bluetooth link.
///
/// The Mac queues about 6 haptic reports before a write blocks. A link shared with Bluetooth headphones was measured
/// at 32 reports a second, when continuous haptic audio needs 47: without pacing the queue stays full and the
/// controller vibrates about 0.2 s late. Once a write has blocked, reports are spaced to what the link carries.
public struct DSBluetoothPacer {
    static let queueDepth = 6.0
    /// Reports allowed to wait in the Mac's queue.
    static let allowed = 1.5
    static let blockedWrite = 0.005
    static let startRate = 30.0, slowest = 12.0, fullRate = 50.0
    /// Time without a blocked write before trying a little faster.
    static let patience = 10.0

    /// Reports a second the link carries; nil while it follows without help.
    public private(set) var rate: Double?
    private var waiting = 0.0
    private var updated = 0.0
    private var changed = 0.0

    public init() {}

    private func remaining(_ now: Double) -> Double {
        guard let rate else { return 0 }
        return max(0, waiting - max(0, now - updated) * rate)
    }

    /// Seconds to wait before the next haptic report.
    public func delay(now: Double) -> Double {
        guard let rate else { return 0 }
        return max(0, (remaining(now) - Self.allowed) / rate)
    }

    /// A report was written at `now` and the write lasted `took`. `size` is 1 for haptics, 0.5 for the shorter state.
    public mutating func sent(now: Double, took: Double, size: Double = 1) {
        waiting = remaining(now) + size
        updated = now
        if took > Self.blockedWrite {
            rate = rate.map { max(Self.slowest, $0 * 0.85) } ?? Self.startRate
            waiting = Self.queueDepth
            changed = now
        } else if let current = rate, now - changed > Self.patience {
            changed = now
            rate = current * 1.1 >= Self.fullRate ? nil : current * 1.1
        }
    }
}

/// 3 kHz haptic audio to the 48 kHz of the USB sound card of the controller (Catmull-Rom, 16 steps a sample).
public struct DSHapticUpsampler {
    public static let factor = 16
    private var l: (Float, Float, Float, Float) = (0, 0, 0, 0)
    private var r: (Float, Float, Float, Float) = (0, 0, 0, 0)
    private var step = 0

    public init() {}

    /// True when the last samples are silent: nothing left to play once the queue is empty.
    public var isSilent: Bool { l == (0, 0, 0, 0) && r == (0, 0, 0, 0) && step == 0 }

    /// Next output sample. `next` gives the following 3 kHz sample (0 when there is none).
    @inline(__always)
    public mutating func sample(next: () -> (left: Float, right: Float)) -> (left: Float, right: Float) {
        if step == 0 {
            let n = next()
            l = (l.1, l.2, l.3, n.left)
            r = (r.1, r.2, r.3, n.right)
        }
        let t = Float(step) / Float(Self.factor)
        step = (step + 1) % Self.factor
        func curve(_ p: (Float, Float, Float, Float)) -> Float {
            let v = p.1 + 0.5 * t * (p.2 - p.0 + t * (2 * p.0 - 5 * p.1 + 4 * p.2 - p.3 + t * (3 * (p.1 - p.2) + p.3 - p.0)))
            return max(-1, min(1, v))
        }
        return (curve(l), curve(r))
    }
}

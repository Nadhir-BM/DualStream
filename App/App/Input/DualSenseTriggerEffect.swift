import GameController

/// An adaptive trigger effect sent by the console, read from the raw DualSense trigger report:
/// one mode byte and 10 parameter bytes. PS5 games mostly use the zoned effects (0x21…0x27),
/// where the trigger travel is cut into 10 zones; older ones use the simple effects (0x01…0x12).
enum DualSenseTriggerEffect: Equatable {
    case off
    /// Constant resistance from `start` (0…1 of the travel) to the end.
    case feedback(start: Float, strength: Float)
    /// Resistance between `start` and `end`, which gives way past `end` (a gun trigger).
    case weapon(start: Float, end: Float, strength: Float)
    /// Vibration from `start` to the end.
    case vibration(start: Float, amplitude: Float, frequency: Float)
    /// Resistance per zone (10 values, 0…1).
    case zonedFeedback([Float])
    /// Vibration strength per zone (10 values, 0…1).
    case zonedVibration([Float], frequency: Float)

    static let zoneCount = 10

    init(mode: UInt8, data: [UInt8]) {
        guard data.count >= 10 else { self = .off; return }
        func unit(_ b: UInt8) -> Float { Float(b) / 255 }
        func u16(_ i: Int) -> UInt16 { UInt16(data[i]) | UInt16(data[i + 1]) << 8 }
        func u32(_ i: Int) -> UInt32 {
            UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
        }
        /// Zone i as a position along the travel.
        func position(_ zone: Int) -> Float { Float(zone) / Float(Self.zoneCount - 1) }
        /// 3-bit level per active zone (stored as level − 1), as a 0…1 strength.
        func zoned(active: UInt16, levels: UInt32) -> [Float] {
            (0..<Self.zoneCount).map { i in
                active & (1 << i) == 0 ? 0 : Float((levels >> (3 * UInt32(i))) & 7 + 1) / 8
            }
        }
        /// First and last zone of a mask, for the effects that mark only a start and an end zone.
        func range(_ mask: UInt16) -> (Int, Int)? {
            let zones = (0..<Self.zoneCount).filter { mask & (1 << $0) != 0 }
            guard let first = zones.first, let last = zones.last, last > first else { return nil }
            return (first, last)
        }
        /// Frequency in Hz (one byte) as the 0…1 value GameController expects.
        func frequency(_ hz: UInt8) -> Float { max(Float(hz) / 255, 0.02) }

        switch mode {
        case 0x01: // Simple feedback: start, strength (0…255)
            self = data[1] == 0 ? .off : .feedback(start: min(unit(data[0]), 0.95), strength: unit(data[1]))
        case 0x02: // Simple weapon: start, end, strength (0…255)
            self = data[2] == 0 ? .off : Self.safeWeapon(start: unit(data[0]), end: unit(data[1]), strength: unit(data[2]))
        case 0x06: // Simple vibration: frequency, amplitude, start
            self = data[0] == 0 || data[1] == 0 ? .off
                : .vibration(start: min(unit(data[2]), 0.95), amplitude: unit(data[1]), frequency: frequency(data[0]))
        case 0x11: // Limited feedback: start (0…255), strength (0…10)
            self = data[1] == 0 ? .off : .feedback(start: min(unit(data[0]), 0.95), strength: min(Float(data[1]) / 10, 1))
        case 0x12: // Limited weapon: start, end (0…255), strength (0…10)
            self = data[2] == 0 ? .off : Self.safeWeapon(start: unit(data[0]), end: unit(data[1]), strength: min(Float(data[2]) / 10, 1))
        case 0x21: // Feedback: active zones, 3-bit strength per zone
            let strengths = zoned(active: u16(0), levels: u32(2))
            self = strengths.allSatisfy { $0 == 0 } ? .off : .zonedFeedback(strengths)
        case 0x22: // Bow: start and end zones, strength in the low 3 bits
            guard let (start, end) = range(u16(0)) else { self = .off; return }
            self = .weapon(start: position(start), end: position(end), strength: Float(u16(2) & 7 + 1) / 8)
        case 0x25: // Weapon: start and end zones, strength − 1
            guard let (start, end) = range(u16(0)) else { self = .off; return }
            self = .weapon(start: position(start), end: position(end), strength: Float(data[2] & 7 + 1) / 8)
        case 0x26: // Vibration: active zones, 3-bit amplitude per zone, frequency in byte 8
            let amplitudes = zoned(active: u16(0), levels: u32(2))
            self = amplitudes.allSatisfy { $0 == 0 } || data[8] == 0 ? .off
                : .zonedVibration(amplitudes, frequency: frequency(data[8]))
        case 0x23, 0x27: // Galloping, machine: a rhythm between two zones, played as a vibration
            guard let (start, end) = range(u16(0)), data[3] > 0 else { self = .off; return }
            let strength: Float = mode == 0x27 ? Float(max(data[2] & 7, (data[2] >> 3) & 7)) / 7 : 0.6
            guard strength > 0 else { self = .off; return }
            let amplitudes = (0..<Self.zoneCount).map { $0 >= start && $0 <= end ? strength : 0 }
            self = .zonedVibration(amplitudes, frequency: frequency(data[3]))
        default: // 0x00, 0x05 (off) and unknown modes
            self = .off
        }
    }

    /// GameController wants the end strictly past the start; too short a zone becomes plain resistance.
    private static func safeWeapon(start: Float, end: Float, strength: Float) -> DualSenseTriggerEffect {
        let start = min(start, 0.85)
        let end = end > start + 0.02 ? min(end, 1) : min(start + 0.15, 1)
        return .weapon(start: start, end: end, strength: strength)
    }

    func apply(to trigger: GCDualSenseAdaptiveTrigger) {
        func tuple(_ v: [Float]) -> (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float) {
            (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9])
        }
        switch self {
        case .off:
            trigger.setModeOff()
        case .feedback(let start, let strength):
            trigger.setModeFeedbackWithStartPosition(start, resistiveStrength: strength)
        case .weapon(let start, let end, let strength):
            trigger.setModeWeaponWithStartPosition(start, endPosition: end, resistiveStrength: strength)
        case .vibration(let start, let amplitude, let frequency):
            trigger.setModeVibrationWithStartPosition(start, amplitude: amplitude, frequency: frequency)
        case .zonedFeedback(let strengths):
            trigger.setModeFeedback(resistiveStrengths: .init(values: tuple(strengths)))
        case .zonedVibration(let amplitudes, let frequency):
            trigger.setModeVibration(amplitudes: .init(values: tuple(amplitudes)), frequency: frequency)
        }
    }
}

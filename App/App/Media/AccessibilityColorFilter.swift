import Foundation
import simd

/// Colour-vision filter applied to the picture on screen only (final Metal draw): the decoded frames and
/// the stream exchanged with the console are never changed.
///
/// The colour-blindness modes are *corrections* (daltonisation, Fidaner et al.): the colour information a
/// viewer with that deficiency cannot see (estimated with the Machado 2009 simulation, severity 1.0) is
/// moved into the channels they do see. Everything is folded into one 3×3 matrix applied in linear light,
/// so the cost is one matrix product per pixel inside the existing pass.
public enum ColorVisionFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case protanopia
    case deuteranopia
    case tritanopia
    case grayscale

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return L("Désactivé")
        case .protanopia: return L("Protanopie (rouge)")
        case .deuteranopia: return L("Deutéranopie (vert)")
        case .tritanopia: return L("Tritanopie (bleu)")
        case .grayscale: return L("Niveaux de gris")
        }
    }

    /// Machado, Oliveira & Fernandes 2009, severity 1.0, linear RGB (rows).
    static func simulation(_ filter: ColorVisionFilter) -> simd_float3x3? {
        switch filter {
        case .protanopia:
            return rows([0.152286, 1.052583, -0.204868],
                        [0.114503, 0.786281, 0.099216],
                        [-0.003882, -0.048116, 1.051998])
        case .deuteranopia:
            return rows([0.367322, 0.860646, -0.227968],
                        [0.280085, 0.672501, 0.047413],
                        [-0.011820, 0.042940, 0.968881])
        case .tritanopia:
            return rows([1.255528, -0.076749, -0.178779],
                        [-0.078411, 0.930809, 0.147602],
                        [0.004733, 0.691367, 0.303900])
        case .off, .grayscale:
            return nil
        }
    }

    /// Where the invisible part goes (Fidaner's error-modification matrix). Red-green deficiencies: the red
    /// error is shifted to green and blue. Tritanopia: the blue error is shifted to red and green.
    static func errorShift(_ filter: ColorVisionFilter) -> simd_float3x3 {
        switch filter {
        case .tritanopia:
            return rows([1, 0, 0.7], [0, 1, 0.7], [0, 0, 0])
        default:
            return rows([0, 0, 0], [0.7, 1, 0], [0.7, 0, 1])
        }
    }

    /// Linear-light matrix applied to each pixel (nil = no change).
    public var linearMatrix: simd_float3x3? {
        switch self {
        case .off:
            return nil
        case .grayscale:
            // Rec. 709 luminance: the same grey level as the original brightness.
            let y = SIMD3<Float>(0.2126, 0.7152, 0.0722)
            return rows(y, y, y)
        default:
            guard let sim = Self.simulation(self) else { return nil }
            let identity = matrix_identity_float3x3
            // corrected = rgb + E · (rgb − S · rgb) = (I + E · (I − S)) · rgb
            return identity + Self.errorShift(self) * (identity - sim)
        }
    }

    private static func rows(_ r0: SIMD3<Float>, _ r1: SIMD3<Float>, _ r2: SIMD3<Float>) -> simd_float3x3 {
        simd_float3x3(rows: [r0, r1, r2])
    }

    private func rows(_ r0: SIMD3<Float>, _ r1: SIMD3<Float>, _ r2: SIMD3<Float>) -> simd_float3x3 {
        Self.rows(r0, r1, r2)
    }
}

/// Display-only accessibility options, packed for the final-draw shader.
public struct DisplayAccessibility: Equatable, Sendable {
    public var colorFilter: ColorVisionFilter = .off
    /// Stronger mid-tone contrast with the black and white points kept (no clipped detail) and a light
    /// saturation lift.
    public var highContrast: Bool = false

    public init(colorFilter: ColorVisionFilter = .off, highContrast: Bool = false) {
        self.colorFilter = colorFilter
        self.highContrast = highContrast
    }

    public var isIdentity: Bool { colorFilter == .off && !highContrast }

    /// Mid-tone slope gain of the contrast curve (slope 1 + this at 50 % grey, unchanged at 0 and 1).
    public static let contrastAmount: Float = 0.35
    public static let saturationGain: Float = 1.12

    /// Shader parameters: three matrix rows (xyz) and options (x = matrix on, y = contrast amount,
    /// z = saturation gain).
    public struct ShaderParams {
        public var row0: SIMD4<Float>
        public var row1: SIMD4<Float>
        public var row2: SIMD4<Float>
        public var options: SIMD4<Float>
    }

    public var shaderParams: ShaderParams {
        let m = colorFilter.linearMatrix
        func row(_ i: Int) -> SIMD4<Float> {
            guard let m else {
                var r = SIMD4<Float>(0, 0, 0, 0); r[i] = 1; return r
            }
            // simd matrices are column-major: row i is (c0[i], c1[i], c2[i]).
            return SIMD4<Float>(m.columns.0[i], m.columns.1[i], m.columns.2[i], 0)
        }
        return ShaderParams(row0: row(0), row1: row(1), row2: row(2),
                            options: SIMD4<Float>(m == nil ? 0 : 1,
                                                  highContrast ? Self.contrastAmount : 0,
                                                  highContrast ? Self.saturationGain : 1,
                                                  0))
    }

    /// CPU reference of the shader (tests): `rgb` gamma-encoded in [0, 1].
    public func apply(toGammaRGB rgb: SIMD3<Float>) -> SIMD3<Float> {
        var c = rgb
        if let m = colorFilter.linearMatrix {
            let lin = SIMD3<Float>(powf(max(c.x, 0), 2.2), powf(max(c.y, 0), 2.2), powf(max(c.z, 0), 2.2))
            let out = simd_clamp(m * lin, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
            c = SIMD3<Float>(powf(out.x, 1 / 2.2), powf(out.y, 1 / 2.2), powf(out.z, 1 / 2.2))
        }
        if highContrast {
            let a = Self.contrastAmount
            c = c + a * (c - 0.5) * 4 * c * (1 - c)
            let y = simd_dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
            c = SIMD3<Float>(repeating: y) + (c - y) * Self.saturationGain
            c = simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        }
        return c
    }
}

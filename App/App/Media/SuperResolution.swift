import Foundation
import Metal

/// DualStream's own super resolution: a small network trained on game footage compressed like a Remote Play stream.
/// It learnt what the picture was before being reduced and compressed, so it gives back outlines and textures instead
/// of sharpening what is left of them.
///
/// It reads the brightness and answers with what must be added to a plain enlargement, at twice the size. All its
/// layers work at half the stream's size (four pixels per point): 1.3 ms for a 1080p picture on an M3.
final class SuperResolutionNetwork {
    /// Channels of the hidden layers (a multiple of 4) and their number.
    static let channels = 8, layers = 2
    /// Side of the blocks of the first layer.
    private static let block = 16

    private let layerPipelines: [MTLComputePipelineState]
    private let composePipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState

    init?(device: MTLDevice) {
        guard let source = Self.shaderSource(),
              let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        func compute(_ name: String) -> MTLComputePipelineState? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        let steps = (0...Self.layers + 1).compactMap { compute("srLayer\($0)") }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard steps.count == Self.layers + 2, let compose = compute("srCompose"),
              let sampler = device.makeSamplerState(descriptor: sd) else { return nil }
        layerPipelines = steps
        composePipeline = compose
        self.sampler = sampler
    }

    /// Textures kept from one picture to the next.
    private struct Buffers {
        let first: MTLTexture
        let a: MTLTexture
        let b: MTLTexture
        let added: MTLTexture
        let output: MTLTexture
        let key: [Int]
    }
    private var buffers: Buffers?

    private func buffers(source: MTLTexture, width: Int, height: Int) -> Buffers? {
        let key = [source.width, source.height, width, height]
        if let buffers, buffers.key == key { return buffers }
        let w = (source.width + 1) / 2, h = (source.height + 1) / 2
        func make(_ format: MTLPixelFormat, _ w: Int, _ h: Int, slices: Int = 0) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            if slices > 0 { d.textureType = .type2DArray; d.arrayLength = slices }
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return source.device.makeTexture(descriptor: d)
        }
        let s = Self.channels / 4
        guard let first = make(.rgba16Float, w, h, slices: s),
              let a = make(.rgba16Float, w, h, slices: s), let b = make(.rgba16Float, w, h, slices: s),
              let added = make(.r16Float, w * 4, h * 4),
              let output = make(MetalImagePipeline.workingFormat, width, height) else { return nil }
        let made = Buffers(first: first, a: a, b: b, added: added, output: output, key: key)
        buffers = made
        return made
    }

    /// Enlarges `source` to `width`×`height`.
    func encode(_ source: MTLTexture, width: Int, height: Int, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard let t = buffers(source: source, width: width, height: height),
              let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
        enc.label = "Super resolution"
        func run(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], _ w: Int, _ h: Int) {
            enc.setComputePipelineState(pipeline)
            for (i, texture) in textures.enumerated() { enc.setTexture(texture, index: i) }
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        let w = t.first.width, h = t.first.height
        // The first layer works by whole blocks: past the edge of the picture, it writes nothing.
        enc.setComputePipelineState(layerPipelines[0])
        enc.setTexture(source, index: 0)
        enc.setTexture(t.first, index: 1)
        enc.dispatchThreadgroups(MTLSize(width: (w + Self.block - 1) / Self.block, height: (h + Self.block - 1) / Self.block, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: Self.block, height: Self.block, depth: 1))
        var input = t.first, output = t.a, spare = t.b
        for k in 1...Self.layers {
            run(layerPipelines[k], [input, output], w, h)
            input = output
            swap(&output, &spare)
        }
        run(layerPipelines[Self.layers + 1], [input, t.first, t.added], w, h)
        enc.setSamplerState(sampler, index: 0)
        run(composePipeline, [source, t.added, t.output], width, height)
        enc.endEncoding()
        return t.output
    }

    // MARK: Shaders

    /// The weights, in the order of the layers: first, hidden ones, last; for each, its weights then its biases.
    static func weights() -> [Float]? {
        guard let data = Data(base64Encoded: SuperResolutionWeights.base64) else { return nil }
        let values = data.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { number(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))) }
        }
        let c = channels
        let expected = (4 * c * 9 + c) + layers * (c * c * 9 + c) + (c * 16 * 9 + 16)
        return values.count == expected ? values : nil
    }

    /// A 16-bit float, read by hand: `Float16` does not exist on Intel Macs.
    static func number(_ bits: UInt16) -> Float {
        let sign: Float = bits & 0x8000 == 0 ? 1 : -1, exponent = Int(bits >> 10) & 31, fraction = Float(bits & 0x3FF) / 1024
        return exponent == 0 ? sign * fraction * exp2f(-14) : sign * (1 + fraction) * exp2f(Float(exponent - 15))
    }

    /// One kernel per layer, every weight written as a number: more than twice as fast as reading them from a table.
    static func shaderSource() -> String? {
        guard let weights = weights() else { return nil }
        var at = 0
        func layer(_ index: Int, inputs: Int, outputs: Int, arguments: String, start: String? = nil,
                   fetch: (Int, Int) -> String, write: (Int) -> String) -> String {
            let w = Array(weights[at..<at + inputs * outputs * 9])
            at += w.count
            let bias = Array(weights[at..<at + outputs])
            at += outputs
            func list(_ values: [Float]) -> String { values.map { "\($0)h" }.joined(separator: ",") }
            var code = "kernel void srLayer\(index)(\(arguments)" + (start ?? ", uint2 p [[thread_position_in_grid]]) {\n const float2 q = float2(p) + 0.5;\n")
            for o in 0..<outputs / 4 { code += " half4 r\(o) = half4(\(list(Array(bias[o * 4..<o * 4 + 4]))));\n" }
            for tap in 0..<9 {
                code += " {"
                for i in 0..<inputs / 4 { code += " const half4 v\(i) = \(fetch(tap, i));" }
                for o in 0..<outputs / 4 {
                    let terms = (0..<inputs / 4).map { i -> String in
                        let columns = (0..<4).map { a in
                            "half4(" + list((0..<4).map { b in w[((o * 4 + b) * inputs + i * 4 + a) * 9 + tap] }) + ")"
                        }
                        return "half4x4(\(columns.joined(separator: ","))) * v\(i)"
                    }
                    code += " r\(o) += \(terms.joined(separator: " + "));"
                }
                code += " }\n"
            }
            for o in 0..<outputs / 4 { code += write(o) }
            return code + "}\n"
        }
        func offset(_ tap: Int) -> String { "q + float2(\(tap % 3 - 1), \(tap / 3 - 1))" }
        let c = channels
        var code = common
        // The brightness of the picture, four pixels per point, goes through the chip's own memory: a third less time than
        // through a texture.
        code += layer(0, inputs: 4, outputs: c, arguments: "texture2d<half, access::read> src [[texture(0)]], texture2d_array<half, access::write> d [[texture(1)]]",
                      start: firstLayerStart.replacingOccurrences(of: "BLOCK", with: "\(block)"),
                      fetch: { tap, _ in "x[at + (\(tap / 3 - 1)) * side + (\(tap % 3 - 1))]" }, write: { " d.write(max(r\($0), 0.0h), p, \($0));\n" })
        for k in 1...layers {
            code += layer(k, inputs: c, outputs: c, arguments: "texture2d_array<half> x [[texture(0)]], texture2d_array<half, access::write> d [[texture(1)]]",
                          fetch: { tap, i in "x.sample(near, \(offset(tap)), \(i))" }, write: { " d.write(max(r\($0), 0.0h), p, \($0));\n" })
        }
        // Sixteen values per point: a square of 4×4 pixels, one row per half4.
        code += layer(layers + 1, inputs: c, outputs: 16,
                      arguments: "texture2d_array<half> x [[texture(0)]], texture2d_array<half> first [[texture(1)]], texture2d<half, access::write> d [[texture(2)]]",
                      fetch: { tap, i in "x.sample(near, \(offset(tap)), \(i)) + first.sample(near, \(offset(tap)), \(i))" },
                      write: { o in (0..<4).map { " d.write(half4(r\(o)[\($0)]), p * 4 + uint2(\($0), \(o)));" }.joined() + "\n" })
        return code
    }

    /// Fills a block with one more point on each side, then lets each thread work on its own point `at`.
    private static let firstLayerStart = """
    , uint2 group [[threadgroup_position_in_grid]], uint2 inside [[thread_position_in_threadgroup]]) {
     const int side = BLOCK + 2;
     threadgroup half4 x[side * side];
     const int2 m = int2(src.get_width(), src.get_height()) - 1, last = int2(d.get_width(), d.get_height()) - 1, corner = int2(group) * BLOCK - 1;
     for (int i = int(inside.y * BLOCK + inside.x); i < side * side; i += BLOCK * BLOCK) {
      const int2 q = clamp(corner + int2(i % side, i / side), int2(0), last) * 2;
      x[i] = half4(srLuma(src.read(uint2(min(q, m))).rgb), srLuma(src.read(uint2(min(q + int2(1, 0), m))).rgb),
                   srLuma(src.read(uint2(min(q + int2(0, 1), m))).rgb), srLuma(src.read(uint2(min(q + int2(1, 1), m))).rgb)) - 0.5h;
     }
     threadgroup_barrier(mem_flags::mem_threadgroup);
     const uint2 p = group * BLOCK + inside;
     if (p.x > uint(last.x) || p.y > uint(last.y)) return;
     const int at = int(inside.y + 1) * side + int(inside.x + 1);

    """

    private static let common = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler near(coord::pixel, address::clamp_to_edge, filter::nearest);
    static half srLuma(half3 c) { return dot(c, half3(0.2126h, 0.7152h, 0.0722h)); }

    // Plain enlargement (cubic, -0.75: the one the network learnt to complete) + what the network adds.
    // Same amount on the three channels: the colours keep their hue.
    kernel void srCompose(texture2d<half, access::sample> src [[texture(0)]],
                          texture2d<half, access::sample> added [[texture(1)]],
                          texture2d<half, access::write> d [[texture(2)]],
                          sampler s [[sampler(0)]],
                          uint2 p [[thread_position_in_grid]]) {
        const float2 size = float2(src.get_width(), src.get_height());
        const float2 uv = (float2(p) + 0.5) / float2(d.get_width(), d.get_height());
        const float2 at = uv * size - 0.5, base = floor(at), t = at - base;
        const float A = -0.75;
        const float2 w0 = ((A * t - 2.0 * A) * t + A) * t;
        const float2 w1 = ((A + 2.0) * t - (A + 3.0)) * t * t + 1.0;
        const float2 w3 = (A * t - A) * t * t * -1.0;
        const float2 w2 = 1.0 - w0 - w1 - w3, w12 = w1 + w2;
        // The two middle taps in one: nine bilinear reads instead of sixteen.
        const float2 c0 = (base - 0.5) / size, c12 = (base + 0.5 + w2 / w12) / size, c3 = (base + 2.5) / size;
        half3 c = src.sample(s, float2(c12.x, c12.y)).rgb * half(w12.x * w12.y)
                + src.sample(s, float2(c0.x, c12.y)).rgb * half(w0.x * w12.y) + src.sample(s, float2(c3.x, c12.y)).rgb * half(w3.x * w12.y)
                + src.sample(s, float2(c12.x, c0.y)).rgb * half(w12.x * w0.y) + src.sample(s, float2(c12.x, c3.y)).rgb * half(w12.x * w3.y)
                + src.sample(s, float2(c0.x, c0.y)).rgb * half(w0.x * w0.y) + src.sample(s, float2(c3.x, c0.y)).rgb * half(w3.x * w0.y)
                + src.sample(s, float2(c0.x, c3.y)).rgb * half(w0.x * w3.y) + src.sample(s, float2(c3.x, c3.y)).rgb * half(w3.x * w3.y);
        const float2 net = float2(added.get_width(), added.get_height());
        // Less than twice the size: every point of the network counts, or slanted edges get dotted.
        const float2 step = size * 2.0 / net / float2(d.get_width(), d.get_height()) * 0.25, u = uv * size * 2.0 / net;
        c += (added.sample(s, u + float2(-step.x, -step.y)).r + added.sample(s, u + float2(step.x, -step.y)).r
            + added.sample(s, u + float2(-step.x, step.y)).r + added.sample(s, u + step).r) * 0.25h;
        d.write(half4(saturate(c), 1.0h), p);
    }

    """
}

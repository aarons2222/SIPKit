#if canImport(Accelerate)
import Accelerate
#endif
import Foundation
import SIPKit

/// G.711 with a canonical 48 kHz mono Float PCM interface. Each encoded frame
/// contains 160 eight-bit samples (20 ms at 8 kHz). Resampling is stateful.
public final class G711VoiceCodec: @unchecked Sendable {
    public let codec: AudioCodec
    private let encoderLock = NSLock(), decoderLock = NSLock()
    private var decimationHistory = [Float](repeating: 0, count: 96 - 6)
    private var interpolationHistory = [Float](repeating: 0, count: 16 - 1)
    private var previousFrame = [Float](repeating: 0, count: 960)
    private var concealmentGain: Float = 1

    public init(codec: AudioCodec) throws {
        guard codec == .pcmu || codec == .pcma else { throw OpusError.invalidConfiguration }
        self.codec = codec
    }
    public func encode(_ samples: [Float]) throws -> Data {
        guard samples.count == 960, samples.allSatisfy(\.isFinite) else { throw OpusError.invalidFrameSize(samples.count) }
        return encoderLock.withLock {
            Data(G711Resampler.downsample(samples, history: &decimationHistory).map {
                let pcm = Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded())))
                return Self.encodeSample(pcm, codec: codec)
            })
        }
    }
    public func decode(_ packet: Data?, frameSamples: Int = 160) throws -> [Float] {
        guard (1...960).contains(frameSamples), packet == nil || (1...960).contains(packet!.count) else {
            throw OpusError.invalidFrameSize(packet?.count ?? frameSamples)
        }
        return decoderLock.withLock {
            if let packet {
                let samples = packet.map { Float(Self.decodeSample($0, codec: codec)) / 32_768 }
                let decoded = G711Resampler.upsample(samples, history: &interpolationHistory)
                previousFrame = decoded; concealmentGain = 1; return decoded
            }
            concealmentGain *= 0.85
            return (0..<(frameSamples * 6)).map { previousFrame[$0 % previousFrame.count] * concealmentGain }
        }
    }
    /// Compand one signed 16-bit linear PCM sample without resampling.
    static func encodeSample(_ sample: Int16, codec: AudioCodec) -> UInt8 {
        var value = Int(sample)
        if codec == .pcmu {
            value >>= 2
            let sign = value < 0 ? 0x80 : 0
            if value < 0 { value = -value }
            value = (min(8_158, value) + 33) << 2
            var exponent = 7, mask = 0x4000
            while exponent > 0, value & mask == 0 { exponent -= 1; mask >>= 1 }
            let mantissa = (value >> (exponent + 3)) & 15
            return UInt8(truncatingIfNeeded: ~(sign | (exponent << 4) | mantissa))
        }
        value >>= 3
        let mask = value >= 0 ? 0xd5 : 0x55
        if value < 0 { value = -value - 1 }
        let limits = [0x1f, 0x3f, 0x7f, 0xff, 0x1ff, 0x3ff, 0x7ff, 0xfff]
        let segment = limits.firstIndex(where: { value <= $0 }) ?? 7
        let mantissa = (value >> (segment < 2 ? 1 : segment)) & 15
        return UInt8((segment << 4 | mantissa) ^ mask)
    }
    /// Expand one G.711 octet to signed 16-bit linear PCM without resampling.
    static func decodeSample(_ sample: UInt8, codec: AudioCodec) -> Int16 {
        if codec == .pcmu {
            let value = Int(~sample)
            let magnitude = (((value & 15) << 3) + 132) << ((value >> 4) & 7)
            return Int16(value & 0x80 != 0 ? 132 - magnitude : magnitude - 132)
        }
        let value = Int(sample ^ 0x55), segment = (value >> 4) & 7
        var magnitude = (value & 15) << 4
        if segment == 0 { magnitude += 8 }
        else { magnitude = (magnitude + 264) << (segment - 1) }
        return Int16(value & 0x80 != 0 ? magnitude : -magnitude)
    }
}

/// A 96-tap Hamming-windowed low-pass filter. Polyphase interpolation avoids
/// processing inserted zeroes; decimation filters before reducing the rate.
private enum G711Resampler {
    private static let taps: [Float] = {
        let count = 96, cutoff = 3_400.0 / 48_000
        var values = (0..<count).map { index -> Double in
            let distance = Double(index) - Double(count - 1) / 2
            let sinc = sin(2 * .pi * cutoff * distance) / (.pi * distance)
            return sinc * (0.54 - 0.46 * cos(2 * .pi * Double(index) / Double(count - 1)))
        }
        let sum = values.reduce(0, +)
        for index in values.indices { values[index] /= sum }
        return values.map(Float.init)
    }()
    // vDSP walks the input oldest first. Reverse each filter only once.
    private static let decimationFilter = Array(taps.reversed())
    private static let phases: [[Float]] = (0..<6).map { phase in
        (0..<16).reversed().map { 6 * taps[phase + $0 * 6] }
    }

    static func downsample(_ samples: [Float], history: inout [Float]) -> [Float] {
        // The first output ends at sample 5, so it needs 90 samples of the previous frame.
        let input = history + samples
        var output = [Float](repeating: 0, count: samples.count / 6)
        #if canImport(Accelerate)
        vDSP_desamp(input, 6, decimationFilter, &output, vDSP_Length(output.count), 96)
        #else
        for index in output.indices {
            for tap in decimationFilter.indices { output[index] += input[index * 6 + tap] * decimationFilter[tap] }
        }
        #endif
        history = Array(input.suffix(history.count))
        return output
    }

    static func upsample(_ samples: [Float], history: inout [Float]) -> [Float] {
        let input = history + samples
        var output = [Float](repeating: 0, count: samples.count * 6)
        output.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            // Each phase writes one lane of the interleaved 48 kHz output.
            for phase in 0..<6 {
                #if canImport(Accelerate)
                vDSP_conv(input, 1, phases[phase], 1, base + phase, 6, vDSP_Length(samples.count), 16)
                #else
                for index in samples.indices {
                    for tap in phases[phase].indices { base[index * 6 + phase] += input[index + tap] * phases[phase][tap] }
                }
                #endif
            }
        }
        history = Array(input.suffix(history.count))
        return output
    }
}

enum RTPVoiceCodec {
    case opus(OpusVoiceCodec), g711(G711VoiceCodec)
    init(codec: AudioCodec, configuration: OpusConfiguration) throws {
        self = codec == .opus ? .opus(try OpusVoiceCodec(configuration: configuration)) : .g711(try G711VoiceCodec(codec: codec))
    }
    func encode(_ samples: [Float]) throws -> Data {
        switch self { case .opus(let codec): try codec.encode(samples); case .g711(let codec): try codec.encode(samples) }
    }
    func packetSamples(_ packet: Data) throws -> Int {
        switch self {
        case .opus: return try OpusVoiceCodec.packetSamples(packet)
        case .g711:
            guard (1...960).contains(packet.count) else { throw OpusError.invalidFrameSize(packet.count) }
            return packet.count
        }
    }
    func decode(_ packet: Data?, frameSamples: Int, fec: Bool = false) throws -> [Float] {
        switch self {
        case .opus(let codec): try codec.decode(packet, frameSamples: frameSamples, fec: fec)
        case .g711(let codec): try codec.decode(fec ? nil : packet, frameSamples: frameSamples)
        }
    }
}

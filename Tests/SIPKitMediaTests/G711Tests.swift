import CryptoKit
import Foundation
import SIPKit
import Testing
@testable import SIPKitMedia

@Test(arguments: [AudioCodec.pcmu, .pcma])
func G711MatchesIndependentExhaustiveReference(_ codec: AudioCodec) {
    // SHA-256 values generated independently with CPython's audioop G.711
    // implementation: every Int16 input, and every encoded octet on decode.
    let encoded = Data((Int(Int16.min)...Int(Int16.max)).map { G711VoiceCodec.encodeSample(Int16($0), codec: codec) })
    var decoded = Data()
    for octet in 0...255 {
        var pcm = G711VoiceCodec.decodeSample(UInt8(octet), codec: codec).littleEndian
        withUnsafeBytes(of: &pcm) { decoded.append(contentsOf: $0) }
    }
    func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    #expect(hash(encoded) == (codec == .pcmu ? "81d633c9e6972a18c74a58720b96cb8ca0bdd096d4060b646dd708c3b846019a" : "38488f6fd710f4686360edc4d38639f96c491595ef93f8eb8d62d5e07ca6ce7b"))
    #expect(hash(decoded) == (codec == .pcmu ? "3dab54339e520bb2c924826e3b72a917a2b612e9fd12fc867500f1d983a75827" : "e04788d110e58ff8c70c93b8480190d973e3b67876b6119abbaec766cc75c174"))
}

@Test(arguments: [AudioCodec.pcmu, .pcma])
func G711FiltersBeforeDecimatingAndConcealsLoss(_ codec: AudioCodec) throws {
    func energy(frequency: Double) throws -> Double {
        let codec = try G711VoiceCodec(codec: codec)
        var energy: Double = 0
        for frame in 0..<8 {
            let samples = (0..<960).map { Float(sin(Double(frame * 960 + $0) * 2 * .pi * frequency / 48_000) * 0.3) }
            let encoded = try codec.encode(samples); #expect(encoded.count == 160)
            let decoded = try codec.decode(encoded); #expect(decoded.count == 960)
            if frame > 1 { energy += decoded.reduce(0) { $0 + Double($1 * $1) } }
        }
        let concealed = try codec.decode(nil)
        #expect(concealed.count == 960 && concealed.allSatisfy(\.isFinite))
        return energy
    }
    let voice = try energy(frequency: 1_000), alias = try energy(frequency: 6_000)
    #expect(voice > 1); #expect(alias < voice * 0.01)
}

@Test func G711JitterAdvancesInItsEightKilohertzClock() {
    var jitter = RTPJitterBuffer(prefetchPackets: 1, clockRate: 8_000)
    let first = RTPPacket(payloadType: 0, sequenceNumber: 1, timestamp: 1_000, ssrc: 1, payload: Data(repeating: 255, count: 160))
    var second = first; second.sequenceNumber = 2; second.timestamp += 160
    jitter.insert(first, frameSamples: 160); jitter.insert(second, frameSamples: 160)
    #expect(jitter.pop() == .packet(first)); #expect(jitter.pop() == .packet(second))
}

@Test(arguments: [AudioCodec.pcmu, .pcma])
func g711ResamplingPreservesFilterHistoryAcrossShortPackets(_ codec: AudioCodec) throws {
    // Decoding a one-sample packet first must preserve all six interpolation phases.
    let decoder = try G711VoiceCodec(codec: codec)
    let input = Data((0..<161).map { UInt8(truncatingIfNeeded: $0 * 71) })
    let whole = try G711VoiceCodec(codec: codec).decode(input)
    let split = try decoder.decode(input.prefix(1)) + decoder.decode(input.dropFirst())
    #expect(whole.count == 966)
    #expect(zip(whole, split).allSatisfy { abs($0 - $1) < 0.00001 })

    // Compare an impulse spanning two 20 ms frames with a scalar reference for the original FIR.
    let encoder = try G711VoiceCodec(codec: codec)
    var frame = [Float](repeating: 0, count: 960)
    frame[959] = 0.75
    let encoded = try encoder.encode(frame) + encoder.encode([Float](repeating: 0, count: 960))
    let cutoff = 3_400.0 / 48_000
    let taps = (0..<96).map { index -> Double in
        let d = Double(index) - 47.5
        let window = 0.54 - 0.46 * cos(2 * .pi * Double(index) / 95)
        return window * sin(2 * .pi * cutoff * d) / (.pi * d)
    }
    let sum = taps.reduce(0, +)
    let pcm = input.map { Double(G711VoiceCodec.decodeSample($0, codec: codec)) / 32_768 }
    var maximumError = 0.0
    for index in whole.indices {
        var reference = 0.0
        for tap in 0...min(index / 6, 15) {
            reference += pcm[index / 6 - tap] * 6 * taps[index % 6 + tap * 6] / sum
        }
        maximumError = max(maximumError, abs(Double(whole[index]) - reference))
    }
    #expect(maximumError < 0.00001)
    for sample in 0..<16 {
        let value = Int16((0.75 * 32_768 * taps[sample * 6] / sum).rounded())
        #expect(encoded[159 + sample] == G711VoiceCodec.encodeSample(value, codec: codec))
    }
}

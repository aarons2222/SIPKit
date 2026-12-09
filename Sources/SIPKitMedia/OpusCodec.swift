import COpus
import Foundation
import OpusControl

public enum AudioCodecError: Error, Sendable, Equatable {
    case invalidConfiguration
    case invalidFrameSize(Int)
    case codec(Int32)
}
public typealias OpusError = AudioCodecError

public struct OpusConfiguration: Sendable, Equatable {
    public var bitrate: Int32 = 32_000
    public var complexity: Int32 = 8
    public var inBandFEC = true
    public var expectedPacketLoss: Int32 = 5
    public var discontinuousTransmission = false
    public init() {}
    public static let sampleRate: Int32 = 48_000
    public static let frameSamples = 960
}

/// One mono voice stream per instance. Calls are serialized; codec state never crosses streams.
public final class OpusVoiceCodec: @unchecked Sendable {
    private let encoder: OpaquePointer
    private let decoder: OpaquePointer
    private let encoderLock = NSLock()
    private let decoderLock = NSLock()
    public let configuration: OpusConfiguration
    public static var version: String { String(cString: opus_get_version_string()) }
    public static func packetSamples(_ packet: Data) throws -> Int {
        guard !packet.isEmpty, packet.count <= 65_507 else { throw OpusError.invalidFrameSize(packet.count) }
        let samples = packet.withUnsafeBytes { opus_packet_get_nb_samples($0.bindMemory(to: UInt8.self).baseAddress!, Int32($0.count), 48_000) }
        guard samples > 0, samples <= 5760 else { throw OpusError.codec(samples) }
        return Int(samples)
    }

    public init(configuration: OpusConfiguration = .init()) throws {
        guard (6_000...510_000).contains(configuration.bitrate), (0...10).contains(configuration.complexity),
              (0...100).contains(configuration.expectedPacketLoss) else { throw OpusError.invalidConfiguration }
        var status: Int32 = 0
        guard let encoder = opus_encoder_create(48_000, 1, OPUS_APPLICATION_VOIP, &status), status == OPUS_OK else {
            throw OpusError.codec(status)
        }
        let result = sipkit_opus_configure(encoder, configuration.bitrate, configuration.complexity,
            configuration.inBandFEC ? 1 : 0, configuration.expectedPacketLoss, configuration.discontinuousTransmission ? 1 : 0)
        guard result == OPUS_OK else { opus_encoder_destroy(encoder); throw OpusError.codec(result) }
        guard let decoder = opus_decoder_create(48_000, 1, &status), status == OPUS_OK else {
            opus_encoder_destroy(encoder); throw OpusError.codec(status)
        }
        self.encoder = encoder; self.decoder = decoder; self.configuration = configuration
    }
    deinit { opus_encoder_destroy(encoder); opus_decoder_destroy(decoder) }

    public func encode(_ samples: [Float]) throws -> Data {
        guard samples.count == OpusConfiguration.frameSamples, samples.allSatisfy(\.isFinite) else {
            throw OpusError.invalidFrameSize(samples.count)
        }
        return try encoderLock.withLock {
            var packet = [UInt8](repeating: 0, count: 1275)
            let count = opus_encode_float(encoder, samples, Int32(samples.count), &packet, Int32(packet.count))
            guard count >= 0 else { throw OpusError.codec(count) }
            return Data(packet.prefix(Int(count)))
        }
    }

    /// nil invokes libopus packet-loss concealment. FEC decodes the preceding lost frame.
    public func decode(_ packet: Data?, frameSamples: Int = 960, fec: Bool = false) throws -> [Float] {
        guard (1...5760).contains(frameSamples), packet == nil || !(packet?.isEmpty ?? true),
              (packet?.count ?? 0) <= 65_507 else { throw OpusError.invalidFrameSize(frameSamples) }
        return try decoderLock.withLock {
            var samples = [Float](repeating: 0, count: max(frameSamples, packet == nil || fec ? frameSamples : 5760))
            let count: Int32
            if let packet {
                count = packet.withUnsafeBytes { bytes in
                    opus_decode_float(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count), &samples,
                                      Int32(fec ? frameSamples : samples.count), fec ? 1 : 0)
                }
            } else { count = opus_decode_float(decoder, nil, 0, &samples, Int32(frameSamples), 0) }
            guard count > 0 else { throw OpusError.codec(count) }
            return Array(samples.prefix(Int(count)))
        }
    }
}

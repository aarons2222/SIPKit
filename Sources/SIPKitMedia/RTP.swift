import Foundation

public enum RTPError: Error, Sendable, Equatable { case malformedPacket; case invalidPayloadType; case excessivePacketSize; case socketPairUnavailable }

public struct RTPPacket: Equatable, Sendable {
    public var payloadType: UInt8
    public var marker: Bool
    public var sequenceNumber: UInt16
    public var timestamp: UInt32
    public var ssrc: UInt32
    public var csrc: [UInt32]
    public var payload: Data
    public init(payloadType: UInt8, marker: Bool = false, sequenceNumber: UInt16, timestamp: UInt32,
                ssrc: UInt32, csrc: [UInt32] = [], payload: Data) {
        self.payloadType = payloadType; self.marker = marker; self.sequenceNumber = sequenceNumber
        self.timestamp = timestamp; self.ssrc = ssrc; self.csrc = csrc; self.payload = payload
    }
    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0] >> 6 == 2 else { throw RTPError.malformedPacket }
        let count = Int(bytes[0] & 15); var offset = 12 + 4 * count
        guard bytes.count >= offset else { throw RTPError.malformedPacket }
        func word(_ at: Int) -> UInt32 { bytes[at..<at + 4].reduce(0) { ($0 << 8) | UInt32($1) } }
        csrc = (0..<count).map { word(12 + $0 * 4) }
        if bytes[0] & 0x10 != 0 {
            guard bytes.count >= offset + 4 else { throw RTPError.malformedPacket }
            let words = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4 + words * 4
            guard bytes.count >= offset else { throw RTPError.malformedPacket }
        }
        var end = bytes.count
        if bytes[0] & 0x20 != 0 {
            guard let padding = bytes.last, padding > 0, Int(padding) <= end - offset else { throw RTPError.malformedPacket }
            end -= Int(padding)
        }
        payloadType = bytes[1] & 0x7f; marker = bytes[1] & 0x80 != 0
        sequenceNumber = UInt16(bytes[2]) << 8 | UInt16(bytes[3]); timestamp = word(4); ssrc = word(8)
        payload = Data(bytes[offset..<end])
    }
    public func encoded() throws -> Data {
        guard payloadType <= 127, csrc.count <= 15 else { throw RTPError.invalidPayloadType }
        guard payload.count + 12 + csrc.count * 4 <= 65_507 else { throw RTPError.excessivePacketSize }
        var data = Data([0x80 | UInt8(csrc.count), payloadType | (marker ? 0x80 : 0)])
        data.appendNetwork(sequenceNumber); data.appendNetwork(timestamp); data.appendNetwork(ssrc)
        for source in csrc { data.appendNetwork(source) }
        data.append(payload); return data
    }
}

extension Data {
    mutating func appendNetwork<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}

/// Bounded timestamp-based playout. DTMF sequence numbers never create false audio losses.
public struct RTPJitterBuffer: Sendable {
    public enum Playout: Equatable, Sendable { case waiting; case packet(RTPPacket); case lost }
    public let prefetchPackets: Int
    public let capacity: Int
    private let clockRate: UInt32
    private typealias BufferedPacket = (packet: RTPPacket, samples: Int, arrival: ContinuousClock.Instant)
    private var packets: [UInt32: BufferedPacket] = [:]
    private var expected: UInt32?
    private var source: UInt32?
    private var latestSequence: UInt16?
    private var lastBufferedArrival: ContinuousClock.Instant?
    private var refillAfter: UInt16?
    private var started = false
    private var losses = 0
    private var discontinuity: BufferedPacket?
    public private(set) var lastFrameSamples = 960
    var readyForPlayout: Bool { started || packets.count >= prefetchPackets }
    public init(prefetchPackets: Int = 3, capacity: Int = 64, clockRate: UInt32 = 48_000) {
        self.clockRate = clockRate == 8_000 ? 8_000 : 48_000
        self.lastFrameSamples = Int(self.clockRate / 50)
        self.prefetchPackets = max(1, min(prefetchPackets, 32)); self.capacity = max(32, min(capacity, 512))
    }
    public mutating func insert(_ packet: RTPPacket, frameSamples: Int? = nil) {
        insert(packet, frameSamples: frameSamples, arrival: .now)
    }
    mutating func insert(_ packet: RTPPacket, frameSamples: Int? = nil, arrival: ContinuousClock.Instant) {
        let frameSamples = frameSamples ?? Int(clockRate / 50)
        guard frameSamples > 0, frameSamples <= Int(clockRate) * 120 / 1000 else { return }
        // A new SSRC requires an explicit reset by the session; never mix senders.
        if let source, source != packet.ssrc { return }
        // An incomplete burst may never have started the playback clock. Measure
        // the idle gap between arrivals so a large, steadily filling prefetch still works.
        if !started, let lastBufferedArrival, lastBufferedArrival.duration(to: arrival) > .milliseconds(160) {
            let previous = latestSequence
            reset()
            refillAfter = previous
        }
        if let refillAfter, Int16(bitPattern: packet.sequenceNumber &- refillAfter) <= 0 { return }
        source = packet.ssrc
        if expected == nil { expected = packet.timestamp }
        guard let expected else { return }
        let distance = Int32(bitPattern: packet.timestamp &- expected)
        let frame = Int(clockRate / 50)
        if distance < -Int32(prefetchPackets * frame) || distance >= Int32(capacity * frame) {
            if started, let latestSequence,
               Int16(bitPattern: packet.sequenceNumber &- latestSequence) <= 0 {
                return
            }
            // A sender can skip timestamps during silence. Confirm a new timeline with two
            // consecutive packets so a single delayed packet cannot reset playout.
            if let prior = discontinuity, prior.packet.sequenceNumber &+ 1 == packet.sequenceNumber,
               prior.packet.timestamp &+ UInt32(prior.samples) == packet.timestamp {
                reset(); source = packet.ssrc; self.expected = prior.packet.timestamp
                packets[prior.packet.timestamp] = prior
            } else {
                discontinuity = (packet, frameSamples, arrival); return
            }
        } else if distance < 0 {
            guard !started else { return }
            self.expected = packet.timestamp
        }
        discontinuity = nil
        guard packets.count < capacity || packets[packet.timestamp] != nil else { return }
        packets[packet.timestamp] = (packet, frameSamples, arrival)
        lastBufferedArrival = arrival
        if let latestSequence {
            if Int16(bitPattern: packet.sequenceNumber &- latestSequence) > 0 {
                self.latestSequence = packet.sequenceNumber
            }
        } else {
            latestSequence = packet.sequenceNumber
        }
    }
    /// After a scheduler pause, resume at the first fresh packet in RTP timestamp order.
    /// Return true when the caller must also discard previously decoded samples.
    mutating func recoverAfterStall(at now: ContinuousClock.Instant, lateness: Duration) -> Bool {
        // Match the eight 20 ms frames the playback stream can hold.
        let maximumAge = Duration.milliseconds(160)
        let cutoff = now - maximumAge
        if let discontinuity, discontinuity.arrival < cutoff { self.discontinuity = nil }
        let count = packets.count
        packets = packets.filter { $0.value.arrival >= cutoff }
        guard packets.count < count || lateness > maximumAge else { return false }
        if let expected {
            self.expected = packets.keys.min { ($0 &- expected) < ($1 &- expected) }
        }
        if packets.isEmpty { started = false; refillAfter = latestSequence }
        losses = 0
        return true
    }
    public mutating func pop() -> Playout {
        guard let expected else { return .waiting }
        if !started {
            guard packets.count >= prefetchPackets else { return .waiting }
            started = true; refillAfter = nil
        }
        if let item = packets.removeValue(forKey: expected) {
            losses = 0; lastFrameSamples = item.samples
            let next = expected &+ UInt32(item.samples)
            self.expected = next
            for timestamp in packets.keys where Int32(bitPattern: timestamp &- next) < 0 {
                packets.removeValue(forKey: timestamp)
            }
            return .packet(item.packet)
        }
        losses += 1
        if losses >= prefetchPackets && packets.isEmpty {
            // Prefetch again after starvation without replaying audio from the previous burst.
            self.expected = nil; refillAfter = latestSequence
            started = false; discontinuity = nil; losses = 0
        } else {
            let next = expected &+ UInt32(lastFrameSamples)
            // A changed packet duration can put the next received frame inside this gap.
            let closest = packets.keys.min { ($0 &- expected) < ($1 &- expected) }
            if let closest, (closest &- expected) < UInt32(lastFrameSamples) {
                // Conceal the missing span only. Synthesizing a full previous packet
                // here would add playout latency on every shorter gap.
                lastFrameSamples = Int(closest &- expected)
                self.expected = closest
            } else {
                self.expected = next
            }
        }
        return .lost
    }
    public var nextPacket: RTPPacket? { expected.flatMap { packets[$0]?.packet } }
    public mutating func reset() {
        packets.removeAll(keepingCapacity: true)
        expected = nil; source = nil; latestSequence = nil; lastBufferedArrival = nil
        refillAfter = nil; discontinuity = nil; started = false; losses = 0
        lastFrameSamples = Int(clockRate / 50)
    }
}

public struct TelephoneEvent: Equatable, Sendable {
    public let event: UInt8
    public let ended: Bool
    public let volume: UInt8
    public let duration: UInt16
    public init(digit: Character, ended: Bool, volume: UInt8 = 10, duration: UInt16) throws {
        let digits = Array("0123456789*#ABCD")
        guard let index = digits.firstIndex(of: digit), volume <= 63 else { throw RTPError.malformedPacket }
        event = UInt8(index); self.ended = ended; self.volume = volume; self.duration = duration
    }
    public var encoded: Data {
        var data = Data([event, volume | (ended ? 0x80 : 0)]); data.appendNetwork(duration); return data
    }
}

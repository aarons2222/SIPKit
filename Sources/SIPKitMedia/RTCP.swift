import Foundation

public struct RTCPReceptionReport: Sendable, Equatable {
    public var ssrc: UInt32
    public var fractionLost: UInt8
    public var cumulativeLost: Int32
    public var highestSequence: UInt32
    public var jitter: UInt32
    public var lastSenderReport: UInt32
    public var delaySinceLastSenderReport: UInt32
    public init(ssrc: UInt32, fractionLost: UInt8 = 0, cumulativeLost: Int32 = 0, highestSequence: UInt32 = 0,
                jitter: UInt32 = 0, lastSenderReport: UInt32 = 0, delaySinceLastSenderReport: UInt32 = 0) {
        self.ssrc = ssrc; self.fractionLost = fractionLost; self.cumulativeLost = cumulativeLost
        self.highestSequence = highestSequence; self.jitter = jitter; self.lastSenderReport = lastSenderReport
        self.delaySinceLastSenderReport = delaySinceLastSenderReport
    }
    var encoded: Data {
        var data = Data(); data.appendNetwork(ssrc); data.append(fractionLost)
        let loss = UInt32(bitPattern: max(-8_388_608, min(8_388_607, cumulativeLost)))
        data.append(UInt8(truncatingIfNeeded: loss >> 16)); data.append(UInt8(truncatingIfNeeded: loss >> 8)); data.append(UInt8(truncatingIfNeeded: loss))
        for value in [highestSequence, jitter, lastSenderReport, delaySinceLastSenderReport] { data.appendNetwork(value) }
        return data
    }
}

public enum RTCPPacket: Sendable, Equatable {
    case senderReport(ssrc: UInt32, ntp: UInt64, rtpTimestamp: UInt32, packetCount: UInt32, octetCount: UInt32, reports: [RTCPReceptionReport])
    case receiverReport(ssrc: UInt32, reports: [RTCPReceptionReport])
    case sourceDescription(ssrc: UInt32, cname: String)
    case bye(sources: [UInt32])
    case unknown(type: UInt8, count: UInt8, body: Data)

    public func encoded() throws -> Data {
        var body = Data(); let type: UInt8, count: Int
        switch self {
        case .senderReport(let ssrc, let ntp, let timestamp, let packets, let octets, let reports):
            type = 200; count = reports.count; body.appendNetwork(ssrc); body.appendNetwork(ntp)
            for word in [timestamp, packets, octets] { body.appendNetwork(word) }
            for report in reports { body.append(report.encoded) }
        case .receiverReport(let ssrc, let reports):
            type = 201; count = reports.count; body.appendNetwork(ssrc)
            for report in reports { body.append(report.encoded) }
        case .sourceDescription(let ssrc, let cname):
            guard !cname.isEmpty, cname.utf8.count <= 255 else { throw RTPError.malformedPacket }
            type = 202; count = 1; body.appendNetwork(ssrc)
            body.append(contentsOf: [1, UInt8(cname.utf8.count)]); body.append(contentsOf: cname.utf8); body.append(0)
        case .bye(let sources): type = 203; count = sources.count; for source in sources { body.appendNetwork(source) }
        case .unknown(let packetType, let reportCount, let data): type = packetType; count = Int(reportCount); body = data
        }
        while body.count % 4 != 0 { body.append(0) }
        guard count <= 31, body.count / 4 <= 65_535 else { throw RTPError.malformedPacket }
        var result = Data([0x80 | UInt8(count), type]); result.appendNetwork(UInt16(body.count / 4)); result.append(body)
        return result
    }
    public static func parseCompound(_ data: Data) throws -> [RTCPPacket] {
        let bytes = [UInt8](data); var offset = 0, result: [RTCPPacket] = []
        func word(_ index: Int) -> UInt32 { bytes[index..<index + 4].reduce(0) { ($0 << 8) | UInt32($1) } }
        guard !bytes.isEmpty, bytes.count <= 65_507 else { throw RTPError.malformedPacket }
        while offset < bytes.count {
            guard offset + 4 <= bytes.count, bytes[offset] >> 6 == 2 else { throw RTPError.malformedPacket }
            let count = Int(bytes[offset] & 31), type = bytes[offset + 1]
            let length = (Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])) * 4 + 4
            guard offset + length <= bytes.count else { throw RTPError.malformedPacket }
            let begin = offset + 4; var end = offset + length
            if bytes[offset] & 0x20 != 0 {
                let padding = Int(bytes[end - 1])
                guard end == bytes.count, padding > 0, padding <= length - 4 else { throw RTPError.malformedPacket }
                end -= padding
            }
            func reports(_ start: Int) throws -> [RTCPReceptionReport] {
                guard start + count * 24 <= end else { throw RTPError.malformedPacket }
                return (0..<count).map { index in
                    let p = start + index * 24
                    var loss = Int32(bytes[p + 5]) << 16 | Int32(bytes[p + 6]) << 8 | Int32(bytes[p + 7])
                    if loss & 0x80_0000 != 0 { loss |= ~0xff_ffff }
                    return RTCPReceptionReport(ssrc: word(p), fractionLost: bytes[p + 4], cumulativeLost: loss,
                        highestSequence: word(p + 8), jitter: word(p + 12), lastSenderReport: word(p + 16), delaySinceLastSenderReport: word(p + 20))
                }
            }
            switch type {
            case 200:
                guard end - begin >= 24 else { throw RTPError.malformedPacket }
                result.append(.senderReport(ssrc: word(begin), ntp: UInt64(word(begin + 4)) << 32 | UInt64(word(begin + 8)),
                    rtpTimestamp: word(begin + 12), packetCount: word(begin + 16), octetCount: word(begin + 20), reports: try reports(begin + 24)))
            case 201:
                guard end - begin >= 4 else { throw RTPError.malformedPacket }
                result.append(.receiverReport(ssrc: word(begin), reports: try reports(begin + 4)))
            case 202:
                if count != 1 { result.append(.unknown(type: type, count: UInt8(count), body: Data(bytes[begin..<end]))); break }
                guard count == 1, end - begin >= 7, bytes[begin + 4] == 1 else { throw RTPError.malformedPacket }
                let length = Int(bytes[begin + 5])
                guard begin + 6 + length < end, let cname = String(bytes: bytes[begin + 6..<begin + 6 + length], encoding: .utf8) else { throw RTPError.malformedPacket }
                result.append(.sourceDescription(ssrc: word(begin), cname: cname))
            case 203:
                guard begin + count * 4 <= end else { throw RTPError.malformedPacket }
                result.append(.bye(sources: (0..<count).map { word(begin + $0 * 4) }))
            default: result.append(.unknown(type: type, count: UInt8(count), body: Data(bytes[begin..<end])))
            }
            offset += length
        }
        return result
    }
    static func ntpTimestamp(_ date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970 + 2_208_988_800
        let whole = UInt64(max(0, seconds))
        return whole << 32 | UInt64((seconds - floor(seconds)) * 4_294_967_296)
    }
}

/// Receive accounting in the RTP clock domain, with sequence rollover and bounded duplicate tracking.
struct RTPReceptionStatistics: Sendable {
    private let clockRate: Double
    init(clockRate: UInt32 = 48_000) { self.clockRate = Double(clockRate) }
    private(set) var ssrc: UInt32?
    private var base: UInt32 = 0, highest: UInt32 = 0
    private(set) var received: UInt32 = 0
    private var previousExpected: UInt32 = 0, previousReceived: UInt32 = 0
    // Each extended sequence has a unique slot within the reordering window.
    // Recording a packet never needs to rebuild the entire history.
    private var seen = [UInt32?](repeating: nil, count: 512)
    private var transit: UInt32?
    private var jitter: Double = 0
    mutating func receive(_ packet: RTPPacket, arrival: TimeInterval, measureJitter: Bool = true) {
        if ssrc == nil { ssrc = packet.ssrc; base = UInt32(packet.sequenceNumber); highest = base }
        guard ssrc == packet.ssrc else { return }
        let delta = Int16(bitPattern: packet.sequenceNumber &- UInt16(truncatingIfNeeded: highest))
        if delta < 0, UInt32(-Int32(delta)) > highest { return }
        let extended = delta >= 0 ? highest &+ UInt32(delta) : highest &- UInt32(-Int32(delta))
        let slot = Int(extended) % seen.count
        guard extended >= base, seen[slot] != extended,
              extended >= highest || highest - extended < seen.count else { return }
        highest = max(highest, extended); seen[slot] = extended; received &+= 1
        guard measureJitter else { return }
        let current = UInt32(truncatingIfNeeded: UInt64(max(0, arrival) * clockRate)) &- packet.timestamp
        if let transit { jitter += (Double(abs(Int64(Int32(bitPattern: current &- transit)))) - jitter) / 16 }
        transit = current
    }
    mutating func report(lastSR: UInt32, delay: UInt32) -> RTCPReceptionReport? {
        guard let ssrc else { return nil }
        let expected = highest &- base &+ 1
        let intervalExpected = expected &- previousExpected, intervalReceived = received &- previousReceived
        let lost = Int64(expected) - Int64(received), intervalLost = Int64(intervalExpected) - Int64(intervalReceived)
        let fraction = intervalExpected > 0 && intervalLost > 0 ? min(255, intervalLost * 256 / Int64(intervalExpected)) : 0
        previousExpected = expected; previousReceived = received
        return .init(ssrc: ssrc, fractionLost: UInt8(fraction), cumulativeLost: Int32(clamping: lost),
                     highestSequence: highest, jitter: UInt32(clamping: Int64(jitter)), lastSenderReport: lastSR, delaySinceLastSenderReport: delay)
    }
}

import Foundation
import Testing
import SIPKit
@testable import SIPKitMedia

@Test func opusActuallyEncodesAndDecodesVoice() throws {
    let codec = try OpusVoiceCodec()
    #expect(OpusVoiceCodec.version.contains("1.6.1"))
    let samples = (0..<960).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000) * 0.25) }
    var energy: Float = 0
    for _ in 0..<6 {
        let packet = try codec.encode(samples)
        #expect(!packet.isEmpty && packet.count <= 1275)
        let decoded = try codec.decode(packet)
        #expect(decoded.count == 960); #expect(decoded.allSatisfy { $0.isFinite })
        energy += decoded.reduce(0) { $0 + $1 * $1 }
    }
    #expect(energy > 1)
    let concealment = try codec.decode(nil)
    #expect(concealment.count == 960); #expect(concealment.allSatisfy { $0.isFinite })
}
@Test func opusRejectsInvalidFramesAndConfiguration() throws {
    let codec = try OpusVoiceCodec()
    #expect(throws: OpusError.self) { try codec.encode([1, 2]) }
    #expect(throws: OpusError.self) { try codec.decode(Data()) }
    var invalid = OpusConfiguration(); invalid.bitrate = 1
    #expect(throws: OpusError.self) { try OpusVoiceCodec(configuration: invalid) }
}
@Test func RTPRoundTripsWithCSRCAndWraparound() throws {
    let packet = RTPPacket(payloadType: 111, marker: true, sequenceNumber: 65535, timestamp: .max, ssrc: 42, csrc: [1, 2], payload: Data([1, 2, 3]))
    #expect(try RTPPacket(data: packet.encoded()) == packet)
}
@Test func RTPParsesExtensionAndPadding() throws {
    let data = Data([0xb0, 111, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0xbe, 0xde, 0, 1, 0, 0, 0, 0, 9, 0, 0, 3])
    #expect(try RTPPacket(data: data).payload == Data([9]))
}
@Test(arguments: [Data(), Data(repeating: 0, count: 12), Data([0x90, 111, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])])
func malformedRTPIsRejected(_ data: Data) { #expect(throws: RTPError.self) { try RTPPacket(data: data) } }
@Test func jitterReordersHandlesRolloverAndConcealsLoss() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ sequence: UInt16) -> RTPPacket { .init(payloadType: 111, sequenceNumber: sequence, timestamp: UInt32(sequence &- 65534) * 960, ssrc: 1, payload: Data([1])) }
    buffer.insert(packet(65535)); #expect(buffer.pop() == .waiting)
    buffer.insert(packet(65534)); #expect(buffer.pop() == .packet(packet(65534)))
    #expect(buffer.pop() == .packet(packet(65535)))
    buffer.insert(packet(1)); #expect(buffer.pop() == .lost); #expect(buffer.pop() == .packet(packet(1)))
}
@Test func DTMFEncodingHasEndBitAndNetworkDuration() throws {
    #expect(try TelephoneEvent(digit: "#", ended: true, duration: 1280).encoded == Data([11, 0x8a, 5, 0]))
    #expect(throws: RTPError.self) { try TelephoneEvent(digit: "z", ended: true, duration: 100) }
}
@Test func socketUsesItsAdvertisedPortForBothDirections() async throws {
    let a = try UDPSocket(), b = try UDPSocket()
    defer { a.close(); b.close() }
    try await a.connect(host: "127.0.0.1", port: b.localPort)
    try await b.connect(host: "127.0.0.1", port: a.localPort)
    try await a.send(Data([1, 2, 3]))
    var iterator = b.datagrams.makeAsyncIterator()
    #expect(await iterator.next() == Data([1, 2, 3]))
}

@Test(.timeLimit(.minutes(1))) func dualStackSocketReceivesAndSendsIPv4Media() async throws {
    let dual = try UDPSocket(ipv6: true), ipv4 = try UDPSocket()
    defer { dual.close(); ipv4.close() }
    try await dual.connect(host: "127.0.0.1", port: ipv4.localPort)
    try await ipv4.connect(host: "127.0.0.1", port: dual.localPort)
    try await dual.send(Data([1])); try await ipv4.send(Data([2]))
    var a = dual.datagrams.makeAsyncIterator(), b = ipv4.datagrams.makeAsyncIterator()
    #expect(await a.next() == Data([2])); #expect(await b.next() == Data([1]))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (AudioCodec.pcmu, 8_000, "#12203#"), (.pcma, 8_000, "##2203#"),
    (.opus, 48_000, "##2203#"), (.opus, 8_000, "#12203#")
])
func transferDigitsDuringMicrophoneAudio(codec: AudioCodec, eventClock: Int, digits: String) async throws {
    let sender = try RTPAudioSession(), receiver = try UDPSocket()
    let deadline = Task {
        try await Task.sleep(for: .seconds(10))
        receiver.close()
    }
    defer { deadline.cancel(); receiver.close() }
    var offer = try AudioSDP.offer(address: "127.0.0.1", port: receiver.localPort, codecs: [codec])
    offer.media[0].attributes.removeAll { $0.hasPrefix("rtpmap:101 ") }
    offer.media[0].attributes.append("rtpmap:101 telephone-event/\(eventClock)")
    let remote = try AudioSDP.parameters(in: offer)
    try await sender.start(remote: remote)
    try await receiver.connect(host: "127.0.0.1", port: sender.localPort)
    let speech = [Float](repeating: 0.25, count: 960)
    let received = Task {
        var packets: [RTPPacket] = []
        var endPackets = 0
        for await data in receiver.datagrams {
            let packet = try RTPPacket(data: data)
            packets.append(packet)
            if packet.payloadType == 101 {
                if packet.payload.count == 4, packet.payload[1] & 0x80 != 0 {
                    endPackets += 1
                    if endPackets.isMultiple(of: 3) { continue }
                }
                // Feed capture at the sender's packet cadence, including during end retransmissions.
                try await sender.send(samples: speech)
            } else if endPackets == digits.count * 3 {
                break
            }
        }
        return packets
    }
    try await sender.send(samples: speech)
    try await sender.sendDTMFSequence(digits)
    try await sender.send(samples: speech)
    let packets = try await received.value
    await sender.stop()
    let starts = packets.indices.filter { packets[$0].payloadType == 101 && packets[$0].marker }
    let dialpad = Array("0123456789*#ABCD")
    let decoded = try starts.map { index in
        let code = Int(try #require(packets[index].payload.first))
        try #require(dialpad.indices.contains(code))
        return dialpad[code]
    }
    #expect(String(decoded) == digits)
    #expect(packets.first?.payloadType == remote.payloadType)
    #expect(packets.last?.payloadType == remote.payloadType)
    #expect(packets.last?.marker == true)
    #expect(Set(packets.map(\.ssrc)).count == 1)
    #expect(zip(packets, packets.dropFirst()).allSatisfy { $1.sequenceNumber == $0.sequenceNumber &+ 1 })
    for (offset, first) in starts.enumerated() {
        let next = starts.dropFirst(offset + 1).first ?? packets.endIndex
        let last = try #require(packets[first..<next].lastIndex { $0.payloadType == 101 })
        let group = packets[first...last]
        #expect(group.allSatisfy { $0.payloadType == 101 })
        let events = group.filter { $0.payloadType == 101 }
        #expect(events.allSatisfy { $0.timestamp == packets[first].timestamp && $0.payload.first == packets[first].payload.first })
        let durations = try events.map { event in
            try #require(event.payload.count == 4)
            return Int(event.payload[2]) << 8 | Int(event.payload[3])
        }
        let expected = (1...10).map { $0 * 20 * eventClock / 1_000 }
        #expect(durations == expected + [eventClock / 5, eventClock / 5])
        #expect(events.map { $0.payload[1] & 0x80 != 0 } == Array(repeating: false, count: 9) + [true, true, true])
        if next < packets.endIndex {
            let interval = packets[next].timestamp &- packets[first].timestamp
            #expect((UInt32(eventClock / 4)..<UInt32(eventClock)).contains(interval))
        } else if remote.telephoneEventClock == remote.codec.clockRate, let resumed = packets.last {
            #expect(resumed.timestamp &- packets[first].timestamp == remote.codec.clockRate * 240 / 1_000)
        }
    }
}

@Test(.timeLimit(.minutes(1))) func cancellingADigitResumesVoiceAtTheNextMediaFrame() async throws {
    let sender = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    let offer = try AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcmu])
    let remote = try AudioSDP.parameters(in: offer)
    try await sender.start(remote: remote)
    try await peer.connect(host: "127.0.0.1", port: sender.localPort)
    var incoming = peer.datagrams.makeAsyncIterator()
    let speech = [Float](repeating: 0.25, count: 960)
    try await sender.send(samples: speech)
    let initial = try RTPPacket(data: #require(await incoming.next()))
    let digit = Task { try await sender.sendDTMF("5", durationMilliseconds: 1_000) }
    let first = try RTPPacket(data: #require(await incoming.next()))
    #expect(first.payloadType == remote.telephoneEventPayloadType && first.marker)
    #expect(first.timestamp == initial.timestamp &+ 160)
    digit.cancel()
    await #expect(throws: CancellationError.self) { try await digit.value }
    try await sender.send(samples: speech)
    var occupiedFrames: UInt32 = 1
    while let data = await incoming.next() {
        let packet = try RTPPacket(data: data)
        if packet.payloadType == remote.payloadType {
            #expect(packet.marker)
            #expect(packet.timestamp == first.timestamp &+ occupiedFrames * 160)
            break
        }
        occupiedFrames += 1
    }
    await sender.stop()
}

@Test(.timeLimit(.minutes(1))) func PBXCanReplaceItsRTPSourceWithoutAnSDPChange() async throws {
    let receiver = try OpusRTPSession(ipv6: true), sender = try UDPSocket()
    defer { sender.close() }
    let parameters = try OpusSDP.parameters(in: OpusSDP.offer(address: "127.0.0.1", port: sender.localPort))
    try await receiver.start(remote: parameters)
    try await sender.connect(host: "127.0.0.1", port: receiver.localPort)
    let frames = await receiver.audioFrames()
    let heardNewSource = Task {
        var loud = false
        for await frame in frames { if frame.contains(where: { abs($0) > 0.15 }) { loud = true } }
        return loud
    }
    for source in [UInt32(1), 2] {
        let codec = try OpusVoiceCodec()
        let amplitude: Double = source == 1 ? 0.01 : 0.4
        let samples = (0..<960).map { Float(sin(Double($0) * 2 * .pi * 1_000 / 48_000) * amplitude) }
        for index in 0..<12 {
            let packet = RTPPacket(payloadType: 111, sequenceNumber: UInt16(index),
                                   timestamp: source * 100_000 + UInt32(index * 960), ssrc: source,
                                   payload: try codec.encode(samples))
            try await sender.send(packet.encoded())
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    try await Task.sleep(for: .milliseconds(100))
    await receiver.stop()
    #expect(await heardNewSource.value)
}

@Test func RTCPCompoundRoundTripsReportsAndSignedLoss() throws {
    let report = RTCPReceptionReport(ssrc: 7, fractionLost: 12, cumulativeLost: -2,
        highestSequence: 65540, jitter: 150, lastSenderReport: 123, delaySinceLastSenderReport: 65536)
    let packets: [RTCPPacket] = [
        .senderReport(ssrc: 42, ntp: 0x1234_5678_abcd_ef00, rtpTimestamp: 1234, packetCount: 8, octetCount: 960, reports: [report]),
        .sourceDescription(ssrc: 42, cname: "test@sipkit.invalid"), .bye(sources: [42])
    ]
    let encoded = try packets.reduce(into: Data()) { $0.append(try $1.encoded()) }
    #expect(try RTCPPacket.parseCompound(encoded) == packets)
    #expect(throws: RTPError.self) { try RTCPPacket.parseCompound(encoded.dropLast()) }
}
@Test func RTCPStatisticsCountLossWithoutCountingDuplicates() throws {
    var stats = RTPReceptionStatistics()
    func packet(_ sequence: UInt16) -> RTPPacket { .init(payloadType: 111, sequenceNumber: sequence, timestamp: UInt32(sequence) * 960, ssrc: 1, payload: Data([1])) }
    stats.receive(packet(10), arrival: 1); stats.receive(packet(12), arrival: 1.04); stats.receive(packet(12), arrival: 1.04)
    let value = stats.report(lastSR: 0, delay: 0)
    let report = try #require(value)
    #expect(report.cumulativeLost == 1); #expect(report.fractionLost == 85); #expect(report.highestSequence == 12)
}
@Test func timestampPlayoutIgnoresDTMFSequenceGapsAndWraps() {
    var jitter = RTPJitterBuffer(prefetchPackets: 1)
    let a = RTPPacket(payloadType: 111, sequenceNumber: 100, timestamp: UInt32.max - 959, ssrc: 1, payload: Data([1]))
    let b = RTPPacket(payloadType: 111, sequenceNumber: 109, timestamp: 0, ssrc: 1, payload: Data([2]))
    jitter.insert(a); jitter.insert(b)
    #expect(jitter.pop() == .packet(a)); #expect(jitter.pop() == .packet(b))
}

@Test(.timeLimit(.minutes(1)), arguments: AudioCodec.allCases)
func voiceTravelsAcrossRealRTPSocketPairs(_ codec: AudioCodec) async throws {
    let sender = try RTPAudioSession(), receiver = try RTPAudioSession()
    let senderOffer = try AudioSDP.offer(address: "127.0.0.1", port: sender.localPort, codecs: [codec])
    let receiverOffer = try AudioSDP.offer(address: "127.0.0.1", port: receiver.localPort, codecs: [codec])
    try await sender.start(remote: AudioSDP.parameters(in: receiverOffer))
    try await receiver.start(remote: AudioSDP.parameters(in: senderOffer))
    #expect(sender.localPort % 2 == 0); #expect(receiver.localPort % 2 == 0)
    let frames = await receiver.audioFrames()
    let collected = Task { () -> (Int, Float) in
        var count = 0, energy: Float = 0
        for await samples in frames {
            count += 1; energy += samples.reduce(0) { $0 + $1 * $1 }
            if count == 6 { break }
        }
        return (count, energy)
    }
    for frame in 0..<10 {
        let samples = (0..<960).map { Float(sin(Double(frame * 960 + $0) * 2 * .pi * 440 / 48_000) * 0.2) }
        try await sender.send(samples: samples); try await Task.sleep(for: .milliseconds(20))
    }
    let result = await collected.value
    #expect(result.0 == 6); #expect(result.1 > 1)
    await sender.stop(); await receiver.stop()
}

@Test func jitterRefillsAfterSilenceAndTimestampDiscontinuities() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ sequence: UInt16, _ timestamp: UInt32) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: sequence, timestamp: timestamp, ssrc: 5, payload: Data([1]))
    }
    let initial = packet(1, 0), next = packet(2, 960)
    buffer.insert(initial); buffer.insert(next)
    #expect(buffer.pop() == .packet(initial)); #expect(buffer.pop() == .packet(next))
    let afterSilence = packet(3, 480_000), following = packet(4, 480_960)
    buffer.insert(afterSilence); buffer.insert(following)
    #expect(buffer.pop() == .packet(afterSilence)); #expect(buffer.pop() == .packet(following))
    #expect(buffer.pop() == .lost); #expect(buffer.pop() == .lost); #expect(buffer.pop() == .waiting)
}

@Test func keypadEventsRespectTheNegotiatedDirection() async throws {
    let session = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    let offer = try AudioSDP.offer(address: "127.0.0.1", port: peer.localPort).withDirection(.sendonly)
    try await session.start(remote: AudioSDP.parameters(in: offer))
    await #expect(throws: SIPKitError.self) { try await session.sendDTMF("1") }
    await session.stop()
}

@Test(.timeLimit(.minutes(1))) func aMutedReplacementStartsWithSilentMicrophonePackets() async throws {
    let session = try RTPAudioSession(ipv6: true, initiallyMuted: true), peer = try UDPSocket()
    defer { peer.close() }
    let endpoint = try AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcmu])
    try await session.start(remote: AudioSDP.parameters(in: endpoint))
    try await peer.connect(host: "127.0.0.1", port: session.localPort)
    var datagrams = peer.datagrams.makeAsyncIterator()
    let speech = [Float](repeating: 0.5, count: 960)
    try await session.send(samples: speech)
    let first = await datagrams.next()
    let silent = try RTPPacket(data: #require(first))
    #expect(silent.payload == Data(repeating: 0xff, count: 160))
    await session.setMuted(false)
    try await session.send(samples: speech)
    let second = await datagrams.next()
    let audible = try RTPPacket(data: #require(second))
    #expect(audible.payload != silent.payload)
    await session.stop()
}

@Test func telephoneEventsCountInRTCPWithoutDistortingAudioJitter() throws {
    var stats = RTPReceptionStatistics(clockRate: 8_000)
    var audio = RTPPacket(payloadType: 8, sequenceNumber: 1, timestamp: 8_000, ssrc: 1, payload: Data([0]))
    stats.receive(audio, arrival: 1)
    let tone = RTPPacket(payloadType: 101, sequenceNumber: 2, timestamp: 48_000, ssrc: 1, payload: Data([1, 0, 0, 1]))
    stats.receive(tone, arrival: 1.01, measureJitter: false)
    audio.sequenceNumber = 3; audio.timestamp = 8_160
    stats.receive(audio, arrival: 1.02)
    let snapshot = stats.report(lastSR: 0, delay: 0)
    let report = try #require(snapshot)
    #expect(report.cumulativeLost == 0 && report.jitter == 0)
}

@Test func latePacketsDoNotRewindJitterPlayback() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ number: UInt16) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: number, timestamp: UInt32(number) * 960, ssrc: 1, payload: Data([1]))
    }
    buffer.insert(packet(1)); buffer.insert(packet(2))
    #expect(buffer.pop() == .packet(packet(1))); #expect(buffer.pop() == .packet(packet(2)))
    for number in UInt16(3)...4 {
        buffer.insert(packet(number))
        #expect(buffer.pop() == .packet(packet(number)))
    }
    buffer.insert(packet(1)); buffer.insert(packet(2))
    buffer.insert(packet(5))
    #expect(buffer.pop() == .packet(packet(5)))
}

@Test func jitterAcceptsANewTimelineAcrossSequenceRollover() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ sequence: UInt16, _ timestamp: UInt32) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: sequence, timestamp: timestamp, ssrc: 1, payload: Data([1]))
    }
    let initial = packet(65534, 100_000), next = packet(65535, 100_960)
    buffer.insert(initial); buffer.insert(next)
    #expect(buffer.pop() == .packet(initial)); #expect(buffer.pop() == .packet(next))
    let newStart = packet(0, 1_000), following = packet(1, 1_960)
    buffer.insert(newStart); buffer.insert(following)
    #expect(buffer.pop() == .packet(newStart)); #expect(buffer.pop() == .packet(following))
    buffer.insert(initial); buffer.insert(next)
    let live = packet(2, 2_920)
    buffer.insert(live)
    #expect(buffer.pop() == .packet(live))
}

@Test(.timeLimit(.minutes(1))) func sharedMuteStateProtectsReplacementSessions() async throws {
    let mute = AudioMuteState()
    let first = try RTPAudioSession(muteState: mute), second = try RTPAudioSession(muteState: mute)
    let peer1 = try UDPSocket(), peer2 = try UDPSocket()
    defer { peer1.close(); peer2.close() }
    let firstRemote = try AudioSDP.offer(address: "127.0.0.1", port: peer1.localPort, codecs: [.pcmu])
    let secondRemote = try AudioSDP.offer(address: "127.0.0.1", port: peer2.localPort, codecs: [.pcmu])
    try await first.start(remote: AudioSDP.parameters(in: firstRemote))
    try await second.start(remote: AudioSDP.parameters(in: secondRemote))
    try await peer1.connect(host: "127.0.0.1", port: first.localPort)
    try await peer2.connect(host: "127.0.0.1", port: second.localPort)
    var firstPackets = peer1.datagrams.makeAsyncIterator(), secondPackets = peer2.datagrams.makeAsyncIterator()
    let speech = [Float](repeating: 0.5, count: 960)

    try await first.send(samples: speech)
    let audibleData = await firstPackets.next()
    let audible = try RTPPacket(data: #require(audibleData))
    #expect(audible.payload != Data(repeating: 0xff, count: 160))

    mute.setMuted(true)
    try await first.send(samples: speech); try await second.send(samples: speech)
    _ = await firstPackets.next()
    let mutedSecondData = await secondPackets.next()
    #expect(try RTPPacket(data: #require(mutedSecondData)).payload == Data(repeating: 0xff, count: 160))
    // The G.711 resampler finishes its history from before mute on the first frame.
    try await first.send(samples: speech)
    let mutedFirstData = await firstPackets.next()
    #expect(try RTPPacket(data: #require(mutedFirstData)).payload == Data(repeating: 0xff, count: 160))

    mute.setMuted(false)
    try await second.send(samples: speech)
    let resumedData = await secondPackets.next()
    #expect(try RTPPacket(data: #require(resumedData)).payload != Data(repeating: 0xff, count: 160))
    await first.stop(); await second.stop()
}

@Test(.timeLimit(.minutes(1))) func unsupportedTelephoneEventsAreRejectedBeforeSendingASequence() async throws {
    let session = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    var description = try AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcmu])
    description.media[0].attributes.removeAll { $0.hasPrefix("fmtp:101") }
    description.media[0].attributes.append("fmtp:101 0-9")
    try await session.start(remote: AudioSDP.parameters(in: description))
    await #expect(throws: SIPKitError.self) { try await session.sendDTMFSequence("1#") }
    await #expect(throws: SIPKitError.self) { try await session.sendDTMF("#") }
    try await session.sendDTMF("1", durationMilliseconds: 40)
    await session.stop()
}

@Test func jitterRefillRejectsPreviouslyPlayedPacketsAcrossRollover() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ seq: UInt16, _ ts: UInt32) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: seq, timestamp: ts, ssrc: 1, payload: Data([1]))
    }
    let old = packet(65534, 1000), last = packet(65535, 1960)
    buffer.insert(old); buffer.insert(last)
    #expect(buffer.pop() == .packet(old)); #expect(buffer.pop() == .packet(last))
    #expect(buffer.pop() == .lost); #expect(buffer.pop() == .lost)
    buffer.insert(old); buffer.insert(last)
    #expect(buffer.pop() == .waiting)
    let first = packet(0, 10000), second = packet(1, 10960)
    buffer.insert(second); buffer.insert(last); buffer.insert(first)
    #expect(buffer.pop() == .packet(first)); #expect(buffer.pop() == .packet(second))
}

@Test func overlappingAudioPacketCannotKeepAnEmptyJitterBufferPlayingLossForever() {
    var buffer = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ seq: UInt16, _ ts: UInt32) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: seq, timestamp: ts, ssrc: 1, payload: Data([1]))
    }
    let first = packet(1, 0), overlap = packet(2, 480), next = packet(3, 960)
    buffer.insert(first); buffer.insert(overlap); buffer.insert(next)
    #expect(buffer.pop() == .packet(first)); #expect(buffer.pop() == .packet(next))
    #expect(buffer.pop() == .lost); #expect(buffer.pop() == .lost); #expect(buffer.pop() == .waiting)
}

@Test(.timeLimit(.minutes(1)), arguments: [AudioCodec.pcmu, .pcma])
func variablePacketDurationsDeliverTwentyMillisecondPlaybackFrames(_ codec: AudioCodec) async throws {
    let receiver = try RTPAudioSession(), sender = try UDPSocket()
    defer { sender.close() }
    let remote = try AudioSDP.parameters(in: AudioSDP.offer(address: "127.0.0.1", port: sender.localPort, codecs: [codec]))
    try await receiver.start(remote: remote)
    try await sender.connect(host: "127.0.0.1", port: receiver.localPort)
    let frames = await receiver.audioFrames()
    let sizes = Task {
        var counts: [Int] = []
        for await frame in frames { counts.append(frame.count) }
        return counts
    }
    var timestamp: UInt32 = .max - 120
    for (index, size) in [80, 240, 40, 80, 160, 240, 80, 40, 80].enumerated() {
        let packet = RTPPacket(payloadType: remote.payloadType, sequenceNumber: UInt16(index), timestamp: timestamp,
                               ssrc: 91, payload: Data(repeating: 0x45, count: size))
        try await sender.send(packet.encoded())
        timestamp &+= UInt32(size)
    }
    try await Task.sleep(for: .milliseconds(400))
    await receiver.stop()
    let counts = await sizes.value
    #expect(counts.count >= 6)
    #expect(counts.allSatisfy { $0 == 960 })
}

@Test(arguments: [UInt32(8_000), 48_000])
func variableDurationLossConcealsOnlyTheMissingSamples(clock: UInt32) {
    var buffer = RTPJitterBuffer(prefetchPackets: 1, clockRate: clock)
    let frame = clock / 50
    let first = RTPPacket(payloadType: 0, sequenceNumber: 1, timestamp: .max - frame, ssrc: 1, payload: Data([1]))
    var third = first
    third.sequenceNumber = 3
    third.timestamp &+= frame + frame / 2
    buffer.insert(first)
    buffer.insert(third)
    #expect(buffer.pop() == .packet(first))
    #expect(buffer.pop() == .lost)
    #expect(buffer.lastFrameSamples == Int(frame / 2))
    #expect(buffer.pop() == .packet(third))
    #expect(buffer.lastFrameSamples == Int(frame))
}

@Test func receiveWindowRejectsOldDuplicatesAcrossSequenceWrap() throws {
    var statistics = RTPReceptionStatistics(clockRate: 8_000)
    func packet(_ offset: UInt32) -> RTPPacket {
        RTPPacket(payloadType: 8, sequenceNumber: UInt16(truncatingIfNeeded: 65_500 + offset),
                  timestamp: offset * 160, ssrc: 7, payload: Data([1]))
    }
    for index in UInt32(0)...1_100 where index != 200 && index != 1_000 {
        statistics.receive(packet(index), arrival: Double(index) / 50)
    }
    statistics.receive(packet(200), arrival: 22.1) // outside the reordering window
    statistics.receive(packet(1_000), arrival: 22.2)
    statistics.receive(packet(1_000), arrival: 22.3)
    statistics.receive(packet(1_100), arrival: 22.4)
    let snapshot = statistics.report(lastSR: 0, delay: 0)
    let report = try #require(snapshot)
    #expect(report.highestSequence == 66_600)
    #expect(report.cumulativeLost == 1)
}

@Test(.timeLimit(.minutes(1))) func aBriefHoldCancelsTheRestOfATransferCode() async throws {
    let sender = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    let remote = try AudioSDP.parameters(in: AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcma]))
    try await sender.start(remote: remote)
    try await peer.connect(host: "127.0.0.1", port: sender.localPort)
    var packets = peer.datagrams.makeAsyncIterator()
    let digits = Task { try await sender.sendDTMFSequence("123") }
    let first = try RTPPacket(data: #require(await packets.next()))
    #expect(first.payload.first == 1)
    await sender.setHeld(true)
    await sender.setHeld(false)
    await #expect(throws: CancellationError.self) { try await digits.value }
    try await sender.send(samples: Array(repeating: 0.1, count: 960))
    while let data = await packets.next() {
        let packet = try RTPPacket(data: data)
        if packet.payloadType == remote.payloadType { break }
        try #require(packet.payload.first == 1)
    }
    await sender.stop()
}

@Test func schedulerPausesKeepFreshAudioAndSkipStalePacketsAcrossTimestampWrap() {
    let now = ContinuousClock.now
    var jitter = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ index: UInt16) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: index, timestamp: (UInt32.max - 1_000) &+ UInt32(index) * 960,
                  ssrc: 1, payload: Data([1]))
    }
    jitter.insert(packet(0), arrival: now - .milliseconds(110))
    jitter.insert(packet(1), arrival: now - .milliseconds(90))
    let briefPause = jitter.recoverAfterStall(at: now, lateness: .milliseconds(100))
    #expect(!briefPause)
    #expect(jitter.pop() == .packet(packet(0)))

    let wake = now + .seconds(2)
    jitter.insert(packet(3), arrival: wake - .milliseconds(40))
    jitter.insert(packet(2), arrival: wake - .milliseconds(20))
    let stalePrefix = jitter.recoverAfterStall(at: wake, lateness: .seconds(2))
    #expect(stalePrefix)
    #expect(jitter.pop() == .packet(packet(2)))
    #expect(jitter.pop() == .packet(packet(3)))
    jitter.insert(packet(4), arrival: wake)
    let emptyBuffer = jitter.recoverAfterStall(at: wake + .seconds(1), lateness: .seconds(1))
    #expect(emptyBuffer)
    jitter.insert(packet(4))
    jitter.insert(packet(5))
    #expect(jitter.pop() == .waiting)
    jitter.insert(packet(6))
    #expect(jitter.pop() == .packet(packet(5)))
}

@Test(.timeLimit(.minutes(1))) func aShortNewRTPSourceRetainsItsFirstAudioPacket() async throws {
    let receiver = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    let remote = try AudioSDP.parameters(in: AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcmu]))
    try await receiver.start(remote: remote)
    try await peer.connect(host: "127.0.0.1", port: receiver.localPort)
    let frames = await receiver.audioFrames()
    let speech = Task {
        for await frame in frames where frame.contains(where: { abs($0) > 0.4 }) { return true }
        return false
    }
    // One old packet establishes the first source. Only the first of the three
    // new packets carries speech. The source changes at sequence rollover.
    for (source, sequence, timestamp, octet) in [(UInt32(1), UInt16(3), UInt32(0), UInt8(255)),
                                                 (2, .max, 0, 0), (2, 0, 160, 255), (2, 1, 320, 255)] {
        let packet = RTPPacket(payloadType: 0, sequenceNumber: sequence, timestamp: timestamp,
                               ssrc: source, payload: Data(repeating: octet, count: 160))
        try await peer.send(packet.encoded())
    }
    try await Task.sleep(for: .milliseconds(300))
    await receiver.stop()
    #expect(await speech.value)
}

@Test func incompletePrefetchDoesNotReplayOldAudioWhenSpeechResumes() {
    var jitter = RTPJitterBuffer(prefetchPackets: 2)
    func packet(_ index: UInt16) -> RTPPacket {
        RTPPacket(payloadType: 111, sequenceNumber: index, timestamp: UInt32(index) * 960,
                  ssrc: 1, payload: Data([1]))
    }
    let now = ContinuousClock.now
    jitter.insert(packet(1), arrival: now - .seconds(2))
    jitter.insert(packet(2), arrival: now)
    #expect(jitter.pop() == .waiting)
    jitter.insert(packet(3), arrival: now + .milliseconds(20))
    #expect(jitter.pop() == .packet(packet(2)))
}

@Test(.timeLimit(.minutes(1))) func playbackClockSleepsUntilAudioAndRestartsAfterStarvationAndHold() async throws {
    let receiver = try RTPAudioSession(), peer = try UDPSocket()
    defer { peer.close() }
    let media = try AudioSDP.parameters(in: AudioSDP.offer(address: "127.0.0.1", port: peer.localPort, codecs: [.pcma]))
    try await receiver.start(remote: media)
    try await peer.connect(host: "127.0.0.1", port: receiver.localPort)
    #expect(await !receiver.isPlayoutScheduled)

    func sendBurst(_ start: UInt16) async throws {
        let frames = await receiver.audioFrames()
        for index in start..<(start + 3) {
            let packet = RTPPacket(payloadType: 8, sequenceNumber: index, timestamp: UInt32(index) * 160,
                                   ssrc: 123, payload: Data(repeating: 0x80, count: 160))
            try await peer.send(packet.encoded())
        }
        let first = await frames.first(where: { _ in true })
        #expect(first?.count == 960)
    }
    try await sendBurst(0)
    let deadline = ContinuousClock.now + .seconds(1)
    while await receiver.isPlayoutScheduled, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await !receiver.isPlayoutScheduled)
    try await sendBurst(3)
    await receiver.setHeld(true)
    #expect(await !receiver.isPlayoutScheduled)
    await receiver.setHeld(false)
    #expect(await !receiver.isPlayoutScheduled)
    try await sendBurst(6)
    await receiver.stop()
    #expect(await !receiver.isPlayoutScheduled)
}

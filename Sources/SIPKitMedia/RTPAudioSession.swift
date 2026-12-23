import Foundation
import SIPKit

public actor RTPAudioSession {
    public nonisolated let localPort: UInt16
    private var subscribers: [UUID: AsyncStream<[Float]>.Continuation] = [:]
    private let socket: UDPSocket
    private let controlSocket: UDPSocket
    private var codec: RTPVoiceCodec
    private let opusConfiguration: OpusConfiguration
    private var codecConfiguration: OpusConfiguration
    private var remote: AudioMediaParameters?
    private var receiveTask: Task<Void, Never>?
    private var playoutTask: Task<Void, Never>?
    private var controlTask: Task<Void, Never>?
    private var reportTask: Task<Void, Never>?
    private var statistics = RTPReceptionStatistics()
    private var sentPackets: UInt32 = 0, sentOctets: UInt32 = 0
    /// Counts for the current RTP sources. A media restart may reset either counter.
    public var packetCounts: (sent: UInt32, received: UInt32) { (sentPackets, statistics.received) }
    private var lastSentTimestamp: UInt32 = 0
    private var lastSentAt: TimeInterval = 0
    private var lastSR: (ssrc: UInt32, middle: UInt32, arrivedAt: TimeInterval)?
    private var remoteSSRC: UInt32?
    private var candidateSource: (packet: RTPPacket, samples: Int, arrival: ContinuousClock.Instant, uptime: TimeInterval)?
    private let cname = UUID().uuidString + "@sipkit.invalid"
    private var stopped = false
    private var starting = false
    private var mediaGeneration = UUID()
    private var jitter = RTPJitterBuffer()
    private var decodedSamples: [Float] = []
    private var sequence = UInt16.random(in: .min ... .max)
    private var timestamp = UInt64(UInt32.random(in: .min ... .max))
    private var nextEvent: (timestamp: UInt64, deadline: ContinuousClock.Instant)?
    private var ssrc = UInt32.random(in: 1 ... .max)
    package nonisolated let muteState: AudioMuteState
    private var held = false
    private var nextMarker = true
    private var transmittingTelephoneEvent = false
    private var sendingDigits = false

    public init(ipv6: Bool = true, configuration: OpusConfiguration = .init(),
                muteState: AudioMuteState = AudioMuteState()) throws {
        self.muteState = muteState
        let sockets = try Self.makeSockets(ipv6: ipv6)
        socket = sockets.0; controlSocket = sockets.1; localPort = sockets.0.localPort
        opusConfiguration = configuration
        codecConfiguration = configuration
        codec = try RTPVoiceCodec(codec: .opus, configuration: configuration)
    }
    package init(ipv6: Bool, configuration: OpusConfiguration = .init(), initiallyMuted: Bool) throws {
        try self.init(ipv6: ipv6, configuration: configuration, muteState: AudioMuteState(muted: initiallyMuted))
    }
    public func start(remote: AudioMediaParameters) async throws {
        guard !stopped, !starting else { throw SIPKitError.invalidState("Media is stopped or negotiation is already in progress") }
        guard self.remote != remote else { return }
        var configuration = opusConfiguration
        configuration.bitrate = min(configuration.bitrate, Int32(remote.maximumAverageBitrate ?? Int(configuration.bitrate)))
        configuration.inBandFEC = configuration.inBandFEC && remote.inBandFEC
        let newCodec = try RTPVoiceCodec(codec: remote.codec, configuration: configuration)
        let previous = self.remote
        starting = true; mediaGeneration = UUID(); defer { starting = false }
        // Disable both send paths until the RTP and RTCP destinations are committed together.
        self.remote = nil
        resetPlayout()
        if !["0.0.0.0", "::"].contains(remote.address) {
            try await socket.connect(host: remote.address, port: remote.port)
            guard !stopped else { throw CancellationError() }
            try await controlSocket.connect(host: remote.rtcpAddress, port: remote.rtcpPort)
            guard !stopped else { throw CancellationError() }
        }
        codecConfiguration = configuration
        codec = newCodec
        if previous?.codec.clockRate != remote.codec.clockRate {
            ssrc = UInt32.random(in: 1 ... .max); sequence = UInt16.random(in: .min ... .max)
            timestamp = UInt64(UInt32.random(in: .min ... .max)); nextEvent = nil
            sentPackets = 0; sentOctets = 0
        }
        jitter = RTPJitterBuffer(clockRate: remote.codec.clockRate)
        self.remote = remote; nextMarker = true
        statistics = RTPReceptionStatistics(clockRate: remote.codec.clockRate); lastSR = nil; remoteSSRC = nil; candidateSource = nil
        if receiveTask == nil { receiveTask = Task { [weak self, socket] in
            for await data in socket.datagrams { guard !Task.isCancelled else { break }; await self?.receive(data) }
        } }
        if controlTask == nil { controlTask = Task { [weak self, controlSocket] in
            for await data in controlSocket.datagrams { guard !Task.isCancelled else { break }; await self?.receiveControl(data) }
        } }
        if reportTask == nil { reportTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Double.random(in: 2.5...7.5))) } catch { return }
                await self?.sendControl()
            }
        } }
    }
    public func audioFrames() -> AsyncStream<[Float]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(8))
        if stopped { continuation.finish(); return stream }
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        return stream
    }
    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
    private func publish(_ frame: [Float]) { for subscriber in subscribers.values { subscriber.yield(frame) } }
    public func setMuted(_ value: Bool) { muteState.setMuted(value) }
    public func setHeld(_ value: Bool) {
        guard held != value else { return }
        // A suspended keypad task must observe a hold even if the call resumes before its next packet.
        if value { mediaGeneration = UUID() }
        held = value; nextMarker = true; resetPlayout()
    }
    public func send(samples: [Float]) async throws {
        guard !starting else { return }
        guard let remote, !stopped else { throw SIPKitError.invalidState("RTP session has no remote media") }
        guard !held, remote.direction == .sendrecv || remote.direction == .recvonly else { return }
        guard samples.count == 960 else { throw OpusError.invalidFrameSize(samples.count) }
        // Each telephone-event packet occupies one outgoing audio frame on this SSRC.
        guard !transmittingTelephoneEvent else { return }
        let payload = try codec.encode(muteState.isMuted ? [Float](repeating: 0, count: 960) : samples)
        let packet = RTPPacket(payloadType: remote.payloadType, marker: nextMarker, sequenceNumber: sequence,
            timestamp: UInt32(truncatingIfNeeded: timestamp), ssrc: ssrc, payload: payload)
        sequence &+= 1; timestamp &+= UInt64(remote.codec.clockRate / 50); nextMarker = false
        try await transmit(packet, audioTimestamp: packet.timestamp)
    }
    /// Sends one RTP telephone event in place of outgoing microphone audio. The default tone lasts 200 ms.
    public func sendDTMF(_ digit: Character, durationMilliseconds: Int = 200) async throws {
        guard !sendingDigits else { throw SIPKitError.invalidState("A DTMF sequence is in progress") }
        sendingDigits = true; defer { sendingDigits = false }
        try await performDTMF(digit, durationMilliseconds: durationMilliseconds)
    }
    /// Sends 200 ms keypad tones with at least 50 ms between the end of one tone and the start of the next.
    /// Returns when the last end packet has been sent.
    public func sendDTMFSequence(_ text: String) async throws {
        let digits = text.filter { !$0.isWhitespace }
        guard !sendingDigits, !digits.isEmpty, digits.count <= 256,
              digits.allSatisfy({ "0123456789*#ABCD".contains($0) }) else { throw SIPKitError.invalidState("Invalid or overlapping DTMF sequence") }
        guard let remote, remote.telephoneEventPayloadType != nil,
              digits.allSatisfy({ digit in
                  guard let event = try? TelephoneEvent(digit: digit, ended: false, duration: 0) else { return false }
                  return remote.telephoneEventCodes.contains(event.event)
              }) else { throw SIPKitError.invalidState("A DTMF digit is not supported by the peer") }
        sendingDigits = true; defer { sendingDigits = false }
        let generation = mediaGeneration
        for digit in digits {
            guard generation == mediaGeneration else { throw CancellationError() }
            try await performDTMF(digit, durationMilliseconds: 200)
        }
    }
    private func performDTMF(_ digit: Character, durationMilliseconds: Int) async throws {
        guard let remote, let payload = remote.telephoneEventPayloadType,
              (40...1000).contains(durationMilliseconds), canSendEvents else { throw SIPKitError.invalidState("DTMF is unavailable") }
        let requested = try TelephoneEvent(digit: digit, ended: false, duration: 0)
        guard remote.telephoneEventCodes.contains(requested.event) else {
            throw SIPKitError.invalidState("The DTMF digit is not supported by the peer")
        }
        let generation = mediaGeneration
        let clock = ContinuousClock()
        if let nextEvent { try await clock.sleep(until: nextEvent.deadline) }
        let frameMS = 20, pauseMS = 50, endRepeats = 2
        let frames = (durationMilliseconds + frameMS - 1) / frameMS
        let audioRate = UInt64(remote.codec.clockRate)
        let ticksPerFrame = UInt64(frameMS) * audioRate / 1_000
        let start = max(timestamp, nextEvent?.timestamp ?? 0)
        let eventTimestamp = UInt32(truncatingIfNeeded: start * UInt64(remote.telephoneEventClock) / audioRate)
        var nextPacketTime = clock.now
        defer { transmittingTelephoneEvent = false }
        for index in 0..<(frames + endRepeats) {
            if index > 0 { try await clock.sleep(until: nextPacketTime) }
            try Task.checkCancellation()
            guard canSendEvents, mediaGeneration == generation else { throw CancellationError() }
            let sentAt = clock.now
            nextPacketTime = sentAt + .milliseconds(frameMS)
            let offsetMS = index * frameMS
            let reportedMS = min(offsetMS + frameMS, durationMilliseconds)
            let duration = UInt16(reportedMS * Int(remote.telephoneEventClock) / 1_000)
            let event = try TelephoneEvent(digit: digit, ended: index >= frames - 1, duration: duration)
            let packet = RTPPacket(payloadType: payload, marker: index == 0, sequenceNumber: sequence,
                                   timestamp: eventTimestamp, ssrc: ssrc, payload: event.encoded)
            if index == 0 {
                transmittingTelephoneEvent = true
                nextMarker = true
            }
            // Reserve a media frame for each transmission, including repeated end packets.
            let position = start + UInt64(index) * ticksPerFrame
            timestamp = position + ticksPerFrame
            sequence &+= 1
            if index < frames {
                // Keep the interdigit pause on both clocks even with no capture or two separate keypad requests.
                let nextStartMS = max(reportedMS + pauseMS, (index + 1 + endRepeats) * frameMS)
                nextEvent = (start + UInt64(nextStartMS) * audioRate / 1_000,
                             sentAt + .milliseconds(nextStartMS - offsetMS))
            }
            try await transmit(packet, audioTimestamp: UInt32(truncatingIfNeeded: position))
        }
    }
    private func transmit(_ packet: RTPPacket, audioTimestamp: UInt32) async throws {
        let generation = mediaGeneration
        try await socket.send(packet.encoded())
        guard mediaGeneration == generation else { return }
        sentPackets &+= 1; sentOctets &+= UInt32(packet.payload.count)
        lastSentTimestamp = audioTimestamp; lastSentAt = ProcessInfo.processInfo.systemUptime
    }
    private var canSendEvents: Bool {
        !stopped && !starting && !held && (remote?.direction == .sendrecv || remote?.direction == .recvonly)
    }
    public func stop() async {
        guard !stopped else { return }
        stopped = true; mediaGeneration = UUID()
        receiveTask?.cancel(); receiveTask = nil; resetPlayout()
        controlTask?.cancel(); controlTask = nil; reportTask?.cancel(); reportTask = nil
        await sendControl(bye: true)
        controlSocket.close()
        socket.close(); for subscriber in subscribers.values { subscriber.finish() }; subscribers.removeAll()
        remote = nil
    }
    private func receive(_ data: Data) {
        guard !held, !stopped, let remote, remote.direction == .sendrecv || remote.direction == .sendonly,
              let packet = try? RTPPacket(data: data) else { return }
        if packet.payloadType == remote.telephoneEventPayloadType {
            if remoteSSRC == packet.ssrc, packet.payload.count >= 4 {
                statistics.receive(packet, arrival: ProcessInfo.processInfo.systemUptime, measureJitter: false)
            }
            return
        }
        guard packet.payloadType == remote.payloadType, let samples = try? codec.packetSamples(packet.payload) else { return }
        let arrival = ContinuousClock.now, uptime = ProcessInfo.processInfo.systemUptime
        if let remoteSSRC, remoteSSRC != packet.ssrc {
            guard let candidate = candidateSource, candidate.packet.ssrc == packet.ssrc,
                  candidate.packet.sequenceNumber &+ 1 == packet.sequenceNumber,
                  candidate.arrival.duration(to: arrival) <= .milliseconds(160) else {
                candidateSource = (packet, samples, arrival, uptime); return
            }
            // A PBX may replace its media source during a transfer without changing
            // the SDP endpoint. Require two consecutive packets before switching.
            guard let replacement = try? RTPVoiceCodec(codec: remote.codec, configuration: codecConfiguration) else { return }
            codec = replacement; resetPlayout(); statistics = RTPReceptionStatistics(clockRate: remote.codec.clockRate); lastSR = nil
            // Keep the first packet of the confirmed source, including its original arrival time.
            statistics.receive(candidate.packet, arrival: candidate.uptime)
            jitter.insert(candidate.packet, frameSamples: candidate.samples, arrival: candidate.arrival)
        }
        remoteSSRC = packet.ssrc; candidateSource = nil
        statistics.receive(packet, arrival: uptime)
        jitter.insert(packet, frameSamples: samples, arrival: arrival)
        schedulePlayoutIfReady()
    }

    var isPlayoutScheduled: Bool { playoutTask != nil }

    private func schedulePlayoutIfReady() {
        // No 20 ms wakeups while held, waiting for initial RTP or starved after silence.
        guard !isPlayoutScheduled, jitter.readyForPlayout else { return }
        playoutTask = Task { [weak self] in
            let clock = ContinuousClock(); var deadline = clock.now
            while !Task.isCancelled {
                deadline += .milliseconds(20)
                do { try await clock.sleep(until: deadline) } catch { break }
                let now = clock.now
                let lateness = deadline.duration(to: now)
                let stalled = lateness > .milliseconds(80)
                if stalled { deadline = now }
                await self?.playout(at: now, afterStall: stalled ? lateness : nil)
            }
        }
    }
    private func resetPlayout() {
        playoutTask?.cancel(); playoutTask = nil; candidateSource = nil
        jitter.reset(); decodedSamples.removeAll(keepingCapacity: true)
    }
    private func playout(at now: ContinuousClock.Instant, afterStall lateness: Duration?) {
        guard !Task.isCancelled, !stopped, !held, let remote,
              remote.direction == .sendrecv || remote.direction == .sendonly else { return }
        defer {
            if !jitter.readyForPlayout && decodedSamples.isEmpty {
                playoutTask?.cancel(); playoutTask = nil
            }
        }
        if let lateness, jitter.recoverAfterStall(at: now, lateness: lateness) {
            decodedSamples.removeAll(keepingCapacity: true)
        }
        for _ in 0..<8 where decodedSamples.count < 960 {
            let item = jitter.pop()
            do {
                switch item {
                case .waiting:
                    guard !decodedSamples.isEmpty else { return }
                    decodedSamples += Array(repeating: 0, count: 960 - decodedSamples.count)
                case .packet(let packet): decodedSamples += try codec.decode(packet.payload, frameSamples: jitter.lastFrameSamples)
                case .lost:
                    if let next = jitter.nextPacket {
                        decodedSamples += try codec.decode(next.payload, frameSamples: jitter.lastFrameSamples, fec: true)
                    } else { decodedSamples += try codec.decode(nil, frameSamples: jitter.lastFrameSamples) }
                }
            } catch {
                let duration = jitter.lastFrameSamples
                let silenceCount = duration * 48_000 / Int(remote.codec.clockRate)
                decodedSamples += (try? codec.decode(nil, frameSamples: duration)) ?? [Float](repeating: 0, count: silenceCount)
            }
        }
        if decodedSamples.count >= 960 {
            publish(Array(decodedSamples.prefix(960))); decodedSamples.removeFirst(960)
        }
    }
    private func receiveControl(_ data: Data) {
        guard let packets = try? RTCPPacket.parseCompound(data) else { return }
        for packet in packets {
            if case .senderReport(let source, let ntp, _, _, _, _) = packet {
                lastSR = (source, UInt32(truncatingIfNeeded: ntp >> 16), ProcessInfo.processInfo.systemUptime)
            }
        }
    }
    private func sendControl(bye: Bool = false) async {
        guard !starting, let remote, !["0.0.0.0", "::"].contains(remote.address) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let applicable = lastSR.flatMap { statistics.ssrc == $0.ssrc ? $0 : nil }
        let delay = applicable.map { UInt32(clamping: Int64(max(0, now - $0.arrivedAt) * 65_536)) } ?? 0
        let reports = statistics.report(lastSR: applicable?.middle ?? 0, delay: delay).map { [$0] } ?? []
        let report: RTCPPacket
        if sentPackets > 0 {
            let projected = lastSentTimestamp &+ UInt32(truncatingIfNeeded: UInt64(max(0, now - lastSentAt) * Double(remote.codec.clockRate)))
            report = .senderReport(ssrc: ssrc, ntp: RTCPPacket.ntpTimestamp(Date()), rtpTimestamp: projected,
                                   packetCount: sentPackets, octetCount: sentOctets, reports: reports)
        } else { report = .receiverReport(ssrc: ssrc, reports: reports) }
        var packets = [report, .sourceDescription(ssrc: ssrc, cname: cname)]
        if bye { packets.append(.bye(sources: [ssrc])) }
        if let encoded = try? packets.reduce(into: Data(), { $0.append(try $1.encoded()) }) { try? await controlSocket.send(encoded) }
    }
    private static func makeSockets(ipv6: Bool) throws -> (UDPSocket, UDPSocket) {
        for _ in 0..<32 {
            let rtp = try UDPSocket(ipv6: ipv6)
            guard rtp.localPort % 2 == 0, rtp.localPort < 65535 else { rtp.close(); continue }
            do { return (rtp, try UDPSocket(port: rtp.localPort + 1, ipv6: ipv6)) }
            catch { rtp.close() }
        }
        throw RTPError.socketPairUnavailable
    }
    deinit {
        receiveTask?.cancel(); playoutTask?.cancel(); controlTask?.cancel(); reportTask?.cancel()
        socket.close(); controlSocket.close(); for subscriber in subscribers.values { subscriber.finish() }
    }
}

/// Compatibility name retained for existing Opus-only integrations.
public typealias OpusRTPSession = RTPAudioSession

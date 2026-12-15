import Foundation
import SIPKit
import SIPKitMedia
import SIPKitPhone
import Testing

private actor PhoneTransport: SIPTransport {
    nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
    private let incoming: AsyncThrowingStream<SIPMessage, Error>.Continuation
    private var sent: [SIPMessage] = []
    init() { (messages, incoming) = AsyncThrowingStream.makeStream() }
    func connect() -> SIPConnectionInfo { .init(localAddress: "127.0.0.1", localPort: 50610) }
    func send(_ message: SIPMessage) { sent.append(message) }
    var sentCount: Int { sent.count }
    private(set) var closed = false
    func close() { closed = true; incoming.finish() }
    func inject(_ message: SIPMessage) { incoming.yield(message) }
    func reply(to request: SIPMessage, status: Int = 200, body: Data = Data()) {
        var response = SIPMessage(.response(status: status, reason: "Test"), headers: request.headers.filter {
            ["via", "from", "to", "call-id", "cseq"].contains($0.name.lowercased())
        }, body: body)
        if request.method == "INVITE", let to = request["To"], !to.contains(";tag=") { response["To"] = to + ";tag=peer" }
        if request.method == "REGISTER" {
            if (200...299).contains(status), request["Expires"] != "0" {
                response["Contact"] = request["Contact"]
            }
        } else {
            response["Contact"] = "<sip:test@127.0.0.1:5061;transport=tls>"
        }
        response["Expires"] = "300"
        if !body.isEmpty { response["Content-Type"] = "application/sdp" }
        incoming.yield(response)
    }
    func next(_ index: Int) async throws -> SIPMessage {
        let deadline = ContinuousClock.now + .seconds(2)
        while index >= sent.count {
            guard ContinuousClock.now < deadline else { throw SIPKitError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
        return sent[index]
    }
}

@Test(.timeLimit(.minutes(1)), arguments: AudioCodec.allCases) @MainActor
func phoneAPIHandlesMediaAndRetainsTheCallKitHandle(_ codec: AudioCodec) async throws {
    let transport = PhoneTransport()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com", codec: codec)
    let phone = SIPPhone(account: account, transportFactory: { transport })
    var events = phone.events.makeAsyncIterator()
    let registering = Task { try await phone.register() }
    let registration = try await transport.next(0)
    await transport.reply(to: registration); try await registering.value
    let id = UUID()
    #expect(try await phone.call("sip:test@example.com", id: id) == id)
    let invite = try await transport.next(1)
    let offer = try SessionDescription(data: invite.body)
    #expect(try AudioSDP.parameters(in: offer).codec == codec)
    let endpoint = try UDPSocket(ipv6: true)
    defer { endpoint.close() }
    try await endpoint.connect(host: "127.0.0.1", port: offer.media[0].port)
    let answer = try AudioSDP.answer(to: offer, address: "127.0.0.1", port: endpoint.localPort, codecs: [codec])
    await transport.reply(to: invite, body: try answer.encoded())
    #expect(try await transport.next(2).method == "ACK")
    while let event = await events.next() {
        if case .callChanged(let call) = event, call.phase == .active {
            #expect(call.id == id); break
        }
    }
    #expect(await phone.negotiatedCodec(for: id) == codec)
    await #expect(throws: SIPKitError.self) { try await phone.call("sip:test@example.com", id: id) }
    // A duplicate Start must not replace/remove the established media session.
    var packets = endpoint.datagrams.makeAsyncIterator()
    let firstDigit = Task { try await phone.sendDTMF("1", callID: id) }
    let firstPacket = try RTPPacket(data: #require(await packets.next()))
    #expect(firstPacket.marker && firstPacket.payload.first == 1)
    let secondDigit = Task { try await phone.sendDTMF("2", callID: id) }
    try await firstDigit.value; try await secondDigit.value
    var starts: [RTPPacket] = []
    var secondEndPackets = 0
    while secondEndPackets < 3 {
        let packet = try RTPPacket(data: #require(await packets.next()))
        if packet.marker { starts.append(packet) }
        if packet.payload.count == 4, packet.payload[0] == 2, packet.payload[1] & 0x80 != 0 {
            secondEndPackets += 1
        }
    }
    #expect(starts.compactMap { $0.payload.first } == [2])
    let second = try #require(starts.first)
    #expect(second.timestamp &- firstPacket.timestamp == codec.clockRate / 4)
    let hangingUp = Task { try await phone.hangUp(id) }
    let bye = try await transport.next(3); #expect(bye.method == "BYE")
    await transport.reply(to: bye); try await hangingUp.value
    await phone.disconnect()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func concurrentRecoveryRelocatesEachLiveCallOnlyOnce() async throws {
    final class Connections: @unchecked Sendable {
        let first = PhoneTransport(), replacement = PhoneTransport()
        private let lock = NSLock()
        private var opened = 0
        func next() -> PhoneTransport {
            lock.withLock { opened += 1; return opened == 1 ? first : replacement }
        }
        var count: Int { lock.withLock { opened } }
    }
    let connections = Connections()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com", codec: .pcmu)
    let phone = SIPPhone(account: account, transportFactory: { connections.next() })
    let peer = try RTPAudioSession()
    var events = phone.events.makeAsyncIterator()
    let dialing = Task { try await phone.call("sip:test@example.com") }
    let registration = try await connections.first.next(0)
    await connections.first.reply(to: registration)
    let id = try await dialing.value
    let initial = try await connections.first.next(1)
    let firstOffer = try SessionDescription(data: initial.body)
    let firstAnswer = try AudioSDP.answer(to: firstOffer, address: "127.0.0.1", port: peer.localPort)
    await connections.first.reply(to: initial, body: try firstAnswer.encoded())
    while let event = await events.next() {
        if case .callChanged(let call) = event, call.phase == .active { break }
    }
    try await phone.setMuted(true, callID: id)
    let firstRecovery = Task { try await phone.recoverConnection() }
    let replacement = connections.replacement
    let registerAgain = try await replacement.next(0)
    let secondRecovery = Task { try await phone.recoverConnection() }
    await replacement.reply(to: registerAgain)
    let reinvite = try await replacement.next(1)
    let offer = try SessionDescription(data: reinvite.body)
    #expect(reinvite["Call-ID"] == initial["Call-ID"])
    #expect(offer.media[0].port != firstOffer.media[0].port)
    let answer = try AudioSDP.answer(to: offer, address: "127.0.0.1", port: peer.localPort)
    await replacement.reply(to: reinvite, body: try answer.encoded())
    try await firstRecovery.value; try await secondRecovery.value
    #expect(try await replacement.next(2).method == "ACK")
    #expect(connections.count == 2)
    #expect(await phone.negotiatedCodec(for: id) == .pcmu)
    await phone.disconnect(); await peer.stop()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func aRejectedSecondCallRestoresTheCallSIPPhoneAutomaticallyHeld() async throws {
    let transport = PhoneTransport()
    let configuration = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com", codec: .pcmu)
    let phone = SIPPhone(account: configuration, transportFactory: { transport })
    var events = phone.events.makeAsyncIterator()
    let remote = try RTPAudioSession()
    func answer(_ invite: SIPMessage) async throws {
        let offer = try SessionDescription(data: invite.body)
        let answer = try AudioSDP.answer(to: offer, address: "127.0.0.1", port: remote.localPort)
        await transport.reply(to: invite, body: try answer.encoded())
    }
    let first = Task { try await phone.call("sip:first@example.com") }
    await transport.reply(to: try await transport.next(0))
    let firstID = try await first.value
    try await answer(transport.next(1))
    while let event = await events.next() {
        if case .callChanged(let call) = event, call.id == firstID, call.phase == .active { break }
    }
    let second = Task { try await phone.call("sip:second@example.com") }
    let hold = try await transport.next(3)
    #expect(try AudioSDP.parameters(in: SessionDescription(data: hold.body)).direction == .sendonly)
    try await answer(hold)
    _ = try await second.value
    let secondInvite = try await transport.next(5)
    await transport.reply(to: secondInvite, status: 486)
    #expect(try await transport.next(6).method == "ACK")
    let resume = try await transport.next(7)
    #expect(resume["Call-ID"] == hold["Call-ID"])
    #expect(try AudioSDP.parameters(in: SessionDescription(data: resume.body)).direction == .sendrecv)
    try await answer(resume)
    _ = try await transport.next(8)
    let deadline = ContinuousClock.now + .seconds(2)
    while phone.focusedCallID != firstID, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(phone.focusedCallID == firstID)
    #expect(phone.calls.count == 1 && phone.calls.first?.localHeld == false)
    await phone.disconnect(); await remote.stop()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func recoveryPreservesARingingCallWithoutStartingAudio() async throws {
    let transport = PhoneTransport()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com")
    let phone = SIPPhone(account: account, transportFactory: { transport })
    var events = phone.events.makeAsyncIterator()
    let registration = Task { try await phone.register() }
    await transport.reply(to: try await transport.next(0))
    try await registration.value
    let invite = try SIPMessage(.request(method: "INVITE", uri: SIPURI("sip:test@example.com")), headers: [
        .init("Via", "SIP/2.0/TLS 192.0.2.20:5061;branch=z9hG4bK-1"),
        .init("From", "<sip:peer@example.com>;tag=123"), .init("To", "<sip:test@example.com>"),
        .init("Call-ID", "ringing@example.com"), .init("CSeq", "1 INVITE"),
        .init("Contact", "<sip:peer@192.0.2.20:5061;transport=tls>")
    ])
    await transport.inject(invite)
    while let event = await events.next() {
        if case .callChanged(let call) = event, call.phase == .incoming { break }
    }
    let call = try #require(phone.calls.first)
    try await phone.ring(call.id)
    try await phone.recoverConnection()
    #expect(await !transport.closed)
    #expect(phone.calls.first?.id == call.id)
    try await phone.reject(call.id)
    #expect(try await transport.next(3).status == 486)
    await phone.disconnect()
    #expect(await transport.closed)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func cancelledDialDuringRegistrationNeverStartsMediaOrSendsInvite() async throws {
    let transport = PhoneTransport()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com")
    let phone = SIPPhone(account: account, transportFactory: { transport })
    let dial = Task { try await phone.call("sip:peer@example.com") }
    let registration = try await transport.next(0)
    dial.cancel()
    await transport.reply(to: registration)
    await #expect(throws: CancellationError.self) { try await dial.value }
    #expect(await transport.sentCount == 1)
    #expect(phone.focusedCallID == nil && phone.calls.isEmpty)
    await phone.disconnect()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func resumingACallHoldsTheOtherCallAndMovesAudioOnlyAfterSuccess() async throws {
    let wire = PhoneTransport()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com", codec: .pcma)
    let phone = SIPPhone(account: account, transportFactory: { wire })
    let first = UUID(), second = UUID()
    let firstPeer = try RTPAudioSession(), secondPeer = try RTPAudioSession()

    func answer(_ index: Int, _ id: UUID, held: Bool, reject: Bool = false) async throws {
        let request = try await wire.next(index)
        try #require(request.method == "INVITE" && request["Call-ID"] == SIPClient.dialogID(for: id))
        let offer = try SessionDescription(data: request.body)
        #expect(try AudioSDP.parameters(in: offer).direction == (held ? .sendonly : .sendrecv))
        let port = id == first ? firstPeer.localPort : secondPeer.localPort
        let response = try AudioSDP.answer(to: offer, address: "127.0.0.1", port: port)
        await wire.reply(to: request, status: reject ? 488 : 200, body: reject ? Data() : try response.encoded())
        #expect(try await wire.next(index + 1).method == "ACK")
        if !reject {
            for await event in phone.events {
                if case .callChanged(let call) = event, call.id == id, call.phase == .active, call.localHeld == held { return }
            }
            Issue.record("Call state stream ended during focus change")
        }
    }

    let dialFirst = Task { try await phone.call("sip:one@example.com", id: first) }
    await wire.reply(to: try await wire.next(0))
    _ = try await dialFirst.value
    try await answer(1, first, held: false)
    let dialSecond = Task { try await phone.call("sip:two@example.com", id: second) }
    try await answer(3, first, held: true)
    _ = try await dialSecond.value
    try await answer(5, second, held: false)
    #expect(phone.focusedCallID == second)
    let switchBack = Task { try await phone.setHeld(false, callID: first) }
    try await answer(7, second, held: true)
    try await answer(9, first, held: false)
    try await switchBack.value
    #expect(phone.focusedCallID == first)
    #expect(phone.calls.filter { !$0.localHeld }.map(\.id) == [first])
    await #expect(throws: SIPKitError.self) { try await phone.sendDTMF("1", callID: second) }

    let failedSwitch = Task { try await phone.focusCall(second) }
    try await answer(11, first, held: true)
    try await answer(13, second, held: false, reject: true)
    try await answer(15, first, held: false)
    await #expect(throws: SIPKitError.self) { try await failedSwitch.value }
    #expect(phone.focusedCallID == first)
    #expect(phone.calls.filter { !$0.localHeld }.map(\.id) == [first])
    await phone.disconnect()
    await firstPeer.stop()
    await secondPeer.stop()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func aSecondDialCannotDisplaceARingingCallBeforeItCanBeHeld() async throws {
    let wire = PhoneTransport()
    let account = try SIPPhoneAccount(username: "test", password: "test", domain: "example.com")
    let phone = SIPPhone(account: account, transportFactory: { wire })
    let dial = Task { try await phone.call("sip:one@example.com") }
    await wire.reply(to: try await wire.next(0))
    let first = try await dial.value
    let invite = try await wire.next(1)
    await wire.reply(to: invite, status: 180)
    for await event in phone.events {
        if case .callChanged(let call) = event, call.phase == .ringing { break }
    }
    await #expect(throws: SIPKitError.self) { try await phone.call("sip:two@example.com") }
    #expect(phone.focusedCallID == first)
    #expect(await wire.sentCount == 2)
    await phone.disconnect()
}

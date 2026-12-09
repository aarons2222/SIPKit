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
    func close() { incoming.finish() }
    func reply(to request: SIPMessage, body: Data = Data()) {
        var response = SIPMessage(.response(status: 200, reason: "OK"), headers: request.headers.filter {
            ["via", "from", "to", "call-id", "cseq"].contains($0.name.lowercased())
        }, body: body)
        if request.method == "INVITE" { response["To"] = (request["To"] ?? "") + ";tag=peer" }
        response["Contact"] = "<sip:test@127.0.0.1:5061;transport=tls>"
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
    let endpoint = try RTPAudioSession(ipv6: true)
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
    try await phone.sendDTMF("1", callID: id)
    let hangingUp = Task { try await phone.hangUp(id) }
    let bye = try await transport.next(3); #expect(bye.method == "BYE")
    await transport.reply(to: bye); try await hangingUp.value
    await phone.disconnect(); await endpoint.stop()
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

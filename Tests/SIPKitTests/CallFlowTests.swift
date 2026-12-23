import Foundation
import Testing
@testable import SIPKit

actor TestTransport: SIPTransport {
    nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
    private let continuation: AsyncThrowingStream<SIPMessage, Error>.Continuation
    private var sent: [SIPMessage] = []
    private var waiting: [Int: (CheckedContinuation<SIPMessage, Error>, Task<Void, Never>)] = [:]
    private let info: SIPConnectionInfo
    private var failingStatus: Int?
    private var pausedStatus: Int?
    private var closing: CheckedContinuation<Void, Never>?
    private var holdClose = false
    private var heldSend: CheckedContinuation<Void, Never>?
    private(set) var closed = false
    init(info: SIPConnectionInfo = .init(localAddress: "192.0.2.10", localPort: 50610)) {
        self.info = info; (messages, continuation) = AsyncThrowingStream.makeStream()
    }
    func connect() -> SIPConnectionInfo { info }
    func failConnection() { continuation.finish(throwing: SIPKitError.transport("test route change")) }
    func pauseNextResponse(_ status: Int) { pausedStatus = status }
    func resumeSend() { heldSend?.resume(); heldSend = nil }
    func failNextResponse(_ status: Int) { failingStatus = status }
    func send(_ message: SIPMessage) async throws {
        let index = sent.count; sent.append(message)
        if let (pending, timeout) = waiting.removeValue(forKey: index) { timeout.cancel(); pending.resume(returning: message) }
        if let failingStatus, message.status == failingStatus {
            self.failingStatus = nil; throw SIPKitError.transport("Write failed")
        }
        if message.status == pausedStatus, pausedStatus != nil {
            pausedStatus = nil
            await withCheckedContinuation { heldSend = $0 }
        }
    }
    func pauseClose() { holdClose = true }
    func resumeClose() { holdClose = false; closing?.resume(); closing = nil }
    func close() async {
        closed = true; continuation.finish()
        if holdClose { await withCheckedContinuation { closing = $0 } }
    }
    func inject(_ message: SIPMessage) { continuation.yield(message) }
    var count: Int { sent.count }
    func next(_ index: Int) async throws -> SIPMessage {
        if index < sent.count { return sent[index] }
        return try await withCheckedThrowingContinuation { pending in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await self?.expire(index)
            }
            waiting[index] = (pending, timeout)
        }
    }
    private func expire(_ index: Int) { waiting.removeValue(forKey: index)?.0.resume(throwing: SIPKitError.timedOut) }
}

private final class TestTransportSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [TestTransport]
    init(_ transports: [TestTransport]) { self.transports = transports }
    func next() -> TestTransport { lock.withLock { transports.removeFirst() } }
}

private func account(timeout: Duration = .seconds(2)) throws -> SIPAccount {
    var account = try SIPAccount(username: "100", password: "test-only-secret", domain: "example.com")
    account.transactionTimeout = timeout; return account
}
func reply(_ request: SIPMessage, status: Int = 200, body: Data = Data(), extra: [SIPHeader] = []) -> SIPMessage {
    var message = SIPMessage(.response(status: status, reason: "Test"), headers: request.headers.filter {
        ["via", "from", "to", "call-id", "cseq"].contains(SIPHeader.canonical($0.name))
    }, body: body)
    if status > 100, SIPClient.parameter("tag", in: message["To"] ?? "") == nil { message["To"] = (message["To"] ?? "") + ";tag=peer-tag" }
    if request.method == "REGISTER" {
        if (200...299).contains(status), request["Expires"] != "0",
           !extra.contains(where: { SIPHeader.canonical($0.name) == "contact" }) {
            message["Contact"] = request["Contact"]
        }
    } else {
        message["Contact"] = "<sip:200@192.0.2.20:5061;transport=tls>"
    }
    if !body.isEmpty { message["Content-Type"] = "application/sdp" }
    message.headers += extra; return message
}
private func incoming(callID: String = UUID().uuidString) throws -> SIPMessage {
    SIPMessage(.request(method: "INVITE", uri: try SIPURI("sip:100@example.com")), headers: [
        .init("Via", "SIP/2.0/TLS 192.0.2.20:5061;branch=z9hG4bK\(UUID().uuidString)"),
        .init("From", "\"Alice\" <sip:200@example.com>;tag=peer-tag"), .init("To", "<sip:100@example.com>"),
        .init("Call-ID", callID), .init("CSeq", "42 INVITE"),
        .init("Contact", "<sip:200@192.0.2.20:5061;transport=tls>"), .init("Content-Type", "application/sdp")
    ], body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded())
}
private func inDialog(_ method: String, invite: SIPMessage, to: String, sequence: UInt32) throws -> SIPMessage {
    var request = invite
    request.startLine = .request(method: method, uri: try SIPURI("sip:100@example.com")); request.body = Data()
    request["Via"] = "SIP/2.0/TLS 192.0.2.20:5061;branch=z9hG4bK\(UUID().uuidString)"
    request["CSeq"] = "\(sequence) \(method)"; request["To"] = to; request["Content-Type"] = nil
    return request
}
private func nextCall(_ phase: SIPCallPhase, events: inout AsyncStream<SIPEvent>.Iterator) async throws -> SIPCall {
    while let event = await events.next() { if case .callChanged(let call) = event, call.phase == phase { return call } }
    throw SIPKitError.invalidState("Event stream ended")
}

private func nextMedia(_ id: UUID, events: inout AsyncStream<SIPEvent>.Iterator) async throws -> AudioMediaParameters {
    while let event = await events.next() {
        if case .remoteMedia(let call, let description) = event, call == id {
            // This is also how the iOS app starts its media engine.
            return try AudioSDP.parameters(in: description)
        }
    }
    throw SIPKitError.invalidState("Event stream ended")
}

@Suite(.timeLimit(.minutes(1))) struct CallFlowTests {
    @Test func incomingMediaUsesOnlyTheAgreedPayloadsAtThePeerAddress() async throws {
        let peer = TestTransport()
        var configuration = try account(); configuration.codecs = [.pcma]
        let client = SIPClient(account: configuration, transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        var invite = try incoming()
        let offer = try AudioSDP.offer(address: "192.0.2.20", port: 42000)
        invite.body = try offer.encoded()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        var answer = try await client.audioAnswer(call.id, port: 41000)
        answer.media[0].formats = ["8"] // This endpoint declines telephone events.
        try await client.answer(call.id, description: answer)
        let media = try await nextMedia(call.id, events: &events)
        #expect(media.address == "192.0.2.20" && media.port == 42000)
        #expect(media.codec == .pcma && media.telephoneEventPayloadType == nil)
        #expect(await client.negotiatedCodec(for: call.id) == .pcma)
        await client.disconnect()
    }

    @Test func aRemoteReinviteCanChangeTheCodecOnAnOutgoingDialog() async throws {
        let peer = TestTransport()
        var configuration = try account(); configuration.codecs = [.pcma, .opus]
        let client = SIPClient(account: configuration, transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let offer = try await client.audioOffer(port: 41000)
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
        let invite = try await peer.next(0)
        let answer = try AudioSDP.answer(to: offer, address: "192.0.2.20", port: 42000, codecs: [.opus])
        let response = reply(invite, body: try answer.encoded())
        await peer.inject(response); _ = try await nextCall(.active, events: &events)
        #expect(await client.negotiatedCodec(for: id) == .opus)
        var change = try inDialog("INVITE", invite: invite, to: #require(invite["From"]), sequence: 77)
        change["From"] = response["To"]; change["Contact"] = response["Contact"]
        change["Content-Type"] = "application/sdp"
        change.body = try AudioSDP.offer(address: "192.0.2.30", port: 43000, codecs: [.opus, .pcma]).encoded()
        await peer.inject(change)
        let accepted = try await peer.next(2)
        #expect(accepted.status == 200)
        let media = try await nextMedia(id, events: &events)
        #expect(media.codec == .pcma && media.telephoneEventClock == 8_000)
        #expect(media.address == "192.0.2.30" && media.port == 43000)
        #expect(await client.negotiatedCodec(for: id) == .pcma)
        await client.disconnect()
    }

    @Test func failedAnswerWriteReleasesTheCallSlot() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        await peer.inject(try incoming()); let call = try await nextCall(.incoming, events: &events)
        let answer = try await client.audioAnswer(call.id, port: 41000)
        await peer.failNextResponse(200)
        await #expect(throws: SIPKitError.self) { try await client.answer(call.id, description: answer) }
        #expect(try await nextCall(.failed, events: &events).id == call.id)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func registrationUsesItsOwnContactAndNeverRenewsOnRemoval() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registering = Task { try await client.register() }
        let request = try await peer.next(0)
        let own = try #require(request["Contact"]).split(separator: ">")[0] + ">"
        var response = reply(request)
        response["Contact"] = "<sip:desk@192.0.2.33>;expires=0, " + own + ";expires=150"
        response["Expires"] = "1"
        await peer.inject(response); try await registering.value
        guard case .registered(let expiry) = await client.registrationState else { Issue.record("Expected a binding"); return }
        #expect((145...151).contains(expiry.timeIntervalSinceNow))
        let removal = Task { try await client.unregister() }
        let removing = try await peer.next(1)
        await peer.inject(reply(removing, status: 423, extra: [.init("Min-Expires", "600")]))
        await #expect(throws: SIPKitError.self) { try await removal.value }
        #expect(await peer.count == 2)
        await client.disconnect()
    }

    @Test func requiredExtensionsAreReportedBeforePresentingAnIncomingCall() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var invite = try incoming(); invite["Require"] = "100rel, timer"
        await peer.inject(invite)
        let response = try await peer.next(0)
        #expect(response.status == 420 && response["Unsupported"] == "100rel")
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func offerlessIncomingCallWaitsForMediaInACK() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite["Content-Type"] = nil
        invite.body = Data()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        let offer = try await client.audioAnswer(call.id, port: 41000)
        try await client.answer(call.id, description: offer)
        let response = try await peer.next(1)
        try #require(response.status == 200)
        #expect(try SessionDescription(data: response.body) == offer)
        #expect(await client.calls.first?.phase == .connecting)
        #expect(await client.negotiatedCodec(for: call.id) == nil)

        let to = try #require(response["To"])
        let wrongACK = try inDialog("ACK", invite: invite, to: to, sequence: 41)
        await peer.inject(wrongACK)
        var ack = try inDialog("ACK", invite: invite, to: to, sequence: 42)
        ack.body = try AudioSDP.answer(to: offer, address: "192.0.2.20", port: 42002).encoded()
        ack["Content-Type"] = "application/sdp"
        await peer.inject(ack)
        #expect(try await nextMedia(call.id, events: &events).port == 42002)
        let connected = try await nextCall(.active, events: &events)
        #expect(connected.id == call.id)
        await client.disconnect()
    }

    @Test func offerlessIncomingCallClosesIfACKHasNoAnswer() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite.body = Data()
        invite["Content-Type"] = nil
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
        let response = try await peer.next(1)
        let to = try #require(response["To"])
        await peer.inject(try inDialog("ACK", invite: invite, to: to, sequence: 42))
        let failed = try await nextCall(.failed, events: &events)
        #expect(failed.endReason == .failure("Invalid SDP answer in ACK"))
        let bye = try await peer.next(2)
        #expect(bye.method == "BYE")
        await peer.inject(reply(bye))
        await client.disconnect()
    }

    @Test func requiredTimerNegotiatesAndRenewsThroughAnUpdateWithoutSDP() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite["Require"] = "timer"
        invite["X"] = "90;refresher=UAC"
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
        let response = try await peer.next(1)
        #expect(response["Session-Expires"] == "90;refresher=uac")
        #expect(response["Require"] == "timer")
        let to = try #require(response["To"])
        await peer.inject(try inDialog("ACK", invite: invite, to: to, sequence: 42))
        _ = try await nextCall(.active, events: &events)

        var update = try inDialog("UPDATE", invite: invite, to: to, sequence: 43)
        update["Session-Expires"] = "180;refresher=uac"
        await peer.inject(update)
        let refreshed = try await peer.next(2)
        #expect(refreshed.status == 200 && refreshed.body.isEmpty)
        #expect(refreshed["Session-Expires"] == "180;refresher=uac")
        #expect(await client.calls.first?.phase == .active)
        await client.disconnect()
    }

    @Test func shortSessionIntervalCanBeRetriedWithoutPresentingTwoCalls() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite["Session-Expires"] = "60"
        await peer.inject(invite)
        let rejected = try await peer.next(0)
        #expect(rejected.status == 422 && rejected["Min-SE"] == "90")
        #expect(await client.calls.isEmpty)
        var retry = try inDialog("INVITE", invite: invite, to: try #require(invite["To"]), sequence: 43)
        retry.body = invite.body
        retry["Content-Type"] = "application/sdp"
        retry["Session-Expires"] = "90"
        await peer.inject(retry)
        _ = try await nextCall(.incoming, events: &events)
        #expect(await client.calls.count == 1)
        await client.disconnect()
    }

    @Test(arguments: [false, true])
    func outgoingTimerRetries422AndRefreshesAtHalfTheAgreedInterval(peerAllowsUpdate: Bool) async throws {
        let peer = TestTransport()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        let client = try SIPClient(account: account(), transportFactory: { peer }, sessionTimerSleep: { delay in
            if delay == .seconds(950) {
                var iterator = ticks.makeAsyncIterator()
                _ = await iterator.next()
            } else { try await Task.sleep(for: delay) }
        })
        defer { clock.finish() }
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let local = try AudioSDP.offer(address: "192.0.2.10", port: 41000)
        let remote = try AudioSDP.answer(to: local, address: "192.0.2.20", port: 42002).encoded()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: local)
        let invite = try await peer.next(0)
        #expect(invite["Supported"] == "timer" && invite["Session-Expires"] == "1800")
        await peer.inject(reply(invite, status: 422, extra: [.init("Min-SE", "1900")]))
        #expect(try await peer.next(1).method == "ACK")
        let retry = try await peer.next(2)
        #expect(retry.cseq?.number == 2 && retry["Min-SE"] == "1900" && retry["Session-Expires"] == "1900")
        var headers = [SIPHeader("Session-Expires", "1900;refresher=uac")]
        if peerAllowsUpdate { headers.append(.init("Allow", "INVITE, ACK, BYE, UPDATE")) }
        await peer.inject(reply(retry, body: remote, extra: headers))
        #expect(try await peer.next(3).method == "ACK")
        _ = try await nextCall(.active, events: &events)

        clock.yield(())
        let refresh = try await peer.next(4)
        #expect(refresh.method == (peerAllowsUpdate ? "UPDATE" : "INVITE"))
        #expect(refresh["Session-Expires"] == "1900;refresher=uac")
        #expect(refresh["Call-ID"] == invite["Call-ID"] && refresh.cseq?.number == 3)
        #expect(!peerAllowsUpdate || refresh.body.isEmpty)
        if peerAllowsUpdate {
            await peer.inject(reply(refresh, status: 405))
            let fallback = try await peer.next(5)
            #expect(fallback.method == "INVITE" && fallback.cseq?.number == 4)
            await peer.inject(reply(fallback, body: remote, extra: [.init("Session-Expires", "1900;refresher=uas")]))
            #expect(try await peer.next(6).method == "ACK")
        } else {
            await peer.inject(reply(refresh, body: remote, extra: [.init("Session-Expires", "1900;refresher=uas")]))
            #expect(try await peer.next(5).method == "ACK")
        }
        #expect(try await nextCall(.active, events: &events).id == id)
        await client.disconnect()
    }

    @Test func offerlessReinviteNegotiatesNewMediaOnlyAfterACK() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
        let answer = try await peer.next(1), to = try #require(answer["To"])
        #expect(try await nextMedia(call.id, events: &events).port == 40002)
        await peer.inject(try inDialog("ACK", invite: invite, to: to, sequence: 42))
        _ = try await nextCall(.active, events: &events)
        await peer.inject(try inDialog("INVITE", invite: invite, to: to, sequence: 43))
        let refresh = try await peer.next(2)
        try #require(refresh.status == 200)
        let offer = try SessionDescription(data: refresh.body)
        var ack = try inDialog("ACK", invite: invite, to: to, sequence: 43)
        ack["Content-Type"] = "application/sdp"
        ack.body = try AudioSDP.answer(to: offer, address: "192.0.2.20", port: 43002).encoded()
        await peer.inject(ack)
        #expect(try await nextMedia(call.id, events: &events).port == 43002)
        #expect(try await nextCall(.active, events: &events).id == call.id)
        await client.disconnect()
    }

    @Test func expirySendsByeWhenThePeerDoesNotRefresh() async throws {
        let peer = TestTransport()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        // The non-refresher ends a 90-second session min(32, 90 / 3) seconds early.
        let client = try SIPClient(account: account(), transportFactory: { peer }, sessionTimerSleep: { delay in
            if delay == .seconds(60) {
                var iterator = ticks.makeAsyncIterator()
                _ = await iterator.next()
            } else { try await Task.sleep(for: delay) }
        })
        defer { clock.finish() }
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite["Supported"] = "timer"
        invite["Session-Expires"] = "90;refresher=uac"
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
        let response = try await peer.next(1)
        await peer.inject(try inDialog("ACK", invite: invite, to: try #require(response["To"]), sequence: 42))
        _ = try await nextCall(.active, events: &events)
        clock.yield(())
        let bye = try await peer.next(2)
        #expect(bye.method == "BYE")
        await peer.inject(reply(bye))
        #expect(try await nextCall(.failed, events: &events).endReason == .failure("SIP session refresh expired"))
        await client.disconnect()
    }

    @Test func cancellingBeforeDialPreparationPreventsTheINVITE() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        let id = UUID()
        try await client.hangUp(id)
        await #expect(throws: CancellationError.self) {
            try await client.dial(SIPURI("sip:200@example.com"),
                                  offer: OpusSDP.offer(address: "192.0.2.10", port: 40000), id: id)
        }
        #expect(await peer.count == 0)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func ringingHasItsOwnDeadlineAfterTheFirstProvisional() async throws {
        var configuration = try account(timeout: .milliseconds(30))
        configuration.inviteRingingTimeout = .seconds(2)
        let peer = TestTransport(), client = SIPClient(account: configuration, transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, status: 180)); _ = try await nextCall(.ringing, events: &events)
        try await Task.sleep(for: .milliseconds(90))
        #expect(await client.calls.first?.phase == .ringing)
        try await client.hangUp(id)
        let cancel = try await peer.next(1); #expect(cancel.method == "CANCEL")
        await peer.inject(reply(cancel)); await peer.inject(reply(invite, status: 487))
        _ = try await nextCall(.ended, events: &events)
        await client.disconnect()
    }

    @Test func expiredRingingCancelsAndClosesALateSuccessfulAnswer() async throws {
        var configuration = try account(timeout: .milliseconds(100))
        configuration.inviteRingingTimeout = .milliseconds(40)
        let peer = TestTransport(), client = SIPClient(account: configuration, transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        _ = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0); await peer.inject(reply(invite, status: 180))
        _ = try await nextCall(.failed, events: &events)
        let cancel = try await peer.next(1); #expect(cancel.method == "CANCEL")
        await peer.inject(reply(cancel))
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        #expect(try await peer.next(2).method == "ACK")
        let bye = try await peer.next(3); #expect(bye.method == "BYE")
        await peer.inject(reply(bye))
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func ACKArrivingBeforeAnswerWriteCompletionDoesNotRegressCallState() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let invite = try incoming(); await peer.inject(invite); _ = try await peer.next(0)
        let call = try await nextCall(.incoming, events: &events)
        await peer.pauseNextResponse(200)
        let answering = Task {
            try await client.answer(call.id, description: OpusSDP.answer(to: SessionDescription(data: invite.body), address: "192.0.2.10", port: 40000))
        }
        let accepted = try await peer.next(1)
        _ = try await nextCall(.connecting, events: &events)
        await peer.inject(try inDialog("ACK", invite: invite, to: accepted["To"]!, sequence: 42))
        _ = try await nextCall(.active, events: &events)
        await peer.resumeSend(); try await answering.value
        let next = await events.next()
        if case .remoteMedia(let id, _) = next { #expect(id == call.id) }
        else { Issue.record("Answer completion published stale call state after ACK") }
        #expect(await client.calls.first?.phase == .active)
        await client.disconnect()
    }
    @Test func registrationAuthenticatesRefreshesCSeqAndUnregisters() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let first = try await peer.next(0)
        #expect(first.method == "REGISTER"); #expect(first["Contact"]?.contains("transport=tls") == true)
        await peer.inject(reply(first, status: 401, extra: [.init("WWW-Authenticate", "Digest realm=\"example.com\",nonce=\"nonce\",qop=\"auth\",algorithm=SHA-256")]))
        let second = try await peer.next(1)
        #expect(second.cseq?.number == first.cseq!.number + 1)
        #expect(second["Authorization"]?.contains("algorithm=SHA-256") == true)
        #expect(second["Call-ID"] == first["Call-ID"])
        await peer.inject(reply(second, extra: [.init("Expires", "60")]))
        try await registration.value
        let unregistration = Task { try await client.unregister() }
        let third = try await peer.next(2); #expect(third["Expires"] == "0")
        await peer.inject(reply(third)); try await unregistration.value
        await client.disconnect()
    }

    @Test func unregisterWaitsForAnInFlightRegistration() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let first = try await peer.next(0)
        let unregistering = Task { try await client.unregister() }
        try await Task.sleep(for: .milliseconds(10))
        #expect(await peer.count == 1)
        await peer.inject(reply(first)); try await registration.value
        let removal = try await peer.next(1); #expect(removal["Expires"] == "0")
        await peer.inject(reply(removal)); try await unregistering.value
        #expect(await client.registrationState == .unregistered)
        await client.disconnect()
    }

    @Test func retiringAccountRemovesItsBindingBeforeClosingTheConnection() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let registered = try await peer.next(0)
        await peer.inject(reply(registered)); try await registration.value

        let retirement = Task { try await client.retire() }
        let removal = try await peer.next(1)
        #expect(removal.method == "REGISTER" && removal["Expires"] == "0")
        #expect(removal["Contact"] == registered["Contact"])
        #expect(!(await peer.closed))
        await #expect(throws: SIPKitError.self) { try await client.register() }
        await #expect(throws: SIPKitError.self) { try await client.reconnect() }
        let duplicateRetirement = Task { try await client.retire() }
        await peer.inject(try incoming())
        #expect(try await peer.next(2).status == 480)
        await peer.inject(reply(removal)); try await retirement.value; try await duplicateRetirement.value
        #expect(await peer.closed)
        #expect(await client.registrationState == .unregistered)
        try await client.retire()
        await #expect(throws: SIPKitError.self) { try await client.connect() }
    }

    @Test func retiringAccountWaitsForRegistrationAlreadyInFlight() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let first = try await peer.next(0)
        let retirement = Task { try await client.retire() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(await peer.count == 1)
        await peer.inject(reply(first)); try await registration.value
        let removal = try await peer.next(1)
        #expect(removal.method == "REGISTER" && removal["Expires"] == "0")
        await peer.inject(reply(removal)); try await retirement.value
        #expect(await peer.closed)
        await #expect(throws: SIPKitError.self) { try await client.register() }
    }

    @Test func accountHandoffSendsOnlyOneRemovalOnTheExistingFlow() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let binding = try await peer.next(0)
        await peer.inject(reply(binding))
        try await registration.value

        let retirement = Task { try await client.retireForAccountSwitch() }
        let removal = try await peer.next(1)
        #expect(removal.method == "REGISTER" && removal["Expires"] == "0")
        #expect(removal["Contact"] == binding["Contact"])
        #expect(removal["Call-ID"] == binding["Call-ID"])
        await peer.inject(reply(removal, status: 401, extra: [
            .init("WWW-Authenticate", "Digest realm=\"example.com\", nonce=\"test-nonce\"")
        ]))
        try await retirement.value
        #expect(await peer.closed)
        #expect(await peer.count == 2)
        await #expect(throws: SIPKitError.self) { try await client.register() }
    }

    @Test func reconnectPreservesAnIncomingInviteOnTheExistingConnection() async throws {
        let first = TestTransport(), replacement = TestTransport()
        let connections = TestTransportSequence([first, replacement])
        let client = try SIPClient(account: account(), transportFactory: { connections.next() })
        var events = client.events.makeAsyncIterator()
        let registration = Task { try await client.register() }
        await first.inject(reply(try await first.next(0)))
        try await registration.value

        let invite = try incoming()
        await first.inject(invite)
        let original = try await nextCall(.incoming, events: &events)
        #expect(try await first.next(1).status == 100)
        let connection = await client.localConnection

        try await client.reconnect(preservingIncomingCalls: true)
        #expect(await client.localConnection == connection)
        #expect(await client.calls == [original])
        #expect(!(await first.closed))
        #expect(await replacement.count == 0)

        let answer = try await client.audioAnswer(original.id, port: 41000)
        try await client.answer(original.id, description: answer)
        let accepted = try await first.next(2)
        #expect(accepted.status == 200)
        await first.inject(try inDialog("ACK", invite: invite, to: #require(accepted["To"]), sequence: 42))
        #expect(try await nextCall(.active, events: &events).id == original.id)
        await client.disconnect()
    }

    @Test func retiringAnUnregisteredAccountPreventsLateRegistration() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.retire()
        await #expect(throws: SIPKitError.self) { try await client.register() }
        #expect(await peer.count == 0)
    }

    @Test func switchingAccountsRemovesOnlyThePreviousBinding() async throws {
        let oldPeer = TestTransport(), newPeer = TestTransport()
        let oldClient = try SIPClient(account: account(), transportFactory: { oldPeer })
        let newAccount = try SIPAccount(username: "200", password: "test-only-secret", domain: "example.com")
        let newClient = SIPClient(account: newAccount, transportFactory: { newPeer })
        var newEvents = newClient.events.makeAsyncIterator()

        let oldRegistration = Task { try await oldClient.register() }
        let oldBinding = try await oldPeer.next(0)
        await oldPeer.inject(reply(oldBinding)); try await oldRegistration.value

        let retirement = Task { try await oldClient.retire() }
        let oldRemoval = try await oldPeer.next(1)
        let newRegistration = Task { try await newClient.register() }
        let newBinding = try await newPeer.next(0)
        #expect(oldRemoval["Expires"] == "0")
        #expect(oldRemoval["Contact"] == oldBinding["Contact"])
        #expect(newBinding["Expires"] == "300")
        await newPeer.inject(reply(newBinding)); try await newRegistration.value
        await oldPeer.inject(reply(oldRemoval)); try await retirement.value
        #expect(await oldPeer.closed)
        #expect(!(await newPeer.closed))

        var invite = try incoming()
        invite.startLine = .request(method: "INVITE", uri: try SIPURI("sip:200@example.com"))
        invite["From"] = "<sip:300@example.com>;tag=peer-tag"
        invite["To"] = "<sip:200@example.com>"
        await newPeer.inject(invite)
        #expect(try await newPeer.next(1).status == 100)
        #expect(try await nextCall(.incoming, events: &newEvents).remoteURI.user == "300")
        await newClient.disconnect()
    }

    @Test func failedRetirementStillClosesTheConnectionAndReportsFailure() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(0))); try await registration.value
        let retirement = Task { try await client.retire() }
        let removal = try await peer.next(1)
        await peer.inject(reply(removal, status: 503))
        await #expect(throws: SIPKitError.self) { try await retirement.value }
        #expect(await peer.closed)
        await #expect(throws: SIPKitError.self) { try await client.retire() }
        await #expect(throws: SIPKitError.self) { try await client.register() }
    }

    @Test func retiringAnAccountWithALiveCallPreservesTheCall() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        await peer.inject(try incoming())
        _ = try await nextCall(.incoming, events: &events)
        await #expect(throws: SIPKitError.self) { try await client.retire() }
        #expect(!(await peer.closed))
        #expect(await client.calls.count == 1)
        await client.disconnect()
    }

    @Test func initialINVITERetainsProxyAndRegistrarAuthentication() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        _ = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, status: 407, extra: [.init("Proxy-Authenticate", "Digest realm=\"proxy\",nonce=\"proxy-nonce\",qop=\"auth\"")]))
        #expect(try await peer.next(1).method == "ACK")
        let proxyRetry = try await peer.next(2); #expect(proxyRetry["Proxy-Authorization"] != nil)
        #expect(proxyRetry["Proxy-Authorization"]?.contains("nc=00000001") == true)
        await peer.inject(reply(proxyRetry, status: 401, extra: [.init("WWW-Authenticate", "Digest realm=\"registrar\",nonce=\"registrar-nonce\",qop=\"auth\"")]))
        #expect(try await peer.next(3).method == "ACK")
        let authorized = try await peer.next(4)
        #expect(authorized["Proxy-Authorization"] != nil); #expect(authorized["Authorization"] != nil)
        // Each retry answers every challenge afresh; reusing a nonce advances only its own count.
        #expect(authorized["Proxy-Authorization"]?.contains("nc=00000002") == true)
        #expect(authorized["Proxy-Authorization"] != proxyRetry["Proxy-Authorization"])
        #expect(authorized["Authorization"]?.contains("nc=00000001") == true)
        let answer = reply(authorized, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded())
        await peer.inject(answer)
        let ack = try await peer.next(5)
        #expect(ack.method == "ACK")
        #expect(ack["Authorization"] == authorized["Authorization"])
        #expect(ack["Proxy-Authorization"] == authorized["Proxy-Authorization"])
        await peer.inject(answer)
        #expect(try await peer.next(6) == ack)
        _ = try await nextCall(.active, events: &events)
        await client.disconnect()
    }

    @Test(arguments: [false, true])
    func authenticatedHoldAcknowledgesTheExactInviteEvenAfterHangup(late: Bool) async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        var invite = try incoming()
        invite["Authorization"] = "Unrelated incoming value"
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 40000))
        let accepted = try await peer.next(1)
        await peer.inject(try inDialog("ACK", invite: invite, to: #require(accepted["To"]), sequence: 42))
        _ = try await nextCall(.active, events: &events)
        let hold = Task { try await client.setHeld(true, callID: call.id) }
        let initial = try await peer.next(2)
        await peer.inject(reply(initial, status: 407, extra: [.init("Proxy-Authenticate", "Digest realm=\"proxy\",nonce=\"p\",qop=\"auth\"")]))
        #expect(try await peer.next(3).method == "ACK")
        let retry = try await peer.next(4)
        let credentials = try #require(retry["Proxy-Authorization"])
        let sdp = try AudioSDP.answer(to: SessionDescription(data: retry.body), address: "192.0.2.20", port: 40002)
        let answer = reply(retry, body: try sdp.encoded())
        if late {
            let end = Task { try await client.hangUp(call.id) }
            let bye = try await peer.next(5)
            #expect(bye.method == "BYE" && bye["Proxy-Authorization"] == nil)
            await peer.inject(reply(bye))
            try await end.value
            await #expect(throws: CancellationError.self) { try await hold.value }
        }
        await peer.inject(answer)
        let ack = try await peer.next(late ? 6 : 5)
        #expect(ack.method == "ACK" && ack.cseq?.number == retry.cseq?.number)
        #expect(ack["Proxy-Authorization"] == credentials && ack["Authorization"] == nil)
        if !late { try await hold.value }
        await peer.inject(answer)
        #expect(try await peer.next(late ? 7 : 6) == ack)
        await client.disconnect()
    }

    @Test func acceptedButInvalidHoldAnswerClosesTheRemoteDialog() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await peer.next(1); _ = try await nextCall(.active, events: &events)
        let holding = Task { try await client.setHeld(true, callID: id) }
        let reinvite = try await peer.next(2)
        await peer.inject(reply(reinvite, status: 180))
        try await Task.sleep(for: .milliseconds(5))
        #expect(await client.calls.first?.phase == .active)
        await peer.inject(reply(reinvite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002, payloadType: 109).encoded()))
        #expect(try await peer.next(3).method == "ACK")
        let bye = try await peer.next(4); #expect(bye.method == "BYE")
        await peer.inject(reply(bye))
        await #expect(throws: SIPKitError.self) { try await holding.value }
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func outgoingCallACKUsesRemoteTargetAndReversedRouteSet() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, status: 180))
        #expect(try await nextCall(.ringing, events: &events).id == id)
        let body = try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()
        await peer.inject(reply(invite, body: body, extra: [.init("Record-Route", "<sip:proxy-one.example.com;lr>, <sip:proxy-two.example.com;lr>")]))
        let ack = try await peer.next(1)
        #expect(ack.method == "ACK"); #expect(ack.cseq?.number == invite.cseq?.number)
        #expect(ack.values(for: "Route") == ["<sip:proxy-two.example.com;lr>", "<sip:proxy-one.example.com;lr>"])
        #expect(try await nextCall(.active, events: &events).id == id)
        let hangingUp = Task { try await client.hangUp(id) }
        let bye = try await peer.next(2); #expect(bye.method == "BYE")
        await peer.inject(reply(bye)); try await hangingUp.value
        #expect(try await nextCall(.ended, events: &events).endReason == .local)
        await client.disconnect()
    }

    @Test func cancellingBeforeProvisionalWaitsThenACKs487() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0); try await client.hangUp(id)
        #expect(await peer.count == 1)
        await peer.inject(reply(invite, status: 100))
        let cancel = try await peer.next(1)
        #expect(cancel.method == "CANCEL"); #expect(cancel["Via"] == invite["Via"])
        #expect(cancel.cseq?.number == invite.cseq?.number)
        await peer.inject(reply(cancel)); await peer.inject(reply(invite, status: 487))
        #expect(try await peer.next(2).method == "ACK")
        #expect(try await nextCall(.ended, events: &events).endReason == .cancelled)
        await client.disconnect()
    }

    @Test func acknowledgedCancelDoesNotKeepACallSlotUntilRingingTimeout() async throws {
        var config = try account(timeout: .milliseconds(200))
        config.inviteRingingTimeout = .seconds(10)
        let peer = TestTransport(), client = SIPClient(account: config, transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, status: 180))
        _ = try await nextCall(.ringing, events: &events)
        try await client.hangUp(id)
        let cancel = try await peer.next(1)
        #expect(cancel.method == "CANCEL")
        await peer.inject(reply(cancel))
        let limit = ContinuousClock.now + .seconds(2)
        while !(await client.calls.isEmpty), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await client.calls.isEmpty)
        #expect(try await nextCall(.ended, events: &events).endReason == .cancelled)
        await peer.inject(reply(invite, status: 487))
        let ack = try await peer.next(2)
        #expect(ack.method == "ACK" && ack["Via"] == invite["Via"])
        await client.disconnect()
    }

    @Test func cancellingAfterRingingDoesNotWaitForAnotherProvisional() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0); await peer.inject(reply(invite, status: 180))
        _ = try await nextCall(.ringing, events: &events); try await client.hangUp(id)
        let cancel = try await peer.next(1); #expect(cancel.method == "CANCEL")
        await peer.inject(reply(cancel)); await peer.inject(reply(invite, status: 487))
        _ = try await nextCall(.ended, events: &events); await client.disconnect()
    }

    @Test func incomingCallWaitsForACKAndRemoteBYEIsIdempotent() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let invite = try incoming(); await peer.inject(invite)
        #expect(try await peer.next(0).status == 100)
        let call = try await nextCall(.incoming, events: &events)
        await peer.inject(invite); #expect(try await peer.next(1).status == 100)
        #expect(await client.calls.count == 1)
        try await client.ring(call.id); #expect(try await peer.next(2).status == 180)
        let answer = try OpusSDP.answer(to: SessionDescription(data: invite.body), address: "192.0.2.10", port: 40000)
        try await client.answer(call.id, description: answer)
        try await client.answer(call.id, description: answer)
        let accepted = try await peer.next(3); #expect(accepted.status == 200)
        _ = try await nextCall(.connecting, events: &events)
        await peer.inject(try inDialog("ACK", invite: invite, to: accepted["To"]!, sequence: 42))
        #expect(try await nextCall(.active, events: &events).id == call.id)
        let bye = try inDialog("BYE", invite: invite, to: accepted["To"]!, sequence: 43)
        await peer.inject(bye); #expect(try await peer.next(4).status == 200)
        #expect(try await nextCall(.ended, events: &events).endReason == .remote)
        await peer.inject(bye); #expect(try await peer.next(5).status == 200)
        #expect(await client.calls.isEmpty); await client.disconnect()
    }

    @Test func answeredElsewhereCANCELClosesOnlyItsOwnDialog() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let invite = try incoming(); await peer.inject(invite); _ = try await peer.next(0)
        let call = try await nextCall(.incoming, events: &events)
        var cancel = invite; cancel.startLine = .request(method: "CANCEL", uri: try SIPURI("sip:100@example.com"))
        cancel["CSeq"] = "42 CANCEL"; cancel["Reason"] = "SIP ;cause=200 ;text=\"Call completed elsewhere\""; cancel.body = Data()
        await peer.inject(cancel)
        #expect(try await peer.next(1).status == 200); #expect(try await peer.next(2).status == 487)
        let ended = try await nextCall(.ended, events: &events)
        #expect(ended.id == call.id); #expect(ended.endReason == .answeredElsewhere)
        await #expect(throws: SIPKitError.self) { try await client.answer(call.id, description: OpusSDP.offer(address: "192.0.2.10", port: 40000)) }
        await client.disconnect()
    }

    @Test func transactionTimeoutIsBounded() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(timeout: .milliseconds(30)), transportFactory: { peer })
        await #expect(throws: SIPKitError.timedOut) { try await client.register() }
        await client.disconnect()
    }

    @Test func unsupportedMediaDoesNotBecomeAnIncomingCall() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect(); var invite = try incoming()
        invite.body = Data(String(decoding: invite.body, as: UTF8.self).replacingOccurrences(of: "opus/48000/2", with: "G729/8000").utf8)
        await peer.inject(invite); #expect(try await peer.next(0).status == 488)
        #expect(await client.calls.isEmpty); await client.disconnect()
    }

    @Test func cancelRacingWith200ACKsThenSendsBYE() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0); try await client.hangUp(id)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        #expect(try await peer.next(1).method == "ACK")
        let bye = try await peer.next(2); #expect(bye.method == "BYE")
        await peer.inject(reply(bye)); _ = try await nextCall(.ended, events: &events)
        await client.disconnect()
    }

    @Test func localHoldOnlyChangesAfterSuccessfulNegotiation() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await peer.next(1); _ = try await nextCall(.active, events: &events)
        let rejectedHold = Task { try await client.setHeld(true, callID: id) }
        let firstHold = try await peer.next(2)
        #expect(try OpusSDP.parameters(in: SessionDescription(data: firstHold.body)).direction == .sendonly)
        await peer.inject(reply(firstHold, status: 488)); _ = try await peer.next(3)
        await #expect(throws: SIPKitError.self) { try await rejectedHold.value }
        #expect(await client.calls.first?.localHeld == false)
        let acceptedHold = Task { try await client.setHeld(true, callID: id) }
        let secondHold = try await peer.next(4)
        let answer = try OpusSDP.answer(to: SessionDescription(data: secondHold.body), address: "192.0.2.20", port: 40002)
        await peer.inject(reply(secondHold, body: try answer.encoded())); _ = try await peer.next(5)
        try await acceptedHold.value; #expect(await client.calls.first?.localHeld == true)
        await client.disconnect()
    }

    @Test func duplicateHangupsJoinOneAuthenticatedBYE() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await peer.next(1); _ = try await nextCall(.active, events: &events)
        let first = Task { try await client.hangUp(id) }
        let bye = try await peer.next(2)
        let second = Task { try await client.hangUp(id) }
        await peer.inject(reply(bye, status: 407, extra: [.init("Proxy-Authenticate", "Digest realm=\"example.com\",nonce=\"n\",qop=\"auth\"")]))
        let retry = try await peer.next(3)
        #expect(retry.method == "BYE"); #expect(retry["Proxy-Authorization"] != nil)
        await peer.inject(reply(retry)); try await first.value; try await second.value
        #expect(await peer.count == 4); await client.disconnect()
    }

    @Test func inDialogRetriesCountEachNonceSeparately() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await peer.next(1); _ = try await nextCall(.active, events: &events)
        let hangUp = Task { try await client.hangUp(id) }
        let bye = try await peer.next(2)
        await peer.inject(reply(bye, status: 407, extra: [.init("Proxy-Authenticate", "Digest realm=\"proxy\",nonce=\"p\",qop=\"auth\"")]))
        let proxied = try await peer.next(3)
        #expect(proxied["Proxy-Authorization"]?.contains("nc=00000001") == true)
        await peer.inject(reply(proxied, status: 401, extra: [.init("WWW-Authenticate", "Digest realm=\"registrar\",nonce=\"r\",qop=\"auth\"")]))
        let authorized = try await peer.next(4)
        #expect(authorized.method == "BYE")
        #expect(authorized["Proxy-Authorization"]?.contains("nc=00000002") == true)
        #expect(authorized["Authorization"]?.contains("nc=00000001") == true)
        await peer.inject(reply(authorized)); try await hangUp.value
        await client.disconnect()
    }

    @Test func invalidAnswerIsACKedAndClosedInsteadOfLeavingPeerLive() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        _ = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002, payloadType: 109).encoded()))
        #expect(try await peer.next(1).method == "ACK")
        let bye = try await peer.next(2); #expect(bye.method == "BYE")
        await peer.inject(reply(bye)); _ = try await nextCall(.failed, events: &events)
        #expect(await client.calls.isEmpty); await client.disconnect()
    }

    @Test func confirmedDialogSurvivesTLSReplacementAndMediaRenegotiation() async throws {
        let first = TestTransport(), second = TestTransport(info: .init(localAddress: "192.0.2.30", localPort: 50612))
        let sequence = TestTransportSequence([first, second])
        let client = try SIPClient(account: account(), transportFactory: { sequence.next() })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await first.next(0)
        await first.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await first.next(1); let active = try await nextCall(.active, events: &events)
        await first.failConnection(); #expect(try await nextCall(.recovering, events: &events).id == id)
        let recovery = Task { try await client.reconnect() }
        let registration = try await second.next(0); #expect(registration.method == "REGISTER")
        await second.inject(reply(registration)); try await recovery.value
        var local = try #require(await client.localDescription(id))
        local.address = "192.0.2.30"; local.version += 1; local.media[0].port = 41000
        let negotiation = Task { try await client.renegotiate(id, description: local) }
        let reinvite = try await second.next(1)
        #expect(reinvite["Call-ID"] == active.dialogID)
        #expect(reinvite["From"] == invite["From"])
        #expect(reinvite["To"]?.contains("peer-tag") == true)
        let answer = try OpusSDP.answer(to: SessionDescription(data: reinvite.body), address: "192.0.2.20", port: 40002)
        await second.inject(reply(reinvite, body: try answer.encoded())); _ = try await second.next(2)
        try await negotiation.value
        #expect(try await nextCall(.active, events: &events).id == id)
        #expect(await client.calls.count == 1); await client.disconnect()
    }

    @Test func lateACKCannotReviveAnEndedIncomingCall() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let invite = try incoming(); await peer.inject(invite); _ = try await peer.next(0)
        let call = try await nextCall(.incoming, events: &events)
        let answer = try OpusSDP.answer(to: SessionDescription(data: invite.body), address: "192.0.2.10", port: 40000)
        try await client.answer(call.id, description: answer); let accepted = try await peer.next(1)
        let ending = Task { try await client.hangUp(call.id) }
        let bye = try await peer.next(2); await peer.inject(reply(bye)); try await ending.value
        _ = try await nextCall(.ended, events: &events)
        await peer.inject(try inDialog("ACK", invite: invite, to: accepted["To"]!, sequence: 42))
        await peer.inject(try inDialog("OPTIONS", invite: invite, to: accepted["To"]!, sequence: 44))
        _ = try await peer.next(3); #expect(await client.calls.isEmpty); await client.disconnect()
    }

    @Test func earlyMediaStillAllowsCANCEL() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, status: 183, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        while let event = await events.next() { if case .remoteMedia(let callID, _) = event, callID == id { break } }
        try await client.hangUp(id)
        let cancel = try await peer.next(1); #expect(cancel.method == "CANCEL")
        await peer.inject(reply(cancel)); await peer.inject(reply(invite, status: 487))
        _ = try await nextCall(.ended, events: &events); await client.disconnect()
    }
}

@Test(.timeLimit(.minutes(1))) func registrationRetriesAfterATemporaryRefreshFailure() async throws {
    var settings = try account()
    settings.registrationLifetime = 1
    let peer = TestTransport(), client = SIPClient(account: settings, transportFactory: { peer })
    let registration = Task { try await client.register() }
    let first = try await peer.next(0)
    var success = reply(first); success["Expires"] = "1"
    await peer.inject(success); try await registration.value

    let refresh = try await peer.next(1)
    await peer.inject(reply(refresh, status: 503))
    let retry = try await peer.next(2)
    #expect(retry.method == "REGISTER")
    var recovered = reply(retry); recovered["Expires"] = "300"
    await peer.inject(recovered)
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if case .registered = await client.registrationState { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard case .registered = await client.registrationState else {
        Issue.record("Registration did not recover"); await client.disconnect(); return
    }
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func unregisterCancelsAScheduledRegistrationRetry() async throws {
    var settings = try account()
    settings.registrationLifetime = 1
    let peer = TestTransport(), client = SIPClient(account: settings, transportFactory: { peer })
    let registration = Task { try await client.register() }
    var success = reply(try await peer.next(0)); success["Expires"] = "1"
    await peer.inject(success); try await registration.value
    let refresh = try await peer.next(1)
    await peer.inject(reply(refresh, status: 503))
    try await Task.sleep(for: .milliseconds(50))
    let removal = Task { try await client.unregister() }
    let request = try await peer.next(2)
    #expect(request["Expires"] == "0")
    await peer.inject(reply(request)); try await removal.value
    try await Task.sleep(for: .milliseconds(1_200))
    #expect(await peer.count == 3)
    #expect(await client.registrationState == .unregistered)
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func registrationRecoversAfterTheTransportCloses() async throws {
    let first = TestTransport(), second = TestTransport()
    let sequence = TestTransportSequence([first, second])
    let client = try SIPClient(account: account(), transportFactory: { sequence.next() })
    let registration = Task { try await client.register() }
    await first.inject(reply(try await first.next(0)))
    try await registration.value
    await first.failConnection()
    let retry = try await second.next(0)
    #expect(retry.method == "REGISTER")
    await second.inject(reply(retry))
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if case .registered = await client.registrationState { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard case .registered = await client.registrationState else {
        Issue.record("Registration did not recover after the transport closed")
        await client.disconnect(); return
    }
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func permanentRegistrationFailureDoesNotRetry() async throws {
    let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
    let registration = Task { try await client.register() }
    let request = try await peer.next(0)
    await peer.inject(reply(request, status: 403))
    await #expect(throws: SIPKitError.self) { try await registration.value }
    try await Task.sleep(for: .milliseconds(1_200))
    #expect(await peer.count == 1)
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func stalledResponseWriteClosesTheConnectionWithinTheDeadline() async throws {
    let peer = TestTransport(), client = try SIPClient(account: account(timeout: .milliseconds(100)), transportFactory: { peer })
    var events = client.events.makeAsyncIterator()
    try await client.connect()
    var options = try incoming()
    options.startLine = .request(method: "OPTIONS", uri: try SIPURI("sip:100@example.com"))
    options["CSeq"] = "42 OPTIONS"
    await peer.pauseNextResponse(200)
    await peer.inject(options)
    _ = try await peer.next(0)
    await peer.inject(try incoming())
    while let event = await events.next() {
        if case .disconnected = event { break }
    }
    #expect(await client.calls.isEmpty)
    #expect(await client.localConnection == nil)
    await peer.resumeSend()
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func incomingInviteAcceptsWhitespaceBeforeContentTypeParameters() async throws {
    let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
    var events = client.events.makeAsyncIterator()
    try await client.connect()
    var invite = try incoming()
    invite["Content-Type"] = "Application/SDP ; charset=utf-8"
    await peer.inject(invite)
    #expect(try await peer.next(0).status == 100)
    #expect(try await nextCall(.incoming, events: &events).phase == .incoming)
    await client.disconnect()
}

@Suite(.timeLimit(.minutes(1))) struct DialogReliabilityTests {
    @Test func cancellingTheHoldCallerCannotLoseThePeersCommittedAnswer() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
        await peer.inject(reply(try await peer.next(0), body: try offer.encoded()))
        _ = try await nextCall(.active, events: &events)
        let hold = Task { try await client.setHeld(true, callID: id) }
        let request = try await peer.next(2); hold.cancel()
        let answer = try AudioSDP.answer(to: SessionDescription(data: request.body), address: "192.0.2.20", port: 40002)
        await peer.inject(reply(request, body: try answer.encoded()))
        #expect(try await peer.next(3).method == "ACK")
        try await hold.value
        #expect(await client.calls.first?.localHeld == true)
        await client.disconnect()
    }

    @Test @MainActor func anIncomingCallDuringQueuedSignOutKeepsRegistrationAlive() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        let signIn = Task { try await client.register() }
        let registration = try await peer.next(0)
        let started = AsyncStream<Void>.makeStream()
        let signOut = Task {
            started.continuation.yield(()); started.continuation.finish()
            try await client.unregister()
        }
        for await _ in started.stream {}
        await peer.inject(try incoming())
        _ = try await nextCall(.incoming, events: &events)
        await peer.inject(reply(registration)); try await signIn.value
        await #expect(throws: SIPKitError.self) { try await signOut.value }
        let refresh = try await peer.next(2)
        #expect(refresh.method == "REGISTER" && refresh["Expires"] == "300")
        await peer.inject(reply(refresh))
        await client.disconnect()
    }

    @Test func anOverflowedEventStreamCannotLeaveAnUnobservablePhoneRunning() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        for index in 0..<128 {
            let registration = Task { try await client.register(forceRefresh: true) }
            let request = try await peer.next(index)
            await peer.inject(reply(request)); try await registration.value
        }
        await #expect(throws: SIPKitError.self) {
            _ = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        }
        var buffered = 0
        for await _ in client.events { buffered += 1 }
        #expect(buffered == 256)
        await #expect(throws: SIPKitError.self) { try await client.connect() }
        await #expect(throws: SIPKitError.self) { try await client.register() }
        await client.disconnect()
        #expect(await peer.closed)
        #expect(await client.calls.isEmpty)
    }

    @Test(arguments: [408, 481, 0]) func aLostDialogDuringHoldIsReleased(_ status: Int) async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(timeout: .milliseconds(250)), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try offer.encoded()))
        _ = try await nextCall(.active, events: &events)
        let hold = Task { try await client.setHeld(true, callID: id) }
        let reinvite = try await peer.next(2)
        if status != 0 {
            await peer.inject(reply(reinvite, status: status))
            #expect(try await peer.next(3).method == "ACK")
        }
        var index = status == 0 ? 3 : 4
        let bye = try await peer.next(index); index += 1
        #expect(bye.method == "BYE")
        #expect(await client.calls.isEmpty)
        await peer.inject(reply(bye))
        await #expect(throws: SIPKitError.self) { try await hold.value }
        if status == 0 {
            var late = reply(reinvite, body: try offer.encoded())
            late["Contact"] = "<sip:desk@192.0.2.22:5070>"
            await peer.inject(late)
            let ack = try await peer.next(index)
            #expect(ack.startLine == .request(method: "ACK", uri: try SIPURI("sip:desk@192.0.2.22:5070")))
            #expect(ack.cseq?.number == reinvite.cseq?.number)
            await peer.inject(late)
            #expect(try await peer.next(index + 1) == ack)
            #expect(await client.calls.isEmpty)
        }
        await client.disconnect()
    }

    @Test func newRegistrationRetiresOnlyThisDevicesPreviousContact() async throws {
        let first = TestTransport(), next = TestTransport(info: .init(localAddress: "192.0.2.11", localPort: 51001))
        let connections = TestTransportSequence([first, next])
        let client = try SIPClient(account: account(), transportFactory: { connections.next() })
        let initial = Task { try await client.register() }
        let registration = try await first.next(0)
        let original = try #require(registration["Contact"]?.components(separatedBy: ">").first) + ">"
        await first.inject(reply(registration)); try await initial.value
        let recovering = Task { try await client.reconnect() }
        let refresh = try await next.next(0)
        #expect(refresh.values(for: "Contact") == ["<sip:100@192.0.2.11:51001;transport=tls>", original + ";expires=0"])
        await next.inject(reply(refresh)); try await recovering.value
        await client.disconnect()
    }

    @Test func signOutAfterLosingTLSRemovesThePreviouslyRegisteredContact() async throws {
        let first = TestTransport(), next = TestTransport(info: .init(localAddress: "192.0.2.11", localPort: 51001))
        let connections = TestTransportSequence([first, next])
        let client = try SIPClient(account: account(), transportFactory: { connections.next() })
        var events = client.events.makeAsyncIterator()
        let initial = Task { try await client.register() }
        let request = try await first.next(0)
        await first.inject(reply(request)); try await initial.value
        await first.failConnection()
        while let event = await events.next() { if case .disconnected = event { break } }
        let signout = Task { try await client.unregister() }
        let remove = try await next.next(0)
        #expect(remove["Contact"] == "<sip:100@192.0.2.10:50610;transport=tls>" && remove["Expires"] == "0")
        await next.inject(reply(remove)); try await signout.value
        #expect(await client.registrationState == .unregistered)
        await client.disconnect()
    }

    @Test func networkRecoveryAfterSignOutDoesNotReRegisterTheAccount() async throws {
        let first = TestTransport(), replacement = TestTransport()
        let connections = TestTransportSequence([first, replacement])
        let client = try SIPClient(account: account(timeout: .milliseconds(250)), transportFactory: { connections.next() })
        let signIn = Task { try await client.register() }
        await first.inject(reply(try await first.next(0))); try await signIn.value
        let signOut = Task { try await client.unregister() }
        await first.inject(reply(try await first.next(1))); try await signOut.value
        try await client.reconnect()
        #expect(await replacement.count == 0)
        #expect(await client.registrationState == .unregistered)
        await client.disconnect()
    }

    @Test func cancelStillTerminatesTheInviteWhenItsOwnResponseWriteFails() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator(); try await client.connect()
        let invite = try incoming(); await peer.inject(invite)
        _ = try await nextCall(.incoming, events: &events)
        var cancel = try inDialog("CANCEL", invite: invite, to: invite["To"]!, sequence: 42)
        cancel["Via"] = invite["Via"]
        await peer.failNextResponse(200); await peer.inject(cancel)
        let cancelled = try await peer.next(1), terminated = try await peer.next(2)
        #expect(cancelled.status == 200 && terminated.status == 487)
        #expect(cancelled["To"] == terminated["To"] && cancelled["To"] != invite["To"])
        await peer.inject(cancel); await peer.inject(invite)
        #expect(try await peer.next(3).status == 200)
        #expect(try await peer.next(4).status == 487)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func differentViaFormattingStillMatchesRetransmittedServerRequests() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var invite = try incoming()
        let top = "SIP/2.0/TLS proxy.example.com;branch=z9hG4bK-top"
        let lower = "SIP/2.0/TLS phone.example.com;branch=z9hG4bK-low"
        invite["Via"] = top + ", " + lower
        await peer.inject(invite); #expect(try await peer.next(0).status == 100)
        invite["Via"] = top; invite.headers.append(.init("Via", lower))
        await peer.inject(invite); #expect(try await peer.next(1).status == 100)
        #expect(await client.calls.count == 1)
        await client.disconnect()
    }

    @Test func registrationTimeoutReplacesTheSilentConnectionBeforeRetrying() async throws {
        let first = TestTransport(), replacement = TestTransport(info: .init(localAddress: "192.0.2.11", localPort: 51001))
        let connections = TestTransportSequence([first, replacement])
        let client = try SIPClient(account: account(timeout: .milliseconds(150)), transportFactory: { connections.next() })
        await #expect(throws: SIPKitError.timedOut) { try await client.register() }
        #expect(await first.closed)
        let retry = try await replacement.next(0)
        #expect(retry.method == "REGISTER")
        #expect(retry.cseq?.number == 2)
        #expect(retry.values(for: "Contact").contains("<sip:100@192.0.2.10:50610;transport=tls>;expires=0"))
        await replacement.inject(reply(retry))
        try await client.register(forceRefresh: false)
        #expect(await first.count == 1)
        await client.disconnect()
    }

    @Test func zeroLifetimeCannotAccidentallyRemoveARegistration() async throws {
        var configuration = try account(timeout: .milliseconds(80))
        configuration.registrationLifetime = 0
        let peer = TestTransport(), client = SIPClient(account: configuration, transportFactory: { peer })
        await #expect(throws: SIPKitError.self) { try await client.register() }
        #expect(await peer.count == 0)
        await client.disconnect()
    }

    @Test func releasingAConnectedClientClosesItsTransport() async throws {
        let peer = TestTransport()
        var client: SIPClient? = try SIPClient(account: account(), transportFactory: { peer })
        try await client?.connect()
        client = nil
        let deadline = ContinuousClock.now + .seconds(1)
        while await !peer.closed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await peer.closed)
    }

    @Test func earlyMediaBelongsToTheBranchThatAnswered() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
        let id = try await client.dial(SIPURI("sip:group@example.com"), offer: offer)
        let invite = try await peer.next(0)
        let early = reply(invite, status: 183, body: try OpusSDP.offer(address: "192.0.2.20", port: 41000).encoded())
        await peer.inject(early)
        #expect(try await nextMedia(id, events: &events).port == 41000)
        var other = reply(invite, status: 183, body: try OpusSDP.offer(address: "192.0.2.21", port: 42000).encoded())
        other["To"] = "<sip:group@example.com>;tag=other"
        await peer.inject(other)
        #expect(try await nextMedia(id, events: &events).port == 42000)
        await peer.inject(reply(invite))
        #expect(try await nextMedia(id, events: &events).port == 41000)
        await client.disconnect()
    }

    @Test func aRetransmittedHoldAnswerOnAnIncomingDialogGetsTheOriginalACK() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let invite = try incoming(); await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 40000))
        let accepted = try await peer.next(1)
        await peer.inject(try inDialog("ACK", invite: invite, to: accepted["To"]!, sequence: 42))
        _ = try await nextCall(.active, events: &events)
        let holding = Task { try await client.setHeld(true, callID: call.id) }
        let hold = try await peer.next(2)
        let sdp = try AudioSDP.answer(to: SessionDescription(data: hold.body), address: "192.0.2.20", port: 40002)
        let answer = reply(hold, body: try sdp.encoded())
        await peer.inject(answer)
        let ack = try await peer.next(3); try await holding.value
        await peer.inject(answer)
        #expect(try await peer.next(4) == ack)
        await client.disconnect()
    }

    @Test func simultaneousForkedAnswersHaveIndependentRoutesAndAuthenticatedTeardown() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
        let id = try await client.dial(SIPURI("sip:group@example.com"), offer: offer)
        let invite = try await peer.next(0), body = try offer.encoded()
        let winner = reply(invite, body: body)
        var other = reply(invite, body: body, extra: [.init("Record-Route", "<sip:other-proxy.example.com;lr>")])
        other["To"] = "<sip:group@example.com>;tag=other"
        other["Contact"] = "<sip:other@192.0.2.21:5061>"
        await peer.inject(winner)
        await peer.inject(other)
        var acks: [String: SIPMessage] = [:]
        var otherBye: SIPMessage?
        for index in 1...3 {
            let message = try await peer.next(index)
            if message.method == "ACK" { acks[message["To"] ?? ""] = message }
            if message.method == "BYE" { otherBye = message }
        }
        let bye = try #require(otherBye)
        #expect(acks.count == 2)
        #expect(bye["To"] == other["To"])
        #expect(bye["Route"] == "<sip:other-proxy.example.com;lr>")
        #expect(bye.startLine == .request(method: "BYE", uri: try SIPURI("sip:other@192.0.2.21:5061")))
        await peer.inject(reply(bye, status: 407, extra: [.init("Proxy-Authenticate", "Digest realm=\"example.com\",nonce=\"n\",qop=\"auth\"")]))
        let retry = try await peer.next(4)
        #expect(retry["Proxy-Authorization"] != nil && retry["To"] == other["To"])
        await peer.inject(reply(retry))
        await peer.inject(other)
        #expect(try await peer.next(5) == acks[other["To"]!])
        #expect(try await nextCall(.active, events: &events).id == id)
        let end = Task { try await client.hangUp(id) }
        let winnerBye = try await peer.next(6)
        #expect(winnerBye.method == "BYE" && winnerBye["To"] == winner["To"])
        #expect(winnerBye["Route"] == nil)
        await peer.inject(reply(winnerBye)); try await end.value
        await peer.inject(winner)
        #expect(try await peer.next(7) == acks[winner["To"]!])
        var options = try incoming()
        options.startLine = .request(method: "OPTIONS", uri: try SIPURI("sip:100@example.com"))
        options["CSeq"] = "1 OPTIONS"
        await peer.inject(options)
        #expect(try await peer.next(8).status == 200)
        await client.disconnect()
    }

    @Test func remoteHangupSurvivesAFailedResponseWrite() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 40000))
        let to = try #require(try await peer.next(1)["To"])
        await peer.inject(try inDialog("ACK", invite: invite, to: to, sequence: 42))
        _ = try await nextCall(.active, events: &events)
        let bye = try inDialog("BYE", invite: invite, to: to, sequence: 43)
        await peer.failNextResponse(200)
        await peer.inject(bye)
        #expect(try await peer.next(2).status == 200)
        await peer.inject(bye)
        #expect(try await peer.next(3).status == 200)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func localHangupReleasesCallBeforeThePeerReplies() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try offer.encoded()))
        _ = try await nextCall(.active, events: &events)
        let end = Task { try await client.hangUp(id) }
        let bye = try await peer.next(2)
        #expect(await client.calls.isEmpty)
        await peer.inject(reply(bye)); try await end.value
        #expect(try await nextCall(.ended, events: &events).endReason == .local)
        await client.disconnect()
    }

    @Test func lostAnswerAndOneFailedRetransmissionStillAllowAnIncomingCallToConnect() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        var events = client.events.makeAsyncIterator()
        try await client.connect()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 40000))
        let accepted = try await peer.next(1)
        await peer.failNextResponse(200)
        #expect(try await peer.next(2) == accepted)
        #expect(try await peer.next(3) == accepted)
        await peer.inject(try inDialog("ACK", invite: invite, to: accepted["To"]!, sequence: 42))
        #expect(try await nextCall(.active, events: &events).id == call.id)
        await client.disconnect()
    }
}

@Suite(.timeLimit(.minutes(1))) struct IncomingLifecycleTests {
    @Test func twoRegisteredAccountsCanReceiveCallsIndependently() async throws {
        let first = TestTransport(), second = TestTransport()
        let a = try SIPClient(account: account(), transportFactory: { first })
        let b = try SIPClient(account: SIPAccount(username: "101", password: "test", domain: "example.com"),
                              transportFactory: { second })
        var aEvents = a.events.makeAsyncIterator(), bEvents = b.events.makeAsyncIterator()
        let registrationA = Task { try await a.register() }
        let registrationB = Task { try await b.register() }
        await first.inject(reply(try await first.next(0)))
        await second.inject(reply(try await second.next(0)))
        try await registrationA.value
        try await registrationB.value
        var secondInvite = try incoming(callID: "for-b")
        secondInvite.startLine = .request(method: "INVITE", uri: try SIPURI("sip:101@example.com"))
        secondInvite["To"] = "<sip:101@example.com>"
        await second.inject(secondInvite)
        let bCall = try await nextCall(.incoming, events: &bEvents)
        #expect(bCall.dialogID == "for-b")
        #expect(await a.calls.isEmpty)
        await first.inject(try incoming(callID: "for-a"))
        let aCall = try await nextCall(.incoming, events: &aEvents)
        #expect(aCall.dialogID == "for-a")
        try await a.reject(aCall.id)
        #expect(await b.calls == [bCall])
        try await b.reject(bCall.id)
        await a.disconnect()
        await b.disconnect()
    }

    @Test func answeringCancelsTheIncomingDeadline() async throws {
        var config = try account()
        config.inviteRingingTimeout = .milliseconds(250)
        let peer = TestTransport(), client = SIPClient(account: config, transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        let answer = try await client.audioAnswer(call.id, port: 41000)
        try await client.answer(call.id, description: answer)
        let accepted = try await peer.next(1)
        await peer.inject(try inDialog("ACK", invite: invite, to: #require(accepted["To"]), sequence: 42))
        _ = try await nextCall(.active, events: &events)
        try await Task.sleep(for: .milliseconds(350))
        #expect(await client.calls.first?.phase == .active)
        #expect(await peer.count == 2)
        await client.disconnect()
    }

    @Test func unansweredInviteExpiresAndRetransmitsItsFinalResponse() async throws {
        var config = try account()
        config.inviteRingingTimeout = .milliseconds(200)
        let peer = TestTransport(), client = SIPClient(account: config, transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.ring(call.id)
        let ringing = try await peer.next(1)
        let timeout = try await peer.next(2)
        #expect(timeout.status == 487)
        #expect(timeout["To"] == ringing["To"])
        #expect(await client.calls.isEmpty)
        let ended = try await nextCall(.ended, events: &events)
        #expect(ended.id == call.id && ended.lastStatus == 487 && ended.endReason == .cancelled)
        await peer.inject(invite)
        #expect(try await peer.next(3) == timeout)
        await client.disconnect()
    }

    @Test func alreadyExpiredInvitationNeverRings() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var invite = try incoming()
        invite["Expires"] = "0"
        await peer.inject(invite)
        #expect(try await peer.next(0).status == 487)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func ringingCanBeRetriedAfterAFailedWrite() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        await peer.inject(try incoming())
        let call = try await nextCall(.incoming, events: &events)
        await peer.failNextResponse(180)
        await #expect(throws: SIPKitError.self) { try await client.ring(call.id) }
        #expect(await client.calls.first?.phase == .incoming)
        try await client.ring(call.id)
        #expect(await peer.count == 3)
        #expect(await client.calls.first?.phase == .ringing)
        await client.disconnect()
    }

    @Test func repeatedFailureResponseGetsTheSameACK() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        _ = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 40000))
        let invite = try await peer.next(0)
        let busy = reply(invite, status: 486)
        await peer.inject(busy)
        let ack = try await peer.next(1)
        #expect(ack.method == "ACK")
        await peer.inject(busy)
        #expect(try await peer.next(2) == ack)
        await client.disconnect()
    }
}

@Suite(.timeLimit(.minutes(1))) struct CallLifecycleFollowUpTests {
    @Test func missingAnswerACKSendsByeAfterReleasingTheCall() async throws {
        let peer = TestTransport()
        let client = try SIPClient(account: account(), transportFactory: { peer },
                                   answerACKTimeout: .milliseconds(100), sessionTimerSleep: { try await Task.sleep(for: $0) })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
        let accepted = try await peer.next(1)
        #expect(accepted.status == 200)
        let failed = try await nextCall(.failed, events: &events)
        #expect(failed.endReason == .failure("ACK timeout"))
        #expect(await client.calls.isEmpty)
        var index = 2
        var bye = try await peer.next(index)
        while bye.status == 200 {
            index += 1
            bye = try await peer.next(index)
        }
        #expect(bye.method == "BYE")
        #expect(bye["Call-ID"] == invite["Call-ID"])
        #expect(bye["From"] == accepted["To"])
        await peer.inject(reply(bye))
        await client.disconnect()
    }

    @Test func failedRingingWritePreservesTryingForDuplicateInvite() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        let trying = try await peer.next(0)
        await peer.failNextResponse(180)
        await #expect(throws: SIPKitError.self) { try await client.ring(call.id) }
        await peer.inject(invite)
        let repeated = try await peer.next(2)
        #expect(repeated.status == 100)
        #expect(repeated == trying)
        #expect(await client.calls == [call])
        try await client.ring(call.id)
        #expect(try await peer.next(3).status == 180)
        await client.disconnect()
    }

    @Test func endedCallCannotReturnAnIncomingOffer() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        await peer.inject(try incoming())
        let call = try await nextCall(.incoming, events: &events)
        _ = try await client.incomingOffer(call.id)
        try await client.reject(call.id)
        await #expect(throws: SIPKitError.self) { try await client.incomingOffer(call.id) }
        await client.disconnect()
    }

    @Test func unholdCannotSucceedWhileAHoldIsBeingNegotiated() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: OpusSDP.offer(address: "192.0.2.10", port: 41000))
        let invite = try await peer.next(0)
        await peer.inject(reply(invite, body: try OpusSDP.offer(address: "192.0.2.20", port: 40002).encoded()))
        _ = try await nextCall(.active, events: &events)
        let holding = Task { try await client.setHeld(true, callID: id) }
        let request = try await peer.next(2)
        await #expect(throws: SIPKitError.self) { try await client.setHeld(false, callID: id) }
        let answer = try OpusSDP.answer(to: SessionDescription(data: request.body), address: "192.0.2.20", port: 40002)
        await peer.inject(reply(request, body: try answer.encoded()))
        try await holding.value
        #expect(await client.calls.first?.localHeld == true)
        await client.disconnect()
    }

    @Test func failedSignOutStopsCallsAndReportsTheFailedRemoval() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registering = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(0)))
        try await registering.value
        let removal = Task { try await client.unregister() }
        await peer.inject(reply(try await peer.next(1), status: 503))
        await #expect(throws: SIPKitError.self) { try await removal.value }
        guard case .failed = await client.registrationState else {
            Issue.record("A failed removal must not leave a stale registered state")
            return
        }
        await peer.inject(try incoming())
        #expect(try await peer.next(2).status == 480)
        #expect(await client.calls.isEmpty)
        let retry = Task { try await client.unregister() }
        let request = try await peer.next(3)
        #expect(request["Expires"] == "0")
        await peer.inject(reply(request))
        try await retry.value
        #expect(await client.registrationState == .unregistered)
        await client.disconnect()
    }

    @Test func lateInviteDuringAndAfterSignOutCannotRing() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registering = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(0)))
        try await registering.value
        let removal = Task { try await client.unregister() }
        let request = try await peer.next(1)
        #expect(request["Expires"] == "0")
        await peer.inject(try incoming())
        #expect(try await peer.next(2).status == 480)
        await peer.inject(reply(request))
        try await removal.value
        await peer.inject(try incoming())
        #expect(try await peer.next(3).status == 480)
        #expect(await client.calls.isEmpty)
        let again = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(4)))
        try await again.value
        await peer.inject(try incoming())
        #expect(try await peer.next(5).status == 100)
        #expect(await client.calls.count == 1)
        await client.disconnect()
    }
}

@Suite(.timeLimit(.minutes(1))) struct DialogTeardownTests {
    @Test(arguments: [200, 403])
    func pushRefreshDuringTlsReplacementSharesTheRecoveryResult(_ status: Int) async throws {
        let first = TestTransport(), next = TestTransport(info: .init(localAddress: "192.0.2.10", localPort: 50611))
        let transports = TestTransportSequence([first, next])
        var config = try account(timeout: .seconds(1))
        config.registrationMode = .legacyTLSContact
        let client = SIPClient(account: config, transportFactory: { transports.next() })
        let signIn = Task { try await client.register() }
        await first.inject(reply(try await first.next(0)))
        try await signIn.value
        await first.pauseClose()
        let recovery = Task { try await client.reconnect(preservingIncomingCalls: true) }
        let deadline = ContinuousClock.now + .seconds(1)
        while await !first.closed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(await first.closed)
        let renewals = (0..<12).map { _ in Task { try await client.register() } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await next.count == 0)
        await first.resumeClose()
        let register = try await next.next(0)
        #expect(register.method == "REGISTER")
        #expect(register.values(for: "Contact").count == 2)
        await next.inject(reply(register, status: status))
        for operation in renewals + [recovery] {
            if status == 200 { try await operation.value }
            else { await #expect(throws: SIPKitError.sipResponse(403, "Test")) { try await operation.value } }
        }
        #expect(await client.lastRegistrationStatus == status)
        #expect(await next.count == 1)
        await client.disconnect()
    }

    @Test func routeChangesCannotInterruptAnInFlightSignOut() async throws {
        let first = TestTransport(), replacement = TestTransport()
        let transports = TestTransportSequence([first, replacement])
        let client = try SIPClient(account: account(), transportFactory: { transports.next() })
        let signIn = Task { try await client.register() }
        await first.inject(reply(try await first.next(0)))
        try await signIn.value
        let removal = Task { try await client.unregister() }
        let request = try await first.next(1)
        let recovery = Task { try await client.reconnect() }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await !first.closed)
        await first.inject(reply(request))
        try await removal.value
        try await recovery.value
        #expect(await client.registrationState == .unregistered)
        #expect(await replacement.count == 0)
        await client.disconnect()
    }

    @Test(arguments: [
        ("Q.850;cause=16, SIP;cause=200;text=\"Call completed elsewhere\"", true),
        ("SIP;cause=487;text=\"Cancelled, stopped ringing\", Q.850;cause=200", false),
        ("Q.850;cause=200", false)
    ])
    func cancellationUsesTheSipReasonFromAList(_ reason: String, _ elsewhere: Bool) async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        var cancel = try inDialog("CANCEL", invite: invite, to: #require(invite["To"]), sequence: 42)
        cancel["Via"] = invite["Via"]
        cancel["Reason"] = reason
        await peer.inject(cancel)
        let ended = try await nextCall(.ended, events: &events)
        #expect(ended.id == call.id)
        #expect(ended.endReason == (elsewhere ? .answeredElsewhere : .cancelled))
        #expect(try await peer.next(2).status == 487)
        let newID = try await client.dial(SIPURI("sip:200@example.com"), offer: client.audioOffer(port: 41000))
        #expect(try await peer.next(3)["Call-ID"] == SIPClient.dialogID(for: newID))
        await client.disconnect()
    }

    @Test(arguments: [false, true])
    func earlyByeAlsoFinishesTheRingingInvite(failByeResponse: Bool) async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.ring(call.id)
        let ringing = try await peer.next(1)
        let bye = try inDialog("BYE", invite: invite, to: #require(ringing["To"]), sequence: 43)
        if failByeResponse { await peer.failNextResponse(200) }
        await peer.inject(bye)
        let ended = try await nextCall(.ended, events: &events)
        #expect(ended.id == call.id && ended.endReason == .remote && ended.lastStatus == 487)
        #expect(try await peer.next(2).status == 200)
        await peer.inject(invite)
        let final = try await peer.next(3)
        try #require(final.status == 487)
        #expect(final["To"] == ringing["To"] && final["CSeq"] == invite["CSeq"])
        #expect(try await peer.next(4) == final)
        #expect(await client.calls.isEmpty)
        await client.disconnect()
    }

    @Test func signOutBlocksNewDialsUntilRegistrationSucceeds() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        let registering = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(0)))
        try await registering.value
        let destination = try SIPURI("sip:200@example.com")
        let offer = try await client.audioOffer(port: 41000)
        let signOut = Task { try await client.unregister() }
        let removal = try await peer.next(1)
        await #expect(throws: SIPKitError.self) { try await client.dial(destination, offer: offer) }
        await peer.inject(reply(removal))
        try await signOut.value
        await #expect(throws: SIPKitError.self) { try await client.dial(destination, offer: offer) }
        try #require(await client.calls.isEmpty)
        let again = Task { try await client.register() }
        let register = try await peer.next(2)
        await #expect(throws: SIPKitError.self) { try await client.dial(destination, offer: offer) }
        await peer.inject(reply(register))
        try await again.value
        _ = try await client.dial(destination, offer: offer)
        #expect(try await peer.next(3).method == "INVITE")
        await client.disconnect()
    }

    @Test func rejectedRecoveryClosesTheOriginalDialog() async throws {
        let first = TestTransport(), second = TestTransport()
        let transports = TestTransportSequence([first, second])
        let client = try SIPClient(account: account(), transportFactory: { transports.next() })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let offer = try await client.audioOffer(port: 41000)
        let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
        let invite = try await first.next(0)
        let remote = try AudioSDP.answer(to: offer, address: "192.0.2.20", port: 42000)
        await first.inject(reply(invite, body: try remote.encoded()))
        _ = try await nextCall(.active, events: &events)
        let reconnect = Task { try await client.reconnect() }
        await second.inject(reply(try await second.next(0)))
        try await reconnect.value
        let renegotiate = Task { try await client.renegotiate(id, description: offer) }
        let refresh = try await second.next(1)
        await second.inject(reply(refresh, status: 488))
        await #expect(throws: SIPKitError.self) { try await renegotiate.value }
        let failed = try await nextCall(.failed, events: &events)
        #expect(failed.lastStatus == 488 && failed.id == id)
        #expect(try await second.next(2).method == "ACK")
        let bye = try await second.next(3)
        #expect(bye.method == "BYE" && bye["Call-ID"] == invite["Call-ID"])
        #expect(bye.cseq?.number == 3)
        await second.inject(reply(bye))
        await client.disconnect()
    }
}

@Test(.timeLimit(.minutes(1))) func transferMetadataFollowsTheAcceptedInviteWithoutChangingTheDialog() async throws {
    var config = try account()
    config.observedInviteHeaders = ["X-Transfer-From", "Remote-Party-ID", "Authorization"]
    let peer = TestTransport(), client = SIPClient(account: config, transportFactory: { peer })
    try await client.connect()
    var events = client.events.makeAsyncIterator()
    var invite = try incoming()
    invite["x-transfer-from"] = "Original caller"
    invite["Authorization"] = "Excluded"
    invite["X-Unrelated"] = "Excluded"
    await peer.inject(invite)
    let call = try await nextCall(.incoming, events: &events)
    #expect(call.remoteInvite?.sequence == 42)
    #expect(call.remoteInvite?.headers == [SIPHeader("x-transfer-from", "Original caller")])
    try await client.answer(call.id, description: client.audioAnswer(call.id, port: 41000))
    let to = try #require(await peer.next(1)["To"])
    await peer.inject(try inDialog("ACK", invite: invite, to: to, sequence: 42))
    _ = try await nextCall(.active, events: &events)

    var change = try inDialog("INVITE", invite: invite, to: to, sequence: 43)
    change["X-Transfer-From"] = nil
    change["Remote-Party-ID"] = "<sip:original@example.com>;party=calling"
    change["Content-Type"] = "application/sdp"
    change.body = try AudioSDP.offer(address: "192.0.2.22", port: 43000, codecs: [.pcma]).encoded()
    await peer.inject(change)
    #expect(try await peer.next(2).status == 200)
    let restored = try await nextCall(.active, events: &events)
    #expect(restored.id == call.id && restored.remoteURI == call.remoteURI)
    #expect(restored.remoteInvite?.sequence == 43)
    #expect(restored.remoteInvite?.headers == [SIPHeader("Remote-Party-ID", "<sip:original@example.com>;party=calling")])
    #expect(await client.negotiatedCodec(for: call.id) == .pcma)
    await client.disconnect()
}

@Suite(.timeLimit(.minutes(1))) struct IncomingRetryTests {
    @Test func retransmittingAnInviteAfterAFailedAnswerCannotRingAgain() async throws {
        let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await peer.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        let answer = try await client.audioAnswer(call.id, port: 41000)
        await peer.failNextResponse(200)
        await #expect(throws: SIPKitError.self) { try await client.answer(call.id, description: answer) }
        let attempted = try await peer.next(1)
        #expect(try await nextCall(.failed, events: &events).id == call.id)
        await peer.inject(invite)
        let final = try await peer.next(2)
        #expect(final.status == 487)
        #expect(final["To"] == attempted["To"])
        #expect(await client.calls.isEmpty)
        await peer.inject(invite)
        #expect(try await peer.next(3) == final)
        await client.disconnect()
    }

    @Test func reconnectCannotReplayRingingAfterTheIncomingCallWasLost() async throws {
        let first = TestTransport(), second = TestTransport()
        let transports = TestTransportSequence([first, second])
        let client = try SIPClient(account: account(), transportFactory: { transports.next() })
        try await client.connect()
        var events = client.events.makeAsyncIterator()
        let invite = try incoming()
        await first.inject(invite)
        let call = try await nextCall(.incoming, events: &events)
        try await client.ring(call.id)
        let ringing = try await first.next(1)
        let reconnect = Task { try await client.reconnect() }
        await second.inject(reply(try await second.next(0)))
        try await reconnect.value
        #expect(try await nextCall(.failed, events: &events).id == call.id)
        await second.inject(invite)
        let response = try await second.next(1)
        #expect(response.status == 487 && response["To"] == ringing["To"])
        #expect(await client.calls.isEmpty)
        // A new transaction with a higher CSeq is a fresh attempt.
        var retry = invite
        retry["Via"] = "SIP/2.0/TLS 192.0.2.20:5061;branch=z9hG4bK-retry"
        retry["CSeq"] = "43 INVITE"
        await second.inject(retry)
        #expect(try await second.next(2).status == 100)
        #expect(try await nextCall(.incoming, events: &events).id != call.id)
        await client.disconnect()
    }
}

@Test(.timeLimit(.minutes(1))) func unusableTargetOnAcceptedHoldGetsAcknowledgedAndClosedOnTheLastRoute() async throws {
    let peer = TestTransport(), client = try SIPClient(account: account(), transportFactory: { peer })
    try await client.connect()
    var events = client.events.makeAsyncIterator()
    let offer = try await client.audioOffer(port: 41000)
    let id = try await client.dial(SIPURI("sip:200@example.com"), offer: offer)
    let invite = try await peer.next(0)
    let answer = try AudioSDP.answer(to: offer, address: "192.0.2.20", port: 42000)
    await peer.inject(reply(invite, body: try answer.encoded()))
    let initialACK = try await peer.next(1)
    _ = try await nextCall(.active, events: &events)
    let hold = Task { try await client.setHeld(true, callID: id) }
    let update = try await peer.next(2)
    let held = try AudioSDP.answer(to: SessionDescription(data: update.body), address: "192.0.2.20", port: 42000)
    var accepted = reply(update, body: try held.encoded())
    accepted["Contact"] = "<sip:200@>"
    await peer.inject(accepted)
    await #expect(throws: SIPKitError.self) { try await hold.value }
    try #require(await client.calls.isEmpty)
    let ack = try await peer.next(3)
    #expect(ack.startLine == initialACK.startLine && ack.cseq?.number == update.cseq?.number)
    let bye = try await peer.next(4)
    #expect(bye.method == "BYE" && bye["Call-ID"] == invite["Call-ID"])
    await peer.inject(reply(bye))
    await peer.inject(accepted)
    #expect(try await peer.next(5) == ack)
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func datagramRegistrationRetransmitsAndRejectsSecureTargets() async throws {
    let peer = TestTransport(info: .init(localAddress: "192.0.2.10", localPort: 50610, isDatagram: true))
    let client = try SIPClient(account: account(), transportFactory: { peer })
    let registration = Task { try await client.register() }
    let first = try await peer.next(0)
    #expect(first["Via"]?.hasPrefix("SIP/2.0/UDP ") == true)
    #expect(first["Via"]?.contains(";alias") == false)
    #expect(first["Contact"]?.contains(";transport=udp") == true)
    #expect(try await peer.next(1) == first)
    await peer.inject(reply(first, extra: [.init("Contact", try #require(first["Contact"])), .init("Expires", "300")]))
    try await registration.value
    let offer = try await client.audioOffer(port: 40000)
    await #expect(throws: SIPKitError.self) { try await client.dial(SIPURI("sips:200@example.com"), offer: offer) }
    await client.disconnect()
}

@Test(.timeLimit(.minutes(1))) func registrationHandlesFreshNonceButStopsOnRepeatedRejection() async throws {
    let peer = TestTransport()
    let client = try SIPClient(account: account(), transportFactory: { peer })
    let registration = Task { try await client.register() }
    for (index, nonce) in ["first", "second", "second"].enumerated() {
        let request = try await peer.next(index)
        if index > 0 { #expect(request["Authorization"] != nil) }
        let challenge = SIPHeader("WWW-Authenticate", "Digest realm=\"test\", nonce=\"\(nonce)\", qop=\"auth\"")
        await peer.inject(reply(request, status: 401, extra: [challenge]))
    }
    do { try await registration.value; Issue.record("Expected a terminal registration failure") }
    catch SIPKitError.sipResponse(let status, _) { #expect(status == 401) }
    #expect(await peer.count == 3)
    await client.disconnect()
}

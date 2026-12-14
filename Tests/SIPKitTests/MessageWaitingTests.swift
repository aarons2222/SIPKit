import Foundation
import Testing
@testable import SIPKit

private final class MessageWaitingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [Int] = []

    var counts: [Int] { lock.withLock { received } }
    func record(_ count: Int) { lock.withLock { received.append(count) } }
}

private func notification(
    user: String = "alice",
    event: String = "message-summary",
    subscriptionState: String = "terminated",
    type: String = "application/simple-message-summary",
    body: String = "Messages-Waiting: yes\r\nVoice-Message: 1/0 (0/0)\r\n"
) throws -> SIPMessage {
    SIPMessage(.request(method: "NOTIFY", uri: try SIPURI("sip:\(user)@192.0.2.10:50610")), headers: [
        .init("Via", "SIP/2.0/TLS 192.0.2.20:5061;branch=z9hG4bK\(UUID().uuidString)"),
        .init("From", "<sip:\(user)@example.test>;tag=peer-tag"),
        .init("To", "<sip:\(user)@example.test>"),
        .init("Call-ID", UUID().uuidString),
        .init("CSeq", "42 NOTIFY"),
        .init("Event", event),
        .init("Subscription-State", subscriptionState),
        .init("Content-Type", type)
    ], body: Data(body.utf8))
}

private func client(for peer: TestTransport, recorder: MessageWaitingRecorder? = nil) throws -> SIPClient {
    var account = try SIPAccount(username: "alice", password: "local-test", domain: "example.test")
    if let recorder { account.onMessageWaiting = { recorder.record($0) } }
    return SIPClient(account: account, transportFactory: { peer })
}

@Suite(.timeLimit(.minutes(1))) struct MessageWaitingTests {
    @Test func unsolicitedSummaryAfterRegistrationAcknowledgesRetransmissionOnce() async throws {
        let peer = TestTransport(), recorder = MessageWaitingRecorder()
        let client = try client(for: peer, recorder: recorder)
        let registration = Task { try await client.register() }
        let register = try await peer.next(0)
        #expect(register["Allow"]?.contains("NOTIFY") == true)
        await peer.inject(reply(register))
        try await registration.value

        let notify = try notification()
        await peer.inject(notify)
        let acknowledged = try await peer.next(1)
        #expect(acknowledged.status == 200)
        await peer.inject(notify)
        #expect(try await peer.next(2) == acknowledged)

        var empty = try notification(body: "Messages-Waiting: no\r\nVoice-Message: 0/0\r\n")
        empty["Event"] = nil
        empty["o"] = "message-summary"
        await peer.inject(empty)
        #expect(try await peer.next(3).status == 200)
        // The next response confirms the client finished handling the previous NOTIFY.
        var options = try notification()
        options.startLine = .request(method: "OPTIONS", uri: try SIPURI("sip:alice@example.test"))
        options["CSeq"] = "43 OPTIONS"
        options.body = Data()
        await peer.inject(options)
        #expect(try await peer.next(4).status == 200)
        #expect(recorder.counts == [1, 0])
        await client.disconnect()
    }

    @Test(arguments: [
        "Messages-Waiting: yes\r\nVoice-Message: -1/0\r\n",
        "Messages-Waiting: yes\r\nVoice-Message: 4294967296/0\r\n",
        "Messages-Waiting: yes\r\nVoice-Message: 1/0 (0/4294967296)\r\n",
        "Messages-Waiting: yes\r\nVoice-Message: 1/0\r\nVoice-Message: 2/0\r\n",
        "Voice-Message: 1/0\r\n",
        "Messages-Waiting: yes\r\n\r\nVoice-Message: 1/0\r\n",
        "Messages-Waiting: yes\r\nVoice-Message: 1/0\r\n" + String(repeating: " ", count: 4_096)
    ])
    func rejectsMalformedOrOversizedSummaries(_ body: String) async throws {
        let peer = TestTransport(), recorder = MessageWaitingRecorder()
        let client = try client(for: peer, recorder: recorder)
        try await client.connect()
        await peer.inject(try notification(body: body))
        #expect(try await peer.next(0).status == 400)
        await client.disconnect()
        #expect(recorder.counts.isEmpty)
    }

    @Test func rejectsOtherPackagesAndNotificationsForOtherAccounts() async throws {
        let peer = TestTransport(), recorder = MessageWaitingRecorder()
        let client = try client(for: peer, recorder: recorder)
        try await client.connect()
        let rejected = try [
            (notification(event: "presence"), 489),
            (notification(user: "bob"), 481),
            (notification(subscriptionState: "active"), 481),
            (notification(type: "text/plain"), 415)
        ]
        for (index, entry) in rejected.enumerated() {
            await peer.inject(entry.0)
            #expect(try await peer.next(index).status == entry.1)
        }
        await client.disconnect()
        #expect(recorder.counts.isEmpty)
    }

    @Test func signingOutSuppressesPendingAndLateVoicemailUpdates() async throws {
        let peer = TestTransport(), recorder = MessageWaitingRecorder()
        let client = try client(for: peer, recorder: recorder)
        let registration = Task { try await client.register() }
        await peer.inject(reply(try await peer.next(0)))
        try await registration.value
        await peer.pauseNextResponse(200)
        await peer.inject(try notification())
        #expect(try await peer.next(1).status == 200)
        let removal = Task { try await client.unregister() }
        let request = try await peer.next(2)
        await peer.resumeSend()
        await peer.inject(reply(request))
        try await removal.value
        await peer.inject(try notification())
        #expect(try await peer.next(3).status == 481)
        #expect(recorder.counts.isEmpty)
        await client.disconnect()
    }

    @Test func applicationsWithoutAMessageWaitingHandlerDoNotAcceptNotifications() async throws {
        let peer = TestTransport(), client = try client(for: peer)
        try await client.connect()
        await peer.inject(try notification())
        #expect(try await peer.next(0).status == 405)
        await client.disconnect()
    }
}

import Foundation
import Testing
@testable import SIPKit

private actor FlowPeer: SIPOutboundTransport {
    nonisolated let wire: TestTransport
    nonisolated var messages: AsyncThrowingStream<SIPMessage, Error> { wire.messages }
    private(set) var outbound = false
    private(set) var timer: UInt32?
    private let failsRemovalWrite: Bool

    init(_ address: String = "10.0.0.8", port: UInt16 = 52000, failsRemovalWrite: Bool = false) {
        wire = TestTransport(info: .init(localAddress: address, localPort: port))
        self.failsRemovalWrite = failsRemovalWrite
    }
    func connect() async -> SIPConnectionInfo { await wire.connect() }
    func send(_ message: SIPMessage) async throws {
        if failsRemovalWrite, message.method == "REGISTER", message["Expires"] == "0" {
            throw SIPKitError.transport("Registration removal write failed")
        }
        try await wire.send(message)
    }
    func close() async { await wire.close() }
    func setRegistrationKeepAlive(outbound: Bool, flowTimer: UInt32?) { self.outbound = outbound; timer = flowTimer }
}

private let installation = UUID(uuidString: "04d4f0d7-69b5-4593-a0b9-ca905a0cad60")!
private let identifiers = ";reg-id=1;+sip.instance=\"<urn:uuid:\(installation.uuidString.lowercased())>\""

private final class InviteDiscardCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private func flowAccount(_ user: String = "270") throws -> SIPAccount {
    var account = try SIPAccount(username: user, password: "local-test", domain: "example.test")
    account.registrationInstanceID = installation
    account.transactionTimeout = .seconds(2)
    return account
}

private func mapped(_ request: SIPMessage, status: Int = 200, extra: [SIPHeader] = []) -> SIPMessage {
    var response = reply(request, status: status, extra: extra)
    response["Via"] = request["Via"]!.replacingOccurrences(of: ";rport", with: ";received=198.51.100.30;rport=51678")
    return response
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct RegistrationTests {
    @Test(arguments: [false, true]) func bindingQueryAuthenticatesWithoutChangingContacts(_ hasBindings: Bool) async throws {
        let peer = FlowPeer(), account = try flowAccount("alice")
        let query = Task { try await SIPClient.queryRegistrationBindings(for: account, transportFactory: { peer }) }
        let initial = try await peer.wire.next(0)
        let challenge = SIPHeader("WWW-Authenticate", "Digest realm=\"test\",nonce=\"read\",qop=\"auth\"")
        await peer.wire.inject(mapped(initial, status: 401, extra: [challenge]))
        let authenticated = try await peer.wire.next(1)
        for request in [initial, authenticated] {
            #expect(request.method == "REGISTER")
            #expect(request["To"] == "<sip:alice@example.test>")
            #expect(request.values(for: "Contact").isEmpty)
            #expect(request["Expires"] == nil && request["Supported"] == nil)
            #expect(request["Via"]?.hasSuffix(";rport") == true)
        }
        #expect(authenticated["Authorization"] != nil)
        #expect(authenticated["Call-ID"] == initial["Call-ID"])
        #expect(authenticated.cseq?.number == initial.cseq!.number + 1)
        let contacts: [SIPHeader] = hasBindings ? [
            .init("Contact", "<sip:alice@192.0.2.20:5061;transport=tls>;expires=83"),
            .init("Contact", "<sip:alice@198.51.100.30:5061;transport=tls>")
        ] : []
        await peer.wire.inject(reply(authenticated, extra: contacts))
        #expect(try await query.value == (hasBindings ? [83, nil] : []))
        #expect(await peer.wire.closed)
        #expect(await !peer.outbound)
    }

    @Test func legacyTLSRegistrationMatchesChallengeRefreshAndRemoval() async throws {
        var account = try flowAccount("alice")
        account.registrationMode = .legacyTLSContact
        let peer = FlowPeer(), client = SIPClient(account: account, transportFactory: { peer })
        let registration = Task { try await client.register() }
        let initial = try await peer.wire.next(0)
        #expect(initial["Expires"] == "300")
        #expect(initial.values(for: "Contact") == ["<sip:alice@10.0.0.8:52000;ob>"])
        #expect(initial["Supported"] == nil)
        #expect(initial["Via"]?.hasPrefix("SIP/2.0/TLS ") == true)
        #expect(initial["Via"]?.hasSuffix(";rport;alias") == true)

        let challenge = SIPHeader("WWW-Authenticate", "Digest realm=\"test\",nonce=\"n\",qop=\"auth\"")
        await peer.wire.inject(mapped(initial, status: 401, extra: [challenge]))
        let authenticated = try await peer.wire.next(1)
        let contact = "<sip:alice@198.51.100.30:51678;transport=TLS;ob>"
        #expect(authenticated.values(for: "Contact") == [contact])
        #expect(authenticated["Supported"] == nil)
        #expect(authenticated["Authorization"]?.contains("nc=00000001") == true)
        #expect(authenticated["Via"]?.hasPrefix("SIP/2.0/TLS 198.51.100.30:51678;") == true)
        #expect(authenticated["Via"]?.hasSuffix(";rport;alias") == true)
        #expect(authenticated["Call-ID"] == initial["Call-ID"])
        #expect(authenticated.cseq?.number == initial.cseq!.number + 1)
        await peer.wire.inject(reply(authenticated))
        try await registration.value
        #expect(await !peer.outbound)

        let renewal = Task { try await client.register() }
        let refresh = try await peer.wire.next(2)
        #expect(refresh.values(for: "Contact") == [contact])
        #expect(refresh["Supported"] == nil)
        await peer.wire.inject(reply(refresh))
        try await renewal.value

        let retirement = Task { try await client.retire() }
        let removal = try await peer.wire.next(3)
        #expect(removal["Expires"] == "0")
        #expect(removal.values(for: "Contact") == [contact])
        #expect(removal["Supported"] == nil)
        await peer.wire.inject(mapped(removal, status: 401, extra: [challenge]))
        let authenticatedRemoval = try await peer.wire.next(4)
        #expect(authenticatedRemoval["Expires"] == "0")
        #expect(authenticatedRemoval.values(for: "Contact") == [contact])
        #expect(authenticatedRemoval["Authorization"] != nil)
        await peer.wire.inject(reply(authenticatedRemoval))
        try await retirement.value
        #expect(await peer.wire.closed)
    }

    @Test func legacyTLSRegistrationDoesNotChangeDialogContact() async throws {
        var account = try flowAccount("alice")
        account.registrationMode = .legacyTLSContact
        let peer = FlowPeer(), client = SIPClient(account: account, transportFactory: { peer })
        let registration = Task { try await client.register() }
        let request = try await peer.wire.next(0)
        await peer.wire.inject(reply(request))
        try await registration.value

        let destination = try SIPURI("sip:bob@example.test")
        _ = try await client.dial(destination, offer: OpusSDP.offer(address: "10.0.0.8", port: 40200))
        let invite = try await peer.wire.next(1)
        #expect(invite["Contact"] == "<sip:alice@10.0.0.8:52000;transport=tls;ob>")
        #expect(invite["Via"]?.hasSuffix(";rport;alias") == true)
        await client.disconnect()
    }

    @Test func authenticatedRegistrationRefreshAndRemovalUseTheSameInstance() async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let task = Task { try await client.register() }
        let initial = try await peer.wire.next(0)
        #expect(initial.startLine == .request(method: "REGISTER", uri: try SIPURI("sip:example.test:5061")))
        #expect(initial["To"] == "<sip:270@example.test>")
        #expect(initial["Expires"] == "300")
        #expect(initial["Supported"] == "outbound, path")
        #expect(initial["Contact"] == "<sip:270@10.0.0.8:52000;transport=tls;ob>" + identifiers)
        let challenge = SIPHeader("WWW-Authenticate", "Digest realm=\"test\",nonce=\"n\",qop=\"auth\"")
        await peer.wire.inject(mapped(initial, status: 401, extra: [challenge]))
        let auth = try await peer.wire.next(1)
        let publicContact = "<sip:270@198.51.100.30:51678;transport=tls;ob>" + identifiers
        #expect(auth.values(for: "Contact") == [publicContact])
        #expect(auth["Via"]?.hasPrefix("SIP/2.0/TLS 198.51.100.30:51678;") == true)
        #expect(auth["Authorization"]?.contains("nc=00000001") == true)
        var ack = reply(auth, extra: [.init("Require","Outbound"), .init("Flow-Timer","120")])
        ack["Contact"] = publicContact + ";expires=150"
        await peer.wire.inject(ack); try await task.value
        #expect(await peer.outbound)
        #expect(await peer.timer == 120)
        guard case .registered(let expiry) = await client.registrationState else { Issue.record("Registration failed"); return }
        #expect((148...150).contains(expiry.timeIntervalSinceNow))

        let renewal = Task { try await client.register() }
        let refresh = try await peer.wire.next(2)
        #expect(refresh["Call-ID"] == initial["Call-ID"] && refresh["From"] == initial["From"])
        #expect(refresh.cseq?.number == auth.cseq!.number + 1 && refresh["Contact"] == publicContact)
        await peer.wire.inject(reply(refresh, extra: [.init("Require","outbound")]))
        try await renewal.value
        let retirement = Task { try await client.retire() }
        let removal = try await peer.wire.next(3)
        #expect(removal["Expires"] == "0" && removal.values(for: "Contact") == [publicContact])
        #expect(removal["Allow"] == nil)
        await peer.wire.inject(reply(removal)); try await retirement.value
        #expect(await peer.wire.closed)
    }

    @Test func registrarWithoutOutboundGetsAnAtomicNATCorrection() async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let task = Task { try await client.register() }
        let first = try await peer.wire.next(0)
        await peer.wire.inject(mapped(first))
        let update = try await peer.wire.next(1)
        #expect(update.values(for: "Contact") == ["<sip:270@198.51.100.30:51678;transport=tls;ob>",
                                                   "<sip:270@10.0.0.8:52000;transport=tls;ob>;expires=0" + identifiers])
        #expect(update["Call-ID"] == first["Call-ID"])
        await peer.wire.inject(reply(update))
        try await task.value
        #expect(await !peer.outbound)
        await client.disconnect()
    }

    @Test func reconnectReplacesAnOutboundFlowWithoutUnregisteringItsSuccessor() async throws {
        let first = FlowPeer(), second = FlowPeer("10.0.0.9", port: 52001)
        // The factory is synchronous and transport creation can move between executors.
        let pool = FlowSequence([first, second])
        let client = try SIPClient(account: flowAccount(), transportFactory: { pool.next() })
        let initial = Task { try await client.register() }
        let start = try await first.wire.next(0)
        await first.wire.inject(reply(start, extra: [.init("Require","outbound")]))
        try await initial.value
        let reconnect = Task { try await client.reconnect() }
        let replacement = try await second.wire.next(0)
        #expect(replacement.values(for: "Contact") == ["<sip:270@10.0.0.9:52001;transport=tls;ob>" + identifiers])
        #expect(replacement["Call-ID"] == start["Call-ID"])
        await second.wire.inject(reply(replacement, extra: [.init("Require","outbound")]))
        try await reconnect.value
        await client.disconnect()
    }

    @Test func legacyProxyCanDeclineOutboundAndNegotiateALongerRegistration() async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let task = Task { try await client.register() }
        let offer = try await peer.wire.next(0)
        await peer.wire.inject(reply(offer, status: 439))
        let legacy = try await peer.wire.next(1)
        #expect(legacy["Supported"] == nil && legacy.values(for: "Contact") == ["<sip:270@10.0.0.8:52000;transport=tls>"])
        await peer.wire.inject(reply(legacy, status: 423, extra: [.init("Min-Expires","600")]))
        let retry = try await peer.wire.next(2)
        #expect(retry["Expires"] == "600")
        await peer.wire.inject(reply(retry))
        try await task.value
        let renewal = Task { try await client.register() }
        let refresh = try await peer.wire.next(3)
        #expect(refresh["Expires"] == "600" && refresh["Supported"] == nil)
        await peer.wire.inject(reply(refresh)); try await renewal.value
        await client.disconnect()
    }

    @Test func learnedServiceRoutesApplyToInitialCallsAndTheirAuthenticatedRetries() async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let register = try await peer.wire.next(0)
        let strict = try SIPURI("sip:edge.example.test")
        let loose = "<sip:service.example.test;lr>"
        await peer.wire.inject(reply(register, extra: [.init("Service-Route","<\(strict)>, \(loose)")]))
        try await registration.value
        let target = try SIPURI("sip:271@example.test")
        _ = try await client.dial(target, offer: OpusSDP.offer(address: "10.0.0.8", port: 40200))
        let call = try await peer.wire.next(1)
        #expect(call.startLine == .request(method: "INVITE", uri: strict))
        #expect(call.values(for: "Route") == [loose, "<\(target)>"])
        #expect(call["To"] == "<\(target)>")
        await peer.wire.inject(reply(call, status: 407, extra: [.init("Proxy-Authenticate","Digest realm=\"test\",nonce=\"route\",qop=\"auth\"")]))
        let failureAck = try await peer.wire.next(2), retry = try await peer.wire.next(3)
        #expect(failureAck.values(for: "Route") == call.values(for: "Route"))
        #expect(retry.startLine == call.startLine && retry.values(for: "Route") == call.values(for: "Route"))
        #expect(retry["Proxy-Authorization"]?.contains("uri=\"\(strict)\"") == true)
        await peer.wire.inject(reply(retry, status: 486))
        _ = try await peer.wire.next(4)
        await client.disconnect()
    }

    @Test func aResponseListingOnlyAnotherOutboundBindingRetriesRegistration() async throws {
        let peer = FlowPeer(), client = SIPClient(account: try flowAccount(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let first = try await peer.wire.next(0)
        let contact = try #require(first["Contact"])
        let foreign = contact.replacingOccurrences(of: ";reg-id=1;", with: ";reg-id=2;")
        #expect(foreign != contact)
        var mismatched = reply(first, extra: [.init("Require", "outbound"), .init("Expires", "300")])
        mismatched["Contact"] = foreign + ";expires=150"
        await peer.wire.inject(mismatched)
        do {
            try await registration.value
            Issue.record("A different flow's contact confirmed registration")
        } catch {
            guard case .failed = await client.registrationState else {
                Issue.record("The missing binding did not fail registration")
                return
            }
        }

        let retry = try await peer.wire.next(1)
        #expect(retry["Contact"] == contact)
        var confirmed = reply(retry, extra: [.init("Require", "outbound")])
        confirmed["Contact"] = contact + ";expires=150"
        await peer.wire.inject(confirmed)
        try await client.register(forceRefresh: false)
        guard case .registered(let expiry) = await client.registrationState else {
            Issue.record("The retry did not register the account")
            return
        }
        #expect(expiry.timeIntervalSinceNow > 145)
        await client.disconnect()
    }

    @Test(arguments: [nil as String?, "<sip:270@198.51.100.31:50100;transport=tls>;expires=120"])
    func aMissingOrForeignContactCannotConfirmRegistration(_ returnedContact: String?) async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let request = try await peer.wire.next(0)
        var response = reply(request, extra: [.init("Expires", "300")])
        response["Contact"] = returnedContact
        await peer.wire.inject(response)

        do {
            try await registration.value
            Issue.record("Registration succeeded without its own Contact")
        } catch {
            guard case .failed = await client.registrationState else {
                Issue.record("An unconfirmed binding did not fail registration")
                return
            }
        }

        let retry = try await peer.wire.next(1)
        #expect(retry["Contact"] == request["Contact"])
        await peer.wire.inject(reply(retry, extra: [.init("Require", "outbound")]))
        try await client.register(forceRefresh: false)
        guard case .registered = await client.registrationState else {
            Issue.record("The registrar's own Contact did not confirm registration on retry")
            return
        }
        await client.disconnect()
    }

    enum HandoffResponse: Sendable { case confirmed, missing, retainsBinding, retainsBindingWithoutExpiry }

    @Test(arguments: [HandoffResponse.confirmed, .missing, .retainsBinding, .retainsBindingWithoutExpiry])
    func aPooledAccountHandoffReusesOnlyAConfirmedConnection(_ response: HandoffResponse) async throws {
        let confirmRemoval = response == .confirmed
        let first = FlowPeer(), replacement = FlowPeer(port: 52001)
        let transports = FlowSequence([first, replacement])
        let pool = SIPTLSConnectionPool { _ in transports.next() }
        var settings = try flowAccount()
        settings.transactionTimeout = .seconds(1)
        let oldAccount = settings
        let old = SIPClient(account: oldAccount, transportFactory: { pool.transport(for: oldAccount) })
        let nextAccount = try flowAccount("271")
        let next = SIPClient(account: nextAccount, transportFactory: { pool.transport(for: nextAccount) })

        let registering = Task { try await old.register() }
        let binding = try await first.wire.next(0)
        await first.wire.inject(reply(binding, extra: [.init("Require", "outbound")]))
        try await registering.value

        let retirement = Task { try await old.retireForAccountSwitch() }
        let remove = try await first.wire.next(1)
        #expect(remove["Expires"] == "0" && remove["Contact"] == binding["Contact"])
        switch response {
        case .confirmed:
            #expect(!(await first.wire.closed))
            await first.wire.inject(reply(remove, status: 401, extra: [
                .init("WWW-Authenticate", "Digest realm=\"test\",nonce=\"handoff\",qop=\"auth\"")
            ]))
            let authenticated = try await first.wire.next(2)
            #expect(authenticated["Authorization"] != nil && authenticated["Expires"] == "0")
            #expect(authenticated["Contact"] == binding["Contact"])
            await first.wire.inject(reply(authenticated))
            try await retirement.value
            #expect(!(await first.wire.closed))
        case .missing:
            await #expect(throws: SIPKitError.timedOut) { try await retirement.value }
            #expect(await first.wire.closed)
        case .retainsBinding, .retainsBindingWithoutExpiry:
            let contact = try #require(binding["Contact"])
            let expiry = response == .retainsBinding ? ";expires=180" : ""
            await first.wire.inject(reply(remove, extra: [.init("Contact", contact + expiry)]))
            await #expect(throws: (any Error).self) { try await retirement.value }
            #expect(await first.wire.closed)
        }

        let expectedPeer = confirmRemoval ? first : replacement
        let registration = Task { try await next.register() }
        let nextBinding = try await expectedPeer.wire.next(confirmRemoval ? 3 : 0)
        #expect(nextBinding["To"] == "<sip:271@example.test>")
        #expect(nextBinding["Expires"] != "0")
        await expectedPeer.wire.inject(reply(nextBinding, extra: [.init("Require", "outbound")]))
        try await registration.value
        #expect(await next.localConnection?.localPort == (confirmRemoval ? 52000 : 52001))
        await next.disconnect()
        #expect(await expectedPeer.wire.closed)
    }

    @Test(arguments: [true, false])
    func selectedAccountRegistersBeforePreviousRemovalCompletes(_ confirmRemoval: Bool) async throws {
        let peer = FlowPeer(), pool = SIPTLSConnectionPool { _ in peer }
        var settings = try flowAccount("271")
        settings.registrationMode = .legacyTLSContact
        settings.transactionTimeout = .seconds(1)
        let oldAccount = settings
        let old = SIPClient(account: oldAccount, transportFactory: { pool.transport(for: oldAccount) })
        let oldRegistration = Task { try await old.register() }
        let oldContact = try await peer.wire.next(0)
        await peer.wire.inject(reply(oldContact))
        try await oldRegistration.value

        let ready = AsyncStream<Void>.makeStream()
        let retirement = Task { try await old.retireForAccountSwitch { ready.continuation.finish() } }
        let removal = try await peer.wire.next(1)
        #expect(removal["Expires"] == "0" && removal["Contact"] == oldContact["Contact"])
        for await _ in ready.stream {}

        let selectedAccount = try flowAccount("270")
        let selected = SIPClient(account: selectedAccount, transportFactory: { pool.transport(for: selectedAccount) })
        let restoration = Task { try await selected.register() }
        let selectedContact = try await peer.wire.next(2)
        #expect(selectedContact["To"] == "<sip:270@example.test>")
        #expect(selectedContact["Call-ID"] != removal["Call-ID"])

        let challenge = SIPHeader("WWW-Authenticate", #"Digest realm="test",nonce="selected",qop="auth""#)
        await peer.wire.inject(reply(selectedContact, status: 401, extra: [challenge]))
        let selectedAuth = try await peer.wire.next(3)
        #expect(selectedAuth["Call-ID"] == selectedContact["Call-ID"])
        #expect(selectedAuth["Authorization"]?.contains(#"username="270""#) == true)

        if confirmRemoval {
            let oldChallenge = SIPHeader("WWW-Authenticate", #"Digest realm="test",nonce="old",qop="auth""#)
            await peer.wire.inject(reply(removal, status: 401, extra: [oldChallenge]))
            let oldAuth = try await peer.wire.next(4)
            #expect(oldAuth["Authorization"]?.contains(#"username="271""#) == true)
            #expect(oldAuth["Call-ID"] == removal["Call-ID"] && oldAuth["Expires"] == "0")
            await peer.wire.inject(reply(selectedAuth, extra: [.init("Require", "outbound")]))
            try await restoration.value
            await peer.wire.inject(reply(oldAuth))
            try await retirement.value
        } else {
            await peer.wire.inject(reply(selectedAuth, extra: [.init("Require", "outbound")]))
            try await restoration.value
            await #expect(throws: SIPKitError.timedOut) { try await retirement.value }
        }

        #expect(await selected.localConnection?.localPort == 52000)
        #expect(!(await peer.wire.closed))
        await selected.disconnect()
        #expect(await peer.wire.closed)
    }

    @Test func incomingAccountRegistersOnFreshTLSWhileOldRemovalIsPending() async throws {
        let first = FlowPeer(), replacement = FlowPeer(port: 52001)
        let transports = FlowSequence([first, replacement])
        let pool = SIPTLSConnectionPool { _ in transports.next() }
        let oldAccount = try flowAccount("270")
        let old = SIPClient(account: oldAccount, transportFactory: { pool.transport(for: oldAccount) })
        let registration = Task { try await old.register() }
        let binding = try await first.wire.next(0)
        await first.wire.inject(reply(binding, extra: [.init("Require", "outbound")]))
        try await registration.value

        let ready = AsyncStream<Void>.makeStream()
        let retirement = Task { try await old.retireForAccountSwitch { ready.continuation.finish() } }
        let removal = try await first.wire.next(1)
        #expect(removal["Expires"] == "0" && removal["Contact"] == binding["Contact"])
        for await _ in ready.stream {}
        await pool.closeIdleConnection()

        let nextAccount = try flowAccount("271")
        let next = SIPClient(account: nextAccount, transportFactory: { pool.transport(for: nextAccount) })
        let incoming = Task { try await next.register() }
        let nextBinding = try await replacement.wire.next(0)
        #expect(nextBinding["To"] == "<sip:271@example.test>")
        await replacement.wire.inject(reply(nextBinding, extra: [.init("Require", "outbound")]))
        try await incoming.value
        await #expect(throws: (any Error).self) { try await retirement.value }
        #expect(await first.wire.closed)
        #expect(await next.localConnection?.localPort == 52001)
        await next.disconnect()
    }

    @Test func handoffWaitsForFallbackRemovalIfTheWriteFails() async throws {
        let first = FlowPeer(failsRemovalWrite: true), replacement = FlowPeer(port: 52001)
        let transports = FlowSequence([first, replacement])
        let pool = SIPTLSConnectionPool { _ in transports.next() }
        let account = try flowAccount("271")
        let old = SIPClient(account: account, transportFactory: { pool.transport(for: account) })
        let registration = Task { try await old.register() }
        let binding = try await first.wire.next(0)
        await first.wire.inject(reply(binding, extra: [.init("Require", "outbound")]))
        try await registration.value

        let notifications = InviteDiscardCounter()
        let retirement = Task { try await old.retireForAccountSwitch { notifications.increment() } }
        let removal = try await replacement.wire.next(0)
        #expect(removal["Expires"] == "0" && removal["Contact"] == binding["Contact"])
        #expect(notifications.count == 0)
        await replacement.wire.inject(reply(removal))
        try await retirement.value
        #expect(notifications.count == 1)
    }

    @Test func aPreviousAccountInviteIsReportedWithoutReachingTheNewOwner() async throws {
        let peer = FlowPeer(), discarded = InviteDiscardCounter()
        let pool = SIPTLSConnectionPool(onDiscardedPreviousAccountInvite: { discarded.increment() }) { _ in peer }
        let old = pool.transport(for: try flowAccount("270"))
        let handoff = try #require(old as? any SIPHandoffTransport)
        _ = try await old.connect()
        await handoff.retainForAccountSwitch()
        await old.close()

        let next = pool.transport(for: try flowAccount("271"))
        _ = try await next.connect()
        var messages = next.messages.makeAsyncIterator()
        func invite(_ uri: String, to: String) throws -> SIPMessage {
            SIPMessage(.request(method: "INVITE", uri: try SIPURI(uri)), headers: [.init("To", "<\(to)>")])
        }
        let staleTarget = try invite("sip:270@example.test", to: "sip:270@example.test")
        let staleTo = try invite("sip:service@example.test", to: "sip:270@example.test")
        let current = try invite("sip:271@example.test", to: "sip:270@example.test")
        await peer.wire.inject(staleTarget)
        await peer.wire.inject(staleTo)
        await peer.wire.inject(current)
        #expect(try await messages.next() == current)
        #expect(discarded.count == 2)
        await next.close()
    }

    enum TransportLossTiming: CaseIterable, Sendable { case beforeRemoval, duringRemoval, writingRemoval }

    @Test(arguments: TransportLossTiming.allCases, [true, false])
    func pooledAccountHandoffReconnectsAfterTransportLoss(
        _ timing: TransportLossTiming, _ registrarConfirmsRemoval: Bool
    ) async throws {
        let first = FlowPeer(failsRemovalWrite: timing == .writingRemoval)
        let replacement = FlowPeer(port: 52001)
        let transports = FlowSequence([first, replacement])
        let pool = SIPTLSConnectionPool { _ in transports.next() }
        var settings = try flowAccount()
        settings.registrationMode = .legacyTLSContact
        settings.transactionTimeout = .seconds(30)
        let account = settings
        let client = SIPClient(account: account, transportFactory: { pool.transport(for: account) })

        let registration = Task { try await client.register() }
        let binding = try await first.wire.next(0)
        await first.wire.inject(reply(binding))
        try await registration.value

        if timing == .beforeRemoval {
            await first.wire.failConnection()
            for await event in client.events {
                if case .disconnected = event { break }
            }
            #expect(await client.localConnection == nil)
        }

        let started = ContinuousClock.now
        let retirement = Task { try await client.retireForAccountSwitch() }
        if timing == .duringRemoval {
            let originalRemoval = try await first.wire.next(1)
            #expect(originalRemoval["Expires"] == "0")
            #expect(originalRemoval.values(for: "Contact") == binding.values(for: "Contact"))
            await first.wire.failConnection()
        }
        let removal = try await replacement.wire.next(0)
        #expect(removal["Expires"] == "0")
        #expect(removal.values(for: "Contact") == binding.values(for: "Contact"))
        #expect(removal["Call-ID"] == binding["Call-ID"])

        let challenge = SIPHeader("WWW-Authenticate", #"Digest realm="test",nonce="handoff",qop="auth""#)
        await replacement.wire.inject(mapped(removal, status: 401, extra: [challenge]))
        let authenticated = try await replacement.wire.next(1)
        #expect(authenticated["Authorization"]?.contains("nc=00000001") == true)
        #expect(authenticated["Expires"] == "0")
        #expect(authenticated.values(for: "Contact") == binding.values(for: "Contact"))

        if registrarConfirmsRemoval {
            await replacement.wire.inject(mapped(authenticated))
            try await retirement.value
            #expect(!(await replacement.wire.closed))
            await pool.closeIdleConnection()
        } else {
            await #expect(throws: (any Error).self) { try await retirement.value }
            #expect(started.duration(to: .now) < .seconds(10))
        }
        #expect(await first.wire.closed)
        #expect(await replacement.wire.closed)
    }

    @Test func closingIdleConnectionPreservesAnOwnerAndDiscardsARetiredFlow() async throws {
        let first = FlowPeer(), replacement = FlowPeer(port: 52001)
        let transports = FlowSequence([first, replacement])
        let pool = SIPTLSConnectionPool { _ in transports.next() }
        var settings = try flowAccount()
        settings.registrationMode = .legacyTLSContact
        let firstAccount = settings
        let firstClient = SIPClient(account: firstAccount, transportFactory: { pool.transport(for: firstAccount) })

        let registration = Task { try await firstClient.register() }
        let binding = try await first.wire.next(0)
        await first.wire.inject(reply(binding))
        try await registration.value

        await pool.closeIdleConnection()
        #expect(!(await first.wire.closed))

        let retirement = Task { try await firstClient.retireForAccountSwitch() }
        let removal = try await first.wire.next(1)
        #expect(removal["Expires"] == "0")
        #expect(removal["Contact"] == binding["Contact"])
        await pool.closeIdleConnection()
        #expect(!(await first.wire.closed))

        await first.wire.inject(reply(removal))
        try await retirement.value
        #expect(!(await first.wire.closed))
        await pool.closeIdleConnection()
        #expect(await first.wire.closed)

        var nextSettings = try flowAccount("271")
        nextSettings.registrationMode = .legacyTLSContact
        let nextAccount = nextSettings
        let nextClient = SIPClient(account: nextAccount, transportFactory: { pool.transport(for: nextAccount) })
        let nextRegistration = Task { try await nextClient.register() }
        let nextBinding = try await replacement.wire.next(0)
        #expect(nextBinding["To"] == "<sip:271@example.test>")
        await replacement.wire.inject(reply(nextBinding))
        try await nextRegistration.value
        #expect(await nextClient.localConnection?.localPort == 52001)
        await nextClient.disconnect()
    }

    @Test func overlappingClientsCanRetireAndRenewIndependently() async throws {
        let oldPeer = FlowPeer(), newPeer = FlowPeer(port: 52001), otherPeer = FlowPeer(port: 52002)
        let old = try SIPClient(account: flowAccount(), transportFactory: { oldPeer })
        let new = try SIPClient(account: flowAccount(), transportFactory: { newPeer })
        let other = try SIPClient(account: flowAccount("271"), transportFactory: { otherPeer })
        func register(_ client: SIPClient, _ peer: FlowPeer, foreign: String? = nil) async throws -> String {
            let task = Task { try await client.register() }
            let request = try await peer.wire.next(0)
            let contact = try #require(request["Contact"])
            var extra = [SIPHeader("Require", "outbound")]
            if let foreign { extra.append(.init("Contact", foreign + ";expires=5")) }
            extra.append(.init("Contact", contact + ";expires=150"))
            await peer.wire.inject(reply(request, extra: extra))
            try await task.value
            return contact
        }
        let first = try await register(old, oldPeer)
        let second = try await register(new, newPeer, foreign: first)
        let independent = try await register(other, otherPeer)
        #expect(first.contains(";reg-id=1;"))
        #expect(second.contains(";reg-id=2;"))
        #expect(independent.contains(";reg-id=1;"))
        guard case .registered(let expiry) = await new.registrationState else { Issue.record("Registration failed"); return }
        #expect(expiry.timeIntervalSinceNow > 145)
        let removing = Task { try await old.unregister() }
        let removal = try await oldPeer.wire.next(1)
        #expect(removal.values(for: "Contact") == [first] && removal["Expires"] == "0")
        await oldPeer.wire.inject(reply(removal)); try await removing.value
        try await old.unregister()
        try await old.retire()
        #expect(await oldPeer.wire.count == 2)

        let nextPeer = FlowPeer(port: 52003)
        let next = try SIPClient(account: flowAccount(), transportFactory: { nextPeer })
        #expect(try await register(next, nextPeer).contains(";reg-id=1;"))
        let renewal = Task { try await new.register() }
        let refresh = try await newPeer.wire.next(1)
        #expect(refresh.values(for: "Contact") == [second])
        await newPeer.wire.inject(reply(refresh, extra: [.init("Require", "outbound")]))
        try await renewal.value
        await new.disconnect(); await other.disconnect(); await next.disconnect()
    }

    @Test(arguments: [true, false])
    func registrarConfirmsItsBindingThroughGlobalExpiryOrAReplacementContact(_ usesGlobalExpiry: Bool) async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let request = try await peer.wire.next(0)
        let contact = try #require(request["Contact"])
        var headers: [SIPHeader] = [.init("Require", "outbound")]
        if usesGlobalExpiry {
            headers.append(.init("Contact", contact))
            headers.append(.init("Expires", "120"))
        } else {
            headers.append(.init("Contact", contact + ";expires=0"))
            let replacement = contact.replacingOccurrences(of: "10.0.0.8:52000", with: "198.51.100.30:51678")
            headers.append(.init("Contact", replacement + ";expires=120"))
        }
        await peer.wire.inject(reply(request, extra: headers))
        try await registration.value
        guard case .registered(let expiry) = await client.registrationState else {
            Issue.record("The replacement Contact did not register")
            return
        }
        #expect((115...120).contains(expiry.timeIntervalSinceNow))
        await client.disconnect()
    }

    @Test(arguments: [200, 480])
    func aTemporarilyUnavailableBindingRetries(_ status: Int) async throws {
        let peer = FlowPeer(), client = try SIPClient(account: flowAccount(), transportFactory: { peer })
        let registration = Task { try await client.register() }
        let original = try await peer.wire.next(0)
        let contact = try #require(original["Contact"])
        let headers: [SIPHeader] = status == 200
            ? [.init("Require", "outbound"), .init("Contact", contact + ";expires=0"), .init("Expires", "300")]
            : [.init("Retry-After", "0")]
        await peer.wire.inject(reply(original, status: status, extra: headers))
        do {
            try await registration.value
            Issue.record("The registrar did not confirm a usable binding")
        } catch {
            guard case .failed = await client.registrationState else {
                Issue.record("Registration did not report the failure")
                return
            }
        }

        let retry = try await peer.wire.next(1)
        #expect(retry["Contact"] == contact && retry["Call-ID"] == original["Call-ID"])
        await peer.wire.inject(reply(retry, extra: [.init("Require", "outbound"), .init("Contact", contact + ";expires=120")]))
        try await client.register(forceRefresh: false)
        guard case .registered = await client.registrationState else {
            Issue.record("The retry did not restore the binding")
            return
        }
        await client.disconnect()
    }

    @Test func aRegistrationInstanceSurvivesConcurrentFirstUseAndRelaunch() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let ids = try await withThrowingTaskGroup(of: UUID.self, returning: Set<UUID>.self) { group in
            for _ in 0..<10 { group.addTask { try RegistrationIdentity.load(in: temp) } }
            var result: Set<UUID> = []
            for try await id in group { result.insert(id) }
            return result
        }
        let reopened = try RegistrationIdentity.load(in: temp)
        #expect(ids == [reopened])
    }

    @Test func onlyStreamBoundaryCRLFAcknowledgesAFlowKeepAlive() throws {
        var decoder = SIPStreamDecoder(), pongs = 0
        var msg = SIPMessage(.response(status: 200, reason: "OK"))
        msg.body = Data([13, 10, 13, 10])
        let bytes = try msg.encoded()
        for byte in bytes { _ = try decoder.append(Data([byte]), onKeepAlive: { pongs += 1 }) }
        #expect(pongs == 0)
        _ = try decoder.append(Data([13]), onKeepAlive: { pongs += 1 })
        #expect(pongs == 0)
        _ = try decoder.append(Data([10]) + bytes, onKeepAlive: { pongs += 1 })
        #expect(pongs == 1)
    }
}

private final class FlowSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var peers: [FlowPeer]
    init(_ peers: [FlowPeer]) { self.peers = peers }
    func next() -> FlowPeer { lock.withLock { peers.removeFirst() } }
}

@Test(.timeLimit(.minutes(1))) func delayedInvitesAfterMultipleHandoffsStayWithTheirAccount() async throws {
    let peer = FlowPeer(), discarded = InviteDiscardCounter()
    let pool = SIPTLSConnectionPool(onDiscardedPreviousAccountInvite: { discarded.increment() }) { _ in peer }
    for user in ["270", "271"] {
        let lease = pool.transport(for: try flowAccount(user))
        let handoff = try #require(lease as? any SIPHandoffTransport)
        _ = try await lease.connect()
        await handoff.retainForAccountSwitch()
        await lease.close()
    }
    let current = pool.transport(for: try flowAccount("272"))
    _ = try await current.connect()
    var messages = current.messages.makeAsyncIterator()
    func invite(_ user: String) throws -> SIPMessage {
        SIPMessage(.request(method: "INVITE", uri: try SIPURI("sip:\(user)@example.test")),
                   headers: [.init("To", "<sip:\(user)@example.test>")])
    }
    await peer.wire.inject(try invite("270"))
    await peer.wire.inject(try invite("271"))
    let intended = try invite("272")
    await peer.wire.inject(intended)
    #expect(try await messages.next() == intended)
    #expect(discarded.count == 2)
    await current.close()
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionPoolLifetimeTests {
    private func handOff(_ account: SIPAccount, on pool: SIPTLSConnectionPool) async throws {
        let lease = pool.transport(for: account)
        let handoff = try #require(lease as? any SIPHandoffTransport)
        _ = try await lease.connect()
        await handoff.retainForAccountSwitch()
        await lease.close()
    }

    @Test func separateSipDomainsBehindOneProxyHaveIndependentFlows() async throws {
        let first = FlowPeer(), second = FlowPeer(port: 52001)
        let peers = FlowSequence([first, second])
        let pool = SIPTLSConnectionPool { _ in peers.next() }
        let old = try SIPAccount(username: "200", password: "test", domain: "a.example", host: "proxy.example")
        let new = try SIPAccount(username: "200", password: "test", domain: "b.example", host: "proxy.example")
        try await handOff(old, on: pool)
        let lease = pool.transport(for: new)
        #expect(try await lease.connect().localPort == 52001)
        #expect(await first.wire.closed)
        await lease.close()
    }

    @Test func replaceFlowBeforeForgettingEarlierAccounts() async throws {
        let first = FlowPeer(), second = FlowPeer(port: 52001)
        let peers = FlowSequence([first, second])
        let pool = SIPTLSConnectionPool { _ in peers.next() }
        for user in 1...32 { try await handOff(flowAccount(String(user)), on: pool) }
        #expect(await !first.wire.closed)
        let lease = pool.transport(for: try flowAccount("33"))
        #expect(try await lease.connect().localPort == 52001)
        #expect(await first.wire.closed)
        await lease.close()
    }

    @Test func releasingThePoolClosesItsIdleTransport() async throws {
        let peer = FlowPeer()
        func usePool() async throws {
            let pool = SIPTLSConnectionPool { _ in peer }
            try await handOff(flowAccount(), on: pool)
            #expect(await !peer.wire.closed)
        }
        try await usePool()
        let deadline = ContinuousClock.now + .seconds(1)
        while await !peer.wire.closed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await peer.wire.closed)
    }
}

@Test(.timeLimit(.minutes(1))) func abandoningALiveLeaseReleasesThePoolForTheNextAccount() async throws {
    let first = FlowPeer(), second = FlowPeer(port: 52001)
    let peers = FlowSequence([first, second])
    let pool = SIPTLSConnectionPool { _ in peers.next() }
    func useLease() async throws {
        let lease = pool.transport(for: try flowAccount("old"))
        _ = try await lease.connect()
    }
    try await useLease()
    let deadline = ContinuousClock.now + .seconds(1)
    while await !first.wire.closed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await first.wire.closed)
    let replacement = pool.transport(for: try flowAccount("new"))
    #expect(try await replacement.connect().localPort == 52001)
    await replacement.close()
}

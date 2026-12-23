import Foundation

private extension SIPKitError {
    var isConnectionFailure: Bool {
        switch self {
        case .timedOut, .transport: true
        default: false
        }
    }
}

private struct UnconfirmedRegistration: Error, CustomStringConvertible {
    let description: String
}

private final class RegistrationHandoffRelease: @unchecked Sendable {
    private let lock = NSLock()
    private let onReady: @Sendable () -> Void
    private var released = false

    init(_ onReady: @escaping @Sendable () -> Void) { self.onReady = onReady }

    var isReleased: Bool { lock.withLock { released } }

    func release() {
        let firstRelease = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if firstRelease { onReady() }
    }
}

extension SIPClient {
    struct RegistrationContext {
        var task: Task<Void, Never>?
        var scheduleID = UUID()
        var desired = false
        // A connect-only client can receive calls until explicit sign-out starts.
        var signedOut = false
        var intent = UUID()
        var retryDelay = 1.0
        var minimumLifetime = 0
        var retryAfter: UInt32?
        var operation: Task<Void, Error>?
        var operationEnabled = true
        var operationID = UUID()
        var retirementOperation: Task<Void, Error>?
        var cseq: UInt32 = 0
        // The registrar may have applied an update even when its response was lost.
        var contacts = RegistrationBindings()
        var outboundLease: OutboundRegistrationLease?
        var outboundRejected = false
        var outboundNegotiated = false
        var legacyMappedContact = false
        let id = UUID().uuidString + "@sipkit.invalid"
        let tag = UUID().uuidString
    }

    /// Query the registrar from a separate connection. Return only the expiry of each binding, when supplied.
    package static func queryRegistrationBindings(
        for account: SIPAccount,
        transportFactory: (@Sendable () -> any SIPTransport)? = nil
    ) async throws -> [UInt32?] {
        let client = SIPClient(account: account, transportFactory: transportFactory)
        do {
            try await client.connect()
            let bindings = try await client.fetchRegistrationBindings()
            await client.disconnect()
            return bindings
        } catch {
            await client.disconnect()
            throw error
        }
    }

    private func fetchRegistrationBindings() async throws -> [UInt32?] {
        let (_, response) = try await authenticatedRequest("REGISTER", callID: nil) {
            registrationContext.cseq += 1
            var request = try makeRequest("REGISTER", uri: account.registrar, callID: registrationContext.id,
                                          cseq: registrationContext.cseq, from: "<\(account.identity)>;tag=\(registrationContext.tag)",
                                          to: "<\(account.identity)>")
            // RFC 3261 §10.2.3 queries the existing bindings when Contact is absent.
            request["Contact"] = nil
            request["Allow"] = nil
            if let via = request["Via"], via.hasSuffix(";alias") {
                request["Via"] = String(via.dropLast(";alias".count))
            }
            return request
        }
        guard let status = response.status, (200...299).contains(status) else {
            throw SIPKitError.sipResponse(response.status ?? 0, "Binding query refused")
        }
        return response.values(for: "Contact").flatMap(Self.headerList).map {
            Self.parameter("expires", in: $0).flatMap(UInt32.init)
        }
    }

    var acceptsAccountRequests: Bool { !retired && !registrationContext.signedOut }

    /// An explicit registration renews the binding on the wire. Concurrent renewals share one transaction.
    public func register() async throws { try await register(forceRefresh: true) }

    /// Pass false to reuse a binding with more than ten seconds remaining.
    public func register(forceRefresh: Bool) async throws {
        try Task.checkCancellation()
        try requireUsableClient()
        // A push can request a refresh while recovery is still closing the old TLS lease.
        // Share its REGISTER (including a refusal), but renew if it only preserved the flow.
        if let recovery = reconnectOperation {
            let intent = registrationContext.intent
            let result = try await recovery.value
            try Task.checkCancellation()
            try requireUsableClient()
            guard registrationContext.intent == intent else { throw CancellationError() }
            if result == .registered { return }
        }
        let changed = setRegistrationIntent(true)
        try await changeRegistration(enabled: true, forceRefresh: changed || forceRefresh)
    }
    @discardableResult func setRegistrationIntent(_ enabled: Bool) -> Bool {
        guard registrationContext.desired != enabled else { return false }
        registrationContext.desired = enabled; registrationContext.intent = UUID(); registrationContext.retryDelay = 1
        return true
    }
    func changeRegistration(enabled: Bool, forceRefresh: Bool = false) async throws {
        let intent = registrationContext.intent
        while let operation = registrationContext.operation {
            let same = registrationContext.operationEnabled == enabled
            do { try await operation.value } catch { if same { throw error } }
            guard intent == registrationContext.intent else { throw CancellationError() }
            if same { return }
        }
        if enabled, !forceRefresh, connectionInfo != nil,
           case .registered(let expiry) = registrationState, expiry.timeIntervalSinceNow > 10 { return }
        let token = UUID(); registrationContext.operationID = token
        registrationContext.operationEnabled = enabled
        let operation = Task {
            guard self.registrationContext.operationID == token else { throw CancellationError() }
            defer { if self.registrationContext.operationID == token { self.registrationContext.operation = nil } }
            if enabled { try await self.runRegistration() }
            else {
                guard self.calls.isEmpty else { throw Self.unregisterBusy }
                // Check for queued incoming calls before closing admission. Keep it
                // closed across a failed removal until the next confirmed registration.
                self.registrationContext.signedOut = true
                self.cancelRegistrationSchedule()
                if !self.registrationContext.contacts.isEmpty {
                    try await self.connectForRegistration()
                    _ = try await self.performRegistration(expires: 0)
                }
                if self.registrationContext.operationID == token {
                    self.registrationContext.outboundLease = nil
                    self.emit(.registration(.unregistered))
                }
            }
        }
        registrationContext.operation = operation
        try await operation.value
    }
    private func runRegistration() async throws {
        updateLastRegistrationStatus(0)
        let token = registrationContext.operationID
        var generation: UUID?
        cancelRegistrationSchedule()
        emit(.registration(.registering))
        do {
            guard (1...86_400).contains(account.registrationLifetime) else { throw SIPKitError.invalidState("Registration lifetime must be 1...86400 seconds") }
            try await connectForRegistration()
            generation = connectionGeneration
            let expires = try await performRegistration(expires: max(account.registrationLifetime, registrationContext.minimumLifetime))
            guard registrationContext.operationID == token, !Task.isCancelled else { throw CancellationError() }
            guard connectionGeneration == generation, connectionInfo != nil else { throw SIPKitError.transport("Registration connection closed") }
            registrationContext.signedOut = false
            emit(.registration(.registered(expires: Date().addingTimeInterval(Double(expires)))))
            registrationContext.retryDelay = 1
            if registrationContext.desired { scheduleRegistration(after: Self.refreshDelay(expires: expires, requested: max(account.registrationLifetime, registrationContext.minimumLifetime))) }
        } catch {
            if registrationContext.operationID == token, !Task.isCancelled {
                if let generation, generation == connectionGeneration,
                   let failure = error as? SIPKitError, failure.isConnectionFailure {
                    await connectionLost(String(describing: error), generation: generation)
                } else {
                    emit(.registration(.failed(String(describing: error))))
                }
                if registrationContext.operationID == token, registrationContext.desired {
                    if Self.isTransientRegistrationFailure(error) { scheduleRegistrationRetry() }
                    else { setRegistrationIntent(false) }
                }
            }
            throw error
        }
    }
    func cancelRegistrationSchedule() {
        registrationContext.scheduleID = UUID()
        registrationContext.task?.cancel()
        registrationContext.task = nil
    }
    private func scheduleRegistration(after delay: Double) {
        cancelRegistrationSchedule()
        let token = registrationContext.scheduleID
        registrationContext.task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.registrationScheduleFired(token)
        }
    }
    func scheduleRegistrationRetry() {
        let delay = max(registrationContext.retryDelay, registrationContext.retryAfter.map(Double.init) ?? 0)
        registrationContext.retryAfter = nil
        registrationContext.retryDelay = min(registrationContext.retryDelay * 2, 60)
        scheduleRegistration(after: delay)
    }
    private func registrationScheduleFired(_ token: UUID) async {
        guard registrationContext.desired, registrationContext.scheduleID == token else { return }
        registrationContext.task = nil
        try? await register(forceRefresh: true)
    }
    private static func isTransientRegistrationFailure(_ error: Error) -> Bool {
        if error is UnconfirmedRegistration { return true }
        guard let error = error as? SIPKitError else { return false }
        switch error {
        case .timedOut, .transport:
            return true
        case .sipResponse(let code, _):
            return code == 408 || code == 429 || code == 480 || (500...599).contains(code)
        default:
            return false
        }
    }
    public func unregister() async throws {
        guard calls.isEmpty else { throw Self.unregisterBusy }
        let wasEnabled = registrationContext.desired
        setRegistrationIntent(false)
        let intent = registrationContext.intent
        cancelRegistrationSchedule()
        do { try await changeRegistration(enabled: false) }
        catch let error as SIPKitError where error == Self.unregisterBusy {
            if wasEnabled, registrationContext.intent == intent {
                setRegistrationIntent(true)
                scheduleRegistrationRetry()
            }
            throw error
        } catch {
            if registrationContext.intent == intent, registrationContext.signedOut, !retired {
                emit(.registration(.failed(String(describing: error))))
            }
            throw error
        }
    }

    /// Permanently retires an idle account, removing its SIP registration before closing the connection.
    /// Concurrent registration requests finish or fail before the account is unregistered.
    public func retire() async throws {
        try await retire(confirmRemoval: true)
    }

    /// Ends the idle account with a bounded registration removal. A pooled TLS connection
    /// can be handed to the next account only after the registrar confirms removal.
    /// Explicit sign-out should use `retire()`.
    public func retireForAccountSwitch() async throws {
        try await retire(confirmRemoval: false)
    }

    /// Retires this account and allows a different account to register once the
    /// old Contact removal has been sent on a pooled TLS connection. The
    /// retirement still handles challenges and reports the final outcome.
    /// Without a live pooled connection, the callback runs after retirement.
    public func retireForAccountSwitch(registrationMayProceed: @escaping @Sendable () -> Void) async throws {
        try await retire(confirmRemoval: false, registrationMayProceed: registrationMayProceed)
    }

    private func retire(confirmRemoval: Bool, registrationMayProceed: (@Sendable () -> Void)? = nil) async throws {
        if let retirementOperation = registrationContext.retirementOperation {
            defer { registrationMayProceed?() }
            try await retirementOperation.value
            return
        }
        guard calls.isEmpty else { throw Self.unregisterBusy }
        retired = true
        let operation = Task {
            let release = registrationMayProceed.map(RegistrationHandoffRelease.init)
            if let release, let handoff = self.transport as? any SIPHandoffTransport {
                await handoff.prepareRegistrationHandoff(callID: self.registrationContext.id) {
                    release.release()
                }
            }
            defer { release?.release() }
            let result: Result<Void, Error>
            do {
                if confirmRemoval { try await self.unregister() }
                else { try await self.removeRegistrationForHandoff(release: release) }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            await self.disconnect()
            self.registrationContext.outboundLease = nil
            self.eventsClosed = true
            self.eventContinuation.finish()
            try result.get()
        }
        registrationContext.retirementOperation = operation
        try await operation.value
    }

    private func removeRegistrationForHandoff(release: RegistrationHandoffRelease?) async throws {
        // A suspended or unreachable connection must not hold the next account's setup.
        let expiresAt = ContinuousClock.now + .seconds(3)
        let deadline = Task { [weak self] in
            do { try await Task.sleep(until: expiresAt, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.disconnect()
        }
        defer { deadline.cancel() }

        if let transport, !(transport is any SIPHandoffTransport) {
            try await sendHandoffRemoval()
            return
        }

        let startedOnPooledTransport = transport != nil
        let originalConnection = connectionGeneration
        // An explicit disconnect invalidates this intent and prevents reopening TLS.
        setRegistrationIntent(false)
        let removalIntent = registrationContext.intent
        do {
            try await unregister()
        } catch {
            // A replacement account may already own the transport after the removal was sent.
            guard release?.isReleased != true, startedOnPooledTransport, !registrationContext.contacts.isEmpty,
                  registrationContext.intent == removalIntent, ContinuousClock.now < expiresAt else { throw error }
            // A failed write can report a broken connection before its receive stream closes.
            if let failure = error as? SIPKitError, case .transport = failure {
                await connectionLost(String(describing: failure), generation: originalConnection)
            }
            guard release?.isReleased != true, transport == nil, registrationContext.intent == removalIntent,
                  ContinuousClock.now < expiresAt else { throw error }
            try await unregister()
        }
        deadline.cancel()
        if let handoff = transport as? any SIPHandoffTransport { await handoff.retainForAccountSwitch() }
    }

    private func sendHandoffRemoval() async throws {
        setRegistrationIntent(false)
        cancelRegistrationSchedule()
        if let inFlight = registrationContext.operation { _ = try? await inFlight.value }
        guard let transport, connectionInfo != nil, !registrationContext.contacts.isEmpty else { return }
        let update = registrationContext.contacts.prepare(try registrationContact(), lifetime: 0)
        try await sendWithDeadline(makeRegistrationRequest(expires: 0, contacts: update.contacts), over: transport)
    }

    static func refreshDelay(expires: Int, requested: Int) -> Double {
        if expires <= 5 { return max(0.5, Double(expires - 1)) }
        return Double(max(5, min(requested, expires - 5)))
    }

    var transportOffersOutbound: Bool {
        connectionInfo?.isDatagram != true && transport is any SIPOutboundTransport && !registrationContext.outboundRejected
    }
    private var offersOutbound: Bool { account.registrationMode == .automatic && transportOffersOutbound }

    private func registrationContact() throws -> RegistrationContact {
        if account.registrationMode == .legacyTLSContact, connectionInfo?.isDatagram != true {
            guard let info = connectionInfo, let user = account.identity.user else {
                throw SIPKitError.invalidState("No contact address")
            }
            let endpoint = contactEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
            let transportParameter = contactEndpoint == nil ? "" : ";transport=TLS"
            return RegistrationContact(address: "<sip:\(user)@\(endpoint.sentBy)\(transportParameter);ob>", flow: nil)
        }
        let identifiesFlow = offersOutbound && !registrationContext.legacyMappedContact
        if identifiesFlow, registrationContext.outboundLease == nil {
            let instance = try account.registrationInstanceID ?? RegistrationIdentity.load()
            registrationContext.outboundLease = OutboundRegistrationLease(account: account, instance: instance)
        }
        return try RegistrationContact(address: contact(), flow: identifiesFlow ? registrationContext.outboundLease?.identifier : nil)
    }

    /// Store the externally visible signalling endpoint for this TLS flow only. RTP uses its own address.
    private func learnMapping(from response: SIPMessage, rewriteContact: Bool) -> Bool {
        guard let info = connectionInfo else { return false }
        let local = RegistrationEndpoint(address: info.localAddress, port: info.localPort)
        let sentBy = viaEndpoint ?? local
        guard let observed = sentBy.observed(in: response) else { return false }
        let peer = info.remoteAddress ?? account.host
        if observed.canReplace(sentBy, peer: peer) { viaEndpoint = observed }
        guard rewriteContact, observed.canReplace(contactEndpoint ?? local, peer: peer) else { return false }
        contactEndpoint = observed
        return true
    }

    private func registrationExpiry(_ response: SIPMessage, for contact: RegistrationContact,
                                    requested: Int, outbound: Bool) throws -> Int {
        let contacts = response.values(for: "Contact").flatMap(Self.headerList)
        let binding = try Self.addressURI(contact.address)
        let observed = connectionInfo.flatMap { info in
            (viaEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)).observed(in: response)
        }
        let own = contacts.filter { value in
            let instance = Self.parameter("+sip.instance", in: value)
            let regID = Self.parameter("reg-id", in: value)
            if outbound || instance != nil || regID != nil {
                guard let flow = contact.flow, let instance, let regID else { return false }
                return instance.lowercased() == "<urn:uuid:\(flow.instance.uuidString.lowercased())>" && Int(regID) == flow.number
            }
            guard let uri = try? Self.addressURI(value), uri.user == binding.user, uri.isSecure == binding.isSecure,
                  Self.parameter("transport", in: uri.rawValue)?.lowercased() ==
                  Self.parameter("transport", in: binding.rawValue)?.lowercased() else { return false }
            return (uri.host == binding.host && uri.port == binding.port)
                || (uri.host == observed?.address && uri.port == observed?.port)
        }
        if requested == 0 {
            // A binding still listed without a lifetime is ambiguous, not a confirmed removal.
            guard own.allSatisfy({ value in
                let expiry = Self.parameter("expires", in: value) ?? response["Expires"]
                return expiry.flatMap(UInt32.init) == 0
            }) else {
                throw UnconfirmedRegistration(description: "The registrar still reports the removed SIP binding")
            }
            return 0
        }
        guard !own.isEmpty else {
            throw UnconfirmedRegistration(description: "The registrar did not confirm this SIP registration binding")
        }
        let contactExpiries = own.compactMap { Self.parameter("expires", in: $0) }
        if let seconds = contactExpiries.compactMap(UInt32.init).filter({ $0 > 0 }).min() {
            return min(Int(seconds), 86_400)
        }
        guard contactExpiries.isEmpty else {
            throw UnconfirmedRegistration(description: "The registrar returned no positive registration expiry")
        }
        if let header = response["Expires"] {
            if let seconds = UInt32(header), seconds > 0 { return min(Int(seconds), 86_400) }
        } else {
            return requested
        }
        throw UnconfirmedRegistration(description: "The registrar returned no positive registration expiry")
    }

    private func makeRegistrationRequest(expires: Int, contacts: [String]) throws -> SIPMessage {
        registrationContext.cseq = (registrationContext.cseq + 1) & 0x7fff_ffff
        var request = try makeRequest("REGISTER", uri: account.registrar, callID: registrationContext.id, cseq: registrationContext.cseq,
                                      from: "<\(account.identity)>;tag=\(registrationContext.tag)", to: "<\(account.identity)>")
        request["Expires"] = String(expires)
        request["Contact"] = nil
        if expires == 0 { request["Allow"] = nil }
        if offersOutbound { request["Supported"] = "outbound, path" }
        request.headers += contacts.map { .init("Contact", $0) }
        return request
    }

    private func performRegistration(expires: Int) async throws -> Int {
        guard (0...86_400).contains(expires) else { throw SIPKitError.invalidState("Invalid registration expiry") }
        let operation = registrationContext.operationID
        var desired = expires, challenges: [String: DigestChallenge] = [:], nonces: [String: UInt32] = [:]
        var retries = 0, correctedSuccessfulResponse = false
        while true {
            try Task.checkCancellation()
            let current = try registrationContact()
            let update = registrationContext.contacts.prepare(current, lifetime: desired)
            var request = try makeRegistrationRequest(expires: desired, contacts: update.contacts)
            for (header, challenge) in challenges {
                let key = header + ":" + challenge.nonce
                nonces[key, default: 0] += 1
                request[header] = try account.authorize(challenge, method: "REGISTER", uri: account.registrar, nonceCount: nonces[key]!)
            }
            let response = try await transact(request)
            guard registrationContext.operationID == operation, !Task.isCancelled else { throw CancellationError() }
            let status = response.status ?? 0
            updateLastRegistrationStatus(status)
            if [429, 480, 503].contains(status), let value = response["Retry-After"] {
                registrationContext.retryAfter = UInt32(value.prefix(while: \.isNumber))
            } else { registrationContext.retryAfter = nil }
            if !(200...299).contains(status) {
                registrationContext.contacts.rejected(update)
                _ = learnMapping(from: response, rewriteContact: desired > 0 && !registrationContext.outboundNegotiated)
                retries += 1
                guard retries <= 3 else { throw Self.responseError(response) }
                if status == 401 || status == 407 {
                    let proxy = status == 407
                    let header = proxy ? "Proxy-Authorization" : "Authorization"
                    let challenge = try Self.challenge(from: response, proxy: proxy)
                    // Replaying the same rejected credentials risks locking the account.
                    // A changed nonce, a stale challenge or a separate proxy can still retry.
                    if !challenge.stale, challenges[header] == challenge { throw Self.responseError(response) }
                    challenges[header] = challenge
                    continue
                }
                if desired > 0, status == 423, let minimum = response["Min-Expires"].flatMap(Int.init),
                   minimum > desired, minimum <= 86_400 {
                    registrationContext.minimumLifetime = minimum; desired = minimum; continue
                }
                if desired > 0, status == 439, offersOutbound {
                    registrationContext.outboundRejected = true
                    continue
                }
                throw Self.responseError(response)
            }

            let outbound = current.flow != nil && response.values(for: "Require").flatMap(Self.headerList).contains { $0.lowercased() == "outbound" }
            if desired == 0 {
                for removed in update.removes {
                    _ = try registrationExpiry(response, for: removed, requested: 0, outbound: outbound)
                }
            }
            let negotiated = desired == 0 ? 0 : try registrationExpiry(response, for: current, requested: desired, outbound: outbound)
            let more = registrationContext.contacts.accepted(update, expires: negotiated, outbound: outbound)
            registrationContext.outboundNegotiated = desired > 0 && outbound
            let corrected = learnMapping(from: response, rewriteContact: desired > 0 && !outbound && !correctedSuccessfulResponse)
            if corrected {
                // The registrar accepted an ordinary URI binding. Replace it using its observed address.
                correctedSuccessfulResponse = true
                registrationContext.legacyMappedContact = true
            }
            if more || corrected {
                challenges.removeAll()
                retries = 0
                continue
            }

            if desired == 0 { serviceRoutes = [] }
            else {
                let routes = response.values(for: "Service-Route").flatMap(Self.headerList)
                if routes.count <= 32, let parsed = try? routes.map(Self.addressURI) { serviceRoutes = parsed }
            }
            if let flow = transport as? any SIPOutboundTransport {
                let timer = response["Flow-Timer"].flatMap(UInt32.init).flatMap { $0 > 0 ? $0 : nil }
                await flow.setRegistrationKeepAlive(outbound: registrationContext.outboundNegotiated, flowTimer: desired > 0 ? timer : nil)
                guard registrationContext.operationID == operation, !Task.isCancelled else { throw CancellationError() }
            }
            return negotiated
        }
    }
}

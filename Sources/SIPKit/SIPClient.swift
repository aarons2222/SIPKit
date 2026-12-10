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

/// Controls how a registration advertises its contact to the registrar.
public enum SIPRegistrationMode: Sendable, Equatable {
    /// Offer SIP Outbound when the transport supports it.
    case automatic
    /// Use a legacy TLS contact without SIP Outbound flow identifiers.
    case legacyTLSContact
}

public struct SIPAccount: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: SIPURI
    public let registrar: SIPURI
    public let username: String
    private let secret: String
    public let host: String
    public let port: UInt16
    public var registrationLifetime: Int = 300
    public var registrationMode: SIPRegistrationMode = .automatic
    /// Overrides the stable installation UUID shared by this app's outbound SIP registrations.
    public var registrationInstanceID: UUID?
    public var userAgent = "SIPKit/0.1"
    /// Receives the absolute new voicemail count from a message summary on this account's SIP connection.
    public var onMessageWaiting: (@Sendable (Int) -> Void)?
    public var tlsKeepAlivePolicy: SIPTLSKeepAlivePolicy = .requirePong
    public var transactionTimeout: Duration = .seconds(32)
    public var inviteRingingTimeout: Duration = .seconds(180)
    public var codecs: [AudioCodec] = AudioCodec.preferred
    /// Setting one codec disables fallback. Use codecs for an ordered preference list.
    public var codec: AudioCodec {
        get { codecs.first ?? .opus }
        set { codecs = [newValue] }
    }
    public var description: String { "SIPAccount(identity: \(identity), TLS: \(host):\(port), password: <redacted>)" }
    public var debugDescription: String { description }
    public init(username: String, password: String, domain: String, host: String? = nil, port: UInt16 = 5061,
                codec: AudioCodec? = nil) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$&'()*+,="))
        guard let user = username.addingPercentEncoding(withAllowedCharacters: allowed), !user.isEmpty, port > 0 else {
            throw SIPKitError.invalidURI("Invalid account")
        }
        identity = try SIPURI("sip:\(user)@\(domain)"); registrar = try SIPURI("sip:\(domain):\(port)")
        self.username = username; secret = password; self.host = host ?? identity.host; self.port = port
        if let codec { codecs = [codec] }
    }
    func authorize(_ challenge: DigestChallenge, method: String, uri: SIPURI, nonceCount: UInt32) throws -> String {
        try challenge.authorization(username: username, password: secret, method: method, uri: uri, nonceCount: nonceCount)
    }
}

public enum SIPCallPhase: String, Sendable { case incoming, dialling, ringing, connecting, active, recovering, ending, ended, failed }
public enum SIPCallEndReason: Sendable, Equatable { case local, remote, declined, answeredElsewhere, cancelled, failure(String) }
public struct SIPCall: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let dialogID: String
    public let remoteURI: SIPURI
    public let outgoing: Bool
    public internal(set) var remoteDisplayName: String = ""
    public internal(set) var phase: SIPCallPhase
    public internal(set) var localHeld = false
    public internal(set) var remoteHeld = false
    public internal(set) var endReason: SIPCallEndReason?
    public internal(set) var lastStatus: Int = 0
}
public enum SIPRegistration: Sendable, Equatable { case unregistered, registering, registered(expires: Date), failed(String) }
public enum SIPEvent: Sendable, Equatable {
    case registration(SIPRegistration)
    case callChanged(SIPCall)
    case remoteMedia(callID: UUID, description: SessionDescription)
    case disconnected(String)
}

/// SIP-over-TLS user agent. This owns signalling only; media/audio have separate lifetimes.
public actor SIPClient {
    public nonisolated let events: AsyncStream<SIPEvent>
    private let eventContinuation: AsyncStream<SIPEvent>.Continuation
    private var eventsClosed = false
    private let account: SIPAccount
    private let transportFactory: @Sendable () -> any SIPTransport
    private var transport: (any SIPTransport)?
    private var connectionInfo: SIPConnectionInfo?
    private var connectionOperation: Task<Void, Error>?
    private var connectionOperationID = UUID()
    private var receiveTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var registrationScheduleID = UUID()
    private var registrationDesired = false
    private var registrationIntent = UUID()
    private static let unregisterBusy = SIPKitError.invalidState("Cannot unregister while a call is live")
    private var registrationRetryDelay = 1.0
    private var minimumRegistrationLifetime = 0
    private var retryAfter: UInt32?
    private var registrationOperation: Task<Void, Error>?
    private var registrationOperationEnabled = true
    private var registrationOperationID = UUID()
    private var retirementOperation: Task<Void, Error>?
    private var retired = false
    private var reconnectOperation: Task<Void, Error>?
    private var reconnectOperationID = UUID()
    public private(set) var lastRegistrationStatus = 0
    public private(set) var registrationState: SIPRegistration = .unregistered
    private var connectionGeneration = UUID()
    private var registrationCSeq: UInt32 = 0
    // The registrar may have applied an update even when its response was lost.
    private var registrationContacts = RegistrationBindings()
    private var outboundLease: OutboundRegistrationLease?
    private var outboundRejected = false
    private var outboundNegotiated = false
    private var legacyMappedContact = false
    private var contactEndpoint: RegistrationEndpoint?
    private var viaEndpoint: RegistrationEndpoint?
    private var serviceRoutes: [SIPURI] = []
    private let registrationID = UUID().uuidString + "@sipkit.invalid"
    private let registrationTag = UUID().uuidString
    private var records: [UUID: Dialog] = [:]
    private var hangupOperations: [UUID: Task<Void, Error>] = [:]
    private var cancelledDials: [UUID: ContinuousClock.Instant] = [:]
    private var pending: [String: Transaction] = [:]
    private var pendingWrites: [UUID: PendingWrite] = [:]
    private var serverCache: [String: CachedResponse] = [:]
    private struct AnswerKey: Hashable {
        let transaction: String
        let localTag: String
        let remoteTag: String
        init?(_ message: SIPMessage) {
            guard let transaction = SIPClient.transactionKey(message),
                  let localTag = SIPClient.parameter("tag", in: message["From"] ?? ""),
                  let remoteTag = SIPClient.parameter("tag", in: message["To"] ?? "") else { return nil }
            self.transaction = transaction; self.localTag = localTag; self.remoteTag = remoteTag
        }
    }
    private enum InviteACK {
        case sent(SIPMessage)
        case awaitingLateAnswer(call: UUID, target: SIPURI)
    }
    private var acknowledgements: [AnswerKey: (ack: InviteACK, expires: ContinuousClock.Instant)] = [:]

    private struct Transaction {
        let request: SIPMessage
        let continuation: CheckedContinuation<SIPMessage, Error>
        var deadline: Task<Void, Never>
        let callID: UUID?
    }
    private struct CachedResponse { let message: SIPMessage; let expires: ContinuousClock.Instant }
    private struct PendingWrite {
        let continuation: CheckedContinuation<Void, Error>
        let deadline: Task<Void, Never>
        let generation: UUID
    }
    private struct SessionSchedule {
        let timer: SessionTimer
        let token: UUID
        let refresh: Task<Void, Never>?
        let expiry: Task<Void, Never>

        func cancel() {
            refresh?.cancel()
            expiry.cancel()
        }
    }
    private struct Dialog {
        var call: SIPCall
        var invite: SIPMessage
        var localHeader: String
        var remoteHeader: String
        var target: SIPURI
        var routes: [SIPURI] = []
        var localCSeq: UInt32
        var remoteCSeq: UInt32 = 0
        var localSDP: SessionDescription?
        var remoteSDP: SessionDescription?
        var codec: AudioCodec?
        var cancelRequested = false
        var cancelSent = false
        var receivedProvisional = false
        var offerPending = false
        var awaitingACK: UInt32?
        var awaitingSDPAnswer = false
        var answerResponse: SIPMessage?
        var answerTimer: Task<Void, Never>?
        var endedAt: ContinuousClock.Instant?
        var established = false
        var negotiationGeneration: UUID?
        var recoveryDeadline: Task<Void, Never>?
        var proposedSessionTimer: SessionTimer?
        var sessionSchedule: SessionSchedule?
        var peerAllowsUpdate = false
        var selectedInitialTag: String?
        var earlyAnswers: [String: SessionDescription] = [:]
    }

    private let sessionTimerSleep: @Sendable (Duration) async throws -> Void

    public init(account: SIPAccount, transportFactory: (@Sendable () -> any SIPTransport)? = nil) {
        self.init(account: account, transportFactory: transportFactory, sessionTimerSleep: { try await Task.sleep(for: $0) })
    }
    init(account: SIPAccount, transportFactory: (@Sendable () -> any SIPTransport)?,
         sessionTimerSleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.account = account
        self.sessionTimerSleep = sessionTimerSleep
        self.transportFactory = transportFactory ?? {
            TLSSIPTransport(host: account.host, port: account.port, keepAlivePolicy: account.tlsKeepAlivePolicy)
        }
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }
    public var localConnection: SIPConnectionInfo? { connectionInfo }
    deinit {
        receiveTask?.cancel(); registrationTask?.cancel()
        for record in records.values {
            record.answerTimer?.cancel()
            record.recoveryDeadline?.cancel()
            record.sessionSchedule?.cancel()
        }
        eventContinuation.finish()
        if let transport { Task { await transport.close() } }
    }
    public func audioOffer(port: UInt16, address: String? = nil) throws -> SessionDescription {
        guard let connectionInfo else { throw SIPKitError.invalidState("Register before creating media") }
        return try AudioSDP.offer(address: address ?? connectionInfo.localAddress, port: port, codecs: account.codecs)
    }
    public func audioAnswer(_ id: UUID, port: UInt16, address: String? = nil) throws -> SessionDescription {
        guard let connectionInfo else { throw SIPKitError.invalidState("No incoming connection") }
        guard let record = records[id], !record.call.outgoing, record.endedAt == nil else {
            throw SIPKitError.invalidState("No incoming call")
        }
        let localAddress = address ?? connectionInfo.localAddress
        if let remote = record.remoteSDP {
            return try AudioSDP.answer(to: remote, address: localAddress, port: port, codecs: account.codecs)
        }
        return try AudioSDP.offer(address: localAddress, port: port, codecs: account.codecs)
    }
    public nonisolated static func dialogID(for id: UUID) -> String { id.uuidString + "@sipkit.invalid" }
    public var calls: [SIPCall] { records.values.map(\.call).filter { ![.ended, .failed].contains($0.phase) } }

    public func connect() async throws {
        try requireUsableClient()
        try await connectForRegistration()
    }
    private func connectForRegistration() async throws {
        try requireEventStream()
        if let operation = connectionOperation { try await operation.value; return }
        guard connectionInfo == nil else { return }
        let token = UUID(); connectionOperationID = token
        let operation = Task { try Task.checkCancellation(); try await self.openConnection() }
        connectionOperation = operation
        defer { if connectionOperationID == token { connectionOperation = nil } }
        try await operation.value
    }
    private func openConnection() async throws {
        let generation = UUID(); connectionGeneration = generation
        contactEndpoint = nil; viaEndpoint = nil; serviceRoutes = []
        outboundRejected = false; outboundNegotiated = false; legacyMappedContact = false
        let transport = transportFactory(); self.transport = transport
        do {
            let info = try await transport.connect()
            guard connectionGeneration == generation else { await transport.close(); throw CancellationError() }
            connectionInfo = info
            receiveTask = Task { [weak self] in
                do {
                    for try await message in transport.messages {
                        guard !Task.isCancelled else { return }
                        await self?.receive(message, generation: generation)
                    }
                    await self?.connectionLost("TLS stream closed", generation: generation)
                } catch { await self?.connectionLost(String(describing: error), generation: generation) }
            }
        } catch {
            if connectionGeneration == generation { self.transport = nil; connectionInfo = nil }
            await transport.close(); throw error
        }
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
        let response = try await authenticatedRequest("REGISTER", callID: nil) {
            registrationCSeq += 1
            var request = try makeRequest("REGISTER", uri: account.registrar, callID: registrationID,
                                          cseq: registrationCSeq, from: "<\(account.identity)>;tag=\(registrationTag)",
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

    /// An explicit registration renews the binding on the wire. Concurrent renewals share one transaction.
    public func register() async throws { try await register(forceRefresh: true) }

    /// Pass false to reuse a binding with more than ten seconds remaining.
    public func register(forceRefresh: Bool) async throws {
        try requireUsableClient()
        let changed = setRegistrationIntent(true)
        try await changeRegistration(enabled: true, forceRefresh: changed || forceRefresh)
    }
    @discardableResult private func setRegistrationIntent(_ enabled: Bool) -> Bool {
        guard registrationDesired != enabled else { return false }
        registrationDesired = enabled; registrationIntent = UUID(); registrationRetryDelay = 1
        return true
    }
    private func changeRegistration(enabled: Bool, forceRefresh: Bool = false) async throws {
        let intent = registrationIntent
        while let operation = registrationOperation {
            let same = registrationOperationEnabled == enabled
            do { try await operation.value } catch { if same { throw error } }
            guard intent == registrationIntent else { throw CancellationError() }
            if same { return }
        }
        if enabled, !forceRefresh, connectionInfo != nil,
           case .registered(let expiry) = registrationState, expiry.timeIntervalSinceNow > 10 { return }
        let token = UUID(); registrationOperationID = token
        registrationOperationEnabled = enabled
        let operation = Task {
            guard self.registrationOperationID == token else { throw CancellationError() }
            defer { if self.registrationOperationID == token { self.registrationOperation = nil } }
            if enabled { try await self.runRegistration() }
            else {
                guard self.calls.isEmpty else { throw Self.unregisterBusy }
                self.registrationTask?.cancel(); self.registrationTask = nil
                if !self.registrationContacts.isEmpty {
                    try await self.connectForRegistration()
                    _ = try await self.performRegistration(expires: 0)
                }
                if self.registrationOperationID == token {
                    self.outboundLease = nil
                    self.emit(.registration(.unregistered))
                }
            }
        }
        registrationOperation = operation
        try await operation.value
    }
    private func runRegistration() async throws {
        lastRegistrationStatus = 0
        let token = registrationOperationID
        var generation: UUID?
        cancelRegistrationSchedule()
        emit(.registration(.registering))
        do {
            guard (1...86_400).contains(account.registrationLifetime) else { throw SIPKitError.invalidState("Registration lifetime must be 1...86400 seconds") }
            try await connectForRegistration()
            generation = connectionGeneration
            let expires = try await performRegistration(expires: max(account.registrationLifetime, minimumRegistrationLifetime))
            guard registrationOperationID == token, !Task.isCancelled else { throw CancellationError() }
            guard connectionGeneration == generation, connectionInfo != nil else { throw SIPKitError.transport("Registration connection closed") }
            emit(.registration(.registered(expires: Date().addingTimeInterval(Double(expires)))))
            registrationRetryDelay = 1
            if registrationDesired { scheduleRegistration(after: Self.refreshDelay(expires: expires, requested: max(account.registrationLifetime, minimumRegistrationLifetime))) }
        } catch {
            if registrationOperationID == token, !Task.isCancelled {
                if let generation, generation == connectionGeneration,
                   let failure = error as? SIPKitError, failure.isConnectionFailure {
                    await connectionLost(String(describing: error), generation: generation)
                } else {
                    emit(.registration(.failed(String(describing: error))))
                }
                if registrationOperationID == token, registrationDesired {
                    if Self.isTransientRegistrationFailure(error) { scheduleRegistrationRetry() }
                    else { setRegistrationIntent(false) }
                }
            }
            throw error
        }
    }
    private func cancelRegistrationSchedule() {
        registrationScheduleID = UUID()
        registrationTask?.cancel()
        registrationTask = nil
    }
    private func scheduleRegistration(after delay: Double) {
        cancelRegistrationSchedule()
        let token = registrationScheduleID
        registrationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.registrationScheduleFired(token)
        }
    }
    private func scheduleRegistrationRetry() {
        let delay = max(registrationRetryDelay, retryAfter.map(Double.init) ?? 0)
        retryAfter = nil
        registrationRetryDelay = min(registrationRetryDelay * 2, 60)
        scheduleRegistration(after: delay)
    }
    private func registrationScheduleFired(_ token: UUID) async {
        guard registrationDesired, registrationScheduleID == token else { return }
        registrationTask = nil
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
        let wasEnabled = registrationDesired
        setRegistrationIntent(false)
        let intent = registrationIntent
        cancelRegistrationSchedule()
        do { try await changeRegistration(enabled: false) }
        catch let error as SIPKitError where error == Self.unregisterBusy {
            if wasEnabled, registrationIntent == intent {
                setRegistrationIntent(true)
                scheduleRegistrationRetry()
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
        if let retirementOperation {
            defer { registrationMayProceed?() }
            try await retirementOperation.value
            return
        }
        guard calls.isEmpty else { throw Self.unregisterBusy }
        retired = true
        let operation = Task {
            let release = registrationMayProceed.map(RegistrationHandoffRelease.init)
            if let release, let handoff = self.transport as? any SIPHandoffTransport {
                await handoff.prepareRegistrationHandoff(callID: self.registrationID) {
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
            self.outboundLease = nil
            self.eventsClosed = true
            self.eventContinuation.finish()
            try result.get()
        }
        retirementOperation = operation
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
        let removalIntent = registrationIntent
        do {
            try await unregister()
        } catch {
            // A replacement account may already own the transport after the removal was sent.
            guard release?.isReleased != true, startedOnPooledTransport, !registrationContacts.isEmpty,
                  registrationIntent == removalIntent, ContinuousClock.now < expiresAt else { throw error }
            // A failed write can report a broken connection before its receive stream closes.
            if let failure = error as? SIPKitError, case .transport = failure {
                await connectionLost(String(describing: failure), generation: originalConnection)
            }
            guard release?.isReleased != true, transport == nil, registrationIntent == removalIntent,
                  ContinuousClock.now < expiresAt else { throw error }
            try await unregister()
        }
        deadline.cancel()
        if let handoff = transport as? any SIPHandoffTransport { await handoff.retainForAccountSwitch() }
    }

    private func sendHandoffRemoval() async throws {
        setRegistrationIntent(false)
        cancelRegistrationSchedule()
        if let inFlight = registrationOperation { _ = try? await inFlight.value }
        guard let transport, connectionInfo != nil, !registrationContacts.isEmpty else { return }
        let update = registrationContacts.prepare(try registrationContact(), lifetime: 0)
        try await sendWithDeadline(makeRegistrationRequest(expires: 0, contacts: update.contacts), over: transport)
    }

    public func disconnect() async {
        connectionOperationID = UUID(); connectionOperation?.cancel(); connectionOperation = nil
        reconnectOperationID = UUID(); reconnectOperation?.cancel(); reconnectOperation = nil
        for operation in hangupOperations.values { operation.cancel() }; hangupOperations.removeAll()
        registrationOperationID = UUID(); registrationOperation?.cancel(); registrationOperation = nil
        registrationDesired = false; registrationIntent = UUID(); registrationRetryDelay = 1; serviceRoutes = []
        cancelRegistrationSchedule()
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        receiveTask?.cancel(); receiveTask = nil
        failTransactions(SIPKitError.transport("Client disconnected"))
        failWrites(SIPKitError.transport("Client disconnected"))
        for id in Array(records.keys) where records[id]?.endedAt == nil { finish(id, reason: .local) }
        emit(.registration(.unregistered))
        await old?.close()
    }

    /// Returns immediately; progress and terminal results arrive on events.
    public func dial(_ destination: SIPURI, offer: SessionDescription, id: UUID = UUID()) async throws -> UUID {
        try requireUsableClient()
        guard connectionInfo != nil else { throw SIPKitError.invalidState("Connect before dialling") }
        prune()
        guard cancelledDials[id] == nil else { throw CancellationError() }
        guard records[id] == nil, calls.count < 2 else { throw SIPKitError.invalidState("Call limit reached or duplicate ID") }
        _ = try AudioSDP.parameters(in: offer, codecs: account.codecs)
        let sipID = Self.dialogID(for: id), tag = UUID().uuidString
        var request = try makeRequest("INVITE", uri: destination, callID: sipID, cseq: 1,
                                     from: "<\(account.identity)>;tag=\(tag)", to: "<\(destination)>", routes: serviceRoutes)
        request.body = try offer.encoded(); request["Content-Type"] = "application/sdp"
        request["Session-Expires"] = String(SessionTimer.preferred)
        request["Min-SE"] = String(SessionTimer.minimum)
        let call = SIPCall(id: id, dialogID: sipID, remoteURI: destination, outgoing: true, phase: .dialling)
        records[id] = Dialog(call: call, invite: request, localHeader: request["From"]!, remoteHeader: request["To"]!,
                             target: destination, localCSeq: 1, localSDP: offer)
        emit(.callChanged(call))
        try requireEventStream()
        Task { await self.performOutgoing(id) }
        return id
    }
    public func ring(_ id: UUID) async throws {
        guard var record = records[id], !record.call.outgoing, record.call.phase == .incoming else { return }
        record.call.phase = .ringing; records[id] = record
        try await respond(to: record.invite, code: 180, reason: "Ringing", to: record.localHeader)
        if let current = records[id], current.endedAt == nil { emit(.callChanged(current.call)) }
    }
    public func incomingOffer(_ id: UUID) throws -> SessionDescription {
        guard let record = records[id], let offer = record.remoteSDP, !record.call.outgoing else { throw SIPKitError.invalidState("No incoming offer") }
        return offer
    }
    public func answer(_ id: UUID, description: SessionDescription) async throws {
        if let record = records[id], !record.call.outgoing, record.endedAt == nil,
           [.connecting, .active].contains(record.call.phase), record.localSDP != nil { return }
        guard var record = records[id], !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase) else {
            throw SIPKitError.invalidState("Call can no longer be answered")
        }
        let remote = record.remoteSDP
        let accepted = try remote.map { try AudioSDP.validateAnswer(description, to: $0, codecs: account.codecs) }
        if remote == nil { _ = try AudioSDP.parameters(in: description, codecs: account.codecs) }
        record.localSDP = description; record.call.phase = .connecting; record.awaitingACK = record.invite.cseq?.number
        record.awaitingSDPAnswer = remote == nil
        record.call.lastStatus = 200
        record.established = true
        records[id] = record
        emit(.callChanged(record.call))
        let response: SIPMessage
        do {
            response = try await respond(to: record.invite, code: 200, reason: "OK", to: record.localHeader,
                                         description: description,
                                         headers: record.proposedSessionTimer?.responseHeaders(to: record.invite) ?? [])
        } catch {
            finish(id, reason: .failure(String(describing: error)))
            throw error
        }
        guard let current = records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        records[id]?.answerResponse = response
        setSessionTimer(record.proposedSessionTimer, id: id)
        records[id]?.proposedSessionTimer = nil
        if let remote, let accepted { publishMedia(remote, accepted: accepted, answeringLocally: true, id: id) }
        if current.awaitingACK != nil { scheduleAnswerRetransmission(id) }
    }
    public func reject(_ id: UUID, status: Int = 486) async throws {
        guard let record = records[id], !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase),
              (300...699).contains(status) else { throw SIPKitError.invalidState("Cannot reject this call") }
        records[id]?.call.lastStatus = status
        finish(id, reason: .declined)
        try await respond(to: record.invite, code: status, reason: status == 486 ? "Busy Here" : "Decline", to: record.localHeader)
    }
    public func hangUp(_ id: UUID) async throws {
        if let operation = hangupOperations[id] { try await operation.value; return }
        guard var record = records[id] else {
            cancelledDials[id] = .now; prune(); return
        }
        guard record.endedAt == nil else { return }
        if record.call.outgoing, !record.established {
            record.cancelRequested = true; record.call.phase = .ending; records[id] = record
            emit(.callChanged(record.call))
            if record.receivedProvisional { Task { await self.cancelInvite(id) } }
            return
        }
        if !record.established, record.call.phase == .ending { return }
        let operation = Task { try await self.performHangup(id) }
        hangupOperations[id] = operation
        defer { hangupOperations.removeValue(forKey: id) }
        try await operation.value
    }
    private func performHangup(_ id: UUID) async throws {
        guard var record = records[id], record.endedAt == nil else { return }
        if !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase) { try await reject(id); return }
        record.call.phase = .ending; records[id] = record; emit(.callChanged(record.call))
        finish(id, reason: .local)
        let response = try await requestInDialog("BYE", id: id, allowEnded: true)
        guard let status = response.status, (200...299).contains(status) || status == 481 else {
            throw Self.responseError(response)
        }
    }
    public func setHeld(_ held: Bool, callID id: UUID) async throws {
        guard let record = records[id], record.call.phase == .active, let local = record.localSDP else {
            throw SIPKitError.invalidState("Call is not ready for a hold change")
        }
        if record.call.localHeld == held { return }
        let offer = local.withDirection(held ? .sendonly : .sendrecv)
        try await negotiate(id, description: offer, held: held)
    }
    public func localDescription(_ id: UUID) throws -> SessionDescription? {
        guard let record = records[id], record.endedAt == nil else { throw SIPKitError.invalidState("Dialog ended") }
        return record.localSDP
    }
    public func negotiatedCodec(for id: UUID) -> AudioCodec? {
        guard let record = records[id], record.endedAt == nil else { return nil }
        return record.codec
    }
    private func publishMedia(_ remote: SessionDescription, accepted: AudioMediaParameters,
                              answeringLocally: Bool = false, id: UUID) {
        records[id]?.codec = accepted.codec
        if answeringLocally || records[id]?.call.localHeld != true {
            let peerDirection = remote.media[accepted.mediaIndex].direction
                ?? remote.attributes.compactMap(MediaDirection.init(rawValue:)).last ?? .sendrecv
            let peerAddress = remote.media[accepted.mediaIndex].connectionAddress ?? remote.address
            records[id]?.call.remoteHeld = [.sendonly, .inactive].contains(peerDirection) || ["0.0.0.0", "::"].contains(peerAddress)
        }
        let direction = answeringLocally ? accepted.direction.answerDirection : accepted.direction
        let media = AudioSDP.mediaDescription(remote, selecting: accepted, direction: direction)
        emit(.remoteMedia(callID: id, description: media))
    }
    public func renegotiate(_ id: UUID, description: SessionDescription) async throws {
        try await negotiate(id, description: description, held: nil)
    }
    private func negotiate(_ id: UUID, description: SessionDescription, held: Bool?) async throws {
        try Task.checkCancellation()
        // Once an offer is on the wire, finish its ACK and media transition even if the UI task is cancelled.
        let negotiation = Task { try await self.performNegotiation(id, description: description, held: held) }
        try await negotiation.value
    }
    private func performNegotiation(_ id: UUID, description: SessionDescription, held: Bool?) async throws {
        guard var record = records[id], record.endedAt == nil, [.active, .recovering].contains(record.call.phase), !record.offerPending else {
            throw SIPKitError.invalidState("Dialog is not ready for negotiation")
        }
        _ = try AudioSDP.parameters(in: description, codecs: account.codecs)
        let token = UUID(), wasRecovering = record.call.phase == .recovering
        var accepted = false
        record.negotiationGeneration = token; record.offerPending = true; records[id] = record
        defer { if records[id]?.negotiationGeneration == token { records[id]?.offerPending = false; records[id]?.negotiationGeneration = nil } }
        do {
            let response = try await requestInDialog("INVITE", id: id, description: description)
            guard let status = response.status, (200...299).contains(status) else { throw Self.responseError(response) }
            accepted = true
            guard let current = records[id] else { throw CancellationError() }
            try await sendDialogACK(response, dialog: current)
            let remote = try Self.sdp(in: response)
            let media = try AudioSDP.validateAnswer(remote, to: description, codecs: account.codecs)
            let timer = try SessionTimer.confirmed(by: response)
            guard records[id]?.endedAt == nil, records[id]?.negotiationGeneration == token else { throw CancellationError() }
            records[id]?.localSDP = description; records[id]?.remoteSDP = remote
            if let held { records[id]?.call.localHeld = held }
            records[id]?.call.phase = .active; records[id]?.call.lastStatus = 200
            records[id]?.recoveryDeadline?.cancel(); records[id]?.recoveryDeadline = nil
            setSessionTimer(timer, id: id)
            publishMedia(remote, accepted: media, id: id)
            if let call = records[id]?.call { emit(.callChanged(call)) }
        } catch {
            let dialogLost: Bool
            switch error as? SIPKitError {
            case .timedOut, .sipResponse(408, _), .sipResponse(481, _): dialogLost = true
            default: dialogLost = false
            }
            if records[id]?.endedAt == nil, records[id]?.negotiationGeneration == token, wasRecovering || accepted || dialogLost {
                finish(id, reason: .failure(String(describing: error)))
                if accepted || dialogLost { Task { _ = try? await self.requestInDialog("BYE", id: id, allowEnded: true) } }
            }
            throw error
        }
    }
    /// Reopen TLS and registration while retaining confirmed dialogs. The application then
    /// relocates each RTP endpoint and calls renegotiate(); it owns route-change policy.
    public func reconnect(preservingIncomingCalls: Bool = false) async throws {
        try requireUsableClient()
        if let operation = reconnectOperation { try await operation.value; return }
        if !calls.isEmpty { setRegistrationIntent(true) }
        let token = UUID(), intent = registrationIntent; reconnectOperationID = token
        let operation = Task {
            try Task.checkCancellation()
            try await self.performReconnect(intent: intent, preservingIncomingCalls: preservingIncomingCalls)
        }
        reconnectOperation = operation; defer { if reconnectOperationID == token { reconnectOperation = nil } }
        try await operation.value
    }
    private func performReconnect(intent: UUID, preservingIncomingCalls: Bool) async throws {
        guard registrationIntent == intent else { throw CancellationError() }
        // The INVITE can reach this actor after the app checks its mirrored call inventory.
        if preservingIncomingCalls, connectionInfo != nil, calls.contains(where: {
            !$0.outgoing && [.incoming, .ringing, .connecting].contains($0.phase)
        }) { return }
        connectionOperationID = UUID(); connectionOperation?.cancel(); connectionOperation = nil
        cancelRegistrationSchedule()
        let registration = registrationOperation
        registrationOperationID = UUID(); registrationOperation = nil; registration?.cancel()
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        receiveTask?.cancel(); receiveTask = nil
        failTransactions(SIPKitError.transport("TLS connection is being replaced"))
        failWrites(SIPKitError.transport("TLS connection is being replaced"))
        for id in Array(records.keys) where records[id]?.endedAt == nil { prepareForRecovery(id) }
        await old?.close(); _ = try? await registration?.value
        try Task.checkCancellation()
        guard registrationIntent == intent else { throw CancellationError() }
        if registrationDesired { try await changeRegistration(enabled: true, forceRefresh: true) }
        else { try await connect() }
    }

    static func refreshDelay(expires: Int, requested: Int) -> Double {
        if expires <= 5 { return max(0.5, Double(expires - 1)) }
        return Double(max(5, min(requested, expires - 5)))
    }

    private var transportOffersOutbound: Bool { transport is any SIPOutboundTransport && !outboundRejected }
    private var offersOutbound: Bool { account.registrationMode == .automatic && transportOffersOutbound }

    private func registrationContact() throws -> RegistrationContact {
        if account.registrationMode == .legacyTLSContact {
            guard let info = connectionInfo, let user = account.identity.user else {
                throw SIPKitError.invalidState("No contact address")
            }
            let endpoint = contactEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
            let transportParameter = contactEndpoint == nil ? "" : ";transport=TLS"
            return RegistrationContact(address: "<sip:\(user)@\(endpoint.sentBy)\(transportParameter);ob>", flow: nil)
        }
        let identifiesFlow = offersOutbound && !legacyMappedContact
        if identifiesFlow, outboundLease == nil {
            let instance = try account.registrationInstanceID ?? RegistrationIdentity.load()
            outboundLease = OutboundRegistrationLease(account: account, instance: instance)
        }
        return try RegistrationContact(address: contact(), flow: identifiesFlow ? outboundLease?.identifier : nil)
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
        registrationCSeq = (registrationCSeq + 1) & 0x7fff_ffff
        var request = try makeRequest("REGISTER", uri: account.registrar, callID: registrationID, cseq: registrationCSeq,
                                      from: "<\(account.identity)>;tag=\(registrationTag)", to: "<\(account.identity)>")
        request["Expires"] = String(expires)
        request["Contact"] = nil
        if expires == 0 { request["Allow"] = nil }
        if offersOutbound { request["Supported"] = "outbound, path" }
        request.headers += contacts.map { .init("Contact", $0) }
        return request
    }

    private func performRegistration(expires: Int) async throws -> Int {
        guard (0...86_400).contains(expires) else { throw SIPKitError.invalidState("Invalid registration expiry") }
        let operation = registrationOperationID
        var desired = expires, challenges: [String: DigestChallenge] = [:], nonces: [String: UInt32] = [:]
        var retries = 0, correctedSuccessfulResponse = false
        while true {
            try Task.checkCancellation()
            let current = try registrationContact()
            let update = registrationContacts.prepare(current, lifetime: desired)
            var request = try makeRegistrationRequest(expires: desired, contacts: update.contacts)
            for (header, challenge) in challenges {
                let key = header + ":" + challenge.nonce
                nonces[key, default: 0] += 1
                request[header] = try account.authorize(challenge, method: "REGISTER", uri: account.registrar, nonceCount: nonces[key]!)
            }
            let response = try await transact(request)
            guard registrationOperationID == operation, !Task.isCancelled else { throw CancellationError() }
            let status = response.status ?? 0
            lastRegistrationStatus = status
            if [429, 480, 503].contains(status), let value = response["Retry-After"] {
                retryAfter = UInt32(value.prefix(while: \.isNumber))
            } else { retryAfter = nil }
            if !(200...299).contains(status) {
                registrationContacts.rejected(update)
                _ = learnMapping(from: response, rewriteContact: desired > 0 && !outboundNegotiated)
                retries += 1
                guard retries <= 3 else { throw Self.responseError(response) }
                if status == 401 || status == 407 {
                    let proxy = status == 407
                    challenges[proxy ? "Proxy-Authorization" : "Authorization"] = try Self.challenge(from: response, proxy: proxy)
                    continue
                }
                if desired > 0, status == 423, let minimum = response["Min-Expires"].flatMap(Int.init),
                   minimum > desired, minimum <= 86_400 {
                    minimumRegistrationLifetime = minimum; desired = minimum; continue
                }
                if desired > 0, status == 439, offersOutbound {
                    outboundRejected = true
                    continue
                }
                throw Self.responseError(response)
            }

            let outbound = current.flow != nil && response.values(for: "Require").flatMap(Self.headerList).contains { $0.lowercased() == "outbound" }
            if desired == 0, update.removes.contains(where: {
                ((try? registrationExpiry(response, for: $0, requested: 0, outbound: outbound)) ?? 0) > 0
            }) {
                throw UnconfirmedRegistration(description: "The registrar still reports the removed SIP binding")
            }
            let negotiated = desired == 0 ? 0 : try registrationExpiry(response, for: current, requested: desired, outbound: outbound)
            let more = registrationContacts.accepted(update, expires: negotiated, outbound: outbound)
            outboundNegotiated = desired > 0 && outbound
            let corrected = learnMapping(from: response, rewriteContact: desired > 0 && !outbound && !correctedSuccessfulResponse)
            if corrected {
                // The registrar accepted an ordinary URI binding. Replace it using its observed address.
                correctedSuccessfulResponse = true
                legacyMappedContact = true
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
                await flow.setRegistrationKeepAlive(outbound: outboundNegotiated, flowTimer: desired > 0 ? timer : nil)
                guard registrationOperationID == operation, !Task.isCancelled else { throw CancellationError() }
            }
            return negotiated
        }
    }
    private func performOutgoing(_ id: UUID) async {
        do {
            for attempt in 0..<4 {
                guard let record = records[id], record.endedAt == nil else { return }
                let request = record.invite
                let response = try await transact(request, callID: id)
                guard records[id]?.endedAt == nil else { return }
                guard let status = response.status else { throw SIPKitError.invalidMessage("Missing response status") }
                records[id]?.call.lastStatus = status
                if status >= 300 { try await sendFailureACK(request: request, response: response) }
                let challenging = status == 401 || status == 407
                let minimum = try SessionTimer.retryMinimum(in: response, request: request)
                if (challenging || minimum != nil), attempt < 3 {
                    guard var next = records[id] else { return }
                    if next.cancelRequested { finish(id, reason: .cancelled); return }
                    next.localCSeq &+= 1
                    guard case .request(_, let requestURI) = request.startLine else { return }
                    var retry = try makeRequest("INVITE", uri: requestURI, callID: next.call.dialogID, cseq: next.localCSeq,
                                                from: next.localHeader, to: next.remoteHeader)
                    retry.body = request.body; retry["Content-Type"] = "application/sdp"
                    retry.headers += request.headers.filter {
                        ["route", "authorization", "proxy-authorization", "session-expires", "min-se"]
                            .contains(SIPHeader.canonical($0.name))
                    }
                    if challenging {
                        let proxy = status == 407
                        let challenge = try Self.challenge(from: response, proxy: proxy)
                        retry[proxy ? "Proxy-Authorization" : "Authorization"] = try account.authorize(
                            challenge, method: "INVITE", uri: requestURI, nonceCount: UInt32(attempt + 1))
                    }
                    if let minimum { SessionTimer.applyMinimum(minimum, to: &retry) }
                    next.invite = retry
                    next.receivedProvisional = false; next.cancelSent = false
                    next.remoteSDP = nil; next.codec = nil; next.earlyAnswers.removeAll()
                    records[id] = next; continue
                }
                guard (200...299).contains(status) else { throw Self.responseError(response) }
                guard let record = records[id], let key = AnswerKey(response) else { throw SIPKitError.invalidMessage("Missing dialog tag") }
                var dialog = try answeredDialog(record, response: response)
                let early = dialog.earlyAnswers[key.remoteTag]
                dialog.earlyAnswers.removeAll()
                dialog.established = true; records[id] = dialog
                try await sendDialogACK(response, dialog: dialog)
                guard records[id]?.endedAt == nil else { return }
                let remote: SessionDescription
                if response.body.isEmpty, let early { remote = early }
                else { remote = try Self.sdp(in: response) }
                guard let offered = dialog.localSDP else { throw SIPKitError.invalidState("Missing local offer") }
                let media = try AudioSDP.validateAnswer(remote, to: offered, codecs: account.codecs)
                let timer = try SessionTimer.confirmed(by: response)
                records[id]?.remoteSDP = remote; records[id]?.call.phase = .active
                if records[id]?.cancelRequested == true { try await hangUp(id); return }
                setSessionTimer(timer, id: id)
                publishMedia(remote, accepted: media, id: id)
                if let call = records[id]?.call { emit(.callChanged(call)) }; return
            }
        } catch {
            let cancelled = records[id]?.cancelRequested == true
            guard records[id]?.endedAt == nil else { return }
            let established = records[id]?.established == true
            if !established, error as? SIPKitError == .timedOut, records[id]?.receivedProvisional == true {
                records[id]?.cancelRequested = true
                Task { await self.cancelInvite(id) }
            }
            if cancelled { finish(id, reason: .cancelled) }
            else { finish(id, reason: .failure(String(describing: error))) }
            if established { _ = try? await requestInDialog("BYE", id: id, allowEnded: true) }
        }
    }

    private var allowedMethods: String {
        let methods = "INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE"
        return account.onMessageWaiting == nil ? methods : methods + ", NOTIFY"
    }

    private func makeRequest(_ method: String, uri: SIPURI, callID: String, cseq: UInt32, from: String, to: String,
                             routes: [SIPURI] = []) throws -> SIPMessage {
        guard let info = connectionInfo else { throw SIPKitError.invalidState("No TLS connection") }
        let via = viaEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
        var target = uri, routeSet = routes
        if let first = routes.first, !first.isLooseRoute {
            target = routeSet.removeFirst()
            routeSet.append(uri)
        }
        var request = SIPMessage(.request(method: method, uri: target), headers: [
            .init("Via", "SIP/2.0/TLS \(via.sentBy);branch=z9hG4bK\(UUID().uuidString);rport;alias"),
            .init("Max-Forwards", "70"), .init("From", from), .init("To", to), .init("Call-ID", callID),
            .init("CSeq", "\(cseq) \(method)"), .init("Contact", try contact()), .init("User-Agent", account.userAgent),
            .init("Allow", allowedMethods)
        ])
        if SessionTimer.methods.contains(method) { request["Supported"] = "timer" }
        request.headers += routeSet.map { .init("Route", "<\($0)>") }
        return request
    }
    private func contact() throws -> String {
        guard let info = connectionInfo, let user = account.identity.user else { throw SIPKitError.invalidState("No contact address") }
        let endpoint = contactEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
        let ob = transportOffersOutbound ? ";ob" : ""
        return "<sip:\(user)@\(endpoint.sentBy);transport=tls\(ob)>"
    }
    private func requestInDialog(_ method: String, id: UUID, description: SessionDescription? = nil,
                                 allowEnded: Bool = false) async throws -> SIPMessage {
        let response = try await authenticatedRequest(method, callID: id) {
            guard var record = records[id], record.endedAt == nil || allowEnded else { throw SIPKitError.invalidState("Dialog ended") }
            record.localCSeq &+= 1; records[id] = record
            var request = try dialogRequest(method, record: record, cseq: record.localCSeq)
            if SessionTimer.methods.contains(method), let timer = record.sessionSchedule?.timer {
                request["Session-Expires"] = timer.requestValue
                request["Min-SE"] = String(SessionTimer.minimum)
            }
            if let description { request.body = try description.encoded(); request["Content-Type"] = "application/sdp" }
            return request
        }
        if let contact = response["Contact"], SessionTimer.methods.contains(method),
           let status = response.status, (200...299).contains(status) {
            records[id]?.target = try Self.addressURI(contact)
        }
        return response
    }
    private func authenticatedRequest(_ method: String, callID: UUID?, make: () throws -> SIPMessage) async throws -> SIPMessage {
        var authorization: [String: String] = [:]
        var retryMinimum: UInt32?
        for attempt in 0..<4 {
            var request = try make()
            for (name, value) in authorization { request[name] = value }
            if let retryMinimum { SessionTimer.applyMinimum(retryMinimum, to: &request) }
            let response = try await transact(request, callID: callID)
            if method == "INVITE", let status = response.status, status >= 300 { try await sendFailureACK(request: request, response: response) }
            if response.status == 401 || response.status == 407 {
                let proxy = response.status == 407
                let challenge = try Self.challenge(from: response, proxy: proxy)
                guard case .request(_, let uri) = request.startLine else { throw SIPKitError.invalidState("Missing request URI") }
                authorization[proxy ? "Proxy-Authorization" : "Authorization"] = try account.authorize(challenge, method: method, uri: uri, nonceCount: UInt32(attempt + 1))
                continue
            }
            if attempt < 3, let minimum = try SessionTimer.retryMinimum(in: response, request: request) {
                retryMinimum = minimum
                continue
            }
            return response
        }
        throw SIPKitError.authentication("In-dialog challenge limit exceeded")
    }
    private func dialogRequest(_ method: String, record: Dialog, cseq: UInt32) throws -> SIPMessage {
        try makeRequest(method, uri: record.target, callID: record.call.dialogID, cseq: cseq,
                        from: record.localHeader, to: record.remoteHeader, routes: record.routes)
    }
    private func sendDialogACK(_ response: SIPMessage, dialog: Dialog) async throws {
        guard let key = AnswerKey(response), let sequence = response.cseq, let transport else { throw SIPKitError.invalidState("No ACK dialog") }
        let ack = try dialogRequest("ACK", record: dialog, cseq: sequence.number)
        acknowledgements[key] = (.sent(ack), .now + .seconds(64))
        try await sendWithDeadline(ack, over: transport)
    }
    private func sendFailureACK(request: SIPMessage, response: SIPMessage) async throws {
        guard case .request(_, let uri) = request.startLine, let sequence = request.cseq, let transport else { return }
        var ack = request; ack.startLine = .request(method: "ACK", uri: uri); ack.body = Data()
        ack["CSeq"] = "\(sequence.number) ACK"; ack["To"] = response["To"]; ack["Content-Type"] = nil
        try await sendWithDeadline(ack, over: transport)
    }
    private func cancelInvite(_ id: UUID) async {
        guard var record = records[id], record.cancelRequested, !record.cancelSent,
              !record.established, case .request(_, let uri) = record.invite.startLine else { return }
        record.cancelSent = true; records[id] = record
        var request = record.invite; request.startLine = .request(method: "CANCEL", uri: uri)
        request["CSeq"] = "\(record.invite.cseq!.number) CANCEL"; request.body = Data(); request["Content-Type"] = nil
        _ = try? await transact(request)
    }

    private func sendWithDeadline(_ message: SIPMessage, over transport: any SIPTransport) async throws {
        let id = UUID(), generation = connectionGeneration
        let timeout = min(account.transactionTimeout, .seconds(5))
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.expireWrite(id)
                }
                pendingWrites[id] = PendingWrite(continuation: continuation, deadline: deadline, generation: generation)
                Task { [weak self] in
                    do {
                        try await transport.send(message)
                        await self?.completeWrite(id, result: .success(()))
                    } catch {
                        await self?.completeWrite(id, result: .failure(error))
                    }
                }
            }
        } onCancel: { [weak self] in
            Task { await self?.completeWrite(id, result: .failure(CancellationError())) }
        }
    }
    private func completeWrite(_ id: UUID, result: Result<Void, Error>) {
        guard let write = pendingWrites.removeValue(forKey: id) else { return }
        write.deadline.cancel()
        write.continuation.resume(with: result)
    }
    private func expireWrite(_ id: UUID) async {
        guard let write = pendingWrites[id] else { return }
        completeWrite(id, result: .failure(SIPKitError.timedOut))
        await connectionLost("SIP write timed out", generation: write.generation)
    }
    private func failWrites(_ error: Error) {
        for id in Array(pendingWrites.keys) {
            completeWrite(id, result: .failure(error))
        }
    }

    private func transact(_ request: SIPMessage, callID: UUID? = nil) async throws -> SIPMessage {
        guard let key = Self.transactionKey(request), transport != nil else { throw SIPKitError.invalidState("Missing transaction or transport") }
        let timeout = account.transactionTimeout, generation = connectionGeneration
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.complete(key, result: .failure(SIPKitError.timedOut))
                }
                pending[key] = Transaction(request: request, continuation: continuation, deadline: deadline, callID: callID)
                Task { [weak self] in await self?.writeTransaction(key, generation: generation) }
            }
        } onCancel: { [weak self] in Task { await self?.complete(key, result: .failure(CancellationError())) } }
    }
    private func complete(_ key: String, result: Result<SIPMessage, Error>) {
        guard let transaction = pending.removeValue(forKey: key) else { return }
        if case .failure = result, transaction.request.method == "INVITE", let id = transaction.callID,
           let answer = AnswerKey(transaction.request), let dialog = records[id] {
            acknowledgements[answer] = (.awaitingLateAnswer(call: id, target: dialog.target), .now + .seconds(64))
        }
        transaction.deadline.cancel(); transaction.continuation.resume(with: result)
    }
    private func writeTransaction(_ key: String, generation: UUID) async {
        guard connectionGeneration == generation, let request = pending[key]?.request, let transport else { return }
        do { try await sendWithDeadline(request, over: transport) }
        catch { complete(key, result: .failure(error)) }
    }
    private func failTransactions(_ error: Error) {
        for key in Array(pending.keys) { complete(key, result: .failure(error)) }
    }
    private func receive(_ message: SIPMessage, generation: UUID) async {
        guard generation == connectionGeneration else { return }
        prune()
        if let status = message.status {
            guard let key = Self.transactionKey(message) else { return }
            if var transaction = pending[key] {
                let localTag = Self.parameter("tag", in: transaction.request["From"] ?? "")
                guard Self.parameter("tag", in: message["From"] ?? "") == localTag else { return }
                if let remoteTag = Self.parameter("tag", in: transaction.request["To"] ?? ""),
                   Self.parameter("tag", in: message["To"] ?? "") != remoteTag { return }
                if status < 200 {
                    if let id = transaction.callID, transaction.request.method == "INVITE" {
                        if records[id]?.receivedProvisional == false, records[id]?.established == false {
                            transaction.deadline.cancel()
                            transaction.deadline = Task { [weak self] in
                                do { try await Task.sleep(for: self?.account.inviteRingingTimeout ?? .seconds(180)) } catch { return }
                                await self?.complete(key, result: .failure(SIPKitError.timedOut))
                            }
                            pending[key] = transaction
                        }
                        records[id]?.call.lastStatus = status
                        records[id]?.receivedProvisional = true
                        if status >= 180, records[id]?.cancelRequested != true, records[id]?.established == false {
                            records[id]?.call.phase = .ringing
                            if let call = records[id]?.call { emit(.callChanged(call)) }
                            if let tag = Self.parameter("tag", in: message["To"] ?? ""), !message.body.isEmpty,
                               Self.hasSDPContentType(message),
                               let local = records[id]?.localSDP,
                               let early = try? SessionDescription(data: message.body),
                               let media = try? AudioSDP.validateAnswer(early, to: local, codecs: account.codecs) {
                                if let answers = records[id]?.earlyAnswers, answers[tag] != nil || answers.count < 16 {
                                    records[id]?.earlyAnswers[tag] = early
                                }
                                publishMedia(early, accepted: media, id: id)
                            }
                        }
                        if records[id]?.cancelRequested == true { Task { await self.cancelInvite(id) } }
                    }
                } else {
                    if status < 300, let id = transaction.callID, transaction.request.method == "INVITE",
                       records[id]?.established == false {
                        records[id]?.selectedInitialTag = Self.parameter("tag", in: message["To"] ?? "")
                    }
                    complete(key, result: .success(message))
                }
            } else if (200...299).contains(status), message.cseq?.method == "INVITE", let answer = AnswerKey(message) {
                if let saved = acknowledgements[answer], let transport {
                    switch saved.ack {
                    case .sent(let ack):
                        try? await sendWithDeadline(ack, over: transport)
                    case .awaitingLateAnswer(let id, let priorTarget):
                        if var dialog = records[id] {
                            dialog.target = message["Contact"].flatMap { try? Self.addressURI($0) } ?? priorTarget
                            try? await sendDialogACK(message, dialog: dialog)
                        }
                    }
                } else if let dialog = records.values.first(where: {
                    $0.call.outgoing && $0.call.dialogID == message["Call-ID"] && Self.transactionKey($0.invite) == key &&
                    Self.parameter("tag", in: $0.localHeader) == answer.localTag
                }), dialog.endedAt != nil || dialog.selectedInitialTag != answer.remoteTag {
                    try? await closeUnselectedAnswer(message, original: dialog)
                }
            }
            return
        }
        guard let method = message.method, let sequence = message.cseq, sequence.method == method,
              message.values(for: "From").count == 1, message.values(for: "To").count == 1,
              message.values(for: "Call-ID").count == 1, let sipID = message["Call-ID"], !sipID.isEmpty,
              Self.transactionKey(message) != nil else { return }
        if method != "ACK", let key = Self.transactionKey(message), let cached = serverCache[key] {
            if let transport { try? await sendWithDeadline(cached.message, over: transport) }
            return
        }
        let matched = records.first { _, value in
            value.call.dialogID == sipID && Self.parameter("tag", in: message["To"]!) == Self.parameter("tag", in: value.localHeader)
                && Self.parameter("tag", in: message["From"]!) == Self.parameter("tag", in: value.remoteHeader)
        }?.key
        do {
            if method != "ACK", method != "CANCEL" {
                let required = message.values(for: "Require").flatMap(Self.headerList).filter {
                    let tag = $0.lowercased()
                    return !tag.isEmpty && !(tag == "outbound" && outboundNegotiated)
                        && !(tag == "timer" && SessionTimer.methods.contains(method))
                }
                if !required.isEmpty {
                    try await respond(to: message, code: 420, reason: "Bad Extension", unsupported: required)
                    return
                }
            }
            switch method {
            case "OPTIONS": try await respond(to: message, code: 200, reason: "OK")
            case "NOTIFY": try await receiveMessageWaiting(message)
            case "INVITE":
                if let matched { try await receiveSessionRefresh(message, id: matched, isInvite: true) }
                else { try await receiveInvite(message) }
            case "UPDATE":
                guard let matched else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                try await receiveSessionRefresh(message, id: matched, isInvite: false)
            case "ACK":
                if let id = matched { receiveAnswerACK(message, id: id, sequence: sequence.number) }
            case "CANCEL":
                let original = records.first { _, value in
                    value.call.dialogID == sipID && value.invite.cseq?.number == sequence.number
                        && Self.topViaBranch(value.invite) == Self.topViaBranch(message)
                }
                guard let (id, record) = original, !record.call.outgoing else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                let pendingInvite = [.incoming, .ringing].contains(record.call.phase)
                let elsewhere = message.values(for: "Reason").contains { Self.parameter("cause", in: $0) == "200" }
                if pendingInvite { finish(id, reason: elsewhere ? .answeredElsewhere : .cancelled) }
                _ = try? await respond(to: message, code: 200, reason: "OK", to: record.localHeader)
                if pendingInvite {
                    _ = try? await respond(to: record.invite, code: 487, reason: "Request Terminated", to: record.localHeader)
                }
            case "BYE":
                guard let id = matched, var record = records[id], record.endedAt == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                guard sequence.number > record.remoteCSeq else { try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return }
                record.remoteCSeq = sequence.number; records[id] = record
                finish(id, reason: .remote)
                _ = try? await respond(to: message, code: 200, reason: "OK")
            default: try await respond(to: message, code: 405, reason: "Method Not Allowed")
            }
        } catch SessionTimer.NegotiationError.intervalTooSmall(let minimum) {
            _ = try? await respond(to: message, code: 422, reason: "Session Interval Too Small",
                                  headers: [.init("Min-SE", String(minimum))])
        } catch {
            if method != "ACK" { _ = try? await respond(to: message, code: 488, reason: "Not Acceptable Here") }
        }
    }

    private func receiveMessageWaiting(_ message: SIPMessage) async throws {
        guard let handler = account.onMessageWaiting else {
            try await respond(to: message, code: 405, reason: "Method Not Allowed")
            return
        }
        guard message.values(for: "Event").count == 1,
              Self.headerValue("Event", in: message) == "message-summary" else {
            try await respond(to: message, code: 489, reason: "Bad Event",
                              headers: [.init("Allow-Events", "message-summary")])
            return
        }
        // A late notification on a shared transport must not update the next account.
        guard !retired, case .request(_, let target) = message.startLine,
              target.user == account.identity.user,
              let to = message["To"], Self.parameter("tag", in: to) == nil,
              (try? Self.addressURI(to))?.user == account.identity.user,
              message.values(for: "Subscription-State").count == 1,
              Self.headerValue("Subscription-State", in: message) == "terminated" else {
            try await respond(to: message, code: 481, reason: "Subscription Does Not Exist")
            return
        }
        guard message.values(for: "Content-Type").count == 1,
              Self.headerValue("Content-Type", in: message) == "application/simple-message-summary" else {
            try await respond(to: message, code: 415, reason: "Unsupported Media Type",
                              headers: [.init("Accept", "application/simple-message-summary")])
            return
        }
        guard let count = Self.newVoiceMessageCount(in: message.body) else {
            try await respond(to: message, code: 400, reason: "Invalid Message Summary")
            return
        }
        // respond caches the final response, so retransmissions do not invoke the handler again.
        try await respond(to: message, code: 200, reason: "OK")
        if !retired { handler(count) }
    }

    private static func headerValue(_ name: String, in message: SIPMessage) -> String? {
        message[name]?.split(separator: ";", omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func newVoiceMessageCount(in body: Data) -> Int? {
        guard body.count <= 4_096, let text = String(data: body, encoding: .utf8),
              !text.contains("\0") else { return nil }
        let fields = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .prefix(while: { !$0.isEmpty })
            .map { $0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false) }
        guard let status = fields.first, status.count == 2,
              status[0].trimmingCharacters(in: .whitespaces).lowercased() == "messages-waiting",
              ["yes", "no"].contains(status[1].trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
        let voice = fields.dropFirst().filter {
            $0[0].trimmingCharacters(in: .whitespaces).lowercased() == "voice-message"
        }
        guard voice.count == 1, voice[0].count == 2,
              let match = voice[0][1].wholeMatch(of: #/[ \t]*([0-9]+)[ \t]*/[ \t]*([0-9]+)[ \t]*(?:\([ \t]*([0-9]+)[ \t]*/[ \t]*([0-9]+)[ \t]*\)[ \t]*)?/#),
              let newCount = UInt32(match.1), UInt32(match.2) != nil else { return nil }
        if let newUrgent = match.3, let oldUrgent = match.4 {
            guard UInt32(newUrgent) != nil, UInt32(oldUrgent) != nil else { return nil }
        }
        return Int(exactly: newCount)
    }

    private func receiveInvite(_ message: SIPMessage) async throws {
        guard !retired else { try await respond(to: message, code: 480, reason: "Temporarily Unavailable"); return }
        guard Self.parameter("tag", in: message["To"]!) == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
        guard calls.count < 2 else { try await respond(to: message, code: 486, reason: "Busy Here"); return }
        guard !records.values.contains(where: { $0.call.dialogID == message["Call-ID"] && $0.endedAt == nil }) else { try await respond(to: message, code: 482, reason: "Loop Detected"); return }
        guard let from = message["From"], Self.parameter("tag", in: from) != nil, let contact = message["Contact"] else {
            throw SIPKitError.invalidMessage("A From tag and Contact are required")
        }
        let offer = try message.body.isEmpty ? nil : Self.sdp(in: message)
        if let offer { _ = try AudioSDP.parameters(in: offer, codecs: account.codecs) }
        let timer = try SessionTimer.accepting(message)
        let id = UUID(), local = message["To"]! + ";tag=" + UUID().uuidString
        var call = SIPCall(id: id, dialogID: message["Call-ID"]!, remoteURI: try Self.addressURI(from), outgoing: false, phase: .incoming)
        if let start = from.firstIndex(of: "<") {
            let display = from[..<start].trimmingCharacters(in: .whitespaces)
            call.remoteDisplayName = display.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        let routes = try message.values(for: "Record-Route").flatMap(Self.headerList).map(Self.addressURI)
        records[id] = Dialog(call: call, invite: message, localHeader: local, remoteHeader: from,
            target: try Self.addressURI(contact), routes: routes, localCSeq: UInt32.random(in: 1...1_000_000),
            remoteCSeq: message.cseq!.number, remoteSDP: offer, proposedSessionTimer: timer,
            peerAllowsUpdate: SessionTimer.allowsUpdate(message))
        do { try await respond(to: message, code: 100, reason: "Trying") }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        if let current = records[id], current.endedAt == nil { emit(.callChanged(current.call)) }
    }
    private func receiveAnswerACK(_ message: SIPMessage, id: UUID, sequence: UInt32) {
        guard var record = records[id], record.endedAt == nil, record.awaitingACK == sequence else { return }
        record.answerTimer?.cancel(); record.answerTimer = nil; record.awaitingACK = nil
        record.answerResponse = nil; record.offerPending = false
        if record.call.phase != .ending { record.call.phase = .active }
        if record.awaitingSDPAnswer {
            do {
                guard let local = record.localSDP else { throw SIPKitError.invalidSDP("Missing local offer") }
                let remote = try Self.sdp(in: message)
                let media = try AudioSDP.validateAnswer(remote, to: local, codecs: account.codecs)
                record.remoteSDP = remote; record.awaitingSDPAnswer = false
                records[id] = record
                publishMedia(remote, accepted: media, id: id)
            } catch {
                finish(id, reason: .failure("Invalid SDP answer in ACK"))
                Task { _ = try? await self.requestInDialog("BYE", id: id, allowEnded: true) }
                return
            }
        } else { records[id] = record }
        if let call = records[id]?.call { emit(.callChanged(call)) }
    }
    private func receiveSessionRefresh(_ message: SIPMessage, id: UUID, isInvite: Bool) async throws {
        guard var record = records[id], record.endedAt == nil, record.established,
              [.active, .connecting].contains(record.call.phase) else {
            try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return
        }
        guard !record.offerPending, record.awaitingACK == nil else {
            try await respond(to: message, code: 491, reason: "Request Pending"); return
        }
        guard let sequence = message.cseq?.number, sequence > record.remoteCSeq, let local = record.localSDP else {
            try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return
        }
        record.remoteCSeq = sequence
        records[id] = record
        let timer = try SessionTimer.accepting(message)
        let remote = try message.body.isEmpty ? nil : Self.sdp(in: message)
        var description: SessionDescription? = isInvite ? local : nil
        var accepted: AudioMediaParameters?
        if let remote {
            let localParameters = try AudioSDP.parameters(in: local)
            var answer = try AudioSDP.answer(to: remote, address: localParameters.address, port: localParameters.port,
                                            sessionID: local.sessionID, version: local.version &+ 1, codecs: account.codecs)
            if record.call.localHeld { answer = answer.withDirection(.inactive) }
            accepted = try AudioSDP.validateAnswer(answer, to: remote, codecs: account.codecs)
            description = answer
            record.remoteSDP = remote
            record.localSDP = answer
        }
        record.awaitingACK = isInvite ? sequence : nil
        record.awaitingSDPAnswer = isInvite && remote == nil
        record.offerPending = true
        if message["Allow"] != nil { record.peerAllowsUpdate = SessionTimer.allowsUpdate(message) }
        if let contact = message["Contact"] { record.target = try Self.addressURI(contact) }
        records[id] = record
        let response: SIPMessage
        do {
            response = try await respond(to: message, code: 200, reason: "OK", to: record.localHeader,
                                         description: description, headers: timer?.responseHeaders(to: message) ?? [])
        }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        guard let current = records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        setSessionTimer(timer, id: id)
        if current.awaitingACK != nil {
            records[id]?.answerResponse = response
            scheduleAnswerRetransmission(id)
        } else if !isInvite { records[id]?.offerPending = false }
        if let remote, let accepted {
            publishMedia(remote, accepted: accepted, answeringLocally: true, id: id)
            if let call = records[id]?.call { emit(.callChanged(call)) }
        }
    }
    @discardableResult
    private func respond(to request: SIPMessage, code: Int, reason: String, to: String? = nil,
                         description: SessionDescription? = nil, unsupported: [String] = [],
                         headers: [SIPHeader] = []) async throws -> SIPMessage {
        var response = SIPMessage(.response(status: code, reason: reason))
        response.headers = request.headers.filter { ["via", "from", "to", "call-id", "cseq", "record-route"].contains(SIPHeader.canonical($0.name)) }
        if let to { response["To"] = to }
        else if code > 100, let address = response["To"], Self.parameter("tag", in: address) == nil {
            response["To"] = address + ";tag=" + UUID().uuidString
        }
        if !unsupported.isEmpty { response["Unsupported"] = unsupported.joined(separator: ", ") }
        response["User-Agent"] = account.userAgent; response["Allow"] = allowedMethods
        if (200...299).contains(code), let method = request.method, SessionTimer.methods.contains(method) {
            response["Contact"] = try contact()
            response["Supported"] = "timer"
        }
        response.headers += headers
        if let description { response.body = try description.encoded(); response["Content-Type"] = "application/sdp" }
        guard let transport else { throw SIPKitError.transport("No active SIP transport") }
        let key = Self.transactionKey(request)
        let generation = connectionGeneration
        if let key { serverCache[key] = CachedResponse(message: response, expires: .now + .seconds(64)) }
        do { try await sendWithDeadline(response, over: transport) }
        catch {
            let terminalDecision = request.method == "BYE" || request.method == "CANCEL" || (request.method == "INVITE" && code >= 300)
            if !terminalDecision, connectionGeneration == generation, let key, serverCache[key]?.message == response {
                serverCache.removeValue(forKey: key)
            }
            throw error
        }
        guard connectionGeneration == generation else { throw CancellationError() }
        return response
    }
    private func scheduleAnswerRetransmission(_ id: UUID) {
        guard records[id]?.endedAt == nil, let sequence = records[id]?.awaitingACK else { return }
        records[id]?.answerTimer?.cancel()
        records[id]?.answerTimer = Task { [weak self] in
            let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(32))
            var interval = 0.5
            while clock.now < deadline {
                do { try await clock.sleep(until: min(clock.now.advanced(by: .seconds(interval)), deadline)) } catch { return }
                guard clock.now < deadline else { break }
                guard await self?.retransmitAnswer(id, sequence: sequence) == true else { return }
                interval = min(4, interval * 2)
            }
            await self?.expireAnswer(id, sequence: sequence)
        }
    }
    private func expireAnswer(_ id: UUID, sequence: UInt32) async {
        guard records[id]?.endedAt == nil, records[id]?.awaitingACK == sequence else { return }
        finish(id, reason: .failure("ACK timeout"))
        _ = try? await requestInDialog("BYE", id: id, allowEnded: true)
    }
    private func retransmitAnswer(_ id: UUID, sequence: UInt32?) async -> Bool {
        guard let record = records[id], record.endedAt == nil, record.awaitingACK == sequence, let response = record.answerResponse else { return false }
        guard let transport else { return false }
        try? await sendWithDeadline(response, over: transport)
        return records[id]?.awaitingACK == sequence && records[id]?.endedAt == nil
    }
    private func setSessionTimer(_ timer: SessionTimer?, id: UUID) {
        guard records[id]?.endedAt == nil else { return }
        records[id]?.sessionSchedule?.cancel()
        records[id]?.sessionSchedule = nil
        guard let timer else { return }
        let token = UUID(), sleep = sessionTimerSleep
        let expiry = Task { [weak self] in
            do { try await sleep(.seconds(timer.interval)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.expireSession(id, token: token)
        }
        let refresh: Task<Void, Never>? = timer.localRefreshes ? Task { [weak self] in
            var delay = Duration.seconds(Double(timer.interval) / 2)
            while !Task.isCancelled {
                do { try await sleep(delay) } catch { return }
                guard !Task.isCancelled, let self, let retry = await self.refreshSession(id, token: token) else { return }
                delay = retry
            }
        } : nil
        records[id]?.sessionSchedule = SessionSchedule(timer: timer, token: token, refresh: refresh, expiry: expiry)
    }
    private func refreshSession(_ id: UUID, token: UUID) async -> Duration? {
        guard let record = records[id], record.endedAt == nil, record.sessionSchedule?.token == token,
              let description = record.localSDP else { return nil }
        guard record.call.phase == .active, !record.offerPending, record.awaitingACK == nil else { return .seconds(1) }
        do {
            if record.peerAllowsUpdate {
                try await refreshWithUpdate(id, token: token)
            } else {
                try await negotiate(id, description: description, held: nil)
            }
        } catch SIPKitError.sipResponse(let status, _) where record.peerAllowsUpdate && (status == 405 || status == 501) {
            records[id]?.peerAllowsUpdate = false
            return .zero
        } catch SIPKitError.sipResponse(491, _) {
            // RFC 3261 assigns different back-off windows to the two dialog participants.
            return record.call.outgoing ? .milliseconds(Int.random(in: 2100...4000)) : .milliseconds(Int.random(in: 0...2000))
        } catch {}
        return nil
    }
    private func refreshWithUpdate(_ id: UUID, token: UUID) async throws {
        let generation = connectionGeneration
        records[id]?.offerPending = true
        defer {
            if records[id]?.sessionSchedule?.token == token, connectionGeneration == generation {
                records[id]?.offerPending = false
            }
        }
        let response: SIPMessage
        do {
            response = try await requestInDialog("UPDATE", id: id)
        } catch SIPKitError.timedOut {
            expireSession(id, token: token)
            return
        }
        guard records[id]?.sessionSchedule?.token == token, connectionGeneration == generation else { return }
        guard let status = response.status, (200...299).contains(status) else {
            if response.status == 408 || response.status == 481 { expireSession(id, token: token) }
            throw Self.responseError(response)
        }
        do {
            let timer = try SessionTimer.confirmed(by: response)
            records[id]?.offerPending = false
            if response["Allow"] != nil { records[id]?.peerAllowsUpdate = SessionTimer.allowsUpdate(response) }
            setSessionTimer(timer, id: id)
        } catch {
            expireSession(id, token: token)
            throw error
        }
    }
    private func expireSession(_ id: UUID, token: UUID) {
        guard records[id]?.sessionSchedule?.token == token else { return }
        finish(id, reason: .failure("SIP session refresh expired"))
        // finish cancels the timer task. Send BYE from a separate task.
        Task { _ = try? await self.requestInDialog("BYE", id: id, allowEnded: true) }
    }
    private func finish(_ id: UUID, reason: SIPCallEndReason) {
        guard var record = records[id], record.endedAt == nil else { return }
        record.answerTimer?.cancel(); record.answerTimer = nil; record.endedAt = .now
        record.recoveryDeadline?.cancel(); record.recoveryDeadline = nil
        record.sessionSchedule?.cancel(); record.sessionSchedule = nil
        if case .failure = reason, record.call.lastStatus < 300 { record.call.lastStatus = 503 }
        record.awaitingACK = nil; record.answerResponse = nil
        record.call.endReason = reason
        if case .failure = reason { record.call.phase = .failed } else { record.call.phase = .ended }
        records[id] = record; emit(.callChanged(record.call))
        for key in pending.keys.filter({ pending[$0]?.callID == id }) {
            complete(key, result: .failure(CancellationError()))
        }
    }
    private func answeredDialog(_ original: Dialog, response: SIPMessage) throws -> Dialog {
        guard let to = response["To"], let contact = response["Contact"] else { throw SIPKitError.invalidMessage("Missing dialog target") }
        var record = original
        record.remoteHeader = to; record.target = try Self.addressURI(contact)
        record.peerAllowsUpdate = SessionTimer.allowsUpdate(response)
        record.routes = try response.values(for: "Record-Route").flatMap(Self.headerList).reversed().map(Self.addressURI)
        return record
    }
    /// Each answering branch creates its own dialog, even after local cancellation.
    private func closeUnselectedAnswer(_ response: SIPMessage, original: Dialog) async throws {
        let fork = try answeredDialog(original, response: response)
        guard let sequence = response.cseq?.number else { return }
        let generation = connectionGeneration
        try? await sendDialogACK(response, dialog: fork)
        Task {
            var cseq = sequence
            _ = try? await authenticatedRequest("BYE", callID: nil) {
                guard connectionGeneration == generation else { throw CancellationError() }
                cseq &+= 1
                return try dialogRequest("BYE", record: fork, cseq: cseq)
            }
        }
    }
    private func connectionLost(_ reason: String, generation: UUID) async {
        guard generation == connectionGeneration else { return }
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        cancelRegistrationSchedule(); failTransactions(SIPKitError.transport(reason))
        failWrites(SIPKitError.transport(reason))
        for id in Array(records.keys) where records[id]?.endedAt == nil { prepareForRecovery(id) }
        emit(.registration(.failed(reason))); emit(.disconnected(reason))
        if registrationDesired, registrationOperation == nil { scheduleRegistrationRetry() }
        await old?.close()
    }
    private func prepareForRecovery(_ id: UUID) {
        guard var record = records[id], record.endedAt == nil else { return }
        guard record.established, [.active, .recovering].contains(record.call.phase), record.awaitingACK == nil else {
            finish(id, reason: .failure("Connection lost before the dialog could be recovered")); return
        }
        record.call.phase = .recovering; record.offerPending = false; record.negotiationGeneration = UUID()
        if record.recoveryDeadline == nil {
            record.recoveryDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await self?.expireRecovery(id)
            }
        }
        records[id] = record; emit(.callChanged(record.call))
    }
    private func expireRecovery(_ id: UUID) {
        guard records[id]?.call.phase == .recovering else { return }
        finish(id, reason: .failure("Connection recovery timed out"))
    }
    private func requireEventStream() throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The SIP event stream overflowed. Create a new client.") }
    }
    private func requireUsableClient() throws {
        guard !retired else { throw SIPKitError.invalidState("The SIP account has been retired. Create a new client.") }
        try requireEventStream()
    }
    private func emit(_ event: SIPEvent) {
        if case .registration(let state) = event { registrationState = state }
        guard !eventsClosed else { return }
        if case .dropped = eventContinuation.yield(event) {
            eventsClosed = true
            setRegistrationIntent(false)
            cancelRegistrationSchedule()
            eventContinuation.finish()
            Task { await self.disconnect() }
        }
    }
    private func prune() {
        let now = ContinuousClock.now
        serverCache = serverCache.filter { $0.value.expires > now }
        acknowledgements = acknowledgements.filter { $0.value.expires > now }
        if acknowledgements.count >= 1024, let oldest = acknowledgements.min(by: { $0.value.expires < $1.value.expires })?.key {
            acknowledgements.removeValue(forKey: oldest)
        }
        let cutoff = now - .seconds(64)
        cancelledDials = cancelledDials.filter { $0.value > cutoff }
        if cancelledDials.count > 1024, let oldest = cancelledDials.min(by: { $0.value < $1.value })?.key {
            cancelledDials.removeValue(forKey: oldest)
        }
        records = records.filter { $0.value.endedAt.map { $0 > cutoff } ?? true }
        if serverCache.count >= 1024, let oldest = serverCache.min(by: { $0.value.expires < $1.value.expires })?.key {
            serverCache.removeValue(forKey: oldest)
        }
    }
    private static func hasSDPContentType(_ message: SIPMessage) -> Bool {
        message["Content-Type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/sdp"
    }
    private static func sdp(in message: SIPMessage) throws -> SessionDescription {
        guard hasSDPContentType(message) else {
            throw SIPKitError.invalidSDP("Expected application/sdp")
        }
        return try SessionDescription(data: message.body)
    }
    private static func responseError(_ message: SIPMessage) -> SIPKitError {
        if case .response(let code, let reason) = message.startLine { return .sipResponse(code, reason) }
        return .invalidMessage("Expected response")
    }
    private static func challenge(from response: SIPMessage, proxy: Bool) throws -> DigestChallenge {
        let headers = response.values(for: proxy ? "Proxy-Authenticate" : "WWW-Authenticate")
        let parsed = headers.compactMap { try? DigestChallenge($0) }.filter {
            ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains($0.algorithm.uppercased()) && ($0.qop.isEmpty || $0.qop.contains("auth"))
        }
        guard let selected = parsed.first(where: { $0.algorithm.uppercased().hasPrefix("SHA-256") }) ?? parsed.first else {
            throw SIPKitError.authentication("No usable Digest challenge")
        }
        return selected
    }
    private static func bracket(_ address: String) -> String { address.contains(":") ? "[\(address)]" : address }
    private static func transactionKey(_ message: SIPMessage) -> String? {
        guard let branch = topViaBranch(message), branch.hasPrefix("z9hG4bK"),
              let cseq = message.cseq, let callID = message["Call-ID"] else { return nil }
        return branch + ":" + cseq.method + ":" + String(cseq.number) + ":" + callID
    }
    private static func topViaBranch(_ message: SIPMessage) -> String? {
        guard let value = message["Via"], let first = headerList(value).first else { return nil }
        return parameter("branch", in: first)
    }
    static func parameter(_ name: String, in value: String) -> String? {
        var quoted = false, angle = 0, escaped = false, sections: [String] = [], current = ""
        for char in value {
            if escaped { current.append(char); escaped = false; continue }
            if char == "\\", quoted { escaped = true; current.append(char); continue }
            if char == "\"" { quoted.toggle() }
            if !quoted { if char == "<" { angle += 1 }; if char == ">" { angle -= 1 } }
            if char == ";", !quoted, angle == 0 { sections.append(current); current = "" } else { current.append(char) }
        }
        sections.append(current)
        for section in sections.dropFirst() {
            let parts = section.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == name.lowercased() {
                return parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return nil
    }
    static func headerList(_ text: String) -> [String] {
        var result: [String] = [], current = "", quoted = false, angle = 0, escaped = false
        for c in text {
            if escaped { current.append(c); escaped = false; continue }
            if c == "\\", quoted { escaped = true; current.append(c); continue }
            if c == "\"" { quoted.toggle() }
            if !quoted { if c == "<" { angle += 1 }; if c == ">" { angle -= 1 } }
            if c == ",", !quoted, angle == 0 { result.append(current.trimmingCharacters(in: .whitespaces)); current = "" }
            else { current.append(c) }
        }
        if !current.isEmpty { result.append(current.trimmingCharacters(in: .whitespaces)) }
        return result
    }
    static func addressURI(_ address: String) throws -> SIPURI {
        if let start = address.firstIndex(of: "<"), let end = address[start...].firstIndex(of: ">") {
            return try SIPURI(String(address[address.index(after: start)..<end]))
        }
        return try SIPURI(address.trimmingCharacters(in: .whitespaces))
    }
}

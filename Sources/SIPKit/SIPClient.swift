import Foundation

public struct SIPAccount: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: SIPURI
    public let registrar: SIPURI
    public let username: String
    private let secret: String
    public let host: String
    public let port: UInt16
    public var registrationLifetime: Int = 300
    public var userAgent = "SIPKit/0.1"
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
    private var registrationRetryDelay = 1.0
    private var registrationOperation: Task<Void, Error>?
    private var registrationOperationEnabled = true
    private var registrationOperationID = UUID()
    private var reconnectOperation: Task<Void, Error>?
    private var reconnectOperationID = UUID()
    public private(set) var lastRegistrationStatus = 0
    public private(set) var registrationState: SIPRegistration = .unregistered
    private var connectionGeneration = UUID()
    private var registrationCSeq: UInt32 = 0
    private let registrationID = UUID().uuidString + "@sipkit.invalid"
    private let registrationTag = UUID().uuidString
    private var records: [UUID: Dialog] = [:]
    private var hangupOperations: [UUID: Task<Void, Error>] = [:]
    private var cancelledDials: [UUID: Date] = [:]
    private var pending: [String: Transaction] = [:]
    private var pendingWrites: [UUID: PendingWrite] = [:]
    private var serverCache: [String: CachedResponse] = [:]

    private struct Transaction {
        let request: SIPMessage
        let continuation: CheckedContinuation<SIPMessage, Error>
        var deadline: Task<Void, Never>
        let callID: UUID?
    }
    private struct CachedResponse { let message: SIPMessage; let expires: Date }
    private struct PendingWrite {
        let continuation: CheckedContinuation<Void, Error>
        let deadline: Task<Void, Never>
        let generation: UUID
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
        var answerResponse: SIPMessage?
        var answerTimer: Task<Void, Never>?
        var endedAt: Date?
        var established = false
        var negotiationGeneration: UUID?
        var recoveryDeadline: Task<Void, Never>?
        var lateBYESent = false
    }

    public init(account: SIPAccount, transportFactory: (@Sendable () -> any SIPTransport)? = nil) {
        self.account = account
        self.transportFactory = transportFactory ?? { TLSSIPTransport(host: account.host, port: account.port) }
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }
    public var localConnection: SIPConnectionInfo? { connectionInfo }
    public func audioOffer(port: UInt16, address: String? = nil) throws -> SessionDescription {
        guard let connectionInfo else { throw SIPKitError.invalidState("Register before creating media") }
        return try AudioSDP.offer(address: address ?? connectionInfo.localAddress, port: port, codecs: account.codecs)
    }
    public func audioAnswer(_ id: UUID, port: UInt16, address: String? = nil) throws -> SessionDescription {
        guard let connectionInfo else { throw SIPKitError.invalidState("No incoming connection") }
        return try AudioSDP.answer(to: incomingOffer(id), address: address ?? connectionInfo.localAddress,
                                   port: port, codecs: account.codecs)
    }
    public nonisolated static func dialogID(for id: UUID) -> String { id.uuidString + "@sipkit.invalid" }
    public var calls: [SIPCall] { records.values.map(\.call).filter { ![.ended, .failed].contains($0.phase) } }

    public func connect() async throws {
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

    public func register(forceRefresh: Bool = false) async throws {
        registrationDesired = true
        try await changeRegistration(enabled: true, forceRefresh: forceRefresh)
    }
    private func changeRegistration(enabled: Bool, forceRefresh: Bool = false) async throws {
        while let operation = registrationOperation {
            let same = registrationOperationEnabled == enabled
            do { try await operation.value } catch { if same { throw error } }
            if same { return }
        }
        if enabled, !forceRefresh, case .registered(let expiry) = registrationState, expiry.timeIntervalSinceNow > 10 { return }
        let token = UUID(); registrationOperationID = token
        registrationOperationEnabled = enabled
        let operation = Task {
            guard self.registrationOperationID == token else { throw CancellationError() }
            defer { if self.registrationOperationID == token { self.registrationOperation = nil } }
            if enabled { try await self.runRegistration() }
            else {
                guard self.calls.isEmpty else { throw SIPKitError.invalidState("Cannot unregister while a call is live") }
                self.registrationTask?.cancel(); self.registrationTask = nil
                _ = try await self.performRegistration(expires: 0)
                if self.registrationOperationID == token { self.emit(.registration(.unregistered)) }
            }
        }
        registrationOperation = operation
        try await operation.value
    }
    private func runRegistration() async throws {
        lastRegistrationStatus = 0
        let token = registrationOperationID
        cancelRegistrationSchedule()
        emit(.registration(.registering))
        do {
            try await connect()
            let expires = try await performRegistration(expires: account.registrationLifetime)
            guard registrationOperationID == token, !Task.isCancelled else { throw CancellationError() }
            emit(.registration(.registered(expires: Date().addingTimeInterval(Double(expires)))))
            registrationRetryDelay = 1
            scheduleRegistration(after: max(1, Double(expires) * 0.8))
        } catch {
            if registrationOperationID == token, !Task.isCancelled {
                emit(.registration(.failed(String(describing: error))))
                if registrationDesired && Self.isTransientRegistrationFailure(error) {
                    scheduleRegistrationRetry()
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
        let delay = registrationRetryDelay
        registrationRetryDelay = min(registrationRetryDelay * 2, 60)
        scheduleRegistration(after: delay)
    }
    private func registrationScheduleFired(_ token: UUID) async {
        guard registrationDesired, registrationScheduleID == token else { return }
        registrationTask = nil
        try? await register(forceRefresh: true)
    }
    private static func isTransientRegistrationFailure(_ error: Error) -> Bool {
        guard let error = error as? SIPKitError else { return false }
        switch error {
        case .timedOut, .transport:
            return true
        case .sipResponse(let code, _):
            return code == 408 || code == 429 || (500...599).contains(code)
        default:
            return false
        }
    }
    public func unregister() async throws {
        guard calls.isEmpty else { throw SIPKitError.invalidState("Cannot unregister while a call is live") }
        registrationDesired = false
        cancelRegistrationSchedule()
        try await changeRegistration(enabled: false)
    }
    public func disconnect() async {
        connectionOperationID = UUID(); connectionOperation?.cancel(); connectionOperation = nil
        reconnectOperationID = UUID(); reconnectOperation?.cancel(); reconnectOperation = nil
        for operation in hangupOperations.values { operation.cancel() }; hangupOperations.removeAll()
        registrationOperationID = UUID(); registrationOperation?.cancel(); registrationOperation = nil
        registrationDesired = false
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
        guard connectionInfo != nil else { throw SIPKitError.invalidState("Connect before dialling") }
        prune()
        guard cancelledDials[id] == nil else { throw CancellationError() }
        guard records[id] == nil, calls.count < 2 else { throw SIPKitError.invalidState("Call limit reached or duplicate ID") }
        _ = try AudioSDP.parameters(in: offer, codecs: account.codecs)
        let sipID = Self.dialogID(for: id), tag = UUID().uuidString
        var request = try makeRequest("INVITE", uri: destination, callID: sipID, cseq: 1,
                                     from: "<\(account.identity)>;tag=\(tag)", to: "<\(destination)>")
        request.body = try offer.encoded(); request["Content-Type"] = "application/sdp"
        let call = SIPCall(id: id, dialogID: sipID, remoteURI: destination, outgoing: true, phase: .dialling)
        records[id] = Dialog(call: call, invite: request, localHeader: request["From"]!, remoteHeader: request["To"]!,
                             target: destination, localCSeq: 1, localSDP: offer)
        emit(.callChanged(call))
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
        guard let remote = record.remoteSDP else { throw SIPKitError.invalidSDP("Missing remote offer") }
        let accepted = try AudioSDP.validateAnswer(description, to: remote, codecs: account.codecs)
        record.localSDP = description; record.call.phase = .connecting; record.awaitingACK = record.invite.cseq?.number
        record.call.lastStatus = 200
        record.established = true
        records[id] = record
        emit(.callChanged(record.call))
        let response: SIPMessage
        do {
            response = try await respond(to: record.invite, code: 200, reason: "OK", to: record.localHeader, description: description)
        } catch {
            finish(id, reason: .failure(String(describing: error)))
            throw error
        }
        guard let current = records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        records[id]?.answerResponse = response
        publishMedia(remote, accepted: accepted, answeringLocally: true, id: id)
        if current.awaitingACK != nil { scheduleAnswerRetransmission(id) }
    }
    public func reject(_ id: UUID, status: Int = 486) async throws {
        guard let record = records[id], !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase),
              (300...699).contains(status) else { throw SIPKitError.invalidState("Cannot reject this call") }
        records[id]?.call.phase = .ending
        do {
            try await respond(to: record.invite, code: status, reason: status == 486 ? "Busy Here" : "Decline", to: record.localHeader)
        } catch {
            finish(id, reason: .failure(String(describing: error)))
            throw error
        }
        records[id]?.call.lastStatus = status
        finish(id, reason: .declined)
    }
    public func hangUp(_ id: UUID) async throws {
        guard var record = records[id] else {
            cancelledDials[id] = Date(); prune(); return
        }
        guard record.endedAt == nil else { return }
        if record.call.outgoing, !record.established {
            record.cancelRequested = true; record.call.phase = .ending; records[id] = record
            emit(.callChanged(record.call))
            if record.receivedProvisional { Task { await self.cancelInvite(id) } }
            return
        }
        if let operation = hangupOperations[id] { try await operation.value; return }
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
        do {
            let response = try await requestInDialog("BYE", id: id)
            guard let status = response.status, (200...299).contains(status) || status == 481 else {
                throw Self.responseError(response)
            }
            finish(id, reason: .local)
        } catch { finish(id, reason: .failure(String(describing: error))); throw error }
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
            try await sendDialogACK(id, cseq: response.cseq?.number ?? record.localCSeq)
            let remote = try Self.sdp(in: response)
            let media = try AudioSDP.validateAnswer(remote, to: description, codecs: account.codecs)
            guard records[id]?.endedAt == nil, records[id]?.negotiationGeneration == token else { throw CancellationError() }
            records[id]?.localSDP = description; records[id]?.remoteSDP = remote
            if let held { records[id]?.call.localHeld = held }
            records[id]?.call.phase = .active; records[id]?.call.lastStatus = 200
            records[id]?.recoveryDeadline?.cancel(); records[id]?.recoveryDeadline = nil
            publishMedia(remote, accepted: media, id: id)
            if let call = records[id]?.call { emit(.callChanged(call)) }
        } catch {
            if accepted, records[id]?.endedAt == nil { _ = try? await requestInDialog("BYE", id: id) }
            if wasRecovering || accepted { finish(id, reason: .failure(String(describing: error))) }
            throw error
        }
    }
    /// Reopen TLS and registration while retaining confirmed dialogs. The application then
    /// relocates each RTP endpoint and calls renegotiate(); it owns route-change policy.
    public func reconnect() async throws {
        if let operation = reconnectOperation { try await operation.value; return }
        let token = UUID(); reconnectOperationID = token
        let operation = Task { try Task.checkCancellation(); try await self.performReconnect() }
        reconnectOperation = operation; defer { if reconnectOperationID == token { reconnectOperation = nil } }
        try await operation.value
    }
    private func performReconnect() async throws {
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
        try await register(forceRefresh: true)
    }

    private func performRegistration(expires: Int) async throws -> Int {
        guard (0...86_400).contains(expires) else { throw SIPKitError.invalidState("Invalid registration expiry") }
        var desired = expires, authorization: [String: String] = [:], nonces: [String: UInt32] = [:]
        for _ in 0..<4 {
            registrationCSeq &+= 1
            var request = try makeRequest("REGISTER", uri: account.registrar, callID: registrationID, cseq: registrationCSeq,
                from: "<\(account.identity)>;tag=\(registrationTag)", to: "<\(account.identity)>")
            let localContact = try contact()
            request["Expires"] = String(desired); request["Contact"] = localContact + ";expires=\(desired)"
            for (name, value) in authorization { request[name] = value }
            let response = try await transact(request)
            lastRegistrationStatus = response.status ?? 0
            if response.status == 401 || response.status == 407 {
                let proxy = response.status == 407
                let challenge = try Self.challenge(from: response, proxy: proxy)
                nonces[challenge.nonce, default: 0] += 1
                authorization[proxy ? "Proxy-Authorization" : "Authorization"] =
                    try account.authorize(challenge, method: "REGISTER", uri: account.registrar, nonceCount: nonces[challenge.nonce]!)
                continue
            }
            if desired > 0, response.status == 423, let minimum = response["Min-Expires"].flatMap(Int.init), minimum > desired, minimum <= 86_400 { desired = minimum; continue }
            guard let status = response.status, (200...299).contains(status) else { throw Self.responseError(response) }
            if desired == 0 { return 0 }
            let binding = try Self.addressURI(localContact)
            let ownContact = response.values(for: "Contact").flatMap(Self.headerList).first { value in
                guard let uri = try? Self.addressURI(value) else { return false }
                return uri.user == binding.user && uri.host == binding.host && uri.port == binding.port &&
                    uri.isSecure == binding.isSecure &&
                    Self.parameter("transport", in: uri.rawValue)?.lowercased() == Self.parameter("transport", in: binding.rawValue)?.lowercased()
            }
            let contactExpires = ownContact.flatMap { Self.parameter("expires", in: $0) }.flatMap(Int.init)
            let negotiated = contactExpires ?? response["Expires"].flatMap(Int.init) ?? desired
            guard negotiated > 0, negotiated <= 86_400 else { throw SIPKitError.invalidMessage("Invalid registration expiry") }
            return negotiated
        }
        throw SIPKitError.authentication("Registration challenge limit exceeded")
    }
    private func performOutgoing(_ id: UUID) async {
        do {
            for attempt in 0..<3 {
                guard let record = records[id], record.endedAt == nil else { return }
                let request = record.invite
                let response = try await transact(request, callID: id)
                guard records[id]?.endedAt == nil else { return }
                guard let status = response.status else { throw SIPKitError.invalidMessage("Missing response status") }
                records[id]?.call.lastStatus = status
                if status >= 300 { try await sendFailureACK(request: request, response: response) }
                if (status == 401 || status == 407), attempt < 2 {
                    let proxy = status == 407
                    let challenge = try Self.challenge(from: response, proxy: proxy)
                    guard var next = records[id] else { return }
                    if next.cancelRequested { finish(id, reason: .cancelled); return }
                    next.localCSeq &+= 1
                    var retry = try makeRequest("INVITE", uri: next.target, callID: next.call.dialogID, cseq: next.localCSeq,
                                                from: next.localHeader, to: next.remoteHeader)
                    retry.body = request.body; retry["Content-Type"] = "application/sdp"
                    retry.headers += request.headers.filter { ["authorization", "proxy-authorization"].contains(SIPHeader.canonical($0.name)) }
                    retry[proxy ? "Proxy-Authorization" : "Authorization"] = try account.authorize(challenge, method: "INVITE", uri: next.target, nonceCount: UInt32(attempt + 1))
                    next.invite = retry
                    next.receivedProvisional = false; next.cancelSent = false
                    next.remoteSDP = nil; next.codec = nil
                    records[id] = next; continue
                }
                guard (200...299).contains(status) else { throw Self.responseError(response) }
                guard let to = response["To"], Self.parameter("tag", in: to) != nil,
                      let contact = response["Contact"], var dialog = records[id] else { throw SIPKitError.invalidMessage("Missing dialog target or tag") }
                dialog.remoteHeader = to; dialog.target = try Self.addressURI(contact)
                dialog.routes = try response.values(for: "Record-Route").flatMap(Self.headerList).reversed().map(Self.addressURI)
                dialog.established = true; records[id] = dialog
                try await sendDialogACK(id, cseq: response.cseq!.number)
                guard records[id]?.endedAt == nil else { return }
                let remote: SessionDescription
                if response.body.isEmpty, let early = records[id]?.remoteSDP { remote = early }
                else { remote = try Self.sdp(in: response) }
                guard let offered = dialog.localSDP else { throw SIPKitError.invalidState("Missing local offer") }
                let media = try AudioSDP.validateAnswer(remote, to: offered, codecs: account.codecs)
                records[id]?.remoteSDP = remote; records[id]?.call.phase = .active
                if records[id]?.cancelRequested == true { try await hangUp(id); return }
                publishMedia(remote, accepted: media, id: id)
                if let call = records[id]?.call { emit(.callChanged(call)) }; return
            }
        } catch {
            let cancelled = records[id]?.cancelRequested == true
            if records[id]?.established == true, records[id]?.endedAt == nil { _ = try? await requestInDialog("BYE", id: id) }
            else if records[id]?.endedAt == nil, records[id]?.receivedProvisional == true {
                records[id]?.cancelRequested = true
                Task { await self.cancelInvite(id) }
            }
            if cancelled { finish(id, reason: .cancelled) }
            else { finish(id, reason: .failure(String(describing: error))) }
        }
    }

    private func makeRequest(_ method: String, uri: SIPURI, callID: String, cseq: UInt32, from: String, to: String) throws -> SIPMessage {
        guard let info = connectionInfo else { throw SIPKitError.invalidState("No TLS connection") }
        let address = Self.bracket(info.localAddress)
        return SIPMessage(.request(method: method, uri: uri), headers: [
            .init("Via", "SIP/2.0/TLS \(address):\(info.localPort);branch=z9hG4bK\(UUID().uuidString);rport;alias"),
            .init("Max-Forwards", "70"), .init("From", from), .init("To", to), .init("Call-ID", callID),
            .init("CSeq", "\(cseq) \(method)"), .init("Contact", try contact()), .init("User-Agent", account.userAgent),
            .init("Allow", "INVITE, ACK, CANCEL, BYE, OPTIONS")
        ])
    }
    private func contact() throws -> String {
        guard let info = connectionInfo, let user = account.identity.user else { throw SIPKitError.invalidState("No contact address") }
        return "<sip:\(user)@\(Self.bracket(info.localAddress)):\(info.localPort);transport=tls>"
    }
    private func requestInDialog(_ method: String, id: UUID, description: SessionDescription? = nil,
                                 allowEnded: Bool = false) async throws -> SIPMessage {
        var authorization: [String: String] = [:]
        for attempt in 0..<3 {
            guard var record = records[id], record.endedAt == nil || allowEnded else { throw SIPKitError.invalidState("Dialog ended") }
            record.localCSeq &+= 1; records[id] = record
            var request = try dialogRequest(method, record: record, cseq: record.localCSeq)
            if let description { request.body = try description.encoded(); request["Content-Type"] = "application/sdp" }
            for (name, value) in authorization { request[name] = value }
            let response = try await transact(request, callID: id)
            if method == "INVITE", let status = response.status, status >= 300 { try await sendFailureACK(request: request, response: response) }
            if response.status == 401 || response.status == 407 {
                let proxy = response.status == 407
                let challenge = try Self.challenge(from: response, proxy: proxy)
                guard case .request(_, let uri) = request.startLine else { throw SIPKitError.invalidState("Missing request URI") }
                authorization[proxy ? "Proxy-Authorization" : "Authorization"] = try account.authorize(challenge, method: method, uri: uri, nonceCount: UInt32(attempt + 1))
                continue
            }
            if let contact = response["Contact"], method == "INVITE", let status = response.status, (200...299).contains(status) {
                records[id]?.target = try Self.addressURI(contact)
            }
            return response
        }
        throw SIPKitError.authentication("In-dialog challenge limit exceeded")
    }
    private func dialogRequest(_ method: String, record: Dialog, cseq: UInt32) throws -> SIPMessage {
        var target = record.target, routes = record.routes
        if let first = routes.first, !first.rawValue.lowercased().split(separator: ";").dropFirst().contains(where: { $0.split(separator: "=").first == "lr" }) {
            target = routes.removeFirst(); routes.append(record.target)
        }
        var request = try makeRequest(method, uri: target, callID: record.call.dialogID, cseq: cseq,
                                      from: record.localHeader, to: record.remoteHeader)
        for route in routes { request.headers.append(.init("Route", "<\(route)>")) }
        return request
    }
    private func sendDialogACK(_ id: UUID, cseq: UInt32) async throws {
        guard let record = records[id], let transport else { throw SIPKitError.invalidState("No ACK dialog") }
        try await sendWithDeadline(dialogRequest("ACK", record: record, cseq: cseq), over: transport)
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
        guard let key = Self.transactionKey(request), let transport else { throw SIPKitError.invalidState("Missing transaction or transport") }
        let timeout = account.transactionTimeout
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.complete(key, result: .failure(SIPKitError.timedOut))
                }
                pending[key] = Transaction(request: request, continuation: continuation, deadline: deadline, callID: callID)
                Task { [weak self] in
                    guard await self?.transactionIsPending(key) == true else { return }
                    do { try await transport.send(request) }
                    catch { await self?.complete(key, result: .failure(error)) }
                }
            }
        } onCancel: { [weak self] in Task { await self?.complete(key, result: .failure(CancellationError())) } }
    }
    private func complete(_ key: String, result: Result<SIPMessage, Error>) {
        guard let transaction = pending.removeValue(forKey: key) else { return }
        transaction.deadline.cancel(); transaction.continuation.resume(with: result)
    }
    private func transactionIsPending(_ key: String) -> Bool { pending[key] != nil }
    private func failTransactions(_ error: Error) {
        for key in Array(pending.keys) { complete(key, result: .failure(error)) }
    }
    private func receive(_ message: SIPMessage, generation: UUID) async {
        guard generation == connectionGeneration else { return }
        prune()
        if let status = message.status {
            guard let key = Self.transactionKey(message) else { return }
            if var transaction = pending[key] {
                guard message["Call-ID"] == transaction.request["Call-ID"], message.cseq?.number == transaction.request.cseq?.number else { return }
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
                            if !message.body.isEmpty,
                               Self.hasSDPContentType(message),
                               let local = records[id]?.localSDP,
                               let early = try? SessionDescription(data: message.body),
                               let media = try? AudioSDP.validateAnswer(early, to: local, codecs: account.codecs) {
                                records[id]?.remoteSDP = early
                                publishMedia(early, accepted: media, id: id)
                            }
                        }
                        if records[id]?.cancelRequested == true { Task { await self.cancelInvite(id) } }
                    }
                } else { complete(key, result: .success(message)) }
            } else if (200...299).contains(status), message.cseq?.method == "INVITE",
                      let id = records.first(where: { $0.value.call.dialogID == message["Call-ID"] && $0.value.call.outgoing })?.key {
                guard let record = records[id],
                      Self.parameter("tag", in: message["From"] ?? "") == Self.parameter("tag", in: record.localHeader) else { return }
                if record.endedAt != nil, Self.transactionKey(record.invite) == key {
                    try? await closeLateAnswer(message, id: id)
                } else if let tag = Self.parameter("tag", in: message["To"] ?? ""), tag == Self.parameter("tag", in: record.remoteHeader) {
                    try? await sendDialogACK(id, cseq: message.cseq!.number)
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
                let required = message.values(for: "Require").flatMap(Self.headerList).filter { !$0.isEmpty }
                if !required.isEmpty {
                    try await respond(to: message, code: 420, reason: "Bad Extension", unsupported: required)
                    return
                }
            }
            switch method {
            case "OPTIONS": try await respond(to: message, code: 200, reason: "OK")
            case "INVITE":
                if let matched { try await receiveReinvite(message, id: matched) }
                else { try await receiveInvite(message) }
            case "ACK":
                if let id = matched, records[id]?.endedAt == nil, records[id]?.awaitingACK == sequence.number {
                    records[id]?.answerTimer?.cancel(); records[id]?.answerTimer = nil; records[id]?.awaitingACK = nil
                    records[id]?.offerPending = false
                    if records[id]?.call.phase != .ending { records[id]?.call.phase = .active }
                    if let call = records[id]?.call { emit(.callChanged(call)) }
                }
            case "CANCEL":
                let original = records.first { _, value in
                    value.call.dialogID == sipID && value.invite.cseq?.number == sequence.number
                        && Self.parameter("branch", in: value.invite["Via"] ?? "") == Self.parameter("branch", in: message["Via"] ?? "")
                }
                guard let (id, record) = original, !record.call.outgoing else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                let pendingInvite = [.incoming, .ringing].contains(record.call.phase)
                if pendingInvite { records[id]?.call.phase = .ending }
                let elsewhere = message.values(for: "Reason").contains { Self.parameter("cause", in: $0) == "200" }
                defer { if pendingInvite { finish(id, reason: elsewhere ? .answeredElsewhere : .cancelled) } }
                try await respond(to: message, code: 200, reason: "OK")
                if pendingInvite {
                    try await respond(to: record.invite, code: 487, reason: "Request Terminated", to: record.localHeader)
                }
            case "BYE":
                guard let id = matched, var record = records[id], record.endedAt == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                guard sequence.number > record.remoteCSeq else { try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return }
                record.remoteCSeq = sequence.number; records[id] = record
                try await respond(to: message, code: 200, reason: "OK"); finish(id, reason: .remote)
            default: try await respond(to: message, code: 405, reason: "Method Not Allowed")
            }
        } catch {
            if method != "ACK" { _ = try? await respond(to: message, code: 488, reason: "Not Acceptable Here") }
        }
    }
    private func receiveInvite(_ message: SIPMessage) async throws {
        guard Self.parameter("tag", in: message["To"]!) == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
        guard calls.count < 2 else { try await respond(to: message, code: 486, reason: "Busy Here"); return }
        guard !records.values.contains(where: { $0.call.dialogID == message["Call-ID"] && $0.endedAt == nil }) else { try await respond(to: message, code: 482, reason: "Loop Detected"); return }
        guard Self.hasSDPContentType(message),
              let from = message["From"], Self.parameter("tag", in: from) != nil, let contact = message["Contact"] else {
            throw SIPKitError.invalidMessage("An initial SDP offer, From tag and Contact are required")
        }
        let offer = try SessionDescription(data: message.body); _ = try AudioSDP.parameters(in: offer, codecs: account.codecs)
        let id = UUID(), local = message["To"]! + ";tag=" + UUID().uuidString
        var call = SIPCall(id: id, dialogID: message["Call-ID"]!, remoteURI: try Self.addressURI(from), outgoing: false, phase: .incoming)
        if let start = from.firstIndex(of: "<") {
            let display = from[..<start].trimmingCharacters(in: .whitespaces)
            call.remoteDisplayName = display.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        let routes = try message.values(for: "Record-Route").flatMap(Self.headerList).map(Self.addressURI)
        records[id] = Dialog(call: call, invite: message, localHeader: local, remoteHeader: from,
            target: try Self.addressURI(contact), routes: routes, localCSeq: UInt32.random(in: 1...1_000_000),
            remoteCSeq: message.cseq!.number, remoteSDP: offer)
        do { try await respond(to: message, code: 100, reason: "Trying") }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        if let current = records[id], current.endedAt == nil { emit(.callChanged(current.call)) }
    }
    private func receiveReinvite(_ message: SIPMessage, id: UUID) async throws {
        guard var record = records[id], record.endedAt == nil, record.call.phase == .active else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
        guard !record.offerPending else { try await respond(to: message, code: 491, reason: "Request Pending"); return }
        guard message.cseq!.number > record.remoteCSeq, let local = record.localSDP else { try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return }
        let remote = try Self.sdp(in: message)
        let localParameters = try AudioSDP.parameters(in: local)
        var answer = try AudioSDP.answer(to: remote, address: localParameters.address, port: localParameters.port,
                                       sessionID: local.sessionID, version: local.version &+ 1, codecs: account.codecs)
        if record.call.localHeld { answer = answer.withDirection(.inactive) }
        let accepted = try AudioSDP.validateAnswer(answer, to: remote, codecs: account.codecs)
        record.remoteCSeq = message.cseq!.number; record.awaitingACK = message.cseq!.number
        record.remoteSDP = remote; record.localSDP = answer; record.offerPending = true
        if let contact = message["Contact"] { record.target = try Self.addressURI(contact) }
        records[id] = record
        let response: SIPMessage
        do { response = try await respond(to: message, code: 200, reason: "OK", to: record.localHeader, description: answer) }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        guard let current = records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        records[id]?.answerResponse = response
        if current.awaitingACK != nil { scheduleAnswerRetransmission(id) }
        publishMedia(remote, accepted: accepted, answeringLocally: true, id: id)
        if let call = records[id]?.call { emit(.callChanged(call)) }
    }
    @discardableResult
    private func respond(to request: SIPMessage, code: Int, reason: String, to: String? = nil,
                         description: SessionDescription? = nil, unsupported: [String] = []) async throws -> SIPMessage {
        var response = SIPMessage(.response(status: code, reason: reason))
        response.headers = request.headers.filter { ["via", "from", "to", "call-id", "cseq", "record-route"].contains(SIPHeader.canonical($0.name)) }
        if let to { response["To"] = to }
        if !unsupported.isEmpty { response["Unsupported"] = unsupported.joined(separator: ", ") }
        response["User-Agent"] = account.userAgent; response["Allow"] = "INVITE, ACK, CANCEL, BYE, OPTIONS"
        if code >= 200, request.method == "INVITE", code < 300 { response["Contact"] = try contact() }
        if let description { response.body = try description.encoded(); response["Content-Type"] = "application/sdp" }
        guard let transport else { throw SIPKitError.transport("No active SIP transport") }
        let key = Self.transactionKey(request)
        let generation = connectionGeneration
        if let key { serverCache[key] = CachedResponse(message: response, expires: Date().addingTimeInterval(64)) }
        do { try await sendWithDeadline(response, over: transport) }
        catch {
            if connectionGeneration == generation, let key, serverCache[key]?.message == response { serverCache.removeValue(forKey: key) }
            throw error
        }
        guard connectionGeneration == generation else { throw CancellationError() }
        return response
    }
    private func scheduleAnswerRetransmission(_ id: UUID) {
        guard records[id]?.endedAt == nil, let sequence = records[id]?.awaitingACK else { return }
        records[id]?.answerTimer?.cancel()
        records[id]?.answerTimer = Task { [weak self] in
            var elapsed = 0.0, interval = 0.5
            while elapsed < 32 {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                elapsed += interval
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
        do { try await sendWithDeadline(response, over: transport); return true }
        catch { return false }
    }
    private func finish(_ id: UUID, reason: SIPCallEndReason) {
        guard var record = records[id], record.endedAt == nil else { return }
        record.answerTimer?.cancel(); record.answerTimer = nil; record.endedAt = Date()
        record.recoveryDeadline?.cancel(); record.recoveryDeadline = nil
        if case .failure = reason, record.call.lastStatus < 300 { record.call.lastStatus = 503 }
        record.awaitingACK = nil; record.answerResponse = nil
        record.call.endReason = reason
        if case .failure = reason { record.call.phase = .failed } else { record.call.phase = .ended }
        records[id] = record; emit(.callChanged(record.call))
        for key in pending.keys.filter({ pending[$0]?.callID == id }) {
            complete(key, result: .failure(CancellationError()))
        }
    }
    /// An INVITE can succeed after its local deadline/CANCEL. Close that remote dialog
    /// without publishing an active call or reviving an ended application handle.
    private func closeLateAnswer(_ response: SIPMessage, id: UUID) async throws {
        guard var record = records[id], let to = response["To"], Self.parameter("tag", in: to) != nil,
              let contact = response["Contact"] else { return }
        record.remoteHeader = to; record.target = try Self.addressURI(contact)
        record.routes = try response.values(for: "Record-Route").flatMap(Self.headerList).reversed().map(Self.addressURI)
        let sendBYE = !record.lateBYESent
        record.lateBYESent = true; records[id] = record
        try await sendDialogACK(id, cseq: response.cseq!.number)
        if sendBYE { Task { _ = try? await self.requestInDialog("BYE", id: id, allowEnded: true) } }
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
    private func emit(_ event: SIPEvent) {
        if case .registration(let state) = event { registrationState = state }
        if case .dropped = eventContinuation.yield(event) {
            eventContinuation.finish()
            let generation = connectionGeneration
            Task { await self.connectionLost("Event consumer overflow", generation: generation) }
        }
    }
    private func prune() {
        let now = Date(); serverCache = serverCache.filter { $0.value.expires > now }
        cancelledDials = cancelledDials.filter { now.timeIntervalSince($0.value) < 64 }
        if cancelledDials.count > 1024, let oldest = cancelledDials.min(by: { $0.value < $1.value })?.key {
            cancelledDials.removeValue(forKey: oldest)
        }
        records = records.filter { $0.value.endedAt.map { now.timeIntervalSince($0) < 64 } ?? true }
        if serverCache.count > 1024 { serverCache.removeAll() }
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
        guard let via = message["Via"], let branch = parameter("branch", in: via), branch.hasPrefix("z9hG4bK"),
              let cseq = message.cseq, let callID = message["Call-ID"] else { return nil }
        return branch + ":" + cseq.method + ":" + String(cseq.number) + ":" + callID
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

import Foundation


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
    /// Case-insensitive names of incoming INVITE headers to expose on SIPCall.remoteInvite.
    /// Supports PBX extension headers (X-*) and Remote-Party-ID. Values may contain caller data.
    public var observedInviteHeaders: Set<String> = []
    public var tlsKeepAlivePolicy: SIPTLSKeepAlivePolicy = .requirePong
    /// Set for PBXs using SIP INFO instead of negotiated RTP telephone events.
    public var useInfoDTMF = false
    public var transactionTimeout: Duration = .seconds(32)
    /// Maximum time to wait for an incoming answer or a final response after provisional progress.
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
/// The last initial INVITE or accepted re-INVITE from the peer. A changed sequence
/// can signal a transfer or a routine media refresh. It does not establish transfer success.
public struct SIPRemoteInvite: Sendable, Equatable {
    public let sequence: UInt32
    public let headers: [SIPHeader]

    init(_ invite: SIPMessage, sequence: UInt32, observing names: Set<String>) {
        self.sequence = sequence
        let selected = Set(names.map { $0.lowercased() })
        headers = invite.headers.filter {
            let name = $0.name.lowercased()
            return (name.hasPrefix("x-") || name == "remote-party-id") && selected.contains(name)
        }
    }
}
public struct SIPCall: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let dialogID: String
    public let remoteURI: SIPURI
    public let outgoing: Bool
    public internal(set) var remoteDisplayName: String = ""
    public internal(set) var remoteInvite: SIPRemoteInvite?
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
    let eventContinuation: AsyncStream<SIPEvent>.Continuation
    var eventsClosed = false
    let account: SIPAccount
    private let transportFactory: @Sendable () -> any SIPTransport
    var transport: (any SIPTransport)?
    var connectionInfo: SIPConnectionInfo?
    var connectionOperation: Task<Void, Error>?
    var connectionOperationID = UUID()
    var receiveTask: Task<Void, Never>?
    var registrationContext = RegistrationContext()
    static let unregisterBusy = SIPKitError.invalidState("Cannot unregister while a call is live")
    var retired = false
    enum RecoveryResult { case preserved, connected, registered }
    var reconnectOperation: Task<RecoveryResult, Error>?
    var reconnectOperationID = UUID()
    /// Locally generated Call-ID for correlating a registration with registrar logs.
    public var registrationCallID: String { registrationContext.id }
    public private(set) var lastRegistrationStatus = 0
    public private(set) var registrationState: SIPRegistration = .unregistered
    var connectionGeneration = UUID()
    var contactEndpoint: RegistrationEndpoint?
    var viaEndpoint: RegistrationEndpoint?
    var serviceRoutes: [SIPURI] = []
    var dialogs = DialogState()
    var transactions = TransactionState()

    let answerACKTimeout: Duration
    let sessionTimerSleep: @Sendable (Duration) async throws -> Void

    public init(account: SIPAccount, transportFactory: (@Sendable () -> any SIPTransport)? = nil) {
        self.init(account: account, transportFactory: transportFactory, sessionTimerSleep: { try await Task.sleep(for: $0) })
    }
    init(account: SIPAccount, transportFactory: (@Sendable () -> any SIPTransport)?,
         answerACKTimeout: Duration = .seconds(32),
         sessionTimerSleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.answerACKTimeout = answerACKTimeout
        self.account = account
        self.sessionTimerSleep = sessionTimerSleep
        self.transportFactory = transportFactory ?? {
            #if os(Android)
            AndroidTransport(host: account.host, port: account.port, keepAlivePolicy: account.tlsKeepAlivePolicy)
            #else
            TLSSIPTransport(host: account.host, port: account.port, keepAlivePolicy: account.tlsKeepAlivePolicy)
            #endif
        }
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }
    public var localConnection: SIPConnectionInfo? { connectionInfo }
    func updateLastRegistrationStatus(_ status: Int) { lastRegistrationStatus = status }
    deinit {
        receiveTask?.cancel(); registrationContext.task?.cancel()
        for record in dialogs.records.values {
            record.ringingDeadline?.cancel()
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
        guard let record = dialogs.records[id], !record.call.outgoing, record.endedAt == nil else {
            throw SIPKitError.invalidState("No incoming call")
        }
        let localAddress = address ?? connectionInfo.localAddress
        if let remote = record.remoteSDP {
            return try AudioSDP.answer(to: remote, address: localAddress, port: port, codecs: account.codecs)
        }
        return try AudioSDP.offer(address: localAddress, port: port, codecs: account.codecs)
    }
    public nonisolated static func dialogID(for id: UUID) -> String { id.uuidString + "@sipkit.invalid" }
    public var calls: [SIPCall] { dialogs.records.values.map(\.call).filter { ![.ended, .failed].contains($0.phase) } }

    public func connect() async throws {
        try requireUsableClient()
        if let reconnectOperation { _ = try await reconnectOperation.value; return }
        try await connectForRegistration()
    }
    func connectForRegistration() async throws {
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
        registrationContext.outboundRejected = false; registrationContext.outboundNegotiated = false; registrationContext.legacyMappedContact = false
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

    public func disconnect() async {
        connectionOperationID = UUID(); connectionOperation?.cancel(); connectionOperation = nil
        reconnectOperationID = UUID(); reconnectOperation?.cancel(); reconnectOperation = nil
        for operation in dialogs.hangupOperations.values { operation.cancel() }; dialogs.hangupOperations.removeAll()
        registrationContext.operationID = UUID(); registrationContext.operation?.cancel(); registrationContext.operation = nil
        registrationContext.desired = false; registrationContext.intent = UUID(); registrationContext.retryDelay = 1; serviceRoutes = []
        cancelRegistrationSchedule()
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        receiveTask?.cancel(); receiveTask = nil
        failTransactions(SIPKitError.transport("Client disconnected"))
        failWrites(SIPKitError.transport("Client disconnected"))
        for id in Array(dialogs.records.keys) where dialogs.records[id]?.endedAt == nil { finish(id, reason: .local) }
        emit(.registration(.unregistered))
        await old?.close()
    }

    var allowedMethods: String {
        let methods = "INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE"
        return account.onMessageWaiting == nil ? methods : methods + ", NOTIFY"
    }

    func makeRequest(_ method: String, uri: SIPURI, callID: String, cseq: UInt32, from: String, to: String,
                             routes: [SIPURI] = []) throws -> SIPMessage {
        guard let info = connectionInfo else { throw SIPKitError.invalidState("No TLS connection") }
        if info.isDatagram && (uri.isSecure || routes.contains(where: \.isSecure)) {
            throw SIPKitError.invalidURI("SIPS requires TLS")
        }
        let via = viaEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
        var target = uri, routeSet = routes
        if let first = routes.first, !first.isLooseRoute {
            target = routeSet.removeFirst()
            routeSet.append(uri)
        }
        var request = SIPMessage(.request(method: method, uri: target), headers: [
            .init("Via", "SIP/2.0/\(info.isDatagram ? "UDP" : "TLS") \(via.sentBy);branch=z9hG4bK\(UUID().uuidString);rport\(info.isDatagram ? "" : ";alias")"),
            .init("Max-Forwards", "70"), .init("From", from), .init("To", to), .init("Call-ID", callID),
            .init("CSeq", "\(cseq) \(method)"), .init("Contact", try contact()), .init("User-Agent", account.userAgent),
            .init("Allow", allowedMethods)
        ])
        if SessionTimer.methods.contains(method) { request["Supported"] = "timer" }
        request.headers += routeSet.map { .init("Route", "<\($0)>") }
        return request
    }
    func contact() throws -> String {
        guard let info = connectionInfo, let user = account.identity.user else { throw SIPKitError.invalidState("No contact address") }
        let endpoint = contactEndpoint ?? RegistrationEndpoint(address: info.localAddress, port: info.localPort)
        let ob = transportOffersOutbound ? ";ob" : ""
        return "<sip:\(user)@\(endpoint.sentBy);transport=\(info.isDatagram ? "udp" : "tls")\(ob)>"
    }
    func requireEventStream() throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The SIP event stream overflowed. Create a new client.") }
    }
    func requireUsableClient() throws {
        guard !retired else { throw SIPKitError.invalidState("The SIP account has been retired. Create a new client.") }
        try requireEventStream()
    }
    func emit(_ event: SIPEvent) {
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
    func prune() {
        let now = ContinuousClock.now
        transactions.serverCache = transactions.serverCache.filter { $0.value.expires > now }
        transactions.failedInvites = transactions.failedInvites.filter { $0.value.expires > now }
        if transactions.failedInvites.count >= 256,
           let oldest = transactions.failedInvites.min(by: { $0.value.expires < $1.value.expires })?.key {
            transactions.failedInvites.removeValue(forKey: oldest)
        }
        transactions.acknowledgements = transactions.acknowledgements.filter { $0.value.expires > now }
        if transactions.acknowledgements.count >= 1024, let oldest = transactions.acknowledgements.min(by: { $0.value.expires < $1.value.expires })?.key {
            transactions.acknowledgements.removeValue(forKey: oldest)
        }
        let cutoff = now - .seconds(64)
        dialogs.cancelledDials = dialogs.cancelledDials.filter { $0.value > cutoff }
        if dialogs.cancelledDials.count > 1024, let oldest = dialogs.cancelledDials.min(by: { $0.value < $1.value })?.key {
            dialogs.cancelledDials.removeValue(forKey: oldest)
        }
        dialogs.records = dialogs.records.filter { $0.value.endedAt.map { $0 > cutoff } ?? true }
        if transactions.serverCache.count >= 1024, let oldest = transactions.serverCache.min(by: { $0.value.expires < $1.value.expires })?.key {
            transactions.serverCache.removeValue(forKey: oldest)
        }
    }
    static func hasSDPContentType(_ message: SIPMessage) -> Bool {
        message["Content-Type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/sdp"
    }
    static func sdp(in message: SIPMessage) throws -> SessionDescription {
        guard hasSDPContentType(message) else {
            throw SIPKitError.invalidSDP("Expected application/sdp")
        }
        return try SessionDescription(data: message.body)
    }
    static func responseError(_ message: SIPMessage) -> SIPKitError {
        if case .response(let code, let reason) = message.startLine { return .sipResponse(code, reason) }
        return .invalidMessage("Expected response")
    }
    static func challenge(from response: SIPMessage, proxy: Bool) throws -> DigestChallenge {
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
    static func transactionKey(_ message: SIPMessage) -> String? {
        guard let branch = topViaBranch(message), branch.hasPrefix("z9hG4bK"),
              let cseq = message.cseq, let callID = message["Call-ID"] else { return nil }
        return branch + ":" + cseq.method + ":" + String(cseq.number) + ":" + callID
    }
    static func topViaBranch(_ message: SIPMessage) -> String? {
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
    // Quoted display names can themselves contain angle brackets and escaped quotes.
    static func addressStart(in address: String) -> String.Index? {
        var quoted = false, escaped = false
        for index in address.indices {
            let character = address[index]
            if escaped { escaped = false; continue }
            if quoted && character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle() }
            if !quoted && character == "<" { return index }
        }
        return nil
    }
    static func addressURI(_ address: String) throws -> SIPURI {
        if let start = addressStart(in: address) {
            guard let end = address[start...].firstIndex(of: ">") else {
                throw SIPKitError.invalidMessage("Unterminated SIP address")
            }
            return try SIPURI(String(address[address.index(after: start)..<end]))
        }
        return try SIPURI(address.trimmingCharacters(in: .whitespaces))
    }
}

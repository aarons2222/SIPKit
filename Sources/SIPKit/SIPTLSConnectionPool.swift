import Foundation

protocol SIPHandoffTransport: SIPOutboundTransport {
    func prepareRegistrationHandoff(callID: String, onReady: @escaping @Sendable () -> Void) async
    func retainForAccountSwitch() async
}

/// Reuses a TLS connection when one idle, registered account hands off to another at the same registrar.
/// One account owns the connection while previous accounts may finish removing their registrations.
public actor SIPTLSConnectionPool {
    struct Endpoint: Equatable, Sendable {
        let host: String
        let domain: String
        let port: UInt16
        let keepAlivePolicy: SIPTLSKeepAlivePolicy
    }

    private struct RegistrationHandoff {
        let callID: String
        let onReady: @Sendable () -> Void
    }

    private struct Owner {
        let id: UUID
        let user: String?
        let messages: AsyncThrowingStream<SIPMessage, Error>.Continuation
        var retainOnClose = false
        var handoff: RegistrationHandoff?
    }

    private struct Flow {
        let id = UUID()
        let endpoint: Endpoint
        let transport: any SIPOutboundTransport
        var owner: Owner?
        var retiringOwners: [String: Owner] = [:]
        var finishedHandoffs: [String] = []
        // Never evict an identity while late requests can still arrive on this flow.
        var previousUsers: Set<String> = []

        func canHandOff(to owner: Owner) -> Bool {
            guard let user = owner.user, previousUsers.count < 32 || previousUsers.contains(user) else { return false }
            return !retiringOwners.values.contains { $0.user == user }
        }
        mutating func remember(_ user: String?) {
            if let user { previousUsers.insert(user) }
        }
        var connection: SIPConnectionInfo?
        var receiving: Task<Void, Never>?
        var expiry: Task<Void, Never>?
    }

    private let makeTransport: @Sendable (Endpoint) -> any SIPOutboundTransport
    private let onDiscardedPreviousAccountInvite: (@Sendable () -> Void)?
    private static let maximumRetiringOwners = 4
    private var flow: Flow?

    public init() {
        #if os(Android)
        makeTransport = { AndroidTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
        #else
        makeTransport = { TLSSIPTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
        #endif
        onDiscardedPreviousAccountInvite = nil
    }

    /// Creates a pool that reports an INVITE discarded on a reused connection for a previous account.
    /// The callback receives no SIP data and must return promptly.
    public static func reportingDiscardedPreviousAccountInvites(
        _ callback: @escaping @Sendable () -> Void
    ) -> SIPTLSConnectionPool {
        SIPTLSConnectionPool(onDiscardedPreviousAccountInvite: callback)
    }

    private init(onDiscardedPreviousAccountInvite: @escaping @Sendable () -> Void) {
        #if os(Android)
        makeTransport = { AndroidTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
        #else
        makeTransport = { TLSSIPTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
        #endif
        self.onDiscardedPreviousAccountInvite = onDiscardedPreviousAccountInvite
    }

    init(onDiscardedPreviousAccountInvite: (@Sendable () -> Void)? = nil,
         makeTransport: @escaping @Sendable (Endpoint) -> any SIPOutboundTransport) {
        self.makeTransport = makeTransport
        self.onDiscardedPreviousAccountInvite = onDiscardedPreviousAccountInvite
    }

    deinit {
        guard let flow else { return }
        flow.expiry?.cancel()
        flow.receiving?.cancel()
        let transport = flow.transport
        Task { await transport.close() }
    }

    public nonisolated func transport(for account: SIPAccount) -> any SIPTransport {
        let endpoint = Endpoint(host: account.host.lowercased(), domain: account.identity.host,
                                port: account.port, keepAlivePolicy: account.tlsKeepAlivePolicy)
        return Lease(pool: self, endpoint: endpoint, user: account.identity.user)
    }

    public func closeIdleConnection() async {
        guard flow?.owner == nil else { return }
        await closeFlow()
    }

    private func connect(_ owner: Owner, endpoint: Endpoint) async throws -> SIPConnectionInfo {
        guard flow?.owner == nil else { throw SIPKitError.invalidState("The TLS connection still has an account") }
        if let flow, flow.endpoint == endpoint, let connection = flow.connection, flow.canHandOff(to: owner) {
            flow.expiry?.cancel()
            self.flow?.expiry = nil
            self.flow?.owner = owner
            return connection
        }

        let previous = removeFlow()
        let transport = makeTransport(endpoint)
        let next = Flow(endpoint: endpoint, transport: transport, owner: owner)
        let flowID = next.id
        flow = next
        await previous?.close()
        do {
            try Task.checkCancellation()
            let connection = try await transport.connect()
            guard flow?.id == flowID else { throw CancellationError() }
            flow?.connection = connection
            flow?.receiving = Task { [weak self] in
                do {
                    for try await message in transport.messages {
                        guard !Task.isCancelled else { return }
                        await self?.receive(message, on: flowID)
                    }
                    await self?.endFlow(flowID, error: nil)
                } catch {
                    await self?.endFlow(flowID, error: error)
                }
            }
            return connection
        } catch {
            if flow?.id == flowID { await closeFlow(error: error) }
            else { await transport.close() }
            throw error
        }
    }

    private func receive(_ message: SIPMessage, on id: UUID) async {
        guard let flow, flow.id == id else { return }
        if message.status != nil, message.cseq?.method == "REGISTER", let callID = message["Call-ID"] {
            if let retiring = flow.retiringOwners[callID] {
                if case .dropped = retiring.messages.yield(message) {
                    await releaseRetiringOwner(callID: callID, error: SIPKitError.transport("SIP receive queue overflow"))
                }
                return
            }
            if flow.finishedHandoffs.contains(callID) { return }
        }

        guard let owner = flow.owner else { return }
        if case .request("INVITE", let target) = message.startLine, target.user != owner.user {
            let recipient = message["To"].flatMap { try? SIPClient.addressURI($0) }?.user
            if [target.user, recipient].compactMap({ $0 }).contains(where: {
                $0 != owner.user && flow.previousUsers.contains($0)
            }) {
                onDiscardedPreviousAccountInvite?()
                return
            }
        }
        if case .dropped = owner.messages.yield(message) {
            await closeFlow(error: SIPKitError.transport("SIP receive queue overflow"))
        }
    }

    private func send(_ message: SIPMessage, owner id: UUID) async throws {
        guard let flow else { throw SIPKitError.transport("The account has no TLS connection") }
        let removalCallID = Self.registrationRemovalCallID(message)
        if flow.owner?.id != id {
            guard let removalCallID, flow.retiringOwners[removalCallID]?.id == id else {
                throw SIPKitError.transport("The account has no TLS connection")
            }
            try await flow.transport.send(message)
            return
        }

        guard let handoff = flow.owner?.handoff, handoff.callID == removalCallID else {
            try await flow.transport.send(message)
            return
        }
        do {
            try await flow.transport.send(message)
        } catch {
            if self.flow?.id == flow.id, self.flow?.owner?.id == id {
                await closeFlow(error: error)
            }
            throw error
        }
        guard self.flow?.id == flow.id, var owner = self.flow?.owner, owner.id == id else { return }
        owner.handoff = nil
        self.flow?.retiringOwners[handoff.callID] = owner
        self.flow?.remember(owner.user)
        self.flow?.owner = nil
        scheduleIdleExpiry(for: flow.id)
        handoff.onReady()
    }

    private static func registrationRemovalCallID(_ message: SIPMessage) -> String? {
        guard message.method == "REGISTER", message.cseq?.method == "REGISTER",
              message.values(for: "Expires") == ["0"] else { return nil }
        let callIDs = message.values(for: "Call-ID")
        return callIDs.count == 1 ? callIDs.first : nil
    }

    private func prepareRegistrationHandoff(owner id: UUID, callID: String, onReady: @escaping @Sendable () -> Void) {
        guard let flow, let owner = flow.owner, owner.id == id, flow.connection != nil,
              owner.handoff == nil, !callID.isEmpty, flow.retiringOwners[callID] == nil, !flow.finishedHandoffs.contains(callID),
              flow.retiringOwners.count < Self.maximumRetiringOwners else { return }
        self.flow?.owner?.handoff = RegistrationHandoff(callID: callID, onReady: onReady)
    }

    private func keepAlive(owner id: UUID, outbound: Bool, flowTimer: UInt32?) async {
        guard let flow, flow.owner?.id == id else { return }
        await flow.transport.setRegistrationKeepAlive(outbound: outbound, flowTimer: flowTimer)
    }

    private func retain(owner id: UUID) {
        guard let flow, flow.connection != nil else { return }
        if flow.owner?.id == id {
            self.flow?.owner?.retainOnClose = true
        } else if let callID = flow.retiringOwners.first(where: { $0.value.id == id })?.key {
            self.flow?.retiringOwners[callID]?.retainOnClose = true
        }
    }

    private func release(owner id: UUID) async {
        guard let flow else { return }
        if let callID = flow.retiringOwners.first(where: { $0.value.id == id })?.key {
            await releaseRetiringOwner(callID: callID)
            return
        }
        guard let owner = flow.owner, owner.id == id else { return }
        guard owner.retainOnClose else { await closeFlow(); return }
        self.flow?.remember(owner.user)
        self.flow?.owner = nil
        owner.messages.finish()
        scheduleIdleExpiry(for: flow.id)
    }

    private func releaseRetiringOwner(callID: String, error: Error? = nil) async {
        guard let retiring = flow?.retiringOwners.removeValue(forKey: callID) else { return }
        if flow?.finishedHandoffs.count == Self.maximumRetiringOwners {
            flow?.finishedHandoffs.removeFirst()
        }
        flow?.finishedHandoffs.append(callID)
        retiring.messages.finish(throwing: error)
        guard let flow, flow.owner == nil else { return }
        if retiring.retainOnClose {
            scheduleIdleExpiry(for: flow.id)
        } else if flow.retiringOwners.isEmpty {
            await closeFlow()
        }
    }

    private func scheduleIdleExpiry(for id: UUID) {
        flow?.expiry?.cancel()
        flow?.expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.expireIdleFlow(id)
        }
    }

    private func expireIdleFlow(_ id: UUID) async {
        guard !Task.isCancelled, flow?.id == id, flow?.owner == nil else { return }
        await closeFlow()
    }

    private func endFlow(_ id: UUID, error: Error?) async {
        guard flow?.id == id else { return }
        await closeFlow(error: error)
    }

    private func removeFlow(error: Error? = nil) -> (any SIPOutboundTransport)? {
        guard let flow else { return nil }
        self.flow = nil
        flow.receiving?.cancel()
        flow.expiry?.cancel()
        flow.owner?.messages.finish(throwing: error)
        for retiring in flow.retiringOwners.values {
            retiring.messages.finish(throwing: error)
        }
        return flow.transport
    }

    private func closeFlow(error: Error? = nil) async {
        await removeFlow(error: error)?.close()
    }

    private actor Lease: SIPHandoffTransport {
        nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
        let pool: SIPTLSConnectionPool
        let endpoint: Endpoint
        let owner: Owner
        var used = false
        var closed = false

        init(pool: SIPTLSConnectionPool, endpoint: Endpoint, user: String?) {
            self.pool = pool
            self.endpoint = endpoint
            let stream = AsyncThrowingStream<SIPMessage, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
            messages = stream.stream
            owner = Owner(id: UUID(), user: user, messages: stream.continuation)
        }

        func connect() async throws -> SIPConnectionInfo {
            guard !used else { throw SIPKitError.invalidState("Transport is single-use") }
            used = true
            return try await pool.connect(owner, endpoint: endpoint)
        }

        func send(_ message: SIPMessage) async throws { try await pool.send(message, owner: owner.id) }
        func setRegistrationKeepAlive(outbound: Bool, flowTimer: UInt32?) async {
            await pool.keepAlive(owner: owner.id, outbound: outbound, flowTimer: flowTimer)
        }
        func prepareRegistrationHandoff(callID: String, onReady: @escaping @Sendable () -> Void) async {
            await pool.prepareRegistrationHandoff(owner: owner.id, callID: callID, onReady: onReady)
        }
        func retainForAccountSwitch() async { await pool.retain(owner: owner.id) }
        func close() async {
            guard !closed else { return }
            closed = true; used = true
            await pool.release(owner: owner.id)
            owner.messages.finish()
        }
        deinit {
            guard !closed, used else { return }
            // A caller can drop its transport without explicitly closing it. Release
            // only this lease, even if another account already owns the flow.
            let pool = pool, id = owner.id
            Task { await pool.release(owner: id) }
        }
    }
}

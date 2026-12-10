import Foundation

protocol SIPHandoffTransport: SIPOutboundTransport {
    func retainForAccountSwitch() async
}

/// Reuses a TLS connection when one idle, registered account hands off to another at the same registrar.
/// Only one client can use the connection at a time. Other connection lifecycles still close it.
public actor SIPTLSConnectionPool {
    struct Endpoint: Equatable, Sendable {
        let host: String
        let port: UInt16
        let keepAlivePolicy: SIPTLSKeepAlivePolicy
    }

    private struct Owner {
        let id: UUID
        let user: String?
        let messages: AsyncThrowingStream<SIPMessage, Error>.Continuation
        var retainOnClose = false
    }

    private struct Flow {
        let id = UUID()
        let endpoint: Endpoint
        let transport: any SIPOutboundTransport
        var owner: Owner?
        var previousUser: String?
        var connection: SIPConnectionInfo?
        var receiving: Task<Void, Never>?
        var expiry: Task<Void, Never>?
    }

    private let makeTransport: @Sendable (Endpoint) -> any SIPOutboundTransport
    private let onDiscardedPreviousAccountInvite: (@Sendable () -> Void)?
    private var flow: Flow?

    public init() {
        makeTransport = { TLSSIPTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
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
        makeTransport = { TLSSIPTransport(host: $0.host, port: $0.port, keepAlivePolicy: $0.keepAlivePolicy) }
        self.onDiscardedPreviousAccountInvite = onDiscardedPreviousAccountInvite
    }

    init(onDiscardedPreviousAccountInvite: (@Sendable () -> Void)? = nil,
         makeTransport: @escaping @Sendable (Endpoint) -> any SIPOutboundTransport) {
        self.makeTransport = makeTransport
        self.onDiscardedPreviousAccountInvite = onDiscardedPreviousAccountInvite
    }

    public nonisolated func transport(for account: SIPAccount) -> any SIPTransport {
        let endpoint = Endpoint(host: account.host.lowercased(), port: account.port, keepAlivePolicy: account.tlsKeepAlivePolicy)
        return Lease(pool: self, endpoint: endpoint, user: account.identity.user)
    }

    public func closeIdleConnection() async {
        guard flow?.owner == nil else { return }
        await closeFlow()
    }

    private func connect(_ owner: Owner, endpoint: Endpoint) async throws -> SIPConnectionInfo {
        guard flow?.owner == nil else { throw SIPKitError.invalidState("The TLS connection still has an account") }
        if flow?.endpoint == endpoint, let connection = flow?.connection {
            flow?.expiry?.cancel()
            flow?.expiry = nil
            flow?.owner = owner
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
        guard let flow, flow.id == id, let owner = flow.owner else { return }
        if let previous = flow.previousUser, previous != owner.user,
           case .request("INVITE", let target) = message.startLine,
           target.user == previous ||
            (target.user != owner.user && message["To"].flatMap({ try? SIPClient.addressURI($0) })?.user == previous) {
            onDiscardedPreviousAccountInvite?()
            return
        }
        if case .dropped = owner.messages.yield(message) {
            await closeFlow(error: SIPKitError.transport("SIP receive queue overflow"))
        }
    }

    private func send(_ message: SIPMessage, owner id: UUID) async throws {
        guard let flow, flow.owner?.id == id else { throw SIPKitError.transport("The account has no TLS connection") }
        try await flow.transport.send(message)
    }

    private func keepAlive(owner id: UUID, outbound: Bool, flowTimer: UInt32?) async {
        guard let flow, flow.owner?.id == id else { return }
        await flow.transport.setRegistrationKeepAlive(outbound: outbound, flowTimer: flowTimer)
    }

    private func retain(owner id: UUID) {
        guard flow?.owner?.id == id, flow?.connection != nil else { return }
        flow?.owner?.retainOnClose = true
    }

    private func release(owner id: UUID) async {
        guard let flow, let owner = flow.owner, owner.id == id else { return }
        guard owner.retainOnClose else { await closeFlow(); return }
        let flowID = flow.id
        self.flow?.previousUser = owner.user
        self.flow?.owner = nil
        owner.messages.finish()
        self.flow?.expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.expireIdleFlow(flowID)
        }
    }

    private func expireIdleFlow(_ id: UUID) async {
        guard flow?.id == id, flow?.owner == nil else { return }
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
        func retainForAccountSwitch() async { await pool.retain(owner: owner.id) }
        func close() async {
            used = true
            await pool.release(owner: owner.id)
            owner.messages.finish()
        }
    }
}

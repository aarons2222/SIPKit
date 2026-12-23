import Foundation
#if canImport(Network)
import Network
import Security
#endif

public struct SIPConnectionInfo: Sendable, Equatable {
    public let localAddress: String
    public let localPort: UInt16
    public let remoteAddress: String?
    /// Datagram transports need transaction retransmissions and UDP Via/Contact headers.
    public let isDatagram: Bool
    public init(localAddress: String, localPort: UInt16, remoteAddress: String? = nil, isDatagram: Bool = false) {
        self.isDatagram = isDatagram
        self.localAddress = localAddress; self.localPort = localPort; self.remoteAddress = remoteAddress
    }
}

public protocol SIPTransport: Sendable {
    var messages: AsyncThrowingStream<SIPMessage, Error> { get }
    func connect() async throws -> SIPConnectionInfo
    func send(_ message: SIPMessage) async throws
    func close() async
}

public enum SIPTLSKeepAlivePolicy: Equatable, Sendable {
    /// RFC 5626 Outbound flows close if the peer does not acknowledge a keep-alive.
    case requirePong
    /// Continue sending keep-alives for registrars that do not send a pong.
    case sendOnly
}

#if canImport(Network)
/// System-trusted TLS only. No certificate-verification bypass is exposed.
public actor TLSSIPTransport: SIPOutboundTransport {
    public nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
    private let continuation: AsyncThrowingStream<SIPMessage, Error>.Continuation
    private let host: String
    private let port: UInt16
    private let keepAlivePolicy: SIPTLSKeepAlivePolicy
    private let queue = DispatchQueue(label: "SIPKit.TLS")
    private var connection: NWConnection?
    private var opening: CheckedContinuation<SIPConnectionInfo, Error>?
    private var deadline: Task<Void, Never>?
    private var decoder = SIPStreamDecoder()
    private var closed = false
    private var ready = false
    private var outbound = false
    private var flowTimer: UInt32?
    private var keepAliveTask: Task<Void, Never>?
    private var pongDeadline: Task<Void, Never>?
    private var pendingPing: UUID?
    private var keepAliveGeneration = UUID()
    private var lastWrite = ContinuousClock.now

    public init(host: String, port: UInt16 = 5061, keepAlivePolicy: SIPTLSKeepAlivePolicy = .requirePong) {
        self.host = host; self.port = port; self.keepAlivePolicy = keepAlivePolicy
        (messages, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }
    public func connect() async throws -> SIPConnectionInfo {
        guard connection == nil, !closed, port > 0, !host.isEmpty else { throw SIPKitError.invalidState("Transport is single-use") }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: tls)
        let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in Task { await self?.stateChanged(state) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                opening = pending
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    await self?.openingTimedOut()
                }
                connection.start(queue: queue)
            }
        } onCancel: { [weak self] in Task { await self?.close() } }
    }
    private func openingTimedOut() {
        // The timer may already have woken when the ready callback cancels it.
        guard opening != nil else { return }
        fail(SIPKitError.timedOut)
    }
    public func send(_ message: SIPMessage) async throws {
        try await write(message.encoded())
    }
    private func write(_ data: Data) async throws {
        guard let connection, ready, !closed else { throw SIPKitError.transport("TLS is not connected") }
        lastWrite = .now
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { pending.resume(throwing: SIPKitError.transport(error.localizedDescription)) }
                else { pending.resume() }
            })
        }
    }
    public func setRegistrationKeepAlive(outbound: Bool, flowTimer: UInt32?) {
        guard !closed, self.outbound != outbound || self.flowTimer != flowTimer else { return }
        self.outbound = outbound
        self.flowTimer = flowTimer
        keepAliveGeneration = UUID()
        cancelPing()
        scheduleKeepAlive()
    }
    private func scheduleKeepAlive() {
        keepAliveTask?.cancel()
        guard ready, !closed else { return }
        let delay: Duration
        if let flowTimer, flowTimer > 0 {
            let upper = Double(flowTimer)
            delay = .seconds(Double.random(in: (0.8 * upper)...upper))
        } else if outbound {
            delay = .seconds(Double.random(in: 72...90))
        } else {
            delay = max(.zero, ContinuousClock.now.duration(to: lastWrite + .seconds(90)))
        }
        let generation = keepAliveGeneration
        keepAliveTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.sendKeepAlive(generation: generation)
        }
    }
    private func sendKeepAlive(generation: UUID) async {
        guard ready, !closed, generation == keepAliveGeneration else { return }
        if !outbound, flowTimer == nil, lastWrite.duration(to: .now) < .seconds(90) {
            scheduleKeepAlive()
            return
        }
        if outbound, keepAlivePolicy == .requirePong, pendingPing == nil {
            let ping = UUID()
            pendingPing = ping
            pongDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await self?.pingTimedOut(ping)
            }
        }
        do { try await write(Data([13, 10, 13, 10])) }
        catch { if !closed { fail(error) }; return }
        if generation == keepAliveGeneration { scheduleKeepAlive() }
    }
    private func pingTimedOut(_ ping: UUID) {
        guard pendingPing == ping else { return }
        fail(SIPKitError.transport("The registrar did not acknowledge the TLS keep-alive"))
    }
    private func cancelPing() {
        pongDeadline?.cancel(); pongDeadline = nil; pendingPing = nil
    }
    public func close() {
        guard !closed else { return }
        closed = true; ready = false; deadline?.cancel(); deadline = nil
        keepAliveTask?.cancel(); keepAliveTask = nil; cancelPing()
        opening?.resume(throwing: CancellationError()); opening = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        continuation.finish()
    }
    private func stateChanged(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard !ready, let connection else { return }
            guard case .hostPort(let address, let port) = connection.currentPath?.localEndpoint else {
                fail(SIPKitError.transport("No local TLS endpoint")); return
            }
            let local = String(describing: address).split(separator: "%").first.map(String.init) ?? ""
            ready = true; deadline?.cancel(); deadline = nil
            var remote: String?
            if case .hostPort(let peer, _) = connection.currentPath?.remoteEndpoint {
                remote = String(describing: peer).split(separator: "%").first.map(String.init)
            }
            lastWrite = .now
            scheduleKeepAlive()
            opening?.resume(returning: .init(localAddress: local, localPort: port.rawValue, remoteAddress: remote)); opening = nil
            receive()
        case .failed(let error): fail(SIPKitError.transport(error.localizedDescription))
        case .cancelled: fail(SIPKitError.transport("TLS connection closed"))
        default: break
        }
    }
    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            Task { await self?.received(data, done: done, error: error) }
        }
    }
    private func received(_ data: Data?, done: Bool, error: NWError?) {
        guard !closed else { return }
        if let error { fail(SIPKitError.transport(error.localizedDescription)); return }
        do {
            if let data {
                var receivedCRLF = false
                let messages = try decoder.append(data, onKeepAlive: { receivedCRLF = true })
                if receivedCRLF { cancelPing() }
                for message in messages {
                    if case .dropped = continuation.yield(message) { throw SIPKitError.transport("SIP receive queue overflow") }
                }
            }
            if done { fail(SIPKitError.transport("TLS peer disconnected")) } else { receive() }
        } catch { fail(error) }
    }
    private func fail(_ error: Error) {
        guard !closed else { return }
        opening?.resume(throwing: error); opening = nil
        continuation.finish(throwing: error); close()
    }
}
#endif

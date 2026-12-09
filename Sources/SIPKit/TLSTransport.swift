import Foundation
import Network
import Security

public struct SIPConnectionInfo: Sendable, Equatable {
    public let localAddress: String
    public let localPort: UInt16
    public init(localAddress: String, localPort: UInt16) { self.localAddress = localAddress; self.localPort = localPort }
}

public protocol SIPTransport: Sendable {
    var messages: AsyncThrowingStream<SIPMessage, Error> { get }
    func connect() async throws -> SIPConnectionInfo
    func send(_ message: SIPMessage) async throws
    func close() async
}

/// System-trusted TLS only. No certificate-verification bypass is exposed.
public actor TLSSIPTransport: SIPTransport {
    public nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
    private let continuation: AsyncThrowingStream<SIPMessage, Error>.Continuation
    private let host: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "SIPKit.TLS")
    private var connection: NWConnection?
    private var opening: CheckedContinuation<SIPConnectionInfo, Error>?
    private var deadline: Task<Void, Never>?
    private var decoder = SIPStreamDecoder()
    private var closed = false
    private var ready = false

    public init(host: String, port: UInt16 = 5061) {
        self.host = host; self.port = port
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
                    await self?.fail(SIPKitError.timedOut)
                }
                connection.start(queue: queue)
            }
        } onCancel: { [weak self] in Task { await self?.close() } }
    }
    public func send(_ message: SIPMessage) async throws {
        guard let connection, ready, !closed else { throw SIPKitError.transport("TLS is not connected") }
        let data = try message.encoded()
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { pending.resume(throwing: SIPKitError.transport(error.localizedDescription)) }
                else { pending.resume() }
            })
        }
    }
    public func close() {
        guard !closed else { return }
        closed = true; ready = false; deadline?.cancel(); deadline = nil
        opening?.resume(throwing: CancellationError()); opening = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        continuation.finish()
    }
    private func stateChanged(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard let connection else { return }
            guard case .hostPort(let address, let port) = connection.currentPath?.localEndpoint else {
                fail(SIPKitError.transport("No local TLS endpoint")); return
            }
            let local = String(describing: address).split(separator: "%").first.map(String.init) ?? ""
            ready = true; deadline?.cancel(); deadline = nil
            opening?.resume(returning: .init(localAddress: local, localPort: port.rawValue)); opening = nil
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
                for message in try decoder.append(data) {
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

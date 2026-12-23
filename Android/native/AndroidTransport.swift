import Dispatch
import Foundation
import SIPKitPlatform

// The JVM owns certificate validation, socket configuration and DNS. Swift owns
// framing, transactions and all call state. Never block a Swift executor on I/O.
private final class Wire: @unchecked Sendable {
    let socket: OpaquePointer
    init(_ socket: OpaquePointer) { self.socket = socket }
    deinit { sk_release(socket) }
    func close() { sk_close(socket) }

    func read(udp: Bool, pong: @escaping @Sendable () -> Void, into stream: AsyncThrowingStream<SIPMessage, Error>.Continuation) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var decoder = SIPStreamDecoder()
        defer { close() }
        do {
            while true {
                let count = sk_read(socket, &buffer, 65_536)
                guard count >= 0 else { throw SIPKitError.transport("Signalling socket closed") }
                if count == 0 { continue }
                let data = Data(buffer.prefix(Int(count)))
                let messages: [SIPMessage]
                if udp {
                    guard let packet = try? SIPMessage.datagram(data) else { continue }
                    messages = [packet]
                } else {
                    messages = try decoder.append(data, onKeepAlive: pong)
                }
                for message in messages {
                    guard case .enqueued = stream.yield(message) else {
                        throw SIPKitError.transport("SIP receive queue closed or full")
                    }
                }
            }
        } catch { stream.finish(throwing: error) }
    }
}

public actor AndroidTransport: SIPOutboundTransport {
    public nonisolated let messages: AsyncThrowingStream<SIPMessage, Error>
    private let input: AsyncThrowingStream<SIPMessage, Error>.Continuation
    private let host: String
    private let port: UInt16
    private let udp: Bool
    private let writer = DispatchQueue(label: "SIPKit.signalling.write")
    private var wire: Wire?
    private var closed = false
    private var started = false

    private let keepAlivePolicy: SIPTLSKeepAlivePolicy
    private var heartbeat: Task<Void, Never>?
    private var deadline: Task<Void, Never>?

    public init(host: String, port: UInt16, udp: Bool = false, keepAlivePolicy: SIPTLSKeepAlivePolicy = .requirePong) {
        self.keepAlivePolicy = keepAlivePolicy
        self.host = host
        self.port = port
        self.udp = udp
        (messages, input) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }

    public func connect() async throws -> SIPConnectionInfo {
        guard !started, !closed, !host.isEmpty, host.utf8.allSatisfy({ (33...126).contains($0) }), port > 0 else {
            throw SIPKitError.invalidState("Invalid endpoint or reused transport")
        }
        started = true
        let channel: Wire = try await withCheckedThrowingContinuation { pending in
            writer.async { [host, port, udp] in
                guard let socket = sk_connect(host, Int32(port), udp ? 1 : 0) else {
                    pending.resume(throwing: SIPKitError.transport("Could not open signalling socket"))
                    return
                }
                pending.resume(returning: Wire(socket))
            }
        }
        guard !closed, !Task.isCancelled else { channel.close(); throw CancellationError() }
        wire = channel
        let address = String(cString: sk_local_address(channel.socket))
        let pong: @Sendable () -> Void = { [weak self] in Task { await self?.cancelDeadline() } }
        DispatchQueue(label: "SIPKit.signalling.read").async { [udp, input] in
            channel.read(udp: udp, pong: pong, into: input)
        }
        setRegistrationKeepAlive(outbound: false, flowTimer: nil)
        return SIPConnectionInfo(localAddress: address, localPort: UInt16(sk_local_port(channel.socket)), isDatagram: udp)
    }

    public func send(_ message: SIPMessage) async throws {
        try await write(message.encoded())
    }

    public func setRegistrationKeepAlive(outbound: Bool, flowTimer: UInt32?) {
        heartbeat?.cancel()
        cancelDeadline()
        guard !closed else { return }
        let interval = Double(flowTimer.flatMap { $0 > 0 ? $0 : nil } ?? (udp ? 20 : 90))
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(Double.random(in: (0.8 * interval)...interval)))
                    guard let self else { return }
                    try await self.ping(outbound: outbound)
                } catch {
                    if !Task.isCancelled { await self?.close() }
                    return
                }
            }
        }
    }

    private func ping(outbound: Bool) async throws {
        try Task.checkCancellation()
        if outbound, !udp, keepAlivePolicy == .requirePong, deadline == nil {
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if !Task.isCancelled { await self?.close() }
            }
        }
        try await write(udp ? Data([13, 10]) : Data([13, 10, 13, 10]))
    }

    private func cancelDeadline() { deadline?.cancel(); deadline = nil }

    private func write(_ bytes: Data) async throws {
        guard !closed, let wire else { throw SIPKitError.transport("Signalling socket unavailable") }
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            writer.async {
                if bytes.withUnsafeBytes({ sk_write(wire.socket, $0.baseAddress, Int32($0.count)) }) == 1 {
                    pending.resume()
                } else { pending.resume(throwing: SIPKitError.transport("Signalling write failed")) }
            }
        }
    }

    public func close() {
        heartbeat?.cancel(); cancelDeadline()
        closed = true
        input.finish()
        wire?.close()
        wire = nil
    }

    deinit { heartbeat?.cancel(); deadline?.cancel(); input.finish(); wire?.close() }
}

import Foundation
import Network
import Testing
@testable import SIPKit

// Exercise Network.framework's real callbacks without a PBX, credentials or a trust override.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func closingDuringTLSHandshakeFinishesTheOpeningAndReceiveStream(cancelLocally: Bool) async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let (ports, ready) = AsyncThrowingStream<UInt16, Error>.makeStream()
    let (connections, accepted) = AsyncThrowingStream<NWConnection, Error>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready:
            if let port = listener?.port { ready.yield(port.rawValue) }
            ready.finish()
        case .failed(let error):
            ready.finish(throwing: error); accepted.finish(throwing: error)
        case .cancelled:
            ready.finish(); accepted.finish()
        default: break
        }
    }
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        accepted.yield(connection)
    }
    listener.start(queue: .global())
    defer { listener.cancel() }
    let boundPort = try await ports.first { _ in true }
    let transport = TLSSIPTransport(host: "127.0.0.1", port: try #require(boundPort))
    let opening = Task { try await transport.connect() }
    defer { opening.cancel() }
    let connection = try await connections.first { _ in true }
    let peer = try #require(connection)
    defer { peer.cancel() }
    var messages = transport.messages.makeAsyncIterator()
    if cancelLocally {
        opening.cancel()
        await #expect(throws: CancellationError.self) { try await opening.value }
        let end = try await messages.next()
        #expect(end == nil)
    } else {
        peer.cancel()
        await #expect(throws: SIPKitError.self) { try await opening.value }
        await #expect(throws: SIPKitError.self) { try await messages.next() }
    }
    await transport.close()
    await transport.close()
    await #expect(throws: SIPKitError.self) { try await transport.connect() }
    await #expect(throws: SIPKitError.self) { try await transport.send(SIPMessage(.response(status: 200, reason: "OK"))) }
}

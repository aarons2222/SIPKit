import Dispatch
#if os(Android)
import Android
#else
import Darwin
#endif
import Foundation

private enum SocketAPI {
    #if os(Android)
    static let close = Android.close
    static let connect = Android.connect
    static let send = Android.send
    #else
    static let close = Darwin.close
    static let connect = Darwin.connect
    static let send = Darwin.send
    #endif
}

/// A single bound socket for sending and receiving RTP; the SDP port is the send port too.
public final class UDPSocket: @unchecked Sendable {
    public let localPort: UInt16
    public let datagrams: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let queue = DispatchQueue(label: "SIPKit.UDP")
    private let descriptor: Int32
    private let family: Int32
    private let source: DispatchSourceRead
    private var closed = false
    private var connected = false
    // Only the serial read handler touches this storage. Each yielded Data owns its bytes.
    private var receiveBuffer = [UInt8](repeating: 0, count: 65_536)

    public init(port: UInt16 = 0, ipv6: Bool = false) throws {
        family = ipv6 ? AF_INET6 : AF_INET
        let descriptor = socket(family, SOCK_DGRAM, Int32(IPPROTO_UDP))
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        self.descriptor = descriptor
        if ipv6 {
            var v6Only: Int32 = 0
            guard setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only,
                             socklen_t(MemoryLayout.size(ofValue: v6Only))) == 0 else {
                let error = errno; _ = SocketAPI.close(descriptor); throw POSIXError(.init(rawValue: error) ?? .EIO)
            }
        }
        var storage = sockaddr_storage()
        let length: socklen_t
        if ipv6 {
            var address = sockaddr_in6()
            #if !os(Android)
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            address.sin6_family = sa_family_t(AF_INET6); address.sin6_port = port.bigEndian
            withUnsafeBytes(of: &address) { bytes in withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: bytes) } }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        } else {
            var address = sockaddr_in()
            #if !os(Android)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian
            withUnsafeBytes(of: &address) { bytes in withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: bytes) } }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
        }
        let bound = withUnsafePointer(to: &storage) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) } }
        guard bound == 0 else { let error = errno; _ = SocketAPI.close(descriptor); throw POSIXError(.init(rawValue: error) ?? .EIO) }
        var actual = sockaddr_storage(); var actualLength = socklen_t(MemoryLayout.size(ofValue: actual))
        let inspected = withUnsafeMutablePointer(to: &actual) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &actualLength) } }
        guard inspected == 0 else { let error = errno; _ = SocketAPI.close(descriptor); throw POSIXError(.init(rawValue: error) ?? .EIO) }
        localPort = withUnsafePointer(to: actual) { pointer in
            if ipv6 { pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) } }
            else { pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) } }
        }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = errno; _ = SocketAPI.close(descriptor); throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        (datagrams, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(128))
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { _ = SocketAPI.close(descriptor) }
        source.resume()
    }
    deinit { source.cancel(); continuation.finish() }
    public func connect(host: String, port: UInt16) async throws {
        guard port > 0 else { throw RTPError.malformedPacket }
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !closed else { pending.resume(throwing: POSIXError(.EBADF)); return }
                var hints = addrinfo(); hints.ai_family = family; hints.ai_socktype = SOCK_DGRAM; hints.ai_protocol = Int32(IPPROTO_UDP)
                #if os(Android)
                var ipv4 = in_addr()
                let host = family == AF_INET6 && inet_pton(AF_INET, host, &ipv4) == 1 ? "::ffff:" + host : host
                #else
                if family == AF_INET6 { hints.ai_flags = AI_V4MAPPED | AI_ALL }
                #endif
                var results: UnsafeMutablePointer<addrinfo>?
                let result = getaddrinfo(host, String(port), &hints, &results)
                guard result == 0, let results else { pending.resume(throwing: POSIXError(.EHOSTUNREACH)); return }
                defer { freeaddrinfo(results) }
                if SocketAPI.connect(descriptor, results.pointee.ai_addr, results.pointee.ai_addrlen) == 0 {
                    connected = true; pending.resume()
                } else { pending.resume(throwing: POSIXError(.init(rawValue: errno) ?? .EIO)) }
            }
        }
    }
    public func send(_ datagram: Data) async throws {
        guard !datagram.isEmpty, datagram.count <= 65_507 else { throw RTPError.excessivePacketSize }
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !closed, connected else { pending.resume(throwing: POSIXError(.ENOTCONN)); return }
                let sent = datagram.withUnsafeBytes { SocketAPI.send(descriptor, $0.baseAddress!, $0.count, 0) }
                if sent == datagram.count { pending.resume() }
                else { pending.resume(throwing: POSIXError(.init(rawValue: errno) ?? .EIO)) }
            }
        }
    }
    public func close() { queue.async { [self] in if !closed { closed = true; source.cancel(); continuation.finish() } } }
    private func read() {
        guard !closed else { return }
        for _ in 0..<128 {
            let count = receiveBuffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count < 0 { if errno == EAGAIN || errno == EWOULDBLOCK { break }; return }
            if count > 0, connected { continuation.yield(Data(receiveBuffer.prefix(count))) }
        }
    }
}

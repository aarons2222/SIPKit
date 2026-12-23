import Foundation
#if canImport(Network)
import Network
#else
import Android
#endif

/// A transport that can maintain an RFC 5626 connection to the registrar.
/// Ordinary SIP transports continue to use Contact-based registration.
public protocol SIPOutboundTransport: SIPTransport {
    /// A negotiated flow must detect a missing CRLF pong and close its message stream.
    func setRegistrationKeepAlive(outbound: Bool, flowTimer: UInt32?) async
}

enum RegistrationIdentity {
    /// Publish a complete UUID before another process can read the installation's identity.
    static func load(in directory: URL) throws -> UUID {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("registration-instance")
        func read() throws -> UUID {
            let data = try Data(contentsOf: destination)
            guard let text = String(data: data, encoding: .utf8), let id = UUID(uuidString: text) else {
                throw SIPKitError.invalidState("The saved SIP registration instance is invalid")
            }
            return id
        }
        do { return try read() } catch CocoaError.fileReadNoSuchFile {}
        let id = UUID()
        let staging = directory.appendingPathComponent(id.uuidString)
        defer { try? manager.removeItem(at: staging) }
        try Data(id.uuidString.utf8).write(to: staging, options: .withoutOverwriting)
        #if !os(Android)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        var file = staging
        try file.setResourceValues(attributes)
        #endif
        do { try manager.linkItem(at: staging, to: destination) }
        catch CocoaError.fileWriteFileExists { return try read() }
        return id
    }

    static func load() throws -> UUID {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        let app = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        return try load(in: support.appendingPathComponent(app).appendingPathComponent("SIPKit"))
    }
}

struct RegistrationEndpoint: Equatable {
    let address: String
    let port: UInt16

    var sentBy: String { address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)" }

    /// Use only the top Via from a matched transaction on the trusted signalling connection.
    func observed(in response: SIPMessage) -> Self? {
        guard let first = response.values(for: "Via").first.flatMap({ SIPClient.headerList($0).first }) else { return nil }
        var host = address
        if let received = SIPClient.parameter("received", in: first) {
            let literal = received.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            #if os(Android)
            guard Self.octets(literal) != nil else { return nil }
            host = literal
            #else
            if let ip = IPv4Address(literal) { host = ip.debugDescription }
            else if let ip = IPv6Address(literal) { host = ip.debugDescription }
            else { return nil }
            #endif
        }
        var mappedPort = port
        if let rport = SIPClient.parameter("rport", in: first) {
            guard let value = UInt16(rport), value > 0 else { return nil }
            mappedPort = value
        }
        return Self(address: host, port: mappedPort)
    }

    func canReplace(_ previous: Self, peer: String?) -> Bool {
        guard self != previous else { return false }
        // A private port translation on the same address is not a routable improvement.
        if Self.isPrivate(address) {
            if address == previous.address { return false }
            if !Self.isPrivate(previous.address), peer.map(Self.isPrivate) != true { return false }
        }
        return true
    }

    #if os(Android)
    private static func octets(_ literal: String) -> [UInt8]? {
        guard !literal.utf8.contains(0) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        if inet_pton(AF_INET, literal, &bytes) == 1 { return Array(bytes.prefix(4)) }
        return inet_pton(AF_INET6, literal, &bytes) == 1 ? bytes : nil
    }
    #endif

    private static func isPrivate(_ address: String) -> Bool {
        #if os(Android)
        guard let b = octets(address) else { return false }
        if b.count == 16 {
            return (b.prefix(15).allSatisfy { $0 == 0 } && b[15] == 1) ||
                (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || (b[0] & 0xfe == 0xfc)
        }
        #else
        if let ip = IPv6Address(address) {
            let b = Array(ip.rawValue)
            return ip.isLoopback || ip.isLinkLocal || (b[0] & 0xfe == 0xfc)
        }
        guard let ip = IPv4Address(address) else { return false }
        let b = Array(ip.rawValue)
        #endif
        return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) ||
                (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }
}

struct OutboundRegistrationID: Hashable, Sendable {
    let instance: UUID
    let number: Int
}

/// Overlapping clients for one address of record must be able to retire independently.
/// Reconnecting a client keeps its lease. A different account can use reg-id 1 independently.
final class OutboundRegistrationLease: Sendable {
    private struct Key: Hashable, Sendable {
        let instance: UUID
        let user: String
        let domain: String
    }

    private final class Pool: @unchecked Sendable {
        private let lock = NSLock()
        private var numbers: [Key: Set<Int>] = [:]

        func acquire(_ key: Key) -> Int {
            lock.withLock {
                var number = 1
                while numbers[key]?.contains(number) == true { number += 1 }
                numbers[key, default: []].insert(number)
                return number
            }
        }

        func release(_ number: Int, for key: Key) {
            lock.withLock {
                numbers[key]?.remove(number)
                if numbers[key]?.isEmpty == true { numbers[key] = nil }
            }
        }
    }

    private static let pool = Pool()
    private let key: Key
    let identifier: OutboundRegistrationID

    init(account: SIPAccount, instance: UUID) {
        let key = Key(instance: instance, user: account.username, domain: account.identity.host.lowercased())
        self.key = key
        identifier = OutboundRegistrationID(instance: instance, number: Self.pool.acquire(key))
    }

    deinit { Self.pool.release(identifier.number, for: key) }
}

struct RegistrationContact: Hashable {
    let address: String
    let flow: OutboundRegistrationID?

    var identifiers: String {
        guard let flow else { return "" }
        return ";reg-id=\(flow.number);+sip.instance=\"<urn:uuid:\(flow.instance.uuidString.lowercased())>\""
    }
    var value: String { address + identifiers }
}

/// Retain the contacts sent by this client, including writes whose responses might have been lost.
struct RegistrationBindings {
    private var expirations: [RegistrationContact: ContinuousClock.Instant] = [:]
    private var negotiatedOutbound: RegistrationContact?
    var isEmpty: Bool { expirations.isEmpty }

    struct Update {
        let contact: RegistrationContact
        let lifetime: Int
        let removes: [RegistrationContact]
        let replaces: [RegistrationContact]
        let moreRemovals: Bool
        let priorExpiration: ContinuousClock.Instant?

        var contacts: [String] {
            if lifetime == 0 { return removes.map(\.value) }
            return [contact.value] + removes.map { old in
                // With outbound, the same instance and reg-id name the NEW binding as well.
                // Only expire an obsolete legacy address by URI in this transaction.
                let identifiers = old.flow == contact.flow ? "" : old.identifiers
                return old.address + ";expires=0" + identifiers
            }
        }
    }

    mutating func prepare(_ contact: RegistrationContact, lifetime: Int) -> Update {
        let now = ContinuousClock.now
        if lifetime > 0 { expirations = expirations.filter { $0.value > now } }
        let prior = expirations[contact]
        var stale = Array(expirations.keys)
        var replaced: [RegistrationContact] = []
        if lifetime > 0 {
            stale.removeAll { $0 == contact }
            replaced = stale.filter { old in
                old.address == contact.address ||
                    (old == negotiatedOutbound && contact.flow != nil && old.flow == contact.flow)
            }
            stale.removeAll { replaced.contains($0) }
            expirations[contact] = max(prior ?? now, now + .seconds(lifetime))
        }
        stale.sort { $0.value < $1.value }
        return Update(contact: contact, lifetime: lifetime, removes: Array(stale.prefix(32)),
                      replaces: replaced, moreRemovals: stale.count > 32, priorExpiration: prior)
    }

    mutating func rejected(_ update: Update) {
        if update.lifetime > 0 { expirations[update.contact] = update.priorExpiration }
    }

    /// Returns true if another REGISTER is needed to clean up an earlier legacy contact.
    mutating func accepted(_ update: Update, expires: Int, outbound: Bool) -> Bool {
        for old in update.removes { expirations.removeValue(forKey: old) }
        var more = update.moreRemovals
        for old in update.replaces {
            if outbound || old.address == update.contact.address { expirations.removeValue(forKey: old) }
            else { more = true }
        }
        negotiatedOutbound = outbound && expires > 0 ? update.contact : nil
        if expires > 0 { expirations[update.contact] = .now + .seconds(expires) }
        return more
    }
}

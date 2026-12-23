import Foundation

public enum SIPKitError: Error, Sendable, Equatable {
    case invalidURI(String)
    case invalidMessage(String)
    case messageTooLarge
    case authentication(String)
    case invalidSDP(String)
    case noCompatibleCodec
    case transport(String)
    case timedOut
    case invalidState(String)
    case sipResponse(Int, String)
}

public struct SIPURI: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public let host: String
    public let port: UInt16?
    public let user: String?
    public let isSecure: Bool
    public var description: String { rawValue }

    var isLooseRoute: Bool {
        let authority = rawValue.split(separator: "@").last ?? rawValue[...]
        let parameters = authority.prefix { $0 != "?" }.split(separator: ";").dropFirst()
        return parameters.contains { $0.prefix { $0 != "=" }.lowercased() == "lr" }
    }

    public init(_ value: String) throws {
        guard !value.isEmpty, !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 32 }),
              let colon = value.firstIndex(of: ":") else { throw SIPKitError.invalidURI(value) }
        let scheme = value[..<colon].lowercased()
        guard scheme == "sip" || scheme == "sips" else { throw SIPKitError.invalidURI(value) }
        var address = value[value.index(after: colon)...]
        if let at = address.firstIndex(of: "@") {
            let username = String(address[..<at])
            guard !username.isEmpty else { throw SIPKitError.invalidURI(value) }
            user = username
            address = address[address.index(after: at)...]
        } else { user = nil }
        let hostPort = address.prefix { $0 != ";" && $0 != "?" }
        guard !hostPort.isEmpty, !hostPort.contains("@") else { throw SIPKitError.invalidURI(value) }
        let hostname: String
        let portText: Substring?
        if hostPort.first == "[" {
            guard let end = hostPort.firstIndex(of: "]") else { throw SIPKitError.invalidURI(value) }
            hostname = String(hostPort[hostPort.index(after: hostPort.startIndex)..<end])
            let suffix = hostPort[hostPort.index(after: end)...]
            guard suffix.isEmpty || suffix.first == ":" else { throw SIPKitError.invalidURI(value) }
            portText = suffix.isEmpty ? nil : suffix.dropFirst()
        } else {
            let parts = hostPort.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw SIPKitError.invalidURI(value) }
            hostname = String(parts[0]); portText = parts.count == 2 ? parts[1] : nil
        }
        guard !hostname.isEmpty else { throw SIPKitError.invalidURI(value) }
        if let portText {
            guard let parsed = UInt16(portText), parsed > 0 else { throw SIPKitError.invalidURI(value) }
            port = parsed
        } else { port = nil }
        host = hostname.lowercased(); isSecure = scheme == "sips"; rawValue = value
    }
}

public struct SIPHeader: Equatable, Sendable {
    public var name: String
    public var value: String
    public init(_ name: String, _ value: String) { self.name = name; self.value = value }
    private static let compactNames = [
        "v": "via", "f": "from", "t": "to", "i": "call-id", "m": "contact",
        "l": "content-length", "c": "content-type", "k": "supported", "s": "subject",
        "x": "session-expires", "o": "event"
    ]
    static func canonical(_ name: String) -> String {
        let lower = name.lowercased()
        guard lower.utf8.count == 1 else { return lower }
        return compactNames[lower] ?? lower
    }
}

public enum SIPStartLine: Equatable, Sendable {
    case request(method: String, uri: SIPURI)
    case response(status: Int, reason: String)
}

public struct SIPMessage: Equatable, Sendable {
    public var startLine: SIPStartLine
    public var headers: [SIPHeader]
    public var body: Data
    public init(_ startLine: SIPStartLine, headers: [SIPHeader] = [], body: Data = Data()) {
        self.startLine = startLine; self.headers = headers; self.body = body
    }
    public func values(for name: String) -> [String] {
        let key = SIPHeader.canonical(name)
        return headers.compactMap { SIPHeader.canonical($0.name) == key ? $0.value : nil }
    }
    public subscript(_ name: String) -> String? {
        get {
            let key = SIPHeader.canonical(name)
            return headers.first { SIPHeader.canonical($0.name) == key }?.value
        }
        set {
            let key = SIPHeader.canonical(name)
            headers.removeAll { SIPHeader.canonical($0.name) == key }
            if let newValue { headers.append(SIPHeader(name, newValue)) }
        }
    }
    public var method: String? { if case .request(let method, _) = startLine { return method }; return nil }
    public var status: Int? { if case .response(let status, _) = startLine { return status }; return nil }
    public var cseq: (number: UInt32, method: String)? {
        guard let text = self["CSeq"] else { return nil }
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let number = UInt32(fields[0]), number < 0x8000_0000 else { return nil }
        return (number, String(fields[1]))
    }
    public func encoded() throws -> Data {
        let line: String
        switch startLine {
        case .request(let method, let uri):
            guard Self.isToken(method) else { throw SIPKitError.invalidMessage("Invalid method") }
            line = "\(method) \(uri) SIP/2.0"
        case .response(let status, let reason):
            guard (100...699).contains(status), !Self.containsLineBreakOrNull(reason) else {
                throw SIPKitError.invalidMessage("Invalid response")
            }
            line = "SIP/2.0 \(status) \(reason)"
        }
        var text = line + "\r\n"
        for header in headers where SIPHeader.canonical(header.name) != "content-length" {
            guard Self.isToken(header.name), !Self.containsLineBreakOrNull(header.value) else { throw SIPKitError.invalidMessage("Invalid header") }
            text += "\(header.name): \(header.value)\r\n"
        }
        text += "Content-Length: \(body.count)\r\n\r\n"
        return Data(text.utf8) + body
    }
    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || "-.!%*_+`'~".utf8.contains($0) }
    }
    static func containsLineBreakOrNull(_ text: String) -> Bool {
        text.utf8.contains { $0 == 13 || $0 == 10 || $0 == 0 }
    }

    /// UDP packet boundaries delimit the body when Content-Length is absent.
    static func datagram(_ bytes: Data) throws -> SIPMessage {
        guard bytes.count <= 65_507, let split = bytes.range(of: Data([13, 10, 13, 10])) else {
            throw SIPKitError.invalidMessage("Incomplete SIP datagram")
        }
        let body = bytes[split.upperBound...]
        var (message, length) = try parseHead(Data(bytes[..<split.lowerBound]), datagramBodyLength: body.count)
        guard length <= body.count else { throw SIPKitError.invalidMessage("Truncated SIP datagram") }
        message.body = Data(body.prefix(length))
        return message
    }

    static func parseHead(_ data: Data, datagramBodyLength: Int? = nil) throws -> (SIPMessage, Int) {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw SIPKitError.invalidMessage("Invalid header encoding")
        }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw SIPKitError.invalidMessage("Missing start line") }
        let first = lines.removeFirst()
        let start: SIPStartLine
        if first.hasPrefix("SIP/2.0 ") {
            let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2, let code = Int(parts[1]), (100...699).contains(code) else {
                throw SIPKitError.invalidMessage("Invalid status line")
            }
            start = .response(status: code, reason: parts.count == 3 ? String(parts[2]) : "")
        } else {
            let parts = first.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2] == "SIP/2.0", isToken(String(parts[0])) else {
                throw SIPKitError.invalidMessage("Invalid request line")
            }
            start = .request(method: String(parts[0]), uri: try SIPURI(String(parts[1])))
        }
        var headers: [SIPHeader] = []
        for line in lines {
            guard !Self.containsLineBreakOrNull(line) else { throw SIPKitError.invalidMessage("Invalid line ending") }
            if line.first == " " || line.first == "\t" {
                guard !headers.isEmpty else { throw SIPKitError.invalidMessage("Orphan header continuation") }
                headers[headers.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                guard let colon = line.firstIndex(of: ":") else { throw SIPKitError.invalidMessage("Missing header colon") }
                let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                guard isToken(name) else { throw SIPKitError.invalidMessage("Invalid header name") }
                headers.append(SIPHeader(name, String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
            }
            guard headers.count <= 256 else { throw SIPKitError.messageTooLarge }
        }
        let message = SIPMessage(start, headers: headers)
        let lengths = message.values(for: "Content-Length")
        if lengths.isEmpty, let datagramBodyLength { return (message, datagramBodyLength) }
        guard lengths.count == 1, !lengths[0].isEmpty, lengths[0].utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(lengths[0]), length <= SIPStreamDecoder.maximumBodyBytes else {
            throw SIPKitError.invalidMessage("A single bounded Content-Length is required on TLS")
        }
        return (message, length)
    }
}

/// Bounded SIP-over-TCP/TLS framing. Bodies are bytes, never character counts.
public struct SIPStreamDecoder: Sendable {
    public static let maximumHeaderBytes = 65_536
    public static let maximumBodyBytes = 262_144
    private var buffer = Data()
    private static let delimiter = Data([13, 10, 13, 10])
    private var searchOffset = 0
    private var pendingBody: (message: SIPMessage, length: Int)?
    public init() {}
    public mutating func append(_ bytes: Data) throws -> [SIPMessage] {
        try append(bytes, onKeepAlive: {})
    }
    mutating func append(_ bytes: Data, onKeepAlive: () -> Void) throws -> [SIPMessage] {
        var result: [SIPMessage] = []
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            let end = cursor + min(bytes.endIndex - cursor, Self.maximumHeaderBytes)
            buffer.append(contentsOf: bytes[cursor..<end])
            try drain(into: &result, onKeepAlive: onKeepAlive)
            cursor = end
        }
        return result
    }
    private mutating func drain(into result: inout [SIPMessage], onKeepAlive: () -> Void) throws {
        while true {
            if var body = pendingBody {
                guard buffer.count >= body.length else { return }
                body.message.body = Data(buffer.prefix(body.length))
                buffer.removeFirst(body.length)
                pendingBody = nil
                result.append(body.message)
                continue
            }
            while buffer.starts(with: [13, 10]) {
                buffer.removeFirst(2); searchOffset = 0; onKeepAlive()
            }
            let search = (buffer.startIndex + searchOffset)..<buffer.endIndex
            guard let delimiter = buffer.range(of: Self.delimiter, in: search) else {
                let excess = buffer.count - Self.maximumHeaderBytes
                if excess > 0 {
                    guard excess <= 3, (excess...3).contains(where: { buffer.suffix($0).elementsEqual(Self.delimiter.prefix($0)) }) else {
                        throw SIPKitError.messageTooLarge
                    }
                }
                searchOffset = max(0, buffer.count - 3)
                return
            }
            let headLength = buffer.distance(from: buffer.startIndex, to: delimiter.lowerBound)
            guard headLength <= Self.maximumHeaderBytes else { throw SIPKitError.messageTooLarge }
            pendingBody = try SIPMessage.parseHead(Data(buffer[..<delimiter.lowerBound]))
            buffer.removeSubrange(..<delimiter.upperBound)
            searchOffset = 0
        }
    }
}

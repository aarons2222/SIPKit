#if os(Android)
import SIPKitPlatform
#else
import CryptoKit
#endif
import Foundation

/// Outstanding proxy and server challenges for one request's retries. Every retry
/// answers each challenge afresh, counting uses per nonce (RFC 7616 section 3.4).
struct DigestCredentials {
    private var proxy: DigestChallenge?
    private var server: DigestChallenge?
    private var nonceCounts: [String: UInt32] = [:]

    mutating func record(_ challenge: DigestChallenge, proxy isProxy: Bool) {
        if isProxy { proxy = challenge } else { server = challenge }
    }

    mutating func apply(to request: inout SIPMessage, account: SIPAccount, method: String, uri: SIPURI) throws {
        for (header, challenge) in [("Proxy-Authorization", proxy), ("Authorization", server)] {
            guard let challenge else { continue }
            let key = header + ":" + challenge.nonce
            nonceCounts[key, default: 0] += 1
            request[header] = try account.authorize(challenge, method: method, uri: uri, nonceCount: nonceCounts[key]!)
        }
    }
}

public struct DigestChallenge: Sendable, Equatable {
    public let realm: String
    public let nonce: String
    public let algorithm: String
    public let qop: [String]
    public let opaque: String?
    public let stale: Bool

    public init(_ header: String) throws {
        guard header.lowercased().hasPrefix("digest ") else { throw SIPKitError.authentication("Only Digest authentication is supported") }
        let fields = try Self.parameters(String(header.dropFirst(7)))
        guard let realm = fields["realm"], let nonce = fields["nonce"], !nonce.isEmpty else {
            throw SIPKitError.authentication("Missing realm or nonce")
        }
        self.realm = realm; self.nonce = nonce; algorithm = fields["algorithm"] ?? "MD5"
        qop = (fields["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        opaque = fields["opaque"]; stale = fields["stale"]?.lowercased() == "true"
    }

    public func authorization(username: String, password: String, method: String, uri: SIPURI,
                              nonceCount: UInt32 = 1, cnonce: String = UUID().uuidString) throws -> String {
        let normalized = algorithm.uppercased()
        guard ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains(normalized), nonceCount > 0 else {
            throw SIPKitError.authentication("Unsupported Digest algorithm")
        }
        guard qop.isEmpty || qop.contains("auth") else { throw SIPKitError.authentication("Digest qop=auth is required") }
        func hash(_ value: String) throws -> String {
            let data = Data(value.utf8)
            #if os(Android)
            let sha = normalized.hasPrefix("SHA-256")
            var bytes = [UInt8](repeating: 0, count: sha ? 32 : 16)
            guard data.withUnsafeBytes({ sk_digest(sha ? 1 : 0, $0.baseAddress, Int32($0.count), &bytes) }) == 1 else {
                throw SIPKitError.authentication("Digest provider unavailable")
            }
            #else
            let bytes = normalized.hasPrefix("SHA-256") ? Array(SHA256.hash(data: data)) : Array(Insecure.MD5.hash(data: data))
            #endif
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let nc = String(format: "%08x", nonceCount)
        var a1 = try hash("\(username):\(realm):\(password)")
        if normalized.hasSuffix("-SESS") { a1 = try hash("\(a1):\(nonce):\(cnonce)") }
        let a2 = try hash("\(method):\(uri)")
        let response = try qop.isEmpty ? hash("\(a1):\(nonce):\(a2)") : hash("\(a1):\(nonce):\(nc):\(cnonce):auth:\(a2)")
        func quoted(_ value: String) throws -> String {
            guard !SIPMessage.containsLineBreakOrNull(value) else {
                throw SIPKitError.authentication("Invalid Digest value")
            }
            return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var values = ["username=\(try quoted(username))", "realm=\(try quoted(realm))", "nonce=\(try quoted(nonce))",
                      "uri=\(try quoted(uri.rawValue))", "response=\(try quoted(response))", "algorithm=\(algorithm)"]
        if !qop.isEmpty { values += ["qop=auth", "nc=\(nc)", "cnonce=\(try quoted(cnonce))"] }
        else if normalized.hasSuffix("-SESS") { values.append("cnonce=\(try quoted(cnonce))") }
        if let opaque { values.append("opaque=\(try quoted(opaque))") }
        return "Digest " + values.joined(separator: ", ")
    }

    static func parameters(_ text: String) throws -> [String: String] {
        var fields: [String] = [], current = "", quoted = false, escaped = false
        for char in text {
            if escaped { current.append(char); escaped = false; continue }
            if char == "\\" && quoted { current.append(char); escaped = true; continue }
            if char == "\"" { quoted.toggle(); current.append(char) }
            else if char == "," && !quoted { fields.append(current); current = "" }
            else { current.append(char) }
        }
        guard !quoted, !escaped else { throw SIPKitError.authentication("Unterminated Digest parameter") }
        fields.append(current)
        var result: [String: String] = [:]
        // RFC 7235 list syntax requires ignoring empty elements, such as a trailing comma.
        for field in fields where !field.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw SIPKitError.authentication("Invalid Digest parameter") }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if value.first == "\"" {
                guard value.last == "\"", value.count >= 2 else { throw SIPKitError.authentication("Invalid quoted value") }
                value = String(value.dropFirst().dropLast())
                var decoded = "", escape = false
                for c in value {
                    if escape { decoded.append(c); escape = false }
                    else if c == "\\" { escape = true }
                    else { decoded.append(c) }
                }
                guard !escape else { throw SIPKitError.authentication("Invalid quoted escape") }
                value = decoded
            }
            guard result[key] == nil else { throw SIPKitError.authentication("Duplicate Digest parameter") }
            result[key] = value
        }
        return result
    }
}

import Foundation

/// A negotiated RFC 4028 session timer. Refresher roles are relative to each transaction.
struct SessionTimer: Equatable, Sendable {
    static let minimum: UInt32 = 90
    static let preferred: UInt32 = 1800
    static let methods: Set<String> = ["INVITE", "UPDATE"]

    enum NegotiationError: Error {
        case intervalTooSmall(UInt32)
    }

    let interval: UInt32
    let localRefreshes: Bool

    static func accepting(_ request: SIPMessage) throws -> Self? {
        let required = hasTimer(in: "Require", message: request)
        let peerSupports = required || hasTimer(in: "Supported", message: request)
        let offered = try sessionExpires(request)
        guard offered != nil || required else { return nil }
        let minimum = max(Self.minimum, try minSE(request) ?? Self.minimum)
        if let offered, offered.interval < minimum {
            throw NegotiationError.intervalTooSmall(minimum)
        }
        return Self(interval: offered?.interval ?? max(preferred, minimum),
                    localRefreshes: !peerSupports || offered?.refresher != "uac")
    }

    static func confirmed(by response: SIPMessage) throws -> Self? {
        guard let value = try sessionExpires(response) else { return nil }
        guard value.interval >= minimum else {
            throw SIPKitError.invalidMessage("Invalid Session-Expires in SIP response")
        }
        return Self(interval: value.interval, localRefreshes: value.refresher != "uas")
    }

    func responseHeaders(to request: SIPMessage) -> [SIPHeader] {
        var headers = [SIPHeader("Session-Expires", "\(interval);refresher=\(localRefreshes ? "uas" : "uac")")]
        if !localRefreshes || Self.hasTimer(in: "Require", message: request) {
            headers.append(.init("Require", "timer"))
        }
        return headers
    }

    /// Seconds until an unrefreshed session ends. The side that does not refresh sends
    /// BYE slightly early, by min(32, interval / 3) seconds (RFC 4028 section 10).
    var expirySeconds: UInt32 { localRefreshes ? interval : interval - min(32, interval / 3) }

    var requestValue: String { "\(interval);refresher=\(localRefreshes ? "uac" : "uas")" }

    static func retryMinimum(in response: SIPMessage, request: SIPMessage) throws -> UInt32? {
        guard response.status == 422, let method = request.method, methods.contains(method),
              let minimum = try minSE(response), minimum >= Self.minimum,
              minimum > (try minSE(request) ?? 0),
              minimum > (try sessionExpires(request)?.interval ?? 0) else { return nil }
        return minimum
    }

    static func allowsUpdate(_ message: SIPMessage) -> Bool {
        message.values(for: "Allow").flatMap(SIPClient.headerList).contains("UPDATE")
    }

    static func applyMinimum(_ minimum: UInt32, to request: inout SIPMessage) {
        let refresher = request["Session-Expires"].flatMap { SIPClient.parameter("refresher", in: $0) }
        request["Min-SE"] = String(minimum)
        request["Session-Expires"] = String(minimum) + (refresher.map { ";refresher=\($0)" } ?? "")
    }

    private static func minSE(_ message: SIPMessage) throws -> UInt32? {
        try intervalHeader("Min-SE", message: message)?.interval
    }

    private static func sessionExpires(_ message: SIPMessage) throws -> (interval: UInt32, refresher: String?)? {
        guard let value = try intervalHeader("Session-Expires", message: message) else { return nil }
        let refresher = SIPClient.parameter("refresher", in: value.rawValue)?.lowercased()
        guard refresher == nil || refresher == "uac" || refresher == "uas" else {
            throw SIPKitError.invalidMessage("Invalid Session-Expires refresher role")
        }
        return (value.interval, refresher)
    }

    private static func intervalHeader(_ name: String, message: SIPMessage) throws -> (interval: UInt32, rawValue: String)? {
        let values = message.values(for: name)
        guard let value = values.first else { return nil }
        let number = value.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
        guard values.count == 1, number.utf8.allSatisfy({ (48...57).contains($0) }),
              let interval = UInt32(number) else {
            throw SIPKitError.invalidMessage("Invalid \(name) header")
        }
        return (interval, value)
    }

    private static func hasTimer(in header: String, message: SIPMessage) -> Bool {
        message.values(for: header).flatMap(SIPClient.headerList).contains { $0.lowercased() == "timer" }
    }
}

import Foundation

public enum MediaDirection: String, Sendable, CaseIterable {
    case sendrecv, sendonly, recvonly, inactive
    public var answerDirection: Self {
        switch self { case .sendrecv: .sendrecv; case .sendonly: .recvonly; case .recvonly: .sendonly; case .inactive: .inactive }
    }
}

public struct SDPMedia: Equatable, Sendable {
    public var kind: String
    public var port: UInt16
    public var transport: String
    public var formats: [String]
    public var connectionAddress: String?
    public var attributes: [String]
    public init(kind: String, port: UInt16, transport: String = "RTP/AVP", formats: [String],
                connectionAddress: String? = nil, attributes: [String] = []) {
        self.kind = kind; self.port = port; self.transport = transport; self.formats = formats
        self.connectionAddress = connectionAddress; self.attributes = attributes
    }
    public func values(_ name: String) -> [String] {
        attributes.compactMap { value in
            if value == name { return "" }
            return value.hasPrefix(name + ":") ? String(value.dropFirst(name.count + 1)) : nil
        }
    }
    public var direction: MediaDirection? { attributes.compactMap(MediaDirection.init(rawValue:)).last }
}

public struct SessionDescription: Equatable, Sendable {
    public var sessionID: UInt64
    public var version: UInt64
    public var address: String
    public var attributes: [String]
    public var media: [SDPMedia]
    public init(sessionID: UInt64 = UInt64.random(in: 1...UInt64(Int64.max)), version: UInt64 = 1,
                address: String, attributes: [String] = [], media: [SDPMedia]) {
        self.sessionID = sessionID; self.version = version; self.address = address
        self.attributes = attributes; self.media = media
    }
    public init(data: Data) throws {
        guard data.count <= 65_536, let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw SIPKitError.invalidSDP("Invalid encoding or size")
        }
        var sessionID: UInt64?, version: UInt64?, address: String?, originAddress: String?
        var attributes: [String] = [], media: [SDPMedia] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
        guard lines.first == "v=0", lines.contains(where: { $0.hasPrefix("s=") }),
              lines.contains(where: { $0.hasPrefix("t=") }) else { throw SIPKitError.invalidSDP("Missing session fields") }
        for line in lines {
            guard line.count >= 2, line[line.index(after: line.startIndex)] == "=" else { throw SIPKitError.invalidSDP("Invalid field") }
            let value = String(line.dropFirst(2))
            switch line.prefix(2) {
            case "o=":
                let fields = value.split(separator: " ")
                guard fields.count == 6, let id = UInt64(fields[1]), let ver = UInt64(fields[2]), fields[3] == "IN",
                      ["IP4", "IP6"].contains(fields[4]) else { throw SIPKitError.invalidSDP("Invalid origin") }
                sessionID = id; version = ver; originAddress = String(fields[5])
            case "c=":
                let fields = value.split(separator: " ")
                guard fields.count == 3, fields[0] == "IN", ["IP4", "IP6"].contains(fields[1]),
                      !fields[2].contains("/") else { throw SIPKitError.invalidSDP("Only unicast IP media is supported") }
                if media.isEmpty {
                    guard address == nil else { throw SIPKitError.invalidSDP("Multiple session connections") }
                    address = String(fields[2])
                } else {
                    guard media[media.count - 1].connectionAddress == nil else {
                        throw SIPKitError.invalidSDP("Multiple connections for a unicast stream")
                    }
                    media[media.count - 1].connectionAddress = String(fields[2])
                }
            case "m=":
                let fields = value.split(separator: " ")
                guard fields.count >= 4, let port = UInt16(fields[1]), media.count < 16 else { throw SIPKitError.invalidSDP("Invalid media line") }
                media.append(SDPMedia(kind: String(fields[0]), port: port, transport: String(fields[2]), formats: fields.dropFirst(3).map(String.init)))
            case "a=":
                if media.isEmpty { attributes.append(value) } else { media[media.count - 1].attributes.append(value) }
            default: break
            }
        }
        guard let sessionID, let version, let connection = address ?? originAddress, !media.isEmpty else {
            throw SIPKitError.invalidSDP("Missing origin or media")
        }
        // The origin identifies the author of the SDP. Only c= specifies a media destination.
        guard address != nil || media.allSatisfy({ $0.port == 0 || $0.connectionAddress != nil }) else {
            throw SIPKitError.invalidSDP("Missing media connection")
        }
        self.init(sessionID: sessionID, version: version, address: connection, attributes: attributes, media: media)
    }

    public func encoded() throws -> Data {
        func valid(_ field: String) -> Bool { !field.isEmpty && !SIPMessage.containsLineBreakOrNull(field) }
        guard valid(address), !address.contains(" "), !media.isEmpty else { throw SIPKitError.invalidSDP("Invalid connection") }
        let family = address.contains(":") ? "IP6" : "IP4"
        var lines = ["v=0", "o=- \(sessionID) \(version) IN \(family) \(address)", "s=SIPKit", "c=IN \(family) \(address)", "t=0 0"]
        for attribute in attributes { guard valid(attribute) else { throw SIPKitError.invalidSDP("Invalid attribute") }; lines.append("a=" + attribute) }
        for item in media {
            guard valid(item.kind), valid(item.transport), !item.formats.isEmpty,
                  item.formats.allSatisfy({ valid($0) && !$0.contains(" ") }) else { throw SIPKitError.invalidSDP("Invalid media") }
            lines.append("m=\(item.kind) \(item.port) \(item.transport) \(item.formats.joined(separator: " "))")
            if let address = item.connectionAddress {
                guard valid(address), !address.contains(" ") else { throw SIPKitError.invalidSDP("Invalid media address") }
                lines.append("c=IN \(address.contains(":") ? "IP6" : "IP4") \(address)")
            }
            for attribute in item.attributes { guard valid(attribute) else { throw SIPKitError.invalidSDP("Invalid attribute") }; lines.append("a=" + attribute) }
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }
    public func withDirection(_ direction: MediaDirection) -> Self {
        var copy = self; copy.version &+= 1
        copy.attributes.removeAll { MediaDirection(rawValue: $0) != nil }
        for index in copy.media.indices where copy.media[index].kind == "audio" && copy.media[index].port != 0 {
            copy.media[index].attributes.removeAll { MediaDirection(rawValue: $0) != nil }
            copy.media[index].attributes.append(direction.rawValue)
        }
        return copy
    }
}

/// Audio formats supported by the media engine, in the default preference order.
public enum AudioCodec: String, CaseIterable, Sendable, Hashable, Codable {
    case opus, pcmu, pcma
    public static let preferred: [Self] = [.opus, .pcmu, .pcma]
    public var rtpName: String { switch self { case .opus: "opus"; case .pcmu: "PCMU"; case .pcma: "PCMA" } }
    public var clockRate: UInt32 { self == .opus ? 48_000 : 8_000 }
    public var payloadType: UInt8 { switch self { case .opus: 111; case .pcmu: 0; case .pcma: 8 } }
    public var rtpMapping: String { self == .opus ? "opus/48000/2" : "\(rtpName)/8000" }
}

public struct AudioMediaParameters: Equatable, Sendable {
    public let codec: AudioCodec
    public let mediaIndex: Int
    public let address: String
    public let port: UInt16
    public let rtcpAddress: String
    public let rtcpPort: UInt16
    public let payloadType: UInt8
    public let telephoneEventPayloadType: UInt8?
    public let telephoneEventClock: UInt32
    public let telephoneEventCodes: Set<UInt8>
    public let direction: MediaDirection
    public let maximumAverageBitrate: Int?
    public let inBandFEC: Bool
}
public typealias OpusMediaParameters = AudioMediaParameters

/// SDP negotiation for Opus and the G.711 PCMU/PCMA RTP audio formats.
public enum AudioSDP {
    public static func offer(address: String, port: UInt16, codecs: [AudioCodec] = AudioCodec.preferred,
                             opusPayloadType: UInt8 = 111, telephoneEventPayloadType: UInt8 = 101) throws -> SessionDescription {
        guard !codecs.isEmpty, Set(codecs).count == codecs.count,
              (96...127).contains(opusPayloadType), (96...127).contains(telephoneEventPayloadType),
              opusPayloadType != telephoneEventPayloadType, port > 0, port < 65535 else {
            throw SIPKitError.invalidSDP("Invalid local RTP parameters")
        }
        let clock = codecs[0].clockRate
        var formats: [String] = [], attributes: [String] = []
        for codec in codecs {
            let payload = codec == .opus ? opusPayloadType : codec.payloadType
            formats.append(String(payload)); attributes.append("rtpmap:\(payload) \(codec.rtpMapping)")
            if codec == .opus { attributes.append("fmtp:\(payload) minptime=10;useinbandfec=1;stereo=0;sprop-stereo=0") }
        }
        formats.append(String(telephoneEventPayloadType))
        attributes += ["rtpmap:\(telephoneEventPayloadType) telephone-event/\(clock)", "fmtp:\(telephoneEventPayloadType) 0-15"]
        if codecs.contains(where: { $0.clockRate != clock }),
           let alternate = (UInt8(96)...127).reversed().first(where: { !formats.contains(String($0)) }) {
            formats.append(String(alternate))
            attributes += ["rtpmap:\(alternate) telephone-event/8000", "fmtp:\(alternate) 0-15"]
            if clock == 8_000 { attributes[attributes.count - 2] = "rtpmap:\(alternate) telephone-event/48000" }
        }
        attributes += ["ptime:20", "maxptime:20", "rtcp:\(UInt32(port) + 1)", "sendrecv"]
        return SessionDescription(address: address, media: [.init(kind: "audio", port: port, formats: formats, attributes: attributes)])
    }

    public static func parameters(in description: SessionDescription,
                                  codecs: [AudioCodec] = AudioCodec.preferred) throws -> AudioMediaParameters {
        for (index, item) in description.media.enumerated() where item.kind == "audio" && item.port != 0 {
            guard item.transport == "RTP/AVP" else { throw SIPKitError.invalidSDP("Media transport \(item.transport) is not implemented") }
            let allAttributes = item.attributes + description.attributes
            guard !allAttributes.contains(where: { $0.hasPrefix("crypto:") || $0.hasPrefix("fingerprint:") }) else {
                throw SIPKitError.invalidSDP("Encrypted RTP is not implemented")
            }
            guard !allAttributes.contains(where: { $0.hasPrefix("ice-ufrag:") || $0.hasPrefix("candidate:") }) else {
                throw SIPKitError.invalidSDP("ICE is not implemented")
            }
            guard !allAttributes.contains("rtcp-mux-only") else { throw SIPKitError.invalidSDP("Separate RTP and RTCP ports are required") }
            if let maximum = item.values("maxptime").first.flatMap(Double.init), maximum < 20 {
                throw SIPKitError.invalidSDP("This engine sends 20 ms audio packets")
            }
            var mappings: [UInt8: String] = [:]
            for mapping in item.values("rtpmap") {
                let parts = mapping.split(whereSeparator: \.isWhitespace)
                guard parts.count == 2, let payload = UInt8(parts[0]), payload <= 127,
                      item.formats.contains(String(payload)) else { continue }
                let encoding = parts[1].lowercased()
                if payload == 0, !["pcmu/8000", "pcmu/8000/1"].contains(encoding) { throw SIPKitError.invalidSDP("Invalid static PCMU mapping") }
                if payload == 8, !["pcma/8000", "pcma/8000/1"].contains(encoding) { throw SIPKitError.invalidSDP("Invalid static PCMA mapping") }
                guard mappings[payload] == nil || mappings[payload] == encoding else { throw SIPKitError.invalidSDP("Conflicting RTP mappings") }
                mappings[payload] = encoding
            }
            // RFC 3551 assigns static G.711 mappings even when rtpmap is omitted.
            if item.formats.contains("0"), mappings[0] == nil { mappings[0] = "pcmu/8000" }
            if item.formats.contains("8"), mappings[8] == nil { mappings[8] = "pcma/8000" }
            var selected: (AudioCodec, UInt8)?
            for codec in codecs {
                if let payload = item.formats.compactMap(UInt8.init).first(where: {
                    guard (96...127).contains($0) || (codec != .opus && $0 == codec.payloadType) else { return false }
                    let mapping = mappings[$0]
                    return mapping == codec.rtpMapping.lowercased() || (codec != .opus && mapping == codec.rtpMapping.lowercased() + "/1")
                }) { selected = (codec, payload); break }
            }
            guard let (codec, payload) = selected else { continue }
            let eventMappings = item.formats.compactMap(UInt8.init).compactMap { event -> (UInt8, UInt32)? in
                guard (96...127).contains(event), let mapping = mappings[event] else { return nil }
                let parts = mapping.split(separator: "/")
                guard parts.count >= 2, parts[0] == "telephone-event", let clock = UInt32(parts[1]),
                      [8_000, 48_000].contains(clock) else { return nil }
                return (event, clock)
            }
            let preferredEvents = eventMappings.filter { $0.1 == codec.clockRate }
                + eventMappings.filter { $0.1 != codec.clockRate }
            let supportedEvents: Set<UInt8> = Set(0...15)
            var event: (UInt8, UInt32, Set<UInt8>)?
            for mapping in preferredEvents {
                let codes = try telephoneEvents(for: mapping.0, in: item)
                if event == nil { event = (mapping.0, mapping.1, codes) }
                if !codes.isDisjoint(with: supportedEvents) {
                    event = (mapping.0, mapping.1, codes)
                    break
                }
            }
            var settings: [String: String] = [:]
            for fmtp in item.values("fmtp") where codec == .opus {
                let fields = fmtp.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard fields.count == 2, fields[0] == Substring(String(payload)) else { continue }
                for value in fields[1].split(separator: ";") {
                    let parts = value.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    settings[key] = parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
            let bitrate = settings["maxaveragebitrate"].flatMap(Int.init)
            if let bitrate, !(6_000...510_000).contains(bitrate) { throw SIPKitError.invalidSDP("Invalid Opus maximum bitrate") }
            let address = item.connectionAddress ?? description.address
            var rtcpAddress = address
            let rtcpPort: UInt16
            if let attribute = item.values("rtcp").first {
                let fields = attribute.split(whereSeparator: \.isWhitespace)
                guard let first = fields.first, let port = UInt16(first), port > 0 else {
                    throw SIPKitError.invalidSDP("Invalid explicit RTCP port")
                }
                if fields.count != 1 {
                    guard fields.count == 4, fields[1] == "IN", ["IP4", "IP6"].contains(fields[2]) else {
                        throw SIPKitError.invalidSDP("Invalid RTCP address")
                    }
                    rtcpAddress = String(fields[3])
                }
                rtcpPort = port
            } else {
                guard item.port < UInt16.max else { throw SIPKitError.invalidSDP("No adjacent RTCP port") }
                rtcpPort = item.port + 1
            }
            let sessionDirections = Set(description.attributes.compactMap(MediaDirection.init(rawValue:)))
            let mediaDirections = Set(item.attributes.compactMap(MediaDirection.init(rawValue:)))
            guard sessionDirections.count <= 1, mediaDirections.count <= 1 else {
                throw SIPKitError.invalidSDP("Conflicting media directions")
            }
            let direction = ["0.0.0.0", "::"].contains(address) ? MediaDirection.inactive
                : mediaDirections.first ?? sessionDirections.first ?? .sendrecv
            return .init(codec: codec, mediaIndex: index, address: address, port: item.port, rtcpAddress: rtcpAddress, rtcpPort: rtcpPort,
                         payloadType: payload, telephoneEventPayloadType: event?.0, telephoneEventClock: event?.1 ?? codec.clockRate,
                         telephoneEventCodes: event?.2 ?? [], direction: direction, maximumAverageBitrate: bitrate,
                         inBandFEC: settings["useinbandfec"] == "1")
        }
        throw SIPKitError.noCompatibleCodec
    }

    public static func answer(to offer: SessionDescription, address: String, port: UInt16,
                              sessionID: UInt64 = UInt64.random(in: 1...UInt64(Int64.max)), version: UInt64 = 1,
                              codecs: [AudioCodec] = AudioCodec.preferred) throws -> SessionDescription {
        let selected = try parameters(in: offer, codecs: codecs)
        guard port > 0, port < 65535 else { throw SIPKitError.invalidSDP("Invalid local RTP port") }
        var formats = [String(selected.payloadType)]
        var attributes = ["rtpmap:\(selected.payloadType) \(selected.codec.rtpMapping)"]
        if selected.codec == .opus { attributes.append("fmtp:\(selected.payloadType) minptime=10;useinbandfec=1;stereo=0;sprop-stereo=0") }
        let supportedEvents = selected.telephoneEventCodes.intersection(Set(0...15))
        if let event = selected.telephoneEventPayloadType, !supportedEvents.isEmpty {
            formats.append(String(event))
            attributes += ["rtpmap:\(event) telephone-event/\(selected.telephoneEventClock)",
                           "fmtp:\(event) \(formatTelephoneEvents(supportedEvents))"]
        }
        attributes += ["ptime:20", "maxptime:20", "rtcp:\(UInt32(port) + 1)", selected.direction.answerDirection.rawValue]
        let media = offer.media.enumerated().map { index, offered in
            index == selected.mediaIndex ? SDPMedia(kind: "audio", port: port, formats: formats, attributes: attributes)
                : SDPMedia(kind: offered.kind, port: 0, transport: offered.transport, formats: offered.formats)
        }
        return SessionDescription(sessionID: sessionID, version: version, address: address, media: media)
    }

    public static func validateAnswer(_ answer: SessionDescription, to offer: SessionDescription,
                                      codecs: [AudioCodec] = AudioCodec.preferred) throws -> AudioMediaParameters {
        guard answer.media.count == offer.media.count else { throw SIPKitError.invalidSDP("Answer changed the media count") }
        for (accepted, offered) in zip(answer.media, offer.media) {
            guard accepted.kind == offered.kind, accepted.transport == offered.transport,
                  (accepted.port == 0 || offered.port != 0),
                  accepted.formats.allSatisfy({ offered.formats.contains($0) }) else { throw SIPKitError.invalidSDP("Answer changed the offered media") }
        }
        let accepted = try parameters(in: answer, codecs: codecs)
        guard answer.media.filter({ $0.port != 0 }).count == 1 else {
            throw SIPKitError.invalidSDP("Only one negotiated audio stream is supported")
        }
        let selectedOffer = mediaDescription(offer, selecting: accepted)
        let offered = try parameters(in: selectedOffer, codecs: [accepted.codec])
        guard accepted.mediaIndex == offered.mediaIndex, accepted.payloadType == offered.payloadType else {
            throw SIPKitError.invalidSDP("Answer changed the codec mapping")
        }
        if let event = accepted.telephoneEventPayloadType {
            guard offered.telephoneEventPayloadType == event,
                  offered.telephoneEventClock == accepted.telephoneEventClock else {
                throw SIPKitError.invalidSDP("Answer changed the telephone-event mapping")
            }
        }
        let compatible: Bool
        switch offered.direction {
        case .sendrecv: compatible = true
        case .sendonly: compatible = [.recvonly, .inactive].contains(accepted.direction)
        case .recvonly: compatible = [.sendonly, .inactive].contains(accepted.direction)
        case .inactive: compatible = accepted.direction == .inactive
        }
        guard compatible else { throw SIPKitError.invalidSDP("Incompatible answer direction") }
        return accepted
    }
    private static func telephoneEvents(for payload: UInt8, in media: SDPMedia) throws -> Set<UInt8> {
        let values = media.values("fmtp").compactMap { value -> String? in
            let fields = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.first == Substring(String(payload)) else { return nil }
            return fields.count == 2 ? String(fields[1]) : ""
        }
        guard values.count <= 1 else { throw SIPKitError.invalidSDP("Duplicate telephone-event parameters") }
        guard let value = values.first else { return Set(0...15) }
        let items = value.split(separator: ",", omittingEmptySubsequences: false)
        var result: Set<UInt8> = []
        for item in items {
            let parts = item.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count),
                  let first = UInt8(parts[0].trimmingCharacters(in: .whitespaces)),
                  let last = UInt8(parts.last!.trimmingCharacters(in: .whitespaces)), first <= last else {
                throw SIPKitError.invalidSDP("Invalid telephone-event range")
            }
            result.formUnion(first...last)
        }
        return result
    }
    private static func formatTelephoneEvents(_ events: Set<UInt8>) -> String {
        let sorted = events.sorted()
        var ranges: [String] = []
        var start = sorted[0], previous = sorted[0]
        for event in sorted.dropFirst() {
            if Int(event) != Int(previous) + 1 {
                ranges.append(start == previous ? String(start) : "\(start)-\(previous)")
                start = event
            }
            previous = event
        }
        ranges.append(start == previous ? String(start) : "\(start)-\(previous)")
        return ranges.joined(separator: ",")
    }
    // Both consumers and validation need the selected m-line and payloads at the peer's endpoints.
    static func mediaDescription(_ description: SessionDescription, selecting accepted: AudioMediaParameters,
                                 direction: MediaDirection? = nil) -> SessionDescription {
        var result = description
        for index in result.media.indices where index != accepted.mediaIndex { result.media[index].port = 0 }
        let index = accepted.mediaIndex
        var formats = [String(accepted.payloadType)]
        if let event = accepted.telephoneEventPayloadType { formats.append(String(event)) }
        result.media[index].formats = formats
        result.media[index].attributes.removeAll { attribute in
            guard let colon = attribute.firstIndex(of: ":"),
                  ["rtpmap", "fmtp", "rtcp-fb"].contains(attribute[..<colon]),
                  let payload = attribute[attribute.index(after: colon)...].split(whereSeparator: \.isWhitespace).first,
                  payload != "*" else { return false }
            return !formats.contains(String(payload))
        }
        if let direction {
            result.media[index].attributes.removeAll { MediaDirection(rawValue: $0) != nil }
            result.media[index].attributes.append(direction.rawValue)
        }
        return result
    }

}

/// Convenience API for callers that explicitly require Opus only.
public enum OpusSDP {
    public static func offer(address: String, port: UInt16, payloadType: UInt8 = 111,
                             telephoneEventPayloadType: UInt8 = 101) throws -> SessionDescription {
        try AudioSDP.offer(address: address, port: port, codecs: [.opus], opusPayloadType: payloadType,
                           telephoneEventPayloadType: telephoneEventPayloadType)
    }
    public static func parameters(in description: SessionDescription) throws -> OpusMediaParameters {
        try AudioSDP.parameters(in: description, codecs: [.opus])
    }
    public static func answer(to offer: SessionDescription, address: String, port: UInt16,
                              sessionID: UInt64 = UInt64.random(in: 1...UInt64(Int64.max)), version: UInt64 = 1) throws -> SessionDescription {
        try AudioSDP.answer(to: offer, address: address, port: port, sessionID: sessionID, version: version, codecs: [.opus])
    }
    public static func validateAnswer(_ answer: SessionDescription, to offer: SessionDescription) throws -> OpusMediaParameters {
        try AudioSDP.validateAnswer(answer, to: offer, codecs: [.opus])
    }
}

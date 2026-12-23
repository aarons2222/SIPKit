import Foundation
import Testing
@testable import SIPKit

@Test func uriHandlesIPv6AndParameters() throws {
    let uri = try SIPURI("sips:100@[2001:db8::1]:5061;transport=tls")
    #expect(uri.host == "2001:db8::1"); #expect(uri.port == 5061); #expect(uri.user == "100"); #expect(uri.isSecure)
}
@Test(arguments: ["", "sip:", "sip:?x", "sip:;transport=tls", "http://host", "sip:user@", "sip:host:0", "sip:host:70000", "sip:host\r\nInjected:x", "sip:[::1"])
func rejectsInvalidURI(_ value: String) { #expect(throws: SIPKitError.self) { try SIPURI(value) } }

@Test func streamHandlesFragmentationCoalescingAndUTF8Body() throws {
    var message = SIPMessage(.request(method: "MESSAGE", uri: try SIPURI("sip:100@example.com")), headers: [.init("From", "<sip:200@example.com>")])
    message.body = Data("héllo 📞".utf8)
    let encoded = try message.encoded(); var decoder = SIPStreamDecoder(); var results: [SIPMessage] = []
    for byte in encoded { results += try decoder.append(Data([byte])) }
    #expect(results.count == 1); #expect(results[0].body == message.body)
    results = try decoder.append(Data([13, 10, 13, 10]) + encoded + encoded)
    #expect(results.count == 2)
}
@Test func streamRejectsDuplicateLengthAndHeaderInjection() throws {
    var decoder = SIPStreamDecoder()
    #expect(throws: SIPKitError.self) { try decoder.append(Data("SIP/2.0 200 OK\r\nContent-Length: 0\r\nl: 1\r\n\r\n".utf8)) }
    let message = SIPMessage(.response(status: 200, reason: "OK"), headers: [.init("From", "a\r\nX: b")])
    #expect(throws: SIPKitError.self) { try message.encoded() }
}
@Test func compactHeadersAndFoldingAreParsed() throws {
    var decoder = SIPStreamDecoder()
    let messages = try decoder.append(Data("SIP/2.0 200 OK\r\ni: abc\r\nf: Alice\r\n <sip:a@example.com>\r\nl: 0\r\n\r\n".utf8))
    #expect(messages[0]["Call-ID"] == "abc"); #expect(messages[0]["From"] == "Alice <sip:a@example.com>")
}
@Test func oversizedHeaderIsBounded() {
    var decoder = SIPStreamDecoder()
    #expect(throws: SIPKitError.self) { try decoder.append(Data(repeating: 65, count: 65_537)) }
}
@Test(arguments: [("MD5", "a0604f6e7705ede15c8db4e17bc82f36"),
                  ("SHA-256", "746648944e0a4aa7faa4dc58e79f76f4a1327f111ffb5ebe044a2a6b5a2ebcd3")])
func digestMatchesIndependentVectors(_ algorithm: String, _ expected: String) throws {
    let challenge = try DigestChallenge("Digest realm=\"biloxi.com\", qop=\"auth,auth-int\", nonce=\"abc123\", algorithm=\(algorithm)")
    let authorization = try challenge.authorization(username: "bob", password: "secret", method: "REGISTER", uri: SIPURI("sip:biloxi.com"), cnonce: "clientnonce")
    #expect(authorization.contains("qop=auth")); #expect(authorization.contains("nc=00000001"))
    #expect(authorization.contains("response=\"\(expected)\""))
}
@Test func digestRejectsUnsupportedQopAndParsesQuotedCommas() throws {
    let challenge = try DigestChallenge("Digest realm=\"a,b\",nonce=\"n\",qop=\"auth-int\"")
    #expect(challenge.realm == "a,b")
    #expect(throws: SIPKitError.self) { try challenge.authorization(username: "u", password: "p", method: "REGISTER", uri: SIPURI("sip:example.com")) }
}
@Test func digestIgnoresEmptyListElements() throws {
    let challenge = try DigestChallenge("Digest realm=\"r\", , nonce=\"n\", qop=\"auth, \",")
    #expect(challenge.realm == "r" && challenge.nonce == "n" && challenge.qop == ["auth"])
}
@Test func opusOfferIsValidForMonoAndRoundTrips() throws {
    let offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
    let encoded = try offer.encoded(); let parsed = try SessionDescription(data: encoded)
    #expect(parsed == offer)
    #expect(String(decoding: encoded, as: UTF8.self).contains("opus/48000/2"))
    let parameters = try OpusSDP.parameters(in: parsed)
    #expect(parameters.payloadType == 111); #expect(parameters.inBandFEC)
}
@Test func opusAnswerKeepsPayloadNumbersRejectsVideoAndReversesHold() throws {
    var offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000, payloadType: 109)
    offer = offer.withDirection(.sendonly)
    offer.media.insert(SDPMedia(kind: "video", port: 40002, formats: ["96"], attributes: ["rtpmap:96 H264/90000"]), at: 0)
    let answer = try OpusSDP.answer(to: offer, address: "192.0.2.20", port: 41000)
    #expect(answer.media[0].port == 0); #expect(answer.media[1].port == 41000)
    #expect(try OpusSDP.parameters(in: answer).payloadType == 109)
    #expect(try OpusSDP.parameters(in: answer).direction == .recvonly)
}
@Test func secureRTPIsRejectedInsteadOfDowngraded() throws {
    var offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
    offer.media[0].transport = "RTP/SAVP"
    #expect(throws: SIPKitError.self) { try OpusSDP.parameters(in: offer) }
}

@Test func streamAcceptsCoalescedMessagesWithinTheirIndividualSizeLimits() throws {
    var first = SIPMessage(.response(status: 200, reason: "OK"))
    first.body = Data(repeating: 65, count: 175_000)
    var second = first
    second.body = Data(repeating: 66, count: 180_000)
    var decoder = SIPStreamDecoder()
    let combined = try first.encoded() + second.encoded()
    let decoded = try decoder.append(combined)
    #expect(decoded.map(\.body) == [first.body, second.body])
}

@Test func sipTelephoneSubscriberParametersStayWithTheUser() throws {
    let uri = try SIPURI("sip:1234;phone-context=example.org@pbx.example.org:5061;user=phone")
    #expect(uri.user == "1234;phone-context=example.org")
    #expect(uri.host == "pbx.example.org" && uri.port == 5061)
}

@Test func quotedDisplayNameDoesNotChangeTheTargetURI() throws {
    let address = #""Alex \"On Call\" <Support>" <sip:100@example.com>;tag=abc"#
    #expect(try SIPClient.addressURI(address).rawValue == "sip:100@example.com")
    #expect(throws: SIPKitError.self) { try SIPClient.addressURI("Alex <sip:100@example.com") }
}

@Test func opusParametersAllowTabsAndMixedCase() throws {
    var offer = try OpusSDP.offer(address: "192.0.2.10", port: 40000)
    offer.media[0].attributes.removeAll { $0.hasPrefix("fmtp:111") }
    offer.media[0].attributes.append("fmtp:111\tMaxAverageBitrate=12000; UseInBandFEC=1")
    let parameters = try OpusSDP.parameters(in: offer)
    #expect(parameters.maximumAverageBitrate == 12_000 && parameters.inBandFEC)
}

@Test func mediaNeedsAConnectionAddressIndependentOfTheOrigin() throws {
    let base = "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=Test\r\nt=0 0\r\nm=audio 41000 RTP/AVP 0\r\n"
    #expect(throws: SIPKitError.self) { try SessionDescription(data: Data(base.utf8)) }
    let stream = base + "c=IN IP4 192.0.2.12\r\n"
    let parsed = try SessionDescription(data: Data(stream.utf8))
    #expect(try AudioSDP.parameters(in: parsed).address == "192.0.2.12")
    #expect(throws: SIPKitError.self) { try SessionDescription(data: Data((stream + "c=IN IP4 192.0.2.13\r\n").utf8)) }
    let second = stream + "m=audio 41002 RTP/AVP 8\r\n"
    #expect(throws: SIPKitError.self) { try SessionDescription(data: Data(second.utf8)) }
}

@Test func remoteHoldCannotBeOverriddenByAConflictingDirection() throws {
    var offer = try AudioSDP.offer(address: "192.0.2.1", port: 41000)
    offer.media[0].attributes += ["inactive", "sendrecv"]
    #expect(throws: SIPKitError.self) { try AudioSDP.parameters(in: offer) }
    offer = try AudioSDP.offer(address: "192.0.2.1", port: 41000)
    offer.attributes = ["sendonly"]
    #expect(try AudioSDP.parameters(in: offer).direction == .sendrecv)
    offer.attributes.append("recvonly")
    #expect(throws: SIPKitError.self) { try AudioSDP.parameters(in: offer) }
}

@Test func compactAndLongHeaderNamesPreserveOrderingAcrossMutations() {
    var message = SIPMessage(.response(status: 200, reason: "OK"), headers: [
        .init("V", "first"), .init("via", "second"), .init("X-Trace", "original"), .init("x", "300")
    ])
    #expect(message["Via"] == "first")
    #expect(message.values(for: "v") == ["first", "second"])
    #expect(message["SESSION-EXPIRES"] == "300")
    message["VIA"] = "replacement"
    #expect(message.values(for: "V") == ["replacement"])
    message["Session-Expires"] = nil
    #expect(message["x"] == nil && message["x-trace"] == "original")
    message.headers[0].name = "m"
    #expect(message["Contact"] == "original" && message["X-Trace"] == nil)
}

@Test func datagramUsesPacketBoundaryOnlyWhenLengthIsAbsent() throws {
    let start = "SIP/2.0 200 OK\r\n"
    let withoutLength = Data((start + "\r\nhéllo").utf8)
    #expect(try SIPMessage.datagram(withoutLength).body == Data("héllo".utf8))
    let padded = Data((start + "l: 2\r\n\r\nokpadding").utf8)
    #expect(try SIPMessage.datagram(padded).body == Data("ok".utf8))
    for invalid in ["l: 3\r\n\r\nno", "Content-Length: 2\r\nl: 2\r\n\r\nno", "l: -1\r\n\r\n"] {
        #expect(throws: SIPKitError.self) { try SIPMessage.datagram(Data((start + invalid).utf8)) }
    }
    var stream = SIPStreamDecoder()
    #expect(throws: SIPKitError.self) { try stream.append(withoutLength) }
}

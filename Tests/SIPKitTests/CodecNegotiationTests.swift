import Foundation
import Testing
@testable import SIPKit

@Test func codecSelectionIsOneSettingOrAnOrderedPreference() throws {
    var account = try SIPAccount(username: "test", password: "test", domain: "example.com", codec: .pcma)
    #expect(account.codecs == [.pcma])
    account.codec = .opus; #expect(account.codecs == [.opus])
    account.codecs = [.pcmu, .opus]
    let offer = try AudioSDP.offer(address: "127.0.0.1", port: 40000, codecs: account.codecs)
    #expect(offer.media[0].formats.prefix(2) == ["0", "111"])
    #expect(try AudioSDP.parameters(in: offer, codecs: account.codecs).codec == .pcmu)
}
@Test(arguments: AudioCodec.allCases)
func codecOffersAndAnswersPreserveClockAndPayload(_ codec: AudioCodec) throws {
    let offer = try AudioSDP.offer(address: "127.0.0.1", port: 40000)
    let answer = try AudioSDP.answer(to: offer, address: "127.0.0.1", port: 40002, codecs: [codec])
    let negotiated = try AudioSDP.validateAnswer(answer, to: offer)
    #expect(negotiated.codec == codec); #expect(negotiated.payloadType == codec.payloadType)
    #expect(negotiated.telephoneEventClock == codec.clockRate)
}
@Test func G711StaticPayloadNeedsNoRTPMap() throws {
    for codec in [AudioCodec.pcmu, .pcma] {
        let description = SessionDescription(address: "127.0.0.1", media: [.init(kind: "audio", port: 40000, formats: [String(codec.payloadType)])])
        #expect(try AudioSDP.parameters(in: description).codec == codec)
    }
}
@Test func conflictingAndUnsupportedMappingsAreRejected() throws {
    var offer = try AudioSDP.offer(address: "127.0.0.1", port: 40000)
    offer.media[0].attributes.append("rtpmap:111 PCMU/8000")
    #expect(throws: SIPKitError.self) { try AudioSDP.parameters(in: offer) }
    var restricted = try AudioSDP.offer(address: "127.0.0.1", port: 40000, codecs: [.pcmu])
    restricted.media[0].attributes.removeAll { $0.hasPrefix("maxptime:") }
    restricted.media[0].attributes.append("maxptime:10")
    #expect(throws: SIPKitError.self) { try AudioSDP.parameters(in: restricted) }
}

@Test func answerMaySelectALaterMediaLineAndAnAlternateDynamicMapping() throws {
    let stream = SDPMedia(kind: "audio", port: 40000, formats: ["98", "99"],
                          attributes: ["rtpmap:98 PCMA/8000", "rtpmap:99 PCMA/8000"])
    var offer = SessionDescription(address: "192.0.2.1", media: [stream, stream])
    offer.media[1].port = 40002
    var answer = offer
    answer.media[0].port = 0
    answer.media[1].formats = ["99"]
    let accepted = try AudioSDP.validateAnswer(answer, to: offer)
    #expect(accepted.mediaIndex == 1 && accepted.payloadType == 99)
    offer.media[1].port = 0
    #expect(throws: SIPKitError.self) { try AudioSDP.validateAnswer(answer, to: offer) }
}

@Test func explicitRTCPPortAndAddressAreValidated() throws {
    var description = SessionDescription(address: "192.0.2.1", media: [
        SDPMedia(kind: "audio", port: 40000, formats: ["8"], attributes: ["rtcp:41001 IN IP4 192.0.2.2"])
    ])
    let remote = try AudioSDP.parameters(in: description)
    #expect(remote.rtcpAddress == "192.0.2.2" && remote.rtcpPort == 41001)
    for bad in ["rtcp:70000", "rtcp:zero", "rtcp:41001 IN"] {
        description.media[0].attributes = [bad]
        #expect(throws: SIPKitError.self) { try AudioSDP.parameters(in: description) }
    }
}

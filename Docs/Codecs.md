# Codec configuration

## One setting

```swift
let phone = try SIPPhone(username: user, password: secret, domain: host, codec: .opus)
// Use .pcmu or .pcma to require G.711 instead.
```

A single codec setting disables fallback. For an ordered preference list:

```swift
var account = try SIPPhoneAccount(username: user, password: secret, domain: host)
account.codecs = [.opus, .pcmu, .pcma] // Default.
account.codecs = [.pcma, .pcmu]       // G.711 only, prefer A-law.
account.codec = .pcmu                // Equivalent to codecs = [.pcmu].
let phone = SIPPhone(account: account)
```

Set the configuration before constructing the endpoint. Lists must be nonempty and contain no duplicates. SDP offer order follows this list; incoming answers choose the first supported codec allowed by the offer. The peer can select an offered fallback codec for an outbound call. Query `await phone.negotiatedCodec(for: id)` after negotiation; the preferred codec and the negotiated codec can differ.

## Formats

| Codec | Implementation | RTP clock | Channels | Default payload | Send packet |
| --- | --- | --- | --- | --- | --- |
| Opus | Official libopus 1.6.1 | 48 kHz | Mono; SDP uses opus/48000/2 | 111, negotiated | 20 ms, variable bytes |
| PCMU | Swift G.711 mu-law | 8 kHz | Mono | 0; dynamic mappings accepted | 20 ms, 160 bytes |
| PCMA | Swift G.711 A-law | 8 kHz | Mono | 8; dynamic mappings accepted | 20 ms, 160 bytes |

The native audio interface is always 960 Float samples at 48 kHz per 20-ms frame. G.711 uses stateful low-pass filtering before 6:1 decimation and polyphase interpolation on playback. Companding is checked exhaustively against independent reference results. G.711 loss concealment fades repeated audio; Opus uses its codec PLC and available in-band FEC. These mechanisms are not interchangeable quality guarantees.

Opus defaults to 32 kbit/s, complexity 8, FEC enabled, expected loss 5% and DTX disabled. Advanced users pass `OpusConfiguration` to `RTPAudioSession`; these controls do not change G.711's 64-kbit/s payload rate. The session clamps Opus bitrate to the peer's declared maximum. Sending packets shorter than 20 ms is not implemented; an incompatible maxptime is rejected.

Telephone events are negotiated separately. Offers containing different codec clock rates provide 8-kHz and 48-kHz telephone-event mappings. Answers prefer the selected codec's clock. RTP timestamps, jitter progression and RTCP statistics use the negotiated audio clock, while the audio engine retains 48-kHz PCM. A clock-rate change restarts the outgoing RTP source identity.

## Advanced SDP

Use `AudioSDP.offer`, `answer`, `parameters` and `validateAnswer` for custom media integrations. `SIPClient.audioOffer(port:)` and `audioAnswer(id, port:)` automatically apply the account's codec preferences and local connection address. `OpusSDP` and `OpusRTPSession` remain compatibility names for earlier integrations; new general audio integrations should use `AudioSDP` and `RTPAudioSession`.

Codec identifiers and RTP mappings follow [RFC 3551](https://www.rfc-editor.org/rfc/rfc3551.html); Opus RTP signalling follows [RFC 7587](https://www.rfc-editor.org/rfc/rfc7587.html). G.722, G.729, iLBC, AAC and video codecs are not currently supported. Add a codec only with SDP, packetization, timestamp, decode, loss and interoperability tests; an extra enum case alone is insufficient.

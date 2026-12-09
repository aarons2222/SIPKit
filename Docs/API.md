# API reference

## Choose the layer

| Product / import | Responsibility |
| --- | --- |
| SIPKitPhone | High-level endpoint: automatic SDP/media ownership and focused native audio |
| SIPKit | Signalling, accounts, events, URI/message parsing, Digest and SDP |
| SIPKitMedia | RTP/RTCP, jitter buffer, UDP sockets, Opus and G.711 codecs |
| SIPKitAudio | Native audio capture/playback and conversion |
| SIPKitCallKit | Audio lifecycle adapter for an existing CXProviderDelegate |

Add only `SIPKitPhone` for the standard integration. Advanced apps can select the lower products and keep their existing call coordinator. `SIPPhoneAccount`, `SIPPhoneCodec`, `SIPPhoneCall` and `SIPPhoneEvent` are convenient public aliases of the signalling model types.

## SIPPhone

All methods/properties belong to the main actor. Async network operations suspend; they do not synchronously block the main thread.

| API | Behavior |
| --- | --- |
| `init(username:password:domain:port:codec:)` | Simple setup; port 5061, default preferred codecs when codec is omitted |
| `init(account:transportFactory:)` | Advanced configuration; transport factory is primarily for controlled tests |
| `register()` / `unregister()` | Register or remove the binding; unregister rejects live calls |
| `call(_:id:) -> UUID` | Create outbound call; optionally use an existing CallKit UUID |
| `ring(_:)` / `answer(_:)` / `reject(_:status:)` | Incoming progress/accept/decline; default decline is 486 |
| `hangUp(_:)` | CANCEL, rejection or BYE according to dialog state |
| `setHeld(_:callID:)` | Complete after SDP negotiation; rejection throws |
| `focusCall(_:)` | Hold previous, resume target, then move audio; roll back previous on target failure |
| `setMuted(_:callID:)` | Mute outgoing microphone samples for the selected session |
| `sendDTMF(_:callID:)` | Validate and send a complete telephone-event sequence |
| `negotiatedCodec(for:)` | Current selected codec, optional before negotiation/after end |
| `prepareAudio()` | Configure session category/format preferences |
| `audioDidActivate()` / `audioDidDeactivate()` | Forward the application's audio ownership callbacks |
| `setSpeaker(_:)` | Request/release built-in speaker routing |
| `recoverConnection()` | Reopen TLS/registration, recreate RTP pairs and renegotiate recoverable dialogs |
| `disconnect()` | Local teardown, close transport and stop media |
| `events`, `calls`, `focusedCallID` | Event stream and current snapshots |
| `onAudioError` | Main-actor callback for audio setup or media failure |

The call handle is a UUID. `SIPCall.dialogID` is the wire Call-ID. They are different identities and should not be substituted for one another. A new dialog should receive a new UUID. Two live calls per endpoint/account are supported. An in-progress focus or setup operation can reject a conflicting operation with invalidState.

## Account and events

`SIPAccount` / `SIPPhoneAccount` contains SIP identity, registrar, username, connection host/port, `codecs`, registration lifetime, transaction timeout, ringing timeout and User-Agent. Its textual description redacts the password. The endpoint copies configuration at construction. The registration lifetime defaults to 300 seconds, transaction timeout to 32 seconds and post-provisional ringing deadline to 180 seconds.

`SIPEvent` cases are registration, callChanged, remoteMedia and disconnected. Call phases are incoming, dialling, ringing, connecting, active, recovering, ending, ended and failed. End reasons are local, remote, declined, answeredElsewhere, cancelled and failure. Keep terminal event details for history; `calls` includes live dialogs only.

## Advanced signalling

`SIPClient` is an actor. It exposes `connect`, `register(forceRefresh:)`, `unregister`, `disconnect`, `dial`, `incomingOffer`, `ring`, `answer(description:)`, `reject`, `hangUp`, `setHeld`, `reconnect`, `renegotiate`, `localDescription`, `negotiatedCodec`, `audioOffer` and `audioAnswer`. Its single events consumer must start and reconfigure media on remoteMedia, then release it on terminal call events. Unlike SIPPhone, it does not own an audio engine.

`SIPTransport` is a Sendable protocol for a single-use transport with a message stream, connect/send/close operations. The supplied `TLSSIPTransport` uses system-trusted TLS. A custom transport is responsible for its own authentication, framing, bounds and certificate policy; it does not inherit those guarantees merely by conforming to the protocol.

## Media and audio

`RTPAudioSession` is an actor. Allocate it before offering SDP, advertise its `localPort`, start it with negotiated `AudioMediaParameters`, send 960 Float samples per 20-ms frame, and consume one or more bounded `audioFrames()` subscriptions. It supplies mute/hold, single digits and complete DTMF sequences. A stopped session cannot be reused. Call `stop()` to close both RTP and RTCP sockets.

`AudioSDP` constructs offers/answers and validates mappings, directions and compatible media. `AudioCodec` supports opus, pcmu and pcma. `OpusVoiceCodec` and `G711VoiceCodec` provide direct codec access. The Opus configuration controls bitrate, complexity, FEC, expected loss and DTX. G.711's input/output PCM is 48-kHz mono; encoded G.711 payloads use 8-kHz companding.

`NativeCallAudio` is main-actor isolated. Call prepare then start only after the application owns audio activation; stop on deactivation. Its foreign audio callbacks are deliberately nonisolated. `CallKitAudioController` adds focus and activation tracking, without creating a CXProvider.

## Errors

SIPKitError distinguishes configuration/state, transport, timeout, authentication, SDP, unsupported codec and SIP response failures. AudioCodecError covers frame/configuration errors and native codec status; OpusError is a compatibility alias. Handle these at the application boundary and preserve the associated call UUID in diagnostics.

## Codec configuration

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

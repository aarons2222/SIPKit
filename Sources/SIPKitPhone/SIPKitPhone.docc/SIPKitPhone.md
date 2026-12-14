# ``SIPKitPhone``

Make and receive SIP calls with one phone endpoint per account.

## Overview

Create and retain a ``SIPPhone`` on the main actor. Use its convenience initializer for a single codec, or set an ordered preference on ``SIPPhoneAccount`` before creating the endpoint. The first compatible choice is preferred when answering an offer.

```swift
import SIPKitPhone

@MainActor
func makePhone(password: String) throws -> SIPPhone {
    var account = try SIPPhoneAccount(username: "1001", password: password, domain: "pbx.example.com")
    account.codecs = [.opus, .pcma, .pcmu]
    return SIPPhone(account: account)
}
```

Use a single task to observe the endpoint. Start it before registration, retain the task in your coordinator and cancel it when the endpoint is discarded.

```swift
@MainActor
func observe(_ phone: SIPPhone) -> Task<Void, Never> {
    Task {
        for await event in phone.events {
            switch event {
            case .registration(let state): print(state)
            case .callChanged(let call): print(call.id, call.phase)
            case .remoteMedia: break // SIPPhone starts the negotiated media.
            case .disconnected(let reason): print(reason)
            }
        }
    }
}
```

### iOS audio and system calls

Request microphone permission and call `prepareAudio()` before starting or answering. Forward both callbacks from your existing `CXProviderDelegate`. This example assumes the delegate is a main-actor class with a `phone` property. Import `CallKit` and `AVFAudio` in the delegate file.

```swift
nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    Task { @MainActor in
        do { try self.phone.audioDidActivate() }
        catch { self.phone.onAudioError?(error) }
    }
}

nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    Task { @MainActor in self.phone.audioDidDeactivate() }
}
```

For a push-first incoming call, promptly report the push to CallKit and keep its UUID. Map the matching SIP dialog to that UUID once the INVITE arrives. On Answer, call `answer(_:)` with the SIP call ID. Incoming calls move from `.connecting` to `.active` when the peer acknowledges the answer. An unanswered incoming call expires at the earlier of the peer's INVITE expiry and `SIPAccount.inviteRingingTimeout` (180 seconds by default). SIPKit reports the timeout as `.ended` with reason `.cancelled` and status 487. End the matching CallKit call when you receive a terminal event.

Keep one consumer for the event stream and distribute updates to your views from that consumer. If the consumer falls behind far enough to overflow the stream, the endpoint disconnects. After the stream ends, create a new endpoint before registering again.

### macOS audio

On macOS the app controls audio activation. Request microphone access, call `try phone.prepareAudio()` before placing or answering a call, then call `try phone.audioDidActivate()` when you want audio to start. SIPPhone starts capture and playback when the focused call has media. Use `phone.audioDidDeactivate()` to stop audio.

### Call controls and shutdown

Use `setMuted(_:callID:)`, `setHeld(_:callID:)` and `sendDTMF(_:callID:)` for the corresponding CallKit actions. SIPPhone sends overlapping keypad requests in the order it receives them. Await the whole sequence when using PBX transfer codes.

With two calls, `focusCall(_:)` holds the previous call and resumes the chosen one. If SIPPhone automatically held a call to place or answer a second call, it resumes the first if the second ends before connecting.

Hanging up an established call ends local media immediately. The asynchronous `hangUp(_:)` operation also waits for the peer’s response and can report a signalling error after the local call has ended. On sign-out, hang up live calls, await `unregister()`, then await `disconnect()`.

### Custom integration

Use the SIPKit product directly for `SIPClient`, SIP messages and SDP. SIPKitMedia provides `RTPAudioSession` and the codecs. SIPKitAudio provides microphone capture and playback. SIPKitCallKit connects system audio activation to the selected media session. For manual media, advertise the session’s local RTP port, consume the client’s negotiated remote-media event and pass its audio parameters to the session. PCM frames are 960 mono Float samples at 48 kHz. G.711 uses an 8 kHz RTP clock and Opus uses 48 kHz.

For sign-out, call `try await client.retire()`. SIPKit unregisters the idle account, closes its connection and finishes its event stream. If unregistration fails, retirement closes the connection and reports the error.

### Multiple accounts

To receive incoming SIP calls on several signed-in accounts at once, retain one endpoint and a separate live transport per account. Changing the selected account in the UI should only change the default for outgoing calls. Route each event and action to the phone that owns the call, even if the selection changes. The app still needs its own push delivery and account selection logic for suspended devices.

A connection pool has a single current owner. Retiring an account removes its registration and makes that client unusable. For a coordinator that switches between idle accounts, retain one `SIPTLSConnectionPool` and pass `{ pool.transport(for: account) }` as each client's transport factory. Await `retireForAccountSwitch()` before registering the next client. A successful removal lets the next client reuse TLS with the same registrar. A failed removal closes the connection so the next client can open a fresh one. The callback overload allows a different account to register before the prior removal is confirmed. Always check the final result. On a dedicated non-pooled transport the fast handoff sends a single best-effort removal. Use `retire()` when confirmation is required.

Calling `register()` explicitly asks the registrar to renew the account. The built-in TLS transport shares an installation identifier across launches and assigns independent flow IDs when two clients overlap for the same account. An app that already owns a stable SIP instance UUID can supply it through `SIPAccount.registrationInstanceID`. Keep each account’s PushKit token registration and incoming-call preference in your app’s sign-in and update flow.

### Custom mute handling

For custom call management, keep one `AudioMuteState` per call and pass it to each `RTPAudioSession` created for that call. Call `setMuted(_:)` on that shared state when the user changes mute. A replacement media session then starts with the same setting. `SIPPhone` manages this automatically. If you implement your own microphone capture, discard or silence samples captured while muted before buffering them, so they cannot be sent after unmuting.

### PBX compatibility and recovery

The client uses system-trusted TLS and Digest registration. When an incoming INVITE arrives without SDP, SIPKit sends its offer in the 200 OK and waits for the SDP answer in the ACK. It negotiates SIP session refreshes with UPDATE or re-INVITE. RTP/AVP audio uses separate UDP ports for RTP and RTCP. Deployments requiring SRTP, ICE, TURN, PRACK or SIP REFER need additional support. Use a reachable media address or a PBX media relay across NAT.

The TLS transport expects a keep-alive pong on negotiated SIP Outbound flows. If your registrar retains the flow but omits the pong, set `account.tlsKeepAlivePolicy = .sendOnly` on the `SIPAccount` before creating its `SIPClient`.

SIPPhone creates its audio engine when starting audio. Set `onAudioError` to handle media setup failures, asynchronous audio send failures and route changes that exhaust the automatic retries.

After a network change, wait for a usable route before calling `recoverConnection()`. If an incoming call is awaiting an answer or ACK on a connected flow, SIPPhone preserves that flow. If the route still needs replacing, retry after the call connects or ends. A confirmed call can remain in `.recovering` for up to 60 seconds while the client replaces the TLS connection and renegotiates media.

SIPKit retries transient registration failures with backoff. If a registration times out, the retry opens a fresh TLS connection. When the phone’s contact address changes, the registration asks the PBX to expire the phone’s earlier contact. After sign-out, a network recovery callback leaves the account signed out. The application still initiates recovery for active calls.

## Topics

### Phone endpoint

- ``SIPPhone``

### Configuration and events

- ``SIPPhoneAccount``
- ``SIPPhoneCodec``
- ``SIPPhoneCall``
- ``SIPPhoneEvent``

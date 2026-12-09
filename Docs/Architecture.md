# Architecture and concurrency

```mermaid
flowchart TD
    App[Application: CallKit, PushKit, accounts, UI] --> Phone[SIPPhone: main actor]
    Phone --> Client[SIPClient actor]
    Client --> TLS[TLSSIPTransport actor / Network.framework]
    Phone --> RTP[RTPAudioSession actor per dialog]
    RTP --> Codec[Opus or Swift G.711]
    RTP --> UDP[Bound RTP + RTCP UDP sockets]
    Phone --> Audio[NativeCallAudio: main actor]
    Audio --> Capture[Bounded capture/conversion queue]
    Capture --> RTP
    RTP --> Audio
```

The high-level endpoint owns media while signalling and RTP actors own their protocol state. Swift snapshots cross actor boundaries; borrowed C SIP packet pointers do not. The sole C codec dependency is official libopus plus the small variadic-control bridge. The G.711 implementation and filtering are Swift.

## Lifetimes

One immutable account configuration creates one client. Each call has a stable UUID and a wire Call-ID. Ended dialog records are retained briefly for late protocol messages and stale-handle protection. Pending transactions have deadlines; call termination cancels matching pending operations. Registration and reconnection operations coalesce. Cancellation before dial preparation records a bounded tombstone so that later preparation cannot place an unwanted call.

Initial INVITE responses, ACK, CANCEL and BYE are state-dependent. Incoming acceptance publishes connecting before an asynchronous write can allow an ACK to advance the call to active. Later write completion reads current state instead of republishing a stale snapshot. A late successful outbound answer is ACKed and closed without reviving the application call. Confirmed dialogs can enter a bounded recovering state when TLS is replaced.

## Audio callbacks

AVAudioEngine invokes taps on its own queues. Callback factories run in a nonisolated context; entering them does not assert main-actor ownership. UI-owned audio state is updated by an explicit main-actor hop. Capture copies a bounded number of buffers, then conversion/codec work runs outside the tap callback. Generation identifiers prevent old send/playback work from stopping or updating a replacement engine.

Playback subscriptions can be replaced during focus changes without destroying the media session. Audio deactivation stops capture even while the SIP dialog remains alive. Temporary UDP errors during network changes do not permanently end the capture loop. Device profiling is still required to establish latency, CPU and route-change performance.

## Bounds and failure

SIP framing limits header/body bytes and header counts. Message bodies are bytes with byte-counted Content-Length. Streams and packet queues are bounded. Event overflow terminates the consumer path rather than silently presenting a stale call snapshot. Invalid SDP, unavailable codecs and unsupported encrypted/ICE media are rejected.

UDP socket work is serialized. Sending and receiving share the advertised RTP port. The jitter buffer uses RTP timestamps in the codec's clock domain; DTMF sequence gaps do not create false audio loss. A replacement SSRC requires consecutive packets before the receive stream is reset. A changed codec clock restarts outgoing RTP identity and accounting.

The sample application integration is separate from the reusable package: call-screen layout, contact lookup, API authentication, system reporting and application recovery policy do not belong in the SIP engine.

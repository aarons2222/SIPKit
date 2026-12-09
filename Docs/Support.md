# Supported behavior

| Area | Implemented | Not implemented / validation limits |
| --- | --- | --- |
| Platforms | iOS 18+, macOS 14+; iOS device and Simulator artifacts | Linux/Android/Windows; macOS artifact currently arm64 |
| Signalling | SIP over TLS, Digest, registration/refresh, incoming/outgoing dialogs | SIP UDP/TCP, DNS SRV/NAPTR, outbound flow extensions |
| Calls | INVITE, ACK, CANCEL, BYE, OPTIONS, stable IDs, two calls | General forks, PRACK/100rel, UPDATE, session timers |
| Audio codecs | Opus, PCMU, PCMA | G.722/G.729/iLBC/AAC/video |
| Media | RTP/AVP, bound RTP+RTCP pairs, loss handling, telephone events | SRTP/DTLS-SRTP, RTCP mux, STUN/TURN/ICE, NAT64 |
| Hold/focus | SDP hold/unhold, transactional focus switch | Application-specific conferencing/mixing |
| Transfers | DTMF feature-code sequences | SIP REFER/Replaces transfer orchestration |
| iOS audio | Voice processing, conversion, mute, speaker, activation bridge | Device route/latency/battery qualification still required |
| Push/system UI | Existing app integration points | APNs backend, CXProvider and push registry creation, app reporting policy |
| Recovery | TLS replacement and media renegotiation of confirmed dialogs | Physical carrier/Wi-Fi handover and long-idle qualification still required |

A supported implementation is not a claim that every PBX accepts it. Configure the PBX for a supported codec and media/security profile, then complete the [release gates](Production-readiness.md). Unsupported features should be handled as explicit interoperability constraints rather than advertised as PJSIP parity.

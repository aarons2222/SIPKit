# Transport, media and recovery

## SIP transport

SIPKit supports an outbound SIP-over-TLS connection, normally port 5061. TLS uses Network.framework with the operating system's certificate and host verification and a TLS 1.2 minimum. There is no public verification-disable switch. Digest supports MD5, MD5-sess, SHA-256 and SHA-256-sess with no qop or qop=auth. Proxy and registrar authentication can both be retained on a request.

REGISTER expiry is negotiated, refreshed at roughly 80% of the accepted lifetime and removed with unregister. The account defaults to a 300-second lifetime. A transaction initially has a 32-second deadline. An initial INVITE's first provisional response switches to the separate 180-second ringing deadline. Applications may set these durations before constructing a client.

SIP UDP/TCP, DNS SRV/NAPTR routing, outbound flow extensions, PRACK/100rel, UPDATE, session timers and general forked-dialog handling are not implemented. A configured host/port is required.

## RTP and RTCP

Each session allocates an even RTP port and the adjacent RTCP port. The same bound RTP socket sends and receives, and it connects to the negotiated peer endpoint. Sessions can use dual-stack IPv6 sockets with IPv4-mapped addresses. This is not ICE, STUN, TURN or a NAT64 implementation.

SDP normally advertises the local interface used by TLS. On private networks this may be sufficient. Across NAT, establish the PBX/SBC's symmetric-media/relay contract; a private interface address is not automatically a usable public media address. Advanced clients can explicitly supply an advertised address to audioOffer/audioAnswer. Do not deploy through an untested NAT topology.

Media uses RTP/AVP. SRTP and DTLS-SRTP are not implemented; offers requesting encrypted RTP are rejected. TLS protects signalling and does not encrypt these RTP audio packets. RTCP sender/receiver reports, source description and BYE are implemented on the negotiated RTCP port. RTCP multiplexing is not implemented.

The jitter buffer reorders packets with bounded prefetch and supports timestamp/sequence rollover. It is a fixed initial jitter strategy, not an adaptive network optimizer. Opus PLC/FEC and G.711 fading concealment cover bounded loss; they do not replace network-quality testing. Payload type, codec, timing and telephone-event clock are negotiated from SDP.

## Connection recovery

When a confirmed dialog loses TLS, the client preserves its stable identity in recovering state for up to 60 seconds. Initial or unconfirmed dialogs fail. `SIPPhone.recoverConnection()` reopens TLS/registration, creates fresh RTP/RTCP pairs and sends re-INVITEs for recoverable calls. Advanced integrations perform the same sequence with SIPClient.reconnect/localDescription/renegotiate and their own media ownership.

Invoke recovery after the application's network monitor reports a usable route. Do not create concurrent independent recovery loops for the same endpoint. A failed or expired recovery closes the affected dialog. The controlled test suite verifies replacement transport/media negotiation; physical Wi-Fi/cellular handover, long idle and carrier/NAT64 behavior remain release gates.

A signalling event-stream overflow is terminal for that client. Release it and construct a fresh endpoint; re-registering a client with a closed events stream cannot restore event delivery. SIPPhone rejects new registration/recovery after this condition.

## Diagnosing a call

| Symptom | What to check |
| --- | --- |
| Registration fails | TLS hostname and trust chain, SIP password, registrar domain and final SIP status |
| An incoming call stays in `connecting` | Delivery of the peer’s ACK, dialog tags and the PBX route |
| An active call has silent or one-way audio | Microphone permission, CallKit audio activation, the advertised RTP address and port, and the PBX media relay |
| Keypad tones fail | The negotiated telephone-event payload and clock, and completion of the DTMF sequence |
| A second call takes the wrong audio route | Completion of hold and resume and the app’s call UUID mapping |

For a support report, include the package revision, device, codec, call direction and sanitized SIP status. Remove credentials, Authorization headers, push tokens and personal numbers.

# Production readiness and release gates

The repository is being hardened for production use. It is **not yet release-qualified** for an arbitrary PBX or all iPhone conditions. Keep this distinction when publishing a release or integrating into an already-deployed app.

## Implemented hardening

- Actor-owned signalling/media state, bounded parsers, queues and transaction deadlines.
- Nonisolated audio callbacks with main-actor state updates and background-queue regression tests.
- Stale audio generation protection, deactivation handling and recoverable UDP send errors.
- Stable UUIDs, cancellation before dial setup, duplicate hang-up coalescing and late-answer cleanup.
- ACK/write reentrancy protection; ended calls cannot be revived by late ACKs.
- Separate ringing deadline, authenticated proxy/registrar requests and serialized registration changes.
- Hold/focus completion after negotiation, media negotiation validation and invalid-answer cleanup.
- Codec-specific RTP clocks, negotiated payloads, real codec/UDP loopback tests and exhaustive G.711 companding checks.
- Media stop/renegotiation guards, consecutive-packet RTP source replacement and bounded recovery of confirmed dialogs.
- Transfer sequences complete only after their end packets have been sent.

## Required evidence before a production release

| Gate | Required evidence | Current qualification |
| --- | --- | --- |
| PBX interoperability | REGISTER challenges/refresh/removal, inbound/outbound, early media, ACK/BYE/CANCEL, hold and each codec | Controlled tests exist; real PBX traces required |
| Audio | Real iPhone two-way audio, mute/speaker/headset/Bluetooth, format/route rebuild, echo and latency | Background callback and loopback tests exist; hardware qualification required |
| System delivery | Locked/background PushKit, push-first/SIP-first, answered elsewhere, repeated Answer/End and account switching | App-owned policy; device scenarios required |
| Two calls/transfers | Failed hold/unhold rollback, focus changes, DTMF feature codes and final transfer completion | Protocol tests exist; app/PBX scenarios required |
| Networks | Long idle, TCP/TLS loss, Wi-Fi/cellular transitions, NAT/SBC topology and IPv6 policy | Controlled reconnect exists; physical/network qualification required |
| Performance | Sustained-call CPU, memory, thermal/battery, packet loss/jitter and capture/playout profiling | Benchmarks on supported devices required |
| Distribution | License/notices, clean checkout CI, iOS builds, reproducible codec artifact, documentation links and release notes | Check the [SIPKit CI run for the revision being deployed](https://github.com/aarons2222/SIPKit/actions/workflows/ci.yml) |

Do not enable a feature solely because it compiled. Record supported PBX/device combinations and sanitized captures with the release. Unsupported encrypted-media/NAT traversal/session-timer requirements must be resolved before deployment into an environment that requires them.

## Regression workflow

Run all package tests, unsigned iOS and Simulator builds, and the integrating app's existing policy suites. Reproduce the changed scenario on a physical phone. Keep a rollback branch for an application-level engine migration. Do not run old and new engines registered for the same account while comparing call behavior.

## Local validation snapshot — 2026-12-09

- All 59 named package tests passed, including parameterized Opus/PCMU/PCMA negotiation, codec and phone API cases.
- The offline probe encoded/decoded all three codecs successfully.
- SIPKitPhone built for unsigned iOS device and Simulator destinations; DocC documentation built successfully.
- The integrating iOS application built for device and Simulator, then installed/launched to its existing welcome screen on an iOS 18 Simulator.
- Its separate policy harnesses passed 31 incoming-recovery, 17 hang-up and 10 transactional-focus checks.
- Inspection of the linked application found no PJSIP/PJSUA/PJMEDIA/PJNATH native symbols and confirmed the official Opus encoder was linked.
- Markdown links, example JSON, package/project formatting and codec build-script syntax checks passed.

These results cover local tests and builds. Physical iPhone audio, PushKit delivery, network transitions and authenticated PBX calls require separate device testing.

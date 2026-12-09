# Troubleshooting

| Symptom | Checks |
| --- | --- |
| TLS fails | Verify host/port, certificate chain, host-name match, system time and selected network; no trust bypass is provided |
| Registration rejected | Use the SIP password and account domain; inspect final status, allowed Digest algorithm and registration expiry |
| Call returns a UUID but does not connect | Observe callChanged events; creation is not a remote answer |
| Incoming answer stays connecting | Check peer ACK, dialog tags, routing, NAT/SBC logs and the application's confirmation timeout |
| EXC_BREAKPOINT in an audio callback | Confirm the current nonisolated callback-factory build is linked; rebuild the local package and app |
| Call active, no microphone/playback | Check microphone permission, prepareAudio, actual CallKit activation and negotiated media readiness |
| One-way audio | Verify advertised SDP addresses, actual UDP source/destination ports, PBX media relay rules and codec payloads |
| PCMU/PCMA sound wrong | Verify 8-kHz RTP timestamps and 48-kHz application PCM; do not feed 8-kHz PCM into the 48-kHz API |
| Transfer fails | Confirm negotiated telephone-event support and clock; await the complete DTMF sequence before completing a transfer |
| Audio stops after a route change | Forward every deactivation/activation, preserve the endpoint lifetime and inspect graph/recovery errors |
| Second call has wrong focus | Await hold/unhold completion and use focusCall; do not optimistically move audio before SDP succeeds |
| Network change drops a call | Recover only once the new route is usable; verify PBX target-refresh support and the 60-second recovery bound |
| Xcode cannot resolve a package version | Select the **Branch** dependency rule and enter `main`. Then add the **SIPKitPhone** product to your app target. |

For reports, include device/iOS/Xcode versions, codec, foreground/background state, call direction, network topology, sanitized SIP status/SDP and a matching crash stack. Remove passwords, Authorization headers, personal numbers, push tokens and private addresses where appropriate. Do not attach full live credential files.

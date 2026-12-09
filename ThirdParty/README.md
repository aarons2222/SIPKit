# Third-party components

SIPKit's original Swift/C bridge code is MIT licensed. Official libopus 1.6.1 retains the terms in Opus-LICENSE.txt. Opus-VERSION.txt records the source archive checksum. The XCFramework is built by Scripts/build-opus.sh from the checksum-verified archive at https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz.

The small OpusControl target bridges libopus's variadic encoder-control interface; it is not a SIP implementation. G.711 companding, resampling, SIP/SDP, RTP/RTCP and app-facing audio coordination are Swift. No PJSIP/PJMEDIA/PJNATH code or binary is part of the package. A separate upstream checkout used for API research is not a dependency or distribution component.

G.711 reference tests compare independent exhaustive encode/decode checksums generated with CPython audioop; they do not copy that implementation. Protocol references include RFC 3261, RFC 3550/3551, RFC 4733 and RFC 7587. Preserve required codec notices when distributing an application containing the local binary target.

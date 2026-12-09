# Building and testing

## Local checks

From the repository root, use the Xcode toolchain to run these checks.

```sh
swift test
swift run sipkit-probe self-test
xcodebuild -scheme SIPKitPhone -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme SIPKitPhone -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Use a separate DerivedData or Swift scratch path for simultaneous builds. No signing identity is required for these compile checks. A Simulator build cannot establish that a physical iPhone's audio, push wake-up, Bluetooth or cellular handover works.

Tests cover byte framing, URI/header validation, Digest vectors, codec negotiation, static and dynamic payloads, G.711 exhaustive companding vectors and filtering, real libopus round trips, RTP/RTCP, real UDP/voice loopback, SIP authentication/call flows, cancellation and ACK/write races, bounded deadlines and audio callbacks invoked on background queues. High-level SIPPhone tests exercise the simple API with all three codecs and stable CallKit handles through a controlled transport.

The controlled transport does not establish TLS with a PBX. Loopback audio does not exercise microphone hardware. Application policy harnesses and phone-specific end-to-end scenarios must also be run by the integrating application.

## Rebuild Opus

```sh
bash Scripts/build-opus.sh
```

The script downloads the official pinned archive, verifies SHA-256, builds in Library/Caches/SIPKit and creates the local XCFramework. Inspect ThirdParty/Opus-VERSION.txt and preserve its license. Rebuilding is unnecessary for normal package consumption. Generic codec code is used; SIMD and device-specific optimizations need their own benchmarks.

## PBX probe

The offline command does not open a network connection:

```sh
swift run sipkit-probe self-test
```

For an authorized test account, copy Examples/pbx.example.json to a private local file and set its path:

```sh
export SIPKIT_CONFIG='/absolute/path/test-account.local.json'
swift run sipkit-probe register
swift run sipkit-probe call 'sip:test-destination@pbx.example.com' 10
```

The call command sends a quiet 440-Hz tone, never microphone audio, and accepts a requested duration of 1–60 seconds. Ringing/transaction cleanup can extend the time until the process exits. A configuration file never automatically selects or calls a destination. Registration is removed after the probe finishes.

Set JSON `codec` to `opus`, `pcmu` or `pcma` to test one codec. Alternatively remove `codec` and use `codecs: ["opus", "pcma", "pcmu"]` for an ordered list. The environment equivalent for one codec is SIPKIT_CODEC.

The probe also accepts SIPKIT_USER, SIPKIT_PASSWORD, SIPKIT_DOMAIN and optional SIPKIT_HOST, SIPKIT_PORT and SIPKIT_MEDIA_ADDRESS. Do not pass a password on the command line or commit a local configuration. Use a non-production account and an authorized destination; the command places a real call. TLS trust checks remain enabled.

## Before deploying to a PBX

Use a physical iPhone and a test account on the intended PBX. Place and answer calls with each enabled codec. Check two-way audio, mute, hold and resume, keypad tones, speaker and Bluetooth routes. With two calls, switch focus and confirm which call carries microphone audio.

Exercise incoming pushes with the device locked, a call answered elsewhere and a Wi-Fi to cellular transition. Check registration after a long idle interval and after signing out. Record the device, OS, package revision, PBX and results. The offline tests cover protocol and codec behavior. The device checks cover audio hardware, push delivery and the deployed network.

# Contributing to SIPKit

Describe what triggered the issue, how the change fixes it and which checks you ran. Add a focused regression test for changes to signalling, codecs or audio callbacks. Keep credentials, SIP authorization headers and private call captures out of issues and pull requests. Use the [security policy](SECURITY.md) for private reports.

## Build and test

Run these commands at the package root with Xcode selected.

```sh
swift test
swift run sipkit-probe self-test
xcodebuild -scheme SIPKitPhone -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme SIPKitPhone -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

The offline tests exercise SIP transactions, codec negotiation, audio callbacks and RTP on loopback. Open the package in Xcode and choose **Product → Build Documentation** to preview the SIPKitPhone guide.

## Test with a PBX and iPhone

Copy the [example configuration](Examples/pbx.example.json) to a private local file. Use a designated test account and destination. The probe’s call command places a real call and sends a quiet 440 Hz tone. The optional duration is 1–60 seconds of connected time.

```sh
export SIPKIT_CONFIG='/absolute/path/test-account.local.json'
swift run sipkit-probe register
swift run sipkit-probe call 'sip:test-destination@pbx.example.com' 10
```

Use `"codec": "pcma"` for a single codec or `"codecs": ["opus", "pcma", "pcmu"]` for an ordered list. The example shows the account fields. Alternatively, set `SIPKIT_USER`, `SIPKIT_PASSWORD` and `SIPKIT_DOMAIN`. Optional variables are `SIPKIT_HOST`, `SIPKIT_PORT`, `SIPKIT_MEDIA_ADDRESS` and `SIPKIT_CODEC`.

To inspect a signed-in extension while the iPhone is using the PBX, run `swift run sipkit-probe bindings` with that account's local configuration. This command sends an authenticated REGISTER without a Contact header. It reports the count and remaining lifetime of bindings the registrar returns. It leaves existing bindings unchanged and never prints Contact addresses or credentials.

On a physical iPhone, place and answer calls with each enabled codec. Check two-way audio, mute, hold, keypad tones, Bluetooth routes and switching between two calls. Exercise locked-device incoming calls, answering elsewhere, Wi-Fi to cellular handover, and registration after a long idle interval and sign-out. Record the device, OS, package revision, PBX and results.

## Rebuild the bundled codec

Normal builds use the included XCFramework. To rebuild it, run `bash Scripts/build-opus.sh` on a Mac with Xcode. The script verifies the source archive checksum and builds the device, Simulator and macOS slices. Preserve the [upstream license](ThirdParty/Opus-LICENSE.txt) and [source checksum](ThirdParty/Opus-VERSION.txt) when updating it.

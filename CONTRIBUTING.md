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

From the package root, copy the [example configuration](Examples/pbx.example.json) to an ignored local file. The command leaves an existing file intact.

```sh
cp -n Examples/pbx.example.json test-account.local.json
chmod 600 test-account.local.json
export SIPKIT_CONFIG="$PWD/test-account.local.json"
```

Edit the local copy with a designated test extension, password and SIP domain. Keep this file out of version control.

| JSON field | When to change it |
| --- | --- |
| `host` | Set this if the TLS server differs from the SIP domain. By default SIPKit connects to the domain on port 5061. |
| `mediaAddress` | By default the probe advertises the local address of the signalling connection. Override it only if the PBX can reach the probe’s RTP and RTCP ports at another address. |
| `codecs` | List unique codecs in order of preference. To require one codec, replace the entire `codecs` entry with `"codec": "pcma"`. |

To test TLS and authentication, register and immediately unregister the test extension.

```sh
swift run sipkit-probe register
```

The following command **places a real call**. Replace the URI with your test destination. The probe sends a quiet 440 Hz tone for 10 seconds after answer, then hangs up. The optional duration accepts 1–60 seconds. This check does not use the microphone.

```sh
swift run sipkit-probe call 'sip:test-destination@pbx.example.com' 10
```

To use environment variables instead of a file, unset `SIPKIT_CONFIG` and set `SIPKIT_USER`, `SIPKIT_PASSWORD` and `SIPKIT_DOMAIN`. Optional variables are `SIPKIT_HOST`, `SIPKIT_PORT`, `SIPKIT_MEDIA_ADDRESS` and `SIPKIT_CODEC`.

To inspect a signed-in extension while the iPhone is using the PBX, run `swift run sipkit-probe bindings` with that account's local configuration. This command sends an authenticated REGISTER without a Contact header. It reports the count and remaining lifetime of bindings the registrar returns. It leaves existing bindings unchanged and never prints Contact addresses or credentials.

### Device checks

On a physical iPhone, record the device, OS, package revision, PBX and results for each check.

- Place and answer calls with each enabled codec. Verify two-way audio, mute, hold, keypad tones and Bluetooth route changes.
- Switch between two calls. Decline the second call and check that audio returns to the first.
- With two accounts registered, select A for outgoing calls and call B from another device. Repeat with the iPhone locked. Verify the account shown by CallKit and check for duplicate reports.
- Answer on another device and confirm the iPhone stops ringing. Repeat after a long idle interval.
- Move an active call from Wi-Fi to cellular and check audio in both directions after recovery.
- Sign out and check that the test binding is removed. A later network change should leave the account signed out.

## Rebuild the bundled codec

Normal builds use the included XCFramework. To rebuild it, run `bash Scripts/build-opus.sh` on a Mac with Xcode. The script verifies the source archive checksum and builds the device, Simulator and macOS slices. Preserve the [upstream license](ThirdParty/Opus-LICENSE.txt) and [source checksum](ThirdParty/Opus-VERSION.txt) when updating it.

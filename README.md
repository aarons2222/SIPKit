# SIPKit

A Swift SIP and audio package for iOS, with **Opus, G.711 PCMU and G.711 PCMA**. SIPKit implements signalling, SDP, RTP/RTCP, jitter buffering and audio integration in Swift. Official **libopus 1.6.1** supplies Opus. There is no PJSIP, PJMEDIA, PJNATH or Vialer dependency.

**Release status:** a production candidate undergoing device and PBX validation. Automated tests and successful builds do not establish production interoperability. See the [release gates](Docs/Production-readiness.md) and [supported features](Docs/Support.md) before deployment.

## Install SIPKitPhone

In Xcode, add a package dependency using `https://github.com/aarons2222/SIPKit.git`. Choose **Branch**, enter `main`, and add **SIPKitPhone** to your app target.

For a local checkout, choose **Add Local** and select the SIPKit folder containing `Package.swift`.

```swift
import SIPKitPhone

// Keep this endpoint alive for the lifetime of the signed-in SIP account.
// Construct and use SIPPhone on the main actor.
let phone = try SIPPhone(
    username: "1001",
    password: passwordFromKeychain,
    domain: "pbx.example.com",
    codec: .opus
)
try await phone.register()
let callID = try await phone.call("sip:1002@pbx.example.com")
// Progress, incoming calls and termination arrive on phone.events.
```

`codec: .opus`, `.pcmu` or `.pcma` selects a single codec. Omit it to prefer Opus with PCMU/PCMA fallback. For a custom order:

```swift
var account = try SIPPhoneAccount(username: "1001", password: secret, domain: "pbx.example.com")
account.codecs = [.opus, .pcma, .pcmu]
let phone = SIPPhone(account: account)
```

An iOS application must request microphone permission, configure its existing CallKit provider, and forward audio activation/deactivation. SIPKit does not create another provider or register PushKit. Follow the [iOS integration guide](Docs/iOS-integration.md) before attempting audio.

## Documentation

- [Getting started](Docs/Getting-started.md): installation, first call, incoming calls and cleanup.
- [Codec configuration](Docs/Codecs.md): preference, fallback, formats and RTP clocks.
- [iOS / CallKit / PushKit](Docs/iOS-integration.md): permissions, UUIDs and audio ownership.
- [API reference](Docs/API.md): high-level and advanced interfaces.
- [Architecture and concurrency](Docs/Architecture.md).
- [Transport, media and network recovery](Docs/Networking.md).
- [Builds, tests and the PBX probe](Docs/Testing.md).
- [Troubleshooting](Docs/Troubleshooting.md).
- [Production readiness](Docs/Production-readiness.md), [support matrix](Docs/Support.md) and [PJSIP migration](Docs/Migration.md).
- [Contributing](CONTRIBUTING.md), [security reporting](SECURITY.md), [third-party notices](ThirdParty/README.md).

Requires Swift 6, iOS 18+ or macOS 14+. The bundled XCFramework supports iOS arm64, Simulator arm64/x86_64 and macOS arm64. The package exposes lower-level `SIPKit`, `SIPKitMedia`, `SIPKitAudio` and `SIPKitCallKit` products for applications that already own their SIP coordination.

```sh
swift test
swift run sipkit-probe self-test
```

SIPKit is MIT licensed. Opus retains its own [license](ThirdParty/Opus-LICENSE.txt) and [source provenance](ThirdParty/Opus-VERSION.txt).

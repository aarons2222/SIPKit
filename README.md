# SIPKit

Add voice calls to your iOS app with Swift. SIPKit handles SIP registration, incoming and outgoing calls, hold, mute and keypad tones. It supports wideband Opus and both G.711 codecs, PCMU and PCMA.

## Add SIPKit to your app

1. In Xcode, choose **File → Add Package Dependencies**.
2. Enter `https://github.com/aarons2222/SIPKit.git`, choose **Branch** and enter `main`.
3. Select **SIPKitPhone** and add it to your app target.

Use Swift 6 with iOS 18 or later. The package also supports macOS 14 or later on Apple silicon. If you already added a local copy in Xcode, remove that package reference before adding the GitHub URL.

## Make your first call

Create one phone for the signed-in account and keep it in your call coordinator. Pass the SIP password from your app’s secure storage.

```swift
import SIPKitPhone

@MainActor
func registerPhone(password: String) async throws -> SIPPhone {
    let phone = try SIPPhone(username: "1001", password: password, domain: "pbx.example.com")
    try await phone.register()
    return phone
}
```

Once registered, call `try await phone.call("sip:1002@pbx.example.com", id: callKitUUID)` from your CallKit start action. Follow call progress through `phone.events`. On iOS, request microphone access and forward your provider’s audio activation and deactivation callbacks. The [getting started guide](Docs/Getting-started.md) and [CallKit integration guide](Docs/iOS-integration.md) walk through both sides of a call.

## Choose a codec

The default preference is Opus, then PCMU, then PCMA. To require one codec, pass `codec: .opus`, `.pcmu` or `.pcma` when creating the phone. Your app can read this choice from a setting at runtime. Changing it takes effect when you create a new phone after ending calls and signing out. See [codec settings and fallback](Docs/API.md#codec-configuration).

## Learn more

- [API guide](Docs/API.md) for call controls and lower-level signalling and media.
- [Network requirements](Docs/Networking.md) for SIP over TLS, plain RTP audio and PBX compatibility.
- [Build and test](Docs/Testing.md) for local checks, the PBX probe and device testing.
- [Contributing](CONTRIBUTING.md) and [reporting a security issue](SECURITY.md).

SIPKit uses the [MIT license](LICENSE). Opus comes from the official libopus distribution and ships in an Apple XCFramework. Its [license](ThirdParty/Opus-LICENSE.txt) and [source information](ThirdParty/Opus-VERSION.txt) are included.

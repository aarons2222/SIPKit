# SIPKit

Bring voice calling to your iOS app with Swift. SIPKit registers your SIP account, places and answers calls, and handles the audio. It supports Opus for wideband voice and G.711 PCMU and PCMA for PBX compatibility.

## Install in Xcode

1. Choose **File → Add Package Dependencies**.
2. Enter `https://github.com/aarons2222/SIPKit.git`, choose **Branch** and enter `main`.
3. Add **SIPKitPhone** to your app target.

You’ll need Swift 6 and iOS 18 or later. SIPKit also runs on Apple silicon Macs with macOS 14 or later. If Xcode says your app already depends on a local copy, remove that package reference before adding the GitHub URL.

## Register and make a call

Keep one `SIPPhone` in your call coordinator for the signed-in account. Supply the SIP password from your app’s secure storage.

```swift
import SIPKitPhone

@MainActor
func registerPhone(password: String) async throws -> SIPPhone {
    let phone = try SIPPhone(username: "1001", password: password, domain: "pbx.example.com")
    try await phone.register()
    return phone
}
```

On iOS, add `NSMicrophoneUsageDescription` to your Info.plist and request microphone permission. Use your existing CallKit provider and run the phone’s audio methods on the main actor.

| When | What to do |
| --- | --- |
| The user starts a call | Call `try phone.prepareAudio()`, then `try await phone.call("sip:1002@pbx.example.com", id: action.callUUID)`. |
| An incoming call arrives | Listen to `phone.events` for `.callChanged(let call)` where `call.phase == .incoming`. Associate `call.id` with the CallKit UUID. |
| The user answers | Prepare audio and call `try await phone.answer(call.id)`. The `.active` phase confirms the connection. |
| CallKit activates or deactivates audio | Forward `provider(_:didActivate:)` to `try phone.audioDidActivate()` and `provider(_:didDeactivate:)` to `phone.audioDidDeactivate()`. |
| The call ends | Use `try await phone.hangUp(call.id)` for a local hang-up. Observe terminal events for calls ended by the peer. |

## Choose a codec

SIPKit prefers Opus and offers PCMU and PCMA as fallbacks. Pass `codec: .opus`, `.pcmu` or `.pcma` to the initializer to require a particular codec. You can read that choice from an app setting at runtime. Apply a new preference by creating a new phone after existing calls end and the old account unregisters. Query `await phone.negotiatedCodec(for: callID)` to see what a call actually uses.

## Using SIPKit with your PBX

Signalling uses SIP over TLS, normally on port 5061. Audio uses unencrypted RTP with separate RTCP. Check that your PBX accepts this media profile and can reach the address advertised by the phone.

SIPKit is a production candidate. To qualify it for your deployment, check two-way audio, incoming calls on a locked iPhone and network handover with your own PBX. The [test guide](CONTRIBUTING.md#test-with-a-pbx-and-iphone) covers those checks.

See the [SIPKitPhone guide](Sources/SIPKitPhone/SIPKitPhone.docc/SIPKitPhone.md) for event handling, CallKit callbacks and the lower-level APIs. Read the [changelog](CHANGELOG.md) for recent changes. For contributors, see [building and testing](CONTRIBUTING.md) and [security reporting](SECURITY.md).

SIPKit is available under the [MIT license](LICENSE). The bundled codec has its own [license](ThirdParty/Opus-LICENSE.txt) and [source information](ThirdParty/Opus-VERSION.txt).

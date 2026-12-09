# Getting started

## Install

In Xcode, open the **File** menu and choose the option to add a package dependency. Enter `https://github.com/aarons2222/SIPKit.git`, select the **Branch** rule, and enter `main`. Add the **SIPKitPhone** product to your app target.

If your app uses a Swift package manifest, add SIPKit to the package’s `dependencies` array.

```swift
.package(url: "https://github.com/aarons2222/SIPKit.git", branch: "main")
```

Then add the product to the app target’s `dependencies` array.

```swift
.product(name: "SIPKitPhone", package: "SIPKit")
```

To use a local checkout, choose **Add Local** in Xcode and select the folder containing `Package.swift`. In a manifest, use `.package(path: "../SIPKit")` when the checkout is a sibling directory.

For iOS, use Swift 6 and an iOS 18 or later deployment target. Add `NSMicrophoneUsageDescription` to the app’s Info.plist for microphone access. SIPKit includes Opus as an XCFramework.

## Configure once

```swift
import SIPKitPhone

@MainActor
func makePhone(password: String) throws -> SIPPhone {
    try SIPPhone(username: "1001", password: password,
                 domain: "pbx.example.com", port: 5061, codec: .opus)
}
```

Load the SIP password from secure storage. The SIP username/password can differ from the application's API login. `domain` constructs the SIP identity and registrar. Advanced configurations can supply a separate TLS connection `host` through `SIPPhoneAccount`. TLS certificates must be trusted by the operating system and match the connection host. Account configuration is copied into the endpoint; replace the endpoint after signing out before changing credentials.

## Observe once

```swift
let observer = Task { @MainActor in
    for await event in phone.events {
        switch event {
        case .registration(let state): print(state)
        case .callChanged(let call):
            // Correlate call.id with the app's CallKit UUID mapping.
            print(call.id, call.phase)
        case .remoteMedia: break // SIPPhone configures RTP automatically.
        case .disconnected(let reason): print(reason)
        }
    }
}
```

Keep one consumer per `events` stream. `AsyncStream` is not a broadcast publisher; distribute events from that consumer into your application's view model. Keep `phone` alive while signed in. `calls` contains current live calls; terminal details arrive in the event. Registration success does not imply that audio, NAT traversal or background wake-up has been validated.

## Outbound call

Prepare microphone permission and CallKit first. In the existing Start action's handling, use the action's UUID to preserve one identifier:

```swift
try phone.prepareAudio()
try await phone.register()
let id = try await phone.call("sip:1002@pbx.example.com", id: callKitUUID)
```

The returned handle means the local call was created. Wait for `.callChanged` with `.active` before reporting connection. Outbound ringing and early media are events. `phone.audioDidActivate()` must be forwarded from the provider's activation callback; creating a call does not activate the system audio session.

## Incoming call

When `phone.events` delivers `.callChanged(let call)` with `call.phase == .incoming`, correlate the SIP dialog with the app's push metadata and CallKit UUID. Report the system call promptly, then use `try await phone.ring(call.id)` if appropriate. On a system Answer action call `try await phone.answer(call.id)`. `.connecting` means that the SIP answer is being sent; `.active` follows the peer's ACK. A repeated answer of the same pending call joins the same answer operation. Decline with `try await phone.reject(call.id)`.

For push-first calls, keep the push's existing CallKit UUID and a mapping to `call.id`; the SIP dialog UUID is not a substitute for an existing push report. Do not match unrelated calls solely by caller number.

## Controls and shutdown

```swift
try await phone.setMuted(true, callID: id)
try await phone.setHeld(true, callID: id)
try await phone.setHeld(false, callID: id)
try await phone.sendDTMF("#11002#", callID: id)
try await phone.hangUp(id)
```

`sendDTMF` completes after the complete sequence and repeated end packets are sent. Successful hold operations follow the SDP exchange. For two active dialogs, `focusCall(id)` holds the previous call, resumes the target and moves audio after success. When a call ends, the application selects which remaining call to resume using this method.

After all calls end, `try await phone.unregister()` removes the binding. `await phone.disconnect()` closes the endpoint and releases media; it is also the local force-cleanup operation after network failure. Hang up live calls and unregister before orderly shutdown so that the PBX receives the appropriate SIP requests. Cancel your event observer when the application discards the endpoint.

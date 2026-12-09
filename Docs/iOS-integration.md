# iOS, CallKit and PushKit integration

## Ownership

The app owns one `CXProvider`, the push registry, reporting deadlines, account selection and the mapping between CallKit reports and SIP dialogs. SIPKit owns its SIP client and media sessions. `SIPPhone` is main-actor isolated. Forward provider callbacks to it on the main actor and preserve the app's existing push-reporting policy.

Add `NSMicrophoneUsageDescription` with an accurate explanation and request microphone permission before relying on capture. Enable the app's required audio/VoIP background capabilities and APNs entitlements through its normal provisioning process. Installing a Swift package does not provide push entitlement or permission. SwiftUI previews and Simulator builds do not verify locked-device wake-up behavior.

## Audio sequence

1. Construct a persistent `SIPPhone` and assign its error handler.
2. Configure the app's provider/delegate and request microphone permission.
3. Call `try phone.prepareAudio()` before starting or answering.
4. Fulfill/report system actions according to the app's existing policy.
5. From `provider(_:didActivate:)`, call `try phone.audioDidActivate()` on the main actor.
6. Always forward `provider(_:didDeactivate:)` to `phone.audioDidDeactivate()`, including interruptions while the SIP dialog remains live.

SIPKit's engine starts capture only after audio activation and negotiated media are available. It does not call `AVAudioSession.setActive(true)` to bypass CallKit. The category is playAndRecord, mode voiceChat, with Bluetooth HFP support. Voice processing provides the platform's echo/noise processing. Hardware sample rates are converted to the common PCM interface.

```swift
// Inside the application's main-actor call coordinator:
phone.onAudioError = { error in
    // Record a diagnostic and apply the app's recovery/error presentation policy.
    print("Call audio error:", error)
}

// Existing provider callbacks, forwarded on the main actor:
try phone.audioDidActivate() // didActivate
phone.audioDidDeactivate()  // didDeactivate
```

Do not infer activation solely from an active SIP dialog. During a cellular interruption, media signalling can survive while audio is deactivated. Resume only after CallKit grants activation again. Route changes can rebuild the audio graph. Speaker changes use `try phone.setSpeaker(true)`; preserve the user's Bluetooth/headset choices in the application.

## Call actions

| Provider action/event | Endpoint operation |
| --- | --- |
| Start | `call(destination, id: action.callUUID)` after preparation/registration |
| Answer | `answer(mappedSIPCallID)` |
| End | `hangUp(mappedSIPCallID)` or `reject` for a ringing incoming call |
| Hold | `setHeld(action.isOnHold, callID: mappedSIPCallID)`; fulfill on completion |
| Mute | `setMuted(action.isMuted, callID: mappedSIPCallID)` |
| DTMF | `sendDTMF(action.digits, callID: mappedSIPCallID)` |
| SIP active | Report connected once, keeping the original connected timestamp |
| SIP ended/failed | Clear matching presentation and report the appropriate system end reason |

Use stable UUIDs and dialog identity. Do not end a replacement call because an old asynchronous callback arrived. Coalesce repeated Answer/End actions in the app's coordinator, and check whether a CallKit action has already completed before fulfilling it.

## Push correlation

Report mandatory incoming pushes promptly, before waiting for SIP registration or SDP. Keep the push's server call identity and account identity. If the SIP INVITE arrives first, report it once and reconcile a later push with that report. If the push arrives first, adopt its report when the matching INVITE arrives. Answered-elsewhere cancellation arrives as `.answeredElsewhere`; remove only that dialog.

SIPKit does not implement an APNs provider, HTTPS account API, directory, voicemail push service or CarPlay interface. Those remain application responsibilities. See [device testing](Testing.md#before-deploying-to-a-pbx) for required physical-device scenarios.

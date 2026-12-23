# SIPKit

Build a SIP softphone for iOS and macOS in Swift or [Android in Kotlin](Android/README.md). **SIPKitPhone** registers an account with your PBX, makes and receives voice calls, and handles audio. It supports Opus and G.711, keypad tones (DTMF), mute, hold and switching between two calls.

[Apple setup](#install) · [Android setup](Android/README.md) · [Make a call](#make-a-call) · [Receive a call](#receive-a-call) · [Test your PBX](CONTRIBUTING.md#test-with-a-pbx-and-iphone) · [Changelog](CHANGELOG.md)

| Requirement | Details |
| --- | --- |
| Apple toolchain | Swift 6 or later, with Xcode |
| Platforms | iOS 18+, macOS 14+ on Apple silicon, or Android API 26+ on arm64-v8a and x86_64 |
| Signalling | SIP over TLS, port 5061 by default, with a system-trusted certificate. Android also supports explicit unencrypted UDP |
| Audio | Opus, PCMU or PCMA over RTP/AVP, with a separate UDP port for RTCP |

> [!IMPORTANT]
> TLS protects SIP signalling. **Voice traffic is unencrypted.** SIPKit does not implement SRTP, ICE or TURN. Your PBX must be able to reach the advertised media address, directly or through a media relay.

## Install

For Android, use the [Kotlin library and setup guide](Android/README.md). The AAR bundles the Swift signalling, media and phone modules. Both platforms use the same SIP state machine, codecs and call identifiers. The steps below cover Swift Package Manager on Apple platforms.

In Xcode, choose **File → Add Package Dependencies**, paste the URL below, select **Branch** and enter `main`. Add the **SIPKitPhone** product to your app target.

```text
https://github.com/aarons2222/SIPKit.git
```

For a Swift package, add this entry to `dependencies` in `Package.swift`.

```swift
.package(url: "https://github.com/aarons2222/SIPKit.git", branch: "main")
```

Then add `.product(name: "SIPKitPhone", package: "SIPKit")` to your target’s dependencies. SIPKit is pre-release. Pin a tested commit with `revision:` in place of `branch:` for reproducible builds.

## Make a call

Add `NSMicrophoneUsageDescription` to your app’s Info.plist and request microphone access before calling. On iOS, your app owns the CallKit provider and forwards its audio callbacks as [shown below](#connect-audio).

Keep one session per signed-in account. Replace the example extension and domain with your own, and supply the password from secure storage.

```swift
import Foundation
import SIPKitPhone

@MainActor
final class PhoneSession {
    let phone: SIPPhone
    private let observer: Task<Void, Never>

    init(password: String) throws {
        let phone = try SIPPhone(
            username: "1001",
            password: password,
            domain: "pbx.example.com"
        )
        self.phone = phone
        observer = Task { [events = phone.events] in
            for await event in events {
                switch event {
                case .callChanged(let call):
                    print(call.id, call.phase) // Update your call UI here.
                case .registration(let state):
                    print(state)
                case .disconnected:
                    print("SIP connection closed")
                case .remoteMedia:
                    break // SIPPhone manages the media session.
                }
            }
        }
    }

    func signIn() async throws {
        try await phone.register()
    }

    func dial(_ destination: String, id: UUID) async throws {
        try phone.prepareAudio()
        try await phone.call(destination, id: id)
    }

    deinit { observer.cancel() }
}
```

1. Create and retain `let session = try PhoneSession(password: password)`. Set `session.phone.onAudioError` to handle audio failures.
2. Run `try await session.signIn()` to register for incoming calls.
3. On iOS, request a CallKit start-call transaction. In the `CXStartCallAction` handler, run `try await session.dial("sip:1002@pbx.example.com", id: action.callUUID)`. On macOS, pass a new `UUID()`.
4. Watch `.callChanged` for `.active` to confirm the call connected. Returning from `dial` means the call has been initiated.

Use one consumer for `phone.events`. Forward events from that loop to your UI and CallKit. If the stream ends, create a new session before registering again.

## Receive a call

When `.callChanged(let call)` arrives with `call.phase == .incoming`, keep `call.id` for SIP operations. On iOS, report the incoming call to CallKit. If a VoIP push already triggered a report, associate the matching SIP call with the existing CallKit UUID and avoid a second report.

| Action | Code on the main actor |
| --- | --- |
| Signal ringing to the PBX | `try await phone.ring(call.id)` |
| Answer | `try phone.prepareAudio()` then `try await phone.answer(call.id)` |
| Decline before answering | `try await phone.reject(call.id)` |
| Mute or unmute | `try await phone.setMuted(true, callID: call.id)` or pass `false` |
| Hold or resume | `try await phone.setHeld(true, callID: call.id)` or pass `false` |
| Send keypad tones | `try await phone.sendDTMF("123#", callID: call.id)` |
| Switch to the other active call | `try await phone.focusCall(call.id)` |
| Hang up | `try await phone.hangUp(call.id)` |

An answered incoming call moves from `.connecting` to `.active` when the peer acknowledges it. On `.ended` or `.failed`, clear the call UI and end the corresponding system call. To sign out, finish live calls, run `try await phone.unregister()` and call `await phone.disconnect()` even if unregistration fails.

## Connect audio

- **iOS** — In `CXProviderDelegate`, forward `provider(_:didActivate:)` to `try phone.audioDidActivate()` and `provider(_:didDeactivate:)` to `phone.audioDidDeactivate()` on the main actor. Wait for CallKit to activate audio. Your app handles PushKit delivery and background capabilities.
- **macOS** — After preparing audio, call `try phone.audioDidActivate()` when ready for capture and playback. Call `phone.audioDidDeactivate()` when finished.

See the [SIPKitPhone guide](Sources/SIPKitPhone/SIPKitPhone.docc/SIPKitPhone.md) for delegate methods, network recovery and lower-level integration.

## Configure your account

**Keypad.** RTP telephone events are the default. For a PBX that expects SIP INFO, set `account.useInfoDTMF = true` before creating the phone. Each digit sends a separate `application/dtmf-relay` request with a 250 ms duration. Check your PBX before sending transfer feature codes.

**Diagnostics.** Use `await phone.registrationCallID` and `await phone.lastRegistrationStatus` to correlate registration failures. `await phone.packetCounts(for: id)` reports sent and received RTP packets for the current media sources. These counters may reset after a network change.

**Codecs.** The default order is Opus, PCMU, PCMA. Pass `codec: .pcma` to require a single codec, or set `account.codecs` before constructing `SIPPhone(account:)` for a custom order. Check the result with `await phone.negotiatedCodec(for: call.id)`.

**Multiple accounts.** To let account B ring while account A is selected, keep both phones registered with independent connections. Selection only changes which phone places outgoing calls. A shared TLS pool has one owner at a time. Retiring a client for an account switch removes its registration.

## Try it on a Mac

From a checkout of this repository, run the offline codec check. It needs no SIP credentials or microphone access.

```sh
swift run sipkit-probe self-test
```

Expect a line for each of Opus, PCMU and PCMA. To check registration, inspect existing bindings or place a real test call, follow the [PBX and iPhone test guide](CONTRIBUTING.md#test-with-a-pbx-and-iphone). Check two-way audio, locked-device incoming calls and network handover with your PBX before deploying.

## Troubleshooting

| Symptom | First check |
| --- | --- |
| Xcode reports a duplicate package | Remove the existing local SIPKit reference before adding the GitHub URL. |
| Registration works but audio only flows one way | Check the media address advertised in SDP and the return path for UDP audio. A successful TLS connection only confirms the signalling path. |
| The iPhone shows an active call but stays silent | Verify microphone access, both CallKit audio callbacks and the errors delivered to `onAudioError`. |
| Only the selected account rings | Check that each account still has a live registration with [`sipkit-probe bindings`](CONTRIBUTING.md#test-with-a-pbx-and-iphone). Check push delivery separately when the app is suspended. |

## Package products

| Product | Use it for |
| --- | --- |
| `SIPKitPhone` | A complete phone endpoint with signalling, media and audio |
| `SIPKit` | SIP transactions, registration, dialogs and SDP with your own media stack |
| `SIPKitMedia` | RTP, RTCP, Opus, G.711 and telephone events |
| `SIPKitAudio` | Microphone capture and playback with AVAudioEngine |
| `SIPKitCallKit` | Coordinating iOS audio activation with the selected media session |
| `sipkit-probe` | Command-line codec and PBX checks |

[Build and contribute](CONTRIBUTING.md) · [Report a security issue](SECURITY.md) · [MIT licence](LICENSE) · [Bundled Opus licence](ThirdParty/Opus-LICENSE.txt) · [Opus version and checksum](ThirdParty/Opus-VERSION.txt)

# SIPKit for Android

Use Kotlin coroutines and flows to control the same Swift phone, SIP transactions and RTP sessions used by [SIPKitPhone on Apple platforms](../README.md). The Android library packages the Swift runtime, Opus, G.711 and JNI bindings. Android supplies trusted TLS sockets, microphone capture and playback.

This is a preview for API 26 and later on `arm64-v8a` and `x86_64`. The default is SIP over TLS with system certificate and host verification. **RTP audio is unencrypted on both platforms.** UDP signalling is opt-in and unencrypted. There is no automatic downgrade, SRTP, ICE or TURN. Use a reachable media address or a PBX that supports symmetric RTP.

## Add the library

For a local build, [publish to Maven Local](#build-from-source) once. Add `mavenLocal()` to the repositories in the consuming project's `settings.gradle.kts` and add the dependency in the app module.

```kotlin
dependencies {
    implementation("com.sipkit:sipkit-swift:0.1.0-SNAPSHOT")
}
```

Alternatively, copy the release AAR to `app/libs/sipkit-swift.aar` and use the following dependencies. Only the library build requires Swift and the NDK.

```kotlin
dependencies {
    implementation(files("libs/sipkit-swift.aar"))
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
}
```

Use an Android App Bundle for ABI-specific delivery. The AAR includes `libc++_shared.so`. If another native dependency also supplies it, align the NDK runtimes and check the packaged libraries before shipping.

## Register and place a call

Create one phone per signed-in account in a service or application scope. Launch the event collector before registration. Keep every account that should receive calls registered, and choose the default outbound phone in the app. Use secure account storage and avoid logging SIP URIs, credentials or entire event objects.

```kotlin
import com.sipkit.android.*
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch

// Inside a coroutine with an Android context and an account password.
val account = SipAccount(username = "100", password = password, domain = "pbx.example.com")
val phone = SipPhone.open(context, account)
val observer = launch(start = CoroutineStart.UNDISPATCHED) {
    phone.events.collect { event ->
        when (event) {
            is SipEvent.CallChanged -> {
                val call = event.call
                if (call.phase == Phase.INCOMING) {
                    // Report the call to Telecom and retain call.id for the answer action.
                    phone.ring(call.id)
                }
            }
            is SipEvent.RegistrationChanged -> {
                // A terminal failure includes the SIP status and a locally generated Call-ID.
            }
            else -> Unit
        }
    }
}
phone.register()
val id = phone.call("sip:200@pbx.example.com")
```

The collector belongs to the lifetime of the phone. Handle `SipException` in the host. A normal digest challenge is processed internally. After a repeated rejection, use the account's recovery policy and avoid retrying the same credentials indefinitely. Use `phone.calls.value` for a current snapshot after a push or a collector restart. `phone.registration` is also a StateFlow. The event stream has a bounded buffer and no replay.

## Connect call controls

| Action | Swift | Kotlin |
| --- | --- | --- |
| Ring and accept | `try await phone.ring(id)`, then `try await phone.answer(id)` | `phone.ring(id)`, then `phone.answer(id)` |
| Decline | `try await phone.reject(id, status: 486)` | `phone.reject(id, 486)` |
| Activate audio | `try phone.audioDidActivate()` | `phone.audioDidActivate()` |
| Start muted | `try await phone.call(uri, initiallyMuted: true)` | `phone.call(uri, initiallyMuted = true)` |
| Mute | `try await phone.setMuted(true, callID: id)` | `phone.setMuted(id, true)` |
| Hold or resume | `try await phone.setHeld(true, callID: id)` | `phone.setHeld(id, true)` |
| Swap calls | `try await phone.focusCall(id)` | `phone.focusCall(id)` |
| Send digits | `try await phone.sendDTMF("12#", callID: id)` | `phone.sendDTMF(id, "12#")` |
| Change network | `try await phone.recoverConnection()` | `phone.recoverConnection()` |
| End | `try await phone.hangUp(id)` | `phone.hangUp(id)` |

Use `UUID` as the application handle. The separate SIP dialog Call-ID is available as `call.dialogID`. The host can supply its own UUID when dialling. Terminal events carry the last SIP status and end reason, including `ANSWERED_ELSEWHERE`. `SipEvent.Packets` reports RTP counts while a call is active. A changed media source can reset them.

On Android, request `RECORD_AUDIO` at runtime. The host owns Telecom, push delivery, call notifications, foreground service policy, audio focus, routing and Bluetooth. Forward `audioDidActivate()` once permission and audio focus are granted, and `audioDidDeactivate()` on focus loss. The default audio device only starts on a confirmed, focused, unheld call. Pass a custom `CallAudio` to `open` for a host-owned audio device. Supply 960 mono float samples at 48 kHz every 20 ms and keep playback callbacks nonblocking.

For an account that requires UDP, G.711 and SIP INFO feature codes, opt in explicitly.

```kotlin
val account = SipAccount(
    username = "100", password = password, domain = "pbx.example.com",
    transport = Transport.UDP, port = 5060,
    codecs = listOf(Codec.PCMA, Codec.PCMU), dtmf = Dtmf.INFO,
    transactionTimeoutSeconds = 15,
)
```

TLS defaults to port 5061. For older TLS registrars, `legacyTlsContact = true` and `sendOnlyKeepAlive = true` correspond to Swift's `.legacyTLSContact` registration and `.sendOnly` keep-alive policies. Enable them only when needed. RTP telephone events are the default. INFO sends a 250 ms duration and waits for each response.

At sign-out, end any active calls, unregister the binding, cancel the collector and release the phone. Use `disconnect()` for a temporary shutdown while keeping the object available.

```kotlin
try {
    phone.unregister()
} finally {
    observer.cancel()
    phone.close()
}
```

## Build from source

The tested macOS build uses matching Swift 6.4.4 release toolchain and [Swift SDK for Android](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html), Android SDK 36, NDK 30.0.16248370, CMake 3.31.6, Ninja and a JDK supported by the included Gradle wrapper. Use the standalone Swift compiler matching the SDK. Point `SWIFT_ANDROID_SDK` at the directory containing `swift-sdk.json` in the extracted artifact bundle.

```bash
cd Android
export ANDROID_HOME="$HOME/Library/Android/sdk"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/30.0.16248370"
export SWIFTC="/path/to/toolchain/usr/bin/swiftc"
export SWIFT_ANDROID_SDK="/path/to/swift-6.4.4-RELEASE_android.artifactbundle/swift-android"
"$SWIFT_ANDROID_SDK/scripts/setup-android-sdk.sh"
./gradlew :library:publishReleasePublicationToMavenLocal
```

The AAR is also at `library/build/outputs/aar/library-release.aar`. The native build uses the checked-in Opus source archive. It compiles the shared Swift source directories directly to avoid importing Apple-only binary frameworks. The Gradle publication here is local. There is no requirement for consumers to install a Swift toolchain when using the packaged artifact.

## Verify on an emulator

Select a single emulator explicitly and substitute its serial below. The tests use a local SIP peer and synthetic audio, without PBX credentials or microphone access.

```bash
./gradlew :library:lintRelease :library:assembleDebugAndroidTest
adb -s emulator-5554 install -r -t library/build/outputs/apk/androidTest/debug/library-debug-androidTest.apk
adb -s emulator-5554 shell am instrument -w com.sipkit.android.test/androidx.test.runner.AndroidJUnitRunner
```

Before deploying, check a trusted TLS registrar, your PBX's NAT behaviour, real microphone and earpiece audio, Bluetooth, background and locked-screen calls, Wi-Fi to mobile handover, and transfer codes with the intended server.

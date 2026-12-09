# ``SIPKitPhone``

Build a SIP calling endpoint with automatic SDP and RTP media ownership.

## Overview

Create a persistent ``SIPPhone`` on the main actor, select Opus, PCMU or PCMA, register, and observe its event stream. Keep the application's existing CallKit provider and PushKit reporting policy. Forward audio activation and deactivation; creating a call does not grant microphone ownership.

```swift
let phone = try SIPPhone(username: "1001", password: secret,
                         domain: "pbx.example.com", codec: .opus)
try await phone.register()
let id = try await phone.call("sip:1002@pbx.example.com")
```

Use an explicit CallKit UUID with call(_:id:) when starting a system call. Incoming calls arrive on events. Answer with answer(_:), observe active confirmation, and end with hangUp(_:). Await hold and DTMF operations before continuing a dependent action.

The repository's Docs directory contains installation, CallKit integration, codec configuration, API, networking, tests, troubleshooting and production qualification guides. SIPKit does not yet implement SRTP, ICE, SIP session timers or every PJSIP feature; match the deployment's requirements to the support matrix.

## Topics

### Endpoint

- ``SIPPhone``

### Configuration and events

- ``SIPPhoneAccount``
- ``SIPPhoneCodec``
- ``SIPPhoneCall``
- ``SIPPhoneEvent``

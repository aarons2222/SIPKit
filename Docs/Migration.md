# Migrating an existing PJSIP application

Keep the application's call-screen, directory, account workflows, push reporting and CallKit provider. Replace the SIP/media boundary. The reusable package contains no application UI or API account service.

1. Inventory every PJSIP call/account/transport type and every VoIP-manager extension, including termination, incoming delivery, hold/audio and registration recovery.
2. Preserve stable presentation UUIDs and map them to SIPClient/SIPPhone call UUIDs and wire dialog IDs. Replace borrowed C strings with owned Swift values.
3. Choose SIPPhone for new integrations, or keep the existing coordinator and use SIPClient plus RTPAudioSession. Consume events once. Expose synchronized snapshots only where legacy synchronous policies require them; never synchronously wait on an actor from main.
4. Translate incoming/outgoing/confirmed/ended events into existing policies. Preserve generation checks, push correlation, receipt-based ringing deadlines and coalesced system actions.
5. Route only focused media to the existing audio delegate. Complete hold changes after SDP results, stop capture on deactivation and retain microphone/route ownership with CallKit.
6. Retain PBX feature-code transfers with complete DTMF sequences. Do not assume SIP REFER is needed when the existing system uses feature codes.
7. Remove PJSIP archives/headers, bridging headers, C initialization shims, legacy wrapper dependencies and linker settings. Inspect the final binary as well as source references.
8. Re-run existing policy tests and new protocol/media tests, then validate real device/PBX scenarios before release.

The VIP VoIP integration uses a separate application-private adapter so that SIPKit itself remains reusable. Its code, credentials and private account APIs are not included in this public package. The package repository root contains Package.swift, Sources, Tests, Artifacts and documentation directly.

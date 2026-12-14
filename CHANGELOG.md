# Changelog

## Unreleased

### Added

- `NativeCallAudio` and `CallKitAudioController` now expose `onAudioError`. `SIPPhone` forwards fatal audio send errors and reports when automatic route recovery runs out of retries.
- The [SIPKitPhone guide](Sources/SIPKitPhone/SIPKitPhone.docc/SIPKitPhone.md) explains how to keep multiple accounts available for incoming calls and when to use a shared TLS connection.

### Changed

- Unanswered incoming calls now expire at the earlier of the INVITE expiry and `SIPAccount.inviteRingingTimeout` (180 seconds by default). An expired ringing call ends with reason `.cancelled` and SIP status 487.
- `SIPPhone.recoverConnection()` preserves incoming calls awaiting an answer or ACK on a connected flow. If the route still needs replacing, retry after the call connects or ends.
- Audio engine and player creation now wait until audio starts, so registration and ringing can run without opening audio hardware.
- `sipkit-probe call` waits for call teardown and reports media send and hang-up failures.

### Fixed

- A missing ACK after an incoming call was answered could cancel the BYE before it reached the peer. Ended calls no longer return a stale incoming offer.
- When a ringing response fails to send, a duplicate INVITE now receives the previous provisional response. A conflicting hold or resume request now reports that negotiation is in progress.
- Late incoming calls and voicemail notifications no longer reach an account during or after registration removal. A failed removal reports the failure and can be retried.
- Delayed INVITEs for earlier accounts could reach the current account after several rapid switches on a reused TLS connection.
- A registrar response that still listed a binding without an expiry could incorrectly confirm its removal.
- A cancelled outgoing call could occupy a call slot until the ringing timeout. Late and repeated failure responses now receive an ACK.
- Cancelling a dial during registration now prevents the INVITE. A failed ringing response can be retried, and immediate second-call failures restore focus to the previous live call.
- Quoted caller names containing angle brackets and Opus parameters with tabs or mixed-case keys now parse correctly.
- RTP loss concealment now fills only the missing samples when a gap is shorter than the previous frame.

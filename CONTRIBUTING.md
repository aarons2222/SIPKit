# Contributing

SIPKit is a Swift SIP/media implementation with a small official Opus dependency. Keep application UI, contact directories, API logins, APNs server logic and product-specific feature codes out of the reusable engine.

Before submitting a change, run swift test, the offline codec self-test and unsigned iOS/Simulator builds from Docs/Testing.md. Add a regression test for protocol/concurrency defects and actual codec/packet tests for media changes. A test that only repeats an implementation formula is not an independent interoperability check.

Preserve actor ownership and bounds. Foreign audio callbacks must be created outside actor-isolated contexts. No synchronous actor waits on main, unbounded packet queues, certificate bypasses, borrowed C packet data across tasks or optimistic hold success before negotiation.

For a codec change, cover payload mapping, clock rate, packet duration, resampling, loss, DTMF, RTCP and a real socket round trip. For signalling, cover duplicate/late messages, cancellation, timeouts, authentication and reentrancy at awaited writes. Update docs, support limits and the changelog with behavior changes.

Use non-production accounts. Do not commit SIP passwords, Authorization headers, test-account.local.json, certificates/private keys, push tokens or private captures. Keep Opus license/provenance with rebuilt artifacts. Contributions are submitted under the repository's MIT license; third-party components retain their own terms.

Describe the trigger, resulting behavior, validation and remaining limits in a pull request. Avoid claiming live PBX/device coverage from a controlled transport or Simulator test. Report vulnerabilities using SECURITY.md rather than attaching secrets or exploitation details to a public issue.

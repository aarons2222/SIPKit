# Security policy

SIPKit is pre-release. No released version currently has a declared long-term security-support period. Use an actively maintained revision and check compatibility with your deployment. See [testing with a PBX and iPhone](CONTRIBUTING.md#test-with-a-pbx-and-iphone).

For a suspected vulnerability, use the repository's private GitHub vulnerability reporting / security-advisory flow when enabled. If unavailable, open an issue asking for a private contact without including reproduction details or secrets. Do not publish credentials, SIP Authorization values, push tokens or personal call captures.

Useful reports identify the affected commit, component, impact, trust boundary, sanitized input, reproduction environment and a minimal test. Do not test against a third-party PBX or live account without authorization.

The default transport verifies certificates through the operating system. RTP/AVP media is not encrypted; SRTP/DTLS-SRTP and ICE are not implemented. Applications are responsible for account-secret storage, push correlation, entitlement configuration and deployment topology. A custom SIPTransport implementation supplies its own transport-security guarantees.

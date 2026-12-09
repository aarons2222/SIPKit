# Security policy

SIPKit is pre-release. No released version currently has a declared long-term security-support period. Use an actively maintained source revision and follow the production qualification gates before deployment.

For a suspected vulnerability, use the repository's private GitHub vulnerability reporting / security-advisory flow when enabled. If unavailable, open an issue asking for a private contact without including reproduction details or secrets. Do not publish credentials, SIP Authorization values, push tokens or personal call captures. Private reporting must be enabled by the repository owner after publication.

Useful reports identify the affected commit, component, impact, trust boundary, sanitized input, reproduction environment and a minimal test. Do not test against a third-party PBX or live account without authorization.

The default transport verifies certificates through the operating system. RTP/AVP media is not encrypted; SRTP/DTLS-SRTP and ICE are not implemented. Applications are responsible for account-secret storage, push correlation, entitlement configuration and deployment topology. A custom SIPTransport implementation supplies its own transport-security guarantees.

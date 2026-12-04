# Direct FIPS hosts on Mac (build 196)

Mac can connect to a canonical `http://npub….fips:port` NStack host without Nostr Browser. The existing system FIPS daemon must already be running with its mesh interface. Ambulando does not install, repair, restart, stop or take ownership of that shared daemon. HTTPS connections keep their existing transport.

In Connect, entering a host and choosing **Check service** explicitly approves that exact peer and port for the unlocked session. A workspace QR's transport picker and confirmation have the same effect. The descriptor must advertise that exact endpoint, transport peer and port under the existing `services[kind=tower].transports.fips` fields and advertise NIP-98. The transport peer identity is independent of `stack.tower_npub`, the NStack service signing identity. QR connections still require the fresh signed nonce proof, exact authorized workspace/app identity and membership checks before saving.

Saved connections approved by this account regain transport permission when its trusted-device session resumes or the account unlocks. Lock now, identity removal and disconnect close captured sockets and clear their permission; cached records and durable queues retain the established partition and access rules. Reconnect uses the existing bounded sync retries, event cursors and explicit Retry action. Background-only locked refresh cannot acquire a FIPS grant. Changing or losing the captured interface interrupts I/O; a daemon restart may need the connection retried after the interface becomes available again.

## Routing and identity boundary

`FipsEndpoint` accepts only the canonical HTTP authority. Its checksum-verified NIP-19 x-only peer public key determines `fd || SHA256(key)[0..<15]`, matching FIPS 0.5 source revision `80f8f965aa872296edbce84ade9949ece2596602`. Host aliases, credentials, invalid peers and unsupported schemes fail before transport delegation. iPhone still refuses FIPS origins.

`MacFipsTransport` requires exactly one active `utun` interface carrying a /128 `fd00::/8` local address. It captures that interface's name, index and complete local address. Each IPv6 TCP socket uses Darwin `IPV6_BOUND_IF` and connects only to the derived numeric peer address and selected port. It never resolves a host, consults a proxy, changes process-global routing, follows a redirect or retries another endpoint. Repeated interface checks and 250 ms bounded polls fence cancellation and interface replacement while the peer is silent. Socket operations and HTTP parsing run away from the main actor. The app's sandbox needs only its existing outgoing-network entitlement; no privileged daemon control socket is used.

This relies on the installed system FIPS interface for encrypted mesh transport. It does not attest the executable or inspect its private identity/configuration. A missing or ambiguous mesh interface fails with a visible explanation. Other software administering the same machine remains within the OS trust boundary. The app does not change shared network configuration to resolve an ambiguity.

NIP-98 remains above transport. Exact original URL, method, app header and body bytes are signed as before; the wire `Host` stays the original canonical FIPS authority. HTTP response framing is bounded, rejects ambiguous lengths and supports chunked or length-delimited bodies. SSE pulls bounded chunks on demand and cancellation shuts down its socket. Normal URLSession HTTP/SSE, avatar and background-transfer adapters refuse protected `.fips` aliases.

Files and chat storage use the existing signed NStack object/content routes over the selected peer. A FIPS connection never follows a presigned public-storage URL; upload uses the existing signed JSON fallback and its 8 MB limit. Public profile/avatars retain their independent user preference and HTTPS transport. In-app browser/WApp FIPS navigation and WebSockets are not implemented.

## Validation and parity

`FipsEndpointTests` covers address vectors, canonical authorities and alias refusal, descriptor peer/port binding, ordinary-adapter refusal, consent/revocation and HTTP framing. Its explicit `AMBULANDO_LIVE_FIPS_ORIGIN` opt-in checks the descriptor, signed discovery with the public test identity (zero memberships), denial of that identity's workspace stream and grant revocation. It does not establish a real member's workspace, stream or asset behavior.

The isolated Mac Test app accepts `-AmbulandoMacFipsCheck` with the same environment variable. It reads only the public descriptor through the production transport in the sandbox, checks selected transport binding and revocation, and exits. It never imports or uses a user's signing identity. Run it from a verified task-owned Test build; do not substitute the installed production app.

Keep local navigation performance checks in `mac-performance.md`: this transport changes no local store observations, query scheduling or data partitions. The installed app on Pete's MacBook requires his normal pull/build workflow; pushed source and build-host checks are separate evidence.

Pending parity: iPhone needs an approved native mesh integration and still rejects FIPS; browser feasibility is not established by this native implementation. Android's bundled engine and shared-provider support are delivered and verified separately on the originating feature task. No NStack endpoint, shared schema or server enum was added.

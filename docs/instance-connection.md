# Connecting a backend before choosing a workspace

Paste the NStack dashboard's connection code into Connect and choose Check service.
The app verifies its signature and canonical shape locally, then displays the
service identity and available routes. FIPS is initially selected when present;
HTTPS can be chosen explicitly when advertised. Verification uses only the chosen
route. A failed or denied request never switches routes.

Choose Verify backend and find workspaces to request a fresh public installation
identity proof. The proof binds the service, a new nonce, the exact original URL
and the current time. Only after verification does the existing core setup flow
list authorized workspaces. Choose or explicitly create a workspace, review the
app's exact storage changes and approve them separately. The connection code
conveys no membership, invitation, workspace choice or app consent.

Changing the code/route, cancelling or locking the identity invalidates pending
setup. Cancelling a submitted schema approval retains the existing durable
unknown-outcome rules; it does not undo a server operation. Existing workspace-v3
codes, raw addresses, saved connections, workspace partitions and queues retain
their original paths. New instance imports do not probe typed legacy APIs.

The frozen wire contract is `nstack:instance:v1:` with a 2200-byte complete-code
limit, Nostr kind 30383, d-tag `nstack-instance-connection-v1`, payload version 1.
The existing installation identity-proof kind 30384 is unchanged. Independent
producer JSON and QR fixtures and clock-bound tests live under the core tests'
`Fixtures/InstanceConnection` directory.

Mac supports pasted codes and QR images using its existing explicitly approved
native FIPS transport or HTTPS. Shared Swift parsing and the connection view also
exist for iPhone; FIPS remains unavailable there. Actual iPhone build/device
verification requires its installed SDK and is separate from Mac validation.

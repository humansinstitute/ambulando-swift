# Mac Routine execution authentication

## Agent Host installation proof

For `nostr-v1`, Agent Host owns a dedicated secp256k1 key in its encrypted
vault. The sandboxed desktop and host check each other's audit token, UID
and exact code hash on the Routine socket. The host only accepts typed requests.
It never returns a secret key or signs arbitrary client-supplied event templates.

## Workspace devices from Mac build 320

The manager authorises enrolment via NIP-98 at the workspace app's
`execution/devices` route. The installation signs the exact name, suite,
public key, fingerprint, action and single-use server challenge. The human
request and device proof cover the same intent. The challenge expires after
120 seconds. Refresh the directory after an uncertain response.

The helper signs each `execution/device` request with a fresh 32-byte nonce.
The wrapper intent contains `binding_id`, `nonce`, `manifest_sha256`, `path`
and `body`. The manifest digest comes from the Mac's reviewed v6 profile.
An unsupported manifest fails closed. The device event has kind 27236,
empty tags and the SHA-256 digest of recursively sorted compact UTF-8 JSON
`["nstack.device.v1",serviceNpub,workspaceID,appNpub,installationNpub,intent]`.
Enrolment and inner claim and complete proofs retain the
`nstack.execution.v1` domain with the human npub for enrolment and the
installation npub for workspace device transitions. Only enrolment includes
the suite. The host constructs each operation and never exposes a general
request signer to the desktop, agent or Fx helper.

A bound Routine claim includes `start_mode` set to `bound-v1` inside the
signed intent. NStack rejects older claims before consuming an admission.
Upgrade NStack and the assigned runner together. A confirmed start has no
expiry and cannot be renewed. The historical proof vectors below predate
this opt-in.

Remote manual requests persist a random source UUID before admission.
Retries reuse it for the same workspace, edition, inputs and posting choice
until NStack returns an occurrence ID. Recovery checks the original receipt
before considering a new signature. A changed assignment retires an unsent
answer locally and stops unconfirmed posts without replaying the agent.

Discovery, admissions, ledger queries, pinned input reads and inline results
use the device wrapper. The desktop reads human-visible history and reviews
proposals separately. The server checks current access on each device request.
The host resolves the exact agent in the reviewed edition, checks its local
binding and invokes only the approved tool-free steps. An absent grant,
revoked key or changed decision stops the run. A retry needs new signatures
and a current ledger head. The host retains the schedule cursor on failure.

## Legacy channel bindings

Older schedules lack the workspace-device marker. For these bindings the
executor signs the HTTP request, with a second installation proof over the
intent. Preserve the original pairing, decision, edition, start ID and history.
Never move a failed device request onto this route. See [setup and migration](routine-mac.md).
The live Mac adapter supports inline results only.

## Legacy P-256 proof

The provisioned XPC service signs the UTF-8 message in [the portable vectors](routine-proof-v2.json)
using ECDSA with SHA-256 once. Each vector contains a synthetic public key,
exact message, digest, derived replay ID, DER signature and four-field wire
proof. The claim exercises high S and leading-zero padding. Verify the
low-S P1363 signature over the message. Re-signing the same message yields
the same replay ID. The ID stays off the wire. The helper verifies the proof
before signing NIP-98 kind 27235 over POST, the fixed URL and the hash of
the exact JSON bytes containing that proof. Keep the body unchanged and forbid redirects. Do not persist or
automatically resend a signed request. Reconcile ambiguous results before
a new attempt. The local one-shot guard covers one object only. Tower
enforces proof and predecessor uniqueness, database time within 60 seconds,
occurrence uniqueness and live permissions.

## Staged publication

Use `publishPrepared` only
after an authenticated prepare or status response for the same reservation.
The trusted helper must independently match the original scope, occurrence,
object, byte count, digest and approval pins, check staging expiry and supply
the exact server `prepared_id` in its consent. While that ID is missing,
wait for preparation. Never fall back to legacy `publish`.

Verify the occurrence start and pin its ID as `previous_id`. Both
IDs enter the signed complete intent. A changed head requires fresh consent
and proof. No top-level `staged` flag belongs on complete. The offline signer
cannot establish server provenance from a UUID. Reservation lookup, transfer,
and reconciliation remain integration work. For ambiguous delivery
the server supports receipt recovery with the original proof. Resolve that
outcome before authorizing a new completion.

## Legacy hardware custody

[Nostr events](https://github.com/nostr-protocol/nips/blob/master/01.md)
use BIP340 on secp256k1. Apple's [Secure Enclave SecKey interface](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave)
supports NIST P-256. A wrapped software scalar would still be exposed to
the signing process. Use a dedicated helper-owned device-only key with privateKeyUsage,
restricted access and authenticated IPC. SecKey's ecdsaSignatureMessageX962SHA256
takes the message directly. Software P-256 keys are confined to synthetic tests.
Possession alone cannot attest hardware custody.

Before relying on execution, confirm server rollout and non-exporting custody. Verify device binding and key loss recovery on
hardware. The host disables interactive Keychain prompts. A presence prompt
cannot be assumed to succeed unattended. Verify [accessibility](https://developer.apple.com/documentation/security/item-attribute-keys-and-values)
and entitlements under the actual host signature before first unlock, while
locked, after sleep, and after reboot. If either signer is unavailable, stop
and reconcile on recovery. Never relax access controls to finish a run.

Run the offline tests from AmbulandoLocalAgent with
`swift test --filter RoutineAuthenticationTests`. They exercise synthetic
signatures and simulated ledger changes. Server acceptance, hardware custody
and unattended availability require independent validation.

## Mac custody acceptance gate

The service requires the Release desktop identifier, signing team and
user. Its own Keychain group must be isolated. A separate authenticated
socket connects the service and bundled host using kernel audit tokens
and the expected code hashes. HTTP control tokens cannot start a Routine.
An explicit launch pins the edition tree. The service reconstructs a
bounded claim/completion sequence and rejects unrelated subjects. Opening
Machine setup requests local key creation or reuse. Enrolment requires a
separate confirmation after independent fingerprint verification. The host
checks the live ledger and the server fences the write. A lost completion
reply triggers a scoped read of stored results.

Run the following only with separate permission on a disposable Mac account
and test namespace. Record OS, hardware, signed build, entitlement inspection,
public fingerprint and redacted outcomes. Stop on any unexpected success.

1. Use a signed helper with its own Data Protection Keychain group. Check
   the team and release Desktop identifier against the shipped binaries.
   Enforce the connection requirement before resume. Bind each accepted
   connection to a fresh helper session. Deny unsigned, debug, other-team,
   wrong-user, worker, Fx and disconnected peers before any key access.
   Confirm other processes cannot read the item. Check for prompts throughout.
2. Confirm launch and signing without a key create nothing.
   Open Machine setup concurrently and verify one installation key.
   Reopen after an interrupted reply and verify reuse. An unresolved
   creation reservation with no readable key must block generation. Verify token, accessibility, privateKeyUsage, group,
   persistence, non-sync and failed private export. Confirm lookup returns
   the expected attributes on this OS. Reject duplicates and substituted
   keys. Compare the full public fingerprint independently. Verify v2
   vectors and real signatures with a separate verifier.
3. Test unsupported hardware, locked screen, reboot before first unlock,
   lock after unlock, sleep during each signature and helper termination.
   Invalidate the epoch immediately on interruption. Require fresh verified
   authority and reconciliation on wake or restart. Confirm no stale output,
   UI prompt, background key creation, retry or alternate signer. An interrupted
   setup may leave an unbound item. Inspect it before any further action.
4. Withdraw consent, revoke the binding, cancel and change the assignment at
   every boundary. Confirm no request escapes. Remove the test key and
   verify work stops. Require separate revocation, fresh setup, independent
   enrolment and new approval for replacement. Destroy test material under
   the approved test procedure.
5. After separate actor and server validation, test with the window closed,
   sleep past a due time, then verify exactly one reconciled catch-up on the
   assigned Mac and preserved prior history. Start a watch explicitly in the unlocked app before sleeping. Hardware provenance cannot be inferred from a signature.

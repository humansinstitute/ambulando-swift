# Mac Routine execution authentication

Production is disabled. The helper has no installation key provider or live
execution route. Only debug builds can construct the offline authorization
object. The ordinary agent URL policy still rejects v5. No owner or vault
fallback is permitted.

## Current contract

Tower 6f32008 defines execution in docs/contract/execution-v1.md,
src/app-data/execution.ts and execution.sql. The helper accepts only claim,
renew and complete. The custodian handles enrolment separately and must
independently compare SHA-256 of the raw 32-byte x-only installation public
key. The executor must be a distinct member. The installation cannot reuse
an actor key. The custodian cannot self-grant reviewer authority.

A future integration must source the trusted origin, service, workspace,
app, channel, identities, approved snapshot digest, edition row and decision
pins from verified state. Resolve the binding to the actual helper actor.
Recheck this authority and the ledger head throughout signing. Map only
assignment or completion to ready, and only unexpired claim or renewal to
leased. Deny missing, uncertain, cancelled or revoked state. Never infer
authority from a run row. The offline harness supplies these inputs.

The device signs a kind 27236 event committing to the exact intent and
executor. The helper verifies it before signing kind 27235 over POST, the
fixed execution URL and the hash of the exact JSON bytes containing that
proof. Keep the body unchanged and forbid redirects. Do not persist or
automatically resend a signed request. Reconcile ambiguous results before
a new attempt. The local one-shot guard covers one object only. Tower
enforces proof and predecessor uniqueness, database time within 60 seconds,
120-second leases, occurrence uniqueness and live permissions.

## Custody gate

[Nostr events](https://github.com/nostr-protocol/nips/blob/master/01.md)
use BIP340 on secp256k1. Apple's [Secure Enclave SecKey interface](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave)
supports NIST P-256. A wrapped software scalar would still be exposed to
the signing process. The detached synthetic P-256 test demonstrates only
local signing and verification. It defines no network representation.

Before enabling production, jointly review compatible non-exporting custody
and server verification. Verify device binding and key loss recovery on
hardware. The host disables interactive Keychain prompts. A presence prompt
cannot be assumed to succeed unattended. Verify [accessibility](https://developer.apple.com/documentation/security/item-attribute-keys-and-values)
and entitlements under the actual host signature before first unlock, while
locked, after sleep, and after reboot. If either signer is unavailable, stop
and reconcile on recovery. Never relax access controls to keep a lease.

Run the offline tests from AmbulandoLocalAgent with
`swift test --filter RoutineAuthenticationTests`. They exercise synthetic
signatures and simulated ledger changes. Server acceptance, hardware custody
and unattended availability require independent validation.

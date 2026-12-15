# Mac Routine execution authentication

Production is disabled. The helper has no installation key provider or live
execution route. Only debug builds can construct the offline authorization
object. The ordinary agent URL policy still rejects v5. No owner or vault
fallback is permitted.

## Current contract

NStack 6f32008 defines the legacy execution ledger. f4b2729 adds
multipart publication. The Swift offline policy targets the additive
`p256-sha256-v2` contract only. An absent suite identifies legacy enrolment
on the server and is ineligible here. Never retry with v1 on rejection.
A custodian must independently compare the suite, scope, executor and
full SHA-256 fingerprint of the uncompressed 65-byte SEC1 public key.
The custodian cannot self-grant reviewer authority.

A future integration must source the trusted origin, service, workspace,
app, channel, identities, approved snapshot digest, edition row and decision
pins from verified state. Resolve the binding to the actual helper actor.
Recheck this authority and the ledger head throughout signing. Map only
assignment or completion to ready, and only unexpired claim or renewal to
leased. Deny missing, uncertain, cancelled or revoked state. Never infer
authority from a run row. The offline harness supplies these inputs.

Require explicit local consent matching the authority, operation and
occurrence before either signature and again before returning. POST only
to the pinned app's `execution` for claim, renew and complete, or
`execution/storage` for final multipart completion. No preliminary uploads,
administration, arbitrary request signing or changes to the GET reader.

The device signs the UTF-8 message in [the portable vectors](routine-proof-v2.json)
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
120-second leases, occurrence uniqueness and live permissions.

## Custody gate

[Nostr events](https://github.com/nostr-protocol/nips/blob/master/01.md)
use BIP340 on secp256k1. Apple's [Secure Enclave SecKey interface](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave)
supports NIST P-256. A wrapped software scalar would still be exposed to
the signing process. Use a dedicated helper-owned device-only key with privateKeyUsage,
restricted access and authenticated IPC. SecKey's ecdsaSignatureMessageX962SHA256
takes the message directly. Software keys are confined to synthetic tests.
Possession alone cannot attest hardware custody.

Before enabling production, confirm server rollout and non-exporting custody. Verify device binding and key loss recovery on
hardware. The host disables interactive Keychain prompts. A presence prompt
cannot be assumed to succeed unattended. Verify [accessibility](https://developer.apple.com/documentation/security/item-attribute-keys-and-values)
and entitlements under the actual host signature before first unlock, while
locked, after sleep, and after reboot. If either signer is unavailable, stop
and reconcile on recovery. Never relax access controls to keep a lease.

Run the offline tests from AmbulandoLocalAgent with
`swift test --filter RoutineAuthenticationTests`. They exercise synthetic
signatures and simulated ledger changes. Server acceptance, hardware custody
and unattended availability require independent validation.

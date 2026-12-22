# Managing an existing agent from another Mac

The home Mac must have the app unlocked, the helper running and an active enrolment for the account. The remote Mac needs the same account, origin, enabled workspace and application. The switcher changes focus. A home is identified by its agent public key and the SHA-256 of the installation device ID. Multiple reported homes block editing. A roster row alone gives no authority.

Overview edits the public profile, HTTPS picture and private instructions. A save signs the exact change. The helper merges the metadata and signs kind 0 locally. Task setup reads the instructions from the encrypted receipt. No public relay publication is part of this protocol. Start and Stop persist the desired state independently of the Mac app's mailbox poller. A running app can therefore deliver Start after Stop.

Access shows the enrolled workspace's trusted authors, existing folders and internet expiry. Commands can add a verified workspace member, remove a non-owner author, grant an existing accessible directory under the host user’s home, reduce or remove folder grants and set internet mode. Workspace enrolment still requires the home Mac. Activity shows up to ten recent job statuses scoped to the binding. Advanced reports runtime and credential availability, offers installed CLI choices, managed models from recent confirmed reports under existing spending authority, and a return to interactive approvals. It does not grant spending authority. Finder, login items, OS permissions, credential entry, key recovery and helper installation remain local.

## Transport and authentication

Use NIP-98 on the existing private-records route `/api/v4/user/private/ambulando-agents-v3`. PUT the key with decimal-string `expected_revision` equal to the signed record revision minus one and `ciphertext` containing NIP-44 owner-to-self encryption of the JSON Nostr event. Read every page. Require exact readback. The durable encrypted draft stays queued until the same event ID is read back. A different editor winning CAS requires explicit review. Never silently re-sign a draft. Signed records are private, never relay events.

The only tag is `[["protocol","org.ambulando.management.v1"]]` and kind is 4279619. Verify the NIP-01 signature before interpreting the content. The first twelve entries of the UTF-8 JSON string array are operation, normalized origin, namespace, owner hex, host hex, agent hex, workspace ID, workspace application npub, canonical positive decimal record revision, base digest, lowercase UUID request, status. The host derives its target from the local registry, identity, encrypted receipt and enabled owner-first enrolment. The client matches the agent against its account roster and the workspace against enabled local boundaries. Signing time uses Unix seconds. Commands use status `pending`. Agent receipts use `online` with an empty request or echo the request with `applied`, `conflict` or `rejected`. A successful upload alone never establishes application.

| Slot | Operation | Signer | Final five strings |
| --- | --- | --- | --- |
| p_ | profile | owner | name, display name, about, instructions, HTTPS picture or empty |
| s_ | snapshot | agent | same fields as profile |
| c_ | control | owner | action, argument, subject, empty, empty |
| r_ | runtime | agent | empty, empty, empty, runtime JSON, empty |

Append the first 60 lowercase hex characters of SHA-256 over UTF-8 agent hex for owner slots and host hex concatenated with agent hex for agent slots. Each slot has its own CAS sequence. Profile commands expire after 86400 seconds, controls after 180. Compare profile edits against the signed s_ base and control edits against the r_ base. Persist replay counters, request and status in the sealed helper receipt in the same transaction as the local change. Re-read after lifecycle actions. Recover an interrupted receipt publication by asking the helper for current state.

| Action | Argument | Subject |
| --- | --- | --- |
| start, stop, ask | empty | empty |
| internet | off, 24h, 7d, always | empty |
| cli | installed CLI identifier | empty |
| model | confirmed managed model ID | empty |
| addAuthor, removeAuthor | verified member or existing non-owner npub | empty |
| folder | read_only, read_write or remove | existing canonical path |

The runtime JSON is the allowlisted ManagementRuntime projection. The models array contains available managed identifiers. Job statuses contain no prompt, output or logs. No private keys, vault data, provider credentials, memory or file contents belong in these records. Never enter credentials in text fields.

[Cross-client fixtures](fixtures/agents/ambulando-agents-v3.json) use a synthetic application identifier and fixed clock. At 1700000001 verify all five event signatures, parse the exact target and match the request. Reject a modified string, another application, a lower or repeated revision, a mismatched signer and an expired command. The profile and control examples illustrate independent sequences.

## Compatibility and verification

The Mac still uses v2 for roster discovery and separate spending operations. Older profile drafts cannot authorize v3 changes. A Mac with a previous helper must update before managing an existing agent. Ordinary edition edits and promotion are blocked on this Mac path. Creation retains its existing approval path.

The account loop stores encrypted snapshots in SQLite under the existing origin and owner mailbox directory. The pending row is both the local edit and the durable outbox entry. Each read validates its signed workspace and app against the enabled local boundaries. Live namespace acceptance, cross-device interoperability and end-to-end membership revocation require separate verification. Use the offline Mac fixture with synthetic identities and temporary helper state. Never test changes on a person's active agent.

## Boundary between storage and host authority

At NStack revision `1f32b21`, `docs/contract/account-private-records.md` (introduced in `01e9f8b`) explicitly warns against including permission changes. The warning is broad and gives no exception for host controls. The server implementation enforces a transport contract. In `src/routes/private-records.ts` it verifies direct NIP-98, the mutation payload, key and namespace syntax, CAS revision and NIP-44 framing. In `src/services/private-records.ts` it reads and conditionally writes only `account_private_records` under the signer's npub. It cannot inspect the encrypted action. Transport acceptance confers no permission to perform an action. The older guidance has not been revised by this client change.

V3 carries explicit owner-signed requests to change local agent settings. Internet, folder and trusted-author commands **do change local permissions**. They have no effect on NStack workspace membership, ACLs, row access, group grants or encryption keys. The home app checks live membership through its existing workspace client. The helper checks the pinned local owner, exact enabled binding, target, signer, freshness, revision and base. A role, delegate edition, private-record PUT, machine registration or stored projection cannot authorize an operation by itself. The app never translates a legacy profile or cached server permission into a signed control.

The control vocabulary has no credential, key export, billing, spend approval, renewal or payer operation. Model changes require existing valid spending authority and a recently confirmed model. Future tasks can consume that existing authority. Legacy spending and provider credential mechanisms are separate and do not use the v3 command path. A new workspace requires its own membership and group confirmation, E1 key checks and subscription establishment. Removing a workspace requires subscription revocation and recovery on interruption. Neither can be inferred from a signature targeting another workspace.

# Account agents on Mac

For build 419 and later see [signed management v3](agent-management-v3.md). The following describes the earlier v2 profile flow and the roster and spending records still used for compatibility.

Agents shows one row per agent public key. Rows merge three local sources: agents verified by this Mac's helper, account agents read from private records for the selected NStack origin and account, and agents installed in the current workspace. Use the **Show** menu to choose **All**, **Mine**, **This device** or **Workspace**. Search matches names, about text, machines and workspace capabilities. Each row shows the existing avatar (HTTPS only), status and sources (`This Mac`, host machine, `Mine`, `Workspace`). The list renders cached records first. Network work runs in the account sync loop.

The detail shows **Overview**, **Access**, **Activity** and **Advanced** according to authority and capability. Overview and Advanced are always available. Access and Activity require a linked local agent or a workspace installation. Workspace Access lists the capabilities granted by the workspace and its Autopilot connection. It also includes the inbox-update permission for fresh workspaces. Removing an agent from a workspace removes only its workspace row and access. Its account profile and local settings stay unchanged.

An unlocked Mac app polls the selected account every 15 seconds. It publishes a heartbeat every 60 seconds while the helper is reachable. After 180 seconds without a heartbeat the host appears offline. Closing the app, locking the account or changing service stops that account's work and clears the roster. The helper never receives the account secret. It seals instructions and receipts with AES-GCM using a per-agent key in the encrypted helper vault. The local profile remains the agent's locally signed kind-0 metadata.

## Ownership and settings

An enrolment must belong to the same agent and list the account first among trusted authors. All enrolments must agree on that owner, and one must match the selected service. An agent without enrolments requires **Link to my account** on the host Mac. Once recorded, the local binding cannot be replaced through sync. Workspace membership, other trusted authors and workspace identity grant no account editing authority.

Profile edits can change only name, display name, about and instructions. Keep credentials out of these fields; secret-shaped values are refused. The helper merges the profile into local metadata, preserves the picture and every other field, and signs it locally. Nothing is published to public relays. Instructions are prepended to new tasks. An edit cannot change provider, model, keys, folders, internet access or trusted authors.

## Private records v2

Namespace `ambulando-agents-v2` at `/api/v4/user/private/ambulando-agents-v2`. It uses the same NIP-98 signing, NIP-44 v2 self-encryption, paging and `expected_revision` compare-and-set as v1. Plaintext is the existing `AccountAgent` JSON with the v1 fields and types unchanged and `v = 1`. Hosts supporting owner spending also use the optional fields below.

| Slot | Key | Written by | Meaning |
| --- | --- | --- | --- |
| Host snapshot and receipt | `s_` + first 60 lowercase hex of SHA-256(UTF-8 host hex + agent hex) | Host Mac | Verified host binding, current profile, base, and `status` `online`, `offline`, `applied`, `conflict` or `rejected` with the echoed `request` |
| Desired profile | `p_` + first 60 lowercase hex of SHA-256(UTF-8 lowercase agent hex) | Owner clients | One per agent. `status = pending`, a fresh `request` UUID, `base` from the target `s_`, and `host` naming the target host |

Host ID is SHA-256 of the persisted device ID; agent ID is its public key hex. Interoperability vectors live in [fixtures/agents/ambulando-agents-v2.json](fixtures/agents/ambulando-agents-v2.json). Swift tests consume these vectors, and Android and web tests should use them as well.

- **Support signal:** the host creates the initial `s_` only once its helper reports a separate v2 revision counter. `p_` appears on the first edit. A `p_` never duplicates per host.
- **Edit authority:** a client offers editing only when exactly one verified `s_` for the agent exists in a fresh or cached v2 read, the host has not withdrawn it (`status = offline`), no earlier edit awaits a receipt and no legacy draft needs review. Without a v2 read or cache, v1 editing is not offered either.
- **Status:** **Pending** applies until the target host's `s_` echoes the `p_` request. A receipt then shows **Up to date**, **Conflict** for `conflict`, or **Failed** for `rejected`. **Conflict** also applies when another editor took the revision first or the `p_` targets a host that no longer reports the agent. Conflicts never overwrite. Review shows the current host profile and can load the conflicting fields into a new draft.
- **Withdrawal and stale bindings:** after a complete verified helper read, a host writes `offline` to its `s_` for agents it no longer runs for this account. A host applies a `p_` only when `host` and `agent` match its own binding. Failed or partial verification never withdraws a host.
- **Partitioning:** cache and queued ciphertext are partitioned by origin, namespace and account. v1 and v2 never share local files.

## Migration from v1

v1 (`ambulando-agents-v1`, per-host `s_` and `e_`) remains a read fallback for hosts that have not upgraded. A row from v1 is labelled as using the previous record format.

- **Revision namespaces:** v1 `e_` and v2 `p_` revisions both start at 1. The helper receipt keeps separate counters, requests and results for each namespace. A helper that has applied v1 revision 5 still applies v2 revision 1. Receipts sealed by earlier helpers decode with a zero v2 counter.
- **Host move:** in the first poll with v2 support, the host still applies any pending v1 edit through the base check. It then moves to v2. It never creates a v1 slot for an agent that has none. An existing v1 snapshot is marked `offline` once, so old clients see that the host is no longer live.
- **Old Mac clients:** old clients can still write `e_`. After migration the helper records `rejected` without applying it. The host echoes that request in the v1 `s_`, so the old client stops showing the edit as pending. Desired v2 settings are unchanged.
- **Local v1 drafts:** v1 drafts queued on this Mac are delivered only while no v2 host is known for the agent. Otherwise they stay local. The agent shows **Conflict**, and editing stays blocked until **Review as new edit** or **Discard**. Reviewing seeds a new v2 draft. The v1 draft is removed only after the v2 draft is saved durably. Nothing is converted or written to both namespaces automatically.

## Delivery and offline behaviour

An editor freezes the host base and next `p_` revision when it opens. The local queue stores the sealed draft and a fresh request UUID before delivery. Each pass reads every page of both namespaces, with v2 first, before sending. A lost response is recognised on readback by its request. Competing writes remain conflicts until the local draft is discarded. A delivered draft remains **Pending** until the host receipt arrives. The helper compares base, profile event, instructions and generation inside one SQLite transaction. It stores the result and receipt together, so a replayed revision cannot apply twice.

## Checking a local agent on Mac

A successful connection only establishes that the helper answers. Before showing local controls, the app verifies the signed-in account against each agent. A local row must match both the helper record ID and the verified public key. If verification fails, check the selected account and service, unlock the original login Keychain and choose **Retry verification**. Retrying cannot supply missing keys or bypass access checks. If the helper cannot start, see [helper vault recovery](mac-local-agent.md#helper-vault-recovery). Keep original agent folders, database and Keychain entries in place.

## Checks

- `cd AmbulandoCore && swift test --filter AgentMailbox` covers v1 mailbox behaviour and v2 interoperability vectors. It also covers the offline, reconnect and pending path, conflicting editors, gated legacy drafts, partitioning, locking, roster guards and unified merge, filters and sections.
- `cd AmbulandoLocalAgent && swift test --filter LocalAgentProfileTests` covers helper ownership, conflict, replay, the v1/v2 revision namespace, the legacy edit gate after migration and decoding of receipts sealed before v2.
- Build `AmbulandoMacTest`. Copy `Ambulando Test` and `Ambulando Test.debug.dylib` to a scratch folder, sign them ad hoc, and run `-AmbulandoMacAccountAgentsCheck -AmbulandoMailboxFixture`. The offline check uses a namespaced in-memory service and a real loopback helper with in-memory secrets. It covers host migration from an existing v1 snapshot, absence of new v1 slots, an old client edit being rejected without applying, and helper verification failures that do not withdraw. It also covers unchanged polls during resizing without invalidating the unified roster, pending without host, acknowledgement and profile readback, stale editor conflict, withdrawal blocking edits, and clearing on sign-out.
- The optional live variant (`AMBULANDO_TEST_PRIVATE_ORIGIN`) uses a disposable signer and synthetic settings. The contract has no delete operation, so the service retains the opaque slots.

The checks do not exercise an installed login item, the production Keychain or a live NStack instance. Android, web and iPhone parity is tracked on the feature task.

## Owner spending over the v2 mailbox

The selected account’s unlocked Mac host publishes an optional `spending` object on the existing encrypted `s_` snapshot for a linked managed agent in the selected workspace. Its fields are `payer` (owner hex), `state` (off, active, expired, revoked, insufficient_credit or unknown), `authority` (64 lowercase hex), optional `duration` in seconds, optional `expiresAt` in Unix seconds and optional `request` (last applied spending UUID). A missing object means that the host does not currently advertise support. An absent duration never means forever. A displayed status is advisory. Execution checks the relay again.

An owner client targeting a single current host uses the normal revisioned `p_` slot with a fresh pending envelope copied from the snapshot. Include `spendingRequest` with numeric `v = 1`, matching `owner`, `host`, `agent`, `request`, decimal string `revision`, `payer` equal to owner, snapshot `authority`, `createdAt` in Unix seconds, `action` and numeric `duration`. Approve uses `approve` and 86400, 604800, 1814400 or 0 for explicit forever. Renew uses `renew` with the existing term. Revoke uses `revoke` with 0. Do not overwrite a pending profile change. Profile drafts strip both spending fields. Spending requests never apply profile text.

The host checks the encrypted envelope, owner receipt, current profile base, workspace, agent and enrollment authority. Requests must be less than 180 seconds old. Timed permission begins at request creation. The helper conditionally replaces the expected provider and records the revision, receipt and a fresh authority generation together. The next snapshot echoes the request inside `spending`. The outer receipt continues to describe profile edits. Wait for the spending receipt and check the new state before reporting success. Revocation is enforced locally even if the relay cannot confirm withdrawal.

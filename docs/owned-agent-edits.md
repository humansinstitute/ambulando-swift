# Account agents on Mac

Choose **Agents → My agents** for private account snapshots. Select a row and use **Overview → Edit** to edit it inline. An unlocked Mac app polls the selected account’s NStack origin every 15 seconds and publishes a heartbeat every 60 seconds while the helper is reachable. Each row uses the service snapshot timestamp. After 180 seconds without a heartbeat the host appears offline. Closing the app, locking the account or changing service stops that account’s work. The helper never receives the account secret. It seals its instructions and receipt with AES-GCM using a separate device-only Keychain key per agent. The existing local profile remains the agent’s signed kind-0 metadata.

## Ownership and settings

An existing enrolment must belong to the same agent and list the account first among trusted authors. All enrolments must agree on that owner and one must match the selected service. An agent without enrolments requires **Link to my account** on the host Mac. Once recorded, the local binding cannot be replaced through sync. Other trusted authors and workspace members have no account editing authority.

Only name, display name, about and instructions can change. Keep credentials out of these fields. The helper merges the profile into locally stored metadata, preserves the picture and other fields, and signs it locally. This path does not publish to public relays. Instructions are prepended to new tasks in both runners. An edit cannot change provider, model, keys, folders, internet access or trusted authors.

## Private records

The Mac uses direct NIP-98 requests to the account-private records API with namespace `ambulando-agents-v1`. The legacy signed array in OwnedAgentEdit is a prototype and is never sent. A slot begins with `s_` for a heartbeat or `e_` for an edit and ends with the first 60 lowercase hex characters of SHA-256 over the concatenated host and agent hex strings. The Mac host ID is SHA-256 of the persisted device ID. The agent ID is its existing public key.

Each slot holds a self-encrypted NIP-44 v2 UTF-8 object carrying v, owner, key, revision, host, agent, name, displayName, about, instructions, base, status, request and machine. The decimal string revision must match the service record. Local cache and queued ciphertext are partitioned by origin, namespace and account. No workspace key or plaintext fallback is used.

An editor freezes the snapshot base and next edit revision when it opens. The local queue stores a fresh request UUID before attempting delivery. Every pass reads all pages before sending. After a lost response the same request is recognised on readback. A competing write stays in conflict until the local draft is discarded. A successful upload remains pending until the host echoes the request. The helper compares the base against the local profile event, instructions and generation inside a SQLite transaction. It stores the result and receipt together. Replayed revisions cannot apply twice. A local change leaves the host settings intact and returns conflict. Review shows the current profile first and offers to load the conflicting fields into a new draft.

## Checks

Run the Swift package tests filtered to AgentMailboxTests and LocalAgentProfileTests. The optional live test uses a disposable signer and synthetic settings when AMBULANDO_TEST_PRIVATE_ORIGIN is set to an authorised test origin. That service retains two opaque slots because the contract has no delete operation.

Run a standalone, ad hoc signed copy of the Mac Test executable alongside its debug dylib with `-AmbulandoMacAccountAgentsCheck -AmbulandoMailboxFixture` for an offline check with an in-memory transport. The embedded test host needs the same home directory access as the standalone helper. The sandboxed app cannot run this particular fixture in-process.

For a full Debug smoke check, set the same test origin and run the built Mac executable with `-AmbulandoMacAccountAgentsCheck`. The check uses temporary storage, two mailbox clients, a real loopback helper with in-memory secrets and a SwiftUI roster. It verifies pending delivery with the host absent, helper profile readback, acknowledgement, stale editor conflict and clearing the roster on sign-out. It does not exercise an installed login item or production Keychain.

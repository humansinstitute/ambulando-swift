# Remote agent approvals on Mac and iPhone

The owner opens **Agents → Agent approvals** in the selected workspace. This is an online command surface. A refresh reads the signed workspace's event history. A decision references the exact displayed event ID and revision. After a lost response, refresh before acting again. Requesting changes requires feedback and a new, complete proposal. Approval can be revoked until the target claims it.

A target Mac must be enrolled in Routines, signed in as the owner, and offered for drafts. Separately enable **Allow agents approved on other devices** on that Mac. The setting belongs to the local workspace boundary and machine binding. Withdrawing the offer clears it. The helper must be updated with the app. The owner signature authorizes a claim. It does not attest to a machine key. The owner session checks the current device fingerprint, offer and Chief of Staff, and accepts recovery only for its own journaled claim.

The helper accepts existing directories beneath the user's `~/Ambulando Remote/` directory. Use the absolute canonical path, with no symlink components. Include the working directory as an explicit folder grant. Each created agent also gets its own private home and local identity. The encrypted host vault holds the working directory and private instructions. Do not put credentials in proposals, feedback or status messages. Workspace proposal readers can see the instructions.

For Codex and Claude Code, model ID `default` explicitly selects the installed CLI default. A named model must be advertised and supported by the adapter. No model substitution or automatic spending approval is permitted. Internet-off may prevent a network-dependent CLI from completing a turn.

## Storage and recovery

The native candidate uses the canonical version 8 manifest with version set to 9 and NStack's exact `docs/contract/agent_remote_events.json` added under `tables.agent_remote_events`. The SHA-256 of the canonical manifest must match `RemoteAgentStorage.digest`. Require a guarded NStack server and a fresh empty event table before activating storage. Provisioning and schema installation are separate operations. These commands are disabled for encrypted workspaces until a protected event contract exists.

Only a claim that is still the chain head can trigger local provisioning. The local journal records the claim ID before sending and the outcome before reporting. A lost acknowledgement retries the same event. An interrupted creation resumes by definition ID and claim with the original identity. Never transfer claims between machines or delete the journal to retry a failed setup. Inspect the local binding and settings after a terminal failure. Legacy editions and local Autopilot approvals cannot stand in for a remote claim.

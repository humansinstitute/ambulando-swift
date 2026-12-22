# Remote agent approvals on Mac and iPhone

The owner opens **Agents → Agent approvals** in the selected workspace. This is an online command surface. A refresh reads the signed workspace's event history. A decision references the exact displayed event ID and revision. After a lost response, refresh before acting again. Requesting changes requires feedback and a new, complete proposal. Approval can be revoked until the target claims it.

A target Mac must be enrolled in Routines, signed in as the owner, and offered for drafts. The machine offer authorizes the Chief of Staff to draft only. On the target Mac, open **Agents** and enable **Allow agents approved on other devices** once for this workspace. An existing matching local hosting permission is reused. The setting belongs to the local workspace boundary and machine binding. Withdrawing the offer clears it. The helper must be updated with the app. The owner signature authorizes a claim. It does not attest to a machine key. The owner session checks the current device fingerprint, offer and Chief of Staff, and accepts recovery only for its own journaled claim.

For an existing project elsewhere, choose **Authorize project for remote agents…** on the target Mac before approval. Select the exact project directory. This allows future approved agents in this workspace on this binding to request read or write access there. Repeat the picker for each project. The previous single selection is retained on the same binding. **Remove** withdraws one selection for future launches. Turning hosting off clears all selections. Existing agents keep their own grants. Another agent’s folder grant, a routine execution permission and filesystem access alone confer no permission to provision a new agent.

For each launch the helper accepts one exact selected project requested by the approved proposal and existing directories beneath `~/Ambulando Remote/`. Selecting a project does not authorize sibling, child or parent grants. Use the absolute canonical path, with no symlink components. Include the working directory as an explicit folder grant. Each created agent also gets its own private home and local identity. The encrypted host vault holds the working directory and private instructions. Do not put credentials in proposals, feedback or status messages. Workspace proposal readers can see the instructions.

For Codex and Claude Code, model ID `default` explicitly selects the installed CLI default. A named model must be advertised and supported by the adapter. No model substitution or automatic spending approval is permitted. Internet-off may prevent a network-dependent CLI from completing a turn.

## Legacy drafts

The Mac Agents landing page counts waiting v9 proposals independently of the target helper. Unavailable approvals mean the read failed or the workspace lacks the required profile. Only a successful read can show zero waiting. A delegated v7 creation without a terminal status appears separately. It has no signed remote working directory and briefing. Do not copy, adopt or resubmit it. In Mac **Agents**, the owner can choose **Retire draft…** and verify the workspace, agent, edition and target before confirming. This appends an owner rejection to agent_status and preserves the original edition. If confirmation fails, refresh before retrying.

The original agent ID remains reserved. A distinct signed proposal may reuse the name on that target after verified retirement. Another edition, an applied identity or a conflicting status keeps the name reserved. Review the new briefing, project and permissions in **Agent approvals**. Retirement grants no approval.

## Storage and recovery

In **Settings → NStack Schema**, an owner starting at verified version 7 must approve version 8 first. After the installed checksum refreshes, review and approve version 9 separately. A different version 8 checksum blocks the upgrade. Confirm version 9 under applied versions before opening remote approvals.

The native candidate uses the canonical version 8 manifest with version set to 9 and NStack's exact `docs/contract/agent_remote_events.json` added under `tables.agent_remote_events`. The SHA-256 of the canonical manifest must match `RemoteAgentStorage.digest`. Require a guarded NStack server and a fresh empty event table before activating storage. Provisioning and schema installation are separate operations. These commands are disabled for encrypted workspaces until a protected event contract exists.

Only a claim that is still the chain head can trigger local provisioning. The local journal records the claim ID before sending and the outcome before reporting. A lost acknowledgement retries the same event. An interrupted creation resumes by definition ID and claim with the original identity. Never transfer claims between machines or delete the journal to retry a failed setup. Inspect the local binding and settings after a terminal failure. Legacy editions and local Autopilot approvals cannot stand in for a remote claim.

The Mac refreshes the machine offer timestamp from a new signed model report after ten minutes even when models are unchanged. A refresh preserves the owner’s offer choice. A recent offer alone does not confirm that hosting is enabled or that a project is authorized.

## Troubleshooting an unavailable approval list

If both the Agents summary and the approval sheet report unavailable, check the signed transport as well as the workspace profile. The v9 reader queries `agent_remote_events` by POST. Decisions and host events append by POST to a fresh lowercase UUID row. Neither operation belongs in the v7 manifest. Run `swift test --package-path AmbulandoCore --filter RemoteReviewTests` to exercise the reader through the signing path with a local stub.

An exact owner rejection with reason `legacy_draft_retired` removes the matching unsigned draft from the pending list. It leaves the edition in history. A signed proposal with the same name has its own agent ID and remains independently reviewable.

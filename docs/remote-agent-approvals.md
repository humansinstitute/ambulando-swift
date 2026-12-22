# Remote agent approvals on Mac and iPhone

The owner opens **Agents → Agent approvals** in the selected workspace. This is an online command surface. A refresh reads the signed workspace's event history. A decision references the exact displayed event ID and revision. After a lost response, refresh before acting again. Requesting changes requires feedback and a new, complete proposal. Approval can be revoked until the target claims it.

An enrolled Mac signed in as the workspace owner has one **Remote agent setup** switch in Agents. A matching existing hosting opt-in carries forward. A draft-only offer without local hosting permission stays disabled for setup. Switching off removes local hosting permission for this workspace before withdrawing the offer.

The Chief of Staff drafts the agent. The owner approves the exact revision, including the working folder and access modes. The target checks its current binding, device fingerprint, owner, proposer, model and offer. It uses the approved working folder directly without a project picker. Include that canonical directory explicitly in the folder list. Additional folders must be inside `~/Ambulando Remote/`. Symlinks and traversal are refused. No parent or sibling permission is inferred.

Each created agent also gets its own private home and local identity. The encrypted host vault holds the working directory and private instructions. Do not put credentials in proposals, feedback or status messages. Workspace proposal readers can see the instructions.

For Codex and Claude Code, model ID `default` explicitly selects the installed CLI default. A named model must be advertised and supported by the adapter. No model substitution or automatic spending approval is permitted. Internet-off may prevent a network-dependent CLI from completing a turn.

## Legacy drafts

The Mac Agents landing page counts waiting v9 proposals independently of the target helper. Unavailable approvals mean the read failed or the workspace lacks the required profile. Only a successful read can show zero waiting. A delegated v7 creation without a terminal status appears separately. It has no signed remote working directory and briefing. Do not copy, adopt or resubmit it. In Mac **Agents**, the owner can choose **Retire draft…** and verify the workspace, agent, edition and target before confirming. This appends an owner rejection to agent_status and preserves the original edition. If confirmation fails, refresh before retrying.

The original agent ID remains reserved. A distinct signed proposal may reuse the name on that target after verified retirement. Another edition, an applied identity or a conflicting status keeps the name reserved. Review the new briefing, project and permissions in **Agent approvals**. Retirement grants no approval.

## Storage and recovery

In **Settings → NStack Schema**, an owner starting at verified version 7 must approve version 8 first. After the installed checksum refreshes, review and approve version 9 separately. A different version 8 checksum blocks the upgrade. Confirm version 9 under applied versions before opening remote approvals.

The native candidate uses the canonical version 8 manifest with version set to 9 and NStack's exact `docs/contract/agent_remote_events.json` added under `tables.agent_remote_events`. The SHA-256 of the canonical manifest must match `RemoteAgentStorage.digest`. Require a guarded NStack server and a fresh empty event table before activating storage. Provisioning and schema installation are separate operations. These commands are disabled for encrypted workspaces until a protected event contract exists.

Normal setup requires a current claim. For an explicitly requested repair, launch the target with `--recover-remote-failure=<failed-event-uuid>` for each affected event. Only a current host_policy failure matching this workspace and machine journal’s approval, claim and completion can resume. The helper reuses the original claim. Recovery records the resulting identity locally and leaves the terminal v9 failure intact. Verify enrollment in the workspace member list. The local journal records the claim ID before sending and the outcome before reporting. A lost acknowledgement retries the same event. An interrupted creation resumes by definition ID and claim with the original identity. Never transfer claims between machines or delete the journal to retry a failed setup. Inspect the local binding and settings after a terminal failure. Legacy editions and local Autopilot approvals cannot stand in for a remote claim.

The Mac refreshes the machine offer timestamp from a new signed model report after ten minutes even when models are unchanged. A refresh preserves the owner’s offer choice. An offer alone does not confirm local hosting permission.

## Troubleshooting an unavailable approval list

If both the Agents summary and the approval sheet report unavailable, check the signed transport as well as the workspace profile. The v9 reader queries `agent_remote_events` by POST. Decisions and host events append by POST to a fresh lowercase UUID row. Neither operation belongs in the v7 manifest. Run `swift test --package-path AmbulandoCore --filter RemoteReviewTests` to exercise the reader through the signing path with a local stub.

An exact owner rejection with reason `legacy_draft_retired` removes the matching unsigned draft from the pending list. It leaves the edition in history. A signed proposal with the same name has its own agent ID and remains independently reviewable.

## Checking setup on the target Mac

The Workspace filter matches enrolled local and account agents by public key against the selected workspace’s cached agent members, even when the member has no display name. Membership alone does not install an agent in a channel or grant channel access. On the target Mac, refresh Agent approvals to see a completed repair alongside the original failure. Other devices and the CLI still report the immutable failure. Check the enabled workspace binding, project grants and harness on the target, and match the agent public key to the workspace directory.

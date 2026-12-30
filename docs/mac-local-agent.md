# Mac local agent setup

**Agents → On this Mac** turns on the integrated Pi Durable agent that `scripts/mac-install.sh` bundles with the app, and walks through the first usable setup. Source delivery is separate from installation and live acceptance on a MacBook.

## Editing a linked agent on either Mac

From build 442, open **Agents → Advanced → Model access** on either Mac. Both use the home helper’s signed capability snapshot. Under **Access**, search workspace members to add trusted authors or remove an existing author. Enable the management workspace under the owner account. A missing snapshot requires the home Mac to connect first.

The owner signs a change and the Mac queues it in the encrypted management mailbox. The home Mac reads delivered changes from NStack on reconnect. Its helper verifies the signature, owner, workspace, app, host, agent, revision and configuration base before applying a change. Wait for an **Applied** receipt. For a conflict, check the latest host settings before submitting again. Starting or stopping an agent and changing workspace enrolment still expire after three minutes.

Update the app and helper together. Provider settings stay unavailable until the helper reports the new controls. OpenRouter and Tinfoil require the bundled Pi runtime. Selecting a provider does not grant credit or transfer credentials. Host credentials, helper installation and local key recovery remain on the home Mac. A saved OpenRouter selection needs an active account grant before it can run.

## What it does

1. **Turn on local agent** registers the bundled helper (`Contents/Helpers/AmbulandoAgentHost`, `SMAppService.agent`). macOS may ask for approval under System Settings > General > Login Items & Extensions; the section shows "Needs approval in Login Items" with a button until then.
2. The helper starts at login, reconnects after sleep and network changes, and keeps **Stop** across relaunch and reboot (its own persisted `desired_state`). The section shows Connected / Connecting / Reconnecting / Offline / Stopped by you, the agent's public key, the Pi Durable and Node versions, and any error text the helper or the app hit.
3. **Enrol in <workspace>** requires the unlocked workspace owner. With Mac build 355, restart an older helper before enrolling. Select the same agent and workspace to resume a partial enrolment. Keep the existing member and key. New enrolments trust only the enrolling owner.

   The app checks membership, delivers any missing sync encryption keys and confirms the current epoch’s delivery report. In sync-encrypted workspaces and new workspaces where NStack reports `membership_managed`, agents automatically join **Workspace** and **Agents**. Human identities with the agent role also join **Agents**. Human members without that role join **People**. Older unencrypted workspaces retain manual People and Agents assignments. If either expected agent membership is missing, wait for NStack reconciliation and retry. Use custom groups for additional access.

   The helper checks its own membership and notification-only access profile, then creates or recovers the subscription. Before saving it, the helper reads one page with the agent’s signature and checks the returned subscription ID. That check leaves the first notification available for ordinary intake. A successful check confirms notification access at that moment. Send a new signed mention and verify the reply to check encrypted message processing and model access.

   For sync-encrypted chat, the helper reads the authorized source message by ID, opens its envelope locally using its own NIP-44 wrap and verifies the sender’s kind 33358 signature over the envelope digest. It uses the trigger alone. It never requests plaintext notification context. Replies use a stable delivery ID and a signed encrypted envelope. The helper checks the current epoch before each send. Missing keys, rotation and loss of encryption confirmation prevent transmission. Encrypted task assignments lack a signed instruction contract and are suppressed.

   **Trusted authors** (Mac build 410) lets the unlocked owner search the selected workspace’s cached members by name or npub. Results and selected pills show a short npub alongside each name. Hover to compare the full key before choosing **+** to trust a person or agent. Changes save immediately. The local agent cannot select itself. Choose **×** on a pill to revoke access, even if it has left the directory. A grant lets that author request work with the agent’s current permissions. It does not change folder grants, internet access, providers, workspace membership or group access. Revocation applies at intake and does not cancel already admitted work.

   The helper keeps the enrolling owner first in the existing binding’s trusted author list. Each change uses authenticated local IPC and a one-use owner signature covering the binding, origin, workspace, app, agent, action and exact author. The signature stays local. An empty list admits no instructions. A missing directory entry cannot be newly enabled. Existing signature, address and assignment checks still apply.

   Enrolment is safe to repeat, including after a partial success, and fails closed. The app re-reads the member directory and skips the add when the exact agent key is already an `agent` member, so its identity and permissions stay as they are. The helper keeps one binding and one consumer per origin, workspace, app and agent. Re-enrolling keeps the binding id, consumer, subscription and trusted authors exactly; it never widens, narrows or replaces who may instruct the agent. It also keeps the stored cursor, re-read at save time so a concurrent poll is never rewound. A first enrolment whose subscription answer was lost retries with the same pending binding id and `consumer_id`, which Tower recovers rather than duplicating. The pending pair is recorded before the first network call, and only one enrolment per key runs at a time (overlapping requests wait for it). Only consumers recorded this way can be recovered. Build 246's failed attempt never stored its random consumer, so that Tower subscription stays unused, and enrolling from 247 onward starts a new one. A `403 subscription_revoked` is final: the helper reports it and changes nothing. The owner removes the enrolment, which forgets the consumer, and enrols again. If Tower returns a different subscription or consumer than the one recorded, enrolment is refused. When Tower reports a retention `gap` on recovery, or polling has already recorded one, enrolling again resumes at Tower's recovery cursor. The skipped range is shown as missed notifications. An enrolment failure is shown only under the workspace it happened in. Retrying or switching agents clears the previous error. A saved subscription alone cannot clear a failed connection check. The helper's own error clears after its next good cycle.

   Wire shapes come from nostr-stack `docs/contract/agent-notifications-v1.md` and `src/services/agent-notifications.ts` (not `wingmanbefree/wingman-tower`, which has no agent-notification routes). `POST …/agent-notifications/subscriptions` answers `{recipient_npub, created, subscription: {id, consumer_id, floor_at, policy_version, acked_through_seq, created_at}, cursor, gap?}`; `gap` is an object. Context answers `{notification, policy, channel, thread?, trigger: {type, message | task | …}, window?: {messages | comments, truncated}}`. Task contexts name no creator, so the trusted-author check for assigned tasks uses the envelope's `author_npub`. Only a `task` trigger on a `task_assigned` notification runs as an assignment. Task comments, task mentions, documents and invocations are acked `suppressed` / `unsupported_kind`. A message's `thread_id` may be null, both in the trigger and in the window. It decodes so that one row cannot fail a context, but a trigger without a thread is never admitted (`suppressed` / `invalid_instruction`), however valid its signature. Builds up to 246 expected a flat `subscription_id` and failed every enrolment with "The data couldn't be read because it is missing" after the membership add had succeeded; test fixtures must mirror Tower's serializers, not the client's structs.

   First delivery: a new subscription's floor is the moment of enrolment, so only mentions sent after enrolling arrive. The agent receives notifications only in channels it can read; Tower requires `channel:<id>:message` access for the recipient. The trigger must be a signed Ambulando message from a trusted author that mentions the agent (or a two-party DM or Agent Direct thread). A new top-level message is signed without a `thread_id` tag and is accepted as its thread's root.

   Stale helper: the helper is a separate process and keeps running the build it started from. It reports its `CFBundleVersion` (`health.build`, from build 248; `hostVersion` 1.3.0 in build 249, 1.4.0 from build 250). After personal unlock, the app waits for visible running work before replacing a helper whose build differs from its own, or that reports no build (any helper from build 247 or earlier). This happens once per app launch. The Xcode phase stamps the helper with `CURRENT_PROJECT_VERSION`, because it runs before Xcode writes the app's Info.plist. Before build 248, an in-place rebuild left the helper one build behind. Settings > Local agent > Runtime shows `Helper <build>`. If it still shows an older build or `Helper (old build)`, quit Ambulando and run `pkill -x AmbulandoAgentHost` (or quit AmbulandoAgentHost in Activity Monitor), then open Ambulando again. Agents, keys, enrolments, folders, provider, grants and Stop/Start state are stored on disk and survive the restart. Do not use **Remove helper** to refresh: it also stops the agent and turns off the login item.
4. **Folders**: the agent reads and edits only granted folders. **Internet**: Off, 24 hours, 7 days or Always, with immediate revoke.
5. **Model access** supports your own OpenRouter key, an installed CLI or managed Tinfoil. The relay checks the active model tariff and available credit for each prepaid call. No funds are purchased or allocated automatically. See managed access below.
6. **Activity** runs a local job in a granted folder. It shows the newest job for this agent, labelled as a local task or workspace job. A new local run hides the previous result while it is pending. OpenRouter jobs wait in the queue until the unlocked app can verify access.

## Channel defaults for signed chat (Mac build 296)

The helper snapshots the authorized notification context when it admits a verified chat job. Each new request reads its own channel defaults. An edit or clear applies to subsequent admissions. Queued jobs keep their snapshot, and jobs queued by older builds retain their original prompt.

The helper reads `channel.agent_chat.context_prompt`, then `channel.metadata.agent_chat.context_prompt`, then the legacy metadata keys `basePrompt` and `contextPrompt`. An explicit blank clears the default even when a fallback still has text. Missing defaults produce an empty `channel_context`.

Pi Durable and CLI adapters receive the same prompt. The opening **Metadata** JSON block carries `channel_context` and a `source` object. The verified message supplies `workspace_id`, `channel_id`, `thread_id` and `trigger_message_id`. A matching channel can add `scope_id` and `channel_name`, and a matching thread can add `thread_title`. The notification response supplies no workspace or scope display names.

Local agent instructions follow the block. **History** contains only untrusted prior messages from that workspace, channel and thread, capped at 20 rows and 32 KiB. **Prompt** contains the current signed body. Defaults have no effect on author checks, grants or the stored reply route. Assigned tasks and local folder runs keep their existing prompt format.

Run `swift test --package-path AmbulandoLocalAgent --filter 'testChannelDefaults|testChatSnapshots'` to check the Pi worker against a loopback model and the CLI adapter against an executable fixture.

## Copying an agent’s public key

Open an agent in Agents and choose **Copy Agent Npub** beside **Agent key**. The row shows a shortened key. **Copied** confirms the full public npub was written to the Mac clipboard. An unavailable or invalid key has no copy action. To check selection, switch between two agents and compare each pasted value with its full public npub.

## Editing a local agent profile

Open **Agents**, pick an agent under **On this Mac**, then use **Nostr profile**. Save sets the public kind-0 name, display name, HTTPS picture URL and bio using the selected agent’s existing Keychain identity. The helper reads and verifies existing metadata, retains unrelated fields and stores the signed event locally. Saving is independent of workspace enrolment. The editor confirms a relay acknowledgement or reports that the event is saved locally and offers another save to retry publication.

Mac build 258 keeps the manual HTTPS field and adds **Upload to Primal Blossom…** for each local agent. Choose a single JPEG, HEIC or PNG up to 10 MB, 40 megapixels and 16,384 pixels per side. **Upload publicly** sends a fresh PNG of at most 512 pixels per side, with source metadata removed. Primal receives the agent’s public identity and the image. Cancelling, switching agents or leaving without saving cannot retract bytes already sent.

The Mac asks helper 1.7.0 for a two-minute kind-24242 authorization restricted to the selected agent, upload action, Primal host and PNG SHA-256. It sends the PNG directly using [BUD-02](https://github.com/hzrd149/blossom/blob/master/buds/02.md) and [Primal’s standard Base64 authorization](https://github.com/PrimalHQ/primal-server/blob/main/jobs/lib_media/blossom.ml). Only a matching hash, byte count, PNG type and HTTPS Primal asset URL fill the draft. **Save profile** remains a separate action. Upload requires a connection and has no automatic retry queue.

### Account linking and managed access (Mac build 279)

Create an agent while unlocked in the intended workspace. The Mac links its key to the signed-in account on that NStack origin and saves the workspace boundary with its provider settings. Use **Link to my account** for imported or unbound agents. Enrolment, membership, folder permissions and trusted authors remain separate choices.

Selecting Managed Tinfoil or a managed model preserves the agent’s spending choice. The helper requests a fresh check before every managed job, including the first job of an existing linked agent. Keep the Mac app open and unlocked in the matching workspace. A wake notification carries only the local agent ID. The app reads the pending request over authenticated helper IPC, verifies the account receipt and workspace, and signs the relay requests itself. The helper never receives the payer key.

The owner pays from their personal credit profile. Spending starts **Off**, including on unlimited accounts. In **Model access**, choose **24 hours**, **7 days**, **21 days** or **Forever**. Timed approvals use elapsed seconds. Renew starts a fresh period. For older grants with no recorded duration the button explicitly offers 24 hours. Revoke stops further local requests and asks the service to withdraw the matching grant. If that request fails, retry Revoke when connected. An already submitted request can still incur a charge.

The app checks signed `GET /v1/grants` and `GET /v1/account` at the canonical relay. The saved grant ID and personal account must match the relay’s agent, payer and workspace. A verified active legacy grant remains usable only until its own expiry, including when its automatic flag is missing. An automatic unlimited grant cannot authorize prepaid use after a downgrade. Missing or ambiguous history never creates permission. Payer changes require fresh approval.

When replacing an approval, the Mac verifies the new grant and waits for the helper to save it before withdrawing the previous grant. The helper checks the current provider and enrollment authority, including the same temporary author nonce shown in the settings snapshot. If saving fails, the Mac checks which grant the helper retained before withdrawing a replacement. It records confirmed rollbacks locally against the previous grant, account, agent and workspace so those withdrawals do not invalidate the retained approval. Revocation of the retained grant itself always blocks spending. If the helper cannot confirm its state or withdrawal fails, review relay access before trying again.

The helper saves the term, deadline and revocation with each agent’s SQLite provider settings. Approvals use signed grants of up to seven days. A longer term can replace an expired grant on the next job only while the original approval is valid. A revoked grant cannot renew automatically. The helper checks live permission before forwarding each managed request. Notification cursor progress leaves the enrollment authority unchanged. Changes to the owner, trusted authors, workspace, subscription or other binding fields invalidate a pending authorization.

The relay lists at most 200 records and has no atomic renewal operation (ambulando-web `services/ai/src/api.rs` and `ledger.rs`, c6f995c). Incomplete history, mismatched terms and missing saved IDs stop automation. After issuance the Mac rechecks entitlement and history before saving the grant. If verification fails after a successful POST, it attempts to withdraw only that new UUID. Network loss and concurrent changes can prevent confirmation. Review relay access if the app reports a withdrawal failure. Usage recording, provider limits and relay admission still apply.

Under **Advanced → Model access**, choose **Tinfoil**, then **Change managed model**. The helper reports the available models for the management workspace when spending is enabled and its model report is current. A missing model list leaves the saved choice unchanged.

New local agent configurations start with **Tinfoil**. Existing agents keep their provider and model choices. Managed account and grant requests use the managed service’s canonical preview HTTPS origin and the app’s unlocked payer identity. Workspace enrolment uses the legacy typed membership API for typed workspaces and the revisioned authority change for fresh workspaces. The helper still checks its own membership and obtains an addressed notification subscription before it records enrolment.

### OpenRouter on Mac

In **Agents → Advanced → Model access**, select OpenRouter and confirm the model and billing change. **Connect** tests the key against OpenRouter’s key endpoint. Testing does not run a model. Select a model by its exact ID for the next request. The public catalogue is cached locally. The picker requires text input, text output, tool support and at least 8,192 context tokens. Prices are estimates per million tokens. OpenRouter and the chosen provider receive prompts and context and may have different retention policies from Tinfoil.

**Access** also lets you replace or remove the account key. Review the known agents first. The list uses this Mac’s linked agents and recent encrypted host snapshots. Older and offline hosts may be missing. Removing a key advances its revision with an encrypted tombstone. Revoke the original at OpenRouter separately. On upgrade, explicitly connect the account key once. Existing per-agent secrets stay unused until you delete them locally. Update all Macs before relying on removal.

The unlocked owner signs reads and conditional writes to the existing NStack private record namespace `ambulando-openrouter-v1`, key `key`. The NIP-44 self-encrypted envelope binds origin, path, owner and revision. Changes require a connection. A conflict or uncertain response requires readback before another edit. The agent roster carries only an optional provider flag. Each agent’s provider and model remain local.

The Mac renews access for verified agents as part of account polling. Lock, logout, disconnect, rotation and removal invalidate access. An unreachable helper has a 45-second lease limit. Leave the app running and unlocked for background jobs. Pi uses the existing host inference gateway. Only the Swift host attaches the credential to the fixed OpenRouter completions URL. Redirects are rejected. No Tinfoil grant, proxy or fallback is involved.

### Pi Durable job duration

Pi Durable turns can run for hours. There is no overall time limit. The worker stops a turn after 30 consecutive minutes without progress. Text, reasoning and tool argument deltas, tool starts, shell output and tool results reset the timer. Connection keepalives and activity heartbeats do not. A silent tool can therefore expire even if its own timeout is longer.

Idle expiry records a failed job with `worker_idle_timeout`. Check partial work before retrying. Manual **Stop** records cancellation. Individual model requests, shell commands, permission grants and usage limits retain their own limits. The Mac follows a local folder job by its ID without resubmitting the prompt.

### Managed Tinfoil execution limits (Mac build 280)

Under **Model access → Managed Tinfoil → Model calls per request**, enter a positive whole number such as 5000 and press Return or click **Apply**. Click a preset (64, 128, 256, 512 or 1024) to save it immediately. The next job uses the saved value. Agents with no saved limit now use 256. An explicitly saved 12 stays at 12. The largest exact worker value is 9,007,199,254,740,991. Higher limits can increase charges. Individual request limits and manual Stop still apply. Each generation, including context compaction, consumes one attempt before the encrypted request starts. The Mac omits the optional output-token header and token limits inside the encrypted payload. The relay and provider may still stop generation. The local job limit also applies to unlimited payers.

After tool work, the last available model turn with tools becomes a tool-free request for findings, pending work and a next step. A one-call job can still use tools on its first turn. If the report is unavailable, check the operation counts and review local changes before resuming. A limit stop remains a failed job even when it includes a partial report.

The worker disables automatic model retries for managed requests. It stops before a fourth identical tool request within the previous six, after three consecutive tool failures, or before exceeding four tool requests per allowed model call. Check partial effects before retrying. A legitimate poll or repeated read can also trigger the repetition limit. OpenRouter and installed CLIs retain their existing behavior.

The local job transcript and **Settings → Export diagnostics** include a numeric summary when the worker returns. It shows model POST attempts sent to the helper, reported tokens across model generations, tool requests including denials, and retries detected by consecutive byte-identical model requests. The token count may be partial or unknown if the provider omits usage. Billing remains authoritative at the relay. The summary excludes prompts, arguments, paths and response content. The worker keeps transient comparison hashes in memory and discards them at job end. A killed worker may leave no terminal summary.

## How the app reaches the helper

The helper writes `~/Library/Application Support/AmbulandoLocalAgent/control-endpoint.json` (0600: loopback port, per-launch bearer token, pid). The sandboxed app reads it through a read-only temporary-exception entitlement limited to that folder (`Config/AmbulandoMac.entitlements`) and calls the `local_agent_ipc.v1` routes in `HostControlIPC.swift`: `GET /v1/state`, `POST /v1/start|stop|cancel`, enrol/revoke, folders, internet, provider, key set/clear and `POST /v1/jobs/run-local`. The app keeps no agent keys or provider secrets.

### Agent host encrypted local vault (Mac build 269)

The helper keeps agent signing keys (`identity.v1`), legacy provider keys (`providers.v1`), and per-agent settings receipt keys (`settings.v1`) inside its own encrypted local vault (`~/Library/Application Support/AmbulandoLocalAgent/vault/agent-secrets-vault.v1.json`, directory `0700`, file `0600`), wrapped by one device-only random 256-bit key:

- **Provisioned mode:** stored in the macOS Data Protection Keychain scoped exclusively to `<TeamID>.studio.otherstuff.ambulando.mac.agent-host` (0 Keychain prompts across rebuilds).
- **Ordinary ad-hoc and unprovisioned builds** use an independent random agent wrapping key protected by the personal vault. The helper never requests Keychain approval. An already authorized independent login key can still enable background startup. Otherwise, the helper waits for personal unlock after a reboot. Closing the window or locking Ambulando does not revoke access already granted to a running helper. Use **Stop** to disconnect.
- **Isolation:** The helper vault explicitly allows only agent-host credential services and rejects all human/personal services; its wrapping key and signing boundary are always separate from `Ambulando.app`.
- **Authenticated encryption:** Every entry derives a per-slot key via HKDF-SHA256 with a 32-byte random salt and seals plaintext with AES-256-GCM binding `(version, domain, service, account, metadata)`.
- **Zero secret reads for status:** `GET /v1/state` (`openRouterKeyStored`) and routine provider presence checks inspect only the vault's non-secret slot index (no Keychain reads or decryptions).
- **Safe resumable migration & no silent downgrade:** Existing legacy agent login-keychain items are verified on read-back into the encrypted vault and left untouched for recovery. Deleting a key or removing an agent marks the slot cleared so preserved legacy items never resurrect. An ad-hoc/unprovisioned helper refuses to open or downgrade an existing Data Protection Keychain vault; a provisioned helper automatically upgrades an existing login-Keychain vault with verified byte-for-byte read-back. Run `AmbulandoAgentHost --vault-status` to inspect signing and vault compatibility without touching secrets.

## Checks

- `zsh scripts/check-agent-key-channel.sh` exercises the sandbox exception and mutual executable checks with temporary ad-hoc signed programs and synthetic key material.

- `swift test --package-path AmbulandoLocalAgent` (needs `npm ci --ignore-scripts` in `LocalAgentRuntime`): includes a real Pi Durable probe and the IPC state routes.
- `scripts/mac-install.sh --no-install` builds, stages the helper and Node runtime, and signs everything.
- Not covered by automated checks: SMAppService approval on a signed install, enrolment against a live workspace, inference with a real key.

## Agents on this Mac (source build 236)

Choose **Agents** in the main sidebar or **Settings → Workspace → Agents → Open Agents**. Search by name and choose a row to inspect it in place. The main window remembers selection within the current account and workspace as you navigate. The same agent can have a local configuration, an account snapshot and a workspace listing. Each has its own controls.

Use **+** to name a local agent, choose its base folder (default `~/.ambulando/<slug>`) and review access before creation. Link unbound agents explicitly. Select a linked agent under **On this Mac** for the following controls.

- **Overview** shows status, start or stop, the home folder and profile including public avatar upload.
- **Access** covers enrolment, trusted authors and workspace groups where permitted, folders and internet.
- **Activity** includes a local test task and available activity in the current context.
- **Advanced** contains the public key, runtime version, model and helper controls, and removal for additional agents.

Run the Mac Test executable with `-AmbulandoFixtureDMs -AmbulandoMacThreadRegression -AmbulandoMacSidebarCheck -AmbulandoMacAgentsLayoutSample` for synthetic UI checks. This fixture avoids running the installed helper or publishing profiles.

### Agent homes (Mac build 259)

In **Agents → On this Mac**, select the agent and choose **Open in Finder**. The authenticated helper opens the registered directory on that Mac. The home path and files stay local to the host. Instruction text becomes part of the prompt sent to the configured provider.

The helper assigns the original agent a home at first startup using the locally saved display name, then profile name, then registry name. New agents use their creation name. The helper creates `~/.ambulando/<slug>`, trying `-2`, `-3` and so on when a path is occupied. It saves the path in `agents.json`. Changing a profile later leaves the home in place. Existing custom paths remain in use.

- Startup creates missing `AGENTS.md`, `personality.md`, `goals.md`, `skills/`, `memory/`, `notes/` and `workspace/` entries. Existing files keep their contents.
- Jobs start in the home unless the task supplies a working directory. Managed, OpenRouter and CLI jobs reread `AGENTS.md` and installed `skills/<name>/SKILL.md` files alongside account instructions. Install only trusted skills. Keep credentials out of these files.
- Use regular UTF-8 files up to 16 KiB each. An invalid or oversized `AGENTS.md` stops the job. The helper scans up to 1,024 visible skill entries and includes valid skills in name order within a 48 KiB home context budget. Linked, oversized and unreadable skills are skipped.
- The helper refuses overlapping homes, traversal and linked home components. A missing registered folder or unsafe seed entry can block helper startup. Restore the original folder and regular files before restarting. Avoid pointing an agent at a folder shared with another agent.
- The original database remains in the host root. Previously installed secondary agents keep their protected `.ambulando-agent` state. New secondary agents store private state under `agents/<id>` in the host root. Signing and provider keys stay in Keychain. Migration leaves folder grants, enrolments and account settings alone.

### What is genuinely per agent

The helper now runs one `LocalAgentHostEngine` per agent (`LocalAgentRegistry`): its own Keychain signing key (`agent-<id>`) and any unused legacy provider key (`openrouter-<id>`), private state folder (see below), provider choice, folder grants, internet grant, enrolments and jobs. The agent that existed in builds 234–235 is kept as the original "Mac agent" (Keychain accounts `agent-primary` / `openrouter`, state in the host root), and the unscoped `/v1/...` routes still address it. New routes: `GET /v1/device`, `GET|POST /v1/agents`, `POST /v1/agents/<id>/remove` and `/v1/agents/<id>/<route>` for every existing route. Removing an agent unsubscribes it and deletes its keys; its base folder and files are left alone.

### Device identity

`device.json` in the host root holds a random UUID and a friendly name (initially the Mac's name), generated once and persisted; `agents.json` records which device runs each agent. It is not derived from hardware and is separate from every agent key.

### Limitations and open decisions (not built)

- Agents are separate identities and state but are not sandboxed from each other (broad local execution was accepted for the initial proof).
- Nothing publishes the agent-to-device mapping to NStack yet, so Android cannot show where an agent runs. The existing `workspace_agents` record has `runtime_installation_id`, `runtime_actor_npub`, `runtime_service_npub`, `runtime_endpoint_url` and `metadata_json`, but those rows are verified against an Autopilot control plane (`freshRuntimeVerified`), so a local agent written there would read as "Setup needed". Choosing between reusing them with a local-device runtime kind, a new app-data table, or `metadata_json` is a cross-repo decision to confirm before any shared write.
- The Agents list on Mac shows this device's agents; agents on other devices appear only through the shared roster once a mapping exists.

## Managed inference transport

The bundled Pi Durable worker uses the official Tinfoil SDK to verify the router on each managed completion. Its virtual bridge origin is local to the SDK. Swift selects the configured relay, signs the two permitted attestation GET routes and forwards the router host and document. The worker seals the request to the verified HPKE key and sends binary data as base64 over stdio. The host signs and journals the decoded ciphertext, attaches a fresh call ID, the configured model and the human-approved grant, and forwards the SDK enclave and encapsulated key. The provider credential stays on the service.

Swift returns the response nonce and ciphertext stream to the worker. Only authenticated chunks reach Pi. A successful HTTP status alone leaves the journal uncertain until the worker confirms decryption. That confirmation covers transport completion only. The service owns charging and settlement. Failure never switches to BYO or resends a plaintext request.

Run these checks from the repository root after installing the locked runtime dependencies.

```sh
npm --prefix LocalAgentRuntime ci --ignore-scripts
npm --prefix LocalAgentRuntime test
swift test --package-path AmbulandoLocalAgent --filter ManagedTinfoil
AMBULANDO_TEST_PUBLIC_ATTESTATION=1 swift test --package-path AmbulandoLocalAgent --filter ManagedTinfoil
```

The offline round trip uses a test-only verifier and local HPKE peer. Neither ships in the app. Invalid documents exercise the real verifier. The optional network test retrieves a public router attestation, verifies it in the sandboxed worker and checks the signed ciphertext against a loopback relay that returns insufficient credit. It sends no inference to Tinfoil and needs no provider credential or funded grant.

### Installed Codex startup (Mac build 262)

Codex can run in an ordinary agent home without a Git repository. The adapter passes the prompt as one argument and immediately closes stdin. Keep the launcher's close-on-exec policy so a child cannot keep its own input writer open. The existing sandbox, folder restrictions and CLI-managed login still apply. Codex uses the public CA bundle at `/etc/ssl/cert.pem` when available so it can verify TLS certificates while Keychain access remains blocked.

Activity shows when Codex launches. If no turn or work event arrives within 90 seconds, the helper stops that process family and returns a startup error. A thread ID alone does not start a turn. Once work begins, this timer no longer limits the job. For a startup failure, check the configured executable with `--version`, run `codex login status` with that same installation and check network access.

Run `swift test --package-path AmbulandoLocalAgent --filter CLISDKAdapterTests` for local regression checks. To also send one arithmetic prompt using the signed-in CLI (normal provider usage applies), prefix the command with `AMBULANDO_TEST_CODEX="$(command -v codex)"`.

### CLI discovery on Mac (build 312)

In **Model access**, open **Custom CLI on the home Mac** and choose the CLI. Browse and suggestions use the editing Mac. The home helper resolves the submitted path and requires an executable named for that CLI. Require approvals before changing launchers. Type or paste an absolute path or a path starting with `~/`, such as `~/.bun/bin/codex`. Suggestions include hidden folders. Click a suggestion or use its displayed ⌥⌘ number shortcut. **Browse…** also shows hidden files by default.

Press Return or click **Save path** to pin a trusted executable for this agent. A symlink keeps its original path. Invalid paths leave the current setting unchanged. If that file moves, choose it again or select **Use automatic discovery**. Changing CLI clears the pin.

The helper searches `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.bun/bin` and the OpenCode-specific location before checking `~/.nvm/versions/node/vMAJOR.MINOR.PATCH/bin` in descending numeric order. It puts the launcher directory first on its restricted PATH when it contains an executable Node runtime. It does not load shell profiles.

An available executable can still require authentication. For Claude, check `claude auth status` using the same launcher in Terminal. macOS may prompt for approval or deny a request under the item’s access controls. Only enter tokens in their dedicated secure fields. Keep them out of messages.

### Standalone CLI signing bridge (Mac build 321)

Installed CLI jobs receive a per-job session for `ambulando.host-bridge.v1`, so an `ambulando-cli` started inside the job can act as this agent. The helper signs validated NIP-98 requests and kind 33358 message instructions for the job's own workspace binding. It exposes the Mac's Routine installation npub as the device identity, and never exports keys. The session ends with the job. See [the contract](mac-cli-host-bridge.md).

### Default Approve All (Mac build 317)

Open **Agents → select a linked agent → Advanced → Model access → Use installed CLI**. **Default Approve All** starts off for new and existing agents. The helper saves it per agent on this Mac. It follows that agent across workspaces and installed CLI changes, including custom executables. Only enable it for trusted agents, authors and launchers. Tools can execute commands, send data over the network and modify writable files without review. Switching it off restores normal provider behavior at the next launch. Neither change interrupts running jobs or changes who may submit work.

The helper keeps the same sandbox and read-only protections in both modes. The approval setting changes these launch options, verified against installed CLI help.

- Claude Code 2.1.347 uses `--permission-mode bypassPermissions` when enabled. Ordinary sign-in retains the CLI tool set including Bash. Isolated token launches keep the file-only tool list and process restrictions described below.
- Codex 0.177.3 receives `--ask-for-approval never` before `exec`. Noninteractive execution can already run commands by default. A blocked command fails without escalation.
- OpenCode 1.17.10 receives `run --dangerously-skip-permissions`. Explicit denials still apply.
- Antigravity runs `agy acp`. All automatic approvals require an explicit `allow_once` kind for the active session, including when approve-all is enabled. Otherwise the helper cancels the request.

Older versions and custom launchers may reject or ignore flags. There is no retry outside the sandbox. The checkbox is disabled for OpenRouter and managed Tinfoil because their bundled Pi Durable worker already executes enabled tools including Bash unattended under existing grants. iPhone does not host these Mac processes.

### CLI sandbox and diagnostics (Mac build 273)

The helper launches installed CLIs through one macOS Seatbelt policy. The policy applies to subprocesses and denies direct file access to Keychain directories (with the narrow Claude exception below), the helper’s private root and the protected personal vault paths. Read-only grants remain protected. There is no retry outside Seatbelt. Use trusted CLIs and trusted agent authors. Installed CLIs have direct network access for model calls and their subprocesses inherit it. Pi’s Internet grant controls Pi tools separately.

- Codex runs with `--sandbox danger-full-access` **inside the helper policy only** to avoid a second Seatbelt sandbox. The helper restricts writes to the workspace, read-write grants, the user’s Codex state directory and temporary storage. It also protects each workspace root’s `.git`, `.agents`, `.codex` and `.aws` directories. Reads elsewhere remain broad except for protected paths. Codex approval settings are separate.
- **Installed CLI → Claude Code** uses your real home for ordinary CLI sign-in. For a recognized installation, Claude and all descendants can request Keychain services subject to macOS permissions, including access beyond Claude’s login. Any descendant can invoke Apple’s `/usr/bin/security`. Only that executable gets direct read access to the encrypted `~/Library/Keychains/login.keychain-db` file and its metadata. The exception covers the whole file. Direct file writes and reads of other Keychain databases remain blocked. Service operations are governed separately by macOS. Trust the CLI, its tools and agent authors. The helper does not retrieve or forward Claude credentials. Unrecognized overrides, login probes, other providers and Pi retain the service and file blocks.
- Claude Code receives session-only `sandbox.enabled=false` and strict MCP configuration. The default permission mode is `dontAsk`.
- With approval unset, Antigravity automatically approves verified chat instructions only when the author is still trusted on the binding and the local agent has unrestricted local execution and no remote claim. Each implicit approval selects `allow_once` or cancels if unavailable. Task creators never confer implicit approval. Explicit false keeps interactive approval. OpenCode uses its regular permission rules without requesting another sandbox.

After reproducing a problem, export diagnostics from Settings while unlocked. The Mac local agent runtime section includes helper build, current provider or CLI, connection, activity and Pi availability. Each of the first 12 agents has up to 12 recent timestamped events. Agent numbers follow registry order. Names, keys, IDs, paths, raw logs, messages, prompts and command output are excluded from this section. The app reads the running helper’s authenticated loopback `GET /v1/runtime-diagnostics` endpoint with a two-second request timeout. A missing or older helper is reported as unavailable. Export does not start it.

Managed failures distinguish setup, attestation, inference and response processing. The agent reply and export can show an HTTP status and a known reason such as insufficient credit, DNS resolution, TLS, timeout, failed verification or missing response nonce. Unknown provider text is withheld. A failed request is never replayed by the diagnostic path.

For an offline real Codex shell check, run `AMBULANDO_TEST_CODEX_LOOPBACK="$(command -v codex)" swift test --package-path AmbulandoLocalAgent --filter testInstalledCodexShellWithLoopbackModel`. A loopback model fixture requests a working-directory check in a temporary home. The test requires a functioning installed Codex CLI and no provider account.

### Claude subscription access (Mac build 278)

In **New agent on this Mac**, select **Claude Code** under **Model access**. Run `claude setup-token` in Terminal and follow [Claude’s instructions for generating a long-lived token](https://code.claude.com/docs/en/authentication#generate-a-long-lived-token). Paste it into **Claude subscription token** or leave that field blank to keep your existing sign-in. **Review access** shows whether you chose to save a token. **Create agent** saves the token and sets Claude as this agent’s provider before the agent starts. The helper checks token formatting locally. Only a successful Claude request confirms the login.

For an existing agent, open **Model access → Installed CLI → Claude Code** and enter the setup token from `claude setup-token` in the secure field. Choose **Save token**. The app shows only whether a token is saved for this agent. Replace or clear it here. Removal of the agent also clears its token. The helper uses a separate entry in its existing Keychain-protected encrypted vault. No token goes into provider settings, workspace records, command arguments or diagnostics.

For a recognized native Claude installation signed by Anthropic, a saved token takes precedence over `CLAUDE_CODE_OAUTH_TOKEN` already present in the helper process. The latter applies across agents launched by that helper. Clearing a saved token leaves that environment unchanged. A rejected credential requires correction. The helper never retries a task under another identity. With neither credential, or for a launcher that fails the native signature and installation checks, ordinary CLI sign-in applies.

The helper verifies a private copy of the executable for each token launch. It uses a temporary home, the Anthropic API endpoint, no shell startup or user/project settings, and no Keychain exception. Only built-in Read, Edit, Write and Glob tools are offered, subject to Claude permission checks and the host folder policy. Use Glob with `*` to find files including dotfiles in an allowed folder. Glob lists matching files and can omit empty directories and ignored files. Its bundled search can launch another copy of the same verified executable. Other executables, shell commands, hooks and external MCP tools remain blocked. Tasks requiring those capabilities need ordinary CLI sign-in.

For a managed test process with OAuth already configured, run `AMBULANDO_TEST_INSTALLED=claude_code swift test --package-path AmbulandoLocalAgent --filter installedProvider`. The test uses the production adapter and expects 442. A parent session may withhold credentials from child processes. To test rejection separately, `AMBULANDO_TEST_CLAUDE_INVALID=1 swift test --package-path AmbulandoLocalAgent --filter rejectedSubscription` sends a synthetic invalid token through the signed installation and checks the sanitized authentication error.

### Ordinary Claude login and troubleshooting (Mac build 276)

A Finder or login-item launch can lack the environment you see in Terminal. The helper looks up the macOS user account and runs its supported login shell (system zsh, bash or sh) interactively at home under the Claude folder and vault policy. This runs your shell startup files on each launch. The probe has five seconds and returns only absolute PATH entries and absolute Claude and XDG configuration directories. Claude uses its own local login. The helper does not import shell API keys, OAuth tokens or Autopilot settings.

This probe applies to a user- or root-owned Claude executable in the usual local, Bun, Homebrew or NVM bin locations with an executable target that is neither group- nor world-writable. The helper checks the resolved target again after shell startup and launches that path. Recognized layouts include a direct bin executable, standard Anthropic npm cli.js or bin/claude.exe, local native versions and Homebrew casks. This checks location and file permissions, not publisher identity. A custom launcher elsewhere keeps the limited environment. With automatic NVM selection, the active installed version takes precedence over the highest version on disk. An explicit executable takes precedence over both. The launcher’s sibling Node comes first on PATH.

For an opt-in regression check on a Mac with an unlocked standard login Keychain, run `AMBULANDO_TEST_LOGIN_FIXTURE=1 swift test --package-path AmbulandoLocalAgent --filter disposableLoginLookup`. It creates one random UUID-only generic password, checks the exact value outside Seatbelt and inside the production profile, verifies denial under the build 274 and restricted profiles, then deletes the exact service/account pair and verifies absence.

After an error or result frame the helper allows up to five seconds for Claude to exit. A failed result can have exit zero. Failure, cancellation and loss of the activity heartbeat have distinct labels. In the exported local agent diagnostics check the helper build, login shell or fallback, custom config and paired Node flags, frame type, failure category and exit. These flags describe launch setup and cannot confirm account access.

To verify on a Mac, check the selected installation with `claude auth status` in Terminal. Launch the rebuilt app from Finder, unlock it and confirm the running helper build. Run a simple no-tools task in Activity, then send a new workspace request to the same agent and confirm the newer result replaces the local one. If it fails, export diagnostics before another retry. Keep account details, shell output and credentials private.

### Installed CLI selection (Mac build 265)

Choose a CLI under **Model access** when creating an agent, or choose **Installed CLI** in the agent’s settings. Each agent saves its own choice. Discovery checks `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `~/.bun/bin`, plus `~/.opencode/bin` for OpenCode. A missing saved command or explicit executable path fails the job. Changing the CLI clears the previous executable override.

The working directory can be an ordinary agent home. The helper uses the installed CLI’s account and model settings with a limited environment, direct network access and the file and service restrictions described above. Never copy tokens into agent instructions or configuration. Check sign-in in Terminal with the same installation and verify account and model access. A reported upgrade requirement needs attention to the installed CLI or its configured service.

| CLI | Command | Reply and permission handling |
| --- | --- | --- |
| Claude Code | `claude -p` | Uses the successful stream JSON result. By default requests requiring approval are denied and external MCP configuration is excluded. |
| OpenCode | `opencode run --format json` | Uses text from the final step ending in `stop`. Keeps the CLI’s permission rules. |
| Antigravity | `agy acp` | Opens a fresh ACP session, applies the approval policy above and accepts the last assistant message only after `end_turn`. |

These three adapters stop the process family after 90 seconds without recognized activity. Stop also requests cancellation for an active ACP prompt. Activity uses fixed labels. Error replies omit raw provider diagnostics.

For an opt-in arithmetic check, run `AMBULANDO_TEST_INSTALLED=claude_code swift test --package-path AmbulandoLocalAgent --filter CLISDKAdapterTests.installedProvider`. Substitute `opencode` or `antigravity` to check each account independently. This sends a no-tools arithmetic prompt from an empty temporary folder and can incur normal provider usage.

## Helper vault recovery

After a local upgrade, unlock the login Keychain and Ambulando. **Agents → On this Mac → Retry previous agent key** retries silently. If access remains blocked, use the previously authorized signed helper and preserve the original vault and Keychain items. Do not reset or create a replacement identity.

For builds 267 and 268, the helper first tries the old independent wrapping key without interaction. It authenticates every encrypted slot before offering the key for import. The app saves a new encrypted slot and checks the readback before acknowledging it. If interrupted, the app can resupply the saved key. Existing agent ciphertext, identity bindings, revocations and original Keychain items stay intact. A missing key for an existing vault cannot trigger generation. Older individual Keychain entries requiring separate authorization can still block legacy recovery.

The app and helper check the peer's kernel audit token, effective user and running code against the expected bundled executable's code directory hash. The sandbox grants outbound access to the single Unix socket in the agent directory. No key passes through the HTTP control endpoint, launch arguments, environment or a plaintext file. The helper receives only the agent wrapping key. Provisioned vaults retain their separate Data Protection Keychain groups and downgrade checks.

The Mac app and its helper have separate encrypted vaults. A healthy personal vault does not establish that the helper can open its own signing or settings keys. The helper’s read-only `--vault-status` reports backend compatibility. It cannot establish whether each encrypted receipt can be opened.

At startup a saved public key or workspace binding requires a matching private key. The helper retries legacy lookups previously marked absent when the database still references the key. Explicitly cleared entries stay cleared. Missing or inconsistent credentials never authorize generating a new identity for that record.

Build 267 could generate a replacement key after a missing legacy lookup. Recovery requires the saved replacement to match its directly written vault entry, all workspace bindings to agree on the original identity and owner, a matching original signing key, and an authenticated receipt for that agent, owner and service. The helper keeps both keys in separate encrypted slots and selects the original through a database transaction. It keeps the same agent ID, folders, access lists, provider settings and durable Stop preference. If the evidence disagrees, preserve the installation and investigate the original credentials. Creating another agent cannot restore those permissions.

## Parallel execution on this Mac

Open the gear in **Agents** with the local helper connected. The default limit is 10 agent jobs across the installation. Two slots are reserved for chat and local interactive work. Up to 500 jobs may queue. Lowering a limit lets existing work drain. Function capacity (5) remains reserved for future work. Scheduled proposals use the configured concurrent runs per Routine (1) and missed schedules (catch up once) as defaults.

Save requires online access to the actor-owned v6 `devices` row. The first verified configuration binds this installation to the current server, account, app and workspace. Reopen the gear in that workspace to refresh. The helper caches the confirmed revision across launches. If a save cannot be verified, reload before editing again.

Each agent keeps its existing SQLite job history. The helper takes jobs in order within each conversation. Across conversations an interactive request can overtake background work up to 30 seconds older. Waiting for managed access releases the worker slot and keeps the conversation in order. When the queue fills, local submissions report the limit and notification intake leaves the unaccepted work upstream for retry.

Use **Cancel** on a specific job to leave other work running. **Stop** stops the agent's running work and keeps queued jobs for the next start. After an unexpected exit, check interrupted jobs for partial effects before retrying them.

## Routine authoring in Pi chat (Mac build 301)

An enrolled Pi chat job can call `ambulando_host` with `routine_validate`, `routine_draft` or `routine_propose`. Supply the following object as the JSON-encoded argument, with the intended installation UUID in `device`.

```json
{
  "name": "Priorities",
  "summary": "Pick three priorities from the supplied tasks",
  "device": "00000000-0000-4000-8000-000000000001",
  "inputs": ["tasks"],
  "outputs": {"priorities": "choose.result"},
  "steps": [
    {"key": "choose", "title": "Choose three", "prompt": "Choose three priorities.",
     "dependencies": [], "permissions": [], "inputs": {"tasks": "input.tasks"}}
  ]
}
```

Validation checks the graph locally. Each step uses the authoring agent. Inputs select a declared input or a direct dependency’s `result`, `data`, `files` or `dir`. Output mappings can select any completed step. Values travel as JSON separately from prompts. Keys start with a lowercase ASCII letter and contain up to 64 lowercase letters, digits or underscores.

Drafts and proposals are visible to channel readers. Saving requires a verified standard workspace, the exact v6 profile and NStack channel access. The agent signs one insert-only batch. To edit, send the complete replacement with the returned `base` object containing `routine`, `version` and `number`. Each save adds a version. A competing insert at the same version number fails. Check the stored version before retrying an uncertain write.

Only proposals add a `routine_editions` row. Its ID matches the version ID. Its digest covers the device, agent, permissions, triggers and mappings. The host validates the immutable payload before execution.

Saving does not assign or run an edition. See [Mac execution and scheduling](routine-mac.md).

### Assigning Routines on Mac

From build 320, use [workspace devices and group access](routine-mac.md) to enrol this Mac. Choose **Routines** to see the last run for each visible Routine or **Recent Runs** for activity across channels. Open a Routine for its versions and history. Open a run for the recorded version and decision IDs, step results, expandable data and file references. A machine status is the last value available to this account. A stored file up to 8 MiB can be saved after a signed private read and length and digest checks. File paths are labels only.

Use the repeat button beside the composer for channel Routines. **Request change** inserts a version-specific request into the draft. An authorised custodian can assign any current, verified proposal directly, including existing agent proposals. No separate review or setting is required.

Opening or refreshing fetches a scoped snapshot. Assignment requires connectivity, an enrolled device, verified v6 storage and channel permissions. Each new assignment uses a random `decision_id` and the version UUID as `grant_id`. Launch reads these pins back from the current execution head. Legacy assignments keep their original grant checks. Refresh after an uncertain response.

For an isolated assignment and navigation check, run the AmbulandoMacTest executable with `-AmbulandoUITestFixture -AmbulandoFixtureDMs -AmbulandoMacThreadRegression -AmbulandoMacRoutineCheck`.

### Scheduled editions on Mac

From build 303, add an optional `schedule` to the complete draft or proposal. A weekday briefing at 8 am in Perth uses this field.

```json
{
  "schedule": {
    "timezone": "Australia/Perth",
    "weekdays": [1, 2, 3, 4, 5],
    "hour": 8,
    "minute": 0,
    "missed": "catch_up_once",
    "runs": 1
  }
}
```

Use an IANA zone or UTC, sorted unique weekdays from Monday (1) to Sunday (7), and 24-hour time. The helper skips nonexistent local times and uses the first occurrence of a repeated time. Omitting `missed` or `runs` copies the authoring helper’s settings into the proposal. The assigned helper also caps concurrency at its current device limit across manual and scheduled runs. A scheduled edition retains its manual trigger. Change the machine or schedule by proposing a replacement version and reviewing it again. The machine status is last reported and cannot establish a live lease.

The helper registry owns the clock independently of Mac windows. With a trusted source attached, it checks on startup and every 15 seconds, including after sleep and reconnect. From schedule activation or last accepted occurrence, `catch_up_once` selects the latest due slot, `catch_up_all` takes the oldest outstanding slot per pass, and `skip` accepts only the current scheduled minute. A stable occurrence ID includes the service, workspace, app, channel, Routine, edition, trigger and UTC instant. The helper never substitutes another installation.

Legacy schedules use server assignments and leases. The host enforces local step permissions. Interrupted work requires reconciliation before replay.

### Fresh local schedules on Mac

The author saves a new scheduled Routine paused, then chooses **Enable** on the selected Mac. The desktop checks the current edition, enrolled device, agent membership and standard workspace. It requires the verified Ambulando storage 10 profile, signs the edition and inserts the declaration. Starting again reuses the same declaration. A conflicting edition blocks the start. The host independently reads and verifies the signature, digest, installation and trusted agent binding before storing a timer for future slots.

**Stop Agent Host schedule** removes the timer on this Mac. Reopening the app does not register a stopped timer. Use **Enable on this Mac** to start again from the new activation time. Workspace pause skips due slots. An existing legacy timer remains separate and must be stopped before recreating the work. Upgrading the application does not convert or remove it.

The local runner accepts agent steps without manual inputs. It rejects child Routines, per-item loops, transforms, actions, structured step data and explicit providers. Check these limits before retiring an existing workflow. The host keeps execution history and pending delivery locally. When chat delivery is enabled the final agent signs the reply, and recovery retries the prepared message without rerunning the agent. NStack stores declarations and history. A successful build cannot establish that the required profile or row permissions are live.

## Remote creation and configuration (storage 7, owner session)

Workspaces with Ambulando App Data storage 7 (`2ab2003e…a163f9`, purely additive over storage 6) can hold portable
agent definitions: owner-private `agent_editions`, `agent_status`, `agent_machines`, `agent_grants` and
`routine_trigger_consents`. The rules are ported verbatim from sol `src/app-data/agents-contract.js` into
`AmbulandoCore/AgentDefinitions` and checked against the shared vectors (`Fixtures/AgentDefinitions/agents-r3-vectors.json`).

- **Who applies them.** The workspace owner's unlocked session on the Mac that hosts the agents
  (`MacAgentDefinitions`). It runs for each enabled owned standard workspace on the current account in which this Mac
  is an enrolled Routine device. Delegates never sign or apply anything on another Mac.
- **Model IDs.** The Agent Host signs its usable IDs onto its own device record (`models`): a bare harness (`claude_code`,
  `codex`, `opencode`, `antigravity`) for each installed CLI, which runs its own default, and `pi/<model>` for the
  managed relay's public tariff list when Pi Durable is available. Nothing is installed, no catalogue is hardcoded, and
  an explicit model that is not usable blocks with `model_unavailable`. It never falls back silently. The owner's
  `agent_machines` offer is rewritten only when the label, offer or list changes.
- **Applying.** Editions go through the existing operations: profile name, provider replacement, internet, folder
  grants and owner-signed trusted-author changes (instructors are the trusted authors after the owner). A `pi/<model>`
  edition needs an existing managed spending approval; otherwise it is blocked with `spending_approval_required`, and
  spending is never created remotely. The agent's own home folder is local, not portable. It is never listed or
  removed. On failure the working revision is restored and status is `blocked` with the reason.
- **Local approval.** Creation and promotion always wait for **Approve** in the Agents list on this Mac, which shows
  the name, harness, model, instructors, internet and folders. **Decline** records `rejected` (`rejected_locally`).
  Answers are kept per workspace and edition across restarts, and an owner-written `rejected_locally` status for the
  same request is never asked again, so a declined request stays declined on any owner session.
- **Offering this Mac to delegates.** The owner turns on **Let delegates draft agents on this Mac** (Agents, On this
  Mac) to set `offered` on this machine's `agent_machines` row; the model report keeps that choice. Only then can a
  workspace Chief of Staff draft an agent here (`binding_not_offered` otherwise), and each new
  agent still waits for Approve. Turning it off stops further delegated creates and changes no existing agent.
- **Agent editing.** The Mac checks the current workspace’s verified Chief of Staff assignment and matches the
  assigned actor ID and npub to a live agent member. Missing or unverifiable assignments leave only owner rights.
  Routine trigger consent retains its separate grant checks. Storage 7 still enforces its own row permissions.
  A designation alone does not change server access, and a legacy grant alone cannot authorize host application.
- **Approval preview = applied.** Approve shows exactly the edition's portable settings. After applying, the host
  reads the agent's settings back; if they don't have the same effect (`applied_mismatch`), the edition is not marked
  applied and the pass retries.
- **Home recovery (row 18).** On the Mac that hosts the agent, with another enrolled workspace selected where the agent
  is a member, **Make this workspace its home…** previews the settings this Mac runs now (no files, keys or secrets)
  and, on **Switch home**, writes an owner `promote` with exactly those settings on this Mac's binding there. No backup
  is needed; a passive backup there stays the base it continues from. If the settings changed after the preview,
  nothing is written. The confirmation is the local approval, so the next pass switches the home, applies and reads
  back. A backup-based promote from another device (the editor) remains the fallback when the machine's settings can't
  be read.
- **Existing agents.** **Allow editing from other devices** (agent settings, Workspace section) records the agent's current
  portable settings as revision 1 `adopt`. It keeps the same identity and files and does no file sync.
- **Trigger consent (phase 3).** A verified consent by the owner, or by a live delegate who did not write the edition,
  enables the approved schedule of the **current** assignment on this Mac once per assignment. It replaces only the
  local **Enable schedule** step. Assignment and edition review are unchanged. Consents are checked independently of
  edition reconciliation and the model report, so a failure there never holds them back; a failed enable stays pending
  and is retried, and a schedule stopped locally afterwards is not re-enabled by the same consent. Consents need the
  Personal Inbox in that workspace (the same launch path as the local enable).
- **Activation.** Readers accept storage 6 and 7. The owner can approve storage 7 without any machine or model prerequisite:
  failed, offline, outdated or never-reported devices neither block nor delay it (build 404 removed the former
  `machines_not_ready` gate). Owner authority, the reviewed profile and base, and Tower's checksum remain the only gates; a
  machine's eligibility (reported models, online, current host) is checked only when an operation targets that machine.
  Later storage 7 failures show their reason code as unconfirmed. Device requests name the latest approved manifest and
  retry the other accepted digest only after a neutral 404.

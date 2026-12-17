# Ambulando Local Agent Contracts (v1)

Status: working v1 contract for WP1 (Integrated Mac Pi Durable Agent), WP2 (NStack Enrollment & Signed Dispatch), WP5 (Android Dispatch Compatibility), WP6 (Mac Onboarding & Settings), and cross-stream alignment with WP3 (Account/Checkout) and WP4 (Managed Tinfoil Relay & Credit Ledger).

Architecture-reference note: the hosted latest Wingman Suite whiteboard remained inaccessible without sign-in; historical local v7 documentation (`docs/architecture.md`) and verified live repository code were used as grounding. Any later Suite revision supersedes conflicting cross-repo boundaries.

## 1. Mac Packaging, Process Boundary, and Key Custody (WP1)

- **Main app (`Ambulando.app`, `studio.otherstuff.ambulando.mac`)**: keeps App Sandbox enabled so existing user data under `~/Library/Containers/studio.otherstuff.ambulando.mac/Data/Library/Application Support/AmbulandoNative/` and `AccountRetentionTests` remain intact.
- **Companion host (`AmbulandoAgentHost`, `studio.otherstuff.ambulando.mac.agent-host`)**: separately signed, unsandboxed Swift executable bundled at `Ambulando.app/Contents/Helpers/AmbulandoAgentHost` with LaunchAgent plist `Ambulando.app/Contents/Library/LaunchAgents/studio.otherstuff.ambulando.mac.agent-host.plist` (`SMAppService.agent`).
  - Owns broad local execution for the initial Pi Durable proof (bundled Node.js + `@earendil-works/pi-durable` 1.5.0 + local folder tools + BYO installed CLI SDK adapters such as Claude Code and Codex) without blocking packaging on App Sandbox.
  - Runs automatically on launch, system wake (`NSWorkspace.didWakeNotification`), and network return (`NWPathMonitor`) whenever persisted `desired_state == "enabled"`.
  - Persists explicit `Stop` (`desired_state == "stopped"`) in host SQLite across relaunch, sleep/wake, network change, and reboot.
- **Keychain custody**:
  - Human identity stays in `Ambulando.app`'s vault (`studio.otherstuff.ambulando.mac.identity-vault.v1`).
  - Agent Nostr signing key lives exclusively in the host's own Keychain service (`studio.otherstuff.ambulando.mac.agent-host.identity.v1`, `WhenUnlockedThisDeviceOnly`, non-synchronizable).
  - The Mac owner self-encrypts the OpenRouter key in NStack private records. The host accepts a short-lived in-memory grant and attaches it only inside the Swift host inference gateway.
  - Neither signing keys, backup passwords, nor provider credentials ever enter the Pi Durable worker environment, CLI arguments, prompts, logs, or transcripts.

## 2. Host Control IPC & Status Snapshot (WP1 -> WP6 Seam)

`AmbulandoMac` communicates with `AmbulandoAgentHost` via an authenticated local control bridge (version `local_agent_ipc.v1`). Requests carry a per-install bearer token (0600 host-owned file / Keychain) and are restricted to loopback / Mach peer verification.

Core operations:

- `health` -> `{ ok, version, pid, agent_npub, desired_state, connection_state, active_job_id, pi_durable_version, node_version, last_error, updated_at }`
- `start` / `stop` -> transitions durable `desired_state` (`enabled` | `stopped`); `stop` cancels active jobs with process-family cleanup and closes streams.
- `cancel_job { job_id }` -> aborts Pi Durable turn, sends SIGTERM then SIGKILL to tracked process family, marks job `cancelled`.
- `permissions.get` / `permissions.set_folders` / `permissions.set_internet { mode: "off"|"always"|"24h"|"7d" }` / `permissions.revoke_internet`
- `provider.get` / `provider.set { mode: "managed_tinfoil"|"byo_openrouter"|"byo_cli_sdk", model_id, relay_origin?, cli_tool?, payer_account_id?, spend_grant_id? }` (secrets set via dedicated `provider.set_secret` and never returned raw; only masked status returned).
- `connections.list` / `connections.enroll` / `connections.revoke`
- Mac host controls (source build 334, `docs/mac-local-agent.md`): `GET /v1/state` (health + folders + internet + provider + `openRouterKeyStored` + bindings + recent jobs + installed CLIs; never secrets), `POST /v1/enroll { origin, workspaceId, appNpub, trustedAuthors }`, `POST /v1/enroll/revoke`, `POST /v1/provider/openrouter-access` (scoped grant or withdrawal), `POST /v1/provider/openrouter-key/clear` (legacy cleanup), `POST /v1/jobs/run-local`.
- `jobs.list` / `jobs.logs { job_id }` / `jobs.reconcile { job_id, action }` / `jobs.run_local { prompt, folder_path }` (supports WP6 first useful folder task).

## 3. Pi Durable Worker Bridge Protocol (`pi_durable_bridge.v1`)

The host spawns bundled Node.js running `LocalAgentRuntime/worker.mjs` with pinned `@earendil-works/pi-durable@1.5.0`, `@earendil-works/pi-ai@1.5.0`, `@earendil-works/chord@1.5.0`, `@earendil-works/pi-schema@1.5.0`.

Newline-delimited JSON on stdin/stdout:

- Worker -> Host: `hello` (versions + loopback gateway port), `gw_req`, `gw_abort`, `tool_req`, `tool_event`, `progress`, `result`, `cancelled`, `fatal`.
- Host -> Worker: `start` (model spec, instructions, history, prompt, working folder, internet grant snapshot, tool catalog), `gw_head`, `gw_chunk`, `gw_end`, `gw_error`, `tool_res`, `internet_revoked`, `cancel`.

Internet permission rules:

- `off` / expired / revoked: worker has no outbound internet permission; host rejects any proxy/egress attempt and sends `internet_revoked` mid-run if a grant expires or is revoked.
- `always` / `24h` / `7d`: worker may make direct internet connections until `expires_at` (or revocation). Managed Tinfoil inference always traverses the host gateway independently of the general internet permission.

## 4. NStack Enrollment, Addressed Intake & Durable Outbox (WP2 <-> WP5)

Live service discovery verified on 2026-12-10:

- `https://ns.otherstuff.ai/.well-known/nstack.json` advertises `tower` at `https://nstack-fresh-20261201-api.b.otherstuff.ai` with `["workspace.authenticated_discovery","records.sync","storage.private","flightdeck.pg","notifications.inbox.v1","agent_notifications.v1","app-data.v5"]` (no `workspaces.core.v1`).
- `https://sb4.otherstuff.studio/.well-known/nstack.json` advertises `tower` at `https://sb4.otherstuff.studio` with the above plus `workspaces.core.v1`.

Primary intake contract: existing **`agent_notifications.v1`** under `/api/v4/flightdeck-pg/workspaces/{workspaceId}/agent-notifications`:

1. **Authentication**: strict exact-request NIP-98 (`kind 27235`) in `Authorization: Nostr <base64>` header with `u` (exact URL including query), `method`, `nonce` (32-hex unique per request), and `payload` (SHA-256 hex for body-bearing requests). Re-signed on every retry.
2. **Subscription & cursor**: `POST /subscriptions { consumer_id }` creates or recovers a workspace-scoped consumer starting at `floor_at = now`. `DELETE /subscriptions/{id}` revokes.
3. **Streaming & polling**: `GET /stream?cursor=...` (SSE `ready`, `page`, `session_expired`, `error`) with `GET /?cursor=...&limit=100` fallback. On `409 cursor_gap`, record the gap explicitly and advance only via explicit recovery policy (no silent reset).
4. **Context & signature verification**: for active envelopes (`chat_mention`, `direct_message`, `agent_direct_recipient`, `task_assigned`, `task_mention`, `task_comment_mention`), fetch `GET /{id}/context`.
   - Chat messages must pass `kind 33358` `agent_instruction_signature` Schnorr verification (`protocol = flightdeck_pg_message_instruction`, matching `body_sha256`, `workspace_id`, `channel_id`, `thread_id`, `signer_npub == created_by_actor_npub`, trusted author allowlist).
   - Direct messages additionally require exact 2-party DM verification (`kind == "dm"`, `Set(participant_npubs) == Set([agent_npub, author_npub])`).
   - Tasks require verified workspace/channel/assignment/author eligibility and instruction digest tracking.
5. **Durable persist before ack**: in one SQLite transaction, insert `(binding_id, notification_id, source_digest)` into `agent_inbox` and create the `jobs` row (deduped by both `notification_id` and `instruction_event_id`), then call `POST /{id}/ack { subscription_id, outcome: "handled" }`. Tombstones (`state == "revoked"`) and unauthorized/unsigned triggers ack `suppressed`; `410 source_gone` acks `source_gone`; `403 access_revoked` / `403 relationship_removed` is never acked as handled and triggers access refresh.
6. **Same-thread reply & outbox**:
   - Chat replies: `POST /api/v4/flightdeck-pg/workspaces/{ws}/channels/{ch}/messages` with `{ body, thread_id, client_request_id, message_signature (kind 33358), metadata: { ambulando_local_agent_delivery_id, ambulando_local_agent_job_id, origin_notification_id } }`.
   - Task replies: `POST /api/v4/flightdeck-pg/workspaces/{ws}/tasks/{task}/comments` with `{ body, metadata: { client_record_id, ambulando_local_agent_delivery_id, ambulando_local_agent_job_id, origin_notification_id } }`.
   - Interrupted `sending` deliveries and `sending` tool side-effects transition to `uncertain` on startup and reconcile against authoritative thread/comment state before any retry.
7. **Live status and public progress via NStack agent-activity v2** (Mac build 253, existing NStack contract `docs/design/agent_activity_turn_contract.md`, no backend change). Phones, iPad and Mac render agent status only from `agent-activities`; the host now publishes:
   - **One lifecycle per chat job** (`chat_mention`, `direct_message`, `agent_direct_recipient`): random stable `activity_id`, `turn_id` = job id, `session_id` = this host install (`ambulando-local-agent-host:<uuid>`), the trigger's `channel_id` / `thread_id` / `trigger_message_id`, `contract: "agent-activity/v2"`, `visibility: "user_visible"`, `expires_in_seconds: 180`, a short label and summary. Task jobs have no thread or trigger message, so they publish no activity.
   - **Public progress** uses the same signed working PUT with a higher sequence and matching summary and body. NStack stores these lines in the turn’s commentary history. Pi, Claude Code and Codex report fixed stage and tool labels. Only explicit Codex agent-message commentary is eligible for public prose, with secret redaction and a 240-character cap. Tool arguments, raw results, hidden reasoning, unclassified text and the final answer are excluded from activity. Silent providers retain their last working state through lease renewal.
   - **Slow connections** can omit intermediate lines. An ordered stream keeps up to 12 pending updates for the chat and suppresses consecutive duplicates. At completion the host gives outstanding progress 800 ms to drain before cancelling it. The durable final reply uses its own outbox.
   - **States**: `working` when execution starts, `waiting` / back to `working` through `setJobWaiting` (approval flows; build 233 has no approval caller yet), then exactly one terminal: `completed`, `failed` (execution error, or "host restarted" after a crash) or `cancelled` (Stop or cancel). `queued` is not published, because a v2 lease starts at create and would lapse while a job waits.
   - **Durable state, best-effort liveness**: each desired state is journalled in host SQLite (`agent_activities`) with a monotonic `sequence` and retried until Tower accepts it; only the latest desired state is sent, so a late `working` never follows a terminal. A stale sequence is raised past Tower's current one and retried once; `agent_activity_terminal` ends delivery; 400/403/404 and turn-identity mismatch abandon the lifecycle (logged). Lease renewals (`POST …/lease` `renew`, every 60 s, in-memory `lease_sequence`) are never queued or replayed; an expired lease of a still-running job is reopened live with `resume_challenge` → `resume` (next epoch). Renewals stop at any terminal state, Stop or shutdown.
   - **Crash recovery and Stop**: on restart, any journalled `working`/`waiting` lifecycle becomes `failed` ("Stopped: the Mac agent host restarted during this request. It was not retried automatically.") and is delivered; Stop/cancel records `cancelled` (and the job's `cancelled` status) before killing processes, so the job's own completion cannot report another outcome first. Shutdown writes nothing: the lease lapses and readers show "Stopped responding".
   - **Missing activity means nothing is known.** The host never publishes an idle or online signal; readers must not infer online/idle from the absence of a turn.
   - The agent signer admits exactly `PUT /agent-activities/{uuid}` and `POST /agent-activities/{uuid}/lease` in enrolled workspaces, in addition to the existing routes.

## 5. Managed Tinfoil Relay, Payer, Grant & Receipt Seam (Frozen v1 — Aligned with `ambulando-web@93a2951`)

Frozen 2026-12-10 with WP3/WP4 (`ambulando-web/docs/contracts/ai-service-v1.md` v1 at `93a2951`):

- **Money units**: signed 64-bit integer **pico-USD** (`1 USD = 1_000_000_000_000`) serialized as `{"pico_usd": "<decimal string>", "display": "USD x.yy"}` (e.g. `{"pico_usd": "210000000000", "display": "USD 0.21"}`). Top-up choices in cents: `topup_options_usd_cents: [2500, 5000]` (present in 402 bodies, `/v1/account`, and `/v1/agent/status`).
- **Fixed agent-signed routes** (NIP-98 kind `27235` with exact `u`, `method`, unique random `nonce` tag per event so same-second retries never collide on event id, and `payload` = SHA-256 hex of ciphertext bytes, within ±60 s; signed ONLY by the native host with the agent key, never the worker):
  - `GET /v1/relay/.well-known/tinfoil-attestation?nonce=<hex>&enclave=<host>`
  - `GET /v1/relay/router-attestation?nonce=<hex>[&exclude=<hosts>]`
  - `POST /v1/relay/v1/chat/completions` (and `POST /v1/relay/v1/responses`)
  - `GET /v1/calls/:call_id`
  - `GET /v1/agent/status`
- **Inference headers** (payer account comes from the grant; no separate payer header):
  - `Authorization: Nostr <nip98>` (worker's dummy `Bearer` stripped by host)
  - `X-Tinfoil-Enclave-Url` (verified allowed `*.tinfoil.sh` host)
  - `Ehbp-Encapsulated-Key` (forwarded unchanged; single instance)
  - `X-Ambulando-Call-Id` (client-generated UUID persisted in host journal before dispatch; never reused for a retry of an uncertain call)
  - `X-Ambulando-Grant-Id` (payer grant UUID created by human-signed `POST /v1/grants`)
  - `X-Tinfoil-Model` (must have active retail tariff)
  - `X-Tinfoil-Max-Output-Tokens` (optional)
- **Errors handled natively**:
  - `402 insufficient_credit` (`available: { pico_usd, display }`, `topup_options_usd_cents: [2500, 5000]`) and `402 account_debt`
  - `403 grant_invalid`
  - `409 call_replayed` (includes `receipt` with `ciphertext_sha256`, `upstream_host`, `path`)
  - `400 upstream_not_allowed` / `model_not_priced`, `429 rate_limited`, `502 upstream_unavailable`, `503 service_unavailable`
- **Receipt & call state**: host persists each managed call (`call_id`, `grant_id`, `model`, `ciphertext_sha256`, `state`, `retail_cost_pico_usd`) in SQLite and polls `GET /v1/calls/:call_id` after stream end or restart until `state` leaves `dispatched` (`settled` | `pending_reconcile` | `released`), comparing `receipt.ciphertext_sha256` against the journal digest. BYO OpenRouter and BYO CLI SDK adapters never touch this service (`settlement_state = "not_billed_byo"`).

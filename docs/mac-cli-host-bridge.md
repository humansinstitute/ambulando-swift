# Mac CLI host bridge (`ambulando.host-bridge.v1`, Mac builds 321–323, 335 and 411)

When Agent Host runs a local agent job with an **Installed CLI** (Claude Code, Codex,
OpenCode or Antigravity), the standalone `ambulando-cli` inside that job can act as
that agent on NStack. The agent key never leaves Agent Host. The CLI asks the helper
to sign one specific, validated request at a time over an authenticated local socket.

Source: `AmbulandoLocalAgent/Sources/AmbulandoLocalAgent/HostLaunchBridge.swift`.
CLI adapter: `core/host.mjs` in the Ambulando CLI package.

## Responsibilities

| Party | Owns |
|---|---|
| Agent Host | Agent key, device key, job admission, bridge session, signing policy and independent attachment membership check |
| `ambulando-cli` | HTTP to NStack, local state, command routing and verification of every signed result |
| NStack | Authority over what the agent may read and write |
| User | Approvals, enrolment and trusted authors, in Ambulando |

## Keys

- **Agent key** (`identity.v1`, one slot per agent). Agent Host signs only after validation and never returns the key.
- **Device key** is the existing Routine installation key (`routine-installation-v1`, pinned by
  `routine-installation-npub-v1`). It is created once on first use. If the pin exists but the key is
  missing, the bridge reports `device_unavailable` instead of creating a replacement. Only the npub and
  fingerprint (`sha256` of the 32-byte public key) are exposed. The bridge never signs with it.
- No human key, NIP-44, key export or generic event signing.

## Launch environment

Agent Host adds these variables only to Installed CLI jobs, and only while the bridge is listening:

| Variable | Value |
|---|---|
| `AMBULANDO_HOST_BRIDGE` | `v1` |
| `AMBULANDO_HOST_SOCKET` | `<per-user temp dir>/ambulando-host/bridge.sock` (directory 0700, socket 0600, owned by the user) |
| `AMBULANDO_HOST_SESSION` | Per-job token: 43-character base64url form of 32 random bytes. Agent Host keeps only its SHA-256 in memory |
| `AMBULANDO_AGENT_NPUB` | The agent's npub |

The socket lives outside the helper's private root, which Seatbelt denies to CLI jobs.
The CLI must not persist or log the token. If the bridge variables are present but the
bridge fails, the CLI fails closed rather than falling back to a local key.

## Authentication

A request succeeds only when all of these hold:

1. The peer's uid is the helper's uid.
2. The peer process is the job's launched process or a live descendant. The start time of the launched process is checked, so a reused pid fails.
3. The token matches an open session.
4. The job is still `running`, and its workspace binding is still enabled with the same authority for the same agent.

Agent Host closes the session when the CLI process finishes, including after cancellation or failure.
A failed check returns `unauthenticated` or `session_expired`.

## Framing

Each request uses a unix stream socket. Each connection carries one request and one
response. A frame is a 4-byte big-endian length followed by UTF-8 JSON, with a
maximum of 1 MiB. Every request includes `"v": 1` and `"session": "<token>"`.
Errors use `{"v":1,"ok":false,"code","message"}`.

## Operations

### `hello`

Returns `agent {id, npub}`, `device {npub, fingerprint}` or `device_error`, and
`operations: ["hello","sign_nip98","sign_message"]`. `expires_at` is `null`, because
the session ends with the job. It also returns a `context` snapshot taken at admission:
`origin`, `workspace_id`, `app_npub`, `scope_id`, `channel_id`, `thread_id`, `task_id`,
`trigger_message_id`, `job_id` and `job_kind` (`chat|task|local|routine`).

Unknown fields are omitted. Only lowercase UUID routing values are passed through.
A `local` job has no binding, so `sign_*` returns `no_workspace_binding`. Channel,
thread and task are defaults for replies. They do not limit signing. Explicit
destinations elsewhere in the session workspace are signed, and NStack decides
whether they are permitted.

### Public notes (Mac 411)

Bound sessions add `nostr_publish` to the operations in `hello`, except during repair.
Send only `v`, `session`, `op` and top-level `content` (nonblank string up to 4096 UTF-8 bytes).
Agent Host asks the Mac user to approve the quoted text once for the displayed bot and relay list.
Cancel is the default. The prompt expires after 20 seconds. The host checks the requesting socket, process and
job authority again before signing a kind 1 note with no tags and before each relay send.
Only matching positive relay OK frames count. Success returns `result.event_id` and
`result.relays` containing only acknowledging URLs. A lost response can mean the note
was published. Do not retry automatically.

Sandbox launches set `AMBULANDO_HOME` to private per-run storage (0700), removed on
normal completion. CLI caches do not carry over between jobs. This does not expand
record-sync permissions or provide any credentials.

### Routine step data

A Routine attempt also supplies `routine_id`, `version_id`, `occurrence_id`, `step_key`,
`attempt_id`, `attempt_no`, `upstream_steps` and, for repair, `repair_only`.
The host advertises `routine_step_data` for active data attempts. Send
`body_base64` as standard Base64 of the UTF-8 JSON request for read, list or write.
The host checks process ancestry, session, channel, subject, occurrence, attempt
and allowed steps. It returns a JSON `result` object or `step_data_conflict` with
`current_revision` for a confirmed stale write. It rejects direct App Data signing.
The executor constructs the filtered queries and insert batches and checks the
saved bytes on readback. Repair can only read and write the current step.

The general CLI providers cannot confine tools to the Ambulando CLI while
preventing other filesystem and network effects. The executor therefore reports
`repair_unavailable` and preserves the first answer when isolation is unavailable.
A prompt or a folder allowlist alone cannot authorize repair.

An owner or manager must explicitly approve Ambulando App Data v8 before
using saved step data. This uses the existing channel read and write permissions.
The host limits a job to its own and authorized upstream steps. The underlying
table remains channel-visible. Update the CLI and host together.

The executor splits up to 512 KiB of canonical JSON into 32,768-character
Base64 chunks and inserts them atomically. A run accepts only the ordered
attempts, revisions and byte digests that its host acknowledged. The signed
completion points to the current attempt, revision and SHA-256. For more than
one revision the optional `history_sha256` covers the UTF-8 lines
`attempt_id:revision:data_sha256` in ascending revision order, joined by LF
without a trailing LF. Runs verifies this digest before displaying history.
An older reference can still verify the current revision independently.

#### Eligibility for automatic repair

Check both provider execution and bridge authority before opening a repair
attempt. The bridge verifies the calling process belongs to the attached
process tree. It cannot prevent that process from using other tools or
contacting other services independently.

| Execution path | Why automatic repair stays disabled |
| --- | --- |
| Ordinary Claude Code, Codex, OpenCode and Antigravity | The adapters allow general provider execution. Denying a permission request or excluding external MCP configuration does not remove all unrelated tools. |
| Claude subscription token | The process policy permits only the verified Claude executable. The installed Ambulando CLI cannot run as a child. File tools remain available. |
| Managed Tinfoil and ordinary Pi turns | Ordinary Routine-only mode blocks every tool. No other provider can borrow the OpenRouter adapter. |

For a Pi agent configured with BYO OpenRouter and a bound expected-data
step, the worker uses the existing inference gateway and configured model.
Each attempt makes one non-streaming completion before creating any Pi
registry or session. The initial `save_step_data` call takes an object and
a prose answer. Repair accepts only the object. The model must support
forced function calls. Missing, mixed or multiple calls fail closed.

The host passes canonical JSON on stdin to
`~/.local/bin/ambulando routines step-data set --json-file - --expected-revision N --json`.
The CLI alone receives the bridge lease. Repair checks the schema before
writing and requires the opening revision to match the failed revision.
Readback must match the attempt ID and number, next revision, submitted
bytes and digest. A denied repair leaves the first revision available.
Run `swift test --filter testPiInstalledCLIRepair` from AmbulandoLocalAgent
with runtime dependencies installed to exercise the worker and installed
CLI against loopback inference and step-data fixtures.

An eligible adapter must start a fresh turn without the original task,
session history, project instructions, hooks or folder grants. Supply the
schema, validation errors and prior output as untrusted data. Expose only
a typed step-data tool that invokes the installed Ambulando CLI with fixed
operation and scope, with no model-selected paths, commands or extra flags.
Bind the bridge to the CLI process tree. Enforce one repair turn and one
conditional write against the failed revision. Verify the new attempt,
revision, canonical data and schema on readback before accepting success.
Never extract a replacement value from assistant prose.

The injected runner tests exercise orchestration. Before enabling a provider,
test its real tool boundary with unrelated filesystem, shell, network and
other-tool requests. Check that denial leaves the first answer and saved
revision available and that no further turn starts.

### `sign_nip98`

The request is `{method, url, body_sha256, created_at, source_message_id?, body_base64?}` and the response is
`{authorization: "Nostr <base64 event>", app_npub}`.

- `method` must be one of GET, POST, PUT, PATCH or DELETE. The URL must be absolute, with no userinfo or fragment.
- The origin must equal the binding origin, and a workspace path must use the session workspace.
- The method and path must pass the helper's existing `AgentSigningPolicy` allowlist. It permits `/me`, `/members`,
  `/agent-notifications*`, `/channels/…`, `/tasks/…`, agent-activity writes and `GET /api/v4/flightdeck-pg/workspaces`.
- From Mac build 322, bridge sessions also permit these GET-only CLI read routes:
  - `/scopes`
  - `/scopes/{id}/channels` and `/scopes/{id}/tasks`
  - `/threads/{id}`
  - `/messages/{id}`
  - `/docs/{id}`, `/docs/{id}/body` and `/docs/{id}/comments`
  - `/files/{id}` and `/files/{id}/object`

  Each `{id}` must be a lowercase UUID. The helper's own requests do not use this set.
- From Mac build 323, bridge sessions also permit the CLI's own Tower record-sync protocol v2 cache
  client (`core/remote-sync.mjs`). Every request must carry `protocol_version=2` and nothing broader:

  | Operation | Method and path under `/record-sync` | Query and body |
  |---|---|---|
  | Register | `POST /clients/{client}` | Only `protocol_version`. `body_sha256` must be the SHA-256 of an empty body. |
  | Page | `GET` (no subpath) | `client_id` is required. Optional `cursor` is a lowercase UUID, and `limit` is 1–200. Nothing else is allowed and there is no payload. |
  | Acknowledge | `POST /clients/{client}/ack` | Only `protocol_version`, with a payload. |
  | Checkpoint | `GET /clients/{client}` | Only `protocol_version`, with no payload. |
  | Retire | `DELETE /clients/{client}` | Only `protocol_version`, with no payload. |

  `{client}` and `client_id` are lowercase UUIDs other than the nil UUID. Query names cannot repeat, and
  values cannot be percent-encoded. Tower keys record clients by workspace and actor, so these calls reach
  only the agent's own cache checkpoints. Priority, repair, repair-manifest, context, adoption, large-record
  chunks, the legacy `/sync` feed and protocol v1 stay denied, as they do for the helper's own requests.
- From Mac build 335, only `GET /api/v4/storage/{object}/content` accepts and requires
  `source_message_id`. Both IDs must be lowercase UUIDs. The exact bound origin and path
  are required, with no query, fragment or payload digest. The helper signs its own fresh
  message GET in the bound workspace as the agent and checks the returned workspace,
  message ID and attachment list. It rejects redirects, responses over 4 MiB and lost
  session authority. It never caches permission. Older clients that omit the field fail closed.
  Membership requires the top-level `message.attachments` array. Legacy records with only
  `message.metadata.attachments` are unsupported. The CLI accepts omitted `size_bytes` and
  checks numeric values against downloaded bytes. A string-encoded size fails that check.
- Other routes, including approvals, search and other storage operations, return `operation_denied`.
- `body_sha256` is 64 lowercase hex characters. It is required for POST, PUT and PATCH, including the SHA-256 of an empty body.
- `created_at` is an integer within 60 seconds of the helper clock.

The signed kind 27235 event has empty content. Its `created_at` is the requested value.
Its tags are exactly `[["u",url],["method",M]]`, followed by `["payload",body_sha256]`
when present. It has no nonce, so the CLI can compare the signed event with its request.
The CLI sends `x-flightdeck-pg-app-npub: <app_npub>`.

### `sign_message`

The request is `{workspace_id, channel_id, thread_id?, message_id?, revision?, mentions_sha256?, body, created_at}`
and the response is `{event}`.

- `workspace_id` must equal the session workspace. Otherwise the result is `workspace_denied`.
- IDs are lowercase UUIDs, and `revision` is a non-negative integer.
- `mentions_sha256` is 64 lowercase hex characters. `body` is non-blank and at most 64,000 bytes.
- `created_at` must be within 60 seconds of the helper clock.

The signed kind 33358 event has `content = body`, byte for byte. Its tags are, in order:
`protocol=flightdeck_pg_message_instruction`, `body_sha256`, `workspace_id` and `channel_id`.
They are followed by any of `thread_id`, `message_id`, `revision` and `mentions_sha256` that were supplied.

## Error codes

`unauthenticated`, `session_expired`, `bad_request`, `unsupported_op`, `no_workspace_binding`,
`origin_denied`, `workspace_denied`, `operation_denied`, `signer_unavailable` and `device_unavailable`.

## Checks

```sh
swift test --package-path AmbulandoLocalAgent --filter HostLaunchBridgeTests
# Interop with the CLI adapter (opt-in):
AMBULANDO_TEST_CLI_HOST_MODULE=<cli package>/core/host.mjs AMBULANDO_TEST_NODE="$(command -v node)" \
  swift test --package-path AmbulandoLocalAgent --filter cliAdapterInterop
# Real attachment download using the Swift socket and loopback HTTP fixture
AMBULANDO_TEST_CLI_ROOT=/path/to/ambulando-skills AMBULANDO_TEST_NODE="$(command -v node)" \
  swift test --package-path AmbulandoLocalAgent --filter storageRequiresFreshBoundAttachment

# Real `ambulando sync` inside two sandboxed jobs, against the CLI repo's loopback NStack double (opt-in):
AMBULANDO_TEST_CLI_ROOT=<cli package> AMBULANDO_TEST_NODE="$(command -v node)" \
  swift test --package-path AmbulandoLocalAgent --filter cliRecordSyncInterop
```

The record-sync interop runs `host status`, `sync` and `sync status` in two jobs. The first job registers
and pages a snapshot and a delta. The second resumes from the committed cursor without registering again.
The test then Schnorr-verifies every captured request as the agent with the app header. It reads the
store's read-only SQL views and checks the scopes, channels, threads, messages, tasks and sync state,
including an applied delete. It checks that the device npub and fingerprint match the pinned Routine
installation key in both sessions. It also checks that repair, priority, protocol v1 and a register with a
body are refused end to end. `ambulando query` itself is refused inside bridge jobs by the CLI router, so
the SQL check uses the store's `queryDatabase` directly.

The suite covers a real socket and a sandboxed helper-launched CLI whose child process uses the
bridge. It also covers non-descendant and reused-pid peers, job and binding revocation, origin,
workspace and route denials, exact event tags and device-key reuse.

## Not covered

- Ordinary Pi Durable jobs outside the dedicated Routine save path.
- CLI routes beyond the read and record-sync sets above: approvals, search, storage upload, edit leases and document or file writes. Widen it only with an explicit route list.
- Live record-sync against a real Tower workspace. The interop uses the CLI repo's NStack double, which does not verify Schnorr signatures itself; the test verifies them separately.
- Publishing agent-to-device registration to NStack.
- Claude subscription-token launches, which block shell tools, so the CLI cannot run there.
- Live use on a MacBook. That needs a signed install and an enrolled workspace.

### Quick Data

A job with the advertised `quick_data` operation can send `artefact_id` and
`body_base64` alongside the usual `v`, `session` and `op` envelope. Use the
stable channel File UUID. The helper checks the job's workspace and channel,
resolves the authenticated actor and verifies the File. A supplied
`workspace_id` or `channel_id` must match the job. The helper never accepts a
caller-selected server, table, owner or signing target.

Encode a UTF-8 JSON request as standard Base64. For example, the decoded body
for a title read is `{"seq":1,"op":"get","key":"title"}`. The outer result
contains `{"seq":1,"result":...}` or `{"seq":1,"error":"Conflict"}` or
`{"seq":1,"error":"Quick Data unavailable"}`. Check both envelopes.

| Operation | Request fields beyond seq and op |
| --- | --- |
| get | key |
| set | key, data, version (0 for a new key) |
| list | optional collection (omit for shared values) |
| add | collection, data object |
| update | collection, id, version, data object |
| delete | collection, id, version |

Read the latest version before editing. Shared values are editable by channel
writers. Responses can only be changed by their creator. Lists expose row IDs,
versions, creator IDs, ownership and decoded data. File revisions share one
data set. Each viewer capability expires with its document.

The operation requires a reachable, standard workspace with the verified
Ambulando v11 profile. It does not queue offline changes or accept protected
workspace writes. After a timeout, read back before retrying an insert.

# Run an assigned Routine on Mac

Use a standard HTTPS workspace with verified App Data v6 and the execution
admission, history and inline result contract. E1 remains closed to this
path. Use a test channel and harmless data. Channel readers can see inputs
and results. Do not put credentials in prompts or inputs.

## Build and verify the machine

Use Xcode 26 with its macOS SDK, Bun and Node 22.19 or newer.
Run `scripts/mac-install.sh --local` on the target Mac. For a build without
installation add `--no-install`. Verify the build in About. Unlock Ambulando
and turn on Agents. The host must be running and its vault unlocked.
An ordinary ad hoc build can enrol a new machine without provisioning profiles.
Existing protected vaults retain their [signing requirements](mac.md#routines-and-mac-signing).

## Enrol this Mac once per workspace

In build 320, open **Routines → Devices** from the workspace sidebar.
No channel selection is required. A workspace manager checks the server,
workspace, device name and fingerprint and confirms **Enrol in workspace**.
The host reuses the encrypted installation key. No copying is required.
A new binding starts with no access. A missing device service, sign-in or
permission leaves the directory unconfirmed. Refresh before retrying.

Open **Groups**, select a custom group and find **Routine Devices**, or
manage membership from **Routines → Devices**. Give the group explicit
channel read and write permission. For inputs also grant document or file
read permission. Check nested groups when removing access. Device membership
is maintained separately from the people count and ordinary agent list.
Refresh to see changes from another Mac. The server checks live permission
at execution time. Removing the device from one group leaves other grants intact.

Use **Revoke** to end this workspace binding. Fresh enrolment requires a
new confirmation and creates a different binding with no inherited access.
A missing installation key blocks execution. Revoke the matching lost
device in each workspace before using **Replace lost key**. The app checks
revocation in the selected workspace only. Replacement affects this Mac
across workspaces. Locked, corrupt or mismatched keys need separate recovery.

## Migration and interrupted runs

Existing channel-bound P-256 and Nostr assignments keep their original
keys and history. Stop the old schedule and reconcile any effects before
migrating. Have the custodian retire the old binding. Enrol the workspace
device, save a new edition and confirm reassignment against
the current predecessor. Choose **Enable on this Mac** to register the replacement schedule.

Build 380 requires the NStack bound execution update, including the App Data
execution SQL. Only the assigned machine starts a run. A signed start consumes
its occurrence permanently. Old claim and renewal timestamps have no effect.
If interrupted after starting, inspect **Recent Runs** for any effects.
The host skips that occurrence and continues with later schedule slots.
An uncertain network response leaves the same slot pending for reconciliation.
There is no automatic takeover. Disabling a local schedule leaves the binding intact.

## Roles and first run

1. Set up each local agent the Routine uses on the assigned Mac, with workspace
   access and any folder or tool grants it needs. In **Routines → Overview →
   New Routine**, choose a Scope and then a Channel. The builder also asks for a name, enrolled Routine
   Device, optional schedule (manual by default) and the
   first agent's opening prompt. **Add step** offers **Agent**; **Function** is
   shown as coming soon. Each step picks its own agent. Select an earlier
   step's **Final reply** (`<step>.result`) to pass it on. Several steps
   receiving the same reply run in parallel. A step selecting several replies
   waits for all of them (a join). Validation blocks cycles, broken references
   and unsupported kinds. The preview shows the waves and resolved inputs.
   **Save version** writes the canonical edition in one atomic batch and
   returns `@[Name](mention:routine:<id>)`. Editing saves a new version and
   keeps unknown configuration keys and triggers. The same definitions are
   written by the Ambulando CLI.
   Each agent step can optionally define **Expected Data** (`config_json.expected_data`)
   using typed variables (**Text**, **Number**, **Percentage** 0–100, **List**) or
   lossless **Advanced** mode for nested JSON Schema (which is preserved when
   switching views). Steps with Expected Data preview the read-only **Ambulando CLI**
   instructions (`ambulando routines step-data set` / `get`) and generated JSON Schema,
   and can enable optional **Validate saved data** (with one corrective retry by default).
   Expected Data requires a CLI-capable agent and is incompatible with `apple_on_device`.
2. Build 342 selects this Mac by its enrolled key when available. A new
   manual routine starts active. Scheduled routines start paused.
   Saving a draft skips assignment. Editing keeps the existing state and
   moving channels pauses the routine. Use **Enable Routine** with care
   because existing installed schedules can resume.
3. Saving an active version for this Mac or confirming **Run** checks
   the exact assignment. If none exists, Ambulando requests the initial
   assignment with channel management permission and verifies the result.
   A cancelled or different assignment requires **Technical details → Review assignment**.
   Check for earlier effects before changing devices. A device change
   requires a new version. Neither saving nor testing installs a schedule.
   A 404 can indicate missing permission or an older server without direct
   assignment support. Have the administrator check both before retrying.
   For an active edit on the same device, Save or Run can advance a direct
   assignment to the latest proposed edition. Earlier answers stay with
   their original version. Choose **Enable on this Mac** for the new version.
4. Choose **Run** and fill any required fields. A channel manager on another
   Mac can queue a manual run for a workspace device. The unlocked assigned
   Mac checks for requests every 30 seconds with Agents enabled. A pending
   request waits for that Mac. Legacy desktop bindings require local launch.
   Confirm **Run privately** or **Run & post** according to the saved destination.
   **Preview** runs real steps with real agent and folder access. It never posts
   the result. Channel readers can still see inputs and results in run history.
   The Routine's history
   lists every step with its agent, final reply or error. A failed step is
   recorded with `failed_step`, `error` and `error_code`; later joins do not
   start. Confirm the results again after reopening.
   If unconfirmed, check history before retrying. A second manual launch
   is a new request. Check prior effects before requesting a new run.

## Runs on Mac

Open a Routine and choose **Runs**. **Overview** returns to the edition
review and **Edit** opens the builder. The workspace **Runs** page covers
all accessible channels. Filter by status, edition or device. Each day lists
newer attempts first. A claim alone cannot establish that an agent is still
working. The active section requires a running local journal entry and a busy
execution lock. **Refresh status** checks for newer evidence.

The Mac matches a launch by source only until its occurrence is known.
A later success for the same Routine cannot settle a different attempt.
Expand a run to inspect recorded step details, timing, validation status,
available output and expandable **Saved data** variables plus raw JSON.
When a step's durable structured output is stored in NStack (including outputs
over 64 KiB omitted from the inline completion summary), expanding the run
retrieves saved revisions on demand from the channel's App Data rows.
To enable this optional feature, review **Manage Workspace → NStack Schema**
and approve version 8 over version 7. Deferring leaves existing Routines usable.
Approval adds an empty history table. It does not backfill old runs or edit
existing editions. Steps that request saved data need a standard workspace,
a compatible host and CLI, and channel access for the executor.
**Run again** opens the current edition for review and normal authorization.
Confirming starts a separate occurrence. To recover an existing post, use
the delivery controls instead.

Select finished rows and choose **Dismiss on this Mac**. Use **Undo** for the
last batch or **Show dismissed** and **Restore** for a single row. Dismissal
is local to this Mac and scoped to the signed-in workspace, Routine and
edition. A changed outcome appears again. Active, pending and uncertain
attempts stay visible.

## Reading a run in progress

A claim shows that an executor took the run. Elapsed time starts at admission.
For manual runs on this Mac, the host can also report the active step, agent,
local job and a provider session ID when supplied. Prompt sent means the Mac
passed the prompt to the worker. It does not confirm a model response. The
local activity record contains identifiers and fixed status labels only.

When opening Routines again, the Mac can display recent names and states for
up to two minutes in the same signed-in workspace and channel context. Opening
a cached row waits for the refreshed library to confirm access.

## When a Test run stops before launch

From Mac build 337, **Run did not start** with an HTTP status identifies
which server check failed. The Mac checks the assigned device first and
then the current assignment, including checks for child Routines. A failure
here can appear in local history even though the Mac never sent this attempt
to the execution host.

For a device check returning 403, verify your own channel access and the
device’s group access to that channel. For an assignment check returning
403, verify your account’s channel access. For a 5xx response, check service
availability. Keep the source ID, failed check and HTTP status for support.
Older builds showed only `routine_ledger_unavailable` for either failure
during Test run. Avoid running a real Routine just to collect diagnostics.

## Moving a Routine

Select **Edit Routine**, choose a Scope, then choose a Channel in that scope.
Saving a move keeps the Routine ID, pauses it and writes a new version.
The server checks both channels. Earlier versions and runs stay under their
original permissions. Use **Recent Runs** or the original message's **Run**
pill to inspect them. A scope change clears the old channel selection.

If the assignment blocks a move, stop the local schedule and check for
running work. **Cancel current assignment** is a separate action. It stops
future execution even if the move is abandoned or rejected. Save again to
move, then enable the Routine and explicitly assign the new version.
A server without move support can reject this save.

## Results and delivery

Under **When finished**, choose **Keep private** or a channel. New Mac
Routines start private. Choosing a channel also selects the Routine's own
channel. Review the move warning before changing an existing assignment.
The saved choice governs scheduled runs and **Run & post**. Older editions
without a saved choice stay private for both scheduled and manual runs. A single final step supplies its answer automatically.
For parallel branches choose a final step. The builder maps the output
`result` to `<step_key>.result` (for example `result.result`) and retains
existing custom output mappings. The assigned host uses only
the selected agent's final reply or function result. Failed and empty runs
have short fallback messages. When the reply exceeds the single 8,000-byte
chat post, the post directs readers to the run. Open **Run** or **See Run** for the exact execution.
**Routine** opens its current details. **Edit Routine** opens its editor.
These references do not grant permission.

The host records local attempts and retries pending delivery by occurrence
without running the steps again. A completed execution does not confirm chat
delivery. Delivery requires a compatible server and access to the original
destination. **Retry saved result sync** checks for an existing signed
completion first. A missing completion can be submitted only with the
original start ID, matching binding and an available signer. A legacy
desktop-only key cannot sign in the background. **Retry delivery only**
uses the verified completion and the original occurrence, which the server
uses to deduplicate a lost acknowledgement. Neither retry runs the agent
or its tools. A local answer by itself cannot authorize a new post.
If the host confirms there is no completion and the original start has
changed, or the legacy signer is unavailable, the run shows
**Saved locally**. Automatic retries stop. Open **Show saved answers on
this Mac** to read the output. A failed receipt lookup leaves sync pending.

Signed inline history accepts 65,536 bytes. If the full record
does not fit, the signed receipt includes step status and a notice identifying
the execution Mac as the place to read the answers.

On that Mac, expand the run in **Runs** and choose **Show saved answers
on this Mac**. The host saves public step text and structured data separately
from launch diagnostics, under the private host directory, scoped to server,
service, workspace, app, owner, channel, Routine, version and occurrence.
Use **Export output** before **Delete local output** if you need to keep
a copy. The host checks for a single completed journal entry, a posted or
private receipt, no queued delivery and exclusive launch and execution locks.
Deletion removes only saved answers. It preserves the journal, delivery
receipt, shared history, Routine and chat. New confirmed posts retain a local
message reference for **Open chat post**. Older posts may lack this reference.
Local answers do not sync to another device. Partial answers stay local, are labelled separately,
and never feed later steps or post to chat. A provider may stop before sending
any public text. Earlier runs with no saved output cannot be reconstructed
from a failure message or from Pi's temporary session database after cleanup.

## Supported bounds

- Each Agent step runs on the local agent named by its `config_json.agent`,
  through that agent's own enabled binding for the same workspace, app and
  trusted owner. The first agent step's agent must be the assigned executor.
  A missing, stopped or unbound agent fails the run before it starts.
- Agent steps run as real local sessions (CLI, OpenRouter Pi or managed relay)
  limited to that agent's existing explicit folder, internet and unattended-tool
  grants. An agent without folder grants stays tool-free. Mapped inputs are
  passed as data. The final reply becomes `<step>.result`; a JSON object with
  only a nonempty `result` string and a `data` value is also accepted.
  Later steps receive the complete mapped value. Explicit
  `provider: "apple_on_device"` selects Foundation Models on macOS 26.
- Chat and Routine use the same agent instructions and prompt sections.
  The Routine source identifies the step and occurrence. There is no thread
  history or channel default for an unattended step. The host omits output
  token limits for OpenRouter and managed inference. Provider constraints,
  context windows, spending grants and configured call counts still apply.
- Pi continues tool rounds in the same session. Only a completed assistant
  answer with a normal finish and no pending tools can succeed. If a provider
  stops or disconnects, available public text is marked partial. Reasoning
  deltas, tool calls and provider diagnostics are excluded from saved answers.
  A failed completion does not restart the step. Check side effects before
  manually starting another run.
- Unattended session sandbox, verified by `RoutineSandboxTests` under the real
  `sandbox-exec` profile in a synthetic workspace:
  - A Routine session is never wider than the same agent's chat job. Pi drops
    unrestricted local execution. The Routine bridge signs only the base agent
    routes for its own workspace; CLI read routes, record sync and other
    workspaces are refused.
  - Every provider gets kernel denial of writes to read-only grants and of
    reads and writes to the host private root, Keychains and the identity vault.
  - Pi tools read and write only explicit grants. The kernel confines every Pi
    write, including bash, to read-write grants and the run's scratch directory.
    With internet off, outbound sockets fail with `EPERM`. Without folder grants,
    any tool attempt blocks and fails the step, even if the agent has internet.
  - Codex launches are kernel-confined to the workspace, read-write grants and
    temporary or Codex state directories.
  - Known limitations, shared with chat:
    - The kernel profile allows reads by default, so bash in Pi or a CLI can
      read unprotected files outside grants.
    - Claude Code writes outside grants are limited only by its own permission
      mode, unless an approved subscription launch adds write roots. Unattended
      CLI tools ("approve all") remove that limit.
    - Installed CLIs always keep network access to reach their providers; the
      agent's internet grant governs only Pi.
    - Seatbelt treats this Mac's own addresses as local, so services listening
      on the Mac stay reachable while internet is off.
    - Mapped inputs are untrusted data that can steer a tool-capable agent.
      Check input sources and tool access before assigning the edition.
- A read action has `kind`, target UUID, positive row `revision`, optional
  `whenTrue` boolean input name and exactly the matching permission
  (`document.read`, `html_artefact.read`, `napplet.read` or `file_data.read`).
  Reads are bounded UTF-8. File data can select a JSON key using a mapped
  `field`. HTML and Napplet code are inert. No arbitrary script execution,
  document writes, private Napplet data, file publication or multipart output.
- A `trigger_routine` action requires `routine.invoke`, target Routine UUID,
  revision, child edition UUID and digest. The assigned child must list
  `{"kind":"routine","source":"parent-uuid"}`. The graph uses one executor,
  channel and binding, at most eight levels and sixteen distinct subjects.
  A parent holds its run reservation while releasing the worker permit.
- For a paused scheduled Routine, choose **Enable** on the selected Mac.
  Confirm unattended execution once. Ambulando checks the device, resumes
  the workspace Routine, prepares its assignment and registers the schedule.
  **Workspace active** alone does not establish readiness. Check the Agent
  Host status and next run in Routine details. If registration failed or an
  earlier assignment exists without a schedule, use **Enable on this Mac**.
- When unlocked, the selected workspace periodically checks for active
  scheduled versions authored by the signed-in human with no prior assignment.
  Recovery requires this Mac’s verified key, no manual inputs and normal
  assignment permission. Any prior decision prevents automatic installation
  of a missing schedule, preserving deliberate local stops and cancellations.
- Agent Host persists the schedule for this assigned edition
  and its cursor in the encrypted Agent vault. Scheduling can continue after
  the app quits and resumes after host restart and vault unlock. Use **Stop
  Agent Host schedule** to withdraw local consent. Only empty inputs
  are supported. Catch-up starts when enabled.
- **Enable automatic runs** authorizes API and event triggers for this unlocked
  app session. Re-enable after quitting or locking. Event launches take empty inputs.
  An `nstack_event` trigger pins source Routine and version UUIDs and watches
  completions of admissions since activation. An `api` trigger pins the caller
  actor UUID. The caller uses its own signed admission with a stable source
  UUID. The executor reads pending admissions. The server deduplicates
  occurrences across restarts. A watch checks every 30 seconds.
- **Disable Routine** sets the workspace `routines.state` to `paused` from any
  client. Agent Host schedules stay installed and skip their slots while paused
  (status "Paused in workspace"); **Enable Routine** resumes them. Skipped
  slots are not caught up later.
- The host signs a single start per run and uses a 64 KiB inline result ceiling. A missing
  grant, revoked binding, changed edition or uncertain result fails closed.
  There is no automatic failover. Use a newly assigned edition for changes.

## Delete a Routine

Choose **Delete Routine…** beside the Routine in the list or in its details.
Check the name before confirming. This also works for saved drafts. To discard
unsaved builder changes, choose **Cancel**.

Deletion requires an online workspace and Routine write access. It archives
the displayed revision for everyone. If it changed, review the refreshed
Routine before confirming again. Scheduled, triggered and manual launches
stop. Claimed work can finish, and versions, run history and chat remain.
The host checks the workspace before launching and removes verified archived
schedules during recovery or at the next due slot. While offline it keeps
unverified entries dormant.

## Manual input rules

The execution host requires exactly the declared names and at most 16 KiB
of encoded data. The editor binds ordinary fields as text. For an action
condition, the Mac follows the step mapping back to its declared routine
input. The confirmation must be true because `RoutineAction.checkCondition`
rejects false and missing flags. Automatic triggers supply no manual values.

## Owner manual runs on workspace Macs

When the execution head is absent, an owner can request a manual run on
the enrolled workspace Mac using the existing v10 declaration table. Both
Macs must use the same unlocked owner identity. The receiving Mac must have
Agents enabled. Leave the schedule disabled when testing manual pickup.

The first edition keeps the routine key. A later manual edition uses its
version UUID if the routine key already holds another edition. The host checks
the owner signature, edition digest, current binding and active state. A paused
request stays queued. The installation journal protects against replay.

Row revisions control concurrent writes. Only a verified installation receipt
bound to the signed request and state establishes a claim or completion.
The owner encrypts inputs and returned answers to self with NIP-44. Answers
larger than 16 KiB are omitted from the declaration. Synced run events omit
manual inputs, output and error details. The edition, routing metadata and
status remain visible to channel readers. Explicit chat posting still requires
both the request and the edition to allow it.

For a two-Mac check, queue while the host is offline, pause before reconnecting,
then resume and verify one execution. Check the requesting Mac for the returned
answer and inspect declaration and history payloads for test strings. Run a
second edition and verify the first declaration remains intact. Repeat after
a host restart and confirm the original occurrence does not execute again.

Legacy plaintext requests beyond the initial revision and invalid receipts
appear as unconfirmed. The host never automatically retries these records.

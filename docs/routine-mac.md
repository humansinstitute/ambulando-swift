# Run an approved Routine on Mac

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

## Migration and interrupted runs

For a P-256 assignment, preserve the original binding and history. Enrol the
new installation using **Machine setup**. Ask for a new edition of the same
Routine with the new binding UUID. After independent approval, the custodian
selects **Assign approved edition**, reviews the predecessor and destination
and confirms **Reassign**. A changed head requires another review. An existing
P-256 binding can still run manually with its original service and key.

If a schedule reports a blocked claim, check **Recent Runs** and the effects
of the earlier attempt. A matching completion advances the local cursor
without repeating steps. Never reclaim an expired lease. Stop the old schedule,
wait for any live lease to expire and use the reassignment procedure with a
newly approved edition. Enable its schedule separately. Past occurrences
remain in history. No local schedule change revokes a server binding.

## Roles and first run

A single owner cannot bootstrap approval alone. The channel custodian needs
`channel.grants.manage` and channel read access. In the originating channel
open Routines → Machine setup. Grant reviewer access to a different human
member with channel access. The reviewer must be independent of the edition
author. An existing valid grant can be reused.

1. Opening Machine setup prepares the local installation key if absent.
   A repeat visit reuses the existing key. Setup alone grants no authority.
   Independently check the full public fingerprint, suite, agent npub,
   server, workspace and channel before confirming enrolment. Save the
   returned binding UUID. Reopen setup to check persistence. Reconcile any
   uncertain response before another attempt.
2. Configure the local Pi agent with its approved OpenRouter provider.
   Ask it in channel chat to validate then propose the following draft after
   substituting the binding UUID. Do not substitute the registry device ID.
   No folder, shell, web or host tools are needed during execution.

```json
{
  "name": "Hello test",
  "summary": "Uppercase a harmless agent response",
  "device": "replace-with-binding-uuid",
  "inputs": [],
  "outputs": {"answer":"upper.data"},
  "steps": [
    {
      "key":"ask", "title":"Say hello", "prompt":"Return exactly {\"result\":\"Greeting\",\"data\":\"hello\"}",
      "dependencies":[], "permissions":[], "inputs":{}
    },
    {
      "key":"upper", "title":"Uppercase", "prompt":"Convert text",
      "dependencies":["ask"], "permissions":[], "inputs":{"text":"ask.data"},
      "functionSource":"{\"input\":\"text\",\"label\":\"Answer\",\"operation\":\"uppercase\"}"
    }
  ]
}
```

3. The reviewer opens the proposal in the same channel, checks the binding,
   digest, permissions, effects and mappings, then selects **Approve Routine**.
   The custodian refreshes and selects **Assign approved edition**. This
   operation requires explicit confirmation of any previous assignment.
4. On the assigned Mac select **Run once** with `{}`. Expect a verified stored
   answer of `HELLO`. Refresh **Recent Runs** and expand the entry. Confirm
   both step results, the mapped output and the occurrence after reopening.
   If unconfirmed, check history before retrying. A second manual launch
   is a new request. A failed or expired claim needs custodian reconciliation.

## Supported bounds

- Tool-free Pi uses the configured OpenRouter model. Managed relay and CLI
  providers cannot be substituted. Explicit `provider: "apple_on_device"` on
  an agent step selects Foundation Models on macOS 26 with Apple Intelligence
  available. A model must return just a JSON object with `result` and `data`.
- A read action has `kind`, target UUID, positive row `revision`, optional
  `whenTrue` boolean input name and exactly the matching permission
  (`document.read`, `html_artefact.read`, `napplet.read` or `file_data.read`).
  Reads are bounded UTF-8. File data can select a JSON key using a mapped
  `field`. HTML and Napplet code are inert. No arbitrary script execution,
  document writes, private Napplet data, file publication or multipart output.
- A `trigger_routine` action requires `routine.invoke`, target Routine UUID,
  revision, child edition UUID and digest. The approved child must list
  `{"kind":"routine","source":"parent-uuid"}`. The graph uses one executor,
  channel and binding, at most eight levels and sixteen distinct subjects.
  A parent holds its run reservation while releasing the worker permit.
- **Enable Agent Host schedule** persists consent for this approved edition
  and its cursor in the encrypted Agent vault. Scheduling can continue after
  the app quits and resumes after host restart and vault unlock. Use **Stop
  Agent Host schedule** to withdraw local consent. Only empty JSON inputs
  are supported. Catch-up starts when enabled.
- **Enable automatic runs** authorizes API and event triggers for this unlocked
  app session. Re-enable after quitting or locking. Event launches take empty inputs.
  An `nstack_event` trigger pins source Routine and version UUIDs and watches
  completions of admissions since activation. An `api` trigger pins the caller
  actor UUID. The caller uses its own signed admission with a stable source
  UUID. The executor reads pending admissions. The server deduplicates
  occurrences across restarts. A watch checks every 30 seconds.
- The live adapter uses one short lease per run, no automatic renewal, a
  120-second service timeout and a 64 KiB inline result ceiling. A missing
  grant, revoked binding, changed edition or uncertain result fails closed.
  There is no automatic failover. Use a new approved edition for changes.

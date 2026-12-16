# Run an approved Routine on Mac

Use a standard HTTPS workspace with verified App Data v6 and the execution
admission, history and inline result contract. E1 remains closed to this
path. Use a test channel and harmless data. Channel readers can see inputs
and results. Do not put credentials in prompts or inputs.

## Build and verify the machine

1. Use Xcode 26 with its macOS SDK, Bun and Node 22.19 or newer. In Xcode
   Settings → Accounts select the Apple team and download its manual profiles.
   Use an existing signing certificate and matching macOS profiles for
   `studio.otherstuff.ambulando.mac`, `studio.otherstuff.ambulando.mac.agent-host`
   and `studio.otherstuff.ambulando.mac.routines`. Each bundle needs its own
   Data Protection Keychain group, exactly `TEAMID.bundleIdentifier`. If the
   third App ID or profile is absent, the team administrator needs to supply
   it before testing custody. Keep library validation and hardened runtime
   enabled for the XPC service. Use an unlocked Secure Enclave Mac.
2. In a checkout on main, use the [signing preflight](mac.md#routines-and-mac-signing)
   and local Release installer. It discovers installed certificates and profiles.
   The installer replaces the local app. Add `--no-install --require-dp-keychain`
   to the final command for a strict build only.

```sh
git pull --ff-only origin main &&
scripts/mac-install.sh --preflight &&
scripts/mac-install.sh --local
```

   If any profile is missing, follow [profile setup](mac.md#provisioning-profiles-for-routines).
   The same page lists all three path overrides. Omit `--local` for a universal build.

3. Check the build in About and use the installed app path printed by the
   installer. For a system installation verify the service with these commands.

```sh
service=/Applications/Ambulando.app/Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc
codesign --verify --strict "$service"
codesign -d --entitlements :- "$service"
```

4. Confirm App Sandbox, the isolated group and the absence of debugger or
   library-validation exceptions. An unsigned, ad-hoc, Debug or unprovisioned
   app cannot exercise custody. Restart the local agent after installing
   so the running host matches the signed bundle. Enable the enrolled local
   agent in this workspace and ensure the operator is a trusted author.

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
   operation only creates a first assignment. It refuses an existing head.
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
- **Enable automatic runs** authorizes the exact edition for this unlocked
  app session. Re-enable after quitting or locking. Scheduled and event
  launches take empty inputs. Schedule catch-up starts when enabled.
  An `nstack_event` trigger pins source Routine and version UUIDs and watches
  completions of admissions since activation. An `api` trigger pins the caller
  actor UUID. The caller uses its own signed admission with a stable source
  UUID. The executor reads pending admissions. The server deduplicates
  occurrences across restarts. A watch checks every 30 seconds.
- The live adapter uses one short lease per run, no automatic renewal, a
  120-second service timeout and a 64 KiB inline result ceiling. A missing
  grant, revoked binding, changed edition or uncertain result fails closed.
  There is no automatic failover. Use a new approved edition for changes.

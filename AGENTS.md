# Ambulando Native Agent Instructions

## Mac testing and delivery

Pete deploys Ambulando Native to his local MacBook by pulling GitHub `main`
and building locally. When changes to Mac Native need testing, validate them,
commit them to `main`, and push `main` to the GitHub `origin` remote
(`humansinstitute/ambulando-swift`) before handing them back for testing.
Local commits or locally built app bundles alone do not deliver the changes.

Verify that GitHub `refs/heads/main` contains the delivered commit after the
push. Report the Mac build number and distinguish pushed source from an app
actually installed and tested on Pete's MacBook. Do not claim installation or
live verification without evidence.

Preserve concurrent work and existing remotes. Never force-push, rewrite
history, or discard unfamiliar changes to complete delivery. If a normal push
is blocked, report the blocker explicitly rather than claiming completion.

<!-- post-work-cleanup:v1 -->
## Build, simulator and test cleanup

Before declaring build/test work complete, remove the disposable outputs created by the task: temporary build trees, test results, simulator clones, emulator snapshots and scratch downloads. Shut down task-owned test devices and processes when finished. Preserve source, signing material, release deliverables, required evidence, installed user data and anything used by concurrent work. Check ownership and active processes before deleting shared caches or devices; use supported simulator/emulator tooling. Measure disk space before and after cleanup and report what was reclaimed, what remains and why. Cleanup is part of completion; workers must include it in their handoff. Retain large caches or test environments only with an explicit reason and a cleanup owner/time.
<!-- /post-work-cleanup:v1 -->

## NStack contract boundary

NStack is intended as a pluggable backend for independent apps. Use verified existing contracts for current Ambulando data, permissions, revisions and sync; preserve record identities and installed-client compatibility. Before proposing a NStack endpoint, table, server type enum or shared-contract change for a native feature, read the installed `wingman-be-free-platform` skill and `references/pluggable-app-boundary.md`. Keep application formats and business rules in Ambulando; identify a missing reusable platform capability instead of assuming a bespoke NStack endpoint is required. App-signed database access does not imply end-user row permissions, and source presence does not establish live availability.

## Ambulando project skill

Before designing, implementing or reviewing changes to Ambulando, read the installed `building-on-ambulando` skill (`SKILL.md`) and its affected-client references. It owns the shared local-first responsiveness rules, system boundaries and evolving-design guidance. If unavailable locally, read the canonical source at https://github.com/OtherStuffAI/wm-skills/blob/main/building-on-ambulando/SKILL.md and its linked references; do not silently skip it. Repository-specific instructions still apply.

## Required local-first E1 sync on Mac and iPhone

These rules take precedence over conflicting historical sync guidance.

- Keep the existing workspace switcher. Switching changes focus only. Every enabled
  workspace must continue syncing independently through the existing SyncEngine.
  Bind data, keys, grants, cursors, jobs and queued edits to the originating
  server, account, namespace and workspace throughout retries and switches.
- Normal login with the same identity and ongoing NStack sync must automatically
  obtain and verify E1 grants. Never require a transfer from Android, a separate
  encryption UI or a dedicated encryption worker.
- During background sync, verify signatures and decrypt protected records before
  writing them to the ordinary readable SQLite tables. Preserve record IDs and
  revisions. Keep standard records unchanged locally and on the wire. SwiftUI
  must observe local state only. Rendering, navigation and editing must never
  wait for sync, grant checks or cryptography.
- Commit each local edit and its durable outbox entry in one SQLite transaction.
  Before every send or retry, the background sender must verify the current
  grant, encrypt protected fields and sign the resulting payload in the original
  scope. Reconcile revision conflicts against verified readable data, preserving
  pending edits. Route resolved writes through the same outbox and protection checks.
- Fail closed if keys or grants are missing or invalid, protection is uncertain
  or verification fails. Keep affected work pending, preserve the last verified
  local state and never downgrade E1 or transmit protected fields in plaintext.
- Require regression tests that compare equivalent standard and E1 records in
  readable SQLite and inspect actual outbound payloads on first send and retry.
  Cover unchanged standard traffic, signed ciphertext without plaintext leaks,
  workspace switching during sync, scope isolation, offline edits, restart,
  reconnect, conflict resolution, missing grants or keys and recovery. Check
  interoperability against shared E1 test vectors and reject tampered inputs.


<!-- worktree-lifecycle:v1 -->
## Agent worktrees

- Create temporary Git worktrees under `~/.worktrees/<project>/<repo>-<task-id>/` with a unique task ID. For Ambulando use `~/.worktrees/ambulando/`. Keep `~/code/ambulando/` limited to the primary `android`, `native-ip` and `sol` repositories. Keep temporary clones and checkouts outside the project tree.
- At task completion, automatically remove the task's linked checkout with `git worktree remove` once its changes are merged into the intended integration branch. Check for staged, unstaged, untracked and ignored files first. Preserve deliverables, handoffs and local configuration. Never delete a branch as part of checkout cleanup.
- During housekeeping, inventory linked checkouts with `git worktree list --porcelain`. Remove abandoned worktrees older than seven days (168 hours from checkout creation, not commit age). Verify the creation time from the linked checkout's Git metadata. Exclude primary repositories, locked worktrees and live builds, processes or sessions. Flag uncertain age or ownership for review.
- Flag outstanding edits or unmerged commits for owner review. Before retiring an abandoned checkout, preserve its HEAD in a durable local recovery ref and verify a private recovery archive outside the project containing the index, local changes and any unique files. If recovery or inactivity cannot be verified, leave it in place. Report removals, retained paths, ages and recovery locations.
<!-- /worktree-lifecycle:v1 -->

# Chief of Staff topic index as NStack tables (Mac and iPhone)

Swift port of Android's table reader and the owner's in-app approval. The schema, tables, cutover gates and operator runbook are Android's and are described in its `docs/chief-of-staff-tables.md`; this note records what the Swift clients do. Ambulando owns the format; NStack supplies generic App Data v5, and no NStack endpoint, table or type was added.

**Status: tables only.** The topic index (Topics, Topic Reference, index status, corrections) is read ONLY from the `cos_*` tables. There is no Files fallback: when the tables are not installed, need the owner's approval, are not `storage_phase = active`, or cannot be confirmed, the screens show a visible state with a reason code and Retry (`CohortIndexUnavailable`). The assignment record (who the Chief of Staff is, runtime binding) is configuration, not index data, and stays a File.

## What ships

- `TypedInbox/ChiefOfStaff/Resources/ambulando-typed-chief-of-staff-v1.json`: the manifest package, byte-identical to Android's (`core/src/main/resources/app-schema/ambulando-typed-chief-of-staff-v1.json`, sha256 `541f6054…d7f8`). `TypedChiefOfStaffPackage.bundled()` verifies every profile digest and pins the reviewed one in code: version 4, manifest sha256 `68a182d5…9ea5`, extending exactly Inbox version 3 (`45e24eef…00ab`). Anything else is refused.
- `TypedChiefOfStaffInstaller.state()` (read-only `capabilities`): `ready` / `needsApproval` / `notInstalled` / `unsupported` / `unavailable`, as on Android.
- The Inbox treats an installed v4 as a valid successor (`TypedChiefOfStaffPackage.inboxSuccessors` feeds `TypedInboxInstallation`), so it stays current. The Deck's release-2 read profile is allowed behind exactly the v4 digest (`AppDataCompatibility.production`), as it already is behind v3.
- `ChiefOfStaffTables` reads the topics, evidence, corrections, status and coverage tables by keyset query (`POST tables/{t}/query`, 200 rows per page, filtered to the cohort channel; never snapshot sync) and assembles the same documents the Files hold, so one parser, one correction replay and one UI serve both storages. `table-rows.v1.json` (Android's cross-language fixture, copied unchanged to `Tests/.../Fixtures/chief-of-staff-table-rows.v1.json`) pins the two implementations together.
- `TowerClient` admits the five `cos_*` tables on the App Data path allowlist; no other route was added.

## Gates

`ChiefOfStaffService.readCohort` uses tables only when **all** hold:

1. The workspace is typed and passed the reviewed package (a generic workspace never makes an App Data request for these tables).
2. Both capability responses agree on the reviewed storage version and digest (4 or 5). The selected Ambulando read manifest matches that exact pair, its read profile is verified and all five bindings are active and verified.
3. This cohort's `cos_job_status` row exists in the cohort channel with `storage_phase = active`, and still does after the pages are read (a rollback mid-read yields a retryable failure, never a mix).

Otherwise `readCohort` returns `.indexUnavailable(reason)` (not installed, needs approval, unsupported manifest, `storage_phase` not active, or unconfirmable: `unavailable(code)`) and a missing status row is "index setup pending". A cutover rolled back mid-read is `unavailable(storage_changed_during_read)`. The Files are never read or shown. Corrections append as insert-only `cos_corrections` rows (`cos-correction-<id>` mutation id, `expected_row_version: "0"`, idempotent on replay) and never touch the frozen Files.

### Correction retries on Mac and iPhone

Before sending an insert, the shared service seals the request with the unlocked account's workspace index key and
reserves its mutation ID in SQLite. The first reservation wins. It contains the origin, account, workspace, app,
owner, agent, cohort, epoch, channel, storage and read version/digest pairs, HTTP method, path and exact body.
A retry with the same correction loads the reservation after reopening the store. It must match before any POST.
The service signs the frozen request afresh. It never stores the authorization header.

A lost response leaves the reservation in place. A retry checks a committed mutation receipt with its row or reads
the exact persisted row under the original profile. The physical row key, channel, cohort, epoch, logical correction
key, author, time, kind, topic and payload must agree. A reused mutation ID or unsafe read profile holds the request.
Version 4 on storage 4 remains supported. The expanded correction enum makes read 4 unsafe on storage 5, including
receipt replay. A new operation on storage 5 uses read 5. An existing version 4 request cannot switch to read 5.
These checks run on an explicit correction attempt. They do not schedule a background writer.


## Owner approval

Exactly like the Inbox v3 approval. `TypedChiefOfStaffApproval` stages the bundled manifest with `expected_manifest_version: 3`, requires Tower to hold exactly the bundled digest, approves that version and reads the installation back as `ready`; any other base, digest or readback fails closed and nothing else is written. The manifest routes are reachable only from a client built for the confirming tap (`typedManifestBase`).

Where it shows: **Chief of Staff settings → Topic Index & Schedule Status** and, for the owner once the Inbox itself is ready, a banner in the **Personal Inbox**. The workspace owner sees "Review the topic index update" (what it adds, keeps and permits, who can read it, the full checksum, one "Approve version 4" button); anyone else sees that the owner must review it. Tower still decides authority (`workspace.manage`).

Order matters: the Inbox v3 update must be approved first (v4 extends exactly v3). On v2 the review says so.

## Privacy

The topic index card says "Private: you and your Chief of Staff": access control, not encryption. App Data v5 is server-readable (as the Files were), and the review states it.

## Not claimed

Approving v4 does not move any index. `import-tables` / `cutover-tables` are operator commands (Android's `scripts/chief-of-staff`). Tests use an in-process Tower and the cross-language fixture; the parse of the live imported rows (952 topics, 3137 evidence, 1 correction) was also checked from a read-only database dump.

## The settings row always shows a state (Mac 224)

Build 222's row was wrapped in a `Group` that rendered nothing until its state loaded, and the loading `.task` was attached to that empty `Group`, so SwiftUI never started it: Settings made no `capabilities` request and the row stayed absent (verified: 0 requests before the fix, 1 after, with the review offered). `ChiefOfStaffTablesStatusRow` now always renders (`TypedChiefOfStaffRow`: checking, needs approval, approved, not installed, not supported with the installed version and digest, unavailable with a reason code, or no typed runtime), shows Retry on failures, and the task hangs on that always-present view. The Personal Inbox banner stays owner-actionable only. Check: `-AmbulandoMacCosTablesRowCheck` with `-AmbulandoFixtureAppData` on the `AmbulandoMacTest` scheme.

## Opening Topics from the local copy, updating by delta (Mac 226)

Pete's report (Mac 225): the Topics spinner took 18 s, and going to Note to self and back showed content for a moment, then blanked and spun for another 18 s. Causes found, then fixed:

- **Round trips, not CPU.** A live 200-row `cos_topics` page is 0.37 s (74 KB gzip, 560 KB raw). The load was about 21 serial table pages (961 topics + 3,184 evidence) plus about 30 discovery, grant and member requests, and every open repeated all of it. Decoding, document building and parsing of the same rows take 0.3 s (stub transport).
- **Opening always blanked.** `refreshCohort` set `.loading` on every open, replacing a ready index with the spinner.
- **Main-thread scans.** The tree answered "children of" and "review reason" by scanning every topic per row (2.33 s for 961 topics in a debug core test, 0.005 s now), the view body rebuilt the hierarchy twice and searched all evidence on every redraw, and `applyingCorrections` ran on the main actor.

What changed:

- `ChiefOfStaffRowSet`: a persisted copy of the cohort's `cos_*` rows exactly as NStack returned them (never Files), LZFSE-compressed and sealed in the boundary's `LocalContentSnapshot` (account, backend, workspace, app and cohort slot). `ChiefOfStaffService.cachedCohort` assembles the index from it with no request; the model applies it before anything else. The assignment File was already cached and is applied first too.
- Delta reads: `container_id = channel AND changed_at >= cursor`, ordered by `changed_at` (the manifest index `[container_id, changed_at]` serves it; checked live: HTTP 200 and the cursor row first). The cursor is the newest `changed_at` seen less 120 s, so a row committed late is not missed; rows merge by id. Topics, evidence, corrections and coverage are read concurrently.
- A delta cannot show deleted rows, so a copy older than 24 h (or for another channel or profile) is read in full and swapped in only when complete; it never blanks. A partial first load persists as it goes and the next read resumes from its cursor.
- First load shows the topics (and corrections and coverage) as soon as they arrive, with evidence still arriving ("Updating…", and "Evidence is still loading…" on a topic with none yet).
- A cohort channel verified (discovery and owner/agent-only grants) within 10 minutes is read by its cached id. Channel listings per scope run concurrently. The assignment is re-verified when the screen is re-opened only if it was not checked in the last 5 minutes (the Refresh button always does).
- `ChiefOfStaffCohortLoader` (core, tested): the stored index is the starting state; an update adds to it and never blanks, replaces or restarts it; an unchanged revision assigns nothing; a transient failure keeps it with "Showing saved topics. Could not update" and Retry; only a definite answer (restricted, setup pending, not installed or active) replaces it. A spinner exists only when nothing is stored. Search, filters and selection live on the model, so returning to the screen finds it as left.
- `ChiefOfStaffTopicIndex` and a precomputed `ChiefOfStaffHierarchy` are built once off the main thread per revision; the browser memoises what depends on search and filters.
- The Topics header shows `Build N`; Settings → About → Build has it too.

Not a cold-start gate: Mac has no equivalent of Android's `WritesNotReady` that Topics waits on. Cached rendering reads only local state. Network calls go through the workspace's `WorkspaceActivity`, which cancels (does not queue) requests while the workspace is not active; a cancelled refresh leaves the stored index on screen.

Tombstones: until the 24 h full read, a row deleted on the server stays in the local copy. The agent hides topics with `visible`/`merged_into` rather than deleting them, which a delta does see.

## Version 5: topic keywords (Mac 229)

Version 5 is a column-only manifest over the installed version 4 (digest `088ba18c…7abd`, extends exactly `68a182d5…`). The bundled `ambulando-typed-chief-of-staff-v1.json` is byte-identical to Android's at `bc8b2e39` (it holds both profiles; version 4 is unchanged).

- **Added columns**: `cos_topics.keywords_json` (`[{keyword, provenance: agent_proposed|owner_corrected}]`), `cos_topics.last_human_activity_at`, `cos_topics.broader_topic_key`, `cos_evidence.source_author_kind`; the `cos_corrections.kind` enum gains `add_keyword`, `remove_keyword`, `add_alias`, `remove_alias`.
- **Approval**: Manage Workspace → NStack Schema lists "Chief of Staff topic index tables (version 5)" as pending once version 4 is installed. The owner's approval uses the same exact-base staged flow, now over `reviewedBases[5]` (version 4 only; never over Inbox version 3, which would skip version 4). Version 4 keeps working until then, and rows are read with the installed profile's header (4 or 5).
- **Compatibility**: the Deck's release-2 read profile is accepted behind exactly storage `5` with the version 5 digest. The Inbox treats version 5 as a successor of Inbox version 3 (`inboxSuccessors` is transitive, so version 5 maps to the Inbox root, not to version 4).
- **Reader**: unknown columns are ignored. `topic(from:)` adds `keywords` and `last_human_activity_at` from the columns (or the same fields in `body_json`) to the topic record, where they ride in the topic's preserved fields; `ChiefOfStaffTopic.keywords` reads them (lowercased, de-duplicated, provenance kept). Unknown correction kinds are preserved and skipped by replay, so the new keyword/alias kinds are harmless until a later build applies them.
- **UI**: the topic detail shows "Keywords: …" with "(you)" on owner-corrected words, and the topic filter also matches keywords. Nothing writes keywords yet; keyword and alias corrections are written by the agent and Android.

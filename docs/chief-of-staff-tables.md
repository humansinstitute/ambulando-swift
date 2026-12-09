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
2. The installed manifest is exactly the reviewed v4 (version and digest) and every table is active and verified under that profile header.
3. This cohort's `cos_job_status` row exists in the cohort channel with `storage_phase = active`, and still does after the pages are read (a rollback mid-read yields a retryable failure, never a mix).

Otherwise `readCohort` returns `.indexUnavailable(reason)` (not installed, needs approval, unsupported manifest, `storage_phase` not active, or unconfirmable: `unavailable(code)`) and a missing status row is "index setup pending". A cutover rolled back mid-read is `unavailable(storage_changed_during_read)`. The Files are never read or shown. Corrections append as insert-only `cos_corrections` rows (`cos-correction-<id>` mutation id, `expected_row_version: "0"`, idempotent on replay) and never touch the frozen Files.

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

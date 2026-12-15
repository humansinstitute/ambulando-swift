# Submit a project to Screening Room

Use this from a broker-enabled agent session in the project channel. Load
Working with Ambulando and NStack, then use `ambulando flightdeck context --json`
to confirm the workspace, channel and NStack backend. Use
`ambulando flightdeck files list --workspace "$W" --channel "$C" --json` to
identify the videos. Check for an existing project before creating one.
Use File UUIDs, never storage IDs or download links.

The helper uses Bun and the same broker-backed client as the Goals helper.
Set `AMBULANDO_SOL` to the Ambulando web checkout if it is not at
`~/code/ambulando/sol`. Set `WINGMAN_TOWER_URL` to the verified backend
origin and `AUTOPILOT_REPO` to the active Autopilot checkout.

Save a private input file outside tracked source. For example, replace the
example UUID with a channel video File ID.

```json
{
  "title": "Studio review",
  "description": "Check the pacing of the opening.",
  "videos": [
    {
      "file_id": "9d06b9a2-0e91-4664-a054-640a3ae35168",
      "title": "Opening scene",
      "note": "Does the first cut feel too quick?"
    }
  ]
}
```

From the native checkout, validate references without writing.

```sh
bun scripts/screening-room.mjs submit --workspace "$W" --channel "$C" --input "$INPUT" --preview
```

To submit, run the same command without `--preview`. A video without a
`version_id` uses the current version at submission time. Include its exact
immutable version UUID to select an earlier cut or freeze a preview. The
result includes the project File and version IDs after a byte-for-byte readback.
The reviewer opens Screening Room from **Apps** in the same workspace (the
installed napplet, or the built-in testing fallback).
The project grants no access to any video.

To revise the same project, supply the complete updated input with the same
title and add `--file "$PROJECT_FILE" --base "$PROJECT_VERSION"` using the
revision you read. Preserve pins you want to keep. A stale base requires
reading the new project and reconciling edits. If a write outcome is uncertain,
inspect channel Files and version history before retrying. Each new submission
without a base creates a separate project.

## Stored format

A private application/json channel File named `<title>.screening.json` holds
`schema` set to `ambulando.screening.v1`, `workspace_id`, `channel_id`,
`title`, optional `description` and an ordered `videos` array. Each entry
holds `file_id`, `version_id`, `title` and optional `note`. Use one to 32
distinct video Files in the same channel, titles up to 120 characters,
description up to 1,000 and notes up to 500. The manifest limit is 256 KiB.
The channel and project File identity come from NStack. The manifest contains
no credentials, playable URLs or copies of video data.

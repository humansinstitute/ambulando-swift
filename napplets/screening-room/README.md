# Screening Room bundle

Screening Room is a private v3 napplet. Agents submit projects as channel Files
named `*.screening.json` ([format](../../docs/screening-submissions.md)). The
bundle lists projects the viewer can open, grouped and filterable by channel, opens
one project at its current revision and shows each film's **Submitted** cut. A
newer **Latest** cut appears separately, with earlier revisions under All
revisions. A missing submitted cut stays visibly unavailable; nothing plays in
its place. Play opens the Ambulando player outside the napplet.

It declares `channel_files` and `file_media` from the [host bridge](../../docs/napplet-media-bridge.md)
and requires host runtime 4. Older hosts explain that a newer host is needed.
Notes about a cut are saved in the napplet's personal `feedback` collection (schema 1)
under `<project File>_<video version>`, after the viewer creates that dataset under
**Access and data**. Notes never change the submission or the videos. A dataset
owner can share it through the host's collection grants.

The frame sends one host operation at a time. Every capability result needs a
live connection; offline, the bundle shows an explicit offline message and keeps
no copied project data.

## Releasing

```sh
bun scripts/napplet-release.mjs check --bundle napplets/screening-room/screening-room.html
bun scripts/napplet-release.mjs list --workspace "$W" --app "$APP"
bun scripts/napplet-release.mjs publish --bundle napplets/screening-room/screening-room.html \
  --workspace "$W" --app "$APP" --channel "$RELEASE_CHANNEL" --requester "$OWNER" --publisher "$BOT" [--file "$F" --base "$V"] --confirm
```

Without `--confirm`, publish previews only. The bundle is uploaded as a private
channel File (NStack-managed storage) and installed with stable slug
`screening-room`, or released to the existing installation. Bump
`bundle_version` for each release. A code change within the approved declarations
loads on the next active check. A broader declaration becomes a pending release
that a human manager must approve. Keep the previous bundle File version as the
known-good release for republication through normal approval.

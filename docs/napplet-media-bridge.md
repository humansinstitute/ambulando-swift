# Napplet File and media bridge (host runtime 4)

Host runtime 4 extends the common v3 cartridge protocol with two reviewed,
generic capabilities. Discovery and reading use the channel File records a viewer
can already access; NStack still enforces every read. The host contains no
application slug, schema or filename. A napplet declares what it needs and the
declaration is part of the installation's reviewed access. NStack already
treats any added capability, resource or operation as an expansion that needs
human approval; this release adds no NStack endpoint, table or enum.

A host that predates runtime 4 shows "This napplet requires a newer host runtime"
for a bundle declaring `"min_host": 4`. A runtime 4 host refuses any capability
name, version, resource or operation it does not implement, including all Nostr DM
capabilities.

## Declarations

```json
"capabilities": {
  "channel_files": {"version": 1, "operations": ["discover", "read"],
    "resources": ["channels:accessible", "mime:application/json", "suffix:.example.json"]},
  "file_media": {"version": 1, "operations": ["resolve", "present"],
    "resources": ["source:channel_files", "list:items", "file:file_id", "version:version_id",
                  "mime:video/mp4", "mime:video/quicktime"]}
}
```

`channel_files` v1 requires exactly one `suffix:` (a dot followed by 1–63
lowercase letters, digits, `.`, `_` or `-`), exactly `mime:application/json`, and
either `channels:accessible` or 1–32 `channel:<uuid>` entries. The `channels:accessible`
resource means channels the viewer can already read in the installation's
workspace. `read` requires `discover`. A filename suffix alone grants nothing:
NStack checks each File again.

`file_media` v1 requires `source:channel_files`, one `list:`, `file:` and `version:`
key (each a manifest name) and 1–8 `mime:video/*` or `mime:audio/*` types.
`channel_files` must declare `read`. `present` requires `resolve`. The keys say
where references sit in the source document: `document[list][i][file]` and
`document[list][i][version]`.

## Requests

Frames send the existing v3 envelope with `capability` instead of `collection`.
Each key set is exact. Unknown keys, operations or undeclared capabilities are
ignored, as for collection requests. One operation runs at a time with the
existing 45-second deadline.

| Operation | Additional keys | Result |
|---|---|---|
| `discover` | `limit` (1–20), `cursor` (null or host string), `channel_id` (null or UUID) | `files`, `next_cursor`, `index`, `syncing` |
| `read` | `ref`, `expected_version_id` (null or UUID) | `ref`, `file_id`, `version_id`, `version_number`, `title`, `channel_id`, `channel_name`, `updated_at`, `size_bytes`, `document` |
| `resolve` | `ref`, `version_id` | `ref`, `version_id`, `items` |
| `present` | `handle` | `handle`, `presented: true` |

**Discover** pages the host's synced local File index, newest first, filtered by
declaration before paging. The host fetches current metadata for each candidate
before it returns any title, and silently omits Files that are denied, archived,
moved outside the declared channels, renamed or retyped. Each entry has `ref` (an
opaque, session-bound reference), `file_id`, `version_id`, `title`,
`channel_id`, `channel_name` and `updated_at`. `channel_id` narrows results within
the declaration; it never widens access. `index` is `complete` only when every
discoverable channel's last File list was complete; otherwise it is `partial`.
`syncing` reports that the host started a background File list refresh; the frame
may discover again later.

**Read** returns one bounded JSON object (256 KiB maximum) for a ref from the same
session. The host checks the File again, requires the declared suffix and MIME
type, downloads the exact current version and verifies its length and SHA-256. A
non-null `expected_version_id` that differs from the current version returns
`changed`. Identifiers inside the document are untrusted data.

**Resolve** rereads the source File and requires its current version to equal
`version_id`, otherwise `changed`. It reads references only through the declared
mapping (at most 32 entries) and never accepts an ID from the frame. Each item
has `index`, `file_id`, `pinned_version_id` and `status`:

- `ready`: the File is accessible, in the source File's channel and has a
  declared media type. The item includes `title`, `content_type`, `pinned`
  (`available` or `missing`), `revisions_complete` and `revisions`.
- `unsupported`: the File is accessible in the same channel, but is not a
  declared media type. Only `title` is added.
- `unavailable`: missing, denied, archived, in another channel or malformed. No
  title is returned.

Each revision has `version_id`, `version_number`, `created_at`, `size_bytes`,
`content_type`, `latest`, `pinned`, `playable` and, when playable, a `handle`.
A revision that is not playable has `reason`: `unsupported` (type or device) or
`too_large`. A missing pinned version is reported as missing and the host never
substitutes another version.

**Present** opens a host-owned player outside the sandbox. It requires a host-observed
tap or click on the napplet within the previous five seconds; the gesture is
consumed. Otherwise the result is `gesture_required`. The host acknowledges as
soon as the player is scheduled, then reports the outcome as one event:

```json
{"type":"wingman-napplet-event","version":3,"session":"…","event":"media","handle":"…","state":"closed"}
```

`state` is `closed` after playback starts, `cancelled` if the viewer closes before
then, `error` with `code`, or `revoked` (with `code` when known) when the host stops
playback after access loss, a changed source File or teardown. While the player is
open the host rechecks metadata about every 20 seconds and on return to the
foreground, without downloading the media again: the source File's access, channel
and current version, and the media File's access, channel and exact revision. A
connection failure does not stop playback; a definite denial, move or change does.

## Authority and handles

A handle is 32 random hexadecimal characters, bound to the viewer, workspace,
installation, active bundle digest, page session, source File and version, and
the exact media File and version with its size, type and SHA-256. It expires
after 15 minutes and is invalidated when the page is destroyed, the installation
or its access changes, or the context changes. Forged, replayed, expired and
other-session handles return `unavailable`.

Present checks the installation, source head, media File, channel and exact
version history again before it downloads. It loads self-contained originals up
to the platform memory limit and verifies length and SHA-256 before playback.
It refuses playlists, arbitrary URLs and oversized originals before allocation.
Media bytes, storage IDs, signed URLs and credentials never enter the frame.
Large-file streaming and persistent media caching are deferred.

## Errors

Capability operations use these codes: `unavailable` (missing, denied, forged or
expired; deliberately indistinguishable), `changed`, `offline`, `unsupported`,
`too_large` and `gesture_required`. Capability results are never served from the
offline read cache; a frame should show an explicit offline state.

## Lifecycle

Applications ship as private v3 bundles. Code changes within approved
declarations load on the next active check. Broader declarations need review.
Removal keeps or deletes only napplet collections; source Files, media Files and
their history are untouched. See [the runtime](napplet-runtime.md) and the
[Screening Room bundle](../napplets/screening-room/README.md).

## Verification

`NappletFileBridgeTests` covers the declaration grammar, exact envelopes,
discovery without leaking a title, verified reads, mapping-only resolution,
handle binding and expiry, metadata-only playback rechecks and a second viewer.
The Mac post-build check drives an unmodified bundle through the production
runtime view, sandbox, gesture monitor, Sync and host player against signed
fixture routes. Build the Test configuration (`-scheme AmbulandoMac
-configuration Test`) and launch the Test app with `-AmbulandoFixtureReset
-AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoMacMediaBridgeCheck
-AmbulandoRuntimeScenario <writable json> -AmbulandoMediaBundle <bundle html>
-AmbulandoMediaSample <short mp4>`, then expect `MEDIA_BRIDGE_PASS`. A
shell-launched app is inactive, so WebKit doesn't hit-test the synthesized click;
the check sends the native event through the host gesture monitor and then
activates the button in the frame. These are local fixture results. They don't
show installation on a physical device or live NStack acceptance.

# Common napplet runtime (v3)

Mac build 108 and iPhone/iPad build 109 add the common v3 cartridge runtime alongside
existing File-backed apps. This source feature requires the corresponding NStack
napplet API; a local build or synthetic test does not establish server activation
or installation on a physical device.

Workspace apps are discovered from NStack's current workspace/application
installations. A stable napplet slug identifies one installation independently of
display name, bundle version and source File. Bot publication and requester-private
initial audience are server operations; refreshing Apps discovers authorized entries
without bundling app templates into the host. Audience may include users and agents,
and grants discovery/open independently of collection permissions.

The shared strict v3 manifest and frame fixtures are under
`AmbulandoCore/Tests/AmbulandoCoreTests/Fixtures/napplet-runtime-v3/`. The common
manifest declares named personal/team collections, schema versions and operations;
requests support bounded keyset pagination, individual record identity and exact
revision updates/deletion. Frame `base_revision` maps to HTTP `expected_revision`.
Record writes are limited to 256 KiB. The host binds workspace, application, napplet,
identity and selected datasets; frames cannot override these or use the data bridge for arbitrary
URLs, SQL, management commands or signing requests.

WorkspaceSync owns authenticated network work and materializes discovery/results
in the local store. Apps uses a live query. The existing Tower client owns NIP-98
and transport; no separate service, catalogue or database is introduced. The
sandbox is nonpersistent and blocks direct network access, with main-frame/source/session
binding, replay protection, one operation at a time and a 45-second deadline.
Uncertain writes are not automatically retried. The initial runtime is online-only.

NStack authenticates the publisher and immutable active bundle. Native rechecks
SHA-256 and exact manifest equality. The audience-bound `/bundle` endpoint grants
only the published bytes; source File access is not broadened. Code-only changes
within approved declarations load automatically on the next active check without
digest-based re-consent. Dirty/in-flight work defers automatic replacement. Broader
collection scope/schema/operations or capability resources/operations require
review. Pending server releases require human manager approval; device approval is
separate. Declining leaves the active permitted release. Prior release metadata
remains server-owned; this client does not expose a rollback control or promise
access to historical source bytes through the audience endpoint.

Device approvals bind backend, Tower, workspace service, workspace, app, viewer,
stable napplet and authenticated publisher. They exclude code digest, title and
bundle version from access comparison. Unsupported host versions and personal
capabilities display compatibility explanations. Host runtime 4 adds the reviewed
`channel_files` and `file_media` capabilities described in
[the File and media bridge](napplet-media-bridge.md); any other capability remains
unsupported. No Nostr DM read/decrypt/send,
plaintext persistence or agent-DM access is implemented. These are separate grants;
no raw keys, credentials or ambient signing/decryption enter a napplet.

Audience and data controls are host-owned. Users can create an explicitly private
collection, replace read/write npub grants where they own the data, and choose an
authorized dataset. Personal collections prefer the acting owner's dataset;
otherwise resolution requires one unambiguous match. Explicit host selection is
memory scoped and revalidated on each command. Context/identity loss destroys the
frame and pending work; fresh collection metadata detects grant changes.

Removal always confirms scope. Keep retains collections for reinstall; delete
requests deletion of collection payload/history subject to NStack ownership checks.
Both preserve source Files and their history. Apps can reconnect a removed app by
stable ID, reading its current removed revision before the guarded reinstall;
kept collections reconnect across devices and deleted data is not recreated. Existing File v1/v2 trackers remain
on their original bridge and data/history. An explicit compatible import can copy a
whole JSON File object into one new named record, with immutable source provenance,
without rewriting the original. The user must confirm target schema compatibility
and team sharing. This is not an automatic conversion of tracker days or a claim
that existing File apps already use collections. Conflicting records fail rather
than overwrite; destructive migrations are unsupported.

## Mac desktop widgets (build 363)

Open an approved v3 workspace app in Apps and choose **Push to Desktop** in its
ellipsis menu. The original view stays open. Each distinct app gets one window
in the current workspace. Pushing again brings its existing window forward
within its level. Drag the bottom grip to move it and drag a window edge to
resize. Use the bottom menu to float above ordinary windows, return to desktop
level, open in Ambulando or remove just the widget. Closing the main window
leaves the app and its widgets running. Quitting ends them until the next
launch and unlock. There is no login item or shared layout.

The window owns a separate NappletRuntimeView with its own nonpersistent
WKWebView, session and close guard. It uses the same signed release checks,
approved access receipt, local cache, collection checks and sync paths as Apps.
Unsaved edits in another view do not transfer. Review access in the main app.
Widget content has no additional signing, payment, browser or approval API.
This entry point excludes legacy installations, arbitrary URLs and canvas HTML.

Local defaults contain app IDs, frames in screen points and floating flags
under a digest of connection, origin, backend and workspace service identities,
workspace, app namespace and viewer. Losing the active scope tears down its
windows. Returning restores them through normal runtime verification. The
window level sits just above desktop icons or at AppKit floating level. The
window joins all Spaces with stationary collection behavior. On a display
change the frame is fitted to the visible screen with the largest overlap,
falling back to the primary screen.

### Regression and desktop acceptance

Build the AmbulandoMacTest scheme in Test configuration. Use its executable
as APP, and a new ignored scratch directory as WORK. Run both launches on a
logged-in Mac desktop. The generated apps use synthetic activity, price and
question data. The keyboard check sends an AppKit event to the widget only.

```sh
run=$(uuidgen)
python3 scripts/tests/napplet-runtime-scenario.py "$WORK/apps.json" "$APP" --widgets
for stage in -AmbulandoWidgetCreate -AmbulandoWidgetRestore; do
  "$APP" -AmbulandoUITestFixture -AmbulandoMacThreadRegression \
    -AmbulandoMacRuntimeV3Check -AmbulandoRuntimeScenario "$WORK/apps.json" \
    -AmbulandoWidgetRun "$run" "$stage" || exit 1
done
```

Check the following separately with real approved apps and an external display.

- Compare activity and price freshness with Apps. Type and submit in Ask Rick,
  then check focus and keyboard shortcuts in the main window.
- Move, resize and overlap widgets in both modes. Close the main window, use
  each widget and reopen Ambulando from the widget menu. Confirm removal
  leaves app data intact.
- Change Spaces, invoke Show Desktop and Mission Control, then enable Stage
  Manager. Check stacking, clicks and focus on each screen in both modes.
- Unplug and reconnect a display, change scaling and relaunch. Verify the
  grip remains reachable and a removed widget stays removed.
- Lock, sign out, change workspace and revoke approval. Check that no previous
  content or commands remain available and approval happens in Ambulando.

On a locked build machine, adding `-AmbulandoWidgetLockedConsole` permits
the keyboard event check to report a skip when the widget cannot become key.
First-responder acceptance alone does not establish that typing works.
Rerun without this flag on an unlocked desktop.


## Mac build 371 internet access

Installed v3 Apps and Push to Desktop share one device decision per connection,
server, service, workspace, application namespace, viewer, publisher and Napplet ID.
An initial public HTTPS request opens a native sheet. Confirm **Yes forever**
(the initial selection), **Yes 1 day**, **Yes 7 days** or **No**. Cancel leaves
the decision unchanged. Use **Internet Access…** in either menu to change it.
Review selects the saved decision and shows the local expiration time and time
remaining when opened. Confirming the same choice preserves its deadline.
Build 370 recorded only the deadline. With a day or less left, those grants
show **Keep current timed access** because either duration could match.
Selecting a new duration starts it from confirmation.
An expired grant prompts again on the next request. Forget approval clears it.

Check for `window.runtime?.network?.fetch` before use on older hosts. Call
`await window.runtime.network.fetch(url)` for a GET. The result is a standard
Response with status, ok, json() and text(). The Napplet supplies the URL and
refresh schedule. HTTP errors return a Response. Denial and transport failures
reject separately so apps can pause for consent or retry transient failures.

The host permits six concurrent requests per document to public IPv4 HTTPS
destinations on port 443. It checks the actual socket address, blocks redirects
and URL credentials, and sends no workspace credentials, cookies or custom
caller headers. The transfer timeout is 35 seconds and the body limit is 1 MiB.
A 90-second JavaScript timeout includes time waiting for approval. Revocation,
expiry and teardown cancel transfers. The sandbox's direct network policy and
NStack data flow are unchanged.

For the optional live Mac check, append `--live-network /path/to/saved.html`
to the widget scenario generator above. Use the approved Bitcoin Price tracker
HTML in the isolated Test container. This replaces the synthetic price fixture,
confirms the native sheet in Test, checks the live quote in both views, exercises
repeat GET and blocked URLs, and checks expiry, isolation and revocation. Keep
the private tracker and generated scenario outside source control.

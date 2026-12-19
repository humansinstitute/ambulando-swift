# Mac Apps navigation (source build 202)

Apps is the fixed sidebar shortcut below Routines and above Solo. It reuses the
`toolbox` route and stack, preserving existing direct links. The Mac section strip
no longer has a second Toolbox button. Deck welcome retains its greeting/context;
the Apps and My Agents stacks have moved without removing their records. Solo and
other agent navigation remain available.

The Apps surface uses adaptive named cards for the existing personal WApps,
personal agent browser launchers, Goals, Workspace Report, Daily Metrics,
workspace-installed Napplets, generic File pins and v3 runtime installations.
WApps retain their stored logo candidates and HTTPS browser launch policy; agents
retain their portrait/name resolution. File/v3 apps retain verified manifest icons
and their native host paths. Equal names or URLs do not establish duplicate identity.
Daily Metrics keeps its existing visibility/order preference and direct links.

Manage apps opens the existing management controls, including File installation,
runtime reconnect and built-in placement. WApp creation/editing and installed
bundle publication retain their existing web/agent ownership. No catalogue,
backend route, schema or authority has been added.

## Local reads and boundaries

The shell recreates Apps for the full selected workspace boundary. Its launcher
snapshot observes the selected SQLite partition, with connection-qualified WApps,
installed Napplets and personal agent state. Refresh is scheduled independently
of rendering. Generic File and runtime sections retain their existing observation,
verification, access invalidation and host lifecycle paths. Mac File cards restore
verified descriptors from the existing encrypted host cache before any uncached
File requests, retaining pin order. Restore checks run off the main actor and
require the exact local immutable version and manifest/resource binding, a valid
cached-code digest, and agreement with any digest supplied in the local File row.
Sparse listings without an embedded digest remain supported; changed heads or
bindings never reuse a stale descriptor. The existing cache epoch invalidates
launcher descriptors after known access/content removals. Cached launcher metadata
is never runtime authority. Existing online-only hosts still need authorization
and code/data availability; opening Apps offline does not make every app runnable
offline. Generic File titles/icons that have not been verified are not invented. Unknown
or uncached File descriptors still require the existing authenticated read.

## Validation

Build `AmbulandoMacTest` and run the isolated sample app with
`-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture
-AmbulandoMacAppsHubCheck`. It exercises the production sidebar/strip, cached
personal WApps with an offline transport and another account using the same File
identity, 390/1100-point card geometry, browser and native built-in/Goals routes,
Deck stack removal and retained records. Screenshots are emitted through the
fixture log. Existing generic/v3 native scenarios now exercise card launchers.
Core surface, agent, File and runtime tests cover supported source and authority
contracts. Sidebar and workspace tests cover the broader full-boundary lifecycle.

MacBook installation and real-account acceptance are separate from local fixtures
and pushed source. Android delivery remains first. Web and iPhone navigation
catch-up remains pending; Mac-only presentation branches preserve phone layout.

## Screening Room

Screening Room now ships as an installed private v3 napplet
([bundle](../napplets/screening-room/README.md)). It uses the generic host
[File and media bridge](napplet-media-bridge.md) and appears under Apps once
installed for the viewer. Changing its interface needs a new private release,
not a client update. Hosts older than runtime 4 explain that a newer host is
required.

The built-in Screening Room from Mac 287 and iPhone 124 remains as a pilot
fallback. Its Apps card is hidden unless **Manage apps → Show built-in Screening
Room (testing)** is on for that device; direct links still open it. It will be
removed once the installed napplet reaches parity.

Opening a project or a film requires network authorization. The built-in
fallback checks workspace and channel membership, file and revision identity,
and video MIME type, and loads MP4, M4V or QuickTime originals up to 100 MiB
with an exact length and SHA-256 check. A missing submitted revision never
silently switches playback to a different cut.

## Mac public static sites (build 348)

In Apps, choose Manage apps → Add public site. Paste the signed JSON event from
the publisher, verify its full key through an independent channel and review the
workspace before downloading. A valid signature proves control of that key.
It cannot establish that a publisher represents a particular business.

The Mac supports a static subset of [NIP-5A](https://github.com/nostr-protocol/nips/blob/master/5A.md).
Named sites use the signed site identifier. Root sites use the local label
`root`. A chat link such as `https://inventory.ambulando/` looks up installed
sites in the current workspace. Multiple matches require a choice. Unknown names
open the same signed-event review. The address bar refuses reserved names.
There is no public directory lookup or automatic relay subscription.

PublicSiteStore keeps signed manifests and content-addressed files in local
Application Support. Installation identity includes WorkspaceBoundary.id, author,
kind and site. This device-local public cache does not enter the workspace outbox.
Only an approved installation fetches public hashes from nostr.download. No
publisher-supplied URL, private reference, account credential or workspace ID
belongs in that request. The viewer uses an ephemeral WebKit store and a custom
scheme. Scripts, forms, network access and the browser signer are unavailable.

Updates require a newer signed event for that identity. Equal event IDs can
repair missing files. Per-file and total limits are 8 and 32 MiB respectively.
New installations and updates require a manifest dated within 30 days.
A complete download and isolated page load precede atomic manifest replacement. The timestamp check
prevents regression against the local version. It does not discover the newest
relay event or prove authorization for private code. Automatic startup rollback
and private releases are unsupported.

### Integration boundaries

The [Suite board v7](https://pale-log-tank.rick.runwingman.com/artifacts/Wingman_Suite/wingman-suite-arch/v7/)
places user approvals in the client, agent execution in Autopilot and shared
authority in NStack. Mac workspace data follows SyncEngine, SQLite observation
and SwiftUI. Public site installation is a local user action with a separate
download and no workspace replication.

| Capability | Source | Deployment and positive check | Rejection or remaining check |
| --- | --- | --- | --- |
| Chat and Apps | AppModel+Surfaces, ToolboxViews, BrowserModel | Mac 348 local lookup and tab reuse | BrowserPolicy rejects reserved HTTPS hosts |
| Public acquisition | PublicNSite, MacPublicSites | Signed event input and Blossom by digest, service version unknown | Reject bad signatures, traversal, hash mismatch and older releases |
| Private objects and descriptors | WorkAPI.storageContent, FileNappletTrust | Existing File paths only | No verified Inventory descriptor binding or unauthorized object test |
| Provisioning and user sessions | NStack app-db-native-v1 and app-rows-v1 source contracts | Deployment and Inventory registration unverified | Need exact workspace binding, retry behavior and cross-account denial |
| Stock ACL, revision and revocation | InventoryJourneyTests test double only | No live Inventory SKU or scoped session established | Require independent server denial, challenge consumption, stale writes and revocation checks |

For a running Mac smoke check, use the AmbulandoMacTest scheme with a signed
public sample in AMBULANDO_PUBLIC_MANIFEST and launch the Test executable with
`-AmbulandoUITestFixture -AmbulandoMacThreadRegression -AmbulandoMacNSiteCheck`.
Use a small site with a titled index and all assets on the supported host.
The check downloads public files and uses a disposable fixture workspace.
InventoryJourneyTests models native approval decisions with test-only inputs.
It does not implement production consent UI or a private backend contract.

## Private NStack NSites on Mac

Muster uses the existing File mention format. The exact label `Install Muster`
on the approved File routes to native consent. Ordinary File references,
including download links to that same record, retain their existing behavior.
The link grants no permission. The Mac checks the selected server, app
namespace, workspace, account and channel, and reads the current File through
WorkspaceSync at installation and on each launch. Launch requires connectivity.
A changed revision, object, scope, digest or lost read access prevents launch.

The reviewed release is a ZIP with root `index.html` and `GUIDE.txt`. Its
archive and HTML digests, bounded compressed range and script/style hashes
are pinned in source. New releases require review and updated pins. No ZIP
paths are extracted. The public static viewer and the napplet bridge are
unchanged. WebKit runs the approved page with a dedicated persistent data
store and an offline content policy. Mac file selection supports JPEG and PNG
photos and JSON backup import. Both photo controls use the system file picker.
The standalone library service and cloud catalogue are unavailable.

After installation the page fills the separate, resizable Browser window. Apps,
the install mention, a typed `muster.ambulando` and the corresponding HTTPS
link recheck the File and focus the existing tab. Concurrent opens share the
check. Removal invalidates the pending launch, so a late failure cannot close
a reinstalled tab. The alias stays local. The
page keeps its original `https://muster.invalid` WebKit storage origin and
per-installation profile so existing catalogues do not need migration.

The selected verified page can ask Browser for a public key or event signature.
The native handler checks the top frame, committed origin, tab, document and
current installation. Each tab has a fresh local permission identifier so
saved web grants cannot apply. Consent lasts one request. Mac signing prompts
show the complete content and tag arrays in scrollable fields. Lock, removal and
workspace changes close the tab. No workspace data bridge is installed.

Use **Apps → Muster** to reopen. Photos and notes stay in unencrypted local
IndexedDB. Export each encrypted backup part in Storage before clearing WebKit
data. **Manage apps → Private NSites → Remove from Apps** removes the launcher and saved package
while keeping that account’s catalogue for reinstallation of the same release.

### Regression checks

Use an authorized File download and its matching File show JSON in ignored
scratch storage. Build the isolated AmbulandoMacTest scheme with the Test
configuration. For a sandboxed run, stage temporary copies under the Test
container’s Data/tmp directory and remove them after the check. Set
`AMBULANDO_SITE_ROW` and `AMBULANDO_SITE_ZIP` to those local paths and launch
the test executable with `-AmbulandoUITestFixture -AmbulandoMacThreadRegression
-AmbulandoMacPrivateSiteCheck`. The synthetic transport substitutes its fixture
workspace. It exercises rendered thread mentions, trust, installation, resize,
Apps, alias and link reuse, coalescing and a simulated stale failure after removal.
It checks the ends of long content and tags through accessibility, then exercises
denial, verified signing, a fresh prompt after approval and lock revocation.
For the standalone WebKit check compile and run from the repository root.

```sh
swiftc -swift-version 6 -D PRIVATE_SITE_CHECK AmbulandoMac/PrivateSiteViewer.swift \
  scripts/check-private-site.swift -o "$scratch/check-private-site"
"$scratch/check-private-site" "$AMBULANDO_SITE_ZIP"
```

The standalone test injects a generated PNG and a temporary backup destination.
It checks photo persistence, separate profiles, tamper rejection, network and
navigation denial, encrypted export and restore. Native file dialogs still need
a manual check.

# Mac Apps navigation

Apps is the fixed sidebar shortcut below Routines and above Solo. It reuses the
`toolbox` route and stack, preserving existing direct links. The Mac section strip
no longer has a second Toolbox button. Deck welcome retains its greeting/context;
the former launcher stacks are gone. Solo and
other agent navigation remain available.

## Personal Apps on Mac and iPhone

The grid shows active entries from the signed-in user's personal library.
Manage apps lets the owner search, edit, reorder, archive, restore and remove
entries. Removal keeps a tombstone. It leaves the original installation,
underlying Files, pins and workspace data alone. Only Add can bring a removed
entry back. Published thumbnail images are public, even if the library is private.

**Thumbnail URL** accepts a bare HTTPS host such as `https://example.fixture.cloud`.
Swift reads both forms and saves the host with a trailing slash for compatibility
with older clients. Saving checks the address locally. It requires no image extension, DNS lookup,
download or site verification. A thumbnail never changes the launch destination.

Use Add app to choose a built-in, review existing workspace sources, add a
link or verify an existing File. An offer grants no local authority. The source
workspace and its existing host still control access. Choose **Add Napplet from File** to verify an HTML File before
installing it. Choose **Add NSite** for an address or, on Mac, to verify a
signed public manifest. iPhone can save an NSite address but cannot run
the Mac site viewer.

Mac 388 and iPhone 133 check for missing installed Napplets and verified
personal File pins even after a previous import. Mac also checks signed public
NSite pins. The grid and Manage apps show the same recovered entries while
offline. A successful account refresh allows the client to save missing
entries through the normal library outbox. Existing library choices, including
edits, archives and removals, take precedence. Workspace offers stay in discovery.

On Mac, private installations and the owner's saved download links appear in
the same grid, search and Active or Archived counts. Their listing edits stay in
the local account and workspace catalog. Open a saved link to review it before
trusting the package. For a new private NSite, open its `.nsite` File and choose
**Install NSite** (see [Installed private NSites](#installed-private-nsites-mac-397-iphone-135)).
No private package or permissions move into the Apps library.

On Mac, a personal File card for the exact source File of an active private
app uses the same launch checks as the private card. A saved download link
still requires review. Matching uses the current workspace boundary and File
ID, never the title or ZIP filename. Other File cards and ordinary File
references keep their native File destination.

The local SQLite snapshot and pending operation share a single transaction,
scoped to HTTPS origin and owner. The Apps surface reads that snapshot first.
SyncEngine runs the account-private read and write operations. Sign the exact
URL and body with the owner key and seal the library with NIP-44 v2 to self.
Keep the operation UUID on uncertain delivery. On divergence, retain both
versions for explicit review. Never send a partial document or truncate entries
to fit the 65,535-byte limit.

Workspace curation uses the existing org-data catalogue and effective server
capabilities. Only publish shareable information. Membership and read access
are required to discover offers. E1 curation stays disabled. A withdrawal leaves
personal entries intact.

Marketplace approval is per release. The bundled catalogue starts empty.
A reviewed client update must supply both catalogue bytes and their trusted
digest. Never take a pin from a workspace offer. The native reader verifies
the exact version, commit, path and SHA-256 and rejects permissions. It renders
the approved static HTML subset as inert text. Updates require a new choice.

The synthetic vectors in AmbulandoCoreTests/Fixtures/unified-app*.json come
from NStack examples/unified-apps. Run the focused checks from AmbulandoCore
with `swift test --filter PersonalApps`.

## Earlier installation and listing behavior

The following notes describe the original source-specific controls. Their
listing operations are separate from personal library management.

## Manage sites on Mac

Build 372 attached the editor to personal web records. Public NSites come from
signed pins, private sites from installations or download links, and automatic
agent shortcuts came from a separate launcher list. The Mac grid and manager
now omit those shortcuts. Solo and agent records are unchanged.

Choose **Add site** for an external HTTPS link, including an agent URL, or
a shortcut to an available NSite. Use **Add public site** to verify a new signed
manifest and the existing File review flow for a private installation.
Existing sites appear automatically. The same editor handles site names,
descriptions, destinations and thumbnails.

Under **Sites on this Mac**, changes are local to this account and workspace.
Changing a destination to `inventory.ambulando` or its HTTPS URL selects an available
site by address. New bindings require a unique match. Launch checks the pinned
publisher coordinate or private File identity and address again. Editing a
shortcut cannot rename a signed alias, change the target’s permissions or
redirect other links to it. Delete suppresses that card across reloads.
The original address still uses the usual access and identity checks. A new shortcut
can be added separately.

### Personal web records

Choose **Apps → Manage apps**. Click the title to open a web app or **Edit**
to change its name, description, HTTPS destination or thumbnail. A Blossom
upload publishes the image immediately after confirmation. Canceling the edit
leaves the listing unchanged and the image public. **Clear** hides the thumbnail
on Mac using the listing metadata flag `ambulando_mac_hide_thumbnail`. The
server may retain or infer an icon URL, so other clients may still display it.

**Archive** hides the card until you choose **Restore** under Archived apps.
**Delete** removes the listing from both lists after confirmation. The server
sets `deleted_at` and offers no restore operation for deleted listings. Neither
action removes a hosted app, an installation or a Blossom image.

The grid and manager observe local SQLite. Changes require connectivity and
server write access. Mac checks the listing revision before PATCH or DELETE
and merges the confirmed row into its originating connection and workspace.
The server has no atomic conditional write on these routes. Refresh before
retrying an unconfirmed write. The list is capped at 200 with no continuation
cursor, so older archived listings may be unavailable.

## Local reads and boundaries

The shell recreates Apps for the full selected workspace boundary. Its launcher
snapshot observes the selected SQLite partition, with connection-qualified WApps
and installed Napplets. Refresh is scheduled independently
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

## Installed private NSites (Mac 397, iPhone 135)

Name the package `app.nsite` (a ZIP with the format below; any MIME type,
including `application/octet-stream`, or `application/vnd.ambulando.nsite+zip`).
Open the File and choose **Install NSite**. Opening the preview never
downloads. A `.zip` File that is a valid NSite package still offers
**Review NSite**. Ordinary ZIP Files keep their normal actions and are refused
as packages.

The review downloads fresh bytes, verifies them against the File row
(workspace, channel, revision, object, size and SHA-256) and shows the alias,
revision and network profile. **Trust and install** rechecks the File, opens
the new viewer and waits for its page to commit before saving the
installation. With **Show in Apps** on, the first install adds one personal
File card (`file:<workspace>/<file>`) showing the app name. Installing again
never adds a duplicate and restores a removed card.

Installed bytes and a JSON index live on the device under
`Application Support/<bundle>/PrivateNSites/<boundary>/`, keyed by server,
account and workspace. The File card, `tracker.ambulando` and, on Mac, the
install mention open that verified copy without a prompt or network request. Launch
refuses a copy whose local File row is archived, deleted or moved, and refuses
a corrupt copy and offers **Repair**. Another File cannot take an installed
alias. An alias with no installation in the current workspace shows a notice
and never falls back to the web.

Opening Apps or an app starts a throttled, targeted File check in the
background. A newer revision shows **Update available vN** on the card and
**Update to vN…** in its menu. The installed revision stays open. An update
needs consent and is refused for an older revision, a different digest at the
same revision, a changed alias or a different workspace, channel or File.
The previous installation stays in place until the new viewer commits; stale
tabs are then replaced. Storage profile and saved data carry over. Key
approvals are tied to the revision and digest and must be granted again.
A 403, 404 or 410 from the File, or an archived source, revokes the
installation: open tabs close and local bytes are removed. The card stays.
Offline errors change nothing.

The card menu offers Open, Check for update or Update, **Open source File**,
**App info and permissions** (with revoke) and **Uninstall**, which keeps
the card and browser data. Mac installations saved by earlier builds move to
the new store on first load, after their bytes verify. They keep the same id,
WebKit profile and approvals. Entries that cannot be verified stay in place.
Encrypted workspaces install from Files but skip discovery rows.

Validation: `swift test` in `AmbulandoCore` (`NSiteInstallationTests`,
`PersonalAppsStoreTests`), then the Test app with fixture archives in
`AMBULANDO_NSITE_DIR`: Mac `-AmbulandoFixtureReset -AmbulandoUITestFixture
-AmbulandoMacThreadRegression -AmbulandoMacNSiteInstallCheck` and iPhone
simulator `-AmbulandoUITestFixture -AmbulandoFixtureReset
-AmbulandoPhoneNSiteInstallCheck` (`SIMCTL_CHILD_AMBULANDO_NSITE_DIR`).
Sign simulator builds ad hoc: unsigned builds lack keychain access and
downloads fail closed with `checking`.

## Private NStack NSites on Mac

Create a ZIP containing exactly two root files, a self-contained UTF-8
`index.html` with inline scripts and styles and a UTF-8 `nsite.json`.

```json
{
  "version": 1,
  "name": "Field notes",
  "alias": "field-notes.ambulando",
  "origins": ["https://api.example.org"]
}
```

Use a lowercase DNS label of 1–13 ASCII letters, digits or internal hyphens.
Names start with a letter or number and accept letters, numbers, spaces and
`._()-` up to 64 characters. List up to 16 distinct exact lowercase HTTPS
origins without paths, wildcards, credentials or trailing slashes. Use
`[]` for an offline app. Use `zip -X site.zip index.html nsite.json` with a
fresh archive. Stored and deflated members are supported. The ZIP limit is
8 MiB, HTML 16 MiB and JSON 16 KiB. No ZIP paths are extracted.

Upload to a private NStack File and share
`@[Install Field notes](mention:file:FILE_ID)` in the workspace.
Labels starting with `Install ` open a native review. Ordinary File links
retain their existing behavior. The label grants no permissions. The Mac
reads the File through WorkspaceSync, checks the workspace, channel, size,
revision, object and SHA-256, and displays the package identity and requested
origins. This verifies bytes against the authorized File. It does not certify
the publisher or the safety of JavaScript. Review the source before approving.

Apps, the install mention and the bare or HTTPS alias reopen one resizable
Browser tab from the verified local copy, without a network wait (Mac 397).
A changed release requires fresh consent. Keep the File ID and alias stable
across updates to retain local data. Different Files cannot claim the same
installed private alias. Accounts, workspaces and Files have separate
persistent WebKit stores. The original pinned Muster archive remains readable
with its previous storage profile and origin. It has no network permission.
Generic replacements of that original release use a separate profile and cannot
read its catalogue. Retain the original backup for any future migration.
Public and private installs reject conflicting aliases. Loss of access does
not redirect a private alias to a public app.

### Personal links across devices (Mac build 368)

Open a `.nsite` File and select **Install NSite**, or a ZIP File and select **Review NSite**.
For a local installation use **Review NSite update**. Review checks the current
File and package before showing **Trust and install** or **Trust and update**.
A ZIP extension alone never establishes trust. Ordinary download and reference
actions remain available. Opening the preview does not download a ZIP.

Each enabled workspace syncs private links in the background on startup,
foreground refresh and installation. Opening Apps refreshes the selected
workspace. Open **Apps → Download and review** to fetch a
package. The Mac checks current File access, channel, revision, optional version
and digest before download. A changed release requires **Review latest version**
and the normal trust decision. An unavailable File can be retried. The Mac
rechecks the File on approval and on later launches, reusing verified local bytes.
Existing installations take precedence. Removing a card hides that File on
this Mac until you explicitly install it again through File review or its install mention.
Other devices keep their links. Permissions, browser data and keys stay local.

The SQLite link cache is partitioned by the workspace boundary. The existing
installation catalogue supplies pending additions after restart. The client
lists private rows owned by the signer in `ambulando_nsite_installs_v1` via
the registered workspace app's v4 app database. Each create uses the lowercase
SHA-256 hex of UTF-8 `userNpub-workspaceUUID-fileUUID` with lowercase UUIDs.
Schema 1 stores `workspace_id`, `file_id`, `channel_id`, `title`, `alias`, numeric
File row `revision`, ZIP `sha256` and optional immutable `version_id`. Clients
never replace or delete a remote row. Fresh Core uses the same app database
contract while its File service remains responsible for File reads. Encrypted
workspaces skip link exchange because the row format has no E1 envelope.
Before each list page and each create, including retries, the Mac signs two
workspace GETs. Both must return HTTP 200 and the exact workspace ID.
`encryption/state` must report `mode: "standard"` and `sync-encryption` must
report `enabled: false`. The v4 sync response identifies the workspace and app
under `identity`. Older responses with a top-level workspace ID are supported.
Conflicting identifiers or active encryption metadata stop the exchange.
If checks fail the Mac keeps local installations and cached links. Apps shows
a retry action for discovery errors. An `app_not_found` response requires a
workspace administrator to check registration. The Mac does not register an app
on behalf of the user.

Use `fetch` with an absolute URL and explicit authorization headers. A native
bridge accepts GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS, with buffered
request and response bodies up to 8 MiB each. It allows Accept, Authorization,
Content-Type, If-Match, If-None-Match, Range, Cache-Control, Prefer and X-
headers. It uses system libcurl with TLS verification and public IPv4 sockets.
It does not follow redirects, share cookies, use environment proxies or allow
ambient credentials. Direct page connections, remote assets and frames are
blocked. Streaming, XMLHttpRequest and IPv6-only endpoints are unsupported.

The selected top document can request `window.nostr.getPublicKey()`,
`signEvent` and NIP-44 encrypt/decrypt with its own account key or a peer’s
lowercase 64-character hex public key. For each peer operation the signer
shows the peer and asks for **Allow once** or **Deny**. Neither a saved
self permission nor timed access authorizes peer requests. For NIP-98
use kind 27235 with a single `u` tag targeting a declared origin. Include
the method and the payload hash when applicable.

On Mac, deny the request, allow once, remember its type until revoked or allow
the following operations for 60 minutes, 24 hours or 1 week. A type means public key access,
signatures of one event kind, self-encryption or self-decryption. Remembering
kind 27235 covers all methods and paths on every origin declared by this
installation. Each timed approval covers all four operations and all event kinds.
It never extends on use and ends early on lock, account change or quit.
The original deadline applies both when the key is used and when the result
is returned. A request still running at expiry receives no result.
Approvals apply only to the current installation, File revision, package,
workspace and account. An update or reinstall requires fresh approval.
Open the browser’s **…** menu to see the countdown and remembered key approvals.
Under **Site permissions**, revoke one type or choose **Revoke permissions**
to clear all key approvals for this installation. If a permission save fails, use **Retry save**
above the browser bar. A pending local snapshot limits which saved permissions
can be restored after a restart. File selection and network permissions
remain separate. The app receives no workspace bridge or private keys.
Lock, workspace changes, channel loss and removal invalidate the tab.
Archiving or deleting a listing keeps the installation and local WebKit data.
Back up important data before clearing that store.

### Private apps on iPhone (134) and Mac (392)

With the same account and workspace enabled, existing Mac installations
supply the original discovery links automatically. On iPhone, open **Apps → Private apps**, select Tracker,
review its File ID, revision, server and data namespace, then choose
**Trust and open**. Approve key operations once or for up to an hour in
this launch. Tracker's **Lock** closes the tab. On iPhone **Revoke all key
approvals** also closes the tab and cancels outstanding transfers. It cannot
undo a write already received by the server.
The verified package supplies the displayed title and optional PNG after launch.

From iPhone 135, **Apps → Available private apps** lists discovered apps not
yet installed; installed ones become File cards (see above). Earlier builds:
to reload a private app on iPhone, go to **Apps → Private apps** and tap
**… → Update to latest** beside the app, including Tracker. The row shows
the last opened revision. Update downloads the current authorized package
again even if that revision is unchanged. Review the verified revision and
permissions, then choose **Trust and open**. The new viewer uses the same
local storage and replaces the old tab only after WebKit commits the page.
Cancel or a failed download leaves the existing viewer alone. Access loss
can still close it independently. If offline, reconnect and try again.

The phone follows the same standard-workspace discovery rules as Mac.
It never publishes a copy of the Mac browser profile, locally saved data,
credentials or approvals. It rechecks File access before downloading and
after approval. A newer revision of the same File and alias needs fresh
approval. A changed digest at the same revision fails verification.
Removing the directory row removes the link on refresh. An existing Mac
installation can publish a missing link again. **Hide on this phone** and
Mac removal are local choices. Use **Restore hidden private apps** on
iPhone to undo hiding.

The phone accepts offline v1 packages and supports separate Tracker and
Social Planner network profiles in `PrivateRowsPolicy.swift`. The phone
checks the server, workspace, routing app and data namespace before approving
NIP-98 requests. Social Planner also requires the reviewed File, channel,
revision 9 and ZIP digest at review, launch and runtime. Future revisions
require a client policy update. Planner can read identity and registration,
check status, query and mutate private rows. It cannot provision registration
or policy. The page uses the existing NIP-07 and NIP-44 approval flow.
Ordinary links retain their normal browser behavior. Generated JSON exports
use the system file picker and are limited to 10 MB.

### Synthetic phone checks

Use a disposable Tracker ZIP built from the source with its embedded PNG
and default namespace. Set `scratch` to an empty ignored directory and
`zip` to that archive. The first check uses Mac WebKit with mocked signing
and fetch. The second links an existing Mac Release build of AmbulandoCore
and uses separate disposable stores, a synthetic signer and a mock directory.
It checks repeated signed downloads at the same revision and verifies an
offline update fails without removing the ordinary cached copy.
Both checks run locally. An iPhone build and on-device test remain separate.

```sh
swiftc -swift-version 6 -I Config/PrivateHTTP \
  Ambulando/Browser/Private{SiteViewer,Package,Fetch,RowsPolicy}.swift \
  scripts/check-phone-private-site.swift -o "$scratch/check-phone"
"$scratch/check-phone" "$zip"
b=build/mac-release/Build
p="$b/Products/Release"
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
  -I "$p" -Xcc -fmodule-map-file="$b/Intermediates.noindex/GeneratedModuleMaps/libsecp256k1.modulemap" \
  "$p"/{AmbulandoCore,AmbulandoSyncCrypto,CryptoSwift,FxProtocol,P256K,libsecp256k1}.o \
  -lsqlite3 -lz -D PRIVATE_UPDATE_CHECK Ambulando/Browser/PhonePrivateApps.swift \
  scripts/check-private-sync.swift -o "$scratch/check-sync"
"$scratch/check-sync" "$zip"
```

For Social Planner use the same Mac build and private copies of the prior
and reviewed archives. The check seeds revision 5 locally for the upgrade
case and also exercises an empty installation store.

```sh
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
  -I "$p" -I Config/PrivateHTTP -Xcc -fmodule-map-file="$b/Intermediates.noindex/GeneratedModuleMaps/libsecp256k1.modulemap" \
  "$p"/{AmbulandoCore,AmbulandoSyncCrypto,CryptoSwift,FxProtocol,P256K,libsecp256k1}.o \
  -lsqlite3 -lz Ambulando/Browser/Private{SiteViewer,Package,Fetch,RowsPolicy}.swift \
  scripts/check-social-planner.swift -o "$scratch/check-planner"
"$scratch/check-planner" "$prior_zip" "$reviewed_zip"
```

### Regression checks

For a synthetic cross-device check, run
`python3 scripts/check-private-links.py "/path/to/Ambulando Test.app/Contents/MacOS/Ambulando Test"`
with an unsandboxed Test build. This creates a disposable Tracker ZIP, serves
only metadata on startup, then checks the card, download count, consent,
cached launches, removal, stale version review, chat preview installation and
updates, and older catalogue backfill.

For the separate install-mention check, use an authorized File download and its matching File show JSON in ignored
scratch storage. Build the isolated AmbulandoMacTest scheme with the Test
configuration. For a sandboxed run, stage temporary copies under the Test
container’s Data/tmp directory and remove them after the check. Set
`AMBULANDO_SITE_ROW` and `AMBULANDO_SITE_ZIP` to those local paths and launch
the test executable with `-AmbulandoUITestFixture -AmbulandoMacThreadRegression
-AmbulandoMacPrivateSiteCheck`. The synthetic transport substitutes its fixture
workspace. It exercises rendered thread mentions, trust, installation, resize,
Apps, alias and link reuse, coalescing and a simulated stale failure after removal.
It checks the ends of long content and tags through accessibility, then exercises
denial, verified signing, a fresh prompt after allowing once and lock revocation.
For a network-enabled fixture the check also exercises 50 signatures under one
kind approval, self encryption and decryption, explicit peer denial, and revocation. Add
`-CheckSchemaDeployment` with the Tracker package to exercise its own sign-in
and Deploy Schema controls through the first query. In this Test fixture
private fetches use in-memory responses exclusively. Run the AmbulandoCore
NIP07 and NIP44Broker tests for clock, queue and account isolation checks.
For the standalone WebKit check compile and run from the repository root.

```sh
swiftc -swift-version 6 -D PRIVATE_SITE_CHECK -I Config/PrivateHTTP \
  Ambulando/Browser/Private{SiteViewer,Package,Fetch}.swift \
  scripts/check-private-site.swift -o "$scratch/check-private-site"
"$scratch/check-private-site" "$AMBULANDO_SITE_ZIP"
```

The standalone test injects a generated PNG and a temporary backup destination.
It checks photo persistence, separate profiles, tamper rejection, network and
navigation denial, encrypted export and restore. Native file dialogs still need
a manual check.


For an approved package that declares an NStack server as its first origin,
compile the same command with `scripts/check-private-network.swift` instead
and pass that ZIP. The test performs a read-only discovery GET, checks denied
destinations and revocation, and deletes its disposable profile. The integrated
Test fixture also verifies signed GET/POST events and a self-encryption
round trip for a network-enabled package without submitting the events.

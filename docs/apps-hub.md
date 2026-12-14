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

## Screening Room (Mac 287, iPhone 124)

Open Apps → Screening Room, select a project, then choose a film. The first
selected cut is the exact submitted revision. The picker distinguishes it from
the latest save. Selecting a different cut stops the old player and loads the
chosen original. Reload reopens the project and refreshes the revision history.

This built-in File napplet has a native presentation and no arbitrary web or
storage interface. [Agent submission instructions](screening-submissions.md)
describe the channel File format. No installation, personal copy or public link
is required. Existing HTML preview collections stay separate.

The index immediately reads saved project metadata from the active workspace's
local store, observes File and channel changes, and schedules background channel
File refreshes. The refresh button forces another list read. The typed provider
currently lists at most 200 recent Files per channel and 200 recent revisions per
File. Older records may be absent on a new device. A missing submitted revision
never silently switches playback to a different cut.

Opening a project or a film requires network authorization. The host checks
workspace and channel membership, file and revision identity, and video MIME type.
When a cut is selected the host rechecks the project head and video File and
loads an MP4, M4V or QuickTime movie. Up to 100 MiB it verifies the exact length
and SHA-256 before serving the bytes to AVFoundation in memory. Larger cuts
require the existing authenticated transfer endpoint with byte ranges. Codec
support depends on the device. The host drops the active player on navigation
or lock. No credentials or permanent playback URLs enter submission data.

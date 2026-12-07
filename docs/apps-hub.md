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

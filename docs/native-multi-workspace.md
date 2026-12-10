# Native multi-workspace navigation and sync

The iPhone and Mac clients can enable several workspaces while focusing one sidebar and
content pane at a time. The workspace button lists every enabled workspace by name,
marks the active workspace and switches directly to the captured account/workspace.
Choose workspaces, Add NStack connection and management controls follow the list.
Enabling a second workspace keeps the existing focus; it does not switch the sidebar.
The chooser explains this distinction. Paused workspaces remain available in Choose
workspaces and retain their cache and drafts.

Selection is opt-in: an existing installation starts with its remembered workspace.
The workspace chooser groups choices by NStack and can add another NStack using the
same unlocked identity. Each enabled workspace retains its own scopes, channels,
preferences, colour and runtime. The sidebar shows the focused workspace's scopes and
channels, with explicit loading, empty and error states. An empty or inaccessible
workspace does not acquire channels by switching. Workspace colour supplements its
accessible name and never determines routing. Management retains connection details.
The existing iPhone navigation header and Mac window title/toolbar use a faint 12%
workspace-colour tint over the light or dark surface, including the Mac window controls.
There is no separate workspace-colour row. The compact composer/modal indicator reads
“Working in <workspace name>” and keeps its destination colour dot. Changing the selected
workspace or its saved colour updates the existing header without moving controls.
On iOS 26 the native toolbar items hide their shared glass backgrounds through
`sharedBackgroundVisibility(.hidden)`. Menu and action controls use transparent 44pt
minimum targets with even spacing; badges, avatar and existing actions remain intact.
Mac toolbar spacing and native window chrome remain unchanged.

## Runtime ownership

`WorkspaceBoundary` identifies normalized Tower HTTPS origin, signer, application and
workspace. `WorkspaceStorePool` owns one SQLite partition per full boundary; see
[migration policy](multi-workspace-storage.md). The original database becomes the
connection/discovery catalog. It is never the runtime outbox or content fallback.

`EnabledWorkspaceEntry` owns a `NativeWorkspaceRuntime`: partition, cursor/feed,
foreground stream, scoped scheduler, access state, outbox, write sender, document
saver, command manager and boundary-rooted file cache. Selecting a different entry
changes the one content pane without stopping the other enabled entries. Queries and
change notifications stay inside their partition. Delayed UI work checks context
revision and connection/application before applying a result.

All scoped scheduler facades feed a single bounded `SyncEngine`. Keys contain the
connection and full workspace boundary. Equal-priority jobs rotate between boundaries;
per-connection occupancy leaves room for another Tower in both background and
foreground work. A foreground slot is reserved for visible work and sends. History
hydration remains bounded and cached navigation does not wait for network catch-up.

## Pause and resume

Unticking synchronously closes read and write activity gates, then cancels that
boundary's queued work, retries, reads, stream and document leases. A generation lease
follows scheduled work across child tasks and actor calls. Transport and SQLite
materialisation reject old-generation results after an immediate pause/re-enable.
Local draft and preference writes remain possible without a network lease. Durable
send-state reconciliation can retain an unknown outcome while content materialisation
is fenced. Other workspaces, including those on the same Tower, continue.

Resume shows cached navigation, revalidates workspace/application access and catches
up the saved event cursor. Cold activation can reopen writes from recent validation
as described below. Frozen request
bytes and request identifiers survive cancellation; replay/reconciliation uses the
existing Tower idempotency contracts. No paused workspace can submit through another
connection. Access loss closes its write gate and removes only that partition's
inaccessible server content; local pending work stays available for recovery.

Empty selection is persisted explicitly. It shows the workspace chooser instead of
silently enabling a default on launch. Collapse and reorder affect presentation only.

## iPhone background policy

Streams run in the foreground only. Opportunistic background refresh rotates its
starting boundary across launches/windows and schedules enabled workspaces through
the shared pool. Expiration cancels the window; already committed pages/cursors stay.
Push hints can fetch only an enabled, unambiguously matching origin/workspace. A tap
never enables a paused workspace implicitly. Credential lock restrictions still apply;
the existing optional read credential is pinned to its configured origin and cannot
sign for another origin. No APNs/backend capability is added by this feature.

Workspace transfers use the cancellable runtime HTTP path and scheduler rather than
the old globally keyed system transfer registry. An interrupted upload retains its
prepared object for explicit retry. This sacrifices system-managed continuation of
new transfers while the app is suspended in order to enforce scoped pause and avoid
cross-Tower transfer collisions. Existing global transfer records remain recoverable.

## Validation surfaces

Core fixtures exercise identical server IDs across Towers and identities, application
namespace changes, idempotent migration, frozen writes, pause/re-enable races at SQL
and transport boundaries, concurrent event streams, fair scheduling and access loss.
`MultiWorkspaceUITests` covers native iPhone opt-in selection, shared unread routing,
collapse and final pause/relaunch/re-enable. The Test-only Mac multi-workspace check
uses isolated sample credentials and stores and writes its report only to ignored
handoffs. These fixtures do not certify real Tower or installed-device behavior.

Live multi-Tower traffic, physical iPhone background expiry, and installed MacBook
verification require their own evidence. A successful source build/push is separate
from installing or testing an app on a user's device. Web, Android, backend routes,
a combined Home dashboard and a second Mac content pane are outside this feature.

## Generic App Data workspaces

A workspace on an opted-in Tower may serve read positions (`resource_view_state`, the only approved generic family) through NStack
App Data instead of the typed routes, decided per boundary by that workspace's own capabilities route; the original workspace and
every other family stay typed. See [generic App Data](app-data.md).

## Direct workspace switching (Mac source build 203)

The native Test check exercises the footer's actual action builder and AppKit menu,
including list order, active checkmark and separator. It enables a second workspace
without focusing it, follows direct actions A–B–A online and offline, presses the
selected workspace's scope/channel controls, and checks exact navigation snapshots,
drafts, independent streams, pause/resume and repeated workspace UUIDs across NStacks.
A stable Test-only `-AmbulandoWorkspaceRun <UUID>` namespace permits a second process
with `AMBULANDO_WORKSPACE_PHASE=relaunch` and `-AmbulandoFixtureOffline` to verify
persisted focus, enabled choices and draft recovery. Never reset that second launch.

Run `-AmbulandoMacThreadRegression -AmbulandoMacMultiWorkspaceCheck` in the separate
Mac Test bundle, with `AMBULANDO_MAC_MULTI_WORKSPACE_REPORT` pointing under the
checkout's ignored `tmp/docs/handoffs/`. For command-line evidence, ad-hoc sign the
disposable Test bundle without sandbox entitlements so its working directory and report
path remain the checkout; this is a harness override, not production app configuration.
The first run also uses `-AmbulandoFixtureReset`. Remove only task-owned fixture
namespaces and build output after retaining the small reports.

The shared iPhone menu source has the same direct list; iPhone build/device validation
and web parity remain separate delivery work. Fixture success does not prove channel
existence or live account behaviour on Pete's MacBook.

## Remembered write readiness on cold launch

iPhone source build 120 and Mac source build 228 can reopen a cold workspace's write scheduler from a successful
check recorded within the last seven days. The receipt is stored in that workspace's SQLite partition and includes
the full backend, signer, app and workspace boundary. Typed workspaces record live membership confirmation for the
exact app. Fresh workspaces record completed, validated catch-up for the exact manifest version and digest. One
kind of receipt cannot stand in for the other.

Cold launch still rechecks in the background. A brief network outage can leave remembered readiness in place until
its deadline. An authoritative refusal, membership loss, or incompatible fresh installation closes the gate and
removes the receipt. Pausing or locking closes the active lease, and re-enabling the same runtime still revalidates.
The receipt only changes when the scheduler may try a request. Every request still uses the current signer and
NStack's normal authorization. Typed GET, HEAD and exact app-scoped table queries may use the existing read gate
while writes are waiting for validation.

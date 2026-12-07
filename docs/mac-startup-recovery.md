# Mac startup recovery

Ordinary cold startup opens workspace Home. A banner offers **Resume saved thread** when a conversation
was left open. Choosing it opens the normal Thread view with its existing Reply draft. Closing the resumed
thread returns to the screen underneath. Deliberate notification/reference navigation and normal in-session
navigation retain their existing dispatchers. See [Home startup and Mac sidebar](home-startup.md).
The shared Swift startup source applies to iPhone/iPad too; their build/device acceptance remains pending.

Startup reads the saved thread route without deleting or rewriting it. Channel and reply drafts, staged
attachments, outbox messages, identity, connection and preferences keep their existing storage. Ignoring the
banner and quitting leaves the conversation available on the next launch. Resuming an older Chat-stack route
migrates that navigation on deliberate opening, so subsequently closing the thread stays closed.

This is a recovery mitigation for a reported Mac launch beachball over an empty Thread/Reply sheet. An empty
thread and a persisted relaunch passed the baseline fixture checks; the historical real-account hang was not
reproduced. The change avoids automatically mounting the saved thread during launch; it does not establish
or repair an underlying content-specific hang. If resuming still hangs, preserve the data and capture the
running Ambulando process with Activity Monitor's **Sample Process** for diagnosis.

## Focused regression

Build the isolated Test app:

```sh
xcodebuild -project Ambulando.xcodeproj -scheme AmbulandoMac -configuration Test \
  -destination platform=macOS -derivedDataPath build/test-mac \
  -skipPackagePluginValidation ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  SWIFT_OPTIMIZATION_LEVEL=-Onone build
```

Run the executable with `-AmbulandoMacThreadRegression -AmbulandoMacStartupThreadCheck` and these additional
flags, in order, waiting for each process to exit successfully:

1. `-AmbulandoFixtureReset -AmbulandoMacStartupThreadSeed` seeds a channel draft, an empty thread and a reply draft.
2. `-AmbulandoMacStartupThreadResume -AmbulandoMacStartupThreadKeepDeferred` checks Home before deliberate
   navigation to Chat, keeps the stored route and both drafts, and exposes the resume action. Run twice to cover ignoring it.
3. `-AmbulandoMacStartupThreadResume` presses the real resume button, verifies the reply draft, closes the thread
   and checks the channel draft. It also switches workspaces and back to check banner ownership. The button's
   accessibility action is exercised; external hardware key delivery is not established by this harness.
4. `-AmbulandoMacStartupThreadClosed -AmbulandoFixtureOffline -AmbulandoFixtureSlowContextRestore` checks Home
   after the prior process closed its conversation, cached reference navigation and deliberate notification navigation
   during a delayed local restore.
5. `-AmbulandoFixtureReset` exercises deliberate opening, native keyboard focus, editing, close/reopen and durable
   reply edits in fresh sample data.

Each run also checks the native sidebar divider, retained width, hide/reveal and compact controls. The seed leaves
268 points as a known checkpoint for subsequent process-relaunch checks; reset runs start at the 228-point default.

Only the dedicated Test bundle uses a stable `startup-thread-regression` fixture namespace for this check;
ordinary regression runs retain disposable databases. The fixture reset applies only to isolated sample data.
The existing main-actor heartbeat and independent watchdog guard responsiveness. These checks do not prove a
real Tower round trip, Intel execution or recovery on the reporting Mac. Release installation and authenticated
live evidence must be recorded separately on the delivery task.

## Write readiness and event catch-up (Mac source build 117)

Workspace startup validates access and applies event catch-up before opening its write services.
Historical task/thread/document events can name a record already removed from Tower. Tower's
resource-existence authorization check returns **400 `resource-not-found`** before the route can
return 404. Native event materialization treats that exact response like its existing missing-record
case, removes the cached server copy and continues the batch. Other 400 responses, authentication
failures and server errors keep the cursor replayable. No pending outbox message, attachment,
identity or connection is reset.

A transient startup failure also receives up to three bounded retries. Successful revalidation
reopens the existing write fence and drains retained sends; workspace pause/lock invalidates the
retry. The permission fence is never bypassed. A permanently rejected startup remains visible as
an error rather than enabling writes.

The isolated Mac Test executable accepts these checks together with
`-AmbulandoMacThreadRegression` (run each as a separate process):

- `-AmbulandoMacMissingResourceStartupCheck`: historical task/thread 400 responses, a later valid
  incoming message, retained/new outgoing sends, real image prepare/upload/complete and a durable
  unsent image draft.
- `-AmbulandoMacWriteStartupRetryCheck`: one failed startup followed by recovered transport,
  automatic send recovery and retry of the retained image without a network-return notification.

Core `LiveSyncTests` cover cursor progress and refusal to skip other validation/authentication
failures. `DeckActivityTests` cover canonical thread cards before transcript hydration, current
activity ordering, channel boundaries and archive exclusion. Inbox merges thread metadata with
cached messages, keeping one card and leaving the normal transcript fetch to deliberate opening.
These paths are shared native code, so the behavior also applies to iPhone/iPad; the focused
interaction harness runs on Mac. Local synthetic transport evidence does not establish installation
or live authenticated behavior on another Mac.

## Write gate and diagnostics (Mac source build 118)

Build 117 kept sends closed until event catch-up, Inbox hydration and list refreshes all succeeded, so one
slow or unreadable record could strand every send, reply and image upload as "Sending…". Build 118 splits
the two: **access** (membership and application verified, identity unlocked and matching the connection's
signer) opens the write fence; **data** (catch-up and refresh) is tracked separately and its failure no longer
affects sends. Confirmed authority loss (events answer 403/404) closes the fence again, clears both flags and
keeps every row durable. Pause, lock or cancellation while the signer is checked never reopens it.

A send refused by the closed fence stays queued with code `waiting-for-workspace` and the row reads
"Waiting for this workspace's connection to be verified; it will send automatically." (not "Sending…").

Settings › diagnostics now starts with a `Workspace state` block per workspace:
`access=verified|pending data=caught-up|pending reads=on|off writes=open|fenced unsent[state=count…]
lastStartupFailure=stage=<access|write-open|catch-up|refresh> http=<status> code=<tower code> route=<area>`
(or `network=<URLError code>`). Counts and codes only; no ids, text or names.

Checks (separate processes, with `-AmbulandoMacThreadRegression`): `-AmbulandoMacCatchUpFailureStartupCheck`
(unclassified 400 on a catch-up record: sends and image upload still complete), and
`-AmbulandoMacAccessLostStartupCheck` (events 403 after discovery: writes fenced again, send stays durable
with the waiting status). Inbox hydration now remembers records Tower reports gone so they stop consuming the
30-record budget that readable threads (for example a DM conversation) need.


## Retained workspace schemas (Mac source build 212)

An attached workspace records its exact manifest version and digest in the catalog.
Installation offers and runtime compatibility are separate: the 67-table Inbox
installation package offers a reviewed upgrade from the previously released
60-table v1 schema, but that does not invalidate an existing 60-table runtime.
`runtimeProfile(version:sha256:)` retains the exact released 60-table manifest
(`ambulando-core-v1-60.json`, unchanged from source commit `6fa0adb`), alongside
the current declared profiles. It never derives new tables at the old version,
changes the stored mode, installs an upgrade, or replays a queue under another
contract. Server installation validation still fences writes. Personal Inbox
requires its schema tables and remains unavailable until the explicit upgrade.

A workspace runtime failure is contained to that entry; other usable enabled
workspaces can finish startup. Unknown version/digest pairs receive no runtime
and no writer, and their partition and private pending work remain on disk.
The app shows the workspace error and selects a usable sibling where available.

Core regression:

```sh
swift test --package-path AmbulandoCore --filter CoreApplicationProfileTests
```

The Test-only cold-start check seeds a previously attached schema marker before
`AppModel.start` restores workspaces. It uses synthetic credentials and local
transport, never installed account data:

```sh
'<test-build>/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacRetainedSchemaCheck
```

Add `-AmbulandoMacUnsupportedSchema` to test an unknown digest alongside a
healthy enabled workspace. These checks establish local startup and contract
selection, not real-account installation or server acceptance on another Mac.

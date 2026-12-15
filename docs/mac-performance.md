# Mac chat performance (Mac source build 180)

## What reloads what

Chat screens read the local store through `LiveQuery`. `ChatInvalidation` (AmbulandoCore) decides which change keys
reload each screen, and `ChatRefresh` decides which parts of its snapshot are read again.

| Screen | Reloads for | Ignores |
| --- | --- | --- |
| Channel feed (`ChannelView`) | messages and outbox rows of this channel, thread records, channel records, people, reactions, writes, access | other channels' messages and sends, unrelated tables |
| Thread (`ThreadView`, Mac popout) | this conversation's messages (including inherited branch history), its thread record, outbox, people, reactions, writes, access | other conversations, channel records |
| Chat list (`ConversationInbox`) | messages, thread records, channels, scopes, view states, people, access; with a channel selected, only that channel's messages | catch-up cursors, tasks, documents, files, comments, notifications, reactions, writes, drafts |

Safe fallbacks are kept: a key without a conversation scope, a workspace-wide reset (`workspaceId == nil`) and any
`.access` key (records removed for deletion or lost access) always reload, and the first read of every query (and of a
resumed one) reads everything. A message moved to another channel is announced under its old and new conversations,
so the channel it left reloads.

Within a reload, a part is kept only when none of its tables changed since the last successful read of the same query:
people (members, agents, profiles), reactions and pending writes (only messages new on screen are read), thread titles,
the channel record and the messages themselves. A failed read keeps its changes for the next attempt. Batches that
arrive while a read runs are merged into one following read.

Channel rows receive only their own reactions and writes (`MessageExtras.forMessage`) and are `Equatable`, so a
reaction redraws one row. `MessageDisplayCache` evicts the least recently used message at its 3,000 limit (it used to
drop every entry) and replaces an older version of a message with its newer one.

Screens out of sight stop reading: thread and channel queries pause on disappear (rows stay for a screen that comes
back) and so do the composer's mention, draft and mention-revision queries. `.task` resumes them on appear.

## Closed popouts keep their state

SwiftUI keeps the state of every closed Mac thread popout alive: the main window's `DisplayList.ViewUpdater` view cache
holds closures from the removed popout's platform views, and those closures capture the thread view (with its live
queries and the composer's). Before build 170 each closed popout kept re-reading its thread, people and extras on every
change; 19 opens meant 19 extra readers. The queries now pause on disappear, so retained state is inert. The state
itself is still retained (a framework-level cache, reached through many closure sites); removing that needs a separate
change. The performance check reports the live count (`released liveThreadStates=…`).

## Reaction refresh scheduling (Mac source build 179)

Reaction refreshes schedule one keyed job per message through the existing shared sync engine. Previously one job
held a slot across up to 40 sequential reads, preventing higher-priority navigation from using that slot between
targets. Channel and thread views share a message's key, queued requests coalesce, and an in-flight request can rerun
once when another caller asks for fresh data. The existing 40-target bound and engine concurrency limit still apply.
Failed reads retain cached reactions; cancellation is checked again before saving a late response. Empty or identical
reaction replacements do not publish store changes; additions, edits and removals do.

`ReactionSchedulingTests` holds a real reaction transport read, queues a task-detail refresh and checks request order.
It covers two-target and 40-target cases, a saturated three-slot pool, overlapping callers, cancellation, failed reads
and repair, and store publication. This tests scheduling delay rather than measuring end-user input latency.
Read-state pagination, event cursor advancement and reconciliation are unchanged; this correction does not remove
the independent rich-thread layout cost measured below. The scheduling and store changes also apply to iOS.

## Measured thread pages (Mac source build 180)

Mac threads render 20 measured messages per page, using the same size for the local read and Earlier/Newer navigation.
This bounds the rich-text layout needed to open a thread. The complete local transcript and inherited branch history
remain available; smaller pages require more paging actions. Saved message identities still restore the reading
position, and a deleted anchor falls forward to the surviving history. A fresh selection opens the newest page.
Paging does not alter unread state. iOS retains its 50-message measured pages.

The layout remains a measured stack: reintroducing estimated lazy row heights would lose the exact restoration and
scroll behavior described above. A single very large message can still be expensive, and SwiftUI still retains inert
closed popout state. The page change does not resolve every possible source of latency.

## Performance check

`-AmbulandoMacPerformanceCheck` runs in the isolated Test app (`studio.otherstuff.ambulando.mac.test`, fixture data
only) with `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture`. It seeds a 61-message rich
thread (tables, nested lists, code and diagram fences, quotes, mentions, links, a storage and a remote image) through the
fixture Tower and prints `PERF` lines:

- `threadOpen.plain` / `threadOpen.rich`: first and cached opens of the focused popout (time to the loaded snapshot,
  to a drawn window, main-thread CPU), cell body evaluations, query starts, loads and reads.
- `released`: thread, composer and panel states still alive after 18 popouts closed.
- `richScroll`: drawing each of 122 scroll steps through the rich page.
- `channelSwitch`: Chat list context switches between local channels.
- `typing.idle` / `typing.burst`: 30 ms keystrokes into the popout composer, alone and while sync writes 40 unrelated
  channel rows and a reaction every 100 ms plus a reply in the open thread every second. The burst asserts that no
  people are re-read, the Chat list reads at most 12 times and only the open thread reads.

Options: `AMBULANDO_PERF_LABEL`, `AMBULANDO_PERF_ONLY=typing|opens`, `AMBULANDO_PERF_NOAX=1` (no accessibility
client; skips the AX-located scroll phase), `AMBULANDO_PERF_HOLD=<seconds>` (keeps the process for `heap`/`leaks`).
The isolated Debug Test bundle alone accepts `AMBULANDO_PERF_PAGE_SIZE=20|50` for same-binary comparisons.
`AMBULANDO_PERF_RICH_CPU_BUDGET_MS=<milliseconds>` makes the fixture assert its median cached rich-open main-thread
CPU against an explicit investigation budget. This is a regression probe, not a product latency guarantee.

Protocol: compare builds of the same harness on the same machine, alternating runs, and check the host load first. The
build host is shared with other workers (an Android emulator ran at ~420% CPU during part of the build 170 work), so
wall-clock times varied by 2× between runs; counters are exact and main-thread CPU time is steadier. Test builds are
`-Onone`; pass `SWIFT_OPTIMIZATION_LEVEL=-O` for timing. These are fixture timings on the build host, not input
latency on another Mac.

## Rich content findings (build 170)

Opening the 61-message rich page costs about 2.3–2.5 s of main-thread CPU with an accessibility client and about
1.3 s without one; the cost is SwiftUI layout of the 50-message measured page (and accessibility focus traversal when a
client is attached). App code — Markdown parsing (prepared off the main actor and cached), attributed strings, fonts
and the table layout — is a few percent of the samples. Removing the empty `safeAreaInset` of the fixture label and
reporting the scroll view's offered size removed an extra content measurement in the profile but did not change
main-thread CPU (SwiftUI's size cache already reused it), so neither was kept. A further gain needs a smaller or
progressively built first page, which interacts with the measured page's reading-position guarantees and is a
product decision.

## Retained Deck history (Mac source build 189)

Build 185's canonical-source reconciliation made each Deck card search a materialized copy of the workspace's
messages for its root and latest body. With retained history, those repeated scans occupied the reader also used
by thread pages. Build 189 keeps canonical-source reconciliation but groups only message identities and timestamps,
then reads the selected cards' bodies through the existing workspace/message and workspace/thread indexes. Channel
filters apply to those body reads as well. No schema, network contract, unread policy or transcript paging changes.

`DeckLoadingLatencyTests` uses 1,200 conversations with 48,000 cached messages. The actual Deck projection must finish
within 10 million SQLite instructions, independent of host scheduling. The regression exceeded that budget; the fixed
projection uses about 3.54 million instructions. A second test starts Deck inside the real serialized reader before
queuing a 20-message thread page and checks that the page is not starved, retaining all 40 history identities.
`ChannelConversationTests` covers canonical-source deduplication, ambiguous references, retired sources and scoped
body reads. These are synthetic local-store checks, not authenticated live or Pete-device latency guarantees.

```sh
swift test --package-path AmbulandoCore --scratch-path <owned-build-directory> -j 4 \
  --filter 'DeckLoadingLatencyTests|ChannelConversationTests'
```

The native performance harness also accepts `AMBULANDO_PERF_ONLY=loading`. It reports first/repeated Deck, plain-thread
and 61-message rich-thread query completion plus synchronous window drawing with normal, 1.5-second delayed and
offline fixture transports. `AMBULANDO_LOADING_RETAINED=1` adds 48,000 retained messages through the real store writer.
`AMBULANDO_LOADING_BUDGET_MS` sets an explicit investigation query-completion budget (default 150 ms); drawing is
reported separately. Run optimized Test builds without concurrent compilation when comparing wall time. A rich
message page still incurs the SwiftUI layout cost documented above; fixing reader starvation does not establish
instant rendering of arbitrary rich content. “First” here means the first measured screen selection after fixture
setup, not launch-to-first-paint. The instruction-budget test is the stable regression gate.

## Reopened Deck navigation stall (Mac source build 190: diagnostics only)

Pete's build 189 screenshot shows the selected channel's Inbox still at “Loading activity…” while the sidebar,
goals, pins and canvas are populated. The query optimization above is preserved. The restart-required failure has
**not** been reproduced or fixed on the build host. Build 190 adds bounded evidence and reusable regression checks;
it does not change query cancellation, subscriptions, store lifetime, loading policy or recovery behavior.

If this happens again, **before quitting**, open **Ambulando → Settings → Diagnostics → Export diagnostics** and share
the text with the screenshot and approximate time/channel-switch sequence. The export adds the latest 48 Mac Deck
lifecycle events: selection, rendered loading/loaded state, query start, read begin/finish/failure, accepted snapshot
and pause. Generations are process-local numbers; event ages use monotonic uptime. This section contains no record
identities, message text, names, URLs or credentials. It is in memory, survives navigation into Settings and is lost
on quit. Nothing uploads automatically. Existing connection diagnostics still include the configured Tower host.

A selection without a start, an unfinished read, a completed read without acceptance, and an accepted result without
a loaded render are distinct next probes. These are diagnostic predictions, not established causes. If the whole
app also stops responding, a macOS process sample is needed; lifecycle events are not thread stack samples.

The isolated Mac Test performance harness accepts `AMBULANDO_PERF_ONLY=navigation`. It drives the same model method
as sidebar selection through the real retained Deck view, drawing every intermediate selection. The bounded run
uses 30 A→B→A→C loops in each of normal, 1.5-second delayed and offline fixture transport modes (360 selections),
starts concurrent Refresh data every five loops, and verifies the final accepted snapshot's workspace/channel,
card scoping and a live store update on the same query object. `AMBULANDO_NAV_DELAY_MS` holds each real Deck load
before its store reads, ignoring cancellation, to overlap replaced generations (default 80 ms, Test only).
`AMBULANDO_NAV_ROUNDS=1` narrows the run to one loop per transport mode when validating diagnostics.

```sh
AMBULANDO_PERF_ONLY=navigation AMBULANDO_PERF_NOAX=1 \
  '<test-build>/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoMacPerformanceCheck
```

`AMBULANDO_NAV_DELAY_MS=10000` is the negative control: it must fail the four-second final-load deadline and verify
that the existing export contains the stalled lifecycle. This is an **injected seam**, not a reproduction of Pete's
failure. Waiting for an unscoped global load counter is insufficient: another retained card or a previous selection
can finish before the new `.task` starts. The harness waits for the visible query's accepted final context.

`DeckNavigationLoadingTests` separately holds an old workspace's actual Deck load across 30 A/B/A query replacements,
then checks final-channel data, accepted versioned live updates and subscription retirement. This tests the shared
iPhone/iPad core source too; native iPhone build/device delivery and real-account behavior remain unverified.
Android is unchanged. Build-host fixtures do not establish Pete's MacBook behavior or a live-server fix.

## Channel Deck reader starvation (Mac source build 193)

The build 191 report includes a blank thread, delayed agent tagging and unfinished local Deck reads despite
subsecond HTTP requests. The retained-history reproduction now exercises Home, a channel and a multi-channel scope.
The channel predicate made SQLite scan that channel for each card's root/latest body and repeatedly rebuild the
correlated ID list. Since the store reader is serialized, cached thread pages and mention directories waited too.

Build 193 drives those body reads from their candidate message IDs using `CROSS JOIN`, then looks up each body by
workspace/message identity. Channel and deletion filters, canonical sources, counts and ordering remain intact.
No migration or network scheduling change is involved. The same correction applies to shared iPhone source.

On the 1,200-conversation/48,000-message fixture, scoped SQL fell from 10.526 seconds / 519.68 million instructions
to about 10 ms / 877,000 instructions. The compiled store uses about 891,000 instructions; thread-page and real-agent
directory reads queued behind it complete in about 22–26 ms. Before the fix that combined regression exceeded its
one-second deadline and the Deck query hit the two-second safety interrupt. These are build-host fixture results,
not measurements on Pete's MacBook. They establish a symptom-catching local-reader defect, not that every observed
stall has the same cause. Resource-view-state paging and rich-text layout remain separate costs.

`DeckLoadingLatencyTests` now bounds scoped and unscoped query work and checks thread history plus an actual agent
row behind an in-flight scoped Deck read. The native `loading` harness includes `deck-channel` and checks native agent
picker selection during a scoped read, under normal, delayed and offline fixture transport. Use the retained fixture
option above. Mac delivery is validated source on GitHub `main`; it does not establish an installed update.

The optimized build 193 native retained-history run completed 36 selections across the three network modes and
selected the actual fixture agent in the native composer in each mode. Leave `AMBULANDO_PERF_NOAX` unset for this
picker check: it uses in-process accessibility discovery. The first one-second all-screen gate missed one rich
thread at 1.10 seconds; the final run passed an explicit 1.5-second all-screen budget. This broader budget does not
replace the stricter SQL-work and queued-reader regression gates or establish a rich-layout improvement.
The harness caps Home/channel Deck and plain-thread query budgets at one second even when the supplied all-screen
budget is higher; native picker readiness also keeps its one-second deadline.

## Chief of Staff Topics (Mac source build 226)

Opening Topics renders the index stored on this device, then updates it by `changed_at` delta in the background; see "Opening Topics from the local copy" in `chief-of-staff-tables.md`. Measured (debug builds, synthetic 961 topics / 3,184 evidence rows, `-AmbulandoMacThreadRegression -AmbulandoMacOntologyCheck`):

| | Build 225 | Build 226 |
| --- | --- | --- |
| Tree: data handed to view until opened (two runs) | 223-241 ms, 0.65-0.76 s main-thread stall | 37-39 ms, no stall |
| Open one branch | 354-445 ms | 218-239 ms |
| Tree lookups for all topics (core test) | 2.33 s | 0.005 s |
| Search "reason 42" (core test) | 43 ms | 14 ms |

Network (live NStack, one agent identity): a 200-row page is 0.37 s; build 225 made about 60 serial requests per open. Build 226: warm open 0 requests before anything is shown; update is capabilities, status, one query per table in parallel, status (about 6 requests, 4 of them concurrent); a cold first load is the 21 pages read 4 tables wide with topics shown first. Not measured: a cold first load against the live index from the Mac app (no Pete identity here).

## Mac Deck during sync (source build 286)

Home and channel Deck retain one projection of search, filters, dismissed rows and visible day groups per view.
A change to the items, filters, history mode, visible limit, local calendar or day replaces it. Day and time zone
notifications and app activation cover an open window and a Mac waking after midnight. The five-day activity
window still uses server time. Day headings use local time.

Member and profile batches refresh display names, avatars and channel labels from SQLite. The Mac snapshot
keeps only senders and working agents used by activity, assignees and agents in the visible In progress summary,
and labels of referenced channels. Access changes and mixed batches take the full read path. The briefing author
and DM avatars observe their own display values within the selected workspace boundary. The section strip retains
its native buttons on unchanged updates, refreshes their actions, and resets its scroll position on a new route.

Run the isolated Test bundle with these arguments on an otherwise idle host.

```sh
'<derived>/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture \
  -AmbulandoFixtureInbox -AmbulandoMacDeckSyncCheck
```

The check seeds 60 tasks across five days and issues 40 rounds of message, task, workspace agent and profile
writes while scrolling and navigating from Home to a channel and back. It requires the final changes in the
active window's accepted query. Compare the PERF deckSync line across builds with the same fixture and
accessibility settings. Draw samples measure synchronous layout and display. Navigation includes waiting for
the target query. Main-thread CPU and the independent main-actor probe include intervening SwiftUI work.

The fixture transport is offline during the writes so a complete channel refresh cannot prune the synthetic
rows. The simulated sync uses the normal SQLite writer and observation path. The comparison below uses the
same test code on 282 and the updated Deck on the 284 source base, before the separate 285 recording update.
Each value is the median of three runs on the shared build Mac with accessibility enabled, in milliseconds.

| Measurement | 282 | Updated Deck |
| --- | ---: | ---: |
| Main-thread CPU for the run | 2,647 | 1,973 |
| Home to channel | 323 | 275 |
| Channel to Home | 261 | 179 |
| Main-actor probe p99 | 94.9 | 83.3 |
| Synchronous scroll draw p95 | 3.7 | 3.5 |

Scroll draw timings overlapped. The largest consistent change was lower total main-thread CPU.

On the combined 286 Test build, the same continuous-sync check passed with 1,751 ms main-thread CPU and
263/151 ms channel/Home navigation. A separate cached-loading check with the default 150 ms investigation
budget still failed on both builds. Across the 18 Deck samples, 282 exceeded budget seven times and 286 four
times, with both medians near 138 ms. Thread loads also exceeded budget. The broader Chat check could not
locate the `thread.focus` accessibility container on either version, although its child controls were present.

## Mac Tasks list

Run the isolated Mac Test performance command above with `AMBULANDO_PERF_ONLY=tasks`
and accessibility enabled. The check compares the old per-row parent scan for
one header with one snapshot index build and 500 eligibility lookups. It also
times 20 cached selection updates and asserts a single grouping pass. These
timings measure data processing separately from SwiftUI rendering.

The window check seeds 500 local tasks while fixture transport is offline,
filters to 20 Blocked tasks, selects all matches, clears the filter and scrolls
during a store update. It verifies the edited title and retained selection,
queues an offline status change and checks the selection drops to 19. A child
then moves under another selected row, leaving 18 before the check clears them.
Scroll timings measure forced layout and display calls, excluding sleeps,
accessibility queries and time spent awaiting the next run loop.

The Tasks check also retains actions from the native row menu across a revision
change and a pending write. It verifies that stale selection and size actions
have no effect, current actions still work, and selecting all in a narrower
filter preserves hidden selections. Failed and conflicted writes remain visible
as feedback and keep the task ineligible without changing its displayed fields.

## Mac scrolling regression

Run the isolated optimized Test app with the same display settings and no other fixture session.
Use the executable inside the app bundle for `APP`. Keep the window visible during measurements.

```sh
for view in deck channeldeck thread; do
  SCROLL_LAB_VIEW="$view" SCROLL_LAB_ROWS=250 SCROLL_LAB_GESTURES=1 "$APP" \
    -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture \
    -AmbulandoFixtureInbox -AmbulandoMacPerformanceCheck -AmbulandoMacScrollLab || exit 1
done
```

The Deck checks exercise wheel movement, return, three expansions and restoration. The rich thread check sends
ten pairs of phased wheel gestures through AppKit. It checks travel in both directions,
zero query restarts and fewer than one page of message cell evaluations. It then checks delivery at the newest edge, adds a
reply while reading and checks that Newer replies reaches it. Run the capacity and message
edit checks as well for reopen restoration, history traversal and composer behavior.

For sustained scrolling replace `SCROLL_LAB_GESTURES=1` with
`SCROLL_LAB_SPEED=3200 SCROLL_LAB_SECONDS=7 SCROLL_LAB_SYNC=0`.
Set `SCROLL_LAB_EXPANDED=1` for Deck runs with four pages. Leave accessibility enabled for
gestures and expansion because the fixture presses controls by accessibility identifier.
For a separate unexpanded run without accessibility clients, use `AMBULANDO_PERF_NOAX=1`. Repeat with `SCROLL_LAB_SYNC=1` for concurrent
fixture writes to tasks, messages, agents and profiles. The switch controls extra local
writes only. Use `/usr/bin/time -l` before the executable for peak resident memory.
The display link moves the clip view at each callback, reversing at the ends. The report
drops 30 warm-up intervals. Compare p95, p99, worst callback gaps and main-thread CPU.
These intervals include run-loop scheduling and do not measure GPU presentation.
Use the separate `AMBULANDO_PERF_ONLY=loading` check for opening costs.

The Mac Deck measures up to 50 activity rows up front. Show more extends the visible prefix
in groups of 50. Additional rows remain lazy even after navigation restores a longer prefix.
Grouping by day happens before the split so a day heading appears only once.
The thread subscription changes pages on explicit navigation or send. A transient reading
anchor guides incoming data reads without changing the subscription. Keep the Edit action
scoped to its composer and stable across position changes. Each message still determines
its own available actions and supplies its current content when invoked.

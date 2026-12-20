# Mac Unified Deck

Unified Deck replaces the split between Mac Home and the legacy Mac Deck dashboard with one Deck experience at two levels — Workspace and Channel (or Scope) — paired with a two-line unified header.

## Navigation and header

- **Line 1 (location & actions):** sidebar toggle (`sidebar.toggle`), permanent workspace-avatar Home shortcut (`section.home`, using the configured `avatar_url` via local cache with initials fallback), unmistakable breadcrumb (`Home › <Workspace>` or `<Scope/Workspace> › #channel`), verified DM participant avatars (never guessed members on regular channels), refresh (`header.refresh`), and channel actions (`header.channelMenu`).
- **Line 2 (tabs):** AppKit-backed underlined text tabs (`Deck`, `Chat`, `Tasks`, `Docs`, `Files`, plus optional `Context` when enabled) preserving mouse hit testing, horizontal scrolling, and route-scoped scroll offset retention (`MacNavigationStrip`).
- Clicking the workspace avatar jumps to the Workspace Deck from any channel or tab, clearing any active view lock and focused thread.
- Opening a record and going back (`⌘[`, trackpad Back, or Back button) restores the prior Deck location, filter selection, search query, and scroll anchor (`AppModel.deckMemories`).

## Workspace Deck vs Channel Deck

Both share `MacUnifiedDeckView`, `DeckInboxLoader`, and `DeckActivity` (`SyncEngine → SQLite → LiveQuery → SwiftUI`) with zero backend changes:

- **Workspace Deck (`context == .home`):** greeting and date, one prominent raised **Daily briefing** card (author identity, generation time, discreet `Only you` privacy indicator, Perth calendar history, refresh, collapse, and unchanged fail-closed ACL / offline cache / workspace isolation), chronological **Latest updates** (`All` / `Unread` / `Mine`, type & timeframe popover, search, flat hairline rows, hover/keyboard/VoiceOver `Done` / `Pin` / `Mark unread`, quiet empty state), and supporting column (**Goals** with focus ordering, progress dots, readable counts and overdue highlight; **Pinned**; **In progress**).
- **Channel / Scope Deck (`context != .home`):** omits greeting, personal briefing, and workspace goals; shows inline channel search, type/timeframe filter popover, `All` / `Unread` / `Mine`, `+ New thread`, channel-scoped activity rows, **Pinned here**, and channel-scoped **In progress**.

## Mark all as read

On Mac, open the ellipsis menu beside the activity controls and choose **Mark all as read**. On Home this covers the current workspace. On a channel Deck it covers only that channel, including when **Unread** is selected. Search, type, time and page filters do not narrow the action.

The menu captures the current viewer’s synced read positions for chats, tasks, documents and files, including records whose cards have never loaded. It excludes private Inbox channels. Each queued write uses the captured activity version so a newer update stays unread. A record without a synced read position must sync before the action can cover it. Read changes leave task status, dismissals and notification settings alone.

Confirmed changes update SQLite and the observed Deck and sidebar. The menu reports unconfirmed writes and requests an Inbox refresh. After reconnecting, retry the action if unread items remain.

## Strictly `in_progress` work summary and scoped Kanban

`DeckActivity.inProgressTasks(_:context:limit:)` counts **strictly `state == "in_progress"`** tasks only (excluding `ready`, `review`, `today`, `done`, `backlog`, and `archived`), independently of the 5-day activity filter. It orders by most recent meaningful activity (task update, comment, or live linked agent activity), caps visible rows at **5**, displays the total count in the heading, and distinguishes live agent work from plain status. **View all →** (`AppModel.openTasksBoard(in:)`) opens `TasksView` in Kanban board mode scoped to the matching workspace, scope, or channel.

## Themes and responsive layout

Light (`#FAFAFB` page, `#F2F2F5` briefing, `#E6E6EA` divider) and dark (`#0E0E10` page, `#1D1D20` briefing, `#242427` divider) surfaces are defined in `Ambulando/Theme/AmbulandoTheme.swift` and verified against WCAG AA in `scripts/tests/visual-foundations-contrast.py`. Desktop widths (`>= 860 pt`) use a ~68/32 two-column layout; narrow windows stack into a single column with a compact summary strip.

## Validation paths

- Core projection, strict `in_progress` 5-task cap, `All`/`Unread`/`Mine`, avatar parsing, and SQLite instruction budget (< 10M instructions on 48,000 retained messages):
  ```sh
  swift test --package-path AmbulandoCore --scratch-path build/core -j 4 \
    --filter 'DeckActivityTests|DeckLoadingLatencyTests|DeckNavigationLoadingTests'
  ```
- WCAG contrast & standalone AppKit tab strip geometry:
  ```sh
  python3 -I scripts/tests/visual-foundations-contrast.py
  swiftc -parse-as-library AmbulandoMac/MacNavigationStrip.swift scripts/tests/mac-navigation-layout.swift -o build/mac-navigation-layout && build/mac-navigation-layout
  ```
- Real-window isolated Mac Test checks (`AmbulandoMacTest`):
  - `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoFixtureInbox -AmbulandoMacUnifiedDeckCheck`
  - `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoMacNavigationStripCheck`
  - `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoMacBriefingCheck`
  - `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoMacGoalsHomeCheck`
  - `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoFixtureInbox -AmbulandoMacDeckInboxCheck`
  - `AMBULANDO_PERF_ONLY=loading AMBULANDO_LOADING_RETAINED=1 ... -AmbulandoMacPerformanceCheck`
  - `AMBULANDO_PERF_ONLY=navigation AMBULANDO_PERF_NOAX=1 ... -AmbulandoMacPerformanceCheck`

## Mac channel toolbars (build 336)

Channel Deck, Chat, Tasks, Artefacts and Files use `MacChannelToolbar` in
`AmbTable.swift`. Each view supplies its local search binding, menu and
segment controls, and trailing action. The layout measures the controls at
the current text size and moves secondary controls below the first row as
the pane narrows. Workspace Home keeps its separate Latest updates header.

Tasks shares its search between List and Board. Sort and Group apply to
List. Board keeps its status columns and selection commands. Select visible
uses the filtered board rows. New artefact opens Document, Whiteboard and
HTML choices. Upload file opens the existing upload sheet.

Run the isolated [Mac Test app](test-apps.md) with
`-AmbulandoMacThreadRegression -AmbulandoFixtureInbox -AmbulandoMacChannelToolbarCheck`
to check wide and narrow layouts, control bounds, layout switching and
creation sheets. Run `-AmbulandoMacConversationInboxCheck` and
`-AmbulandoMacUnifiedDeckCheck` separately with the fixture regression
harness for Chat and Deck interactions.

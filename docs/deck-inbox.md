# Deck Inbox: five days, personal Done, Home parity

Deck's Inbox and Home's Latest updates show what is happening in the selected scope (Home: the workspace) over the **latest five days**
(`DeckActivity.windowDays`). The boundary is inclusive: a record exactly five days old is shown, and a timestamp that cannot be read
is kept. Cards sort by activity time (newest first), then id. No "Needs you / In progress" categories.

`DeckActivity.inbox(_:context:windowed:)` is the one projection. `windowed: false` is the full history that Deck's **Activity**
toggle shows (older records, no dismissal, no Done / Mark unread). Source labels (`DeckActivity.sourceLabel`) read
`Thread · #channel`, `Channel post · #channel`, `Task · <State> · #channel`, `Document · #channel`, `File · #channel`; a channel that
cannot be named reads `Unavailable channel`. `DeckActivity.updateLine` is the one-line update (a chat's latest words, a task's
"2 recent comments" / "Task updated", a document or file's reason and summary).

## Done, Undo, Dismissed, Mark unread

Tower stores these personal preferences under `pg_resource_inbox_state`. Dismissal alone leaves badges unchanged.
Channel Deck chat Done also advances the viewer's read position, which updates their unread counts.

- **Feature detection.** A view state row carries `inbox_version`. Without it (an older Tower) no Done or Mark unread control is
  offered, and the store refuses to change such a row locally. Files have no typed view state; under release 2 they use the file partition with the file's `row_version` as the token (`app-data.md`).
- **Done** (typed workspaces; an activated App Data workspace uses the app-owned generic command described in `app-data.md` instead) sends `PUT …/resource-view-states/:type/:id/inbox` with `expected_inbox_version` and `dismissed_activity_version` = the
  activity version the card showed. For a Channel Deck chat, single Done on Mac and iPhone and bulk Done on Mac include
  `unread: false` and `viewed_activity_version` at that same version. Generic workspaces apply both changes in one row write.
  The chat remains visible until confirmed. Newer replies stay unread and Undo restores visibility without lowering the cursor.
  Home, scope and other personal dismissals leave the cursor alone. **Undo** (a few seconds after Done) sends an explicit
  `dismissed_activity_version: null`. **Mark unread** sends `unread: true` alone (Tower clears the dismissal in the same step). Reading
  the card again is the existing monotonic viewed write; Tower clears the override on it.
- **Hidden rule.** A card is dismissed iff Tower says `inbox_dismissed` and `activity_version <= inbox_dismissed_activity_version`
  (`ViewStateRecord.isInboxDismissed`), so any new activity resurfaces it, even before Tower says so. Dismissed cards stay in a
  **Dismissed** section (same five days) where Mark unread restores them.
- **Undo notice.** The offer lasts a few seconds after Done, and only while the card is still dismissed: when the card leaves the
  dismissed set (Mark unread, a restore from any device, or newer activity resurfacing it) the notice retires at once
  (`retiresStaleUndo`, Home and Deck). The Mac check asserts it.
- **Optimistic changes and conflicts.** For single actions other than Channel Deck chat Done, `applyInboxLocally` shows the change at once and bumps the local `inbox_version` by one (row marked
  `inbox_local`). Tower's inbox state replaces ours only with a newer version; a write's own reply or an `inbox_version_conflict`
  state replaces an equal version (`authoritative`). A conflict is adopted, never blind-retried; any other refusal reverts the
  optimistic change and drops the write (`WriteKind.inboxState`). Offline/retryable failures stay queued.
- **Store.** Schema 13 adds `inbox_*` columns to `view_states` (idempotent migration).

`SampleWorkTower` emulates the contract (`seedViewState(…, inbox: true)`, `bumpActivity`); `-AmbulandoFixtureInbox` seeds the Mac
fixture with it. Tests: `InboxStateTests`, `DeckActivityTests` (window, scope isolation, dismissal, labels). The Mac check
`-AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoFixtureInbox -AmbulandoMacDeckInboxCheck` drives the cards'
VoiceOver actions ("Done with this update", "Mark unread") and reads Tower's rows back, then snapshots the Inbox in light and dark at normal and 130% text. The fixture reports
Tower's clock as the sample records' time (`FixtureTower.sampleServerTime`) so the five-day window includes them.

The live Tower must be rebuilt/restarted with commit `0cafad3` of wingman-tower before persistence can be shown live.

**Two Mac checks, two routes.** The command above runs the typed sample route (its pass line says "typed sample route only"; it asserts the typed
inbox PUT was used and no `/api/v5/` request was made). Adding `-AmbulandoFixtureAppData -AmbulandoAppDataOrigin https://fixture.ambulando.invalid` activates
release 2 of the manifest on the fixture (`SampleAppDataTower`, in-process v5 routes with capabilities negotiation, row-version CAS, receipts and the
unique natural key) and the same real-app check then drives Done, Undo, Done, Mark unread and an actual read through the generic route: it reads the stored
row back after each step, requires exactly five CAS writes (one insert, four updates, `inbox_version` 1 to 5), the profile header on every row request, and
zero typed `PUT …/resource-view-states` calls (`PASS DECK_INBOX_GENERIC`). Both are fixture runs: no live Tower, no signer, files held.

**Release note: Mac 177 token drift after a read (fixed in 178).** On a workspace that stores the inbox in App Data (release 2), a read that ended a "marked unread" marker
moved the stored inbox token (for example 4 to 5), but the read's acknowledgement kept the card's old local token. Until the next inbox sync the card still carried 4, so the
very next Done or Mark unread was sent with a stale token, judged a conflict and only adopted the stored state: the first click after such a read did nothing and a second
click worked. This affects threads, tasks, documents and files alike (one shared path). In 178 the acknowledgement of a committed read carries the stored inbox state
(token, dismissal, marker) as authoritative, the expected-token concurrency guard is unchanged, and tests cover thread/task and file sequences (unread, read, next command written; an
older token still conflicts and writes nothing).


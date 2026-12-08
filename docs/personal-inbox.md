# Personal Inbox (Mac)

Inbox lets you capture a thought without deciding where it belongs. It sits in the sidebar between Home and
Goals. The Chief of Staff (CoS) prepares numbered next steps. Tapping one signs and sends that exact
instruction as you. The shared contract is Android `docs/personal-inbox-contract.md`; its golden fixture is
copied byte-identical to `AmbulandoCore/Tests/AmbulandoCoreTests/Fixtures/PersonalInbox/contract-fixtures-v1.json`.

The Deck card previously titled Inbox is now Activity (Channel activity in a channel, All activity in history).
Its unread and dismissal behaviour is unchanged.

## Experience

- **Capture.** + (⌘N) opens a text sheet with only Cancel and Capture. The sheet closes after the capture and its
  outbox entry commit to the workspace's SQLite partition. If saving fails, the text stays. Sending continues in
  the background.
- **Active stack.** Awaiting, preparing, ready, sending and error cards appear together. They are ordered by
  original capture time, then ID. Preparation never reorders them, and there is no age cutoff.
- **Options.** Option 1 is the recommendation. Inspect shows the exact outgoing text, destination and routing
  mentions. A tap signs and sends immediately, with no second confirmation. Unsupported payload versions or
  action kinds are shown and cannot be tapped.
- **Chat.** The chat icon starts a new thread in your canonical CoS DM and processes the capture. Once the handoff
  is confirmed, the thread opens, but only while the same Inbox and workspace are still on screen.
- **Processed.** Processed and archived captures keep their source, selection, exact sent text and destination
  link. They are read only while the Processed tab is open.
- **Setup states.**
  - There is one Chief of Staff per user per workspace, assigned once in Settings. Inbox derives it from that cached
    assignment (so it shows offline and after relaunch), provisions or reconciles its binding to it, and never asks to
    assign again or offers an agent picker. An unknown assignment leaves the binding untouched.
  - No CoS assigned in the workspace: captures are kept, with a link to Settings.
  - An assigned CoS without an Inbox enrolment: "not connected to this Inbox", with Connect (a connection problem, never another assignment). Connect opens the
    existing agent setup, preset to the Inbox channel and the CoS.
  - Cloud: activation is managed by the host operator.
  - Typed (existing) workspace: captures are kept on this device and the Inbox says what its installation lacks; the workspace
    manager's one-time review makes it live. See [Personal Inbox on a typed workspace](typed-personal-inbox.md).

## Data and authority

- **Containment.** The shared Inbox scope holds one private child channel per member, created through
  `app-member-private-child.v1` with `inherit_permissions = []`. The member owns the channel. The assigned CoS has
  read/write without manage. Records use the generic app tables `inbox_bindings`, `capture_items`,
  `capture_preparations`, `capture_proposals`, `proposal_options`, `capture_selections` and `capture_handoffs`.
- **Local reads.** Reads use `PersonalInboxKeys` only: the viewer's canonical binding and channel IDs. A readable
  foreign binding or capture never becomes this Inbox.
- **Ownership check.** `CorePersonalInboxEngine.requireOwnInbox` runs before a binding is adopted, provisioned,
  reassigned or used for a signed selection. It proves the following from server-stamped data:
  - the channel's owner and parent, and an empty inheritance list;
  - the binding's creator;
  - the channel's direct grants: only the owner, plus the current CoS as a contributor.

  Failure keeps queued captures on the device.
- **Proposal trust.** A proposal is shown and selected only if its creator, assignment revision, generation,
  source revision and canonical digest match the current binding. The creator is checked against the server
  authority directory saved by the latest catch-up.
- **Selection.** Before signing, the live binding, capture, source message, proposal and selected option are read
  again. One transaction then writes the selection with the exact signed bytes, the destination
  thread/message/signature/mentions, a confirmed handoff, and the capture's Processed CAS. Only an exact 404 means
  the canonical CoS DM is absent. Without a proposal, only the direct CoS chat handoff and archive are accepted.
- **Durable intents.** Transaction bytes and `client_mutation_id` are frozen in `CoreApplicationMutations`. A lost
  response is retried with the same bytes, never with new IDs.
- **Schema profiles.** The bundled artifact `ambulando-core-v1.json` (SHA-256 `db488208…`) declares installation
  profiles: v1 `27e26450…` for a fresh install and v2 `fedf80bf…` over the released 60-table `3c4629a1…`.
  `CoreApplicationSchema.resolve` picks the profile for the exact installed state. That profile then drives the
  owner review (exact base check), attachment evidence, runtime creation and every App Data header. Unknown states
  fail closed (Android `docs/app-schema-installation-profiles.md`).

## Sync lifecycle

`PersonalInboxSender` (one per workspace runtime) runs a keyed `personal-inbox` job on the workspace `SyncEngine`.
It owns no loop or timer. These triggers kick it:

- each completed `CoreApplicationRuntime.catchUp`: activation, the 20 s core poll and background refresh. The
  catch-up proves the backend is reachable, so this kick bypasses the key's backoff; refused items are not retried
  automatically;
- opened writes, `kickOutbox` (network return, foreground, unlock) and background refresh;
- user actions, which run the same key at user priority and receive the report.

A pass returns without network work when the outbox is empty and the Inbox has already been read on this runtime.
After that, the core journal keeps the rows current, including when the Inbox screen is not visible. Failures are
recorded on the `personal-inbox` key and shown on the Inbox screen. They never fail catch-up or pause the
workspace's writes.

## Validation

```sh
swift test --package-path AmbulandoCore --filter 'PersonalInbox|CoreApplicationProfile|FreshCoreBoundary|FreshCoreAgentProof'
```

`CorePersonalInboxEngineTests` drives the real `CoreApplicationRuntime.catchUp` through
`WorkspaceSync.refreshCoreApplication` against an in-process synthetic generic backend. The backend serves
installation, capabilities, manifest, `/sync`, enforced manifest enums and grants. The tests cover:

- online first use;
- an offline capture kept through close/reopen;
- a poll-only drain after the network returns, with the original operation ID;
- a CoS proposal arriving offscreen through the journal;
- a fenced duplicate tap;
- a lost selection response replayed to Processed with one destination;
- closed writes and a locked identity;
- failure isolation;
- foreign-owned, misparented, inheriting or over-granted channels.

`PersonalInboxLoadBudgetTests` measures card reads (200 active and 1,000 processed). `-AmbulandoMacPersonalInboxCheck`
checks sidebar order, the immediate local open, that a typed workspace keeps captures and is not refused, and the Channel
activity title in the isolated Test fixture. `-AmbulandoMacTypedInboxCheck` (with `-AmbulandoFixtureAppData`) drives the
typed-workspace notice, review and approval; see the typed document.

Not covered here: the full capture-to-proposal flow against a deployed NStack or Autopilot host, and iPhone. The
iPhone shares this source but has not been built or tested for Inbox.

## Quick Capture `@` tagging (Mac 218)

The Capture sheet tags workspace content exactly as the chat composer does: `@` opens the same list (`MentionPicker`), fed by the
same search (`MentionSearchState`, extracted from the chat composer and used by both) over this workspace's authorized local store,
for every kind chat offers (people, agents, docs, tasks, threads, channels, scopes, files). Picks insert as chat inserts them,
show as pills, and Backspace removes a whole name. A typed canonical token (`@[Label](mention:type:id)`) works as in chat; a bare
`@Name` is plain text and never a reference.

- **Saved form.** The local capture body and the durable outbox payload (`raw_text`) hold the canonical tokens; the payload also
  carries a `references` list (`type`, `id`, `label`) derived from them. The human-signed message body is that same text, so the
  signature covers the references. The cards show readable `@Name` text.
- **Authority contract.** Visible Markdown is never routing authority. The structured `mentions` list sent with a capture is only
  the bound Chief of Staff (the default dispatch). Anything the user tagged, including other agents, is context in the signed
  body: tagging an agent does not run it, and the sheet says so by name. Letting a tagged agent act would be a separate, explicit
  decision (an authority review), not a side effect of tagging. A Chief of Staff tagged by hand is not tagged twice.
- **Local first.** Suggestions read local rows first; the file and goal refresh is the chat's targeted refresh and never blocks
  typing or saving. A failed save keeps the text and tags in the open sheet; offline saves queue exactly as before. Suggestions
  and Capture are disabled once the selected workspace boundary is no longer this Inbox's, so no tag crosses workspaces.
- **Checks.** `AmbulandoCoreTests/InboxCaptureMentionTests` (token, routing, payload contract) and
  `-AmbulandoMacInboxCaptureMentionCheck` (real window: `@` opens the picker, person and record picks, saved tokens and references,
  readable card, Cancel saves nothing). Android and iPhone/web parity are tracked on the originating task.

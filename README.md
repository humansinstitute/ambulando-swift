# Agents on this Mac (Mac source build 236)

Agents is always in the Mac section strip. **On this Mac** lists every agent configured on this computer with its base folder (e.g. `~/.ambulando/socrates`), key, status and enrolments; the purple + creates a new agent with its own signing key and folder, then opens its setup (enrol, folders, internet, model access, first task). Each agent is a real separate identity inside the helper, not one shared row; this device has a persisted device ID. Nothing publishes agent-to-device mapping to the workspace yet (decision pending, see [docs/mac-local-agent.md](docs/mac-local-agent.md)). Source delivery is separate from installation and live acceptance on a MacBook.

# Mac local agent setup (Mac source build 235)

Settings > Local agent registers the bundled Pi Durable helper, shows its connection and errors, enrols the selected workspace (owner adds the agent key as a member), grants folders and direct internet (Off/24h/7d/Always, revocable), takes your own OpenRouter key or an installed Claude Code/Codex CLI, and runs a first folder task for real; with nothing configured it reports exactly what is missing. Ambulando managed access is a labelled development preview: real signed payer grant and relay accounting against test credit, no checkout or automatic funding. See [docs/mac-local-agent.md](docs/mac-local-agent.md). Pete pulls GitHub main and builds locally with `scripts/mac-install.sh`; source delivery does not establish MacBook installation, Login Items approval or live inference.

# Modal forms (Mac source build 231)

Small Mac sheets share one form style: sized to their content with 24pt insets, a clear title, each field's label above a padded field that rings in the accent when focused, errors under the fields, and Cancel (Escape) beside one filled primary action (Return). Rename thread no longer shows a blank band, an inline label beside an edge-to-edge field or ghost buttons. The iPhone and iPad keep their native sheets. See [docs/modal-forms.md](docs/modal-forms.md). Pete pulls GitHub main and builds locally; source delivery does not establish MacBook installation. Android ships the same style in 0.9.134; web and iPhone visual parity are tracked on the task.

# Personal Inbox (Mac source build 210)

Inbox sits between Home and Goals. Its + captures a thought into your private Inbox channel; the capture is saved locally first and sent through the workspace's existing sync lifecycle, including after an outage. Chief of Staff proposals appear as numbered options; a tap signs and sends the exact prepared instruction as you, and the chat icon starts a new thread in your CoS DM. The Deck activity card is renamed Activity / Channel activity, with unchanged unread behaviour. The schema artifact gains installation profiles so released 60-table workspaces upgrade to v2. See [docs/personal-inbox.md](docs/personal-inbox.md). Pete pulls GitHub main and builds locally; source delivery does not establish MacBook installation or live host activation. Android ships separately; web and iPhone are pending.

# Simpler Mac Home briefing (Mac source build 207)

Home shows the saved one or two briefing paragraphs above Goals, with Latest Updates at the top of the right sidebar. Narrow windows show briefing, Goals, then updates. Briefing history, refresh, missing-day and explicit cached/error states remain available; source metadata stays in the private journal. Goal cards are unchanged. Pete pulls GitHub main and builds locally; source delivery does not establish MacBook installation. Android, web and iPhone are unchanged.

# Solo assigned-agent Deck (Mac source build 192)

Solo opens the existing assigned agent’s channel in Deck using exact participants and cached navigation. No replacement conversation is created. Topics retains its Message action. iPhone/web parity and installed MacBook verification remain pending.

# App Data opt-out after generic (Mac source build 160)

Turning the per-device App Data switch off for a Tower whose `resource_view_state` family was ever generic now holds that family (queue kept, no typed write, no v5 write) instead of silently sending typed writes to a stale table. The memory survives relaunch; a never-opted-in Tower such as Home still sends no v5 request and stays typed. See [App Data](docs/app-data.md). Mac source delivery is separate from MacBook installation and live acceptance.

# Approved topic organisation (Mac source build 156)

Expandable product/subject homes, folded small changes, separate lasting aims and review, contextual search, independent kind/platform filters and evidence-backed classification are available in the shared topic screen. Meaningful recency stays unknown until supplied by the engine. Correction saves retain unknown additive fields. See [Chief of Staff](docs/chief-of-staff.md#approved-organisation-rules-mac-source-build-156). Mac source delivery is separate from MacBook installation and live index acceptance; iPhone parity remains unvalidated.

# Workspace Goals and instant local mentions (Mac source build 155)

Workspace Goals keeps readable goals visible when another channel fails, with an explicit partial warning and a
separate encrypted read-only snapshot for relaunch/offline use. Home remains personal. Chat publishes cached
matches before File/Goals enrichment; bare `@` includes cached agents as well as people. File discovery still reads
every page, and late cancelled or revoked responses cannot restore removed files. See [workspace links](docs/workspace-links.md).
Pushed source is separate from installation and live testing on Pete’s MacBook. Physical iPhone delivery remains a
nightly parity gap; shared-source compile checks do not establish device delivery.

# Personal tasks

[Reminders is retired](docs/reminders.md) on Mac and iPhone. Previously saved tasks remain in the existing Note to Self conversation. Use Get it done to create a task from a message.

# Ambulando for iPhone and Mac (native)

A native SwiftUI client for Ambulando (Wingman Flight Deck) workspaces. It is a separate renderer, not
a WebView: screens draw from an on-device SQLite store, and one sync engine is the only owner of
network work against the existing Tower HTTPS + NIP-98 API. The web client lives in `../sol`.

- Architecture, inventory and budgets: [docs/architecture.md](docs/architecture.md)
- [Rich message sizing and table regression](docs/rich-message-layout.md)
- [Required chat avatar profile-card behavior](docs/chat-avatar-profiles.md)
- Feature parity with the web app (native / web / deferred / unsupported): [docs/parity-matrix.md](docs/parity-matrix.md)
- Work packages and commands: [docs/work-packages.md](docs/work-packages.md)
- **iPad layout and layout checks**: [docs/ipad.md](docs/ipad.md)
- **Mac app** (same core, desktop window, install on another Mac): [docs/mac.md](docs/mac.md)
- **iPhone TestFlight distribution**: [docs/testflight.md](docs/testflight.md)

## Goal discussions (Mac source build 145)

Discuss a goal in its default channel, pin key original Docs/Files, and keep discussion-created outputs associated
with the goal. Uncertain thread starts retain a durable recovery receipt instead of repeating creation. See
[behavior, contracts, access and validation limits](docs/goal-discussions.md). Mac installation, live agent context and
iPhone/web parity require their separate delivery checks.

## iPhone/iPad thread artefacts (source build 117)

Header-only artefact browsing/switching/removal and Discuss context reuse the Mac
workspace state and existing editors. Shared membership uses existing thread CAS;
Send saves first and freezes exact revision metadata in the durable outbox.
[Behavior, focused checks and remaining gaps](docs/phone-thread-artefacts.md).
Whole-thread reopen pin/viewport restoration and full iPhone build/UI/device
acceptance remain unresolved. Mac source build stays 138.

## Chat conversation inbox (Mac source build 131)

Chat adds a compact conversation inbox, combined All/Unread/Mine filters and local
SQLite search across titles and replies, including quoted phrases and title/body
fields. Inbox results open the existing reader inline at the matching message;
Deck and explicit links retain their focused presentation. Saved navigation choices
are preserved. See [behavior, coverage and validation limits](docs/chat-inbox.md).
Source delivery is separate from installation and live-account acceptance.

## Compact Mac navigation (source build 123)

The Mac section strip shows small icons beside their names on one line, with
content-sized buttons and a shorter row. Narrow windows retain horizontal scrolling;
selection, destinations and accessibility labels stay available. See
[navigation layout and platform gaps](docs/navigation-strip.md#compact-inline-mac-navigation-source-build-123).
Source/build validation is separate from installation on Pete's MacBook.

## Voice recording (Mac source 115, iPhone/iPad source 116)

The composer microphone button offers a real input-level meter, microphone choice
and a recorded-input label. Stop to play, cancel or attach the clip, then use the
existing Send flow. See [recording behavior and limits](docs/voice-recording.md).
iPhone/iPad source adds the same controls using AVAudioSession routing and a single
AVAudioRecorder; see [iPhone behavior and validation limits](docs/iphone-voice-recording.md).
Native transcription remains unavailable. iPhone full-build/UI/device acceptance is
open; pushed source is separate from installation, TestFlight and physical testing.

## Optional Chat navigation (Mac source build 114, iPhone/iPad source build 115)

Settings → Sections → **Show Chat** starts off. Turn it on to restore Chat
in the iPhone strip, iPad sidebar, or Mac strip and Go menu. Hiding the button keeps conversations, drafts,
Deck and explicit thread links available. See [Mac behavior and checks](docs/mac.md#optional-chat-navigation-mac-source-build-114).
iPhone/iPad full build and UI acceptance remain blocked by unavailable Xcode destinations.
Source validation and MacBook installation are separate acceptance steps.

## Scrolling workspace navigation (Mac source build 113, iPhone source build 114)

A leftmost Home globe scrolls with the full section strip and opens workspace-wide
Deck. Phone controls show roughly four and a half at once; wider windows retain
comfortable control widths. Actual navigation resets the strip left, while live
updates retain position. See [navigation strip](docs/navigation-strip.md).
Mac native-container interaction checks pass; iPhone full build/UI validation
is blocked by the host Xcode component. Source delivery remains separate
from installation and physical-device acceptance.

## Reviewed artefact and app fixes (Mac build 112, iPhone/iPad source build 113)

Artefacts retain standards-mode HTML, report locked and filtered-empty states, refresh on unlock, and keep
HTML recovery drafts within their workspace boundary with explicit review of older drafts. Saved originals
retain Download/Share/Save As. Mac Deck includes Workspace and File apps; hidden launcher lists stop refreshing.
Channel revocation cleans unshared cache bytes while preserving drafts, pending work and shared assets.
Search adds artefact labels/type/channel filters; Tasks Escape and shared Deck touch targets are corrected.
See [review disposition and validation](docs/native-review-fixes.md) for remaining offline, host and workflow work.
Source delivery does not establish installation or live testing on Pete's MacBook.

## Profile names in boards and canvas (Mac 111, iPhone/iPad 112)

Board discussions use available local profile names and update when cached names
arrive or change. Canvas miniature authors resolve complete public identities;
ordinary author labels and custom member names remain unchanged. Public-key
details, saved comments and board history keep their original identities. Source
and embedded-editor validation are separate from installed-app acceptance.

## Common cartridge runtime (Mac build 108, iPhone/iPad build 109)

Workspace Apps discovers authenticated v3 napplets from NStack. Named personal/team
collections support paginated record reads and revision-checked writes. Code updates
within approved access load automatically; expanded access, audience/data controls,
confirmed keep/delete removal and explicit source-preserving JSON import use the
shared iPhone/Mac host. Existing File trackers keep their original data/history.
Personal signer/DM capabilities remain unsupported. See [runtime contract and limits](docs/napplet-runtime.md).
Local builds and synthetic checks do not establish backend activation or device installation.

## Generic File apps (Mac build 107, iPhone/iPad build 108)

Apps can install an existing v2 HTML File, using its verified title/icon and explicit capability bindings. Unknown app IDs and binding names use the same runtime. Personal File pins supply installations; uninstall keeps Files and history. Check for update opens the latest verified code on the same File, with approval for changed code or access. See [generic File apps](docs/generic-napplets.md). Source, local builds and synthetic checks are separate from physical-device installation and real-account acceptance.

## Workspace Report (Mac build 106, iPhone/iPad build 107)

Workspace Report is available in Apps and Toolbox. It reuses or explicitly sets up a private HTML code File and opens a separate read-only host for authorized activity and current inventory totals. The shared dashboard offers 7/30/90-day and all-time ranges, top channels, coverage and server freshness. Device-local approval is remembered for the exact code and workspace capability. See [Workspace Report](docs/workspace-report.md). Source delivery and local fixture checks are separate from backend activation and installation on Pete's devices.

## Daily Metrics app update (Mac build 105, iPhone/iPad build 106)

Daily Metrics has larger Yes/No controls, clearer date navigation and a persistent explicit Save area. Existing original trackers offer **Update app** in the native host: confirm the code replacement, then approve the changed code once. This keeps the same tracker Files, answers and history. Customized or unrecognized source is left alone. Pending saves block updates and unsaved work requires confirmation. The shared template and schema remain aligned across hosts; see [File napplets](docs/file-napplets.md). Source delivery and local synthetic checks remain separate from installation or real-account acceptance on Pete's devices.

## Daily Metrics in Apps (Mac build 103, iPhone/iPad build 104)

Daily Metrics is visible in Apps and Toolbox before setup. Opening adopts an existing private tracker, offers a chooser for multiple trackers, or explicitly sets up an empty tracker in the signed-in person's self-DM. Its saved HTML runs inside an isolated native host, with a narrow read/save bridge to its separate NStack JSON File. Metrics and daily entries use immutable File versions and guarded saves; ordinary HTML remains bridge-free. See [File napplets](docs/file-napplets.md). Source builds and synthetic validation are separate from device installation and live-account acceptance.

## Channel artefacts (Mac build 100, iPhone/iPad build 102)

The channel Artefacts section combines documents, whiteboards and HTML with type filters,
creation and direct saved-File opening. Whiteboards reuse the bundled Excalidraw editor;
HTML runs in a sandbox with verified private images, source revision history and recovery drafts.
File pins use the existing private version-checked pin pipeline. See [channel artefacts](docs/channel-artefacts.md).
Source/build versions do not establish installation or acceptance on Pete’s devices.

## Native chat rendering restored (Mac build 88)

Chat uses native SwiftUI blocks again on Mac, iPhone and iPad. Tables, code, stored images,
links and mentions retain their native controls; plain text and rich prose use the native body font.
Continuous selection across rich blocks is removed. This removes the per-message selection WebView
path after reported scrolling stalls and delayed opening; it does not establish their measured cause
or prove resolution on Pete's MacBook. See [rendering and selection limits](docs/chat-selection.md).

## Document actions (iPhone/iPad build 93, Mac build 88)

The document reader offers Markdown/PDF export, Copy reference, shared Versioning, Archive and confirmed Delete alongside Move.
Historical versions can be previewed, compared, copied and restored as a draft; explicitly Save to publish after review.
Existing editing, recovery and comments remain available. See [document actions and export limits](docs/document-actions.md).
Pushed source and local validation do not establish installation or acceptance on a physical device.

## Mac resize responsiveness (Mac build 84)

The workspace footer, stacked workspace options and Inbox options now use stable buttons and native menus.
Their menus are created only when opened, avoiding SwiftUI popup/accessibility graph rebuilding
while the sidebar resizes or channels change. This addresses the popup path seen in the recurring
build 80 hang; the report does not identify one control as the definitive cause.
See [responsiveness checks and limits](docs/mac-hang-diagnostics.md). Source/package delivery is
separate from installation and real-account acceptance on Pete's MacBook.

## Branch history (iPhone/iPad build 88, Mac build 82)

Branches now load Tower's effective transcript, including inherited context through the selected message,
then their own replies. The local store keeps conversation membership separate from original message ownership,
so refreshing a parent does not erase inherited history. Inherited rows are read-only in the branch;
branching from one uses the currently open conversation. Earlier/newer navigation reads 50 message bodies
at a time and can reach history older than the previous 500-message limit. See [branch history](docs/branch-history.md).
Pushed source and signed packages remain separate from installation and real-account acceptance.

## Channel selection identity (Mac build 80)

Deck now keys its Inbox query and retained context by the workspace and `WorkContext` values.
Previously it used JSON text: encoding an unchanged scope/channel can alternate object key order,
restarting the query and resetting observed view state during rendering. Context persistence now
also uses sorted keys. This correction applies with or without channel content; it does not change
pins, drafts, access filtering or stored context compatibility. A focused context regression and
local builds validate the change; Pete's reported DevOps failure still needs device acceptance.

## Mac responsiveness (Mac build 79)

Divider tracking now avoids repeated workspace-identity hashing and unchanged native menu accessibility writes.
The Inbox behind an open thread defers ordinary feed-query updates and catches up when the thread closes;
access invalidation, sync, live activity and drafts remain active. Bounded local diagnostics help investigate a
recurrence. See [responsiveness checks and diagnostics](docs/mac-hang-diagnostics.md). These are measured
mitigations; source delivery does not establish installation or resolution of every persistent hang.

## Start a direct message (iPhone/iPad build 87, Mac build 78)

In **DMs → All channels**, Deck's Inbox **+** (and the iPhone floating **+**) opens
recipient selection. Choose a workspace person or agent to create a private DM or
open the existing conversation. The sidebar updates and Chat opens the conversation.
A selected DM retains the new-thread action. Multiworkspace sidebars also offer the
scope **+**, activating that workspace before loading recipients. See
[direct messages and local checks](docs/direct-messages.md). Source delivery and
sample checks remain separate from installation and real-account acceptance.

## Live agent activity (iPhone/iPad build 86, Mac build 77)

An open conversation shows each current agent turn with its public commentary as it is
published, read from Tower only (snapshot, live event deltas and delivery-cursor recovery).
"Working" clears locally at the lease deadline plus 15 s grace on Tower's clock and shows
"Stopped responding", never finished; completed turns collapse to earlier activity. Deck's
"Agent working" follows the same rule. See [live agent activity](docs/agent-activity.md).
Pushed source and local builds are separate from installation and real-account acceptance.

## Document reading and editing (iPhone/iPad build 85, Mac build 76)

Document list markers sit with the first text line, and selectable paragraphs and
list text share the same type scale. Body headings are restrained; the small serif
document title stays unchanged. Wrapped and nested lists retain their indent.
See [typography and checks](docs/document-typography.md). Pushed source and local
builds are separate from installation and real-account acceptance on Pete's devices.

## Editable channel name (iPhone/iPad build 84, Mac build 75)

Settings → Scopes & Channels → New channel uses a full-width name input on Mac.
The example appears inside the editable control, so clicking its visible text focuses the name.
Management presents the channel sheet with its own Create action instead of nesting navigation toolbars.
Previously the grouped form displayed that example as a static label beside an unmarked editor.
Description, context and existing-channel rename retain their native editors. See the
[Mac regression check](docs/mac.md#channel-name-input-regression) for local sample validation;
source delivery does not establish installation on Pete's devices.

## Move channels to another scope (iPhone/iPad build 83, Mac build 74)

Channel settings → **Move to scope…** previews Tower's access changes before confirmation.
The preview distinguishes channel content access from source/destination scope discovery and management;
direct grants and content IDs remain intact. Interrupted responses offer an identical confirmation retry.
Stale previews require a fresh review. Canonical channel updates relocate loaded scope-bound rows,
and reconnect/structure refreshes materialize destination channels before pruning source lists.
See [channel move behavior and checks](docs/channel-move.md). Pushed source and local builds do not
establish installation or authenticated acceptance on Pete's devices.

## Exact-identity direct messages (iPhone/iPad build 80, Mac build 71)

DM reuse requires the exact recorded participant npubs. Names, descriptions, groups and historical
keys cannot substitute recipients. Missing identity stays visibly unresolved; Deck and navigation
use the same human names without added key suffixes; recipient choices retain exact identity internally.
Old conversations keep their participants and history. Source delivery is separate from device
installation and live channel replacement.

## Save downloads (iPhone/iPad build 77, Mac build 68)

File detail → Download now saves a checksum-checked copy in the Mac Downloads folder, keeps existing files
by numbering duplicate names, and confirms the filename with Reveal in Finder. On iPhone/iPad it opens the
system save dialog and confirms only a successful export. Cancel, a two-minute timeout and retryable errors
keep the foreground action bounded. Preview, Share and Save As remain available for cached content.
See [download behavior and checks](docs/downloads.md). Pushed source and local fixture checks do not establish
installation or real-account acceptance on Pete's devices.

## Chat mentions and mobile message edits (iPhone/iPad build 76, Mac build 67)

Mention searches order exact labels before prefixes and prefixes before substrings, ignoring case.
Substring and identity matches remain available, with stable ordering for equal matches.
On iPhone and iPad, Edit now uses the same chat composer as Mac: discover and select tags with `@`,
save canonical mention tokens and structured actor identities, or cancel back to the untouched reply draft.
Existing message attachments and Markdown stay in the revision body; edit drafts remain separate from replies.
Source/build validation, simulator checks and physical-device installation are separate delivery states.

## Done from notifications (iPhone/iPad build 75, Mac build 66)

Task notifications offer **Done** alongside Archive and Dismiss when swiped,
with the same action in the context menu. Done completes the actual task and
keeps notification read/archive/dismiss independent. Pending saves prevent
repeated completion; failures explain where to review and retry. See
[notification behavior](docs/notifications.md). Android is a separate follow-up.
Build, source delivery and device installation evidence are reported separately.

## Kanban interactions (iPhone/iPad build 74, Mac build 65)

Drag cards between status columns, select several cards for bulk actions, and
collapse columns to narrow vertical strips. The selected-count menu offers archive,
done, blocked, ready with a locally chosen default agent, and today. Queued and
failed changes remain recoverable. See [Kanban behavior and checks](docs/kanban-cards.md).
Source delivery, signed packages, physical installation and live-account acceptance
are reported separately.

## Kanban cards (iPhone/iPad build 73, Mac build 64)

Board cards show status once, in the column heading. Titles, priority, channel,
assignee and pending/error indicators remain. List rows and task detail retain
status displays and controls. See [Kanban card behavior and checks](docs/kanban-cards.md).
Source, signed packages and physical installation are reported separately.

## Installed workspace napplets (iPhone/iPad build 72, Mac build 63)

Toolbox and Deck Apps now discover installed workspace napplets, including Project Register. They open in a private
native host with the existing read/write bridge, so statuses and notes can save through Tower and reopen with their
saved values. Unsaved changes require confirmation before refresh or close; failed access and workspace switches
clear the document. Personal WApps and canvas HTML retain their existing viewing paths.
See [installed napplet behavior and verification](docs/installed-napplets.md). Source/build validation is separate
from physical installation and authenticated device acceptance.

## Channel options and quiet channels (iPhone/iPad build 70, Mac build 61)

Select a channel, open Deck, and tap the existing **Inbox ••• → Channel options → Your notifications → Mute except mentions**.
The sidebar channel **•••** remains available from Chat, Tasks, Docs and Files.
From a pushed channel, return to Deck and choose its channel through the existing navigation.
Channel options includes rename, order, context, access and archive where your existing permissions allow them.
This personal choice is available to readers and channel managers alike and is saved by Tower across devices.
A supporting Tower suppresses ordinary channel/thread push alerts and bell entries, including existing ordinary
unread notifications. Direct person mentions remain eligible under their existing notification settings; DMs,
task assignments and other apps retain their independent settings. Messages and unread channel activity are unchanged.
Turn the switch off to restore ordinary notifications. A simultaneous choice on another device reloads for review;
an older Tower explains that the control is unavailable. See [channel notifications](docs/channel-notifications.md).

## Preserved document drafts and merge review (iPhone/iPad build 64, Mac build 55)

A newer shared save leaves the local document open and offers **Review changes** with version labels and a diff.
Accept latest confirms replacement and keeps the previous draft recoverable without publishing a version.
Merge uses the retained common saved base, combines independent edits, asks for overlap choices and opens the result
in the normal editor before an explicit guarded Save. Original and merge work survive cancellation, reconnect and
newer saves during review. Concurrent editing uses Tower's advertised `document_concurrent_edit_v1` capability;
older servers retain exclusive authority and explicit takeover limitations. See [behavior, compatibility and checks](docs/document-reconciliation.md).
Source/build validation does not establish backend activation, installation or authenticated multi-editor acceptance.

## Checkout override across people (iPhone/iPad build 63, Mac build 54)

Explicit document takeover now allows a lease held by another person as well as another device.
Tower still checks write access, the observed lease and the supported edit-session protocol.
Divergent local drafts are preserved before takeover, and the latest saved document is loaded
before editing resumes. Minute autosave and displaced-editor protection are unchanged.
Source/build validation does not establish installation or authenticated multi-person acceptance.

## Queued messages resume after unlock (iPhone/iPad build 62, Mac build 53)

An enabled workspace can keep reading with its background credential while message
sending remains locked. Unlocking now reopens its separately guarded write queue,
even when workspace reads were already validated or startup was still finishing.
Messages queued during that transition resume automatically with their original
request IDs; repeated resume calls leave active sends alone. Paused workspaces and
locked or mismatched identities remain unable to write. Existing drafts, pending
messages and account data are preserved. Installation and real-account acceptance
are separate from local fixture validation.

## Workspace colour cues (iPhone/iPad build 61, Mac build 52)

Channel labels use ordinary text colours. When more than one workspace is enabled,
unread dots use their workspace colour, including the shared Unread & Active list;
the existing header keeps its faint workspace tint. With one enabled workspace,
navigation uses ordinary unread dots, and composers and thread
modals hide the Working in workspace indicator. Paused or discovered workspaces do
not activate these cues. Changes apply immediately when workspaces are enabled or
paused, without relaunching or changing draft and sync behaviour. The faint header
tint remains in both single- and multi-workspace mode.

## Document opening mode (iPhone/iPad build 61, Mac build 52)

Settings → Documents → Default document opening mode offers View and Edit.
Unset choices open existing documents in View, including upgraded installations.
Explicit choices are saved locally for the signed-in user across workspaces;
manual switching and saved drafts do not change the preference. Explicit Edit
and new-document actions retain their editing intent, with permission checks,
autosave and offline drafts preserved. Web and native choices are device-local
and do not synchronize between devices. Android catch-up remains deferred.

## Document comments (iPhone/iPad build 94, Mac build 89)

Select paragraph or table header/body text to comment while reading or editing.
The floating action keeps the selected quote before opening the composer. Active
comments hides resolved threads; use Resolved to inspect their retained quotes
and replies and reopen them. Status changes use the existing version-checked
Tower route. Source builds and sample-data tests are separate from installation
and real-account cross-device verification. Android remains deferred.

## Layout

| Path | Contents |
| --- | --- |
| `Ambulando.xcodeproj`, `Ambulando/` | App target `studio.otherstuff.ambulando.native`, iOS 18+, iPhone and iPad; SwiftUI views, theme, assets |
| `AmbulandoCore/` | UI-free Swift package: identity vault and signing, Tower transport, SQLite store, sync engine, probes |
| `AmbulandoMac/` | Mac app target `studio.otherstuff.ambulando.mac`, macOS 15+, universal: window, sidebar, menus (compiles the shared `Ambulando/` views too) |
| `scripts/` | `mac-install.sh` (build, sign, install, package the Mac app), `build-board-editor.sh` (embedded board editor, needs bun), `source-bundle.sh`; `tests/mac-install-test.sh` (installer tests with stub tools) |

## Task hierarchy and subtask details (iPhone/iPad build 58, Mac build 49)

Canvas task trees indent children below/right of their parents, keep siblings aligned, and separate nesting from dashed dependencies. Task details show direct subtasks, expandable descendants, parent navigation and Add subtask. Relationship pages are cached with explicit partial, offline and restricted states. See [task hierarchy and validation](docs/task-hierarchy.md). Source delivery, physical installation and authenticated acceptance are reported separately on the release task.

## Edit messages in the Mac chat composer (Mac build 46)

On Mac, Edit opens the previous message in the chat composer. Type `@`, choose a person or bot, then Save.
The revision keeps canonical mention identities, formatting, existing attachments and conversation context, with a
fresh signature over the exact saved body. Repeated edits and Cancel restore the ordinary unsent reply, including
its mentions and attachments. Interrupted revisions have their own versioned draft. New uploads are unavailable
while editing. See [message editing](docs/message-editing.md) for behavior and isolated macOS acceptance.
Signed builds, installation and real-account acceptance are separate delivery states.

## Foreground channel reconciliation (iPhone/iPad build 55, Mac build 44)

An open app now checks the selected workspace's readable scopes and channels every minute, alongside event catch-up,
even while the event stream keeps sending healthy heartbeats. A missed structure or access hint no longer requires
restarting the app to discover an eligible channel. Authoritative list refreshes also remove revoked channels; the
fallback uses existing background sync jobs and stops with the foreground stream. This is a tested convergence fix;
installation and real-device acceptance remain separate. See [channel access](docs/channel-access.md).

## Channel access (iPhone/iPad build 54, Mac build 43)

Choose explicit people and group access when creating a channel. The creator retains Manage; an empty list creates a
channel private to its creator. Channel settings opens access review/editing directly, with named recipients, current
standard levels and protected custom permissions. Scope roles are shown separately and do not share channel content.
Existing person grants use Tower's canonical identity mapping. Failed recipient lookup can retry without losing the
form. Channel-list refreshes retry transient failures and an explicit refresh bypasses their backoff; authoritative
lists still remove revoked channels. See [channel access contracts and validation](docs/channel-access.md).
Build and simulator checks are separate from installation, distribution and authenticated live acceptance.

## Batch interactions (iPhone/iPad build 52, Mac build 41)

Click or tap the blank part of a chat composer to focus its existing draft. Hold and drag a pinned card’s main content
onto the upper/lower half of another row to place it before/after that row, including at the end. Idle rows keep only
the resource icon, title and Unpin. Accessibility actions offer movement; Command–Option–Up/Down moves the focused card.
Changes use Tower’s
existing versioned pin-order API, synchronize through the native store, and preserve newer unpins and concurrent new pins.
The record toolbar keeps Search, Notifications, Pin, Browser and Avatar in that order; pushed screens retain Back.

The embedded browser supports WebKit downloads and generated blob/data files with native Save/export and cancellation,
and the Mac’s file-input picker. HTTPS, file-size limits and existing site signing permissions remain in force. See
[behavior, security boundaries and validation categories](docs/batch-interactions.md). Installation and live-account
acceptance are recorded separately on the release task; selected-file upload and authenticated cross-app review remain
explicit manual checks.

## Comment authors and photos (iPhone/iPad build 49, Mac build 38)

Task and document comments, including document replies, use the same profile names and photos as chat. Actor-only
comment responses resolve the recorded creator through the workspace directory; cached comments and later refreshes
retain their attribution. Missing identities stay unresolved, and missing or invalid pictures keep initials.
See [comment identity and validation](docs/comment-mentions.md). The floating controls and collapsible Mac panel remain.

## Floating document comments (iPhone/iPad build 48, Mac build 37)

Select a passage to show a small comment icon at the right of the document beside the visible selection. The icon
floats over the page, so appearing or clearing it adds no space above the editor and never moves the formatting bar.
It follows scrolling, window changes and the keyboard-visible viewport. On Mac, status messages sit above Comments
in a panel that collapses to a thin comment/status rail and expands when starting a selection comment. Touch selects the icon on iPhone/iPad; Mac also
supports Option–Command–M. Existing anchored comments, saving, offline drafts and document links keep their paths.
See [document editing and validation](docs/document-editing.md). Signing/package preparation, installation and real-account
acceptance are separate states recorded on the release task.

## Mac startup recovery (Mac build 34)

The Mac opens the underlying workspace screen first and offers **Resume saved thread**.
The saved conversation route and all drafts remain on the device; deliberate thread opening is unchanged.
This mitigates a reported launch beachball without claiming its unreproduced root cause is fixed. iPhone and
iPad restoration is unchanged. See [startup recovery and regression checks](docs/mac-startup-recovery.md).

## Groups management (iPhone/iPad build 47, Mac build 36)

Manage Workspace opens as a larger, resizable Mac sheet, including above Settings. Browse groups beside the selected
group's direct people and nested groups; iPhone uses list and detail navigation. Inline local typeahead supports people
and groups, canonical IDs, keyboard/touch selection and repeated additions. Full public npubs have a Person/Agent
confirmation and use Tower's coordinated atomic enrolment contract, preserving existing roles and kinds. Older servers
retain the draft when safe enrolment is unavailable. See [workspace management](docs/workspace-management.md#group-browser-and-quick-membership-editing).
Source, sample UI, installed builds and live Tower activation are verified separately on the release task.

## Manage Workspace (iPhone/iPad build 43, Mac build 32)

Open **Manage Workspace** from the sidebar workspace menu or Settings. Shared native screens cover workspace
name/description/avatar, scopes/channels and personal ordering, members/groups, scope roles and channel grants,
WApp delegation, publishing and managed app activation. Mac uses a section sidebar; iPhone uses pushed forms.
Connection, retry, diagnostics and device preferences stay in Settings.

Administration is online only. Forms keep local drafts and check current authority before writing. Scope access
uses Tower's revision and edit lease; a conflicting edit requires refresh and review. Product-template setup keeps
the created scope and checks existing channels before continuing an interrupted setup. Public avatar uploads and
requests to a user-configured Autopilot origin require explicit confirmation. Activation keeps Tower's intent before
processing it, so recovery uses that same intent. Tower's owner-only approvals remain authoritative.

See the [action matrix and limitations](docs/workspace-management.md). Build, fixture, installation and authenticated
live evidence are distinct and recorded on the implementation task. No full parity or live validation is implied here.

## Comment mentions (iPhone/iPad build 42, Mac build 31)

Type `@` in a task comment or document comment/reply to choose a person or agent from the current workspace's
saved directory. Touch/click selects a result; hardware Up/Down and Return/Tab select, and Escape dismisses.
The canonical Markdown tag remains in the draft, and sending includes the same identity and type as structured
mentions. Completion preserves text after the caret and inline attachment Markdown. Comment drafts survive
closing and reopening on both platforms.

Saved actor tags open the matching workspace identity details, including tags in older comments. A label never
selects an identity by itself, and a missing workspace member is shown as unavailable. Tower still authorizes
comment writes and the mentioned identity's access to the record; the client adds no routing fallback.
The existing API supports task comment creation and document comment creation/replies and status changes;
comment-body editing and task-comment replies remain unavailable. Test transport, installation and live validation
are reported separately on the implementation task. See [comment mentions](docs/comment-mentions.md).

## Cloud document checkpoints (iPhone/iPad build 41, Mac build 30)

Changed documents save to NStack every minute while the editor is active and connected. Local drafts survive offline
periods; syncing retries, and the editor distinguishes local persistence, cloud success and failures. Manual Save is
preserved. Typing or renaming during a save stays in the next draft; unchanged content is not uploaded again.

On a supporting Tower, **Take over editing** deliberately loads the latest cloud version, preserves a divergent local
draft in existing recovery history and fences the previous editor. Older servers still support ordinary saves but do
not offer safe takeover. Background/close flushes are best effort; iOS suspension does not guarantee minute saves.
Source/build, installed app and authenticated live verification are reported separately on the implementation task.

## Return before document links (iPhone/iPad build 40, Mac build 29)

Return and typing before the first document link preserve the text, caret and link identity. The native
link handler accepts ProseMirror's synthetic iOS Return events, which have no DOM target, and resolves
text-node targets through their parent element for ordinary link activation. Save/reopen and title
renaming retain the existing document pipeline. Regression checks use disposable local documents;
source/build, installation and authenticated live status belong to the release handoff.

## Taller document link picker (iPhone/iPad build 39, Mac build 28)

The document-body `@` picker uses up to 90% of the keyboard-visible editor viewport, with space at its edges.
It updates its bounds when the keyboard or window changes size. Results scroll within the popup; moving the
keyboard selection keeps the selected result visible without scrolling the document underneath.

## Record links in document bodies (iPhone/iPad build 38, Mac build 27)

Type `@` in the formatted document editor to search saved canvases, documents, tasks, channels and conversations.
Choose a result by touch/click or Up/Down and Return/Tab; Escape dismisses the list. Prefixes such as `canvas:`, `doc:` and
`task:` narrow the search. Links use existing stable record identities, so renaming a target does not break a saved link.
Canvas references use the web's existing `/canvas.html?workspaceid=…&canvasid=…` URL; other records retain `fdMention`
marks and their canonical Markdown tokens. Clicking checkpoints the local draft before navigation. Existing wiki links,
formatting, comments, saves and offline drafts keep their original paths.

Search uses records already saved on this device. A missing canvas explains that it is unavailable; cross-workspace canvas
links explain that the user must switch workspace. Native-created canvas URLs are relative because the native connection
stores a Tower origin rather than a web frontend origin. Existing absolute web canvas URLs open in the browser; only portable relative canvas URLs open the native canvas. Actor suggestions
are withheld while document-body agent dispatch policy is reviewed; existing saved actor references remain preserved.
Source/build, simulator, physical install and authenticated live evidence are recorded separately on the implementation task.

## Wiki links between documents (iPhone/iPad build 37, Mac build 26)

- Links between documents work on iPhone, iPad and Mac: tap a link to open its page, tap a missing `[[Title]]` to create it in a
  channel you choose and have it linked, type `[[` or use **Link to doc or note** to pick a page (this channel first, other
  scopes on request, each result labelled Scope / channel), and **Move…** a document to another channel or scope with its access
  consequences stated first. Links keep opening the same page after it is renamed or moved. A link never grants access.
- Full behaviour, the contract it keeps and its limits: [docs/wiki-links.md](docs/wiki-links.md). Tested on sample data in the
  simulator and the isolated Mac Test app; not checked against a live Tower. Installation status belongs to the release handoff.

## Chat links, mentions, reactions and thread titles (iPhone/iPad build 36, Mac build 25)

- **Links are visible.** Web addresses (Markdown links and bare URLs) are blue and underlined in messages and documents.
  They open the in-app signed browser, including from a focused thread (which is presented outside the shell and had
  fallen back to Safari). **Open in Safari** in the browser's ••• menu is the explicit choice; it no longer loops back into
  an in-app tab. HTTPS-only policy, per-site Nostr consent and Ambulando's return to the same channel and draft are unchanged.
- **`@` mentions.** Choosing a name closes the list and typing on never reopens it; the composer shows `@Name ` and the
  stored body token and structured `mentions` entry still come from the same picked value. A bare `@` lists what you
  tagged most recently first (read from your own stored messages, resolved to current names and eligible records), then
  the previous defaults. The list shows at most seven rows on iPhone/iPad (eight on the Mac) and scrolls for the rest.
- **Reactions** match the web bar: a bordered pill per reaction with its count (yours on the muted fill), a quiet thumbs-up and
  a + that opens a picker of the web's seven reactions (shaka added), under every message. Tapping adds or removes yours
  through the existing queued reaction writes. Pills wrap on narrow screens and with larger text. Symbols are SF Symbols, not emoji, so they render on every device.
- **Rename thread** is in the thread menu beside pin and close. It uses Tower's `PATCH …/threads/:id` with `row_version`:
  the editor captures the original title and version. A stale version retries only when the title is unchanged; a
  concurrent rename shows the current title and keeps your draft. A refusal shows the permission message. The stored
  thread (header, channel rows, Deck) follows Tower's answer. It is a confirmed online request, not queued.
- **Mac:** the Inbox read-actions menu is a small icon instead of a pop-up button stretched across the card header.

Per-item evidence and the test that covers each item: [Native chat release matrix](docs/chat-release-matrix.md). Exact
installation and publication status belongs to the release handoff.

## Push cache refresh (iPhone/iPad build 33)

Push fetch callbacks now refresh named content and persisted deltas in a bounded window, with foreground/unlock/network
catch-up when iOS defers work. Receiving a push never marks an item read or changes navigation. A cold locked launch needs
the existing **Refresh while locked** setting. Delivery remains opportunistic, including after force-quit restrictions.
The paired Tower sender contract and implementation details are in [Push background sync](docs/push-background-sync.md).
Exact simulator, phone installation, real push and publication evidence belongs to the release task.

## Deck and composer recovery (iPhone/iPad build 32, Mac build 23)

- **Floating New thread:** a 56pt + on every iPhone/iPad Deck card, above the page dots and section bar. The Inbox +
  remains. Both open the existing composer for the current channel; Home or a scope with several channels asks you
  to choose one first. Nothing posts until Send. Mac keeps its Inbox-header create action.
- **Compact Inbox:** Search and all four type filters share one row, with 44pt filter targets. Accessibility text
  sizes keep Search on a separate row.
- **Composer strip:** mentions, photos and uploaded files wrap together above the field. Images are 72pt cropped
  tiles, with separate 44pt Remove controls; tapping previews in the existing lightbox. More than two lines scroll.
  Editable inline image Markdown and record mentions are preserved.

These changes were approved earlier but left in isolated source and omitted from build 31. The bounded
[recent-release audit](docs/recent-release-audit.md) separates recovered omissions, delivered features and remaining
work, including the still-pending safe-start/Clear drafts feature. Exact installation availability belongs to the
release handoff; a source build number does not establish installation or TestFlight publication.

## Overnight feedback (iPhone/iPad build 31, Mac build 22)

- **One Messages view per channel.** The separate Threads pane is gone; a conversation with replies opens its thread.
- **Images open large** in a lightbox, from messages, documents and composer thumbnails: over the window on the Mac
  (zoom, Esc to close, Open in Preview), full screen on the iPhone and iPad (pinch or double tap to zoom, Share, tap
  beside the image to close). Quick Look had shown cached images as a blank document.
- **Wider composer.** Photo, files and mention are stacked on the left; Hide keyboard sits above Send.
- **Images stay where you put them.** Pasted and picked images keep their `![name](storage://…)` Markdown in the text at
  the caret, so they can be moved; the thumbnail above previews and removes them.
- **Threads never open blank.** iPhone/iPad threads use the Mac's measured 50-message pages (Earlier/Newer replies), so
  a reopened thread shows exactly where it was left.
- **Canvas.** Mac: each canvas in its own window. iPhone: the canvas fills the screen with Back and its controls at the
  bottom. Editing adds text, shapes, arrows, lines, frames, groups and new whiteboards; elements can be moved, resized,
  restyled, edited, arranged, duplicated and deleted. The Mac's Add to canvas and Board items lists show their rows again.
- **Thread menu in the header** (as on the web), beside pin, full screen and close: Get it done and Copy message for the
  first message, Autopilot Link, Copy reference (`@[Chat thread](mention:chat:<channel>#<root message>)`), and Delete message
  for its author.
- **`@` finds more than people:** documents, tasks, conversations, channels and scopes, looked up in the local database as
  you type (web prefixes such as `doc:` work), inserted as the web's reference tokens with pills.

Details and the remaining gaps: [parity matrix, Overnight feedback](docs/parity-matrix.md#overnight-feedback-iphoneipad-build-31-mac-build-22).
These are review builds on sample-data tests; they have not been checked against a live Tower.

## Composer draft ordering (iPhone/iPad build 29, Mac build 19)

Clearing an unsent draft now takes precedence over delayed reads of its older saved text. Newer external Edit
restores remain supported. The Mac channel Messages fixture covers repeated button/Return sends, incoming sync,
resizing and post-send typing. The reported real-account channel beachball has not been reproduced; this draft
ordering fix is not a confirmed remedy for that hang. These builds are for local review and are not activated.

## Notifications (iPhone/iPad build 28, Mac build 18)

- A bell with the unread count opens Tower's durable notification inbox: Unread / All / Archived, category filter, read, unread,
  archive, dismiss with Undo, *Mark all read*, and open the thread, task, document or file (a plain card for anything else).
  Settings › Notifications shows the inbox state and per-category inbox switches. Read state is shared with other apps and
  separate from Deck's Inbox and Needs You. Alerts outside the app (APNs) are wired on iPhone and iPad and need a Tower with an APNs provider key; Settings reports the real state. See
  [docs/notifications.md](docs/notifications.md). Build 27: a listing that keeps restarting (expired cursor or changing
  rules) now stops after two restarts per job and retries later, staying not-ready instead of looping. Build 28 (iPhone/iPad):
  **Enable Notifications** in Settings registers this device for visible APNs alerts (explicit permission prompt, push entitlement,
  lease and revocation, tap opens the checked item). It needs a Tower with an APNs provider key; until then Settings says
  "Waiting for Tower". The Mac has no push entitlement yet.

## Text attachments, browser favourites and bounded Mac threads (iPhone/iPad build 24, Mac build 14)

- **Long pastes become text attachments.** A paste over 2,500 Unicode code points, or one that would take the inline
  text over 10,000, is staged as a complete UTF-8 `.txt` file; Undo removes it. Staged and sent text cards open in a
  bounded editor (rename, edit, Save, Cancel); a sent edit saves a new Files version and keeps the signed message
  unchanged. See [Automatic text attachments](docs/mac.md#automatic-text-attachments).
- **Browser favourites.** The browser start page shows saved favourites over the start background. Add or remove the
  current page from the page menu, edit name and icon, add by address (https only), arrange the order; favourites are
  kept on this device.
- **Composer:** Hide keyboard now sits beside Attach photos instead of replacing it, so photos can be attached mid-sentence.
- **Mac threads** render a bounded 50-message page of the loaded 500, with Earlier/Newer replies, a remembered reading
  position for the app session, and native message menus built when opened. This addresses the post-save freeze seen
  on earlier Mac builds; it is validated with the sample-data regression harness, not yet on a live account.
- Known limit: on Mac the text editor's disabled Save button draws as a blank white control (enabled Save and Cancel
  are readable). These are locally built review builds; the Mac app is signed with Developer ID and not notarized.

## Connection recovery (iPhone/iPad build 22, Mac build 12; review builds)

Settings shows connection status; transient read failures retry a bounded number of times with recovery triggers; and
**Settings > Diagnostics > Export diagnostics** shares a redacted local text log of recent connection attempts (UTC time,
request kind, duration, error code; no keys, messages, names or record ids; nothing is sent unless you share it). The
original transport failure cause is unknown (backend contention is a hypothesis). These are review builds built locally
and not installed or published; behaviour on a live Tower is not yet confirmed.

## Mac new-thread fix (Mac build 11)

Deck’s **+** now displays the New thread composer instead of leaving the window with all content disabled and no
visible modal. Cancel, outside click and closing a submitted thread restore the underlying app. The Mac regression
harness exercises the real app window with isolated sample data; see [Mac validation](docs/mac.md#new-thread-interaction-regression).
The iPhone was on build 21 at that point.

## Interface parity fixes (iPhone build 21, Mac build 10)

- Chat tables keep a measured width per column, so wrapped cell text no longer overlaps between rows.
- Uploaded images and files leave the text field and appear as removable thumbnails above it (images open full size).
  Their Markdown stays after the typed text and is sent with the message exactly as before.
- Picked people and agents show as pills above the field and as highlighted `@Name` text. Up/Down move through the
  `@` list, Return or Tab picks, Esc closes it, and Backspace inside a picked name removes it whole. The visible name and
  the structured `mentions` entry are still derived from one value.
- Every message has a visible ⋮ menu (React, Copy message, Copy reference, Edit and Delete for your own messages) and a dot:
  green when Tower holds the message, amber while an edit or delete waits to send, red when Tower refused it.
- Desktop thread and New thread modals: click outside to close, a light dim over the screen behind, and an expand /
  restore button. New thread fills the window on Mac like the thread view.
- Deck: inbox rows carry a quiet colour per type (chats blue, tasks amber, documents green); desktop panels are open
  surfaces as on the web; iPhone **Apps** are cards with logos and descriptions.
- The message menu also has **Get it done** (a ready task from the conversation, with source link, output type, assignee and
  excerpt, as the web builds it; a Doc output does not create the document shell), **Branch from here** (Tower's thread
  branch route, then opens the new thread) and **Autopilot Link** (messages that came from an Autopilot session, opened at the
  workspace's Autopilot address).
- Desktop thread messages have more room and a faint line between them.
- Task comments: right-hand panel on desktop, Task / Comments tabs on iPhone, newest comment first.

## Mac layout stability (build 7)

Mac sidebar hiding keeps the split-view columns alive so Canvas and its live naplets retain their view state while
resizing. Long message drafts use cached text measurement limited to the composer's six visible lines, including
large pasted crash reports. The iPhone/iPad composer is unchanged. See [Mac validation](docs/mac.md#layout-regression-checks).

## What this build does

iPhone/iPad version 0.1.0 (39); Mac version 0.1.0 (28). You import your own `nsec` (sealed with a PIN plus a device-only Keychain secret),
enter your Tower's HTTPS origin, and the app reads the public nStack descriptor. It then lists your
workspaces, scopes (in your personal scope order, collapsible) and channels, and stores them locally.

Chat is native:

- Channel conversations and threads are read from the phone's database, and they catch up from Tower
  when you open them.
- Drafts are kept per channel and per thread, including across relaunch.
- Mentions are picked from the workspace directory.
- Messages are signed and sent through a durable outbox. That outbox survives locking, going offline
  and relaunching, retries on its own, and shows unsent, retrying and rejected messages with Retry,
  Edit and Discard.

Tasks, documents, files and inbox are native too (0.1.0 build 3):

- **Inbox** shows mentions, assignments and unread conversations from Tower's view states. Opening an item marks it read; Mark all read and task Done are available.
- **Tasks** as a list or board: create, change state, priority and assignee, edit, comment.
- **Docs** render natively from the stored ProseMirror model on a white page with a faint lavender surround. On iPhone and iPad the document opens directly into its formatted editor; on Mac, **Edit** turns that page into the editor: select, format from the toolbar (text style, bold, italic, strike, code, link, lists, tasks, quote, code block, divider, undo) and type in the formatted text; Markdown documents edit the same way and are saved as Markdown. Untouched content, unknown nodes, attributes, marks and images are written back exactly as stored. It holds Tower's edit lease, keeps a draft on the device, and never overwrites a newer version (Tower keeps a recovery copy instead). On iPhone/iPad, highlight a passage and choose **Comment on selected text**; the comment keeps its quote and reopens that passage after reload.
- **Files**: folders, checksum-verified download, QuickLook and Share, upload from Photos or Files.
- **Search** covers what is stored on the phone.
- **Chat** messages can be reacted to, edited (signed revision) and deleted; photos are attached without location or camera metadata.
- Every change goes through a durable queue that survives offline periods, locking and relaunch, and shows sending, retrying, failed and conflict states.

Live updates and background refresh (0.1.0 build 4):

- While the app is open, changes arrive live over Tower's event stream and are applied from a stored cursor, so
  nothing is missed across reconnects. Deletions and lost access remove local copies.
- In the background, iOS may grant short refresh windows; the app then runs the same sync jobs and stops when iOS says
  so. If the app was only suspended and is unlocked, waiting messages are sent too. After iOS has ended the app,
  nothing can be signed without your PIN unless you turn on **Refresh while locked** in Settings. That keeps a copy of
  your signing key in a device-only Keychain item, used under an app-enforced rule that only allows fetching updates from
  your Tower for your workspaces. Lock now removes it.
- Large uploads and downloads to the object store continue in a background transfer session.

Unlocking (build 5): when the identity is locked the app shows a full-screen unlock. After you enter your PIN it stays
unlocked on this iPhone, including across relaunch, until you choose Lock now, remove the identity or disconnect. The key
for this is kept in a device-only Keychain item that iOS opens only while the iPhone is unlocked.

Navigation and rendering (build 6): a sidebar, opened from the menu button in every mode, holds Home, Unread &
Active, your scopes (collapsible, in your order) with their channels, and the workspace switcher. The scope or channel
you choose is the shared context: Chat opens that channel (or lists the scope's channels), and Tasks, Docs and Files
show and create records there. It is remembered per workspace. Inbox and Search cover the whole workspace, show where
each result lives, and opening one moves the context there. Channels have Messages and Threads panes. Messages and
documents render Markdown natively (headings, lists, tasks, quotes, code, tables, links, mentions) with workspace
images loaded through the signed storage route.

Keeping your account (build 6): an update never asks you to import again. If the app is started while the iPhone is
locked, iOS keeps the identity file sealed; the app now says so and opens it once the iPhone is unlocked, instead of
showing "no identity". Imports are refused while an identity exists or for a key other than the connected one.

Workspace surfaces and pins (build 7): the sidebar has two new sections.

- **Pinned** lists your personal pins in the same order as on the web. Pin or unpin from a task, document, conversation
  or channel (the pin button in its toolbar). Pins are private to your identity and synced through Tower's record-sync
  feed.
- **Workspace** opens Canvas, Context, Agents and Toolbox over the tabs, with the same sidebar and Scope | Channel
  context. Anything you open from them goes back to where you were.
  - **Context** shows the chosen scope's Context Tree as an outline; a component lists its linked tasks, documents and
    files, which open natively. Links you cannot read show as "Not available to you".
  - **Canvas** shows each item at its saved position and size over the drawing. Pan and zoom are yours only and are
    never saved to the board. Items open natively (documents, conversations, tasks, other canvases); Excalidraw boards
    are drawn natively, and what cannot be drawn is listed. Locked items show only their frame.
  - **Agents** lists the workspace's agents and what they are doing in the current context, from Tower's records.
  - **Toolbox** lists your WApps (also under Deck › Hello and Links › Apps); each opens as an in-app browser tab, where
    it can ask to use your Nostr key, and **Ambulando** returns to where you launched it. HTML artefacts stay in a
    labelled, sandboxed web view with no signing.

Editing boards and the Context Tree, reordering pins, the pipeline viewer and Autopilot session control stay in the web
app. See the parity matrix for every gap. (Build 9 moved Pinned and the Workspace screens out of the sidebar; see below.)

Sidebar loading fix (build 8): builds 6 and 7 started reading scopes and channels only for a workspace chosen in the
switcher. Most people never choose one, so the sidebar stayed on "Loading navigation…" and the Chat channel list kept
spinning, although the data had been fetched. The app now shows the chosen workspace while Tower lists it, otherwise the
first listed one (without storing that as a choice), and starts its sidebar at launch and whenever the workspace list
arrives or changes. If Tower answers with no workspaces, nothing from a removed one stays on screen. The sidebar and the
Chat channel list now always say why they are empty: loading, a failed refresh with the error and **Retry**, locked, or
no scopes shared; when a refresh fails over saved scopes they stay visible with a "couldn't refresh" note. The launch
restores the open channel exactly once before it starts watching the workspace list, and no restore overwrites a channel
or thread the user opened after it began, so a later refresh never moves the screen or touches the composer.

Navigation like the web app (build 9): Canvas used to cover the five tabs with no way back to Chat. The app now follows
the web app on a phone:

- A **section bar** at the bottom on every screen, in the web's order: Deck, Chat, Tasks, Docs, Files, Agents and Context
  (optional, in Settings › Sections), Toolbox. Each section remembers where you were; tapping the current one goes back
  to its first screen. While you type, the keyboard covers the bar; the composer's Hide keyboard button (in place of the photo button) or dragging the conversation down puts it away.
- **Deck** is a set of cards you swipe between, with dots: Hello and Links, Inbox, Pinned items, Canvas, Feed, Recent.
  Deck's Inbox is the web's activity feed for the chosen scope or channel (conversations, open tasks, documents and
  files, newest first, unread marked), with type filters, search, Pin, Mark read, Mark done and Load older activity.
  Anything opened from Deck has Back to the same card. Canvas boards open from the Canvas card and keep their position.
  Feeds are not in the iPhone app yet; the Feed card says so.
- Choosing a scope or channel in the sidebar opens Deck for it, as on the web, unless you lock the current Chat, Tasks,
  Docs or Files view with the lock in the context bar.
- **Scope and channel management** from the sidebar, through the same Tower routes as the web: create a channel (+ on a
  scope), Channel settings (⋯: rename, context prompt, position, archive), and Manage scopes (your own scope order, and
  rename, describe, create or archive scopes you manage). Tower decides every change; a refusal says why. Channel and
  scope access, initial permissions and scope templates are still set in the web app, and the create screens say so.

Theme, names and avatars, chat separators (build 10):

- **Colours like the web app.** Pages, the chat list, the sidebar, the composer and the section bar are white (the web's
  card colour), and selected things are dark purple: a chosen channel or scope in the sidebar is bold purple on a light
  fill, and the Messages/Threads switch is solid purple. Dark mode keeps the navy and lavender palette.
- **Names and avatars.** Chat authors, the thread list, the profile button (top right) and Settings show a name and an
  avatar for each person. As on the web, the person's public Nostr profile names them first (build 12; build 10 put the
  workspace name first); otherwise the name set in the workspace, and someone with neither shows a short npub. Avatars come from the public profile (or, for an agent, from
  Tower); without a usable picture the initials are shown. Everything is saved on the iPhone and shown at once,
  offline too, and refreshed in the background (profiles daily, pictures when they change). Settings › Profile shows
  where your name comes from and your public profile name. Settings › Nostr profiles can turn the lookups off (saved
  names and pictures stay) or refresh everyone now.
- **Chat separators.** In a channel each conversation is a card, ending with its reply count when it has replies. A
  thread shows its first message, then a "N replies" rule, then the replies. A date label (Today, Yesterday, the
  weekday or the date) starts each day.
- A Deck card that was out of sight while records were removed (access lost, archived, deleted) no longer shows them
  again for a moment when you come back to it.

Paste images and files into chat (build 11):

- In a channel's or a thread's message box, choose **Paste** (or ⌘V) with an image or file on the clipboard. An
  "Uploading…" placeholder goes in at the cursor and the item uploads to workspace storage. When it finishes, the
  placeholder becomes the same storage image (`![name](storage://…)`) or file link (`[name](storage://…)`) the web app
  inserts. Images are privacy-stripped to PNG first, as picked photos are.
- Above the box each upload shows Preparing, Waiting, Uploading or why it failed (offline, locked, Tower's answer), with
  Retry and Remove. Send stays off while a placeholder is in the text; nothing is sent on its own.
- The result only ever goes to the conversation you pasted in: if you have moved on, it goes into that conversation's
  saved draft. After a relaunch an unfinished upload can be retried.
- Pasting text works as before. The app never looks at the clipboard except when you choose Paste. Up to 4 items per
  paste, 100 MB each.

Names and the in-app browser (build 12):

- **Names like the web app.** People are named from their public Nostr profile first, then the workspace name, then a
  short npub, everywhere: chat, the @-mention list (now with pictures), task assignees, documents and the sidebar.
  Pictures hosted on Blossom servers (such as Primal's), which always redirect to a CDN, now load, and pictures up to
  5 MB (was 2 MB) are shown.
- **Browser.** Web links in Ambulando open full-screen as tabs, and the globe button at the top of every screen opens
  the browser or a new tab (it shows how many are open). **Ambulando** at the top left goes back to exactly where you
  were, draft included; tabs keep their pages and back/forward history while the app runs. Pages are HTTPS only;
  links for mail, phone, messages, FaceTime, Lightning and Nostr apps ask before leaving.
- **Nostr signing in the browser** (`window.nostr`, NIP-07). Each request offers **Allow once**,
  **Always allow for this site**, and **Deny**. Remembered consent is bound to the exact HTTPS origin,
  active account and operation; signing is additionally bound to the event kind. Encrypt and decrypt
  are independent NIP-44 v2 permissions, including messages with other keys. Grants survive restart
  and lock/unlock; use Site permissions in the browser menu to revoke one operation or all grants for a site. Legacy connection permissions
  grant no signing or cipher access. Lock, navigation, account changes and revocation invalidate pending
  operations. Your key never enters the page. NIP-04 is not offered. Native private HTML artefacts use
  a separate network-blocked viewer with no signing bridge; its comment-review bridge and authenticated native loading are unchanged.


Web apps as browser tabs (build 13):

- **WApps and artifact links open in the browser.** Deck › Hello and Links › Apps, the Toolbox and Context Tree
  artifact links now open as full-screen browser tabs, with the same HTTPS checks, so a WApp can ask to use your Nostr
  key through the same approval sheets. **Ambulando** returns to the Deck card or Toolbox you launched from, and
  launching the same app again shows the tab it opened before. HTML artefacts are unchanged: a labelled, sandboxed
  view with no signing.

One bottom browser bar (build 15):

- **All browser controls are in one compact bar at the bottom**, with no toolbar above the page: **Ambulando** (back to
  exactly where you were), back, forward, the site address with a lock, the tab count and a ••• menu. Reload/Stop,
  Share, Open in Safari, New tab, Close tab, Forget Nostr permission and Clear browsing data are in the menu. Editing
  the address gives the field the whole bar, with Cancel, above the keyboard. The same browser is used on iPhone, iPad
  and Mac.

Live naplets, the focused thread view and Mac navigation (iPhone/iPad build 17, Mac build 5):

- **Naplets are live windows.** A selected naplet takes touches: conversations with a reply composer, documents with
  Comments and Edit, HTML artefacts inline in the web app's sandbox, and task trees with the real task graph (add a sub
  task or next task, open a node). Boards edit in the web app's Excalidraw editor, can be renamed from their window,
  and an unsaved board draft survives the app being killed.
- **Focused thread view.** Conversations open over the current screen, like the web's thread modal (a centred card on
  iPad and Mac, full height on iPhone), from chat, Deck, Search, pins, Inbox and canvases. Close returns to the same
  place; reopening a thread keeps its reading position for the app session.
- **Settings › About** shows Version, Build and Platform read from the installed app.
- **Mac build 5 includes Mac build 4** (clickable section bar, sized Tabs sheet, stacked launchers with logos, app text
  size). See [docs/mac.md](docs/mac.md).
- Not checked against a live Tower yet: naplet interaction, task-tree writes and board rename were tested on sample
  data in the simulator. Push notifications are still not turned on.

Canvas editing and the Mac revision (iPhone/iPad build 16, Mac build 3):

- **Create and edit canvases.** "+" on Deck's Canvas card makes a new board. On canvases you can manage, the pencil
  button lets you rename the board, add documents, tasks, conversations, HTML or board files and other canvases, drag
  items to move them, drag a corner to resize and remove items (with a confirmation). If someone else changed the board
  first, nothing is saved; the board refreshes and says so. Drawing tools and Excalidraw editing are not included yet.
  Same screens on iPhone, iPad and Mac.
- **Mac (build 3 includes everything from Mac build 2):** document comments anchored to selected text, white document
  paper with a right-hand comment column, image and file paste into content fields, a persistent top section bar,
  signed-browser links everywhere and a spatial Deck with Apps and My Agents. See [docs/mac.md](docs/mac.md).
- Push notifications are **not** turned on: build 16 contains only the app-side groundwork (payload, tap route and
  signed registration, with no Apple push entitlement and no Tower sender).

Security notes:

- Identity import is explicit. The app never searches for, reads or exports keys from other apps or
  the browser.
- Its Keychain service is `studio.otherstuff.ambulando.native.identity-vault.v1`.
- Only HTTPS origins are accepted, and redirects are refused.
- Public profiles are read, never written, from the web app's three public relays (relay.primal.net, nos.lol,
  purplepag.es) for the people your workspace shows, and each is checked against its author's signature. Pictures are
  fetched from the HTTPS address in the profile without any login, cookie or Tower data, refusing local addresses,
  large files (over 5 MB) and non-images. Up to three redirects are followed, each to an address that passes the same
  check (Blossom servers redirect every picture to their CDN). The relays and picture hosts can see your network address, as with the web
  app. Settings › Nostr profiles turns both off.
- `.fips` endpoints are refused rather than replaced with HTTPS.
- The in-app browser keeps website data in its own store, separate from the HTML-artefact view, and answers `window.nostr`
  only for the top frame of the HTTPS page shown in the tab (see architecture §4.9).
- Every request carries a fresh NIP-98 event over the exact URL and body bytes.
- Chat sends carry a kind 33358 signature over the exact (trimmed) message body. The request is frozen
  once signed and reused for every retry under the same `client_request_id`, so Tower replays instead
  of duplicating. Messages written while locked are signed only after you unlock.
- *Refresh while locked* (off by default) is the only way the app signs without the PIN, and only for GET requests to
  the pinned Tower and workspaces. It is not a cryptographically limited key; see architecture §6.
- Sample-data mode (`-AmbulandoUITestFixture`) exists only in Debug builds. It uses a throwaway key
  generated on the device and an in-process stand-in for Tower, and is labelled on every screen.

## Build and test

```sh
# Core tests on the Mac (no backend, public NIP-19 test key only)
swift test --package-path AmbulandoCore --scratch-path build/core

# Core tests on an iOS simulator
(cd AmbulandoCore && xcodebuild -skipPackagePluginValidation -scheme AmbulandoCore \
  -destination 'platform=iOS Simulator,name=<simulator>' -derivedDataPath ../build/DerivedDataCore test)

# Isolated unattended sample apps (see docs/test-apps.md)
./scripts/test-app.py mac --reset
./scripts/test-app.py iphone --reset

# Normal app for the simulator (production authentication)
xcodebuild -skipPackagePluginValidation -project Ambulando.xcodeproj -scheme Ambulando -configuration Debug \
  -destination 'platform=iOS Simulator,name=<simulator>' -derivedDataPath build/DerivedData build

# Chat and WP4 UI automation on the simulator (local sample data, labelled in the app; not a live Tower)
xcodebuild -skipPackagePluginValidation -project Ambulando.xcodeproj -scheme Ambulando \
  -destination 'platform=iOS Simulator,name=<simulator>' -derivedDataPath build/dd test

# Mac app: build (Release, arm64 + x86_64), sign, install to /Applications and open; --package also writes a ZIP.
# Needs Xcode and bun (docs/mac.md). Its regression tests use stub tools and install nothing.
scripts/mac-install.sh  # everyday Mac update, see docs/mac.md for universal builds
zsh scripts/tests/mac-install-test.sh

# Opt-in live checks (public descriptor + a signed discovery call made with the public test key)
AMBULANDO_LIVE_ORIGIN=https://<tower> swift test --package-path AmbulandoCore --scratch-path build/core --filter WhenConfigured
```

`-skipPackagePluginValidation` is needed for command-line builds because the pinned
`swift-secp256k1` 0.23.2 package (also used by NoteToSelf) runs a build-tool plugin. Do not commit
signing teams, provisioning profiles, device identifiers or build output. Keep run evidence in the
ignored `tmp/` directory or on the Flight Deck task.

The brand artwork in `Ambulando/Assets.xcassets` retains its private provenance.
`passage-app.png` and `passage-512.png` remain byte-identical copies from `sol/public/ambulando`.
The iOS app icon (build 34) uses the approved dark navy artwork, proportionally resized with
`sips -z 1024 1024 <approved-square.png> --out Ambulando/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`.
It is opaque and full bleed. The catalog selects this single universal iOS master for both light and dark
appearances; there are no appearance-specific or alternate iOS icons. Xcode generates the required device sizes.
The separate Mac icon sizes (`AppIcon-mac-*.png`) retain the earlier white-backed artwork inside the standard
macOS rounded tile. Do not regenerate them from the iOS master: `scripts/mac-icon.swift` is a separate Mac
artwork workflow and must receive the intended Mac source explicitly.


## HTTPS agent setup

Agents → Connect agents uses authorized typed Autopilot connections stored in the
selected workspace. Choose an installation when several exist; for a first
connection enter its root HTTPS address in the sheet. The client verifies the
registered workspace/app and fresh owner health/agent reads before Add selected
agents saves public connection/agent records through existing typed commands.
Stored installation identities are pinned; retries reuse Tower's deduplication.
No Tower environment change or public Autopilot advertisement is required.
Optional descriptor hints are used only without a stored or explicit target.

AP subscription onboarding and workspace-key registration do not automatically
create the reverse typed Autopilot connection. An address is needed once when
that record is absent. Legacy launcher URLs are not proof of installation
identity, and setup does not create apps or change delegation. Owner/delegation,
resource and instructor permissions still apply. Selected FIPS remains
fail-closed; native FIPS is still unsupported. iPhone and Mac share this sheet;
Android is deferred. Local fixtures/builds do not establish live acceptance.

### Fast local verification

Run `scripts/ambulando-verify` from this checkout, or invoke it by absolute path
from another Ambulando checkout. It asks that checkout's `scripts/verify-fast
--workload` which tests will run. Full runs share one host slot. Explicit
`--full`, unknown selectors and failed probes also use the slot. Use
`--report` to inspect local queue times and results. Direct invocations of
`scripts/verify-fast` do not participate in the queue.

For Swift, inspect the proposed command with `scripts/verify-fast --dry-run`.
The selector combines mapped leaf sources and matching XCTest cases across
tracked and untracked changes against HEAD. Unknown inputs, empty selections
and incomplete XCTest results run the whole core suite. Use `--full` before
delivery. Run `python3 scripts/test-host-verify.py` to check selection and
queue behaviour after editing the maps.

The AmbulandoMemo pilot isolates BoundedMemo in a dependency-free Swift
target. AmbulandoCore keeps the public type alias. To measure invalidation,
run `swift build --package-path AmbulandoCore --target AmbulandoMemo` twice,
then build the core after a consumer edit and check whether the compiler
recompiled AmbulandoMemo.

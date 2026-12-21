# Mac content screens: Tasks, Files and Docs tables, composer, task and file screens (Mac build 165)

The Mac app presents the three content lists as tables and gives tasks and generic files their own screens. The
designs come from the UX lab (`andymdavid/ambulando-swift` @ `db8c30a`, Phases 5 and 6) and were **ported by reading**
onto the current app, not merged: the lab is based on a much older commit. iPhone and iPad are untouched: every new
view lives in `#if os(macOS)` blocks and the shared lists keep their previous branches.

## What each screen does

- **Tasks table** (`MacTaskList.swift`): search (title, description, channel, assignee), Sort (Updated default, Size,
  Title), Group (Status default, Size, Assignee, Channel, None), both remembered per workspace and account. Group rows fold
  (and carry a + that starts a task in that group's status), rows show Status, Assignee, Size, Channel and Updated and drop
  columns (Updated, Channel, Assignee, Status, then Size) before the title loses its room; large text scales the columns.
  Ticking tasks shows a bar with Status, Assignee, Size, Board actions (Done, Blocked, Ready, Today, default agent) and
  Archive. The List/Board switch and the board are unchanged. The ••• and right-click menus offer Open, Edit, Status,
  Assignee, Size, Add subtask, Select and Archive.
  - Bulk and row writes reuse the existing intents: `taskState`, version-checked `taskPatch` (Size is the wire field
    `priority`) and `taskAssign`, and the board's `taskBoardChange` for Done/Blocked/Ready/Today/Archive. Failures are
    counted per task, those tasks stay ticked, and pending/failed lines show as before. Archive always asks first.
    **Ready** still needs the per-device default agent; without one it makes no write. Today keeps its date semantics.
  - Drag/manual ordering is not offered: Tower keeps no task order and an order kept on one Mac would not be shared.
- **New task** (`MacTaskComposer.swift`): a compact composer (title, description with pasted files and mentions, chips for
  Status, Size, Assignee and Channel, Create more, ⌘↵). It writes exactly the previous sheet's `taskCreate` payload,
  including `metadata.parent_task_id` for Add subtask, and queues while locked. A typed title survives Cancel until quit.
- **Task screen** (`MacTaskDetail.swift`): title and description are edited in place with the same version-checked
  `taskPatch`; properties (Status, Size, Assignee, Channel, creator, dates) sit in a rail at 900pt and wider and in a grid
  under the title when narrower. Subtasks keep the shared relationship-cache view (partial/unavailable notes, cycle guard,
  refresh, parent link, add subtask), assignment keeps the searchable picker, and comments keep mentions, pasted files and
  unsent lines, now oldest first with the composer last. The Edit sheet and its identifiers remain on iPhone/iPad.
- **Files table** (`MacFileList.swift`): search, Sort (Updated, Name, Size, Kind), Group (Channel, Kind, None), folders
  first and opened in place, uploads in flight, ••• with Open, Quick Look, Download and Copy reference. No bulk actions:
  Tower has no file archive/move/rename.
- **File screen** (`MacFileDetail.swift`): only the generic-file branch of `FileDetailView`. Goals, whiteboards and HTML
  artefacts still route to their own native screens first, and the "original file" export sheet keeps the old list.
  Download (checked copy in Downloads, 120 s deadline, cancellable), Quick Look, Save As, Open in Default App, Share and
  Copy reference are kept.
  Leaving Mac file details cancels the inline preview and clears its spinner. Returning reads the local
  record again and retries an eligible uncached preview, even for the same revision. An old result cannot
  replace the new preview or dismiss its spinner.
  On Mac, chat preview and Files both check Blossom status for the displayed file version in the background.
  Publish to Blossom asks before making those bytes anonymously downloadable. The signed request names
  the selected version and sends no file bytes. If identical bytes are already public, Copy Blossom link
  uses the server URL directly. Properties checks again on reopen, so revoked links disappear when the
  bytes are private again. After an uncertain result, retry checks status before offering another confirmation.
  This action requires a connection and is unavailable for encrypted workspaces.
- **Docs table** (`MacDocList.swift`): the same mixed list of documents and whiteboard/HTML artefacts as before (type
  filter, New menu, "Unsaved edits" pill, Creating rows, pins), with search, Sort (Updated, Title), Group (None, Channel,
  Updated). No bulk or archive actions: there is no existing archive write for them. The document editor is untouched.

## Inline file preview limits

The preview draws images (downsampled to 2,400 px), PDFs and text/code/CSV/JSON only. Files over 25 MB are never decoded
(Download, Save As and Open remain), text shows at most the first 256 KB / 2,000 lines verbatim (never interpreted as
markup) with line numbers, binary data under a text name is refused, and nothing is drawn while the app is locked. The file
is fetched through the same checked, deadline-bound route as Download and the fetch is cancelled when the screen closes.
Other kinds show "No inline preview" with the Download and Open fallbacks.

## Not done / follow-ups

- Crumb row navigation, board lanes and drag reorder from the lab were skipped by decision; the shell's back navigation is
  unchanged.
- Web and iPhone have their own implementations; Android has its own table (see its repository). Docs/Files bulk archive
  is a platform gap, not implemented anywhere.
- iPhone builds were not run for this change (no simulator runtime); the shared files were only type-checked through the
  Mac target.

## Mac HTML review comments

Right-click an element and choose **Add comment**. Comments and replies grow with wrapped lines and Return
through seven lines, then scroll inside the editor. Drag the grip below the field down to expand it or up to
shrink it. Double-click the grip to restore automatic sizing. Command-Return posts the draft.

Paste a screenshot to upload it through the existing private channel storage path. The chat thumbnail's ×
removes its storage reference from the draft. Retry or remove failed uploads before posting. A failed post
keeps the draft and request ID. Reopen the same element on the same revision to resume it. Replies use
the parent comment ID. Posted images open through the authenticated image viewer.

Run the AppKit sizing check in `scripts/tests/mac-composer-measurement.swift` and
`swift test --package-path AmbulandoCore --filter 'ComposerUploadTests|FileCommentsTests'`.
For a window check, wrap a long paragraph by narrowing the sidebar, insert trailing newlines, resize in
both directions, paste two screenshots and remove one. Post, reopen the revision and verify the retained
image and highlighted element.

## Validation

- `-AmbulandoMacContentScreensCheck` (Test app, `-AmbulandoMacThreadRegression -AmbulandoUITestFixture
  -AmbulandoFixtureArtefacts`) drives the real window: AX presses on rows, tick boxes, group folds and sort labels; the
  archive confirmation and its write; the composer; inline title/description edits through the native field editor; the
  rail/grid switch on resize; file download byte-for-byte; and the mixed Docs list. It also checks the pure sort, group and
  search logic and the version-checked intents, and emits light/dark/narrow/175% snapshots.
- `python3 -I scripts/tests/visual-foundations-contrast.py` covers the new row, hover, selected and badge pairs.
- This uses the synthetic in-process Tower. It is not a live-account or MacBook install check.

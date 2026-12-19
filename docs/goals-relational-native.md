# Native Goals storage

`GoalsService` is the application repository for the personal Goals controller,
mention search, editing and discussion reference resolution. SQL and the shared
wire specification belong to [shared/goals-relational](../shared/goals-relational/).
The native client signs requests as the connected user. It never receives an app
signing key or installs schema/policies.

The generic NStack `native-v1/status` operation controls storage selection. Before
activation, the retained File implementation remains available. An active server
authority selects normalized SQL. A frozen authority refuses changes and preserves
the last verified content. `goals_authority` records application migration
provenance; it cannot independently select a canonical writer. Source Files and
their immutable versions remain retained after activation.

`GoalsRelationalRepository` reads authority provenance, goals, checkpoints and
associations using the same server generation across every table/page and a final
verification query. A generation conflict restarts the whole snapshot, up to three
attempts. No partial list becomes the cached snapshot. The row adapter verifies
workspace, channel, owner, parent identities, positive revisions and complete child
ordering before materializing the app model. Known facts come from normalized
columns; unknown extensions survive at all three levels.

The original File UUID remains `GoalDocument.id` and the identity used by saved
`mention:file` tokens, URLs and `goal_file_id` associations. SQL-created goals use
the same UUID identity convention without creating a new canonical File body.
The compatibility `FileRecord` shell has no storage object or File version.
`GoalDocument.storage` distinguishes SQL revisions from immutable File version
UUIDs, including after encrypted cache restoration. Chat association record IDs
remain thread UUIDs, distinct from channel/root-message mention syntax.

Each save sends a parent CAS, normalized child changes and append-only normalized
history together in one atomic batch. Newly added references are checked through
their own typed record routes. Existing unavailable references remain intact; a
link never grants access. A stale parent refuses the save and asks for refresh.
Focus reorder retains its existing explicit partial-progress reporting across
separate goal saves.

Before sending, the exact mutation body (including operation UUID, generated Goal
UUID and full draft) is sealed in the existing identity/backend/app/workspace cache
boundary. An ambiguous response retries only that exact request. Recovery after
relaunch replays the same operation; an unchanged create form receives the original
created UUID. A different intent waits for recovery and refresh. Per-service save
serialization prevents simultaneous UI saves overwriting the pending slot. Pending
requests remain sealed across channel revocation so restored access can reconcile
an uncertain commit; they do not confer permission to replay.

The persistent authority stamp prevents a missing namespace or transport outage
from restoring legacy write authority after an observed cutover. Cached content
is read-only evidence, never a write grant. Known access removal invalidates the
affected channel's display cache; transient failures retain it. Existing signer,
runtime, backend-owner, app and workspace cache guards remain in force.

Validation lives in `GoalsRelationalTests` plus the existing Goal format, edits,
wire, mention, discussion, focus and encrypted-cache suites. Backend activation,
exact source migration and rollback reconciliation are managed separately; a
successful fixture test or local Mac build does not establish live activation or
installation on a user's Mac.

## Mac workspace plan and checkpoint promotion

Tree and Split start with all readable goals, including read-only archived goals. Selection highlights a goal.
**Focus selection** limits the board to its connected component. **Fit all** clears focus, collapse,
pan and zoom. Saved coordinates and links belong to one channel. The board offsets channels for
display only. Use **Edit → Children → Link existing** on multiple parents to share a goal. A
dashed line shows containment. Arrows record prerequisites independently. Work can be underway
with unfinished predecessors. Completion still requires every upstream goal to be complete.

File cutover retains the original IDs, checkpoints and associations. It does not turn checkpoints
into goals. For a relational goal, expand a checkpoint in **Edit plan** and choose **Promote to
predecessor**. Review the new child and dependency, adjust links, then save. The source retains
the checkpoint and records its target in `goal_tree_v1.checkpoint_goal_ids`. Mapped checkpoints
leave the active checklist. Promotion uses DNS UUIDv5 with the UTF-8 name
`ambulando:checkpoint:v1:<workspace>:<channel>:<goal>:<checkpoint>`. UUIDs are lowercase and
the original checkpoint ID is case sensitive. Never infer a chain from checkpoint order.

**Import plan** reads local JSON up to 1 MiB. The Mac uses the selected goal’s relational
channel or the current personal Goals channel. Without a selection in workspace Goals,
it uses the sole relational channel. If the selection is ineligible or several destinations
remain, choose one channel for the whole plan. Review the summary and click Import. The importer
creates only new goals. Names, aliases and checkpoints never select or change existing records.
Closing discards the preview. Import rechecks the snapshot and submits one signed batch under
the user's existing access. A retired ID blocks the whole batch. Refresh after a conflict.
A File-only channel needs separately authorized relational cutover before these actions are available.

The `ambulando.goal-plan.v1` JSON object contains `schema`, a source File UUID in `file`, and
1–500 `nodes`. Each node supplies a stable string `id`, `name`, string array `aliases`, tree
`status`, numeric `x` and `y`, Boolean `deliverable` and a `predecessors` array of node IDs.
The importer records DNS UUIDv5 of `ambulando:whiteboard:v1:<workspace>:<channel>:<file>:<node>`
as both the new goal ID and `goal_tree_v1.whiteboard_source_id`. It retains the original
File and element IDs, supplied version and SHA-256, and board coordinates. Repeating the same import preserves subsequent edits.
This is a one-time import. Later changes to already imported nodes require explicit edits.

## Mac Goal Tree editing and deletion

Tree and Split use the card detail route. The board interprets a short click
on mouse-up with the same transform and path used to draw the card or link.
When strokes overlap, choose the relationship before editing. Moving either
endpoint stages one change against the opening revisions. Parent and
prerequisite cycles are checked independently. The server checks write access
on the whole batch, including endpoints whose content stays the same.

Delete requires active relational storage and the current goal revision.
Unlink parents, children and prerequisites first, including archived rows.
A promoted checkpoint also blocks deletion. Archive remains reversible.
Deletion records a timestamp on the goal and its new history revision.
It reserves the UUID and retains checkpoints, associations and linked work.
The current list and direct reference readers exclude retired goals. File
storage does not support this operation.

Link creation and deletion rely on participating writers checking the same
goal revisions in one batch. A partial plan import that links an existing
goal advances that endpoint's revision without changing its content.
Previously installed writers that bypass these checks cannot be fenced by
the client alone.

# Editing and recovering documents

Mac, iPhone and iPad open existing documents in View by default; Settings can explicitly choose Edit. View does not acquire an editing lease. Archived documents and unsupported stored formats remain in the reader. Tower enforces edit permissions and leases; a denied lease makes the editor read only. Selecting text exposes a floating comment icon at the right of the editor, beside the last visible selected line. The 44-point action stays within the keyboard-visible viewport and follows scrolling and resizing; showing or clearing it adds no layout space. It works by touch on iPhone/iPad and by pointer or Option–Command–M on Mac. Escape dismisses it; a cleared, invalid or offscreen selection hides it. Mac and iPhone reading modes also offer a native selection comment icon, including Markdown table headers and cells. The iPhone action floats above the page so short cells retain a full 44-point touch target. It captures the selection before native focus changes and saves only when the person requests a comment, then binds the anchor to the saved version. Actor tagging and comment submission use the existing composer and durable write queue.

On Mac, editing authority, pending-save and last-sync messages, saved versions, takeover and recovery actions live
above Comments in the right panel. The panel collapses to a thin comment rail; its status icon exposes the current
save/error state by tooltip and accessibility label and opens the full controls. A selection comment opens the panel.
Collapsing the panel deliberately widens the page; selecting or clearing text does not change panel width or layout.
iPhone/iPad retain their compact status and comments sheet. The iOS sheet observes the captured anchor before its
first presentation, so the composer immediately shows the selected quote.

Edit first checks edit access (inspection and lease) before the editor appears. A known 403 keeps the reader read only; a transport failure still opens the durable offline draft flow. If the check is held for more than a moment, the reader says so and offers Cancel. It also shows this device's unsaved draft as read-only text with Copy. Cancel and navigation close the opening editor, so a lease that arrives late is released and never becomes editing authority. Editing before the check answers is not offered: the edit protocol (lease or concurrent) is chosen by that check.

Active native editors checkpoint changed documents every minute. Local SQLite drafts remain durable while offline. An authorized person can explicitly take over from another person or device; Tower checks write access rather than client-side holder identity. The existing `document_edit_session_v1` contract controls explicit takeover: preserve local divergent work as a typed Tower recovery, acquire against the observed lease, and load the latest canonical body and title. If the other lease has expired, the same explicit action starts a fresh session using the existing acquire contract. A superseded editor never regains authority through autosave.

When another editor holds authority, use **Take over editing…** and confirm preservation
of the current local draft before loading the latest cloud version. This is an explicit
action; merely opening View does not reserve authority. A protocol-unaware server,
permission denial, changed observed lease or failed recovery must be reported rather
than treated as a reason to wait indefinitely or silently force a save.

For agents, the supported route is the signed typed Tower API, within the authorized
workspace and document. There is no takeover subcommand in the current Flight Deck CLI.
Inspect `GET /api/v4/flightdeck-pg/workspaces/:workspaceId/edit-leases?entity_type=document&entity_id=:docId`.
Require `document_edit_protocol: "document_edit_session_v1"`. Preserve divergent local
work through the existing recovery-body save (`base_available: false`) and require
its recovery acknowledgement before proceeding. Then explicitly POST
`/api/v4/flightdeck-pg/workspaces/:workspaceId/edit-leases/acquire` with:

```json
{
  "entity_type": "document",
  "entity_id": "<document UUID>",
  "ttl_seconds": 120,
  "document_edit_protocol": "document_edit_session_v1",
  "editor_session_id": "<fresh UUID>",
  "takeover": true,
  "expected_lease_id": "<last inspected active lease UUID>"
}
```

Require the protocol/session acknowledgement; independently fetch and verify the latest
body, title and version before editing. Save through the existing canonical document
body pipeline using that base and the new lease token. If the lease has expired,
inspect again and acquire a fresh session normally. On an authority rejection, retain
the draft and request a new explicit decision; never automatically steal authority
back. On 403 or unavailable protocol, report the exact permission/activation blocker.
Do not modify live documents or select a target from a mere checkout complaint.

On a materialised head change, foreground return, reconnect and before saving, the editor checks the latest saved head. The working copy stays open and a newer version offers explicit review. See [preserved drafts and three-way merge](document-reconciliation.md). Meaningful differences are exact title differences or semantic document differences: text (including whitespace and deletions), marks, attributes, node order and unknown content fields count; JSON object-key order and generated Markdown/block fields of a rich document do not. No character-count threshold decides whether work matters. Automatic merge requires a verified retained common base and explicit resolution of overlaps. Accept latest retains the replaced draft locally; legacy takeover still requires Tower recovery acknowledgement before retiring its matching local draft. An offline failure leaves the page and local draft intact.

A small saved-versions icon opens latest and previous snapshots. Keeping a previous snapshot uses Tower's recovery promotion command with the reviewed head row version, body hash and valid lease. A stale choice fails and retains both versions; reopening refreshes the choice. Dismiss targets only the selected recovery and leaves canonical content and stored recovery bytes intact. Closing or keeping latest leaves previous versions recoverable. The chooser previews stored text without computing diffs or modifying stored bytes.

Recovery commands live in `DocumentSaver`; canonical responses materialise into SQLite, and the views observe the store. No Tower route or schema changes are required. Web retains its existing recovery/promote/discard flow and save cadence. Android is unchanged. Background-suspended iOS cannot guarantee minute checkpoints; physical device and real-account acceptance must be reported separately from fixture and API checks.


The isolated geometry regression uses the built native editor in macOS WebKit:

```sh
scripts/build-board-editor.sh
swiftc -parse-as-library scripts/tests/document-comment-webkit.swift -o /tmp/document-comment-check
/tmp/document-comment-check "$PWD/BoardEditor/dist"
```

It checks repeated selection/clear/type without document or scroll movement, exact anchor capture before focus changes,
scroll visibility, window resizing, keyboard viewport bounds and snapshot/reopen. `DocumentInlineUITests` checks actual
iPhone touch selection, keyboard bounds, stable native toolbar/editor frames, anchored comments/replies and relaunch.
The isolated Mac document workflow checks stable native toolbar/page geometry and the existing save/comment/recovery pipeline.
These sample checks do not establish installed-device or authenticated live acceptance.


## Active and resolved comment threads (iPhone/iPad 94, Mac 89)

Comments defaults to Active. Resolve removes the root card and its replies from
that view while retaining the quote, source anchor and reply records. Choose
Resolved to inspect the thread and Reopen to return it to Active. The existing
version-checked Tower status route and durable native write queue synchronize the
change; resolution never deletes a comment. A new selection comment returns to
Active. A status update for one thread does not clear an unrelated composer draft.
Markdown reader table spans retain cell source lines, including formatted text
and links. Native selection remains within a single text span; complex cells and
cross-block selections retain the documented limitations. Android is deferred.

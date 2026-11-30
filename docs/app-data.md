# Generic App Data (NStack v5) for personal state

Some workspaces serve a few personal families through the generic NStack App Data v5 routes
(`/api/v5/workspaces/{workspace}/apps/{app npub}/…`, contract: tower `docs/contract/app-data-v5.md`) instead of the
typed Flight Deck PG routes. The Mac and iPhone clients support both, per workspace and per family. The original
workspace stays 100% typed and is never sent a generic request.

## Families

| Family (`AppDataFamily`) | Table | Used by the app for |
| --- | --- | --- |
| `personal_pin` | `personal_pins` | pin / unpin / reorder |
| `resource_view_state` | `resource_view_states` | read positions (viewed watermark) |
| `scope_order` | `scope_orders` | personal scope order |
| `feed_subscription`, `feed_item_state` | `feed_subscriptions`, `feed_item_states` | serializer and request layer only (no native feed UI) |

Everything else (tasks, documents, files, chat, notifications, …) is typed. `personal_wapp` has no generic declaration in the
released manifest and stays typed. Declarations in `AppDataSchema.swift` are compared with the released manifest artefact
(`Fixtures/app-data-manifest-v5.1.json`) by `AppDataSchemaTests`; serializers, derived ids, request bytes and planning rules are
replayed against the reference JS implementation's output (`Fixtures/app-data-parity-v1.json`, `AppDataParityTests`).

## Capability negotiation (`AppDataCapabilities`)

A family is generic for a boundary (Tower origin + signer + app + workspace) only when **both** hold:

1. the Tower origin was opted in on this device (Settings → App Data (advanced) → "Use App Data on this Tower", the
   `AmbulandoAppDataOrigins` default, or the `-AmbulandoAppDataOrigin <https origin>` launch argument); and
2. the workspace answers the family's table: a one-row `POST …/tables/{table}/query` returns 200.

A Tower that was never opted in is typed with no request at all (no probes). The neutral 404 means "not served generically" and
leaves the family typed. Unknown outcomes (auth, 5xx, transport) prove nothing: the previous decision stands and the probe is
retried after 30 s; results are otherwise cached for 10 minutes. Decisions are per workspace id, so a copy of a workspace on the
same Tower, signer and app never inherits its sibling's decision.

Once a family has served generically for a boundary (remembered across launches), it can never fall back to typed: if it later
disappears the family is **suspended** — cached rows stay readable, reads fail without wiping caches, and queued writes are held
(`retrying`, code `app_data_suspended`) instead of forking authority into the typed table.

## Reads and writes

* Pins, scope order and read positions are read through keyset query pages (200 rows, opaque `after`, one restart on a stale
  cursor, never truncated) and projected into the same typed records the UI already consumes. Tombstones are deletions.
* Read positions keep the typed `GET /resource-view-states` as the source of server-computed activity and attention counters; the
  generic watermark is overlaid and the larger value wins (the watermark never moves backwards).
* Writes use the existing durable queue. Each is a CAS (`expected_row_version`, decimal string) with an idempotent client mutation id:
  a lost response is resent unchanged and answered from its receipt; a reused id with a different body is a hard 409.
  * Pin: a conflict that already shows the wanted state is done; otherwise the newer state is kept and the user is asked to repeat the
    action. An existing row under a different id (for example copied from the typed workspace) is found by its natural key and updated.
    Files cannot be pinned generically (the released enum has no `file`): the write fails locally with `pin_type_unsupported`.
  * Reorder: one atomic `batch` carrying every moved position; stale target/anchor versions keep the latest order. Servers without the
    batch route get the same updates as individual CAS writes.
  * Read position: insert-or-advance of a monotonic watermark. Needs the resource's scope, channel and activity version from the local
    cache; an unknown resource is skipped and re-sent on its next view.
  * Scope order: read row and version, one CAS write; a conflict stores the other session's order and asks the user to move again.
* Status handling: 402 is a hosting block (permanent, user-facing); 404 is neutral (missing, denied and not-yours look alike); 409 is a
  CAS conflict (current row returned) or a named refusal; 413 `snapshot_limit` / `row_too_large` and 429 are surfaced, never worked
  around by trimming.

## Recovery primitives

`AppDataClient.sync(cursor:)` drives the bounded snapshot then delta protocol: a snapshot is returned only when complete (so a
half-read snapshot never replaces a cache), deltas carry upserts and tombstones keyed by owner and id, `access_changed` and
`reset_required` throw `resetRequired` (drop the generic cache and start over), and `snapshot_limit` (2,000 rows / 8 MB) is thrown so
callers fall back to `readAll`. Runtime refreshes currently use `readAll`; nothing persists a sync cursor yet.

## Isolation

The signed route allow-list (`TowerOrigin.url`) admits only `sync`, `batch`, `tables/<known table>/query` and
`tables/<known table>/rows/<key>` under a valid workspace UUID and app npub; manifest and registration routes are never signed by the
app. Queues, stores, caches and capability decisions are keyed by the full boundary, so two Towers sharing a signer, or two workspaces
sharing a Tower, signer and app, never share a decision, key, queue or cursor (`AppDataWriteTests`, `AppDataCapabilityTests`,
`WorkspaceSiblingIsolationTests`).

## Known limits

* No event-stream wakeup for generic row changes: another device's pin or order change appears on the next refresh.
* Server-side typed readers (notification badges, attention) do not see generic read positions.
* No advertised capability route exists: negotiation uses the opt-in plus table probe described above.

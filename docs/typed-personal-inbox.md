# Personal Inbox on a typed workspace (Mac)

Existing (typed) workspaces keep their IDs, data and typed API. They cannot use the core Inbox: core resources,
`app-member-private-child.v1` and exact installation need a core workspace, and no typed-to-core conversion exists. The typed
Inbox uses only existing typed contracts: a private typed channel, explicit channel grants and an additive typed App Data
manifest. NStack gains no endpoint, table or type. The contract is Android's `docs/typed-personal-inbox.md` (Android main
`6f716b1a` and later); this document records what the Mac client does with it. **Not live** until the two gates at the end are
passed by their owners.

## What the Mac does

- **Bundled manifest.** `ambulando-typed-inbox-v1.json` (copied from Android's `core/src/main/resources/app-schema/`) is loaded by
  `TypedInboxPackage`. Every profile's digest is recomputed over its canonical manifest, and version 3 must be exactly
  `45e24eef…900ab` over installed version 2 `a1372dc9…c2bf`, pinned in code. An unknown installed state is never extended.
- **Space.** `TypedInboxSpace` finds the Inbox channel by owner metadata only (`system_key = ambulando.inbox`, `personal_inbox.owner_npub`),
  never by name. Before every use it reads the grants and refuses the channel unless exactly the owner
  `{channel.read, channel.write, channel.manage, channel.grants.read, channel.grants.manage}` and at most one workspace agent holding
  `{channel.read, comment.create, channel.grants.read}` can reach it. A group, a third person, a widened bundle (including the superseded
  two-permission agent bundle) or an unreadable grant list is refused and never repaired for anyone but those two principals. The shared
  scope is named "Inbox" (or "Inbox (suffix)" when another member holds that name).
- **Tables.** `TypedInboxTables` reads and writes the seven Inbox tables with `x-nstack-app-data-manifest-version: 3`. Typed tables have no
  filterable `container_id`, so rows are listed unfiltered and narrowed on the client. A write is sent exactly as planned
  (canonical JSON), so one mutation id always has the same bytes and a lost answer is answered from Tower's receipt.
- **Engine.** `TypedPersonalInboxEngine` shares the local store, the durable outbox and the cards with the core engine. The local channel
  key is the stable per-owner id, so captures queued before the real channel exists survive; rows from Tower are re-keyed on the way in.
  - *Capture* = a typed chat message (idempotent by the operation id) then its `capture_items` row (idempotent by mutation id).
  - *Selection* = one atomic claim batch (immutable selection, unique per capture and generation, plus a `pending` handoff, storing the
    signed instruction), the destination message re-using that stored signature (idempotent by the operation id), then one atomic finish
    batch (handoff `confirmed`, capture `processed`). Every boundary resumes forward from the same operation id; a repeat after
    completion changes nothing.
  - *Permanent refusal* of the destination (4xx other than 408/425/429) records a `failed` handoff and bumps the capture's generation so
    the capture is not blocked. Transient failures keep the outbox item `uncertain` and retry with the same bytes.
  - *Two devices*: the loser of a claim race gets `capture_already_processed`, its outbox item clears, and nothing is sent twice.
  - A capture sent with no Chief of Staff keeps its exact body; a later assignment writes no message and no capture row.
  - The Chief of Staff is the single Settings assignment. There is no picker. Typed Connect only pins the Autopilot runtime on the
    owner's binding for the agent Settings assigned, and only when the assignment carries no runtime.
- **Approval.** `TypedInboxApproval` is the only place a client with a manifest base is built. The owner label only decides whether the
  review is offered; Tower (`workspace.manage`) decides authority. The review sheet shows what version 3 adds, keeps and permits with the
  full checksum. Opening and cancelling it contacts nothing. One confirmation runs `PUT …/manifest`, requires Tower to return exactly the
  bundled digest, `POST …/manifest/approve` for that version, then reads the installation back and requires exactly profile 3 with all
  seven tables active and verified before any Inbox write. A checksum mismatch, a changed installed base (`manifest_conflict`), a
  non-manager (404) or a failed read-back approves nothing and leaves captures and the outbox untouched. The transport flag admits exactly
  `{base}/manifest` and `{base}/manifest/approve` for one workspace and one application; every ordinary client refuses both. Tier-2 broker
  delegation is not used (it matches domain, user and session, not an exact schema).
- **Until approved.** `TypedInboxInstallation` remembers only a verified approved profile, per full boundary. Without it the engine
  reads and writes nothing, and captures and choices stay queued exactly as saved, then drain with the same operation ids after approval,
  also offscreen (foreground, network return, completed catch-up).
- **Navigation and Deck.** The typed Inbox channel and its scope are hidden from the sidebar (a scope is hidden only when it holds nothing
  but typed Inbox channels) and the channel's conversations are excluded from Deck activity and recent channels.
- **Notices.** `PersonalInboxAvailability` carries the same four notices as Android (typed workspace, connection unverified, schema update
  needed, app update needed) and `notice(for:)` maps a live typed installation state to its notice.

## Cross-feature compatibility

Mac and iPhone use the same two GETs. The first identifies storage. The second selects the reviewed read profile
and must repeat the discovered storage version and SHA-256, even when another storage pair would also allow that reader.
Both responses must identify Ambulando and App Data v5. The selected manifest version and digest must match the bundle,
the verified `read_profile` must name the requested header and version, and every required table must have exactly one
active verified binding. A changed signer or expired workspace lease invalidates discovery. Switching focus alone leaves
enabled workspaces running.

The Deck uses generic read 2 through `AppDataCompatibility.production`. Typed Inbox reads 3 on its own manifest and on
the reviewed Chief of Staff successors 4 and 5. An unknown successor stops at discovery and a confirmed unsupported
installation clears the remembered Inbox approval for that boundary. A transport failure preserves offline evidence.
No discovery result changes an existing outbox operation.

The shipped projections relevant to a successor have these canonical manifest digests.

| Reader | Version | SHA-256 |
| --- | --- | --- |
| Generic | 2 | `a1372dc90a9ed00d504ca2f10c523891851beab08f3e412bf9bdfad08464c2bf` |
| Typed Inbox | 3 | `45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab` |
| Chief of Staff | 5 | `088ba18c34087c594741212f2fc410a7da47decceb75d54f10b76b9ed7837abd` |

To review a successor, obtain the final numbered storage manifest and its canonical SHA-256 from the release inventory.
Verify the server projections against the shipped read manifests and the exact approved predecessor. Review the generic
pair, the Inbox successor map and the Chief reader independently. An Inbox mapping names the exact storage pair and the
existing read-3 pair. A test-only mapping exercises the verifier without adding an installation offer or a production pair.
Any transition for existing writes requires separate retry review. The unnumbered Routines declaration supplies no release pin.

## Evidence

- `TypedInbox*Tests` and `TypedPersonalInboxEngineTests` (AmbulandoCoreTests): package digest and tamper refusal, every space refusal,
  tables client headers, approval abort cases and route allowlist, engine boundaries (lost replies, crashes, two devices, permanent
  refusal, retry, pre-assignment capture, reassignment), the offscreen lifecycle drain, navigation and Deck exclusion. These run against an
  in-process typed Tower fake with Tower's receipts, CAS and unique keys: **simulated**, not a real backend.
- `TypedInboxWireReplayTests` compares the requests this engine builds with Android's recorded wire (`Fixtures/TypedInbox/`, recorded by
  the Android tests and replayed there against Tower's real routes, App Data engine and authorization over a disposable PostgreSQL, also
  against the deployed build `b65c9be`). Identifiers and request bodies match; only clock values and signatures are normalised.
- `-AmbulandoMacTypedInboxCheck` in the isolated Mac Test app drives the real window against a local stand-in for the App Data routes:
  notice, local capture, review checksum, silent cancel, one-confirmation stage → approve → read-back, and (with `-AmbulandoMacTypedInboxMember`)
  that a plain member sees the notice without the review. This is not a live Tower.

## What is live and what is not

Nothing here stages, approves or changes anything on a production workspace. Capture to proposal on an existing typed workspace needs, in order:

1. **Schema approval.** The workspace manager opens the Inbox, chooses "Review the Inbox update" and approves version 3 after reading the checksum.
2. **Host activation.** The Autopilot host serving the workspace runs a build with typed intake (`cd58103` for mention-time admission,
   `b840cc8` for discovery without a mention) and the Chief of Staff agent holds the reviewed three-permission grant on the Inbox channel.
   Activating it is an operator action; nothing in this client triggers or authorises it.

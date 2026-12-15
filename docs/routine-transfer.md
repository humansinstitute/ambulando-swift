# Private Routine result transfer

`RoutineTransfer` is a debug-only helper component for the optional versioned
execution storage contract in NStack ceec486. Release builds exclude it. It
has no IPC listener, activation flag, background scheduler or UI. Never accept
a transfer plan, consent, claim chain, URL or proof from a worker.

## Trusted inputs

Use one helper-owned writer per mutation. Keep the plan across restarts in
the original job scope. Supply immutable bytes with an independently approved
length and SHA-256. This implementation holds the result in memory. Budget
memory before admitting large results. The server's configured quota and
part limit still apply.

A host must establish all of the following independently.

- Verify the Tower identity and origin, workspace, app, channel, executor,
  installation point and suite, active grant, decision and payload pins.
  Require the executor's own channel read and write permissions. Never grant
  a reader write access to recover a transfer.
- Bind the occurrence to the claim event ID. Supply a current verified head
  from an unbroken chain of timely renewals under those pins. Refresh after
  each renewal before returning control. Fail closed on stale observations,
  sleep, disconnect, reassignment or withdrawal. An inspect response alone
  cannot establish the whole chain.
- Provide explicit consent for each renewal and exact prepared publication.
  A spent predecessor needs independent ledger evidence. A network failure,
  timeout or locally expired clock provides no such evidence.
- Pin the private HTTPS path-style bucket independently of all replies. Use
  the direct transport with redirects, cookies, credentials and caches
  disabled. Never log capability URLs or authorization headers.

## Recovery

Stage with a stable mutation ID and fixed file metadata. Status identifies
uploaded parts. Compare each reported part with the local slice. Keep renewing
during PUT and server verification. A verifying response without a preparation
ID is pending. Confirm the ID again by status before calling `publishPrepared`.
The object, digest, length, stage expiry and latest lease must still match.

Use a private directory for the journal. The checkpoint contains the public
signed completion body and pins. Losing it can prevent exact reconciliation.
On an uncertain response retain it and run again with the same trusted plan.
The first retry verifies the original P-256 proof and sends identical bytes
under fresh executor HTTP authentication. A spent predecessor allows only
historical receipt lookup under current server permissions. Require a matching
completed receipt before clearing the checkpoint. A definitive execution
conflict and verified live successor of the same claim permit preparing a new
attempt with the original bytes. Otherwise retain uncertainty for review.

Before publication, cancellation or failure attempts a scoped abort. Treat
`cleanupPending` as unresolved and leave private bytes to the NStack sweeper
when authority or connectivity is lost. Never delete provider versions from
the client. Do not abort an uncertain publication.

Run `swift test --filter Routine` in `AmbulandoLocalAgent` for synthetic
helper tests. For independent provider qualification run NStack's
`EXECUTION_SLOW_TEST=1 bash scripts/test-execution-storage.sh` in an isolated
development environment. That script exercises its own client. Integration
qualification also requires sending Swift's original NIP-98 request and
P-256 proof to the router, checking private bytes and replaying the same
body after a dropped response. Do not enable production based on unit tests.

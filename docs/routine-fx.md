# Routine functions on Mac

A function step uses the same review, machine assignment, run reservation,
claim and completion checks as an agent step. The helper registry grants
function permits FIFO across runs, independently of agent and interactive
slots. The installation's function limit defaults to five. Waiting functions
count toward the shared queue limit. Reducing capacity drains existing work
before granting more permits. The queue holds transient permits only.

## Authoring

Set the optional draft field `functionSource` to a compact, sorted JSON
string. Keep `prompt` as the human description. For example, map the step
input `text` to `input.query`, use empty permissions and supply this source.

```json
{"input":"text","label":"Answer","operation":"uppercase"}
```

The v6 step has kind `function`, exact UTF-8 `function_source` and a
`config_json` containing the executor, description, mapping, runtime
`fx-v1` and lowercase SHA-256 of the source. Reconstructing the complete
edition must reproduce the approved digest. Edits require fresh review.

Fx v1 evaluates one expression. Uppercase and lowercase require strings.
Count accepts a string, array or object and returns the number of characters,
items or keys. The human result contains the label and transformed value.
The typed JSON value is also returned in data.

Choose exactly one mapped input, file UUID or directory UUID. A directory
requires one member name. File data must be UTF-8. File and directory reads
require `fx.read`. To stage the JSON value as a file, specify `output` and
optionally a new `folder`, with `fx.write`. Names are single ASCII leaves.
This example uses no mapped inputs and requires both permissions.

```json
{"directory":"11111111-1111-4111-8111-111111111111","folder":"answers","label":"Answer","member":"sample.txt","operation":"uppercase","output":"answer.json"}
```

Only a trusted storage adapter can resolve the approved object in the current
scope and lease, stage fresh private output and supply file and directory UUIDs.
Publication belongs to fenced completion. The production driver supports mapped JSON and inline results. File staging remains unavailable. A missing capability fails closed.

## Isolation and focused checks

Agent Host launches one signed App Sandbox process per expression with
empty environment and bounded pipes. The language exposes no host APIs,
paths, credentials, subprocesses, network, loops or dynamic evaluation.
App Sandbox itself permits access to its own container. The expression
language provides no way to use that access.

An ad hoc rebuild can change the helper’s code signature. To keep a stateless
transform from needing access to an earlier build’s sandbox, the local installer
derives the Fx bundle suffix from its executable, Info.plist and entitlement
inputs. The signed Agent Host pins this identifier and verifies it and the
sandbox-only entitlement before launching the helper. Certificate-signed builds
retain the original identifier. No Agent identity or schedule lives in Fx.

Limits are 8 KiB source, 64 KiB mapped arguments, 32 KiB file input,
32 KiB JSON result, 32,768 UTF-16 result units and 192 KiB per pipe message.
The child sets a two-second CPU limit and four-second alarm. The host kills
and reaps the child on cancellation or a three-second wall timeout. Allocation
is bounded by the closed operations and message sizes, without an OS RSS quota.

Build the signed AmbulandoMac target. Unsigned Xcode checks skip staging.
Set `FX_TEST_HELPER` to the absolute executable path inside the build's
`Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/Helpers/AmbulandoFxHelper.app/Contents/MacOS/AmbulandoFxHelper`.
Run `swift test --package-path AmbulandoLocalAgent --filter RoutineEngineTests.testFx`.
The engine tests use fixture authority and storage. Process cases skip if
the variable is absent. A separately bundled Debug helper signed with
`Config/FxHelper.entitlements` supports `--check-denial <absolute-path>`
for a readable disposable file outside its container. Success requires
the kernel to return EPERM. Release helpers omit that probe.

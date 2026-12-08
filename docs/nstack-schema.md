# NStack Schema screen (Mac and iPhone source)

One visible place to apply new Ambulando schemas to a workspace's NStack: **Manage Workspace > NStack Schema**. It replaces the one-off approval rows as the main path; the Inbox version 3 and Chief of Staff version 4 reviews keep working and use the same reviewed code.

## What it shows

- **Waiting for approval**: a reviewed profile bundled in this build whose base equals the installed manifest version and checksum. Each shows what it adds, keeps and permits, who can read it, and its full checksum. A profile further along the chain shows "Approve version N first".
- **Applied versions**: the installed base and every reviewed version up to the installed one, each marked Approved with its checksum.
- **Problems are visible**: not installed, an installed base this build does not know (`unsupported_vN`, "Not supported by this build"), or a failed read (the server code, `http_503`, `malformed_capabilities`, `no_typed_runtime`) show a reason code and Retry. Nothing is guessed, downgraded or offered in these states.

`NStackSchemaCatalog.snapshot` (AmbulandoCore, `TypedInbox/NStackSchema.swift`) builds the chain from the bundled Inbox and Chief of Staff packages only: the base no profile produces, then each profile whose base is the previous one. A server-supplied manifest is never read.

## Applied history: platform gap

NStack gives an app signer no supported read of a workspace's manifest history; the client may only `PUT manifest`, `POST manifest/approve` and read `capabilities`. So "applied" is the installed version and checksum from `capabilities` placed in this build's chain, not a log of approvals (no dates or approvers). **Reusable backend gap:** a read-only, app-scoped manifest history (version, checksum, approved-at, approved-by). No route was invented.

## Approve

One tap on Approve runs the existing path: stage over `expected_manifest_version` = the profile's base, require Tower's checksum to equal the bundled digest, approve that version, read the installation back (`TypedInboxRuntime.approveSchema`, which calls `approve` for the Inbox and `approveChiefOfStaff` for Chief of Staff). Only an entry whose status is pending is accepted. Tower decides authority (`workspace.manage`); the owner and workspace managers are offered the button, anyone else sees "The workspace owner must review this update." After the Inbox update the saved captures are provisioned and sent, as the Inbox review does. Approving Chief of Staff v4 does not move any index.

## On-load notice

Shortly after the workspace is open (a background task, never on the path to showing data) an owner or manager with a pending schema sees "A new schema is available" with the same details, and **Review in NStack Schema** or **Remind me later**. Either answer is remembered per workspace boundary (`ambulando.nstack-schema-reminder:<boundary id>`): the notice stays quiet for 24 hours, and returns sooner only if a different set of schemas is waiting. A failed or unknown check shows no notice (the screen shows the reason). Other members are never prompted.

## Not claimed

Nothing here was run against a live NStack and nothing was approved on one. Core logic is unit tested; the SwiftUI screen and notice build on macOS but were not driven in a running app. iPhone shares AmbulandoCore and the views but was not built (no iOS SDK on the build host).

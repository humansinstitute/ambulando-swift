# Optional workspace sync encryption

The Swift client uses NStack's `workspace-sync-encryption-v1` contract. Encryption is chosen when creating a fresh typed workspace. Existing workspaces keep their mode. The feature is independent of E1, and it does not provision or change E1 grants.

## Creating a workspace

In Add workspace, connect to an NStack and choose **Create encrypted workspace**. This action is available alongside both the Core and typed workspace lists. It uses the selected origin and unlocked identity, creates a typed workspace with neutral names, refreshes typed discovery and looks for the returned workspace ID on that connection before opening it. Ordinary Core workspace creation remains separate.

## Sync and storage

- Before a typed or App Data workspace write, the client asks `GET /workspaces/:id/sync-encryption` for the mode unless it already has a successful answer. The key and invitation routes use their own signed requests. A legacy workspace with no epoch receives an explicit `enabled: false` from NStack. HTTP errors, malformed responses and attempts to downgrade a known encrypted workspace hold writes. Older servers without the probe route need server support for writes to resume.
- The device stores random 32-byte epoch keys in the Keychain by origin, signing identity and workspace. The creator sends a NIP-44 self-wrap. Member and agent additions trigger delivery of available historical and current keys. Removal triggers rotation for the remaining members. Workspace refresh retries maintenance. A device without the required permission or key waits for another key holder.
- Chat sends and revisions encrypt the body and metadata with AES-256-GCM and sign the envelope digest. The workspace, channel, message and epoch bind the ciphertext. Edits send `row_version` and put the message ID in the route. Routing identifiers, recipient npubs, attachment IDs, revisions and signatures remain visible.
- Pasted and attached files use a neutral prepare request and the NSSYNC1 blob format. File names, content types and private descriptions travel inside the encrypted message. File bytes are decrypted before entering the attachment cache.
- The existing sync engine opens message envelopes before writing readable records to SQLite. Missing keys leave work pending. Explicit plaintext rejection invalidates the mode cache and clears frozen plaintext. A stale epoch triggers a fresh probe and resealing from the local edit. An ambiguous transport failure preserves the frozen request for replay.
- `SyncInvite.issue` and `SyncInvite.redeem` support out-of-band invitation secrets in the core library. Only derived public keys, wrapped keys and a signed proof go to NStack. The native UI does not yet offer secret invitations.

## Coverage and limits

Encrypted chat and its attachments are the supported content paths. Encrypted tasks, Docs, comments, reactions, thread titles, channels, scopes, Files library, canvases, artefacts, profiles and App Data content do not have native codecs yet. Unsupported writes are blocked locally. Some controls remain visible and can report unavailable actions. Other clients' encrypted records outside chat may be unavailable. Server support for additional types does not enable their native use.

Run `swift test -j 3 --filter SyncEncrypt` from `AmbulandoCore`. The tests use synthetic identities, local SQLite, in-memory key storage and captured HTTP requests. Run `scripts/check-sync-enc-vectors.sh /path/to/tower` to compare the shared fixture byte for byte.

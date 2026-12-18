# Optional workspace sync encryption

The Swift client uses NStack's `workspace-sync-encryption-v1` contract. Encryption is chosen when creating a fresh typed workspace. Existing workspaces keep their mode. The feature is independent of E1, and it does not provision or change E1 grants.

## Creating a workspace

In Add workspace, connect to an NStack and choose **Create encrypted workspace**. This action is available alongside both the Core and typed workspace lists. It uses the selected origin and unlocked identity, creates a typed workspace with neutral names, refreshes typed discovery and looks for the returned workspace ID on that connection before opening it. Ordinary Core workspace creation remains separate.

## Sync and storage

- Before a typed or App Data workspace write, the client asks `GET /workspaces/:id/sync-encryption` for the mode unless it already has a successful answer. The key and invitation routes use their own signed requests. A legacy workspace with no epoch receives an explicit `enabled: false` from NStack. On a 404 only, the client reads the authenticated workspace list. It requires one matching membership, the expected app and a metadata object with absent or null encryption markers. Encrypted genesis sets `metadata.encryption.protocol`. Failed lookups, ambiguous responses and attempts to downgrade a known encrypted workspace hold writes.
- The device stores random 32-byte epoch keys in the Keychain by origin, signing identity and workspace. The creator sends a NIP-44 self-wrap. Member and agent additions trigger delivery of available historical and current keys. Removal triggers rotation for the remaining members. Workspace refresh retries maintenance. A device without the required permission or key waits for another key holder.
- Chat sends and revisions encrypt the body and metadata with AES-256-GCM and sign the envelope digest. The workspace, channel, message and epoch bind the ciphertext. Edits send `row_version` and put the message ID in the route. Routing identifiers, recipient npubs, attachment IDs, revisions and signatures remain visible.
- Pasted and attached files use a neutral prepare request and the NSSYNC1 blob format. File names, content types and private descriptions travel inside the encrypted message. File bytes are decrypted before entering the attachment cache.
- The existing sync engine opens message and typed record envelopes before writing readable records to SQLite. Missing keys leave work pending. Explicit plaintext rejection invalidates the mode cache and clears frozen plaintext. A stale epoch triggers a fresh probe and resealing from the local edit. An ambiguous chat send preserves the frozen request for replay. Queued typed creates use the durable write ID and check for an accepted record after an uncertain delivery.
- `SyncInvite.issue` and `SyncInvite.redeem` support out-of-band invitation secrets in the core library. Only derived public keys, wrapped keys and a signed proof go to NStack. An administrator can use **Members → Create single-use invitation**. Transfer the entire code privately. In **Add workspace**, select the same server, paste the code into the private invitation field and choose **Join encrypted workspace**. Hiding a code only clears the display. It does not revoke the invitation.

## Coverage and limits

- The client seals task titles, descriptions and metadata, comments on tasks, Docs and Files, reaction emoji, standalone thread titles, folder titles and Files library metadata. It binds each envelope to the record and its channel, parent or reaction target. NIP-98 signs the final request body. The read path accepts `metadata.sync_enc` and the top-level reaction envelope. A failed authentication aborts the read.
- Doc bodies and library uploads use encrypted storage objects. Doc saves retain the stored blob digest for revisions. The client opens the bytes before caching or editing. Encrypted downloads use the authenticated object route and its size limit. Large direct transfers are unavailable.
- The in-app inbox can show a locally cached message or record title for an accessible notification. It preserves the original notification data and read-state fingerprint. External alerts stay generic.
- The server contract does not support encrypted source-message adoption, branches or comment text replacement. Native support does not extend to channel and scope editing, profile edits, canvases, arbitrary artefacts or App Data writes. Some unavailable actions remain visible. Do not assume every client supports these formats.

Run `swift test -j 3 --filter SyncEncrypt` from `AmbulandoCore`. The tests use synthetic identities, local SQLite, in-memory key storage and captured HTTP requests. Run `scripts/check-sync-enc-vectors.sh /path/to/tower` to compare the shared fixture byte for byte.

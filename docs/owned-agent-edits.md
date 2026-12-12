# Private agent drafts

The Android and Swift core libraries can seal and reopen an edit with the unlocked account. The Agents screens do not yet consume these drafts. A draft conveys no host authority by itself.

## Encoding

The signed envelope uses the existing event serialization and BIP-340 verifier with an internal domain number of `0x414d42` and exactly one tag, `[["protocol","org.ambulando.agent-edit.v1"]]`. The number is outside the range of relay event kinds. Never send this envelope as a relay event.

Content is NIP-44 v2 ciphertext addressed to the signing account itself. Plaintext is a JSON array of exactly eight strings in order.

1. `org.ambulando.agent-edit.v1`
2. Opaque host identifier
3. Agent public key
4. Host revision token
5. Name
6. Display name
7. About
8. Instructions

Fields 2 through 4 use 64 lowercase hexadecimal characters each. The last four fields have UTF-8 limits of 2048, 2048, 4096 and 16384 bytes respectively, subject to the NIP-44 limit on the whole encoded message. Keep credentials out of free text. There is no field for an avatar URL, credentials, grants, folders, model or provider. Preserve those settings on the host.

## Integration requirements

- Resolve owner, host, agent and current revision independently. Workspace membership, possession of a computer and permission to instruct an agent do not prove ownership.
- Persist only sealed drafts in an account-partitioned queue. Clear decrypted views and cancel outstanding work on account changes.
- A host must validate the owner binding and compare the exact revision atomically with the local mutation. Rotate the token on every accepted change, including local edits and reversions. Keep a durable receipt keyed by signed edit ID for retries. Transport receipts cannot mark an edit applied.
- Require a verified shared write and read path before connecting the queue. Workspace read positions and personal launcher URLs have unrelated semantics.

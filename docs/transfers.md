# Native Transfers

Mac 283 and iPhone 122 share the queue in AmbulandoCore. Open Transfers from the Mac workspace header or the phone sidebar. Pick multiple files in Files or chat, or drop files on the Mac. Chat keeps attachments in the original channel or thread draft until Send. A pending placeholder blocks Send.

## What persists

The queue stages a stable disk copy and journals jobs by workspace, identity and backend. Allow space for the source copy and active parts. Keep signed URLs out of the journal and diagnostics. Resume after unlocking the original account. Server acknowledgements determine progress, so a slow connection can leave confirmed bytes unchanged until a part finishes. Speed and ETA are estimates.

Up to three jobs run per queue with up to three 8 MiB parts each. Provider capabilities can lower the 5 GiB ceiling. Small ordinary uploads retain their existing path and may have separate progress. Unsupported multipart and encrypted channels fail closed. Fresh Core and typed PG have distinct routes and publication rules. When publication is uncertain, check Files before starting a replacement upload.

Pause stops new work. A background URLSession PUT already accepted by the OS can finish. Wi-Fi preference applies to newly scheduled part uploads. Transient failures retry with increasing delays. Cancel and reselect an expired source. Cancellation cannot retract a published record.

Authenticated range downloads resume from disk and verify the digest before cache admission. Reopen a completed download to export it. Media playback signs independent range requests for seeking. Streaming playback does not verify the whole object before playing.

## Audio

Recording and review stay local. Attach adds a clip to chat. The separate audio-note action publishes to a supported PG channel and requests transcription. The client displays server status and retains a local recording copy after publication until explicitly removed. Cancelling an upload can remove its staging copy. Keep a separate copy before cancelling if needed.

The M4A writer may change earlier bytes at stop. An unknown final length alone cannot make those parts immutable. Growing upload needs an opt-in capture format with verified append-only boundaries, crash recovery and downstream playback and transcription support.

## Reproduction

From AmbulandoCore run `swift test --filter 'Multipart|ComposerUpload|BackgroundTransfer|Outbox|WorkTests'`. Fixtures use injected transports and temporary data. The 700 MiB test exercises disk hashing and session reconstruction. Run `zsh scripts/tests/transfer-playback.sh` from the repository root on Mac to exercise the app loader with a generated WAV and AVPlayer.

For device acceptance use an isolated workspace. Interrupt ten transfers, relaunch, switch accounts and verify confirmed bytes against the server. Test cellular restrictions and background callbacks on iPhone. Check expiry, revocation, damaged data and repeated completion. Verify a single published record, an intact downloaded digest, retained recording audio and independent transcription status. Check small legacy and encrypted attachments separately.

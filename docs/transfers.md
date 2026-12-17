# Native Transfers

Mac 285 and iPhone 123 add optional private backup during recording to the shared Transfers queue introduced in Mac 283 and iPhone 122. Open Transfers from the Mac workspace header or the phone sidebar. Pick multiple files in Files or chat, or drop files on the Mac. Chat keeps attachments in the original channel or thread draft until Send. A pending placeholder blocks Send.

## What persists

The queue stages a stable disk copy and journals jobs by workspace, identity and backend. Allow space for the source copy and active parts. Keep signed URLs out of the journal and diagnostics. Resume after unlocking the original account. Server acknowledgements determine progress, so a slow connection can leave confirmed bytes unchanged until a part finishes. Speed and ETA are estimates.

Up to three jobs run per queue with up to three 8 MiB parts each. Provider capabilities can lower the 5 GiB ceiling. Small ordinary uploads retain their existing path and may have separate progress. Unsupported multipart and encrypted channels fail closed. Fresh Core and typed PG have distinct routes and publication rules. When publication is uncertain, check Files before starting a replacement upload.

Pause stops new work. A background URLSession PUT already accepted by the OS can finish. Wi-Fi preference applies to newly scheduled part uploads. Transient failures retry with increasing delays. Cancel and reselect an expired source. Cancellation cannot retract a published record.

Authenticated range downloads resume from disk and verify the digest before cache admission. Reopen a completed download to export it. Media playback signs independent range requests for seeking. Streaming playback does not verify the whole object before playing.

## Mac file preview

**Stream media** checks the signed channel range route before opening the player. When that route returns 404, older files up to 100 MiB can open through the signed file version route. If revision metadata is absent, the client requests the current file object. Both paths require the selected size and SHA-256 to match before playback. These files must finish loading into memory before they play. No copy is saved to Downloads.

A rejected read, invalid file or playback failure offers **Retry stream**. Opening or buffering for 60 seconds also offers a retry. Retry starts a fresh request with the current account. **Download** remains independent.

## Audio

Ordinary M4A recording and review stay local. Attach adds a clip to chat. The separate audio-note action publishes to a supported PG channel and requests transcription. The client displays server status and retains a local recording copy after publication until explicitly removed. Cancelling an upload can remove its staging copy. Keep a separate copy before cancelling if needed.

### Private backup during recording

In a typed PG conversation, open the microphone and choose **Record with private backup**, then **Start recording with private backup**. This choice applies to one recording. It uses a separate mono AAC ADTS writer on the current system input. Before capture, the client tests the local encoder at 44.1 or 48 kHz, checks an unchanged prefix after close and decodes both the finished tone and a recovered prefix. Unsupported routes stop here. M4A can rewrite earlier bytes at stop and stays on the existing path.

Keep the recorder visible. On iPhone, leaving the active app stops this capture. The first private upload needs a full 8 MiB plus one frame of safety margin, roughly 18 minutes at 64 kbit/s. The client checks the channel multipart capability before opening an unknown-length session. NStack must enforce unencrypted PG access. No Fresh Core or E1 fallback is attempted. Parts upload sequentially. Temporary parts cannot restore a lost device.

Stop, or reopen the microphone in the original conversation after interruption. Review the local draft and choose **Publish audio note** to trim a partial final frame, reconcile received parts, finish the upload and request transcription. A stopped draft stays private across restarts. Transfers offers a local copy. Discard requests abort for a known session. Offline or revoked sessions can require server expiry. A failed publication keeps the local file. Retry after expiry starts another session from that copy. A successful transcription depends on server support for AAC.

## Reproduction

From AmbulandoCore run `swift test --filter 'Multipart|ComposerUpload|BackgroundTransfer|Outbox|WorkTests'`. Fixtures use injected transports and temporary data. The 700 MiB test exercises disk hashing and session reconstruction. Run `zsh scripts/tests/transfer-playback.sh` from the repository root on Mac to exercise the app loader with generated WAV and ADTS files in AVPlayer.

For device acceptance use an isolated workspace. Interrupt ten transfers, relaunch, switch accounts and verify confirmed bytes against the server. Test cellular restrictions and background callbacks on iPhone. Check expiry, revocation, damaged data and repeated completion. Verify a single published record, an intact downloaded digest, retained recording audio and independent transcription status. Check small legacy and encrypted attachments separately.

For private backup acceptance, check a physical input change, interruption during a frame, a restart after one confirmed part, expiry, discard and a subsequent ordinary recording. Verify that no note appears before confirmation and that another channel cannot resume the draft. Check AAC playback and transcription with an authorized test channel.

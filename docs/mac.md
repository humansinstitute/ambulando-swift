# Ambulando for Mac (native)

A macOS app target, `AmbulandoMac`, in the same Xcode project as the iPhone app. It is not the iPhone app running on a
Mac: it is built against the macOS SDK with its own entry point, window, sidebar, menus and text input. Everything below
the screens is shared:

- **AmbulandoCore** (unchanged): identity vault and signing, Tower HTTPS + NIP-98 transport, SQLite store, sync engine,
  live event stream, chat outbox and write queue, uploads and downloads.
- **`Ambulando/` views and model**: the Mac target compiles the same `AppModel` and section views (Chat, Deck, Tasks,
  Docs, Files, Agents, Context, Toolbox, Settings, browser). `Ambulando/App/Platform.swift` holds the few UIKit/AppKit
  differences under shared names; on the iPhone they resolve to exactly what was there before.
- **`AmbulandoMac/`**: Mac-only files: `MacApp.swift` (app, windows, delegate), `MacWorkspaceShell.swift` (sidebar
  window) and `AmbulandoCommands.swift` (menus and shortcuts). `App/AmbulandoApp.swift` and `App/AppDelegate.swift` are
  iPhone-only (excluded from the Mac target in the project file).

| | |
| --- | --- |
| Bundle identifier | `studio.otherstuff.ambulando.mac` (Debug builds: `studio.otherstuff.ambulando.mac.debug`) |
| Version | 0.1.0 (see the installer output for the build number) |
| Minimum macOS | 15.0 |
| CPU | Native by default. `--package` builds universal app and companion binaries for Apple Silicon (arm64) and Intel (x86_64). Only Apple Silicon has been run; the bundled Node runtime uses the build Mac's Node architecture. |
| Sandbox | App Sandbox for `Ambulando.app` (preserves existing container data); separately signed nested companion app `Contents/Helpers/AmbulandoAgentHost.app` (launched via LaunchServices and self-registered as a login item via `SMAppService.mainApp`) runs outside App Sandbox for broad local Pi Durable 1.5.0 execution. Bundled automatically by the Xcode `Local agent helper` build phase in Debug, Release, and Test builds as well as `scripts/mac-install.sh`. |
| Data | `~/Library/Containers/studio.otherstuff.ambulando.mac/` (kept when the app is replaced or updated); local agent host state under `~/Library/Application Support/AmbulandoLocalAgent/` |
| Keychain & encrypted vaults | The personal and agent vaults use separate AES-256-GCM keys. On local ad-hoc builds, personal unlock grants the helper its own key in memory. Provisioned builds use separate Data Protection Keychain access groups. See [local agent recovery](mac-local-agent.md#helper-vault-recovery). |

Source build 282 implements the [Unified Deck](unified-deck.md) on Mac: Home and Deck are merged into one unified surface with a calm two-line workspace header (workspace avatar Home shortcut using verified `avatar_url` with initials fallback, location breadcrumb, verified DM-only participants, and underlined `Deck · Chat · Tasks · Docs · Files` text tabs), greeting and date above a raised owner-private Daily Briefing card (`Only you` badge, Perth history, preserved ACL and offline cache), chronological hairline-divided Latest updates (`All`/`Unread`/`Mine`, type/timeframe filters, search, distinct `Done with this update` vs `Complete this task` actions, and per-location filter/scroll memory), and a supporting column with focused Goals, editable/reorderable Pinned items, an `In progress` summary counting strictly `in_progress` tasks (capped at 5 visible with `View all →` into scoped Kanban), and conditional Canvases. Narrow windows stack cleanly with a compact summary strip, and iPhone retains its separate experience. Pete pulls GitHub `main` and builds locally; source delivery does not establish MacBook installation or live acceptance.

Source build 232 adds the WP1–WP2 integrated local-agent foundation ([Local Agent Contracts v1](local-agent-contracts-v1.md)): reusable `AmbulandoLocalAgent` Swift package + separately signed companion host `AmbulandoAgentHost` bundling actual `@earendil-works/pi-durable@1.5.0` (`LocalAgentRuntime/`), automatic start/reconnect on launch, wake, and network return, durable explicit Stop, kernel-enforced internet-off (`off` / `always` / `24h` / `7d` with revocation) and read-only folder boundaries, account-free BYO OpenRouter and CLI SDK (Claude Code / Codex) adapters, frozen `ai-service-v1` managed Tinfoil relay seam, and strict NIP-98 `agent_notifications.v1` intake, kind-33358 verification, persist-before-ack dedupe, and durable outbox/reconciliation. Pete pulls GitHub `main` and builds locally; source delivery does not establish MacBook installation or live acceptance.

Source build 210 adds [Personal Inbox](personal-inbox.md): Home > Inbox > Goals, focused capture, FIFO proposal cards with immediate human-signed selection, CoS chat handoff, Processed history and truthful Chief of Staff setup states. Queued captures and choices drain through the workspace `SyncEngine` after each core catch-up and on network return; installation profiles let released 60-table workspaces upgrade. The Deck activity card is renamed Activity. Pete pulls GitHub main and builds locally; MacBook installation and live host activation remain separate.

Source build 207 simplifies Home to saved briefing paragraphs above Goals, with Latest Updates aligned at the top of the right sidebar. Narrow windows stack briefing, Goals and updates. Minimal date/history/refresh controls and truthful loading, empty, cached and error indicators remain; audit notes, source links, byline, schedule and duplicate goal facts stay out of the normal card. The private journal and access/cache logic are unchanged. Pete pulls GitHub main and builds locally; MacBook installation and live acceptance remain separate.

Source build 202 consolidates the existing app and Napplet launchers into [Apps](apps-hub.md), below Routines and above Solo. Adaptive named cards retain existing browser/native hosts, and Manage apps keeps setup available. Deck welcome no longer shows Apps/My Agents stacks, and the section strip omits the duplicate Toolbox button. Records, Solo and existing direct links remain intact. Pete pulls GitHub main and builds locally; this is source delivery, separate from MacBook installation or authenticated acceptance. Web/iPhone navigation catch-up remains pending.

Source build 183 exposes Done with this update, Pin/unpin and Mark unread as direct horizontal icons below update-card text. Applicable actions retain the existing Inbox, Activity, Home, resource and read-state rules; already-unread cards show Mark unread disabled, and dismissed cards show Done disabled. Separate review-task completion and Mark read controls remain available. Each button has a 44-point target, an accessible label and a tooltip. The shared view also applies this layout to iPhone source; compilation is separate from device acceptance. Pete pulls GitHub main and builds locally; source delivery does not establish installation or authenticated MacBook/iPhone verification.

Source build 161 reduces background read-state work while navigating conversations. An unchanged notification poll reuses the complete workspace inbox baseline; new notification changes, cold/reset listings, read-state events and explicit refresh still reconcile. Opening one thread and writing its generic read position look up only that resource in the local store. Historical file events for a channel that explicitly returns `400/resource-not-found` no longer trap event catch-up; cached files, drafts and outgoing work are preserved. Other validation, permission, route and network errors still keep the cursor replayable. These changes are shared with iOS; MacBook installation and authenticated performance remain separate from source validation.

The regression loop is `swift test --package-path AmbulandoCore --scratch-path build/core --filter ThreadNavigationCostTests`. It measures actual native notification/sync/store paths, counts requests over a 23-page inbox fixture, bounds SQLite work for a single-thread lookup with 4,121 retained read states, distinguishes new-thread creation from opening, and checks cursor/error recovery. Fixture timings do not establish tap-to-visible performance on another Mac.

Source build 157 removes unsupported inferred topic organisation after evidence corrections, while preserving explicit human classification and restoring raw proposals when evidence is pinned again. It reads the engine’s sparse correction replay seed when available; older snapshots without that seed need an engine refresh/history recovery to restore already omitted proposals. This is source delivery; authenticated MacBook acceptance and iPhone validation remain separate.

Source build 156 adds the approved [topic organisation](chief-of-staff.md#approved-organisation-rules-mac-source-build-156): expandable homes, folded activities, separate lasting aims/review, contextual search, independent filters, evidence provenance and meaningful activity dates. Correction saves preserve future fields and unknown values. Installation, authenticated MacBook acceptance and iPhone validation remain separate.

Source build 155 preserves readable workspace Goals with explicit partial warnings and a separate encrypted read-only
workspace cache. Cached chat matches publish before remote File/Goals enrichment; bare `@` reserves agent entries.
See [workspace links](workspace-links.md). Source, local native fixtures and iPhone compile coverage remain separate
from physical MacBook/iPhone installation and authenticated acceptance.

Source build 154 opens [Reminders](reminders.md) immediately as a local assigned-task list in the current workspace and adds avatar-backed assignee typeahead. Installation and authenticated MacBook verification remain separate.

Source build 153 lets a delegated workspace manager (such as an agent with `workspace.manage`) start Chief of Staff schedule setup in the workspace owner's Autopilot space; see [Chief of Staff](chief-of-staff.md). Source build 152 adds workspace peer links for Home, all accessible Goals, existing Reminders and an honest Loops placeholder, plus native File/Excalidraw `@` discovery; see [workspace links](workspace-links.md). It also includes the pre-first-message artefact workspace described in [thread artefacts](mac-thread-artefacts.md). First-message agent snapshot consumption still requires downstream Autopilot activation; native source delivery does not establish that activation. Installation and authenticated MacBook verification remain separate.

Source build 151 adds [Chief of Staff & living topic reference](chief-of-staff.md): workspace manager assignment in Manage Workspace, ordinary-member read with authoritative provenance verification, viewer-own Chief of Staff DM shortcut near the top of the sidebar, private owner+agent searchable topic reference with native evidence drillthrough and durable CAS corrections, and narrow signed Autopilot schedule reconciliation via optional `runtime_binding`. Installation and live MacBook verification remain separate; iPhone parity is tracked separately.

Source build 150 adds [personal Reminders](reminders.md): message/header actions save a Ready task in the existing human-only self DM, with native source links, retained retries and a permanent sidebar board shortcut. Installation and live MacBook verification remain separate.

Source build 141 connects Home to Rick’s owner-private [daily briefing](daily-briefing.md): Perth dates/history, author/time labels, native references, verified encrypted offline cache and explicit unavailable/stale states. The client never writes daily entries; Pete still pulls source and builds locally. Source build 138 makes Home its own screen: goals in focus order (three in focus, reorder by drag or menu), a Daily Briefing from saved goal dates only and the five latest chats, with the Deck dashboard kept in the Deck section; the goal form gets labelled, left-aligned fields with full keyboard support; see [Goals](goals.md). Source build 137 adds shared thread artefact membership, lazy authorized attachment titles, explicit Remove from thread, detached recovery and CAS reconciliation; see [thread artefacts](mac-thread-artefacts.md). Source build 136 hardens Goals: a soft-deleted goal file (`deleted_at` set) is no longer treated as live, and the agent helper checks every newly linked record against its own source route before saving. Source build 135 adds personal [Goals](goals.md): a Goals row under Home in the sidebar, a Goals card on Deck, a goal view with an editable checkpoint timeline and associated work, and “Add to goal” on tasks, documents, files and conversations. This is pushed-source functionality; installation and live use on the MacBook need separate verification.

Source build 134 adds a native searchable artefact picker from the conversation header or the workspace + button and compact, scrollable tabs. It preserves retained editors and pinned revisions. Source build 133 corrects context to structured dispatch metadata; build 132 adds the [Mac thread artefact workspace](mac-thread-artefacts.md), with retained tabs and save-before-send exact revision context. This is pushed-source functionality; installation and authenticated agent receipt require separate verification.

Source build 118 re-orders the strip (sidebar control, then Home; no refresh control in the strip),
opens sends once access is verified rather than after full event catch-up, and adds workspace state
to Settings diagnostics (see [write readiness](mac-startup-recovery.md#write-gate-and-diagnostics-mac-source-build-118)).
Build 117 repairs missing-resource event catch-up and retained outgoing writes,
includes canonical Inbox thread cards before transcript hydration, and fixes clipped
navigation icons. See [write readiness checks](mac-startup-recovery.md#write-readiness-and-event-catch-up-mac-source-build-117)
and [navigation checks](navigation-strip.md). Local validation is separate from installation
and authenticated testing on another Mac.

## Install on another Mac (for example a MacBook)

### Option A: the packaged app (ZIP)

`scripts/mac-install.sh --package` writes `dist/Ambulando-mac-<version>-<build>.zip` and a `.sha256` file next to it.

1. Copy the ZIP to the Mac (AirDrop or Files). Check it: `shasum -a 256 Ambulando-mac-0.1.0-18.zip` must match the
   `.sha256` file.
2. Double-click the ZIP and drag **Ambulando** into **Applications**.
3. The app is signed with a Developer ID certificate but **not notarized**. Gatekeeper assessment rejects this release
   as **Unnotarized Developer ID**, so a downloaded copy may be blocked. Use the source-build route below if macOS
   blocks it, or wait for a notarized package. These instructions do not change system security settings; an authorized
   Apple notary profile was not available for this delivery.
4. Once launched, import your `nsec`, choose a PIN and connect to your Tower, as on the iPhone. Each device keeps its own encrypted
   copy; nothing is copied from the iPhone.

For delivery systems with a small request limit, the same signed app may be supplied as
`Ambulando-mac-0.1.0-18.tar.xz`. Extract it in Terminal from the download folder:

```sh
tar -xJf Ambulando-mac-0.1.0-18.tar.xz
codesign --verify --strict --deep Ambulando.app
```

Then drag the extracted **Ambulando** into **Applications**, as above. The archive format does not change the app’s
signature or notarization status. To create this smaller archive after the normal signed build:

```sh
zsh scripts/mac-install.sh --no-install --package
tar -cf - -C build/mac-release/Build/Products/Release Ambulando.app | xz -9e > dist/Ambulando-mac-0.1.0-18.tar.xz
```

Creating the archive requires `xz`; extracting it uses the Mac’s built-in `tar`.

To update, quit Ambulando first, then replace the app in Applications with the new one. Your identity, connection, saved data, drafts and
unsent messages stay (they live in the app's container and Keychain, not in the app).

### Option B: build from source

Requirements: macOS 15 or later, Xcode 26 (built with 26.3) selected with `xcode-select`, [bun](https://bun.sh) for
the embedded board editor (built with bun 1.4.4), and network access the first time (Swift Package Manager fetches
`swift-secp256k1` 0.23.2 from GitHub; bun fetches the board editor's locked dependencies from the npm registry).

Install Xcode and complete its first-launch setup. If it is installed at `/Applications/Xcode.app`, select it with:

```sh
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
xcodebuild -version
```

Install bun if `bun --version` does not print a version (then open a new Terminal window), or update an older one:

```sh
curl -fsSL https://bun.sh/install | bash   # install
bun upgrade                                # update an existing bun
```

### Everyday updates on this Mac

From the same checkout on `main`, run:

```sh
./scripts/mac-install.sh
```

The installer fetches origin/main and fast-forwards a clean main checkout.
It stops if it cannot verify freshness, if local commits or edits need review,
or if the destination has a newer build. If main changes during a build, rerun
the installer. To package a pinned revision, use `--package --no-install`.

This builds, signs, verifies, installs and opens a Release app for this Mac's CPU only.
For a build and signature check without installing, quitting or opening anything, use
`zsh scripts/mac-install.sh --no-install`. Existing shortcuts with `--local` still work.
Use a native Node installation for the bundled runtime.

Keep the checkout and its `build/` directory between updates. Xcode uses incremental Release
compilation (`SWIFT_COMPILATION_MODE=singlefile` with `SWIFT_OPTIMIZATION_LEVEL=-O`, keeping
full `-O` Release optimisations across both app and Swift package targets) without IDE indexing in
`build/mac-release-<arch>`. SwiftPM reuses unchanged Release targets in
`build/local-agent-release-<arch>`. `AmbulandoLocalAgent` depends only on the minimal
`AmbulandoSyncCrypto` target (`NIP44` + `SyncCipher`) rather than all of `AmbulandoCore`, so
unrelated `AmbulandoCore` edits do not rebuild the companion helper or compile `AmbulandoCore` /
`CryptoSwift` under SwiftPM. The architecture is `arm64` on Apple Silicon (even under Rosetta) or
`x86_64` on Intel. Changes to shared code (`AmbulandoSyncCrypto`), dependencies, settings or Xcode
may trigger larger rebuilds. The installer stages the companion and runtime once after Xcode
finishes and signs and verifies every run. Direct Xcode builds keep their own staging phase
(`scripts/local-agent-xcode.sh`), whose cache stamp tracks `AmbulandoLocalAgent` and
`AmbulandoSyncCrypto` sources.

Use `scripts/mac-install.sh --package --no-install` for a universal ZIP. Packaging retains
whole-module optimisation (`-Owholemodule`), uses `build/mac-release` and
`build/local-agent-release/<arch>`, and rejects `--local`. The bundled Node executable still comes
from the build Mac.

Run `tail build/mac-install-timings.log` to compare runs. Each line records UTC completion time,
architecture, package and install flags, exit status, elapsed seconds for each phase reached
and the total. The companion phase prints its own sub-phase breakdown (`deps`, `swift`, `stage`,
`sign`) and both Xcode and companion steps print evidence-based module diagnostics distinguishing
SwiftPM build-tool plugins (`SharedSourcesPlugin`), Swift wrappers (`P256K`), C compilation
(`libsecp256k1`), per-module compiled vs reused status, and evidenced reasons without guessing.
The Xcode log beside each derived data directory includes its build timing summary.

### First native build

Clone the repository, then build, sign, install and open the Mac app:

```sh
git clone https://github.com/humansinstitute/ambulando-swift.git
cd ambulando-swift
./scripts/mac-install.sh
```

Alternatively, use the committed source ZIP supplied with the release. It includes the project, core package and
these scripts; dependencies download on the receiving Mac. After unzipping `ambulando-native-source-<commit>.zip`:

```sh
cd ambulando-native-ip
zsh scripts/mac-install.sh
```

The script prints a line for each step: Xcode and macOS versions, board editor (with the bun version), app build,
signing identity, the built version and build, the app it replaces, the installed version read back from
Applications, and which copy is running after it opens. A successful install prints lines like these before the timing summary.

```text
==> Installed /Applications/Ambulando.app: Ambulando 0.1.0 (build 14)
==> Running: /Applications/Ambulando.app, Ambulando 0.1.0 (build 14)
    In Ambulando, Settings > About should show Version 0.1.0 and Build 14.
```

If any step fails, it prints why (xcodebuild's errors and failed commands, the end of the build log, codesign's
message) and a final `==> FAILED (exit N) while <step>` line that says whether anything in Applications changed.
If the output ends without a `FAILED` or `Running:` line, the script is out of date: run `git pull --ff-only` again.

Run `./scripts/mac-install.sh` from Terminal in your unlocked Mac desktop session.
For certificate builds it signs and verifies a temporary executable before compiling.
To test just this step, use `./scripts/mac-install.sh --check-signing`. It requires
a certificate and uses the normal profile selection. The separate `--preflight`
requires all three provisioning profiles. Developer ID needs network access for
Apple’s secure timestamp.

For `errSecInternalComponent`, `errSecInteractionNotAllowed` or `-25308`, the
installer retries once after two seconds. If access still fails, you have two
minutes to respond in the terminal. Press **Return** to decline.

- **SSH or a non-Aqua session** (including Background) can list a certificate
  while macOS blocks its private key. Type **yes** and press **Return** to let
  `/usr/bin/security unlock-keychain` unlock your login keychain. Enter your
  password only at the native tool's prompt. Its input and output go directly
  to the controlling terminal, even with `2>&1 | tee`.
- **Mac desktop (Aqua)** users can check the matching private key under
  **Keychain Access → My Certificates**, unlock the keychain there if needed,
  then type **y** and press **Return** to retry.

After consent and any required unlock, the installer repeats the exact signing
command once and continues the same build on success. Declining, timing out,
a failed unlock or another signing failure stops the install. CI and redirected
stdin skip the prompt and fail immediately on explicit interaction denials.
The generic internal error still gets one automatic retry in case it was transient.
If access still fails, try `--check-signing` in Terminal
on the unlocked Mac desktop. Unlocking cannot grant missing private key
permissions. The installer leaves those permissions unchanged. For timestamp
errors, check connectivity to Apple's timestamp service.

A failed identity lookup stops the build. If no certificate is visible,
automatic ad-hoc signing cannot replace a certificate-signed install.

After interrupted signing, the next build clears invalid generated Agent Host and Routine bundles
from its Release product before Xcode signs it. The staging step recreates both bundles.

If Clang reports a missing explicit module (`.pcm`) and its matching `.scan` remains in this build
directory, the installer saves the failed log beside the normal log with a unique `.missing-pcm.*`
suffix. It resets only that directory’s incremental `build.db` and retries Xcode once. A matching
failure from a previous run uses the same repair allowance before compilation. If the database may
be in use, let the other build finish before running the installer again. If recovery fails, include
the saved failure log printed by the installer along with the final log.

To send the whole output and both logs for diagnosis:

```sh
zsh scripts/mac-install.sh 2>&1 | tee ~/Desktop/ambulando-install.txt; echo "exit status: ${pipestatus[1]}"
tail -n 80 build/mac-release*.log build/board-editor.log
```

Other copies of Ambulando on the Mac (for example an older one in `~/Applications`, or a Dock icon pointing at it) open
the version they contain. The script lists them with their versions and leaves them in place; remove them yourself
once the new one works. Settings > About shows the running app's Version and Build.

Both routes build Release for arm64 and x86_64. From either source directory, optional installer commands are:

```sh
zsh scripts/mac-install.sh --no-open  # build and install without opening
zsh scripts/mac-install.sh --package  # build, install, open, and write the ZIP and its SHA-256
```

The script installs to `/Applications` (or `~/Applications` if that is not writable, or `AMBULANDO_INSTALL_DIR`),
asks a running Ambulando to quit first (wherever it was opened from) and stops if it does not, refuses to install on a
macOS older than the app's minimum, and only replaces the installed app once a complete, verified copy exists. If an
earlier run was interrupted after setting the old app aside, the next run puts it back before updating. A build made
on the same Mac has no quarantine flag, so Gatekeeper does not ask.

### Routines and Mac signing

Run `./scripts/mac-install.sh` or `./scripts/mac-install.sh --local` for ordinary updates.
Without an Apple signing identity the installer signs ad hoc. With a certificate but no matching
app and Agent Host profile pair it uses local signing. Both modes support the
Agent Host Routine runner on a compatible NStack. The old `--allow-unprovisioned`
option remains available. For a build-only check use `--local --no-install`.
For an isolated upgrade, set `AMBULANDO_INSTALL_DIR` to a disposable directory
and add `--local --isolated`. This never opens the copy or quits a running app.

Unlock Ambulando and turn on Agents. Open **Routines → Devices** without
selecting a channel. A workspace manager confirms the device name and
installation fingerprint and chooses **Enrol in workspace**. The encrypted
Agent vault reuses one Nostr installation key across workspaces. Each workspace
has its own device binding and group grants. The human signs enrolment and
the installation signs execution. The agent keeps its own identity.
See [setup and migration](routine-mac.md).

`--preflight` and `--require-dp-keychain` still check the optional strict signing
configuration, including the legacy Routine XPC profile. Existing protected
vaults cannot be downgraded. Invalid pinned identities and profiles stop the
installer. Keep the old signing setup to run existing P-256 bindings.

### Encrypted local vaults and signing modes

Both `Ambulando.app` and `AmbulandoAgentHost.app` store their secrets in separate AES-256-GCM encrypted local vaults
(`Identity/mac-secrets-vault.v1.json` and `~/Library/Application Support/AmbulandoLocalAgent/vault/agent-secrets-vault.v1.json`),
each wrapped by a single device-only random 256-bit key:

- **Local install without matching app and Agent Host profiles:**
  The installer signs ad hoc or with a local certificate and installs
  both `Ambulando.app` and `AmbulandoAgentHost.app` with **no Apple developer provisioning required**.
  The personal vault uses a device-only login Keychain key with the default executable ACL. It stores the independent
  agent key in an authenticated, insert-only slot. The app supplies only that key to its verified companion.
  - Only the first personal wrapping-key lookup per app launch may request approval. Cancellation consumes
    that opportunity. PIN retries, helper retries and legacy imports run without interaction.
  - Workspace flags, current epochs and historical keys use this same vault. On first access the app checks
    the original service and account silently and verifies imported bytes by decrypting the saved entry.
    If an ad-hoc upgrade loses silent access to old workspace items, reconnect with the same identity.
    Background sync can import a server delivery after authenticating it for the recipient, workspace
    and epoch. An inaccessible current-epoch marker requires a verified delivery for the current epoch.
    Mac remembers encrypted mode before attempting recovery. If recovery fails, a later disabled
    response cannot enable plaintext writes, even after a restart.
    The app leaves legacy items and existing vault keys intact. If a delivery is missing, ask a key
    holder to deliver keys from a device that retains the missing epoch. Pending writes stay queued.
    Preserve the vault and its wrapping key. A missing wrapping key or damaged slot blocks recovery. See [agent recovery](mac-local-agent.md#helper-vault-recovery).
  - Run `python3 scripts/check-mac-keychain.py` when adding or changing credential storage.
- **Provisioned Data Protection Keychain install (automatic with matching app and Agent Host profiles):**
  embeds separate `Contents/embedded.provisionprofile` files and isolates each bundle to its own Data Protection Keychain
  access group (`<TeamID>.studio.otherstuff.ambulando.mac` vs `<TeamID>.studio.otherstuff.ambulando.mac.agent-host`),
  checking expiry, signing-certificate membership in `DeveloperCertificates`, Team ID, exact `application-identifier`,
  `keychain-access-groups`, macOS `OSX` platform, and independently verifying all three signed bundles before install or
  `--package`.
  - **Prompt expectations (provisioned):** **0 Keychain prompts** across rebuilds and relaunches after migration. An
    existing ad-hoc `login_keychain` vault upgrades automatically with verified byte-for-byte read-back on first launch of
    a provisioned build.
- **No silent downgrade:** an ad-hoc or unprovisioned build never overwrites an existing Data Protection Keychain
  installation in `scripts/mac-install.sh` and never opens or downgrades an existing Data Protection Keychain vault at
  runtime (including build-266 vaults); both fail closed and leave existing data untouched.

#### Provisioning profiles for Routines

1. **Check your signing certificate:** run `security find-identity -v -p codesigning` and note the identity you want to
   use (*Developer ID Application* for local release/ZIPs, or *Apple Development* for development-signed installs on
   registered Macs). For *Apple Development* certificates, the parenthetical suffix in the display name is your user ID
   rather than the Team ID; the installer derives the 10-character Team ID from the selected public certificate's
   Subject `OU` field matched by SHA-1 fingerprint. If multiple certificates share a name or you want to pick a specific
   one, set `AMBULANDO_SIGN_IDENTITY` to its 40-character SHA-1 hash.
2. **Create or confirm three explicit macOS App IDs** under that same Team ID in the Apple Developer portal (Identifiers →
   App IDs → macOS, explicit Bundle IDs — not wildcards):
   - `studio.otherstuff.ambulando.mac` (main app)
   - `studio.otherstuff.ambulando.mac.agent-host` (companion local-agent helper)
   - `studio.otherstuff.ambulando.mac.routines` (Routine XPC service)
3. **Create three matching macOS provisioning profiles** (Profiles → macOS):
   - Use **Developer ID** profiles if signing with *Developer ID Application*, or **macOS App Development** profiles
     (including this Mac's provisioning UDID from System Information → Hardware) if signing with *Apple Development*.
   - Select the **exact signing certificate** from step 1 in all three profiles so it appears in `DeveloperCertificates`.
4. **Make all three `.provisionprofile` files available to `scripts/mac-install.sh`**, either by copying/double-clicking them
   into Xcode's Provisioning Profiles folder (`~/Library/Developer/Xcode/UserData/Provisioning Profiles/` or
   `~/Library/MobileDevice/Provisioning Profiles/`) for automatic discovery, or by passing them explicitly:

```sh
AMBULANDO_ROUTINE_PROVISIONING_PROFILE=~/Downloads/Ambulando_Routines.provisionprofile \
AMBULANDO_MAC_PROVISIONING_PROFILE=~/Downloads/Ambulando_Mac.provisionprofile \
AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=~/Downloads/Ambulando_AgentHost.provisionprofile \
zsh scripts/mac-install.sh
```

#### Failure recovery

- **Installer stopped during prerequisite or readiness checks:** your existing `/Applications/Ambulando.app`, sandbox
  container (`~/Library/Containers/studio.otherstuff.ambulando.mac/`), local agent state, and legacy login-keychain
  items are completely untouched. Nothing was replaced.
- **Expired or missing profile:** download a fresh unexpired `.provisionprofile` for each bundle ID (`studio.otherstuff.ambulando.mac`,
   `studio.otherstuff.ambulando.mac.agent-host` and `studio.otherstuff.ambulando.mac.routines`) and re-run the installer.
- **`DeveloperCertificates does not include signing certificate <SHA1>`:** the profile was issued for a different
  certificate (for example an *Apple Development* profile used with a *Developer ID Application* certificate, or a
  rotated certificate). Either regenerate the profile with your current certificate selected, or select the certificate
  that matches your profile via `AMBULANDO_SIGN_IDENTITY="<40-char-SHA1>"`.
- **Bundle, Team ID, or access-group mismatch:** confirm `AMBULANDO_MAC_PROVISIONING_PROFILE`, `AMBULANDO_ROUTINE_PROVISIONING_PROFILE` and
  `AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE` point to their own macOS (`OSX`) profiles (not iOS
  `.mobileprovision` files), and all use the same 10-character Team ID as your signing identity.
- **Locked keychain or ambiguous identity:** unlock the login keychain in Keychain Access, or pass the exact 40-character
  SHA-1 hash from `security find-identity -v -p codesigning` in `AMBULANDO_SIGN_IDENTITY`.
- **Existing legacy login-keychain recovery:** legacy login-keychain items are migrated once with read-back verification
  and left intact for legacy recovery; the installer preserves the app container across updates. To verify an installed
  bundle's signature and isolated entitlements directly, run:

```sh
codesign --verify --strict --deep /Applications/Ambulando.app
codesign -d --entitlements - --xml /Applications/Ambulando.app
codesign -d --entitlements - --xml /Applications/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app
```

`scripts/source-bundle.sh` writes `dist/ambulando-native-source-<commit>.zip` (the committed tree, via `git archive`).

## Desktop layout and commands

- One main window (minimum 900 × 600) with Home, Unread & Active, scopes, channels and the workspace switcher in a
  resizable sidebar. Deck, Chat, Tasks, Docs, Files, optional Agents/Context and Toolbox sit horizontally above main
  content and remain visible on record screens. Chat is optional from Mac build 114 (Settings → Sections → Show Chat, initially off). The window toolbar has sync status, Search, Browser and Settings.
- The in-app browser (with `window.nostr`) is its own window; **Back to Ambulando** or closing it ends the browsing
  presentation, and websites can then no longer ask for signatures.
- From Mac build 406, **Refresh page** beside the address reloads the active web tab. Blank tabs and installed
  sites omit it. Forward appears when available. The browser menu still offers Stop loading.
  Nostr requests show the site, origin and permission scope in a scrollable review. Deny and Allow once stay
  visible. Always allow for this site remembers the displayed scope for that origin and account.
- **Refresh data** (build 99) is available beside the sections, in an open conversation, in the browser bar and from
  Account or ⌘R. It updates the selected workspace and current view while keeping navigation, unsent replies,
  pending attachments and document edits. A spinner indicates work; the result icon explains completion or failure.
  The browser menu's separate **Reload web page** action reloads that website. Refresh data leaves web pages and
  their unsent forms alone.
- Each canvas opens in a window of its own (build 22), so it can sit beside the main window or go full screen. The
  window keeps its own navigation (documents, tasks and boards opened from the board, with Back); a conversation opens
  in the main window's thread view, which comes forward, and a linked canvas opens another window. Edit from the
  pencil menu: **+** adds an item from this Mac, a new whiteboard, text, shapes or an arrow; a selected element has its
  own bar (edit text and size, arrange, duplicate, delete).
- Images open in a lightbox over the window (build 22): pinch, the zoom buttons or a double-click enlarge them; Esc, a
  click outside or ✕ closes it; **Open in Preview** hands a copy named with the image's type to Preview.
- Chat composer: Return sends (or saves the active message edit), Shift-Return or Option-Return starts a new line. Edit a sent message in place, choose a person or bot with `@`, then Save or Cancel; the unsent reply stays separate. See [message editing](message-editing.md). Paste or drop images and files into the reply composer,
  or use the paperclip (**Attach files**) or Photos button.
- Files: Download (checksum verified), Preview (Quick Look), Share, **Save As…** and **Open in Default App**.
- Settings, Search, document editing, unlock and management open as sheets over the window.

| Shortcut | Action |
| --- | --- |
| ⌘1 … ⌘8 | Sections, in top-bar order (Deck, Chat, Tasks, Docs, Files, [Agents], [Context], Toolbox) |
| ⌘[ | Back one screen in the current section |
| ⇧⌘H | Home (all workspace activity) |
| ⌘F | Search saved messages, tasks, documents and files |
| ⇧⌘B | Browser window · ⌘T new browser tab |
| ⌘R | Refresh data for the selected workspace and current view |
| ⇧⌘L | Lock now / Unlock… |
| ⌘, | Settings |
| ⌃⌘S | Show or hide the sidebar |
| ⌘+ · ⌘− · ⌘0 | View › Increase, Decrease and Actual Text Size (the app's text, kept across launches) |

## Apps launcher and management (Mac build 116)

The Deck Apps launcher shows installed apps without an empty Workspace apps section,
installation instructions or a reconnect form. **Manage apps in Toolbox** retains
File app installation and workspace app recovery. A failed app refresh still shows
a short explanation and **Retry apps**, even when no entries could be loaded.
This is a presentation change;
it does not remove installations, approvals, File pins, collections or history.
iPhone/iPad presentation and the runtime protocol are unchanged.

The workspace installation/recovery controls originated in the v3 runtime in Mac
build 108 (`96e7eae`); the File app installation controls originated in Mac build
107 (`a1f4c5b`). Build 112 (`a6b4c8a`) scheduled workspace app refresh through the
normal keyed sync engine. These controls do not establish a cause for an unrelated
sync/upload failure. To diagnose one, record the installed build, failing action,
Refresh data result and **Settings → Export diagnostics**. A passing fixture test
does not establish live Tower access or behavior on another Mac.

The isolated Mac Test launcher check uses the actual AppKit/SwiftUI presentation:

```sh
'build/mac-sync-test/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacAppsPresentationCheck
```

## Differences from the iPhone app

- **Background refresh:** macOS has no `BGAppRefreshTask`. While Ambulando runs (also with its window closed) changes
  arrive live and unsent work is retried; after quitting, nothing syncs until it is opened again. *Refresh while
  locked* (the iPhone's read-only background credential) is therefore not offered on the Mac.
- **One main window:** the model holds one navigation (section, context and open records), so a second main window
  would mirror the first. Independent windows per workspace or record would need per-window navigation state; not built.
- **Sections:** each section keeps its open record and path when you switch, but only the visible section is drawn, so
  a list's scroll position starts at the top again (on the iPhone it is kept). Drafts are kept either way.
- **Keychain and staying unlocked:** as on the iPhone, after you enter your PIN the app stays unlocked across relaunch
  by keeping the session key until **Lock now**, removing the identity or disconnecting. On the Mac, the
  human app's `device-secret`, `session`, and `background-read` slots live inside its own encrypted local vault
  (`Identity/mac-secrets-vault.v1.json`) wrapped by one device-only random key in the macOS Data Protection Keychain
  (when provisioned) or a personal login Keychain key with default per-executable ACLs (on ordinary local ad-hoc
  builds), always separate from the companion helper's vault and key. Status checks inspect only non-secret vault metadata
  without reading secrets. PIN protection, trusted-session resume, durable lock/revocation markers (`session.revoked`,
  `background-read.revoked`), and background-reader policy rules remain unchanged. Use **Lock now** (⇧⌘L) when you
  step away; the PIN is then needed again.
- **Not verified on the Mac:** real-device signed/provisioned Data Protection Keychain round-trips and live real-Mac
  Keychain ACL prompts / legacy login-keychain migration on Pete's MacBook (verified locally with synthetic wrapping-key
  stores, synthetic legacy readers, stubbed installer regressions, and an isolated real ad-hoc release build & package),
  an authenticated workspace session with a real member identity (live checks used the public NIP-19 test key, which
  has no workspaces), Intel Macs, and external pointer automation on the release app. The Debug new-thread harness
  below runs in-process AppKit interactions on sample data; there is no Mac XCTest UI target.
- Push notifications and FIPS transport are not part of either app.

## Sample data

Use the dedicated **Ambulando Test** app for unattended automation. It starts in labelled sample mode without launch
flags, uses fixture credential files instead of Keychain, and has a separate test bundle/container/settings domain.
See [Test apps](test-apps.md) for both platforms, readiness timeouts, relaunch/reset and fail-closed checks.

```sh
./scripts/test-app.py mac --reset
```

Normal Debug builds retain their explicit `-AmbulandoUITestFixture` demo hook and fixture-only Keychain services.
Release builds refuse a requested fixture launch instead of silently starting a production session.

## Editing documents on the page

A document opens as a white page with dark ink on a faint lavender surround, in light and dark mode alike, with
comments in the right column. **Edit** (or **Continue editing** when a draft exists) turns the page itself into the
editor: the title becomes a field, a formatting bar appears above the page (text style and headings, bold, italic,
strikethrough, inline code, link, bulleted, numbered and task lists, quote, code block, divider, undo, redo; the usual
shortcuts such as ⌘B and ⌘I work), and **Cancel** and **Save** (⌘S) sit beside it. The lease state and unsaved changes
show under the title. Cancel with changes asks whether to keep the draft on this Mac or discard it. In a narrow window
the bar takes two rows and the less used tools move into a More menu. The page follows the app's text size.

The editor is the web app's own document editor (Tiptap with sol's schema), built into the app (`BoardEditor/`,
`document.html`) and shown in a web view with no signer, keys, network or website data; the app hands it the stored
document and its images and takes the edited document back. Rich documents keep every node, attribute and mark the
editor does not know (unknown nodes appear as a "kept unchanged" chip), and anything the user did not change is written
back as the stored JSON. Markdown documents are edited formatted and saved as Markdown; blocks the user did not change
keep their exact source. Pasted or dropped images and files go through the same paste pipeline as chat (metadata
stripped, uploaded with Retry and Remove; Save waits until they are done). Saving uses the edit lease and version
checks as before: someone else's newer save turns yours into a recovery copy and keeps your draft. Read mode keeps
the native renderer with text selection and the **+** comment control. Canvas documents open this screen too.

## Documents and content paste (Mac build 2)

Documents use white paper and dark text independently of the window theme. Comments and replies stay in a separate
right column with their own scroll area and a pinned composer. Select text in a native paragraph or heading and use
its **+** control to quote and comment. A thread's **Locate text** restores the highlight; deleted or ambiguous text
is labelled **Original selection unavailable**. Rich documents store the web's UTF-16 ProseMirror positions and quote
in comment metadata, with the source row version. Markdown selections use line/quote metadata instead of inventing
ProseMirror offsets. Existing rich structure, images, formatting and unknown JSON nodes remain intact.

Selection is within one native text block; dragging across separate paragraphs is not supported. Complex cells with
multiple paragraphs or inline objects can retain the standard rich renderer without a selection-comment control.
Unknown nodes remain visibly preserved rather than acquiring misleading anchors. A moved quote is located only when
it has a single unambiguous match.

Explicit image/file paste uses workspace storage in chat/thread composers, message editing, task comments, task
create/edit descriptions, document comments/replies, document creation/body/block editors, channel descriptions and
context prompts, and scope descriptions. Content fields use a bounded native text viewport, with visible upload state,
Remove and Retry. Paste inserts at the selection/caret; Send/Create/Save remains a separate action. Unresolved upload
placeholders cannot be committed. Document inserts become real rich image/file nodes. Names, titles, search/filter,
URLs, identity/PIN and other scalar settings retain ordinary text input. Text paste follows the native text path.

Ordinary rich-text links inherit the app's browser route. Toolbox, Deck and Context app launchers use the same signed
browser. Sandboxed HTML naplets have no signing bridge; a link leaves them only through the explicit browser-tab
handoff. Public-key/signature consent, origin/frame checks and lock/closed-window rejection remain in the shared
browser broker. **Open in Safari** remains an explicit browser-menu choice.


Mac Deck is a spatial dashboard: welcome/context and Apps/My Agents above an inbox with pins and canvases alongside.
At narrow widths the same panels stack vertically, with no horizontal swipe carousel. My Agents reads the existing
Tower actor-owned `/me/autopilot-agents` settings and opens configured secure URLs in the signed browser; it does not
add direct Autopilot session control. Its cached list is scoped to the connection and workspace, with an explicit Retry
when loading fails.

## Naplets, focused threads and About (Mac build 5)

Build 5 is Mac build 4 plus the shared iPhone/iPad build 17 changes: live naplets (conversation, document, HTML, task
tree), board rename and draft recovery, the focused thread card over the current window (Escape closes it), and
Settings › About with separate Version, Build and Platform rows from the installed app's Info.plist. It is signed with
Developer ID and **not notarized**.

## Navigation, launchers and text size (Mac build 4)

- The section bar is a plain row of buttons. A horizontal scroll view had swallowed real mouse clicks (accessibility
  presses still worked); when the labelled row does not fit, the same buttons show icons with the name as tooltip.
- The Tabs sheet has a real size on the Mac (it had collapsed to its toolbar): it lists, selects, opens and closes tabs.
- Deck Apps and My Agents are stacks like the web's: the first launcher with up to two card edges behind it; clicking
  the stack lists every launcher in a popover. Logos come from local bytes only: public HTTPS icons and favicons through
  the credential-free avatar cache (thumbnail PNGs on disk, shown offline), `storage://` icons through the signed file
  cache. Initials show until a logo loads and stay when none does.
- **Text size:** macOS SwiftUI ignores Dynamic Type sizes, so the app's text styles go through `Font.amb` and
  `TextScale` (0.85× to 2×, View menu and ⌘+ ⌘− ⌘0). It applies to every window and sheet, including list rows
  (`appRowTextSize`). System pop-up menus, list section headers and footers, and web pages keep their own size. The
  shortcuts act in the main window and its sheets; in the Browser window use the View menu.
  The iPhone and iPad keep Dynamic Type.
- Channel settings, Settings and scope pages use grouped, scrolling forms sized to fit the smallest window. Small modal
  forms (New channel, Rename thread, Get it done, document/artefact/wiki/board create, Move document, Edit task,
  checkpoints, browser favourites) use the shared [modal-form sheet](modal-forms.md) from Mac build 231.


## Layout regression checks

Mac build 7 retains both `HSplitView` children when the sidebar is hidden. The sidebar becomes zero-width,
noninteractive and hidden from accessibility; showing it restores its resizable width range. This avoids rebuilding
the detail hosting hierarchy during a toggle. Canvas layout, selections and drafts remain in the existing views.

Mac build 343 keeps the sidebar content at least 168 points wide inside a clipped overlay. Only the
outer pane collapses to zero. This prevents hidden labels from wrapping and increasing the minimum
height of the split view. Control-Command-S toggles the sidebar even when the header is out of reach.

Run `bash scripts/tests/mac-sidebar-layout.sh` on a Mac to check repeated collapse and reopen at
900 × 600, 1920 × 600, 900 × 1080, 1448 × 815 and 1920 × 1080. The isolated SwiftUI window uses the production pane and
divider with sample labels. It checks the toggle bounds, detail height and restored divider position.

The Mac composer measures a detached prefix only until the six-line viewport is full, and caches up to eight width
results for the current text, font and line limit. It does not resize the live text container during measurement.
This keeps a long pasted report from being fully typeset for every speculative SwiftUI layout proposal.

Run the AppKit measurement regression check on a Mac:

```sh
swiftc -parse-as-library Ambulando/Views/MacComposerMeasurement.swift \
  scripts/tests/mac-composer-measurement.swift -o /tmp/mac-composer-check
/tmp/mac-composer-check
```

For automated UI checks, launch a separate Debug sample-data app and run:

```sh
swift scripts/tests/mac-sidebar-regression.swift <fixture-pid>
```

The script refuses apps without the sample-data banner. It checks repeated Canvas navigation toggles/resizes,
other sections, and long composer draft readback without sending. It uses accessibility actions, not physical
mouse/keyboard input, and leaves a sample draft in Chat.

For further UI validation, use an isolated Debug sample-data app (never reset an everyday app's identity or store):

1. Open Deck → Launch board. Repeatedly hide/show the sidebar and resize between 900 × 600 and 1440 × 900.
   Check the same board, selected naplet, viewport, editor draft and toolbar remain available.
2. Repeat with a conversation naplet selected and while its composer contains a long multiline draft.
3. In Chat, enter a large multiline report and a long unbroken line; resize and toggle navigation, then edit, select,
   delete and type again. Check the composer stays at most six lines and the draft remains intact without sending.
4. Repeat navigation toggles in Tasks, Docs, Files, Toolbox and Deck, including document comments/editing.
5. Check deactivate/reactivate and window close/reopen. Real sleep/wake and authenticated Tower checks must be
   reported separately from fixture or simulated lifecycle checks.

The reported build 5 exception did not include its reason string. Sidebar hierarchy changes are a plausible trigger,
not a proven explanation of that historical exception. The separate long-message hang report directly identified
full-draft composer measurement on the main thread.


## Channel name input regression

Mac build 75 gives New channel an explicit prompt and a hidden duplicate label with a rounded
native text-field border. A grouped macOS Form otherwise places the title on the left as static
text and leaves a separate unmarked editing area on the right. The visible example text must
belong to the editable control, as it already does in existing-channel rename.
Workspace management presents this existing channel sheet directly: pushing its NavigationStack
inside the management stack hid Create behind the enclosing Done action on macOS.

Build `AmbulandoMacTest`, then run the isolated real-window check:

```sh
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacChannelNameCheck -AmbulandoFixtureAdmin
```

The check opens Settings and its nested workspace-management sheet, navigates to New channel,
clicks the visible left side of the name row at default size, sends a native key event, enlarges
the sheet to expose the lower fields, transfers focus through
description/context and back, creates the sample channel and checks saved values, then renames
that existing channel in an independently hosted settings view. The check does not establish the
parent management list refreshing after creation. `WorkspaceAdministrationUITests.testChannelNameFromWorkspaceScopesAcceptsEditingAndCreates`
checks the corresponding iPhone management path. These checks use synthetic local transports;
they do not establish hardware input, real Tower acceptance, or installation on Pete's MacBook.

## New-thread interaction regression

Mac build 11 fixes a presentation input trap: the app disabled its background when either a thread or New thread
was open, but chose the existing-thread overlay for both states. Since there was no existing thread, nothing appeared.
The presenter now chooses the existing-thread panel when a thread exists, otherwise the New thread panel when composing.
The background remains inactive only while a modal is shown.

The reusable in-process AppKit harness runs against the actual Mac Test window. It uses a fresh fixture database
and synthetic credential files, never normal account storage or Keychain. It exits nonzero on an assertion failure
or after a 180-second timeout. Release builds contain no harness code.

```sh
./scripts/test-app.py mac --reset
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression > tmp/docs/handoffs/mac-thread-regression.log 2>&1
```

Checks cover Deck +, native text entry, mention selection, Cancel, draft-preserving reopen, local mouse clicks through
the real window, narrow/wide resizing, modal expand/restore, macOS fullscreen when available, outside-click dismissal,
fixture-backed submission, closing the accepted thread, and underlying section navigation after dismissal. Each capture
is emitted as a `SNAPSHOT_BASE64 <name> <PNG base64>` line in the log; ordinary action and assertion lines remain readable.
`OS_FULLSCREEN entered=false` explicitly records an unavailable fullscreen check rather than treating it as verified.

These checks exercise AppKit hit testing and accessibility actions inside the process. They do not establish external
hardware mouse/keyboard delivery, a real-account Tower round trip, Intel execution, or notarization.

The post-save checks require the accepted message to render, then create twelve replies in the same fixture thread
and twelve other inbox conversations while resizing and expanding/restoring the open panel. The replies are fetched
through the normal sync transport and must reach both the local store and the rendered thread. The reply composer
must accept an unsent draft, the panel must close, and Chat navigation must respond. Four further create/send/close
cycles include multiline Markdown and tables. Each completed thread emits `POST_SAVE_PASS` with reply count and its
maximum measured response interval. A 100 ms main-actor heartbeat spans submission and rendering; a delay of two
seconds fails the run, and an independent watchdog bounds a main actor that never resumes. These are responsiveness
guards, not frame-rate measurements or proof that shorter hitches cannot occur.

To reduce an intermittent failure, add `-AmbulandoMacPostSaveOnly` to skip the earlier cancel/fullscreen/outside-click
sequence and run five create/send/close cycles. Add `-AmbulandoMacPostSaveStatic` to omit window resizing and modal
expand/restore, and/or `-AmbulandoMacPostSaveNoSync` to omit the added member replies/inbox conversations. Normal send,
thread/channel refresh and query paths still run in the latter control. `POST_SAVE_STEP` records the active options
and the last attempted sizing/sync step. All modes still require both fixture and Mac regression launch flags above.

Use `-AmbulandoMacPostSaveThreadOnly` to add only current-thread replies, or
`-AmbulandoMacPostSaveInboxOnly` to add only other inbox conversations. Combine either with
`-AmbulandoMacPostSaveOnly -AmbulandoMacPostSaveStatic` for a single-factor control. The inbox-only static control
asserts that the native message action button and composer retain object identity. Menu checks open the real AppKit
menu and select Copy message and Copy reference; repeated sends also close/reopen the rendered thread and check the saved
draft. Run the original combined sequence repeatedly, because a single pass can miss failures around cycles three
to five. Run responsiveness checks without first-boot simulator/setup workloads competing for the host.

Thread queries use exact local conversation change scopes for message/thread/outbox updates; unknown scopes, global
resets and access removals still reload safely. Message moves invalidate both old and new conversations. Public
profiles, members, agents, pending edits/deletes and reactions remain query inputs. Unchanged message cells compare
only their own reactions/writes, retaining their control state when another row changes. On Mac the visible message
action control is a stable native button; its menu is built when opened, avoiding SwiftUI popup-adaptor updates during
background layout. The iPhone keeps its existing menu. The contextual actions remain available on both platforms.

Keep a post-save beachball separate from the build 11 presentation input trap. A short stackshot in AttributeGraph,
RootGeometry or `sizeThatFits` identifies sampled layout work, but does not by itself establish a deadlock, a callback
loop, or a specific expensive view. A passing fixture run cannot establish that a historical real-account hang is
fixed. Preserve failed-run logs as well as passes; report an earlier assertion failure separately if it prevents the
post-save checks from running. For a reproducible stall, retain the last action/heartbeat, capture a process sample
while stalled, and reduce the fixture to the smallest triggering content/update sequence before changing production
layout. Operational reports, logs and captures belong in ignored `tmp/docs/handoffs/`, not tracked product docs.


Mac thread rendering uses direct measurement of a bounded 50-message page rather than lazy layout estimates.
Earlier replies and Newer replies provide navigation across all 500 messages loaded by the thread query. The root
keeps its replies rule only on the page containing the root; a reply is never relabelled as the root. Closing while
reading retains the first visible message for this app session, scoped to the connection/workspace/thread. New
replies preserve an older page; sending returns to the latest page. iPhone and channel history remain lazy.

Add `-AmbulandoMacThreadCapacity -AmbulandoMacPostSaveOnly -AmbulandoMacMenuProbe -AmbulandoMacPostSaveStatic`
to the Debug fixture harness to load 500 rows, assert at most 50 native message controls, navigate all pages in both
directions, verify reading-position reopen and older reading during a new reply, and retain the unsent draft.
The two-second heartbeat and independent watchdog remain active throughout loading and page changes.

## Automatic text attachments

In chat and thread composers, a paste over 2,500 Unicode code points, or one that would take the inline text over
10,000 code points, becomes a complete UTF-8 `.txt` attachment. Existing text and the selection stay in place.
The files are numbered, and Undo removes the converted attachment without inserting its contents into the composer.
Direct typing keeps the 10,000-code-point and 40,000-byte inline limits.

Open a staged text card to rename or edit it. The editor shows one bounded page, with size and line counts;
a large single-line paste is split before native text layout sees it. Cancel leaves the staged file unchanged;
Save commits its replacement to the local draft. CRLF, BOM and the chosen Unicode bytes are preserved.

A sent card opens read-only. Copy, Download and Versions keep the original sent object accessible. Edit saves a new
Files version, without changing the signed message. Edits are kept on this device before network work starts;
an interrupted save can be closed with **Keep edit on this device and close**, then reopened and retried. A conflict
keeps the original edit base until **Save on top of latest** explicitly rebases it. If content saved but a filename
change did not, retry completes only the filename change.

The separate Mac Test app has a real-window text attachment check (synthetic clipboard data, scoped restoration):

```sh
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacTextAttachmentRegression
```

Add `-AmbulandoMacTextModalContrast` for a small modal-only visual check. Core text integrity and retry tests live in
`TextAttachmentTests`; `PasteUploadUITests.testAutomaticTextAttachmentPagesRenameAndSurviveOfflineRelaunch` exercises
the iPhone edit-menu paste, bounded reader, rename and offline relaunch against the isolated Test app.

## Channel Messages regression (build 19)

Build 19 prevents a delayed saved draft read from undoing intentional local clearing. A newer external draft can
still restore the message selected with Edit. This is a confirmed composer ordering correction; the historical
real-account channel beachball remains unreproduced and its cause unconfirmed.

Run the isolated native check after building `AmbulandoMacTest`:

```sh
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacChannelRegression
```

The check seeds variable-height plain and table history, then exercises five top-level sends through the button
and Return key, acceptance exactly once, rendering, incoming sync, resizing and further
typing/clearing. It explicitly scrolls to reveal an accepted row if a resize left it outside the lazy list's
visible rows; automatic follow-latest after resizing is not established by this check. It also directly checks stale
versus newer draft adoption for both text and attachment-only drafts. The shared heartbeat and watchdog apply.
These fixture checks do not establish a real Tower round trip or resolve the historical freeze report. The installed
normal app is never replaced or quit by this check.

## Rich thread reading (build 21)

Mac messages use a readable text measure (up to 800 points at Actual Text Size), extra leading between wrapped lines,
and consistent paragraph gaps. Numbered and bulleted lists keep a shared marker gutter, with more space between
multi-block items than between the paragraphs inside an item. Quotes have a quiet inset surface and a left rule;
nested quotes and lists remain inside their parent. Headings keep their native weight and size. The measure and
spacing follow View › Text Size and shrink to fit narrow threads. iPhone and iPad retain compact text spacing.

Run the isolated real-window presentation check after building `AmbulandoMacTest`:

```sh
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacRichFormattingCheck
```

It syncs a synthetic long reply with paragraphs, multi-paragraph ordered items, nested lists/quotes, emphasis,
mentions, links, large list numbers, task items, code and a table. It captures the top/middle/bottom at normal,
narrow and expanded window sizes, plus larger text, and checks horizontal bounds, unchanged stored content,
message menu actions and unsent draft retention. It uses the existing harness heartbeat and watchdog. Captures
and logs belong in ignored `tmp/docs/handoffs/`; these sample checks do not validate a real Tower session.


## Document windows (build 95)

Open a document in View mode, then choose **Open in New Window** above the page. Save or finish any active edit
first; the action is disabled during editing and explains this requirement. The existing reader/editor opens in a
resizable Mac window with the document and workspace in its title. You can navigate sections, scopes, channels and other
documents in the main window while continuing to read, comment and save in the document window. Each distinct
document can have its own window. Opening the same document again shows **Show Document Window** and focuses its
existing window rather than creating another editor.

The document retains its original signer, connection, workspace, app and document identity. If the main window
switches workspace, the loaded document stays visible with editing/actions disabled and a notice to return to its
workspace. Locking or changing account hides the document. Returning to the original unlocked workspace enables
the same page again. Editing across workspace/account switches is deliberately suspended; windows never retarget.
Document windows are not restored automatically after quitting.

Closing a document window (or quitting) captures current editor input and review state locally before retiring its
single editor session. A failed local checkpoint keeps the window open. Unsynced edits remain a local draft and can
be recovered by reopening the document; use the existing **Save** action to publish them to Tower.

The implementation opens the existing shared document view in an AppKit window from reader mode. An active inline
edit must be saved or finished before pop-out; transferring an active editor is not supported. The main route offers
a focus-window action instead of a second editor. It reuses document permissions, comments, wiki links and the guarded
saver. The document action row stays with the page. Saver/upload references belong to the captured editor's workspace. iPhone keeps its existing toolbar and has no pop-out action.

Run the isolated native regression after building `AmbulandoMacTest`:

```sh
xcodebuild -project Ambulando.xcodeproj -scheme AmbulandoMacTest -configuration Test \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/test-mac \
  -skipPackagePluginValidation build
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacDocumentWindowCheck
```

The regression uses a local stand-in Tower and a throwaway Test identity. It checks native window identity,
repeat-open focus, main-navigation independence, multiple documents, resize, guarded Save, workspace suspension,
offline close/reopen draft recovery and lock privacy. This does not establish a live Tower round trip or installation
on another Mac. Deliver source through GitHub `main`; Pete pulls and builds on his MacBook separately.


## Deck DM profile labels (Mac source build 110, iPhone/iPad source build 111)

The Inbox heading, chat channel labels and channel pins use the existing public
kind-0 display name/name resolver. Profile arrivals refresh the visible Inbox and
already selected channel pins. A complete validated participant npub remains the
fallback when no name is available. Custom channel titles, unavailable pins,
participant lists and routing IDs retain their existing behavior.

The reusable isolated Mac regression checks the actual shared SwiftUI heading and
chat card before and after a synthetic profile arrives, preserving the selected
context and stored channel:

```sh
xcodebuild -project Ambulando.xcodeproj -scheme AmbulandoMacTest -configuration Test \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/test-mac \
  -skipPackagePluginValidation build
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacDMProfileCheck
```

Core profile/pin/context tests validate the local resolution and unchanged records.
App build and this native window smoke remain required when Xcode's dependency
plugin or module-cache failures prevent execution. Source build numbers do not
establish an installed app or live relay/Tower acceptance on a physical device.


## Reviewed artefact and app fixes (Mac source build 112)

Artefacts expose saved-original export controls and boundary-isolated HTML recovery, including explicit review
of older drafts. Mac Deck includes Workspace and File app launchers. Launcher lists refresh only when visible
and foregrounded or explicitly requested; online runtime authorization remains required. Search adds artefact
and current-channel filters, and Tasks lets Escape pass through when there is no selection to cancel.
See [full native finding disposition](native-review-fixes.md). Build/source delivery and MacBook installation
remain separate; no physical-device acceptance is inferred from local tests.

## Optional Chat navigation (Mac source build 114)

Settings → Sections → **Show Chat** controls the Mac Chat navigation button and
Go menu item. It starts off and persists in this app's local preferences across
relaunches and compatible updates. Turning it on restores Chat in its existing
position after Deck. Hiding the button leaves the current conversation, drafts,
Deck name, default/back routes and explicit conversation links unchanged.
Agents and Context retain their independent switches. Phone/tablet settings and
navigation are unchanged pending their separate parity checks.

After building `AmbulandoMacTest`, run the isolated synthetic checks in order:

```sh
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacChatVisibilityCheck
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacChatVisibilityCheck -AmbulandoMacChatVisibilityResume
```

The first checks the actual Settings switch, section/menu visibility, original
order, narrow/wide mouse navigation, a retained channel draft, and explicit thread
entry with a retained reply while hidden. It leaves Show Chat on. The second
checks that a new process retains that choice, then saves it off. These checks
use only the isolated Test app; they do not establish installation or live-account
acceptance on Pete's MacBook.

## Voice recording (Mac source build 115)

See [voice recording](voice-recording.md) for the composer recorder, input
selection, real meter, review/attach flow and validation limits. The Mac target
requests microphone permission and includes the sandbox audio-input entitlement.
Source delivery does not establish installation or physical-device acceptance.

## Deck navigation refresh reuse (Mac source build 191)

Changing Deck channels fetches task, document and file lists for the selected channel,
while scope and workspace views retain their wider coverage. Navigation reuses a completed
list read for 15 seconds, including agent activity. Navigation joins an existing read without replacing queued explicit refresh or reconciliation
work, avoiding repeated network reads and store invalidations.
Explicit Refresh and live-event reconciliation bypass this navigation reuse. Missing,
incomplete, expired or future-dated baselines are fetched again.

The focused regression is:

```sh
swift test --package-path AmbulandoCore --filter 'WorkTests/testRapidDeck|WorkTests/testDeck'
```

It covers rapid repeats, A–B–A channel changes, explicit refresh, uncached reconciliation
and baseline expiry. This fixes reproduced refresh amplification; it does not establish
the exact cause of a restart-required loading failure on another Mac.

## Personal Inbox on typed workspaces (Mac source build 217)

An existing (typed) workspace keeps its Personal Inbox on typed App Data: a private typed channel with exact reviewed grants, the seven
Inbox tables under manifest version 3 (`45e24eef…900ab` over installed version 2), the typed engine, the workspace manager's
one-confirmation review and approval, and hidden Inbox navigation and Deck activity. Captures made before approval stay on this device and
send with their original operation ids afterwards. See [typed Personal Inbox](typed-personal-inbox.md). The change is source only: nothing
is staged, approved or activated on a workspace, and an installed Mac is a separate fact.

```sh
swift test --package-path AmbulandoCore --filter 'TypedInbox|TypedPersonalInbox'
'build/test-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoFixtureReset -AmbulandoFixtureAppData -AmbulandoMacThreadRegression -AmbulandoMacTypedInboxCheck
```

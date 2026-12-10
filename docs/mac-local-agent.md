# Mac local agent setup (source build 235)

**Settings > Local agent** turns on the integrated Pi Durable agent that `scripts/mac-install.sh` bundles with the app, and walks through the first usable setup. Source delivery is separate from installation and live acceptance on a MacBook.

## What it does

1. **Turn on local agent** registers the bundled helper (`Contents/Helpers/AmbulandoAgentHost`, `SMAppService.agent`). macOS may ask for approval under System Settings > General > Login Items & Extensions; the section shows "Needs approval in Login Items" with a button until then.
2. The helper starts at login, reconnects after sleep and network changes, and keeps **Stop** across relaunch and reboot (its own persisted `desired_state`). The section shows Connected / Connecting / Reconnecting / Offline / Stopped by you, the agent's public key, the Pi Durable and Node versions, and any error text the helper or the app hit.
3. **Enrol in <workspace>** (workspace owner only) adds the helper's public key as an `agent` member through the workspace authority-change route, then the helper subscribes to addressed notifications. Only instructions signed by the enrolling human are trusted. A failure names its code (for example `agent_workspace_membership_required`).
4. **Folders**: the agent reads and edits only granted folders. **Internet**: Off, 24 hours, 7 days or Always, with immediate revoke.
5. **Model access**: your own OpenRouter key (stored only in the helper's Keychain service, never returned), or an installed Claude Code / Codex CLI. Neither needs an Ambulando account. **Ambulando managed (development preview)** skips checkout and hosted subscription but keeps the real parts: your Ambulando identity signs `GET /v1/account` and `POST /v1/grants` to the relay (default `https://ambulando-ai.a.otherstuff.ai`, test billing mode), the helper signs each metered request with the agent key, and the relay admits it only with at least USD 0.21 available. Test credit must be allocated to your account separately; nothing is purchased or funded automatically. Without a grant the section says managed access is not configured; the account/grant response shapes are read leniently and not yet verified live.
6. **First task** runs a real job in a granted folder and shows the host's recorded status, result and error code. With no key the result is `missing_openrouter_key`; inference is never simulated.

## How the app reaches the helper

The helper writes `~/Library/Application Support/AmbulandoLocalAgent/control-endpoint.json` (0600: loopback port, per-launch bearer token, pid). The sandboxed app reads it through a read-only temporary-exception entitlement limited to that folder (`Config/AmbulandoMac.entitlements`) and calls the `local_agent_ipc.v1` routes in `HostControlIPC.swift`: `GET /v1/state`, `POST /v1/start|stop|cancel`, enrol/revoke, folders, internet, provider, key set/clear and `POST /v1/jobs/run-local`. The app keeps no agent keys or provider secrets.

## Checks

- `swift test --package-path AmbulandoLocalAgent` (needs `npm ci --ignore-scripts` in `LocalAgentRuntime`): includes a real Pi Durable probe and the IPC state routes.
- `scripts/mac-install.sh --no-install` builds, stages the helper and Node runtime, and signs everything.
- Not covered by automated checks: SMAppService approval on a signed install, enrolment against a live workspace, inference with a real key.

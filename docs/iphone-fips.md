# Standalone FIPS on iPhone and iPad

In Ambulando, open **Settings → FIPS → Start FIPS**, confirm, and allow iOS to
add the VPN configuration. The same controls appear in **Add a workspace**
when a FIPS address or route is selected. Once connected, continue with the
exact `http://<npub>.fips:<port>` address or workspace code. VPN permission and
confirmation of the exact workspace endpoint are two separate actions.

Use **Stop FIPS** to disconnect. If the VPN was interrupted, check the active
VPN in iOS Settings, then start Ambulando FIPS again. iOS can switch away from
another active VPN when you start Ambulando's. Ambulando only manages its own
VPN profile and installs no on-demand rules. Force-quitting the app may leave
the extension running. The connected label describes the local VPN and
interface. Peer reachability is checked when connecting to the NStack.

## Transport and identity

The extension uses the public Packet Tunnel API with `fd00::/8` mesh routing and
a dedicated DNS endpoint on `10.1.1.1/32`. Only the `fips` DNS suffix uses that
resolver. The extension creates its own device-only Keychain node key,
accessible after first unlock. It does not receive the account's Nostr signer
or share Keychain access with the app or Nostr Browser.

Ambulando requests the local mesh address from its own connected provider.
The request transport requires both that interface and an exact peer/port
grant. It uses the existing numeric peer addressing, interface-bound HTTP/SSE,
NIP-98 and signed file routes. There is no fallback through another VPN,
system DNS, proxy, HTTPS or public storage. Lock clears app grants and closes
sockets. Stop closes FIPS sockets while cached data remains available.
Foreground sync follows the existing scheduler and workspace boundaries.
The iPhone's in-app browser still limits page navigation to HTTPS.

## Build and provisioning

The engine adapter, bounded packet queues, DNS and Swift lifecycle are
derived from Nostr Browser revision
`33161c82e09754c1d2c52c837da711cf88f8a570`. The build script prepares the
pinned FIPS upstream revision with the adapter's iOS patches and uses its
Cargo lockfile. Dependencies and static libraries are generated in
`tmp/ios-fips`. The native app and extension do not link to or launch Nostr
Browser.

Install Rust 1.98.0 and the targets needed by your Xcode destination, then
build the engine before building the iOS scheme. For example:

```sh
rustup target add --toolchain 1.98.0 aarch64-apple-ios aarch64-apple-ios-sim
scripts/build-iphone-fips.sh aarch64-apple-ios aarch64-apple-ios-sim
```

For an Intel simulator, prepare `x86_64-apple-ios` as well. Mac builds do not
need the engine libraries. The production iOS application
`studio.otherstuff.ambulando.native` and its
`studio.otherstuff.ambulando.native.FipsPacketTunnel` extension both need
explicit same-team provisioning profiles with Network Extensions
`packet-tunnel-provider`. Keep the application's existing APNs entitlement.
Verify both embedded profiles and signatures, including device eligibility,
before installing the production bundle in place.

The shipping tunnel requires a physical device. A simulator can exercise
the settings, exact route selection and error recovery UI. With an isolated
account on the phone, confirm the VPN, check the selected NStack descriptor
and signed workspace list, load an existing chat and private file, observe
the live connection, and verify stop/reconnect and background/foreground.
For the conflict check, confirm how iOS transitions with an existing VPN
active and restore the prior selection when done. A signed installation or
a VPN badge alone does not establish those checks.

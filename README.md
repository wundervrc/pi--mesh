# pi--mesh

Drive your Pi Coding Agent sessions from your phone or from another computer, over your own private Tailscale tailnet.

`pi--mesh` runs a small daemon on every machine where you use the `pi` CLI. The daemon keeps each session reachable, the Pi extension bridges your terminal sessions into it and the Flutter app lets you read, resume and steer those sessions from anywhere in your tailnet.

## Download

Prebuilt binaries are on the [releases page](https://github.com/wundervrc/pi--mesh/releases).

- **Android:** APK, ready to sideload.
- **iOS:** unsigned IPA for SideStore or AltStore.
- **macOS:** Universal build for Apple Silicon and Intel.
- **Linux:** x64 build.
- **Windows:** x64 build.

## Mobile chat

The phone uses a compact chat view built for small screens. New messages auto-scroll to the latest and a **Jump to Bottom** button appears when you scroll back through history.

- Drafts are saved per session as you type, so a half written prompt survives switching chats or closing the app.
- Photos work in both directions. Incoming images show as inline thumbnails that open in a lightbox and you can attach photos from the camera or the gallery.
- Any live or saved session can be renamed from the phone.
- **Move to Saved** files a session under saved history, and a session the daemon spawned itself goes to sleep after 30 minutes without RPC traffic. Change the window with `rpc_idle_timeout_minutes` in `config.json`.

## What it does

- Shows every Pi session in one list: live terminal sessions, sessions the daemon spawns itself and saved history from `~/.pi/agent/sessions/`.
- Lets you send prompts, attach images, abort a run, switch model or thinking level and answer permission dialogs from a phone.
- Streams tokens live while the agent works, so the phone mirrors the terminal.
- Installs as a user boot service, so sessions stay reachable after a reboot or a closed laptop lid.
- Links two machines so either one can reach the sessions of the other.
- Stays private: the daemon listens on loopback only and is published exclusively through private `tailscale serve` HTTPS.

## How the pieces fit

```
crates/proto     shared JSON message types for every other crate
crates/daemon    the pi-mesh-daemon binary, the always-on local server
crates/core      MeshClient, a Rust client that streams session updates
extension        pi-mesh-bridge, the Pi extension that bridges terminal sessions
app              the Flutter client for Android, iOS, Linux, macOS and Windows
```

The daemon binds `127.0.0.1:7891` for local clients and `127.0.0.1:7892` for the tailnet, asks Tailscale for private HTTPS on the second one and serializes all traffic as JSON over HTTP and WebSocket. It spawns `pi --mode rpc` when it needs a session of its own and it keeps a table of paired devices.

The extension is a Pi package. For every interactive `pi` terminal it opens a loopback WebSocket to the daemon, registers the session and forwards events. Prompts the phone sends are delivered to the same live terminal, so you can leave a session running in `tmux` and pick it up from the couch.

The app does not need the Rust core. It speaks the same JSON protocol over HTTPS. `crates/core` exists for native hosts that prefer a Rust engine. It also builds as a shared and static library for FFI use.

## Quickstart

Prerequisites on the host machine:

- [Pi Coding Agent](https://www.npmjs.com/package/@earendil-works/pi-coding-agent), the `pi` CLI.
- [Tailscale](https://tailscale.com/download), signed in, on both the host and every client device, all on the same tailnet.
- Rust 1.85 or newer to build the daemon.

### 1. Build and install the daemon

Prebuilt `pi-mesh-daemon` binaries for Linux x64, macOS Universal (Apple Silicon and Intel) and Windows x64 are on [GitHub Releases](https://github.com/wundervrc/pi--mesh/releases). Download the one for your platform and put it on your `PATH`.

To build from source instead:

```sh
cargo build --release -p pi-mesh-daemon
install -m 755 target/release/pi-mesh-daemon ~/.local/bin/
```

Make sure `~/.local/bin` is on your `PATH`.

### 2. Run the one command setup

```sh
pi-mesh-daemon setup
```

It creates the config, installs and starts the user boot service, checks Tailscale Serve and prints a pairing QR code with a `pimesh://pair?...` link.

### 3. Install the Pi extension

Install the published package from [npm](https://www.npmjs.com/package/pi-mesh-bridge):

```sh
pi install npm:pi-mesh-bridge
```

You can also install straight from GitHub, no local clone or npm needed:

```sh
pi install git:github.com/wundervrc/pi--mesh
```

Restart any running `pi` session so the extension loads. Inside Pi, `/mesh` prints the daemon status and `/mesh pair` opens a QR code popup with the `pimesh://pair?...` link.

### 4. Pair the app

The easiest path is to get a QR code on screen and scan it with the built-in **Scan QR Code** button in the Android or iOS app. Any of these shows the code you need:

- `pi-mesh-daemon pair` in a terminal.
- The `/mesh pair` popup inside the Pi TUI.
- The QR code that `pi-mesh-daemon setup` prints on first run.

All three encode the same `pimesh://pair?...` payload. If you cannot scan, open **Pair Machine** in the app and paste the `pimesh://pair?...` link, or type the HTTPS URL and the pairing code by hand.

### 5. Link a second machine (optional)

On machine B, run one of:

```sh
pi-mesh-daemon link pimesh://pair?url=https://host.tailnet.ts.net&code=abc123&host=host
pi-mesh-daemon link https://host.tailnet.ts.net --code abc123
```

On machine A, `pi-mesh-daemon devices` lists the paired devices and `pi-mesh-daemon revoke <device-id>` cuts one off. `pi-mesh-daemon peers` lists linked machines. In the app, **Link Machines** links two machines that are already paired.

## What `setup` does

1. Loads `~/.pi/agent/pi-mesh/config.json`. On first run it writes a random machine ID, your hostname, port `7891` and a random local agent token.
2. Writes and starts the user boot service for your platform: a systemd user unit on Linux, a launchd agent on macOS or a Scheduled Task on Windows.
3. Waits two seconds and then checks `tailscale serve status`. If Tailscale refuses because your user is not the operator, it prints the exact command to fix that. On Linux that command is `sudo tailscale set --operator=$USER`.
4. Asks the running service for a pairing code and prints the QR code, the URL, the code and the `pimesh://` link.

Nothing about the setup is hidden. The config is a plain JSON file, the service file is in the standard location and `pi-mesh-daemon uninstall-service` removes the service and the Tailscale Serve route again.

## Security model

### Loopback only

The daemon binds `127.0.0.1` and nothing else. There is no LAN listener, no wildcard bind and no port forward. It opens two loopback listeners:

- the local port (`port`, default `7891`) for the Pi extension and the CLI. It carries every endpoint, including `/tui` and `/api/local/*`, and is never published.
- the tailnet port (`tailnetPort`, default `port + 1`) for Tailscale Serve. It carries only the device endpoints. `/tui` and `/api/local/*` do not exist on it, and it accepts paired device tokens only.

Tailscale Serve connects from `127.0.0.1` too, so the daemon tells the two apart by the listener a connection arrives on, not by its address or by request headers.

### Private Tailscale Serve

Remote access goes through `tailscale serve --bg --https=443 http://127.0.0.1:7892`, which publishes the tailnet listener on `https://<host>.<tailnet>.ts.net` with a real certificate, visible only to devices on your tailnet. `pi--mesh` never uses `tailscale funnel`, the command that would expose the daemon to the public internet. If port 443 is taken it tries 8443 and then 10000. On every start the daemon also turns off any Serve route that still points at the local port, which older versions published.

### Per-device tokens

Pairing hands the client a random 64 character token. The daemon stores only its SHA-256 hash in `config.json`, so the config does not leak a usable device token. It does hold two other secrets in plain text: the local agent token and, for every linked machine, the device token this daemon uses to reach it. Treat `config.json` like a key file. Every session request and every WebSocket upgrade must present a device token as a bearer header or a `token` query parameter.

Pairing codes live in memory, expire after ten minutes and are single use, so a code that leaks is worthless once it has been used or once the timer runs out.

A second secret, the local agent token, exists only for local clients: the Pi extension and the CLI. Any process that can read `~/.pi/agent/pi-mesh/agent-token` can act on the daemon, and that file is written with mode `0600`. The token is accepted only on the local port. It unlocks `/tui` and `/api/local/*` there, and the device endpoints for the CLI. On the tailnet port it is rejected like any unknown token.

`pi-mesh-daemon revoke <id>` asks the running daemon to drop the device, so its token stops working at once and its open WebSockets close.

Files to know:

```
~/.pi/agent/pi-mesh/config.json    device hashes, local agent token, linked peers with their tokens, machine identity (0600)
~/.pi/agent/pi-mesh/agent-token    port and local agent token for loopback clients (0600)
```

Both files are written atomically with mode `0600`, and the `pi-mesh` directory is created with mode `0700`.

What is not protected: `/api/health` is open on both ports and returns machine metadata (hostname, versions and the tailnet URL) to any device on your tailnet and any local process. CORS is also permissive. Every other endpoint requires a token.

## Building

The workspace uses Rust edition 2024, so you need Rust 1.85 or newer.

### Daemon and libraries

```sh
cargo check --workspace
cargo build --release -p pi-mesh-daemon
cargo build --release -p pi-mesh-core
```

### Linux

```sh
cargo build --release -p pi-mesh-daemon
install -m 755 target/release/pi-mesh-daemon ~/.local/bin/pi-mesh-daemon
pi-mesh-daemon setup
systemctl --user status pi-mesh-daemon.service
```

The unit lands in `~/.config/systemd/user/pi-mesh-daemon.service`. Run `loginctl enable-linger $USER` once if you want the service to start at boot before you log in.

### macOS

```sh
cargo build --release -p pi-mesh-daemon
install -m 755 target/release/pi-mesh-daemon /usr/local/bin/pi-mesh-daemon
pi-mesh-daemon setup
```

The launchd agent is `~/Library/LaunchAgents/dev.wundervrc.pi-mesh-daemon.plist`. The Mac App Store build of Tailscale runs the CLI as root. If `tailscale serve` is refused, run `sudo tailscale set --operator=$(whoami)` once.

### Windows

```powershell
cargo build --release -p pi-mesh-daemon
New-Item -ItemType Directory -Force $env:USERPROFILE\.local\bin | Out-Null
Copy-Item target\release\pi-mesh-daemon.exe $env:USERPROFILE\.local\bin\
& "$env:USERPROFILE\.local\bin\pi-mesh-daemon.exe" setup
```

The service is a Scheduled Task named `PiMeshDaemon` that starts at logon. Tailscale Serve works the same way on Windows: the CLI talks to the Tailscale service and no operator step is needed.

### Flutter app

The app speaks plain HTTP and WebSocket, so one `pubspec.yaml` covers every platform.

```sh
cd app
flutter pub get
```

Desktop builds:

```sh
flutter build linux --release
flutter build macos --release
flutter build windows --release
```

Run them from the source tree with `flutter run -d linux`, `flutter run -d macos` or `flutter run -d windows`.

### Android

You need the Android SDK and a device or emulator. `flutter doctor` should report the Android toolchain as ready.

```sh
cd app
flutter build apk --release       # installable APK
flutter build appbundle --release # Play Store bundle
flutter run -d <device-id>
```

The APK is written to `app/build/app/outputs/flutter-apk/app-release.apk`. Android reaches the daemon through the tailnet URL, so the phone needs the Tailscale app and an active connection.

### iOS

You need macOS with Xcode and a signing team configured in `app/ios/Runner.xcodeproj`.

```sh
cd app
flutter build ios --release
flutter build ipa --release
flutter run -d <device-id>
```

The IPA is written to `app/build/ios/ipa`. The simulator is enough for UI work, but pairing against a real daemon works best from a device that is on your tailnet.

## Configuration

`~/.pi/agent/pi-mesh/config.json` is the only state file the daemon needs.

```json
{
  "machineId": "uuid",
  "hostname": "laptop",
  "port": 7891,
  "localAgentToken": "64 hex characters",
  "useTailscaleServe": true,
  "tailnetPort": 7892,
  "piBinary": null,
  "pairedDevices": [],
  "linkedPeers": []
}
```

Environment variables:

- `PI_CODING_AGENT_DIR` moves the whole Pi agent directory and therefore the `pi-mesh` state with it.
- `PI_CODING_AGENT_SESSION_DIR` points the saved session scan at a different directory.
- `PI_MESH_PI_BIN` sets the `pi` binary the daemon spawns when `piBinary` is unset.
- `RUST_LOG` raises the daemon log level, for example `RUST_LOG=pi_mesh_daemon=debug`.

## Commands

```
pi-mesh-daemon setup              create config, install the service, check Tailscale, print the pairing QR
pi-mesh-daemon serve              run in the foreground, loopback only
pi-mesh-daemon pair               print a pairing QR and link for a running daemon
pi-mesh-daemon devices            list paired devices
pi-mesh-daemon revoke <id>        revoke a paired device
pi-mesh-daemon link <url|link>    link another machine, with --code when needed
pi-mesh-daemon peers              list linked machines
pi-mesh-daemon install-service    install and start the user boot service
pi-mesh-daemon uninstall-service  stop and remove the user boot service and its Tailscale Serve route
```

## HTTP surface

Routes marked local exist only on the local port.

```
GET    /api/health                  machine metadata, unauthenticated
POST   /api/pair                    exchange a pairing code for a device token
POST   /api/local/pair-code         new pairing code, local agent token only (local)
DELETE /api/local/devices/{id}      revoke a paired device, local agent token only (local)
POST   /api/pair-code               new pairing code for a paired device
GET    /api/peers                   linked machines
POST   /api/peers/link              link another machine
DELETE /api/peers/{machineId}       unlink a machine
GET    /api/sessions                session list
GET    /ws?token=...                session stream for the app
GET    /tui?token=...               stream used by the Pi extension (local)
```

## Troubleshooting

- Check the daemon locally: `curl http://127.0.0.1:7891/api/health` should return JSON with `machineId` and `daemonVersion`.
- Check the tailnet route: `curl https://<host>.<tailnet>.ts.net/api/health` should return the same JSON from another device.
- Linux logs: `journalctl --user -u pi-mesh-daemon -f`.
- macOS: run `pi-mesh-daemon serve` in a terminal to see the log. The log is also available through `log show --last 5m --predicate 'process == "pi-mesh-daemon"'`.
- Tailscale Serve refused: run `sudo tailscale set --operator=$USER` on Linux, then run `pi-mesh-daemon setup` again.
- Sessions missing: sessions appear while `pi` runs in a terminal with the extension loaded. Saved history appears once a session has at least one message under `~/.pi/agent/sessions/`. Header-only session files are skipped on purpose.
- Port `7892` taken: set `tailnetPort` in `config.json` to a free port and restart the daemon. Until then it runs without Tailscale Serve.
- Start over: `pi-mesh-daemon uninstall-service` (it also turns off the Tailscale Serve route), delete `~/.pi/agent/pi-mesh` and run `pi-mesh-daemon setup` again.

## License

MIT. See [LICENSE](LICENSE).

Copyright (c) 2026 wundervrc.

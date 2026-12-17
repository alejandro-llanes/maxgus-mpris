# Maxgus MPRIS (`maxgus-mpris`)

Secure, low-latency, multi-server remote media and system audio controller. Exposes Linux MPRIS2 players and PipeWire/PulseAudio volume, output sinks, per-app streams, and real-time audio spectrum over TLS 1.3 + Mutual TLS (mTLS) to a native macOS menu-bar client.

See [PROJECT.md](PROJECT.md) for the full architecture, security model, and development roadmap, and [protocol/SPEC.md](protocol/SPEC.md) for the wire protocol specification.

## Structure

- `protocol/` — Shared Protobuf v1 schemas (`protocol/v1/*.proto`) and wire protocol specification (`SPEC.md`)
- `server/` — Rust Cargo workspace:
  - `maxgus-mpris-core` — Platform-agnostic `MediaBackend` & `AudioBackend` traits and domain models
  - `maxgus-mpris-linux` — Linux D-Bus MPRIS2 backend (`zbus`) + `MockMediaBackend`
  - `maxgus-mpris-audio` — PipeWire/PulseAudio (`pactl`) system audio backend + `rustfft` spectrum provider + mocks
  - `maxgus-mpris-net` — Protobuf v1 codec, ECDSA P-256 CA/PKI, TOFU SAS pairing, persistent trust store, album art cache, TLS 1.3/mTLS WebSocket server, Unix control socket IPC, and mDNS advertiser
  - `maxgus-mprisd` — Main daemon binary (with `systemd --user` unit and macOS `launchd` LaunchAgent)
  - `maxgus-mpris-ctl` — Local administrative CLI
- `client/` — Native macOS 14+ Swift 6 / SwiftUI menu-bar application (`MaxgusMprisClient`)
- `scripts/` — Server installer (`install-server.sh`) and macOS `.app`/`.dmg` packager (`package-macos-dmg.sh`)
- `.github/workflows/` — Automated CI (`ci.yml`) and cross-platform release pipeline (`release.yml`)

## Installation

### Server (Linux `systemd --user` & macOS `launchd`)

Install from a GitHub Release (supports Linux `x86_64`/`aarch64` and macOS `arm64`/`x86_64`, verifying SHA-256 checksums and setting up the user service automatically):

```bash
# Install latest release (uses `gh` when logged in, or `curl` + optional GITHUB_TOKEN)
./scripts/install-server.sh

# Or build & install directly from a local checkout:
./scripts/install-server.sh --local

# Uninstall service & binaries (add --purge to also remove keys/config):
./scripts/install-server.sh --uninstall
```

- **Linux:** Installs `~/.config/systemd/user/maxgus-mprisd.service` and runs `systemctl --user enable --now maxgus-mprisd.service`. View logs with `journalctl --user -u maxgus-mprisd.service -f`.
- **macOS:** Installs `~/Library/LaunchAgents/com.maxgus.mprisd.plist` and loads it via `launchctl bootstrap gui/$(id -u)`. Logs are written to `~/Library/Logs/maxgus-mprisd.log`.

### macOS Client (`.dmg`)

Download `Maxgus-Mpris-<version>-macos-universal.dmg` from GitHub Releases, open it, and drag **Maxgus MPRIS.app** to **Applications**.

To build the `.app` bundle and `.dmg` locally on macOS:

```bash
./scripts/package-macos-dmg.sh --version v0.1.0            # Native host arch
./scripts/package-macos-dmg.sh --version v0.1.0 --universal # Universal (arm64 + x86_64)
```

## Pairing & Usage

```bash
maxgus-mpris-ctl status
maxgus-mpris-ctl players
maxgus-mpris-ctl sinks
maxgus-mpris-ctl fingerprint

# When the macOS client starts pairing:
maxgus-mpris-ctl pair list
maxgus-mpris-ctl pair approve <request_id>

# Audit or revoke paired devices:
maxgus-mpris-ctl clients list
maxgus-mpris-ctl clients revoke <device_id>
```

## Automatic Releases

Push a semantic version tag (`v*`) or trigger the **Release** workflow manually via GitHub Actions (`workflow_dispatch`):

```bash
git tag v0.1.0
git push origin v0.1.0
```

GitHub Actions automatically builds and publishes:
- Server tarballs (`maxgus-mpris-server-<tag>-<target>.tar.gz`) for Linux (`x86_64`, `aarch64`) and macOS (`arm64`, `x86_64`) including `systemd` unit, `launchd` plist, and `install.sh`
- Universal macOS client installer (`Maxgus-Mpris-<tag>-macos-universal.dmg`)
- Standalone `install-server.sh` and `SHA256SUMS.txt`

## Development & Tests

```bash
# Rust workspace unit & end-to-end mTLS pairing tests
cd server && cargo test --workspace

# Swift client Protobuf, CSR, SAS, and interpolation tests
cd client && swift test
```

<div align="center">

<img src="docs/images/app-icon.png" alt="Maxgus MPRIS Icon" width="112" height="112" />

# Maxgus MPRIS

**Zero-trust remote media & system audio control for Linux desktops — from a native macOS menu-bar app.**

[![Release](https://img.shields.io/github/v/release/alejandro-llanes/maxgus-mpris?style=flat-square&color=7c3aed)](https://github.com/alejandro-llanes/maxgus-mpris/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/alejandro-llanes/maxgus-mpris/ci.yml?style=flat-square&label=CI)](https://github.com/alejandro-llanes/maxgus-mpris/actions/workflows/ci.yml)
[![Rust](https://img.shields.io/badge/Server-Rust%20%2B%20zbus-dea584?style=flat-square&logo=rust&logoColor=white)](server/)
[![Swift](https://img.shields.io/badge/Client-Swift%206%20%2F%20macOS%2014%2B-F05138?style=flat-square&logo=swift&logoColor=white)](client/)
[![Protocol](https://img.shields.io/badge/Transport-TLS%201.3%20mTLS%20%2B%20Protobuf-06b6d4?style=flat-square)](protocol/SPEC.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-22c55e?style=flat-square)](LICENSE)

[Features](#-features) · [Visualizers](#-real-time-audio-visualizers) · [Security](#-zero-trust-pairing--mtls-security) · [Installation](#-installation) · [CLI](#-cli-reference) · [Architecture](#-architecture)

<br />

<img src="docs/images/hero-banner.png" alt="Maxgus MPRIS macOS Menu-Bar Popover and Per-App Audio Mixer" width="100%" />

</div>

---

## Why Maxgus MPRIS?

Controlling music, switching headphones/speakers, or adjusting app volumes on a Linux desktop, workstation, or HTPC from your Mac usually means SSH hacks, clunky web UIs, or player-specific remotes.

**Maxgus MPRIS** is a fast, native, player-agnostic bridge written in **Rust** (`maxgus-mprisd`) and **Swift 6 / SwiftUI** (`Maxgus MPRIS.app`) — zero Electron, zero plaintext passwords, and zero idle overhead.

---

## ✨ Features

| Category | What You Get |
| :--- | :--- |
| **🎵 Full MPRIS2 Fidelity** | Works with **Spotify, Firefox, Chrome, VLC, mpv, MPD (`mpDris2`), Tidal**, and any MPRIS2 player over session D-Bus (`zbus`). Play/pause, next/previous, shuffle, loop modes, interactive seeking, multi-player switching, and capability-aware controls. |
| **🔊 System Audio & App Mixer** | Goes beyond MPRIS via **PipeWire (`pipewire-pulse`) & PulseAudio**: master volume & mute, one-click output sink switching (*Headphones, Studio Monitors, Bluetooth DACs, HDMI*), and a collapsible **per-application stream mixer** with live sink routing. |
| **🌈 Multi-Color Visualizers** | On-demand server-side FFT (`parec` + `rustfft`) streamed as compact binary frames (`16–32 bytes`) to a 60 FPS SwiftUI `Canvas` with **7 visualizer styles** and **9 multi-color palettes** — including adaptive colors extracted from album artwork. |
| **🖼️ Album Art Proxy & Cache** | Resolves both local `file://` paths and remote `https://` artwork URLs (like Spotify `i.scdn.co`), caches them by SHA-256 content hash, and streams them securely over mTLS. |
| **🔒 Zero-Trust mTLS + SAS** | Encrypted **TLS 1.3 + Mutual TLS** with automatic ECDSA P-256 PKI bootstrapping, 6-digit Short Authentication String (SAS) verification, certificate pinning, and instant CLI device revocation. |
| **🖥️ Multi-Server & Native UX** | Control multiple Linux machines simultaneously, auto-discover LAN servers via **mDNS / Bonjour** (or connect over **Tailscale / WireGuard**), drift-free local playback progress interpolation, right-click menu-bar controls, and automatic wake-from-sleep reconnect. |

---

## 🌈 Real-Time Audio Visualizers

Audio capture and FFT processing activate **strictly on demand** when a popover is open — consuming **zero CPU and zero bandwidth** when idle. Click the canvas in the popover to cycle styles or use the inline preset & palette menus.

<div align="center">
  <img src="docs/images/visualizers-gallery.png" alt="Maxgus MPRIS Real-Time Audio Visualizers Gallery" width="100%" />
</div>

- **7 Active Presets:** `Classic Bars` · `LED Meter` · `Mirrored Wave` · `Neon Ribbon` · `Ambient Glow` · `Arc Burst` · `Particle Peaks` *(plus `Off`)*
- **9 Color Palettes:** `Neon Cyber` · `Sunset Synth` · `Aurora` · `Studio VU` · `Fire & Ember` · `Oceanic` · `Rainbow Prism` · `Adaptive (Album Art)` · `System Accent`

---

## 🔒 Zero-Trust Pairing & mTLS Security

No manual OpenSSL commands, no external Certificate Authority, and no open LAN APIs. Every device is authenticated via **Trust-On-First-Use (TOFU) + 6-digit SAS verification** before receiving a server-CA-signed mTLS client certificate.

<div align="center">
  <img src="docs/images/pairing-security.png" alt="Maxgus MPRIS Guided SAS Pairing Wizard and Linux CLI Approval" width="100%" />
</div>

1. **Identity Bootstrap:** On first run, `maxgus-mprisd` generates an ECDSA P-256 CA and server TLS certificate in `$XDG_CONFIG_HOME/maxgus-mpris/` (`0600`).
2. **Pairing Handshake (`/v1/pair`):** The macOS client submits a PKCS#10 CSR and random nonce over TLS 1.3. Both sides independently derive a 6-digit SAS code (`XXX-XXX`) from `SHA-256("maxgus-mpris-sas-v1" || server_fp || client_csr || client_nonce || server_nonce)`.
3. **Human-in-the-Loop Approval:** You verify the code and approve via `maxgus-mpris-ctl pair approve <id>` over the local `0600` Unix control socket.
4. **Strict mTLS (`/v1/ws`):** The server signs the client's certificate and records its fingerprint in `trusted_clients.toml`. All subsequent sessions enforce strict TLS 1.3 mTLS + pinned server fingerprints; revoking a device disconnects it immediately.

---

## 📦 Installation

### 1. macOS Menu-Bar Client (`.dmg`)

1. Download **`Maxgus-Mpris-<version>-macos-universal.dmg`** from [GitHub Releases](https://github.com/alejandro-llanes/maxgus-mpris/releases) (supports both Apple Silicon and Intel Macs, macOS 14+).
2. Open the `.dmg` and drag **Maxgus MPRIS.app** into **Applications**.
3. Launch **Maxgus MPRIS** — left-click the menu-bar icon for the Now Playing popover, or right-click for quick playback controls, Preferences, and Quit.

> **Tip (unsigned / ad-hoc builds):** On first launch of an ad-hoc signed release, right-click `Maxgus MPRIS.app` → **Open** (or allow it in *System Settings → Privacy & Security*).

### 2. Server on Linux (`systemd --user`) or macOS (`launchd`)

Use the cross-platform installer script (supports Linux `x86_64` / `aarch64` and macOS `arm64` / `x86_64`, verifies SHA-256 checksums, installs `maxgus-mprisd` + `maxgus-mpris-ctl` to `~/.local/bin`, and configures the user service automatically):

```bash
# Download & run installer from the latest GitHub Release
curl -fsSL https://github.com/alejandro-llanes/maxgus-mpris/releases/latest/download/install-server.sh -o install-server.sh
chmod +x install-server.sh
./install-server.sh
```

Or install directly from a local git clone:

```bash
git clone https://github.com/alejandro-llanes/maxgus-mpris.git
cd maxgus-mpris
./scripts/install-server.sh --local
```

<details>
<summary><b>Service management & uninstall commands</b></summary>

- **Linux (`systemd --user`):**
  ```bash
  systemctl --user status maxgus-mprisd.service
  journalctl --user -u maxgus-mprisd.service -f
  ```
- **macOS (`launchd` LaunchAgent):**
  ```bash
  tail -f ~/Library/Logs/maxgus-mprisd.log
  ```
- **Uninstall (preserves config & paired clients unless `--purge` is passed):**
  ```bash
  ./scripts/install-server.sh --uninstall
  ./scripts/install-server.sh --uninstall --purge
  ```

</details>

---

## 🛠️ CLI Reference

`maxgus-mpris-ctl` communicates with `maxgus-mprisd` over a local `0600` Unix domain socket (`$XDG_RUNTIME_DIR/maxgus-mpris.sock`). Every command also supports `--json`.

| Command | Description |
| :--- | :--- |
| `maxgus-mpris-ctl status` | Show daemon health, TLS fingerprint, active players, and connected mTLS clients |
| `maxgus-mpris-ctl pair list` | List pending pairing requests, 6-digit SAS codes, and TTL countdowns |
| `maxgus-mpris-ctl pair approve <id>` | Approve a pending pairing request and sign its client certificate |
| `maxgus-mpris-ctl pair reject <id>` | Reject a pending pairing request |
| `maxgus-mpris-ctl clients list` | Audit all paired devices and certificate fingerprints |
| `maxgus-mpris-ctl clients revoke <id>` | Revoke a paired device and immediately terminate its active sessions |
| `maxgus-mpris-ctl players` | Inspect detected MPRIS2 media players and current track state |
| `maxgus-mpris-ctl sinks` | List PipeWire/PulseAudio output sinks, volumes, mute state, and app streams |
| `maxgus-mpris-ctl fingerprint` | Print the server's TLS certificate SHA-256 fingerprint |

---

## 🏗️ Architecture

```mermaid
flowchart LR
    subgraph macOS["macOS Client (Swift 6 / SwiftUI)"]
        UI["Menu Bar Popover\n& Multi-Color Visualizers"]
        PREFS["Preferences &\nSAS Pairing Wizard"]
        ACT["ServerConnectionActor\n(1 Actor / Server)"]
        NET_C["Network.framework\n(TLS 1.3 mTLS + Bonjour)"]
        UI --> ACT
        PREFS --> ACT
        ACT --> NET_C
    end

    subgraph Linux["Linux Server (Rust)"]
        NET_S["maxgus-mpris-net\n(rustls TLS 1.3 + WS + Protobuf)"]
        CTL["maxgus-mpris-ctl\n(Unix Socket 0600)"]
        MPRIS["maxgus-mpris-linux\n(zbus / Session D-Bus)"]
        AUDIO["maxgus-mpris-audio\n(PipeWire/PulseAudio + rustfft)"]
        NET_S --> MPRIS
        NET_S --> AUDIO
        CTL --> NET_S
    end

    NET_C <== "TLS 1.3 mTLS · WebSocket · Protobuf v1" ==> NET_S
```

<details>
<summary><b>Monorepo layout & configuration</b></summary>

```text
maxgus-mpris/
├── protocol/                  # Shared Protobuf v1 schemas & wire specification (SPEC.md)
├── server/
│   └── crates/
│       ├── maxgus-mpris-core/   # MediaBackend & AudioBackend traits, domain models
│       ├── maxgus-mpris-linux/  # Session D-Bus MPRIS2 backend (zbus) + mock backend
│       ├── maxgus-mpris-audio/  # PipeWire/PulseAudio sinks, streams & rustfft spectrum
│       ├── maxgus-mpris-net/    # Protobuf codec, PKI, TOFU SAS pairing, art cache, WS, mDNS
│       ├── maxgus-mprisd/       # Main daemon binary + systemd & launchd service units
│       └── maxgus-mpris-ctl/    # Local administrative CLI
├── client/                    # Native macOS 14+ Swift 6 / SwiftUI menu-bar application
├── scripts/                   # install-server.sh & package-macos-dmg.sh
└── .github/workflows/         # Automated CI & multi-platform Release pipelines
```

Server configuration lives at `~/.config/maxgus-mpris/config.toml` (see [config.example.toml](server/crates/maxgus-mprisd/config.example.toml)):

```toml
bind = "0.0.0.0:9876"
enable_mdns = true
enable_spectrum = true
extra_tls_sans = [] # e.g. ["tower-pc.tailnet.ts.net"]
```

</details>

<details>
<summary><b>Building & testing from source</b></summary>

```bash
# Rust server: unit tests + full E2E mTLS pairing/revocation integration test
cd server && cargo test --workspace

# Run server with synthetic players/sinks/spectrum (great for local testing on macOS)
cargo run -p maxgus-mprisd -- --mock --bind 127.0.0.1:9876

# macOS client: unit tests (Protobuf codec, CSR builder, SAS vector, interpolation)
cd client && swift test

# Package signed macOS .app + .dmg locally
./scripts/package-macos-dmg.sh --version v0.1.1            # Native arch
./scripts/package-macos-dmg.sh --version v0.1.1 --universal # Universal (arm64 + x86_64)
```

</details>

---

## 🗺️ Roadmap

- [x] **Phase 1:** Versioned Protobuf v1 wire protocol, TLS 1.3 + mTLS PKI, TOFU 6-digit SAS pairing, Linux `zbus` MPRIS2 backend, `maxgus-mpris-ctl`, `systemd --user` & `launchd` units
- [x] **Phase 2:** Multi-server macOS client, Bonjour auto-discovery, PipeWire/PulseAudio master volume & output sink switcher, local & HTTPS album art proxy, drift-free seek scrubber
- [x] **Phase 3:** Per-application audio stream mixer & sink routing, on-demand `rustfft` spectrum pipeline, 7 multi-color visualizer presets × 9 palettes + adaptive album-art colors, right-click menu-bar controls, CI & automated multi-platform GitHub Releases (`.tar.gz` + Universal `.dmg`)
- [ ] **Phase 4:** Windows (SMTC + Core Audio) & native macOS (MediaRemote + CoreAudio) server backends, Linux/Windows desktop tray clients, global macOS media hotkeys, `TrackList` & `Playlists` browsing

See [PROJECT.md](PROJECT.md) for the full design specification and [protocol/SPEC.md](protocol/SPEC.md) for the wire protocol reference.

---

## 📄 License

Distributed under the **MIT License**. See [LICENSE](LICENSE) for details.

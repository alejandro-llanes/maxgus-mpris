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
  - `maxgus-mprisd` — Main daemon binary (with `systemd --user` unit)
  - `maxgus-mpris-ctl` — Local administrative CLI
- `client/` — Native macOS 14+ Swift 6 / SwiftUI menu-bar application (`MaxgusMprisClient`)

## Quickstart

### 1. Build & Run the Server (`server/`)

```bash
cd server
cargo build --release

# On Linux (connects to session D-Bus MPRIS2 & PipeWire/PulseAudio):
./target/release/maxgus-mprisd

# On macOS or headless environments (synthetic players, sinks, and spectrum):
./target/release/maxgus-mprisd --mock --bind 127.0.0.1:9876
```

Inspect status and approve pairing requests using `maxgus-mpris-ctl`:

```bash
./target/release/maxgus-mpris-ctl status
./target/release/maxgus-mpris-ctl players
./target/release/maxgus-mpris-ctl sinks
./target/release/maxgus-mpris-ctl fingerprint

# When a macOS client initiates pairing:
./target/release/maxgus-mpris-ctl pair list
./target/release/maxgus-mpris-ctl pair approve <request_id>

# Audit or revoke paired devices:
./target/release/maxgus-mpris-ctl clients list
./target/release/maxgus-mpris-ctl clients revoke <device_id>
```

### 2. Build & Run the macOS Client (`client/`)

```bash
cd client
swift run MaxgusMprisClient
```

Open **Preferences** from the menu-bar popover to discover LAN servers via Bonjour or enter `host:port` manually and complete the guided 6-digit SAS pairing wizard.

### 3. Running Tests

```bash
# Rust workspace unit & end-to-end mTLS pairing tests
cd server && cargo test --workspace

# Swift client Protobuf, CSR, SAS, and interpolation tests
cd client && swift test
```

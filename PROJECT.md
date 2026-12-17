# Maxgus MPRIS (`maxgus-mpris`)

A secure, low-latency, cross-platform remote media control system that exposes local desktop media players (starting with Linux MPRIS2 over D-Bus) across a network to a native menu-bar client (starting with macOS), complete with multi-server management, zero-trust device pairing, album art proxying, and real-time audio visualization.

---

## 1. Vision & Goals

Managing media playback on a secondary workstation, Linux desktop, HTPC, or headless audio box from another machine usually means relying on SSH, clunky web UIs, or player-specific remotes. **`maxgus-mpris`** solves this by acting as a universal, player-agnostic bridge:

- **Full MPRIS2 fidelity:** Expose playback controls, metadata, seeking, player volume, shuffle/loop states, and multi-player switching across any MPRIS-compliant player (Spotify, Firefox/Chrome, VLC, mpv, MPD via `mpDris2`, Tidal, etc.).
- **System audio & sink routing:** Expose host-level PipeWire/PulseAudio controls—master volume, mute, output sink switching (headphones, speakers, HDMI, Bluetooth DACs), and optional per-application stream volume—covering what MPRIS alone cannot.
- **Zero-trust security by default:** Encrypted transport (TLS 1.3) with Mutual TLS (mTLS) authentication and an explicit, human-in-the-loop CLI pairing workflow—no plaintext passwords or open LAN ports.
- **Multi-server first:** Control several remote machines simultaneously from a single native tray/menu-bar application.
- **Native feel & visual polish:** Lightweight macOS SwiftUI/AppKit client with smooth position interpolation, proxied album artwork, and optional real-time Cava-style audio visualizers.
- **Cross-platform extensibility:** Clean separation between the network protocol, OS media backends, and desktop clients so Windows and macOS servers—and Linux/Windows clients—can be added without re-architecting the core.

---

## 2. Repository Structure

The repository is organized as a monorepo with dedicated folders for the server, client, and shared protocol definition:

```text
maxgus-mpris/
├── PROJECT.md               # Refined architecture & design specification
├── protocol/                # Shared wire protocol specification & schemas (Protobuf)
│   ├── v1/
│   │   ├── mpris.proto      # Players, metadata, playback commands, events
│   │   ├── audio.proto      # System volume, mute, output sinks, per-app streams
│   │   ├── pairing.proto    # Pairing handshake & SAS verification
│   │   └── spectrum.proto   # Real-time audio visualizer frames
│   └── SPEC.md              # Transport, mTLS, framing, and state-sync rules
├── server/                  # Rust workspace (daemon + CLI + media/audio backends)
│   ├── Cargo.toml
│   ├── crates/
│   │   ├── maxgus-mpris-core/   # MediaBackend & AudioBackend traits, domain models
│   │   ├── maxgus-mpris-linux/  # Linux D-Bus MPRIS2 backend (zbus)
│   │   ├── maxgus-mpris-audio/  # PipeWire/PulseAudio volume, sinks, streams & FFT
│   │   ├── maxgus-mpris-net/    # TLS 1.3 / mTLS server, WebSocket/gRPC, mDNS
│   │   ├── maxgus-mprisd/       # Main daemon binary (systemd user service)
│   │   └── maxgus-mpris-ctl/    # Local CLI for pairing, device management, status
└── client/                  # Native macOS application (Swift / SwiftUI / AppKit)
    ├── Package.swift / MaxgusMpris.xcodeproj
    └── Sources/
        ├── App/             # Menu bar item, popover lifecycle, launch-at-login
        ├── Networking/      # Actor-based multi-server manager, mTLS, Bonjour
        ├── Security/        # Keychain identity, cert pinning, pairing state
        ├── Views/           # Now Playing popover, Preferences window, Server list
        └── Visualizer/      # Metal / SwiftUI Canvas Cava-style audio renderers
```

---

## 3. System Architecture

```text
┌─────────────────────────────────────────────┐          ┌──────────────────────────────────────────────────┐
│           macOS Client (Swift)              │          │             Linux Server (Rust)                  │
│                                             │          │                                                  │
│  ┌──────────────┐   ┌────────────────────┐  │          │  ┌──────────────────┐   ┌─────────────────────┐  │
│  │ Menu Bar UI  │   │  Preferences UI    │  │          │  │  maxgus-mprisd   │◄──┤  maxgus-mpris-ctl   │  │
│  │ & Visualizer │   │  (Multi-Server)    │  │          │  │  (Daemon)        │   │  (Unix Socket)      │  │
│  └──────┬───────┘   └─────────┬──────────┘  │          │  └────────┬─────────┘   └─────────────────────┘  │
│         └──────────┬──────────┘             │          │           │                                      │
│         ┌──────────▼──────────┐             │  TLS 1.3 │  ┌────────▼─────────┐                            │
│         │  ServerManager      │◄════════════╪══ mTLS ══╪═►│  Network Layer   │                            │
│         │  (1 Actor / Server) │  WebSocket  │ (Pinned) │  │  (rustls + WS)   │                            │
│         └──────────┬──────────┘  + Protobuf │          │  └────────┬─────────┘                            │
│                    │                        │          │           │                                      │
│         ┌──────────▼──────────┐             │          │  ┌────────▼─────────┐   ┌─────────────────────┐  │
│         │  Keychain / Bonjour │             │          │  │  MediaBackend    │   │  AudioBackend       │  │
│         └─────────────────────┘             │          │  │  (zbus / MPRIS2) │   │  (Sinks/Vol + FFT)  │  │
│                                             │          │  └────────┬─────────┘   └──────────┬──────────┘  │
└─────────────────────────────────────────────┘          └───────────┼────────────────────────┼─────────────┘
                                                                     ▼                        ▼
                                                            Session D-Bus            PipeWire / PulseAudio
                                                       (Spotify, Firefox, mpv…)     (Sinks, Streams, Monitor)
```

### 3.1 Transport & Wire Protocol
Rather than tunneling raw D-Bus wire frames (which are Linux-specific, chatty, and hard to secure), the system defines a **versioned, strongly-typed protocol** in `protocol/` using **Protocol Buffers (Protobuf)** over **WebSockets secured by TLS 1.3 + mTLS**:

- **Why WebSockets + Protobuf over TLS 1.3 (mTLS):**
  - **Swift-native on macOS:** Apple's `Network.framework` (`NWConnection` + `NWProtocolTLS` + `NWProtocolWebSocket`) supports TLS 1.3, Keychain-backed client certificates, and WebSockets natively with minimal third-party dependencies.
  - **Full-duplex push events:** D-Bus `PropertiesChanged`, `Seeked`, and player add/remove events push instantly to all connected clients without polling.
  - **Low-overhead binary frames:** High-frequency visualizer spectrum frames (30–60 FPS) travel as tiny binary payloads (`16–32 bytes` per frame) alongside structured Protobuf control messages.
  - **Cross-platform ready:** Any future Windows/Linux client or CLI can speak the exact same protocol.
- *(Alternative)*: **gRPC over HTTP/2 + mTLS** (`tonic` in Rust, `grpc-swift` in Swift) if strict RPC code generation is preferred over lightweight `Network.framework` WebSockets.

### 3.2 Security & Device Pairing Flow
Security is enforced via **Trust-On-First-Use (TOFU) + Mutual TLS (mTLS) with Short Authentication String (SAS) verification**—no manual OpenSSL commands or external CA required:

1. **Server Identity Bootstrapping:** On first launch, `maxgus-mprisd` generates an **Ed25519** self-signed server certificate and local CA keypair stored in `$XDG_CONFIG_HOME/maxgus-mpris/` with `0600` permissions.
2. **Client Keypair Generation:** On first launch, the macOS client generates an **Ed25519** client keypair stored securely in the **macOS Keychain**.
3. **Pairing Request:**
   - The client connects to the server's pairing endpoint over TLS 1.3, reads the server's certificate fingerprint, and submits a `PairRequest` containing its device name, platform, and public key (CSR).
   - Both client and server independently derive a **6-digit verification code (SAS)** from `SHA-256(server_cert_fp || client_pubkey || nonce)`.
   - The server queues the request in memory with a short TTL (e.g., 5 minutes) and strict rate limiting.
4. **CLI Approval (`maxgus-mpris-ctl`):**
   - The user inspects and approves the request on the server:
     ```bash
     maxgus-mpris-ctl pair list
     # ID        DEVICE                  SAS CODE   EXPIRES
     # req_8f2a  MacBook-Pro (macOS)     482-917    4m 12s

     maxgus-mpris-ctl pair approve req_8f2a
     ```
   - Once approved, the server signs/registers the client's certificate fingerprint in its persistent trust store (`trusted_clients.toml` or SQLite) and notifies the client.
5. **Authenticated Sessions:**
   - The client pins the server's certificate fingerprint in Keychain.
   - All subsequent connections require **strict mTLS**; unapproved or revoked certificates are rejected at the TLS handshake layer.
   - Devices can be revoked instantaneously via `maxgus-mpris-ctl clients revoke <device_id>`.

---

## 4. Server Specification (`server/` — Rust)

### 4.1 Core Components
- **`maxgus-mprisd` (Daemon):**
  - Runs as a **`systemd --user` service** (essential on Linux because MPRIS2 lives on the user's **session** D-Bus, not the system bus).
  - Exposes:
    1. **Network Listener:** TLS 1.3 + mTLS endpoint (default port e.g. `9876`, configurable bind address for LAN or WireGuard/Tailscale interfaces).
    2. **Local Control Socket:** Unix domain socket at `$XDG_RUNTIME_DIR/maxgus-mpris.sock` (`0600`) for `maxgus-mpris-ctl`.
    3. **Optional mDNS Advertiser:** Broadcasts `_maxgus-mpris._tcp.local.` with hostname and protocol version for zero-config discovery on the LAN.
- **`maxgus-mpris-ctl` (CLI):**
  - Ergonomic CLI (using `clap`) communicating over the local Unix socket:
    - `maxgus-mpris-ctl status` — Daemon health, active players, connected clients.
    - `maxgus-mpris-ctl pair list | approve <id> | reject <id>` — Manage incoming pairing requests.
    - `maxgus-mpris-ctl clients list | revoke <id>` — Audit and revoke paired clients.
    - `maxgus-mpris-ctl players` — Inspect currently detected MPRIS players and state.
    - `maxgus-mpris-ctl sinks` — List audio output sinks, active default sink, and volume/mute state.
    - `maxgus-mpris-ctl fingerprint` — Print the server's TLS certificate fingerprint for out-of-band verification.

### 4.2 Hexagonal `MediaBackend` & `AudioBackend` Architecture
To keep the server cleanly portable across operating systems, media playback and system audio routing live behind two independent async traits in `maxgus-mpris-core`:

#### `MediaBackend` (Player Metadata & Transport)
- **Phase 1 — Linux (`maxgus-mpris-linux`):**
  - Built on **`zbus`** (pure-Rust async D-Bus, no `libdbus` C dependency).
  - Watches `org.freedesktop.DBus` (`NameOwnerChanged`) to dynamically track every `org.mpris.MediaPlayer2.*` bus name as apps open and close.
  - Subscribes to `PropertiesChanged` and `Seeked` signals for instant event-driven updates.
  - Supports the full MPRIS2 interface:
    - `org.mpris.MediaPlayer2` (`Identity`, `CanRaise`, `Raise`, `Quit`)
    - `org.mpris.MediaPlayer2.Player` (`Play`, `Pause`, `PlayPause`, `Stop`, `Next`, `Previous`, `Seek`, `SetPosition`, `OpenUri`, `PlaybackStatus`, `LoopStatus`, `Rate`, `Shuffle`, `Metadata`, `Volume`, `Position`, capability flags `Can*`)
    - Optional `TrackList` and `Playlists` interfaces where exposed by the player.
- **Future Backends:**
  - **Windows:** Windows Runtime `GlobalSystemMediaTransportControlsSessionManager` (SMTC) via `windows-rs`.
  - **macOS:** MediaRemote / AppleScript bridge.

#### `AudioBackend` (System Volume, Mute & Output Sinks)
MPRIS2 only exposes an optional per-player `Volume` property (which many players ignore or treat as read-only) and has no concept of mute or audio output devices. `AudioBackend` fills that gap at the OS audio server level:

- **Linux / Unix (`maxgus-mpris-audio`):**
  - Connects via the **PulseAudio client protocol (`libpulse-binding`)**, which works natively on both **PipeWire** (via `pipewire-pulse`, standard on modern Linux desktops) and **PulseAudio** (including BSD/older Linux setups), with an optional native PipeWire backend if deeper graph control is ever needed.
  - **Output Sinks (Devices):** Enumerate all output sinks (name, description, icon hint, active port such as Headphones/Speakers/HDMI/Bluetooth, availability), track the current default sink, and switch the default output sink remotely.
  - **Master Volume & Mute:** Get/set volume (0–100%, with optional configurable soft-boost cap e.g. 150%) and toggle mute on the default sink or any specific sink.
  - **Per-Application Streams (Sink Inputs):** List active audio streams (even for apps without MPRIS), adjust individual stream volume/mute, and move a stream to a different output sink.
  - **Event-Driven Sync:** Subscribes to server sink/stream change events so physical volume knobs or local hotkey adjustments on the host sync instantaneously to all clients.
- **Future Backends:**
  - **macOS:** CoreAudio (`AudioObjectGetPropertyData` / `AudioObjectSetPropertyData`).
  - **Windows:** Windows Core Audio API (`IMMDeviceEnumerator` / `IAudioEndpointVolume`).

### 4.3 Key Server Features & Edge Cases
- **Multi-Player Handling:** Tracks all active players on the host, automatically highlights the currently playing (or most recently active) player as default, and allows clients to pin or switch to any specific player.
- **Album Art Proxy & Cache:** MPRIS `mpris:artUrl` frequently resolves to local paths (`file:///tmp/...` or `~/.cache/...`) inaccessible over the network. The server reads local art files (and optionally fetches remote `http/https` URLs), resizes/compresses them (e.g., WebP/JPEG ≤ 512×512), caches them by content hash, and serves them over the mTLS channel on demand.
- **Drift-Free Position Sync:** Instead of polling `Position` every second over the network, the server sends `(position_us, playback_rate, playback_status, server_monotonic_ts)` on playback state changes and `Seeked` events; clients interpolate the progress bar smoothly locally.
- **On-Demand Audio Spectrum Pipeline (for Visualizer):**
  - Because audio plays on the **remote server**, the server optionally captures the PipeWire/PulseAudio monitor sink (via `libpipewire`/`libpulse` + `rustfft`, or an optional `cava` raw-output bridge), computes 16–32 logarithmic frequency bands (`u8` normalized `0..255`), and streams them at 30–60 FPS.
  - **Zero idle overhead:** Audio capture and FFT streaming only activate when at least one authenticated client explicitly subscribes (e.g., while its popover or mini-visualizer is visible).

---

## 5. Client Specification (`client/` — Swift / macOS)

### 5.1 Tech Stack & Native Integration
- **Swift 6 + SwiftUI + AppKit** targeting **macOS 14+ (Sonoma / Sequoia)**.
- Uses `NSStatusItem` + custom `NSPopover` (or `MenuBarExtra` with `.window` style) for a responsive, native menu bar experience with zero Electron overhead.
- **Structured Concurrency (`actor`):** Each configured server runs in its own isolated `ServerConnectionActor` handling mTLS handshake, heartbeat/ping, exponential backoff reconnection, and automatic reconnect on macOS wake-from-sleep (`NSWorkspace.didWakeNotification`).
- **Security:** Client private key and pinned server fingerprints stored in **macOS Keychain**.
- **Launch at Login:** Managed natively via `SMAppService`.

### 5.2 Menu Bar & Popover UX
- **Configurable Menu Bar Item:**
  - Mode A: Compact monochrome icon (with subtle badge/dot when playing).
  - Mode B: Icon + truncated/scrolling `Artist — Track` ticker.
  - Mode C: Live **mini spectrum bars** right in the macOS menu bar while audio is playing.
- **Rich Popover Controller:**
  - **Top Bar (Multi-Server & Multi-Player):** Quick server selector pills (with online/offline/playing indicators) and a player switcher dropdown for the selected server (e.g., `Spotify`, `Firefox`, `mpv`).
  - **Now Playing Hero:** Crisp proxied album artwork with subtle adaptive blurred backdrop (macOS vibrancy/glassmorphism), track title, artist, album, and active server label.
  - **Interactive Scrubber:** Smooth locally interpolated progress bar with click/drag seeking (`SetPosition`), elapsed/remaining time.
  - **Transport Controls:** Previous, Play/Pause, Next, Shuffle toggle, and Loop mode cycle (`None` / `Track` / `Playlist`)—automatically disabling/hiding controls based on MPRIS `CanSeek`, `CanGoNext`, and `CanControl` flags.
  - **System Volume & Output Sink Picker:**
    - Primary **System Volume** slider with quick **Mute** button synced to the remote host's active PipeWire/PulseAudio sink (plus an optional secondary player-level volume slider when exposed by MPRIS).
    - **Output Device (Sink) Switcher:** Popover picker (similar to macOS Control Center's Sound output menu) showing all available remote sinks (e.g., *Headphones*, *Desktop Speakers*, *Bluetooth DAC*, *HDMI*) with one-click switching.
    - **Collapsible App Mixer (Optional):** Expandable section listing active remote audio streams with per-app volume/mute and sink routing.
  - **Cava-Style Audio Visualizer:**
    - Rendered at 60 FPS using **SwiftUI `Canvas`** (or Metal) with smooth attack/decay physics and peak-hold caps.
    - Selectable presets: *Classic Bars (Cava)*, *Mirrored Waveform*, *Ambient Glow*, or *Off*.
    - Automatically pauses spectrum subscription when the popover closes (unless the menu-bar mini-visualizer is enabled) to conserve battery and bandwidth.
    - Graceful fallback to a subtle idle wave or static state if the connected server does not have audio capture enabled.

### 5.3 Graphical Preferences Window
A dedicated macOS Settings window (`Cmd+,`) with clean tabbed navigation:

1. **Servers:**
   - Auto-discovered LAN servers (via Bonjour / `NWBrowser`) + manual `host:port` entry (for Tailscale, WireGuard, or routed subnets).
   - Guided **Pairing Wizard** that displays the 6-digit SAS verification code and waits for approval from `maxgus-mpris-ctl`.
   - Per-server customization: friendly nickname, custom SF Symbol icon, accent color, default player preference, auto-connect toggle, and Remove/Unpair button.
2. **Appearance & Effects:**
   - Menu bar display style (Icon / Ticker / Mini-Visualizer).
   - Visualizer preset, bar count, smoothing/gravity, and color mode (System Accent, Custom Gradient, or Adaptive from Album Art).
3. **Controls & Shortcuts:**
   - Optional global keyboard shortcuts (e.g., Play/Pause, Next, Previous on the currently active remote server).
   - Launch at login and notification preferences (optional subtle banner on track change).

### 5.4 Future Cross-Platform Client Strategy
Because all business logic and state synchronization are driven by the shared `protocol/` specification, future **Linux** (GTK4/libadwaita or Rust `iced`/tray) and **Windows** (WinUI 3 or Rust/Tauri) clients can be built as peer folders (e.g., `client-macos/`, `client-desktop/`) without modifying the server.

---

## 6. Phased Development Roadmap

### Phase 1: Core Protocol & Secure MVP
- Define `protocol/v1/` Protobuf schemas (pairing, player snapshot, commands, state events).
- Build `server/` Rust workspace:
  - `maxgus-mpris-linux` (`zbus` MPRIS2 discovery, metadata, and basic controls).
  - `maxgus-mpris-net` (TLS 1.3 + mTLS, TOFU pairing queue, trusted client store).
  - `maxgus-mpris-ctl` (`pair list/approve/reject`, `clients list/revoke`, `status`).
  - `systemd --user` service unit.
- Build `client/` macOS Swift MVP:
  - Single-server connection, Keychain identity, pairing dialog with SAS code.
  - Menu bar popover with track info, Play/Pause, Next/Prev, and Volume.

### Phase 2: Multi-Server, System Audio & Discovery
- Multi-server `ServerManager` in Swift with concurrent connections and server/player switching UI.
- Graphical Preferences window (Servers, Appearance, Shortcuts).
- `protocol/v1/audio.proto` + `maxgus-mpris-audio` system audio control (`AudioBackend` via `pipewire-pulse`/PulseAudio): master volume, mute, output sink listing, and default sink switching.
- macOS popover **System Volume + Mute** controls and **Output Sink Picker**.
- Server-side **Album Art Proxy** (local `file://` resolution + resizing + caching).
- Smooth client-side position interpolation + interactive scrubber (`Seek` / `SetPosition`), Shuffle, and Loop controls.
- mDNS / Bonjour auto-discovery (`_maxgus-mpris._tcp.local.`).

### Phase 3: Real-Time Visualizer, App Mixer & Cool Effects
- Per-application audio stream mixer (volume, mute, and move stream between sinks).
- Spectrum capture in `maxgus-mpris-audio` (PipeWire/PulseAudio monitor capture + `rustfft` logarithmic band extraction, or optional `cava` pipe).
- On-demand binary spectrum streaming over the mTLS WebSocket.
- SwiftUI `Canvas` / Metal Cava-style visualizer with presets, peak-hold physics, adaptive album-art color palettes, and optional menu-bar mini-bars.
- Global macOS hotkeys and polish (wake-from-sleep resilience, launch at login).

### Phase 4: Cross-Platform Expansion
- Additional server backends: Windows (SMTC + Core Audio) and macOS (MediaRemote + CoreAudio).
- Additional desktop clients: Linux and Windows tray applications.
- Optional `TrackList` and `Playlists` browsing UI.

---

## 7. Open Decisions to Finalize Before Implementation

1. **Transport Framing:** Confirm **WebSockets + Protobuf over mTLS** (lightest native integration with Apple `Network.framework`) vs. **gRPC over HTTP/2 + mTLS** (`tonic` + `grpc-swift`).
2. **Audio Visualizer Source on Linux:** Pure-Rust PipeWire/PulseAudio FFT (`maxgus-mpris-audio`—zero external runtime dependencies) vs. optional `cava` subprocess adapter (or support both behind a `SpectrumProvider` trait).
3. **Configuration Format:** TOML (`~/.config/maxgus-mpris/config.toml`) for server configuration and trusted device registry.
4. **Minimum macOS Target:** Target **macOS 14 (Sonoma)** or **macOS 15 (Sequoia)** to take advantage of modern SwiftUI `MenuBarExtra`, `Canvas`, and `Observable` macros.

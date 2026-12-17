# Maxgus MPRIS Wire Protocol (`v1`)

## 1. Transport
- **Protocol:** WebSocket over **TLS 1.3**.
- **Default Port:** `9876/tcp`.
- **Service Discovery (mDNS/Bonjour):** `_maxgus-mpris._tcp.local.` with TXT records `proto=1`, `host=<hostname>`.
- **Endpoints:**
  - `/v1/pair` — TLS 1.3 (server-authenticated via TOFU fingerprint, client cert optional) for initiating device pairing.
  - `/v1/ws` — **Strict Mutual TLS (mTLS)**; only clients whose Ed25519 certificate fingerprint is in the server's trusted store are accepted.

## 2. Framing
- **Control & State Messages:** WebSocket **Binary** frames carrying a serialized `maxgus.mpris.v1.Envelope` Protobuf message.
- **Audio Spectrum Frames:** To keep visualizer overhead minimal at 30–60 FPS, spectrum frames may be sent either as `SpectrumFrame` inside `Envelope` or as compact raw binary frames prefixed with a 1-byte magic header (`0x53` = `'S'`) followed by `u8` band count and `N` `u8` normalized band amplitudes (`0..255`).

## 3. Pairing & SAS Verification
1. Client connects to `/v1/pair` and inspects the server's leaf certificate SHA-256 fingerprint (`server_fp`).
2. Client sends `PairRequest` containing its device name, platform, Ed25519 public key (or CSR), and a 32-byte random `client_nonce`.
3. Server responds with `PairPending` containing `request_id`, `server_nonce`, and `expires_at_unix`.
4. Both sides compute:
   ```text
   sas_hash = SHA-256("maxgus-mpris-sas-v1" || server_fp || client_pubkey || client_nonce || server_nonce)
   sas_code = format("%06u", u32::from_be_bytes(sas_hash[0..4]) % 1_000_000)
   ```
   Displayed as `XXX-XXX` in both the client Pairing Wizard and `maxgus-mpris-ctl pair list`.
5. Operator verifies the code and approves via `maxgus-mpris-ctl pair approve <request_id>`.
6. Server sends `PairResult(APPROVED)` (with signed client cert if using server CA, or confirming fingerprint allowlisting), and the client reconnects on `/v1/ws` with mTLS.

## 4. Position Synchronization
- Servers do **not** stream 1 Hz position ticks.
- Instead, every `PlayerState` update includes `position_us`, `rate`, `playback_status`, and `observed_at_unix_ms`.
- While `playback_status == PLAYING`, clients interpolate locally:
  ```text
  current_position_us = position_us + (now_ms - observed_at_unix_ms) * 1000 * rate
  ```
- Any seek (`Seeked` signal), pause/resume, rate change, or track change emits a fresh `PlayerState` snapshot.

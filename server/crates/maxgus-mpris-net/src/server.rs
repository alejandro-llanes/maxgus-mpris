use anyhow::{Context, Result};
use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use http::StatusCode;
use maxgus_mpris_audio::SpectrumProvider;
use maxgus_mpris_core::{
    AudioBackend, AudioEvent, MediaBackend, MediaEvent, PlaybackStatus as CorePlaybackStatus,
    PlayerCommand as CorePlayerCommand, PlayerState as CorePlayerState,
};
use prost::Message as ProstMessage;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, watch};
use tokio_rustls::TlsAcceptor;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tracing::{debug, info, warn};

use crate::art::ArtCache;
use crate::identity::{format_fingerprint_hex, sha256_bytes, ServerIdentity};
use crate::pairing::{PairOutcome, PairingManager, TrustStore, TrustedClient};
use crate::proto::{
    self, audio_command, encode_compact_spectrum, envelope, now_unix_secs, AudioSnapshot,
    AudioUpdated, Envelope, ErrorMessage, PairDecision, PairPending, PairResult, PlayerRemoved,
    PlayerSnapshot, PlayerState, PlayerUpdated, Pong, ServerHello,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectedClientInfo {
    pub session_id: u64,
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
    pub peer_addr: String,
    pub connected_at_unix: u64,
}

pub struct ServerContext {
    pub identity: Arc<ServerIdentity>,
    pub trust_store: Arc<TrustStore>,
    pub pairing: Arc<PairingManager>,
    pub art_cache: Arc<ArtCache>,
    pub media: Arc<dyn MediaBackend>,
    pub audio: Arc<dyn AudioBackend>,
    pub spectrum: Option<Arc<dyn SpectrumProvider>>,
    pub supports_audio_control: bool,
    connected_clients: RwLock<HashMap<u64, ConnectedClientInfo>>,
    next_session_id: AtomicU64,
    spectrum_subscribers: AtomicUsize,
}

impl ServerContext {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        identity: Arc<ServerIdentity>,
        trust_store: Arc<TrustStore>,
        pairing: Arc<PairingManager>,
        art_cache: Arc<ArtCache>,
        media: Arc<dyn MediaBackend>,
        audio: Arc<dyn AudioBackend>,
        spectrum: Option<Arc<dyn SpectrumProvider>>,
        supports_audio_control: bool,
    ) -> Self {
        Self {
            identity,
            trust_store,
            pairing,
            art_cache,
            media,
            audio,
            spectrum,
            supports_audio_control,
            connected_clients: RwLock::new(HashMap::new()),
            next_session_id: AtomicU64::new(1),
            spectrum_subscribers: AtomicUsize::new(0),
        }
    }

    pub fn connected_clients(&self) -> Vec<ConnectedClientInfo> {
        self.connected_clients
            .read()
            .expect("connected_clients lock poisoned")
            .values()
            .cloned()
            .collect()
    }

    fn register_session(&self, client: &TrustedClient, peer_addr: SocketAddr) -> u64 {
        let session_id = self.next_session_id.fetch_add(1, Ordering::Relaxed);
        let info = ConnectedClientInfo {
            session_id,
            device_id: client.device_id.clone(),
            device_name: client.device_name.clone(),
            platform: client.platform.clone(),
            peer_addr: peer_addr.to_string(),
            connected_at_unix: now_unix_secs(),
        };
        self.connected_clients
            .write()
            .expect("connected_clients lock poisoned")
            .insert(session_id, info);
        session_id
    }

    fn unregister_session(&self, session_id: u64) {
        self.connected_clients
            .write()
            .expect("connected_clients lock poisoned")
            .remove(&session_id);
    }

    pub async fn resolve_player_art(&self, player: &mut CorePlayerState) {
        if player.metadata.art_hash.is_none() {
            if let Some(url) = player.metadata.art_url.as_deref() {
                if let Some(hash) = self.art_cache.register_art_url_async(url).await {
                    player.metadata.art_hash = Some(hash);
                }
            }
        }
    }

    async fn subscribe_spectrum(&self, band_count: usize, target_fps: u32) -> Option<broadcast::Receiver<Bytes>> {
        let provider = self.spectrum.as_ref()?;
        let prev = self.spectrum_subscribers.fetch_add(1, Ordering::SeqCst);
        if prev == 0 {
            let bands = band_count.clamp(8, 64);
            let fps = target_fps.clamp(10, 60);
            if let Err(err) = provider.start(bands, fps).await {
                warn!(error = %err, "failed to start spectrum provider");
                self.spectrum_subscribers.fetch_sub(1, Ordering::SeqCst);
                return None;
            }
        }
        Some(provider.subscribe())
    }

    async fn unsubscribe_spectrum(&self) {
        let Some(provider) = self.spectrum.as_ref() else {
            return;
        };
        let prev = self.spectrum_subscribers.fetch_sub(1, Ordering::SeqCst);
        if prev == 1 {
            if let Err(err) = provider.stop().await {
                warn!(error = %err, "failed to stop spectrum provider");
            }
        }
    }
}

/// Bind and run the TLS 1.3 + mTLS WebSocket server until `shutdown_rx` signals `true`.
pub async fn run_ws_server(
    listener: TcpListener,
    ctx: Arc<ServerContext>,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let tls_config = ctx.identity.build_tls_config(ctx.trust_store.clone())?;
    let acceptor = TlsAcceptor::from(tls_config);

    let local_addr = listener.local_addr()?;
    info!(addr = %local_addr, "TLS 1.3 / mTLS WebSocket server listening");

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    info!("WebSocket server shutting down");
                    break;
                }
            }
            accept_res = listener.accept() => {
                match accept_res {
                    Ok((stream, peer_addr)) => {
                        let acceptor = acceptor.clone();
                        let ctx = ctx.clone();
                        let shutdown = shutdown_rx.clone();
                        tokio::spawn(async move {
                            if let Err(err) = handle_connection(stream, peer_addr, acceptor, ctx, shutdown).await {
                                debug!(peer = %peer_addr, error = %err, "connection closed");
                            }
                        });
                    }
                    Err(err) => {
                        warn!(error = %err, "TCP accept error");
                    }
                }
            }
        }
    }

    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Endpoint {
    Pair,
    Session,
}

async fn handle_connection(
    tcp: TcpStream,
    peer_addr: SocketAddr,
    acceptor: TlsAcceptor,
    ctx: Arc<ServerContext>,
    shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let tls_stream = acceptor
        .accept(tcp)
        .await
        .with_context(|| format!("TLS handshake failed for {peer_addr}"))?;

    // Extract verified client certificate (if presented during TLS 1.3 handshake).
    let authenticated_client: Option<TrustedClient> = {
        let (_, conn) = tls_stream.get_ref();
        conn.peer_certificates().and_then(|certs| {
            let leaf = certs.first()?;
            let fp = format_fingerprint_hex(&sha256_bytes(leaf.as_ref()));
            ctx.trust_store.find_by_fingerprint(&fp)
        })
    };

    let mut chosen_endpoint: Option<Endpoint> = None;
    let has_valid_client = authenticated_client.is_some();

    let ws_stream = tokio_tungstenite::accept_hdr_async(
        tls_stream,
        |req: &Request, response: Response| -> std::result::Result<Response, ErrorResponse> {
            match req.uri().path() {
                "/v1/pair" => {
                    chosen_endpoint = Some(Endpoint::Pair);
                    Ok(response)
                }
                "/v1/ws" => {
                    if has_valid_client {
                        chosen_endpoint = Some(Endpoint::Session);
                        Ok(response)
                    } else {
                        let mut err_resp = ErrorResponse::new(Some(
                            "mTLS client certificate required and must be paired".into(),
                        ));
                        *err_resp.status_mut() = StatusCode::FORBIDDEN;
                        Err(err_resp)
                    }
                }
                _ => {
                    let mut err_resp = ErrorResponse::new(Some("Unknown endpoint".into()));
                    *err_resp.status_mut() = StatusCode::NOT_FOUND;
                    Err(err_resp)
                }
            }
        },
    )
    .await
    .context("WebSocket upgrade failed")?;

    match chosen_endpoint {
        Some(Endpoint::Pair) => handle_pair_session(ws_stream, peer_addr, ctx).await,
        Some(Endpoint::Session) => {
            let client = authenticated_client.expect("verified during upgrade");
            handle_authenticated_session(ws_stream, peer_addr, client, ctx, shutdown_rx).await
        }
        None => Ok(()),
    }
}

async fn handle_pair_session(
    ws: tokio_tungstenite::WebSocketStream<tokio_rustls::server::TlsStream<TcpStream>>,
    peer_addr: SocketAddr,
    ctx: Arc<ServerContext>,
) -> Result<()> {
    let (mut sink, mut stream) = ws.split();
    let mut seq = 1u64;

    info!(peer = %peer_addr, "incoming pairing connection on /v1/pair");

    // Wait up to 30 seconds for the initial PairRequest message.
    let first_msg = tokio::time::timeout(Duration::from_secs(30), stream.next())
        .await
        .context("timed out waiting for PairRequest")?
        .context("client closed before PairRequest")??;

    let WsMessage::Binary(raw) = first_msg else {
        let env = Envelope::new(
            seq,
            envelope::Payload::Error(ErrorMessage {
                code: "INVALID_FRAME".into(),
                message: "Expected binary Protobuf Envelope with PairRequest".into(),
                in_reply_to_seq: 0,
            }),
        );
        let _ = sink.send(WsMessage::Binary(env.encode_to_bytes())).await;
        return Ok(());
    };

    let req_env = Envelope::decode(raw).context("failed to decode PairRequest envelope")?;
    let Some(envelope::Payload::PairRequest(pair_req)) = req_env.payload else {
        let env = Envelope::new(
            seq,
            envelope::Payload::Error(ErrorMessage {
                code: "EXPECTED_PAIR_REQUEST".into(),
                message: "First message on /v1/pair must be PairRequest".into(),
                in_reply_to_seq: req_env.seq,
            }),
        );
        let _ = sink.send(WsMessage::Binary(env.encode_to_bytes())).await;
        return Ok(());
    };

    let submit_res = ctx.pairing.submit_request(
        pair_req.device_name,
        pair_req.platform,
        pair_req.client_public_key_der,
        &pair_req.client_nonce,
        ctx.identity.fingerprint_bytes(),
    );

    let (pending, server_nonce, mut outcome_rx) = match submit_res {
        Ok(ok) => ok,
        Err(err) => {
            let env = Envelope::new(
                seq,
                envelope::Payload::Error(ErrorMessage {
                    code: "PAIR_REQUEST_INVALID".into(),
                    message: err.to_string(),
                    in_reply_to_seq: req_env.seq,
                }),
            );
            let _ = sink.send(WsMessage::Binary(env.encode_to_bytes())).await;
            return Ok(());
        }
    };

    info!(
        request_id = %pending.request_id,
        device = %pending.device_name,
        sas = %pending.sas_code,
        "queued pairing request; approve via `maxgus-mpris-ctl pair approve {}`",
        pending.request_id
    );

    let pending_env = Envelope::new(
        seq,
        envelope::Payload::PairPending(PairPending {
            request_id: pending.request_id.clone(),
            server_nonce,
            expires_at_unix: pending.expires_at_unix,
        }),
    );
    seq += 1;
    sink.send(WsMessage::Binary(pending_env.encode_to_bytes()))
        .await?;

    // Wait for operator decision, client disconnect, or expiration.
    let timeout_secs = pending
        .expires_at_unix
        .saturating_sub(now_unix_secs())
        .max(1);
    let sleep = tokio::time::sleep(Duration::from_secs(timeout_secs));
    tokio::pin!(sleep);

    let outcome = loop {
        tokio::select! {
            res = &mut outcome_rx => {
                match res {
                    Ok(outcome) => break outcome,
                    Err(_) => break PairOutcome::Expired,
                }
            }
            _ = &mut sleep => {
                ctx.pairing.cancel(&pending.request_id);
                break PairOutcome::Expired;
            }
            incoming = stream.next() => {
                match incoming {
                    Some(Ok(WsMessage::Ping(data))) => {
                        let _ = sink.send(WsMessage::Pong(data)).await;
                    }
                    Some(Ok(WsMessage::Binary(bin))) => {
                        if let Ok(env) = Envelope::decode(bin) {
                            if matches!(env.payload, Some(envelope::Payload::Ping(_))) {
                                let pong = Envelope::new(seq, envelope::Payload::Pong(Pong {}));
                                seq += 1;
                                let _ = sink.send(WsMessage::Binary(pong.encode_to_bytes())).await;
                            }
                        }
                    }
                    Some(Ok(WsMessage::Close(_))) | None => {
                        ctx.pairing.cancel(&pending.request_id);
                        return Ok(());
                    }
                    _ => {}
                }
            }
        }
    };

    let pair_result = match outcome {
        PairOutcome::Approved {
            device_id,
            signed_client_cert_der,
        } => PairResult {
            request_id: pending.request_id,
            decision: PairDecision::Approved as i32,
            device_id,
            signed_client_cert_der,
            reason: String::new(),
        },
        PairOutcome::Rejected { reason } => PairResult {
            request_id: pending.request_id,
            decision: PairDecision::Rejected as i32,
            device_id: String::new(),
            signed_client_cert_der: Vec::new(),
            reason,
        },
        PairOutcome::Expired => PairResult {
            request_id: pending.request_id,
            decision: PairDecision::Expired as i32,
            device_id: String::new(),
            signed_client_cert_der: Vec::new(),
            reason: "Pairing request expired".into(),
        },
    };

    let result_env = Envelope::new(seq, envelope::Payload::PairResult(pair_result));
    let _ = sink
        .send(WsMessage::Binary(result_env.encode_to_bytes()))
        .await;
    let _ = sink.send(WsMessage::Close(None)).await;
    Ok(())
}

async fn handle_authenticated_session(
    ws: tokio_tungstenite::WebSocketStream<tokio_rustls::server::TlsStream<TcpStream>>,
    peer_addr: SocketAddr,
    client: TrustedClient,
    ctx: Arc<ServerContext>,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let session_id = ctx.register_session(&client, peer_addr);
    info!(
        session_id,
        device_id = %client.device_id,
        device = %client.device_name,
        peer = %peer_addr,
        "authenticated mTLS session established"
    );

    let (mut sink, mut stream) = ws.split();
    let mut seq = 1u64;

    // 1. Send ServerHello
    let hello = Envelope::new(
        seq,
        envelope::Payload::ServerHello(ServerHello {
            server_id: ctx.identity.server_id.clone(),
            hostname: ctx.identity.hostname.clone(),
            platform: std::env::consts::OS.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            supports_audio_control: ctx.supports_audio_control,
            supports_spectrum: ctx.spectrum.is_some(),
        }),
    );
    seq += 1;
    if let Err(err) = sink.send(WsMessage::Binary(hello.encode_to_bytes())).await {
        ctx.unregister_session(session_id);
        return Err(err.into());
    }

    // 2. Send initial PlayerSnapshot
    if let Ok(mut players) = ctx.media.list_players().await {
        for p in &mut players {
            ctx.resolve_player_art(p).await;
        }
        let active_player_id = pick_active_player_id(&players);
        let snap = Envelope::new(
            seq,
            envelope::Payload::PlayerSnapshot(PlayerSnapshot {
                players: players.iter().map(PlayerState::from).collect(),
                active_player_id,
            }),
        );
        seq += 1;
        let _ = sink.send(WsMessage::Binary(snap.encode_to_bytes())).await;
    }

    // 3. Send initial AudioSnapshot
    if let Ok(audio_snap) = ctx.audio.snapshot().await {
        let snap = Envelope::new(
            seq,
            envelope::Payload::AudioSnapshot(AudioSnapshot::from(&audio_snap)),
        );
        seq += 1;
        let _ = sink.send(WsMessage::Binary(snap.encode_to_bytes())).await;
    }

    let mut media_rx = ctx.media.subscribe();
    let mut audio_rx = ctx.audio.subscribe();
    let mut revoke_rx = ctx.trust_store.subscribe_revocations();
    let mut spectrum_rx: Option<broadcast::Receiver<Bytes>> = None;

    let result: Result<()> = loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    let _ = sink.send(WsMessage::Close(None)).await;
                    break Ok(());
                }
            }
            revoked = revoke_rx.recv() => {
                if let Ok(revoked_id) = revoked {
                    if revoked_id == client.device_id {
                        info!(device_id = %client.device_id, "closing session for revoked client");
                        let _ = sink.send(WsMessage::Close(None)).await;
                        break Ok(());
                    }
                }
            }
            media_evt = media_rx.recv() => {
                match media_evt {
                    Ok(MediaEvent::PlayerUpdated(mut p)) => {
                        ctx.resolve_player_art(&mut p).await;
                        let env = Envelope::new(
                            seq,
                            envelope::Payload::PlayerUpdated(PlayerUpdated {
                                player: Some(PlayerState::from(&p)),
                            }),
                        );
                        seq += 1;
                        if let Err(err) = sink.send(WsMessage::Binary(env.encode_to_bytes())).await {
                            break Err(err.into());
                        }
                    }
                    Ok(MediaEvent::PlayerRemoved(player_id)) => {
                        let env = Envelope::new(
                            seq,
                            envelope::Payload::PlayerRemoved(PlayerRemoved { player_id }),
                        );
                        seq += 1;
                        if let Err(err) = sink.send(WsMessage::Binary(env.encode_to_bytes())).await {
                            break Err(err.into());
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if let Ok(mut players) = ctx.media.list_players().await {
                            for p in &mut players {
                                ctx.resolve_player_art(p).await;
                            }
                            let active_player_id = pick_active_player_id(&players);
                            let env = Envelope::new(
                                seq,
                                envelope::Payload::PlayerSnapshot(PlayerSnapshot {
                                    players: players.iter().map(PlayerState::from).collect(),
                                    active_player_id,
                                }),
                            );
                            seq += 1;
                            let _ = sink.send(WsMessage::Binary(env.encode_to_bytes())).await;
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => {}
                }
            }
            audio_evt = audio_rx.recv() => {
                match audio_evt {
                    Ok(AudioEvent::SnapshotUpdated(snap)) => {
                        let env = Envelope::new(
                            seq,
                            envelope::Payload::AudioUpdated(AudioUpdated {
                                snapshot: Some(AudioSnapshot::from(&snap)),
                            }),
                        );
                        seq += 1;
                        if let Err(err) = sink.send(WsMessage::Binary(env.encode_to_bytes())).await {
                            break Err(err.into());
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if let Ok(snap) = ctx.audio.snapshot().await {
                            let env = Envelope::new(
                                seq,
                                envelope::Payload::AudioUpdated(AudioUpdated {
                                    snapshot: Some(AudioSnapshot::from(&snap)),
                                }),
                            );
                            seq += 1;
                            let _ = sink.send(WsMessage::Binary(env.encode_to_bytes())).await;
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => {}
                }
            }
            spec_frame = recv_optional_spectrum(&mut spectrum_rx) => {
                if let Some(bands) = spec_frame {
                    let frame = encode_compact_spectrum(&bands);
                    if let Err(err) = sink.send(WsMessage::Binary(frame)).await {
                        break Err(err.into());
                    }
                }
            }
            incoming = stream.next() => {
                match incoming {
                    Some(Ok(WsMessage::Binary(data))) => {
                        match Envelope::decode(data) {
                            Ok(env) => {
                                if let Some(reply) = dispatch_client_envelope(
                                    env,
                                    &ctx,
                                    &mut spectrum_rx,
                                    &mut seq,
                                ).await {
                                    if let Err(err) = sink.send(WsMessage::Binary(reply.encode_to_bytes())).await {
                                        break Err(err.into());
                                    }
                                }
                            }
                            Err(err) => {
                                let err_env = Envelope::new(
                                    seq,
                                    envelope::Payload::Error(ErrorMessage {
                                        code: "DECODE_ERROR".into(),
                                        message: err.to_string(),
                                        in_reply_to_seq: 0,
                                    }),
                                );
                                seq += 1;
                                let _ = sink.send(WsMessage::Binary(err_env.encode_to_bytes())).await;
                            }
                        }
                    }
                    Some(Ok(WsMessage::Ping(payload))) => {
                        let _ = sink.send(WsMessage::Pong(payload)).await;
                    }
                    Some(Ok(WsMessage::Close(_))) | None => break Ok(()),
                    Some(Ok(_)) => {}
                    Some(Err(err)) => break Err(err.into()),
                }
            }
        }
    };

    if spectrum_rx.is_some() {
        ctx.unsubscribe_spectrum().await;
    }
    ctx.unregister_session(session_id);
    info!(session_id, device_id = %client.device_id, "session disconnected");
    result
}

async fn recv_optional_spectrum(rx: &mut Option<broadcast::Receiver<Bytes>>) -> Option<Bytes> {
    let Some(receiver) = rx.as_mut() else {
        std::future::pending::<()>().await;
        unreachable!();
    };
    loop {
        match receiver.recv().await {
            Ok(frame) => return Some(frame),
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(broadcast::error::RecvError::Closed) => return None,
        }
    }
}

async fn dispatch_client_envelope(
    env: Envelope,
    ctx: &Arc<ServerContext>,
    spectrum_rx: &mut Option<broadcast::Receiver<Bytes>>,
    seq: &mut u64,
) -> Option<Envelope> {
    let in_reply_to = env.seq;
    let payload = env.payload?;

    match payload {
        envelope::Payload::Ping(_) => {
            let reply = Envelope::new(*seq, envelope::Payload::Pong(Pong {}));
            *seq += 1;
            Some(reply)
        }
        envelope::Payload::PlayerCommand(cmd) => {
            let Some(action) = cmd.action else {
                return Some(make_error(seq, "EMPTY_COMMAND", "PlayerCommand missing action", in_reply_to));
            };
            let core_cmd = match CorePlayerCommand::try_from(action) {
                Ok(c) => c,
                Err(msg) => return Some(make_error(seq, "INVALID_COMMAND", msg, in_reply_to)),
            };
            if let Err(err) = ctx.media.send_command(&cmd.player_id, core_cmd).await {
                return Some(make_error(seq, "PLAYER_COMMAND_FAILED", &err.to_string(), in_reply_to));
            }
            None
        }
        envelope::Payload::AudioCommand(cmd) => {
            let Some(action) = cmd.action else {
                return Some(make_error(seq, "EMPTY_COMMAND", "AudioCommand missing action", in_reply_to));
            };
            let res = match action {
                audio_command::Action::SetSinkVolume(req) => {
                    let sink = (!req.sink_id.is_empty()).then_some(req.sink_id.as_str());
                    ctx.audio.set_sink_volume(sink, req.volume).await
                }
                audio_command::Action::SetSinkMute(req) => {
                    let sink = (!req.sink_id.is_empty()).then_some(req.sink_id.as_str());
                    ctx.audio.set_sink_mute(sink, req.muted).await
                }
                audio_command::Action::SetDefaultSink(sink_id) => {
                    ctx.audio.set_default_sink(&sink_id).await
                }
                audio_command::Action::SetStreamVolume(req) => {
                    ctx.audio.set_stream_volume(req.stream_id, req.volume).await
                }
                audio_command::Action::SetStreamMute(req) => {
                    ctx.audio.set_stream_mute(req.stream_id, req.muted).await
                }
                audio_command::Action::MoveStreamToSink(req) => {
                    ctx.audio
                        .move_stream_to_sink(req.stream_id, &req.target_sink_id)
                        .await
                }
            };
            if let Err(err) = res {
                return Some(make_error(seq, "AUDIO_COMMAND_FAILED", &err.to_string(), in_reply_to));
            }
            None
        }
        envelope::Payload::ArtRequest(req) => {
            if let Some(art) = ctx.art_cache.get(&req.art_hash) {
                let reply = Envelope::new(
                    *seq,
                    envelope::Payload::ArtResponse(proto::ArtResponse {
                        art_hash: req.art_hash,
                        mime_type: art.mime_type,
                        data: art.data.to_vec(),
                    }),
                );
                *seq += 1;
                Some(reply)
            } else {
                Some(make_error(seq, "ART_NOT_FOUND", "Album artwork not found", in_reply_to))
            }
        }
        envelope::Payload::SpectrumSubscription(sub) => {
            if sub.enabled && spectrum_rx.is_none() {
                let bands = if sub.band_count == 0 { 24 } else { sub.band_count as usize };
                let fps = if sub.target_fps == 0 { 30 } else { sub.target_fps };
                *spectrum_rx = ctx.subscribe_spectrum(bands, fps).await;
            } else if !sub.enabled && spectrum_rx.is_some() {
                *spectrum_rx = None;
                ctx.unsubscribe_spectrum().await;
            }
            None
        }
        _ => None,
    }
}

fn make_error(seq: &mut u64, code: &str, message: &str, in_reply_to_seq: u64) -> Envelope {
    let env = Envelope::new(
        *seq,
        envelope::Payload::Error(ErrorMessage {
            code: code.to_string(),
            message: message.to_string(),
            in_reply_to_seq,
        }),
    );
    *seq += 1;
    env
}

pub fn pick_active_player_id(players: &[CorePlayerState]) -> String {
    if let Some(playing) = players
        .iter()
        .find(|p| p.playback_status == CorePlaybackStatus::Playing)
    {
        return playing.player_id.clone();
    }
    players
        .iter()
        .max_by_key(|p| p.observed_at_unix_ms)
        .map(|p| p.player_id.clone())
        .unwrap_or_default()
}

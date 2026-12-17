use anyhow::{Context, Result};
use maxgus_mpris_core::{AudioSnapshot, PlayerState};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::watch;
use tracing::{debug, info, warn};

use crate::pairing::{PendingPairing, TrustedClient};
use crate::server::{ConnectedClientInfo, ServerContext};

/// Default path for the local Unix control socket (`$XDG_RUNTIME_DIR/maxgus-mpris.sock`).
pub fn default_control_socket_path() -> PathBuf {
    if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir).join("maxgus-mpris.sock");
        }
    }
    PathBuf::from(format!("/tmp/maxgus-mpris-{}.sock", current_uid()))
}

fn current_uid() -> u32 {
    #[cfg(unix)]
    {
        // Avoid adding an extra libc dependency; read UID from env or fallback to 0.
        std::env::var("UID")
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(1000)
    }
    #[cfg(not(unix))]
    {
        0
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum ControlRequest {
    Status,
    PairList,
    PairApprove {
        request_id: String,
    },
    PairReject {
        request_id: String,
        reason: Option<String>,
    },
    ClientsList,
    ClientsRevoke {
        device_id: String,
    },
    Players,
    Sinks,
    Fingerprint,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonStatus {
    pub server_id: String,
    pub hostname: String,
    pub version: String,
    pub fingerprint_colon: String,
    pub connected_clients: Vec<ConnectedClientInfo>,
    pub active_players: usize,
    pub pending_pairings: usize,
    pub paired_clients: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", content = "data", rename_all = "snake_case")]
pub enum ControlResponse {
    Status(DaemonStatus),
    PendingPairings(Vec<PendingPairing>),
    PairApproved(TrustedClient),
    PairRejected { request_id: String },
    Clients(Vec<TrustedClient>),
    ClientRevoked { device_id: String, removed: bool },
    Players(Vec<PlayerState>),
    Audio(AudioSnapshot),
    Fingerprint { hex: String, colon: String },
    Error(String),
}

/// Run the local Unix domain socket server for `maxgus-mpris-ctl`.
pub async fn run_control_server(
    socket_path: PathBuf,
    ctx: Arc<ServerContext>,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    if let Some(parent) = socket_path.parent() {
        fs::create_dir_all(parent)?;
    }
    if socket_path.exists() {
        let _ = fs::remove_file(&socket_path);
    }

    let listener = UnixListener::bind(&socket_path)
        .with_context(|| format!("failed to bind Unix socket {}", socket_path.display()))?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600))?;
    }

    info!(socket = %socket_path.display(), "local control socket listening");

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    break;
                }
            }
            accepted = listener.accept() => {
                match accepted {
                    Ok((stream, _)) => {
                        let ctx = ctx.clone();
                        tokio::spawn(async move {
                            if let Err(err) = handle_control_client(stream, ctx).await {
                                debug!(error = %err, "control client error");
                            }
                        });
                    }
                    Err(err) => {
                        warn!(error = %err, "Unix socket accept error");
                    }
                }
            }
        }
    }

    let _ = fs::remove_file(&socket_path);
    Ok(())
}

async fn handle_control_client(stream: UnixStream, ctx: Arc<ServerContext>) -> Result<()> {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();

    if reader.read_line(&mut line).await? == 0 {
        return Ok(());
    }

    let response = match serde_json::from_str::<ControlRequest>(line.trim()) {
        Ok(req) => dispatch_control_request(req, &ctx).await,
        Err(err) => ControlResponse::Error(format!("invalid control request: {err}")),
    };

    let mut encoded = serde_json::to_string(&response)?;
    encoded.push('\n');
    write_half.write_all(encoded.as_bytes()).await?;
    write_half.flush().await?;
    Ok(())
}

async fn dispatch_control_request(req: ControlRequest, ctx: &ServerContext) -> ControlResponse {
    match req {
        ControlRequest::Status => {
            let players = ctx.media.list_players().await.unwrap_or_default();
            ControlResponse::Status(DaemonStatus {
                server_id: ctx.identity.server_id.clone(),
                hostname: ctx.identity.hostname.clone(),
                version: env!("CARGO_PKG_VERSION").to_string(),
                fingerprint_colon: ctx.identity.fingerprint_colon(),
                connected_clients: ctx.connected_clients(),
                active_players: players.len(),
                pending_pairings: ctx.pairing.list_pending().len(),
                paired_clients: ctx.trust_store.list_clients().len(),
            })
        }
        ControlRequest::PairList => ControlResponse::PendingPairings(ctx.pairing.list_pending()),
        ControlRequest::PairApprove { request_id } => {
            match ctx
                .pairing
                .approve(&request_id, &ctx.identity, &ctx.trust_store)
            {
                Ok(client) => ControlResponse::PairApproved(client),
                Err(err) => ControlResponse::Error(err.to_string()),
            }
        }
        ControlRequest::PairReject { request_id, reason } => {
            match ctx.pairing.reject(&request_id, reason) {
                Ok(()) => ControlResponse::PairRejected { request_id },
                Err(err) => ControlResponse::Error(err.to_string()),
            }
        }
        ControlRequest::ClientsList => ControlResponse::Clients(ctx.trust_store.list_clients()),
        ControlRequest::ClientsRevoke { device_id } => {
            match ctx.trust_store.revoke_client(&device_id) {
                Ok(removed) => ControlResponse::ClientRevoked { device_id, removed },
                Err(err) => ControlResponse::Error(err.to_string()),
            }
        }
        ControlRequest::Players => match ctx.media.list_players().await {
            Ok(players) => ControlResponse::Players(players),
            Err(err) => ControlResponse::Error(err.to_string()),
        },
        ControlRequest::Sinks => match ctx.audio.snapshot().await {
            Ok(snapshot) => ControlResponse::Audio(snapshot),
            Err(err) => ControlResponse::Error(err.to_string()),
        },
        ControlRequest::Fingerprint => ControlResponse::Fingerprint {
            hex: ctx.identity.fingerprint_hex(),
            colon: ctx.identity.fingerprint_colon(),
        },
    }
}

/// Client used by `maxgus-mpris-ctl` to query and administer `maxgus-mprisd`.
pub async fn send_control_request(
    socket_path: &Path,
    request: &ControlRequest,
) -> Result<ControlResponse> {
    let stream = UnixStream::connect(socket_path).await.with_context(|| {
        format!(
            "failed to connect to maxgus-mprisd at {} (is the daemon running?)",
            socket_path.display()
        )
    })?;

    let (read_half, mut write_half) = stream.into_split();
    let mut payload = serde_json::to_string(request)?;
    payload.push('\n');
    write_half.write_all(payload.as_bytes()).await?;
    write_half.flush().await?;

    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    reader
        .read_line(&mut line)
        .await
        .context("failed to read response from daemon")?;

    let resp: ControlResponse =
        serde_json::from_str(line.trim()).context("failed to parse daemon control response")?;
    Ok(resp)
}

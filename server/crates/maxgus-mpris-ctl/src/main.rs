use anyhow::{bail, Result};
use clap::{Parser, Subcommand};
use maxgus_mpris_net::control::{
    default_control_socket_path, send_control_request, ControlRequest, ControlResponse,
};
use maxgus_mpris_net::proto::now_unix_secs;
use std::path::PathBuf;

#[derive(Debug, Parser)]
#[command(
    name = "maxgus-mpris-ctl",
    about = "CLI for managing the local maxgus-mprisd daemon, pairing requests, and audio/media state"
)]
struct Cli {
    /// Override path to the daemon Unix control socket
    #[arg(long)]
    socket: Option<PathBuf>,

    /// Output raw JSON instead of human-readable tables
    #[arg(long, default_value_t = false)]
    json: bool,

    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Show daemon status, connected clients, and active players
    Status,
    /// Manage incoming client pairing requests
    Pair {
        #[command(subcommand)]
        action: PairAction,
    },
    /// Manage paired/trusted client devices
    Clients {
        #[command(subcommand)]
        action: ClientAction,
    },
    /// List currently detected MPRIS players
    Players,
    /// List PipeWire/PulseAudio output sinks and volume/mute state
    Sinks,
    /// Print the server's TLS certificate SHA-256 fingerprint
    Fingerprint,
}

#[derive(Debug, Subcommand)]
enum PairAction {
    /// List pending pairing requests and their 6-digit SAS codes
    List,
    /// Approve a pending pairing request by ID
    Approve { request_id: String },
    /// Reject a pending pairing request by ID
    Reject {
        request_id: String,
        #[arg(long)]
        reason: Option<String>,
    },
}

#[derive(Debug, Subcommand)]
enum ClientAction {
    /// List all paired client devices
    List,
    /// Revoke a paired client device by ID
    Revoke { device_id: String },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    let socket_path = cli.socket.unwrap_or_else(default_control_socket_path);

    let request = match cli.command {
        Command::Status => ControlRequest::Status,
        Command::Pair { action } => match action {
            PairAction::List => ControlRequest::PairList,
            PairAction::Approve { request_id } => ControlRequest::PairApprove { request_id },
            PairAction::Reject { request_id, reason } => {
                ControlRequest::PairReject { request_id, reason }
            }
        },
        Command::Clients { action } => match action {
            ClientAction::List => ControlRequest::ClientsList,
            ClientAction::Revoke { device_id } => ControlRequest::ClientsRevoke { device_id },
        },
        Command::Players => ControlRequest::Players,
        Command::Sinks => ControlRequest::Sinks,
        Command::Fingerprint => ControlRequest::Fingerprint,
    };

    let response = send_control_request(&socket_path, &request).await?;

    if cli.json {
        println!("{}", serde_json::to_string_pretty(&response)?);
        return Ok(());
    }

    match response {
        ControlResponse::Error(msg) => bail!("{msg}"),
        ControlResponse::Status(status) => {
            println!("Maxgus MPRIS Daemon v{}", status.version);
            println!("  Hostname:          {}", status.hostname);
            println!("  Server ID:         {}", status.server_id);
            println!("  TLS Fingerprint:   {}", status.fingerprint_colon);
            println!("  Active Players:    {}", status.active_players);
            println!("  Paired Devices:    {}", status.paired_clients);
            println!("  Pending Pairings:  {}", status.pending_pairings);
            println!("  Connected Clients: {}", status.connected_clients.len());
            for client in status.connected_clients {
                println!(
                    "    - {} ({}, {}) from {}",
                    client.device_name, client.device_id, client.platform, client.peer_addr
                );
            }
        }
        ControlResponse::PendingPairings(items) => {
            if items.is_empty() {
                println!("No pending pairing requests.");
            } else {
                let now = now_unix_secs();
                println!("{:<14} {:<26} {:<10} {:<10}", "ID", "DEVICE", "SAS CODE", "EXPIRES");
                for item in items {
                    let rem = item.expires_at_unix.saturating_sub(now);
                    let exp = format!("{}m {:02}s", rem / 60, rem % 60);
                    let dev = format!("{} ({})", item.device_name, item.platform);
                    println!("{:<14} {:<26} {:<10} {:<10}", item.request_id, dev, item.sas_code, exp);
                }
            }
        }
        ControlResponse::PairApproved(client) => {
            println!(
                "Approved device '{}' ({}) — assigned ID {}",
                client.device_name, client.platform, client.device_id
            );
        }
        ControlResponse::PairRejected { request_id } => {
            println!("Rejected pairing request {request_id}.");
        }
        ControlResponse::Clients(clients) => {
            if clients.is_empty() {
                println!("No paired clients.");
            } else {
                println!("{:<14} {:<24} {:<10} {}", "DEVICE ID", "NAME", "PLATFORM", "CERT FINGERPRINT");
                for c in clients {
                    let short_fp = if c.cert_fingerprint.len() > 16 {
                        format!("{}...", &c.cert_fingerprint[..16])
                    } else {
                        c.cert_fingerprint
                    };
                    println!(
                        "{:<14} {:<24} {:<10} {}",
                        c.device_id, c.device_name, c.platform, short_fp
                    );
                }
            }
        }
        ControlResponse::ClientRevoked { device_id, removed } => {
            if removed {
                println!("Revoked client {device_id} (active sessions disconnected).");
            } else {
                println!("No paired client found with ID {device_id}.");
            }
        }
        ControlResponse::Players(players) => {
            if players.is_empty() {
                println!("No active MPRIS players detected.");
            } else {
                println!("{:<36} {:<14} {:<10} {}", "PLAYER ID", "IDENTITY", "STATUS", "TRACK");
                for p in players {
                    let track = if p.metadata.title.is_empty() {
                        "—".to_string()
                    } else if p.metadata.artists.is_empty() {
                        p.metadata.title
                    } else {
                        format!("{} — {}", p.metadata.artists.join(", "), p.metadata.title)
                    };
                    println!(
                        "{:<36} {:<14} {:<10?} {}",
                        p.player_id, p.identity, p.playback_status, track
                    );
                }
            }
        }
        ControlResponse::Audio(snap) => {
            if snap.sinks.is_empty() {
                println!("No audio sinks available.");
            } else {
                println!("{:<3} {:<38} {:<28} {:<8} {}", "DEF", "SINK ID", "DESCRIPTION", "VOL", "MUTE");
                for s in snap.sinks {
                    let mark = if s.is_default { "*" } else { " " };
                    let vol = format!("{}%", (s.volume * 100.0).round() as u32);
                    let mute = if s.muted { "muted" } else { "unmuted" };
                    println!(
                        "{:<3} {:<38} {:<28} {:<8} {}",
                        mark, s.sink_id, s.description, vol, mute
                    );
                }
            }
            if !snap.streams.is_empty() {
                println!("\nActive Streams:");
                println!("{:<6} {:<18} {:<24} {:<8} {}", "ID", "APP", "MEDIA", "VOL", "SINK");
                for st in snap.streams {
                    let vol = format!("{}%", (st.volume * 100.0).round() as u32);
                    println!(
                        "{:<6} {:<18} {:<24} {:<8} {}",
                        st.stream_id, st.app_name, st.media_name, vol, st.sink_id
                    );
                }
            }
        }
        ControlResponse::Fingerprint { hex, colon } => {
            println!("SHA-256 (colon): {colon}");
            println!("SHA-256 (hex):   {hex}");
        }
    }

    Ok(())
}

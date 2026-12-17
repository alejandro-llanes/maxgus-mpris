use anyhow::{Context, Result};
use clap::Parser;
use maxgus_mpris_audio::{
    FftSpectrumProvider, MockAudioBackend, MockSpectrumProvider, PulseAudioBackend,
    SpectrumProvider,
};
use maxgus_mpris_core::{AudioBackend, MediaBackend};
use maxgus_mpris_linux::{LinuxMprisBackend, MockMediaBackend};
use maxgus_mpris_net::art::ArtCache;
use maxgus_mpris_net::control::{default_control_socket_path, run_control_server};
use maxgus_mpris_net::identity::ServerIdentity;
use maxgus_mpris_net::mdns::MdnsAdvertiser;
use maxgus_mpris_net::pairing::{PairingManager, TrustStore};
use maxgus_mpris_net::server::{run_ws_server, ServerContext};
use maxgus_mpris_net::DEFAULT_PORT;
use serde::Deserialize;
use std::fs;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tracing::{info, warn};
use tracing_subscriber::EnvFilter;

#[derive(Debug, Parser)]
#[command(name = "maxgus-mprisd", about = "Maxgus MPRIS network daemon")]
struct Args {
    /// Address and port to bind the TLS 1.3 / mTLS listener
    #[arg(long)]
    bind: Option<String>,

    /// Path to TOML configuration file (defaults to $XDG_CONFIG_HOME/maxgus-mpris/config.toml)
    #[arg(long)]
    config: Option<PathBuf>,

    /// Directory for server keys, certificates, and trusted_clients.toml
    #[arg(long)]
    data_dir: Option<PathBuf>,

    /// Path to the local Unix control socket (defaults to $XDG_RUNTIME_DIR/maxgus-mpris.sock)
    #[arg(long)]
    socket: Option<PathBuf>,

    /// Disable mDNS (_maxgus-mpris._tcp.local.) advertisement
    #[arg(long, default_value_t = false)]
    no_mdns: bool,

    /// Run with synthetic mock MPRIS players, audio sinks, and spectrum (useful for testing)
    #[arg(long, default_value_t = false)]
    mock: bool,
}

#[derive(Debug, Default, Deserialize)]
struct DaemonConfig {
    bind: Option<String>,
    enable_mdns: Option<bool>,
    enable_spectrum: Option<bool>,
    #[serde(default)]
    extra_tls_sans: Vec<String>,
}

fn default_config_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        if !xdg.trim().is_empty() {
            return PathBuf::from(xdg).join("maxgus-mpris");
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join(".config").join("maxgus-mpris");
    }
    PathBuf::from("./maxgus-mpris-data")
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::from_default_env().add_directive("info".parse()?))
        .init();

    let args = Args::parse();

    let data_dir = args.data_dir.unwrap_or_else(default_config_dir);
    let config_path = args.config.unwrap_or_else(|| data_dir.join("config.toml"));
    let cfg: DaemonConfig = if config_path.exists() {
        let raw = fs::read_to_string(&config_path)
            .with_context(|| format!("failed to read config {}", config_path.display()))?;
        toml::from_str(&raw)
            .with_context(|| format!("failed to parse config {}", config_path.display()))?
    } else {
        DaemonConfig::default()
    };

    let bind_str = args
        .bind
        .or(cfg.bind)
        .unwrap_or_else(|| format!("0.0.0.0:{DEFAULT_PORT}"));
    let socket_path = args.socket.unwrap_or_else(default_control_socket_path);
    let mdns_enabled = !args.no_mdns && cfg.enable_mdns.unwrap_or(true);
    let spectrum_enabled = cfg.enable_spectrum.unwrap_or(true);

    info!(
        bind = %bind_str,
        data_dir = %data_dir.display(),
        socket = %socket_path.display(),
        mock = args.mock,
        "starting maxgus-mprisd"
    );

    // 1. Load or generate server CA & TLS certificate identity + trusted clients store.
    let identity = Arc::new(ServerIdentity::load_or_generate(
        &data_dir,
        &cfg.extra_tls_sans,
    )?);
    info!(
        server_id = %identity.server_id,
        fingerprint = %identity.fingerprint_colon(),
        "server TLS identity ready"
    );

    let trust_store = Arc::new(TrustStore::load_or_create(
        &data_dir.join("trusted_clients.toml"),
    )?);
    let pairing = Arc::new(PairingManager::new());
    let art_cache = Arc::new(ArtCache::new());

    // 2. Initialize MediaBackend, AudioBackend, and optional SpectrumProvider.
    let (media, audio, spectrum, supports_audio): (
        Arc<dyn MediaBackend>,
        Arc<dyn AudioBackend>,
        Option<Arc<dyn SpectrumProvider>>,
        bool,
    ) = if args.mock {
        info!("running in --mock mode with synthetic players, sinks, and spectrum");
        (
            Arc::new(MockMediaBackend::new()),
            Arc::new(MockAudioBackend::new()),
            spectrum_enabled.then(|| Arc::new(MockSpectrumProvider::new()) as Arc<dyn SpectrumProvider>),
            true,
        )
    } else {
        let media = LinuxMprisBackend::connect().await.context(
            "failed to connect to Linux session D-Bus MPRIS2 (pass --mock to run without D-Bus)",
        )?;

        let (audio, supports_audio): (Arc<dyn AudioBackend>, bool) =
            match PulseAudioBackend::connect().await {
                Ok(pa) => {
                    info!("connected to PipeWire/PulseAudio backend");
                    (Arc::new(pa), true)
                }
                Err(err) => {
                    warn!(error = %err, "PipeWire/PulseAudio unavailable; system audio control disabled");
                    (Arc::new(EmptyAudioBackend), false)
                }
            };

        let spectrum: Option<Arc<dyn SpectrumProvider>> = if spectrum_enabled && supports_audio {
            Some(Arc::new(FftSpectrumProvider::new()))
        } else {
            None
        };

        (Arc::new(media), audio, spectrum, supports_audio)
    };

    let ctx = Arc::new(ServerContext::new(
        identity.clone(),
        trust_store,
        pairing,
        art_cache,
        media,
        audio,
        spectrum,
        supports_audio,
    ));

    // 3. Bind network listener.
    let listener = TcpListener::bind(&bind_str)
        .await
        .with_context(|| format!("failed to bind {bind_str}"))?;
    let local_addr: SocketAddr = listener.local_addr()?;

    // 4. Optional mDNS advertisement.
    let mdns_guard = if mdns_enabled {
        match MdnsAdvertiser::start(
            &identity.hostname,
            &identity.hostname,
            local_addr.port(),
            &identity.server_id,
        ) {
            Ok(adv) => Some(adv),
            Err(err) => {
                warn!(error = %err, "mDNS advertisement disabled due to startup error");
                None
            }
        }
    } else {
        None
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    // 5. Spawn local Unix control socket server and TLS 1.3 WebSocket server.
    let control_task = {
        let ctx = ctx.clone();
        let rx = shutdown_rx.clone();
        tokio::spawn(async move {
            if let Err(err) = run_control_server(socket_path, ctx, rx).await {
                warn!(error = %err, "control socket server exited with error");
            }
        })
    };

    let ws_task = {
        let ctx = ctx.clone();
        let rx = shutdown_rx.clone();
        tokio::spawn(async move {
            if let Err(err) = run_ws_server(listener, ctx, rx).await {
                warn!(error = %err, "WebSocket server exited with error");
            }
        })
    };

    wait_for_shutdown_signal().await;
    info!("shutdown signal received; stopping maxgus-mprisd");
    let _ = shutdown_tx.send(true);

    if let Some(adv) = mdns_guard {
        adv.shutdown();
    }
    let _ = tokio::join!(control_task, ws_task);
    info!("maxgus-mprisd stopped cleanly");
    Ok(())
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut sigterm = signal(SignalKind::terminate()).expect("register SIGTERM");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = sigterm.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

struct EmptyAudioBackend;

#[async_trait::async_trait]
impl AudioBackend for EmptyAudioBackend {
    async fn snapshot(&self) -> maxgus_mpris_core::Result<maxgus_mpris_core::AudioSnapshot> {
        Ok(maxgus_mpris_core::AudioSnapshot::default())
    }
    async fn set_sink_volume(&self, _: Option<&str>, _: f64) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    async fn set_sink_mute(&self, _: Option<&str>, _: bool) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    async fn set_default_sink(&self, _: &str) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    async fn set_stream_volume(&self, _: u32, _: f64) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    async fn set_stream_mute(&self, _: u32, _: bool) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    async fn move_stream_to_sink(&self, _: u32, _: &str) -> maxgus_mpris_core::Result<()> {
        Err(maxgus_mpris_core::CoreError::Unsupported("audio backend unavailable".into()))
    }
    fn subscribe(&self) -> tokio::sync::broadcast::Receiver<maxgus_mpris_core::AudioEvent> {
        let (tx, rx) = tokio::sync::broadcast::channel(1);
        drop(tx);
        rx
    }
}

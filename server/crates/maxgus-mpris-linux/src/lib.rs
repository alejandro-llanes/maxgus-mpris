use async_trait::async_trait;
use futures_util::StreamExt;
use maxgus_mpris_core::{
    CoreError, LoopStatus, MediaBackend, MediaEvent, PlaybackStatus, PlayerCapabilities,
    PlayerCommand, PlayerState, Result, TrackMetadata,
};
use std::collections::HashMap;
use std::sync::{Arc, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use tracing::{debug, info};
use zbus::fdo::{DBusProxy, PropertiesProxy};
use zbus::names::{BusName, InterfaceName};
use zbus::zvariant::{ObjectPath, OwnedValue, Value};
use zbus::{Connection, Proxy};

const MPRIS_PREFIX: &str = "org.mpris.MediaPlayer2.";
const MPRIS_PATH: &str = "/org/mpris/MediaPlayer2";
const IFACE_ROOT: &str = "org.mpris.MediaPlayer2";
const IFACE_PLAYER: &str = "org.mpris.MediaPlayer2.Player";

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

/// Linux D-Bus MPRIS2 backend powered by `zbus`.
pub struct LinuxMprisBackend {
    connection: Connection,
    players: Arc<RwLock<HashMap<String, PlayerState>>>,
    watchers: Arc<RwLock<HashMap<String, JoinHandle<()>>>>,
    events_tx: broadcast::Sender<MediaEvent>,
    _name_watcher: JoinHandle<()>,
}

impl LinuxMprisBackend {
    pub async fn connect() -> Result<Self> {
        let connection = Connection::session()
            .await
            .map_err(|e| CoreError::Backend(format!("failed to connect to session D-Bus: {e}")))?;

        let (events_tx, _) = broadcast::channel(128);
        let players = Arc::new(RwLock::new(HashMap::new()));
        let watchers = Arc::new(RwLock::new(HashMap::new()));

        // Initial discovery of all currently running MPRIS2 players.
        let dbus = DBusProxy::new(&connection)
            .await
            .map_err(|e| CoreError::Backend(format!("failed to create DBusProxy: {e}")))?;
        let names = dbus
            .list_names()
            .await
            .map_err(|e| CoreError::Backend(format!("failed to list D-Bus names: {e}")))?;

        for name in names {
            let s = name.as_str();
            if s.starts_with(MPRIS_PREFIX) {
                match fetch_player_state(&connection, s).await {
                    Ok(state) => {
                        info!(player = %s, identity = %state.identity, "discovered MPRIS player");
                        players
                            .write()
                            .expect("players lock poisoned")
                            .insert(s.to_string(), state);
                        spawn_player_watcher(
                            connection.clone(),
                            s.to_string(),
                            players.clone(),
                            watchers.clone(),
                            events_tx.clone(),
                        );
                    }
                    Err(err) => {
                        debug!(player = %s, error = %err, "skipping unreadable MPRIS player");
                    }
                }
            }
        }

        // Watch NameOwnerChanged for players appearing and disappearing.
        let name_watcher = spawn_name_owner_watcher(
            connection.clone(),
            players.clone(),
            watchers.clone(),
            events_tx.clone(),
        );

        Ok(Self {
            connection,
            players,
            watchers,
            events_tx,
            _name_watcher: name_watcher,
        })
    }
}

impl Drop for LinuxMprisBackend {
    fn drop(&mut self) {
        self._name_watcher.abort();
        if let Ok(mut guard) = self.watchers.write() {
            for (_, handle) in guard.drain() {
                handle.abort();
            }
        }
    }
}

#[async_trait]
impl MediaBackend for LinuxMprisBackend {
    async fn list_players(&self) -> Result<Vec<PlayerState>> {
        let mut list: Vec<PlayerState> = self
            .players
            .read()
            .expect("players lock poisoned")
            .values()
            .cloned()
            .collect();
        list.sort_by(|a, b| a.player_id.cmp(&b.player_id));
        Ok(list)
    }

    async fn send_command(&self, player_id: &str, command: PlayerCommand) -> Result<()> {
        let exists = self
            .players
            .read()
            .expect("players lock poisoned")
            .contains_key(player_id);
        if !exists {
            return Err(CoreError::PlayerNotFound(player_id.to_string()));
        }

        let bus_name = BusName::try_from(player_id.to_string())
            .map_err(|e| CoreError::Backend(format!("invalid bus name {player_id}: {e}")))?;

        match command {
            PlayerCommand::Play => call_player_void(&self.connection, bus_name, "Play").await?,
            PlayerCommand::Pause => call_player_void(&self.connection, bus_name, "Pause").await?,
            PlayerCommand::PlayPause => {
                call_player_void(&self.connection, bus_name, "PlayPause").await?
            }
            PlayerCommand::Stop => call_player_void(&self.connection, bus_name, "Stop").await?,
            PlayerCommand::Next => call_player_void(&self.connection, bus_name, "Next").await?,
            PlayerCommand::Previous => {
                call_player_void(&self.connection, bus_name, "Previous").await?
            }
            PlayerCommand::Seek(offset_us) => {
                let proxy = Proxy::new(&self.connection, bus_name, MPRIS_PATH, IFACE_PLAYER)
                    .await
                    .map_err(|e| CoreError::Backend(e.to_string()))?;
                proxy
                    .call_method("Seek", &(offset_us,))
                    .await
                    .map_err(|e| CoreError::Backend(format!("Seek failed: {e}")))?;
            }
            PlayerCommand::SetPosition {
                track_id,
                position_us,
            } => {
                let proxy = Proxy::new(&self.connection, bus_name, MPRIS_PATH, IFACE_PLAYER)
                    .await
                    .map_err(|e| CoreError::Backend(e.to_string()))?;
                let path = ObjectPath::try_from(track_id.as_str()).map_err(|e| {
                    CoreError::Backend(format!("invalid track_id object path '{track_id}': {e}"))
                })?;
                proxy
                    .call_method("SetPosition", &(path, position_us))
                    .await
                    .map_err(|e| CoreError::Backend(format!("SetPosition failed: {e}")))?;
            }
            PlayerCommand::SetVolume(vol) => {
                set_player_property(&self.connection, bus_name, "Volume", Value::F64(vol.clamp(0.0, 1.5))).await?;
            }
            PlayerCommand::SetShuffle(shuffle) => {
                set_player_property(&self.connection, bus_name, "Shuffle", Value::Bool(shuffle))
                    .await?;
            }
            PlayerCommand::SetLoopStatus(status) => {
                let s = match status {
                    LoopStatus::None => "None",
                    LoopStatus::Track => "Track",
                    LoopStatus::Playlist => "Playlist",
                };
                set_player_property(
                    &self.connection,
                    bus_name,
                    "LoopStatus",
                    Value::Str(s.into()),
                )
                .await?;
            }
            PlayerCommand::OpenUri(uri) => {
                let proxy = Proxy::new(&self.connection, bus_name, MPRIS_PATH, IFACE_PLAYER)
                    .await
                    .map_err(|e| CoreError::Backend(e.to_string()))?;
                proxy
                    .call_method("OpenUri", &(uri,))
                    .await
                    .map_err(|e| CoreError::Backend(format!("OpenUri failed: {e}")))?;
            }
            PlayerCommand::Raise => {
                let proxy = Proxy::new(&self.connection, bus_name, MPRIS_PATH, IFACE_ROOT)
                    .await
                    .map_err(|e| CoreError::Backend(e.to_string()))?;
                proxy
                    .call_method("Raise", &())
                    .await
                    .map_err(|e| CoreError::Backend(format!("Raise failed: {e}")))?;
            }
            PlayerCommand::Quit => {
                let proxy = Proxy::new(&self.connection, bus_name, MPRIS_PATH, IFACE_ROOT)
                    .await
                    .map_err(|e| CoreError::Backend(e.to_string()))?;
                proxy
                    .call_method("Quit", &())
                    .await
                    .map_err(|e| CoreError::Backend(format!("Quit failed: {e}")))?;
            }
        }

        // Refresh state immediately so clients get prompt feedback even if player delays signals.
        if let Ok(updated) = fetch_player_state(&self.connection, player_id).await {
            self.players
                .write()
                .expect("players lock poisoned")
                .insert(player_id.to_string(), updated.clone());
            let _ = self.events_tx.send(MediaEvent::PlayerUpdated(updated));
        }

        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<MediaEvent> {
        self.events_tx.subscribe()
    }
}

async fn call_player_void(
    conn: &Connection,
    bus_name: BusName<'_>,
    method: &str,
) -> Result<()> {
    let proxy = Proxy::new(conn, bus_name, MPRIS_PATH, IFACE_PLAYER)
        .await
        .map_err(|e| CoreError::Backend(e.to_string()))?;
    proxy
        .call_method(method, &())
        .await
        .map_err(|e| CoreError::Backend(format!("{method} failed: {e}")))?;
    Ok(())
}

async fn set_player_property(
    conn: &Connection,
    bus_name: BusName<'_>,
    prop_name: &str,
    value: Value<'_>,
) -> Result<()> {
    let props = PropertiesProxy::builder(conn)
        .destination(bus_name)
        .map_err(|e| CoreError::Backend(e.to_string()))?
        .path(MPRIS_PATH)
        .map_err(|e| CoreError::Backend(e.to_string()))?
        .build()
        .await
        .map_err(|e| CoreError::Backend(e.to_string()))?;

    let iface = InterfaceName::from_static_str_unchecked(IFACE_PLAYER);
    props
        .set(iface, prop_name, value)
        .await
        .map_err(|e| CoreError::Backend(format!("set {prop_name} failed: {e}")))?;
    Ok(())
}

fn spawn_name_owner_watcher(
    conn: Connection,
    players: Arc<RwLock<HashMap<String, PlayerState>>>,
    watchers: Arc<RwLock<HashMap<String, JoinHandle<()>>>>,
    events_tx: broadcast::Sender<MediaEvent>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let Ok(dbus) = DBusProxy::new(&conn).await else {
            return;
        };
        let Ok(mut stream) = dbus.receive_name_owner_changed().await else {
            return;
        };

        while let Some(signal) = stream.next().await {
            let Ok(args) = signal.args() else { continue };
            let name = args.name.as_str();
            if !name.starts_with(MPRIS_PREFIX) {
                continue;
            }

            let new_owner = args.new_owner.as_deref().unwrap_or("");
            if new_owner.is_empty() {
                info!(player = %name, "MPRIS player removed");
                players.write().expect("players lock poisoned").remove(name);
                if let Some(handle) = watchers.write().expect("watchers lock poisoned").remove(name) {
                    handle.abort();
                }
                let _ = events_tx.send(MediaEvent::PlayerRemoved(name.to_string()));
            } else {
                match fetch_player_state(&conn, name).await {
                    Ok(state) => {
                        info!(player = %name, identity = %state.identity, "MPRIS player appeared");
                        players
                            .write()
                            .expect("players lock poisoned")
                            .insert(name.to_string(), state.clone());
                        let _ = events_tx.send(MediaEvent::PlayerUpdated(state));
                        spawn_player_watcher(
                            conn.clone(),
                            name.to_string(),
                            players.clone(),
                            watchers.clone(),
                            events_tx.clone(),
                        );
                    }
                    Err(err) => {
                        debug!(player = %name, error = %err, "failed reading newly appeared player");
                    }
                }
            }
        }
    })
}

fn spawn_player_watcher(
    conn: Connection,
    player_id: String,
    players: Arc<RwLock<HashMap<String, PlayerState>>>,
    watchers: Arc<RwLock<HashMap<String, JoinHandle<()>>>>,
    events_tx: broadcast::Sender<MediaEvent>,
) {
    let player_id_key = player_id.clone();
    let handle = tokio::spawn(async move {
        let Ok(bus_name) = BusName::try_from(player_id.clone()) else {
            return;
        };
        let Ok(props_proxy) = PropertiesProxy::builder(&conn)
            .destination(bus_name.clone())
            .and_then(|b| b.path(MPRIS_PATH))
            .map(|b| b.build())
        else {
            return;
        };
        let Ok(props_proxy) = props_proxy.await else {
            return;
        };
        let Ok(mut prop_stream) = props_proxy.receive_properties_changed().await else {
            return;
        };

        let player_proxy = Proxy::new(&conn, bus_name, MPRIS_PATH, IFACE_PLAYER).await.ok();
        let mut seeked_stream = match &player_proxy {
            Some(p) => p.receive_signal("Seeked").await.ok(),
            None => None,
        };

        loop {
            tokio::select! {
                maybe_prop = prop_stream.next() => {
                    let Some(_sig) = maybe_prop else { break };
                    if let Ok(state) = fetch_player_state(&conn, &player_id).await {
                        players
                            .write()
                            .expect("players lock poisoned")
                            .insert(player_id.clone(), state.clone());
                        let _ = events_tx.send(MediaEvent::PlayerUpdated(state));
                    }
                }
                maybe_seek = async {
                    if let Some(s) = seeked_stream.as_mut() {
                        s.next().await
                    } else {
                        std::future::pending().await
                    }
                } => {
                    let Some(_sig) = maybe_seek else { break };
                    if let Ok(state) = fetch_player_state(&conn, &player_id).await {
                        players
                            .write()
                            .expect("players lock poisoned")
                            .insert(player_id.clone(), state.clone());
                        let _ = events_tx.send(MediaEvent::PlayerUpdated(state));
                    }
                }
            }
        }
    });

    let mut guard = watchers.write().expect("watchers lock poisoned");
    if let Some(old) = guard.insert(player_id_key, handle) {
        old.abort();
    }
}

async fn fetch_player_state(conn: &Connection, player_id: &str) -> Result<PlayerState> {
    let bus_name = BusName::try_from(player_id.to_string())
        .map_err(|e| CoreError::Backend(e.to_string()))?;

    let props = PropertiesProxy::builder(conn)
        .destination(bus_name)
        .map_err(|e| CoreError::Backend(e.to_string()))?
        .path(MPRIS_PATH)
        .map_err(|e| CoreError::Backend(e.to_string()))?
        .build()
        .await
        .map_err(|e| CoreError::Backend(e.to_string()))?;

    let root_iface = InterfaceName::from_static_str_unchecked(IFACE_ROOT);
    let player_iface = InterfaceName::from_static_str_unchecked(IFACE_PLAYER);

    let root_map = props.get_all(root_iface).await.unwrap_or_default();
    let player_map = props
        .get_all(player_iface.clone())
        .await
        .map_err(|e| CoreError::Backend(format!("GetAll(Player) failed for {player_id}: {e}")))?;

    let observed_at_unix_ms = now_unix_ms();

    let identity = get_string(&root_map, "Identity")
        .unwrap_or_else(|| player_id.trim_start_matches(MPRIS_PREFIX).to_string());

    let playback_status = match get_string(&player_map, "PlaybackStatus").as_deref() {
        Some("Playing") => PlaybackStatus::Playing,
        Some("Paused") => PlaybackStatus::Paused,
        _ => PlaybackStatus::Stopped,
    };

    let loop_status = match get_string(&player_map, "LoopStatus").as_deref() {
        Some("Track") => LoopStatus::Track,
        Some("Playlist") => LoopStatus::Playlist,
        _ => LoopStatus::None,
    };

    let shuffle = get_bool(&player_map, "Shuffle").unwrap_or(false);
    let rate = get_f64(&player_map, "Rate").unwrap_or(1.0);
    let volume = get_f64(&player_map, "Volume");
    let position_us = match get_i64(&player_map, "Position") {
        Some(pos) => pos,
        None => props
            .get(player_iface, "Position")
            .await
            .ok()
            .and_then(|v| value_to_i64(&v))
            .unwrap_or(0),
    };

    let metadata = player_map
        .get("Metadata")
        .map(parse_metadata)
        .unwrap_or_default();

    let capabilities = PlayerCapabilities {
        can_control: get_bool(&player_map, "CanControl").unwrap_or(true),
        can_play: get_bool(&player_map, "CanPlay").unwrap_or(true),
        can_pause: get_bool(&player_map, "CanPause").unwrap_or(true),
        can_go_next: get_bool(&player_map, "CanGoNext").unwrap_or(true),
        can_go_previous: get_bool(&player_map, "CanGoPrevious").unwrap_or(true),
        can_seek: get_bool(&player_map, "CanSeek").unwrap_or(false),
        can_raise: get_bool(&root_map, "CanRaise").unwrap_or(false),
        can_quit: get_bool(&root_map, "CanQuit").unwrap_or(false),
    };

    Ok(PlayerState {
        player_id: player_id.to_string(),
        identity,
        playback_status,
        loop_status,
        shuffle,
        rate,
        volume,
        position_us,
        observed_at_unix_ms,
        metadata,
        capabilities,
    })
}

fn unwrap_variant<'a>(mut val: &'a Value<'a>) -> &'a Value<'a> {
    while let Value::Value(inner) = val {
        val = inner.as_ref();
    }
    val
}

fn value_to_string(val: &Value<'_>) -> Option<String> {
    match unwrap_variant(val) {
        Value::Str(s) => Some(s.as_str().to_string()),
        Value::ObjectPath(p) => Some(p.as_str().to_string()),
        _ => None,
    }
}

fn value_to_string_list(val: &Value<'_>) -> Vec<String> {
    match unwrap_variant(val) {
        Value::Array(arr) => arr
            .iter()
            .filter_map(value_to_string)
            .filter(|s| !s.is_empty())
            .collect(),
        Value::Str(s) if !s.is_empty() => vec![s.as_str().to_string()],
        _ => Vec::new(),
    }
}

fn value_to_i64(val: &Value<'_>) -> Option<i64> {
    match unwrap_variant(val) {
        Value::I64(n) => Some(*n),
        Value::U64(n) => Some(*n as i64),
        Value::I32(n) => Some(*n as i64),
        Value::U32(n) => Some(*n as i64),
        Value::F64(n) => Some(*n as i64),
        _ => None,
    }
}

fn parse_metadata(val: &OwnedValue) -> TrackMetadata {
    let inner: &Value<'_> = unwrap_variant(val);
    let Value::Dict(dict) = inner else {
        return TrackMetadata::default();
    };

    let mut meta = TrackMetadata::default();
    let mut album_artists: Vec<String> = Vec::new();

    for (k, v) in dict.iter() {
        let Some(key) = value_to_string(k) else {
            continue;
        };
        match key.as_str() {
            "mpris:trackid" => {
                if let Some(s) = value_to_string(v) {
                    meta.track_id = s;
                }
            }
            "xesam:title" => {
                if let Some(s) = value_to_string(v) {
                    meta.title = s;
                }
            }
            "xesam:album" => {
                if let Some(s) = value_to_string(v) {
                    meta.album = s;
                }
            }
            "xesam:artist" => {
                let artists = value_to_string_list(v);
                if !artists.is_empty() {
                    meta.artists = artists;
                }
            }
            "xesam:albumArtist" => {
                album_artists = value_to_string_list(v);
            }
            "mpris:length" => {
                if let Some(len) = value_to_i64(v) {
                    meta.length_us = len;
                }
            }
            "mpris:artUrl" => {
                if let Some(s) = value_to_string(v) {
                    if !s.is_empty() {
                        meta.art_url = Some(s);
                    }
                }
            }
            "xesam:url" => {
                if let Some(s) = value_to_string(v) {
                    if !s.is_empty() {
                        meta.url = Some(s);
                    }
                }
            }
            _ => {}
        }
    }

    if meta.artists.is_empty() && !album_artists.is_empty() {
        meta.artists = album_artists;
    }

    meta
}

fn get_string(map: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    map.get(key).and_then(|v| value_to_string(v))
}

fn get_bool(map: &HashMap<String, OwnedValue>, key: &str) -> Option<bool> {
    map.get(key).and_then(|v| match unwrap_variant(v) {
        Value::Bool(b) => Some(*b),
        _ => None,
    })
}

fn get_f64(map: &HashMap<String, OwnedValue>, key: &str) -> Option<f64> {
    map.get(key).and_then(|v| match unwrap_variant(v) {
        Value::F64(n) => Some(*n),
        Value::I64(n) => Some(*n as f64),
        Value::U64(n) => Some(*n as f64),
        _ => None,
    })
}

fn get_i64(map: &HashMap<String, OwnedValue>, key: &str) -> Option<i64> {
    map.get(key).and_then(|v| value_to_i64(v))
}

/// In-memory mock `MediaBackend` for development, automated tests, and non-Linux hosts (`--mock`).
pub struct MockMediaBackend {
    players: RwLock<HashMap<String, PlayerState>>,
    events_tx: broadcast::Sender<MediaEvent>,
}

impl Default for MockMediaBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl MockMediaBackend {
    pub fn new() -> Self {
        let (events_tx, _) = broadcast::channel(64);
        let mut map = HashMap::new();
        map.insert(
            "org.mpris.MediaPlayer2.spotify".to_string(),
            PlayerState {
                player_id: "org.mpris.MediaPlayer2.spotify".into(),
                identity: "Spotify".into(),
                playback_status: PlaybackStatus::Playing,
                loop_status: LoopStatus::Playlist,
                shuffle: true,
                rate: 1.0,
                volume: Some(0.85),
                position_us: 48_000_000,
                observed_at_unix_ms: now_unix_ms(),
                metadata: TrackMetadata {
                    track_id: "/com/spotify/track/demo1".into(),
                    title: "Midnight City".into(),
                    artists: vec!["M83".into()],
                    album: "Hurry Up, We're Dreaming".into(),
                    length_us: 243_000_000,
                    art_url: None,
                    art_hash: None,
                    url: None,
                },
                capabilities: PlayerCapabilities {
                    can_control: true,
                    can_play: true,
                    can_pause: true,
                    can_go_next: true,
                    can_go_previous: true,
                    can_seek: true,
                    can_raise: true,
                    can_quit: false,
                },
            },
        );
        map.insert(
            "org.mpris.MediaPlayer2.mpv".to_string(),
            PlayerState {
                player_id: "org.mpris.MediaPlayer2.mpv".into(),
                identity: "mpv".into(),
                playback_status: PlaybackStatus::Paused,
                loop_status: LoopStatus::None,
                shuffle: false,
                rate: 1.0,
                volume: Some(1.0),
                position_us: 120_000_000,
                observed_at_unix_ms: now_unix_ms(),
                metadata: TrackMetadata {
                    track_id: "/org/mpv/track/1".into(),
                    title: "Lo-Fi Study Beats (FLAC)".into(),
                    artists: vec!["Local Library".into()],
                    album: "Focus Mix".into(),
                    length_us: 360_000_000,
                    art_url: None,
                    art_hash: None,
                    url: None,
                },
                capabilities: PlayerCapabilities {
                    can_control: true,
                    can_play: true,
                    can_pause: true,
                    can_go_next: true,
                    can_go_previous: true,
                    can_seek: true,
                    can_raise: false,
                    can_quit: true,
                },
            },
        );

        Self {
            players: RwLock::new(map),
            events_tx,
        }
    }
}

#[async_trait]
impl MediaBackend for MockMediaBackend {
    async fn list_players(&self) -> Result<Vec<PlayerState>> {
        let mut list: Vec<_> = self
            .players
            .read()
            .expect("mock players lock poisoned")
            .values()
            .cloned()
            .collect();
        list.sort_by(|a, b| a.player_id.cmp(&b.player_id));
        Ok(list)
    }

    async fn send_command(&self, player_id: &str, command: PlayerCommand) -> Result<()> {
        let updated = {
            let mut guard = self.players.write().expect("mock players lock poisoned");
            let player = guard
                .get_mut(player_id)
                .ok_or_else(|| CoreError::PlayerNotFound(player_id.to_string()))?;

            let now = now_unix_ms();
            if player.playback_status == PlaybackStatus::Playing {
                let elapsed_us =
                    ((now.saturating_sub(player.observed_at_unix_ms)) as f64 * 1000.0 * player.rate)
                        as i64;
                player.position_us = (player.position_us + elapsed_us)
                    .clamp(0, player.metadata.length_us.max(0));
            }
            player.observed_at_unix_ms = now;

            match command {
                PlayerCommand::Play => player.playback_status = PlaybackStatus::Playing,
                PlayerCommand::Pause => player.playback_status = PlaybackStatus::Paused,
                PlayerCommand::PlayPause => {
                    player.playback_status = match player.playback_status {
                        PlaybackStatus::Playing => PlaybackStatus::Paused,
                        PlaybackStatus::Paused | PlaybackStatus::Stopped => PlaybackStatus::Playing,
                    };
                }
                PlayerCommand::Stop => {
                    player.playback_status = PlaybackStatus::Stopped;
                    player.position_us = 0;
                }
                PlayerCommand::Next | PlayerCommand::Previous => {
                    player.position_us = 0;
                }
                PlayerCommand::Seek(offset) => {
                    player.position_us = (player.position_us + offset)
                        .clamp(0, player.metadata.length_us.max(0));
                }
                PlayerCommand::SetPosition { position_us, .. } => {
                    player.position_us =
                        position_us.clamp(0, player.metadata.length_us.max(0));
                }
                PlayerCommand::SetVolume(v) => player.volume = Some(v.clamp(0.0, 1.5)),
                PlayerCommand::SetShuffle(s) => player.shuffle = s,
                PlayerCommand::SetLoopStatus(ls) => player.loop_status = ls,
                PlayerCommand::OpenUri(uri) => player.metadata.url = Some(uri),
                PlayerCommand::Raise | PlayerCommand::Quit => {}
            }

            player.clone()
        };

        let _ = self.events_tx.send(MediaEvent::PlayerUpdated(updated));
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<MediaEvent> {
        self.events_tx.subscribe()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zbus::zvariant::Value;

    #[test]
    fn parses_spotify_a_sv_metadata_with_nested_variants() {
        // Real D-Bus `Metadata` property has signature `a{sv}`, where every dict value is a Variant.
        let mut map: HashMap<String, Value<'_>> = HashMap::new();
        map.insert(
            "mpris:trackid".into(),
            Value::new(ObjectPath::try_from("/com/spotify/track/5k0LL4yfTRr1hNBUeg8UPV").unwrap()),
        );
        map.insert("mpris:length".into(), Value::new(127_852_000u64));
        map.insert(
            "mpris:artUrl".into(),
            Value::new("https://i.scdn.co/image/ab67616d0000b2737e5b820e98c82c3b73a5298d"),
        );
        map.insert("xesam:album".into(), Value::new("Bruises"));
        map.insert("xesam:title".into(), Value::new("Bruises"));
        map.insert("xesam:artist".into(), Value::new(vec!["KREZUS"]));
        map.insert(
            "xesam:url".into(),
            Value::new("https://open.spotify.com/track/5k0LL4yfTRr1hNBUeg8UPV"),
        );

        let owned = OwnedValue::try_from(Value::from(map)).expect("build a{sv} OwnedValue");
        let meta = parse_metadata(&owned);

        assert_eq!(meta.track_id, "/com/spotify/track/5k0LL4yfTRr1hNBUeg8UPV");
        assert_eq!(meta.title, "Bruises");
        assert_eq!(meta.album, "Bruises");
        assert_eq!(meta.artists, vec!["KREZUS".to_string()]);
        assert_eq!(meta.length_us, 127_852_000);
        assert_eq!(
            meta.art_url.as_deref(),
            Some("https://i.scdn.co/image/ab67616d0000b2737e5b820e98c82c3b73a5298d")
        );
        assert_eq!(
            meta.url.as_deref(),
            Some("https://open.spotify.com/track/5k0LL4yfTRr1hNBUeg8UPV")
        );
    }
}

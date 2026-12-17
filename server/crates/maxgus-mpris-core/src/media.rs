use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;

use crate::Result;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlaybackStatus {
    Playing,
    Paused,
    Stopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LoopStatus {
    None,
    Track,
    Playlist,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TrackMetadata {
    pub track_id: String,
    pub title: String,
    pub artists: Vec<String>,
    pub album: String,
    pub length_us: i64,
    pub art_url: Option<String>,
    pub art_hash: Option<String>,
    pub url: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PlayerCapabilities {
    pub can_control: bool,
    pub can_play: bool,
    pub can_pause: bool,
    pub can_go_next: bool,
    pub can_go_previous: bool,
    pub can_seek: bool,
    pub can_raise: bool,
    pub can_quit: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlayerState {
    pub player_id: String,
    pub identity: String,
    pub playback_status: PlaybackStatus,
    pub loop_status: LoopStatus,
    pub shuffle: bool,
    pub rate: f64,
    pub volume: Option<f64>,
    pub position_us: i64,
    pub observed_at_unix_ms: u64,
    pub metadata: TrackMetadata,
    pub capabilities: PlayerCapabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum PlayerCommand {
    Play,
    Pause,
    PlayPause,
    Stop,
    Next,
    Previous,
    Seek(i64),
    SetPosition { track_id: String, position_us: i64 },
    SetVolume(f64),
    SetShuffle(bool),
    SetLoopStatus(LoopStatus),
    OpenUri(String),
    Raise,
    Quit,
}

#[derive(Debug, Clone)]
pub enum MediaEvent {
    PlayerUpdated(PlayerState),
    PlayerRemoved(String),
}

/// Platform-agnostic media control port (Linux MPRIS2, Windows SMTC, macOS MediaRemote).
#[async_trait]
pub trait MediaBackend: Send + Sync {
    async fn list_players(&self) -> Result<Vec<PlayerState>>;
    async fn send_command(&self, player_id: &str, command: PlayerCommand) -> Result<()>;
    fn subscribe(&self) -> broadcast::Receiver<MediaEvent>;
}

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;

use crate::Result;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioSink {
    pub sink_id: String,
    pub description: String,
    pub active_port: Option<String>,
    pub icon_hint: Option<String>,
    pub volume: f64,
    pub muted: bool,
    pub is_default: bool,
    pub available: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioStream {
    pub stream_id: u32,
    pub app_name: String,
    pub media_name: String,
    pub sink_id: String,
    pub volume: f64,
    pub muted: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AudioSnapshot {
    pub sinks: Vec<AudioSink>,
    pub default_sink_id: Option<String>,
    pub streams: Vec<AudioStream>,
}

#[derive(Debug, Clone)]
pub enum AudioEvent {
    SnapshotUpdated(AudioSnapshot),
}

/// Platform-agnostic system audio port (PipeWire/PulseAudio, CoreAudio, Windows Core Audio).
#[async_trait]
pub trait AudioBackend: Send + Sync {
    async fn snapshot(&self) -> Result<AudioSnapshot>;
    async fn set_sink_volume(&self, sink_id: Option<&str>, volume: f64) -> Result<()>;
    async fn set_sink_mute(&self, sink_id: Option<&str>, muted: bool) -> Result<()>;
    async fn set_default_sink(&self, sink_id: &str) -> Result<()>;
    async fn set_stream_volume(&self, stream_id: u32, volume: f64) -> Result<()>;
    async fn set_stream_mute(&self, stream_id: u32, muted: bool) -> Result<()>;
    async fn move_stream_to_sink(&self, stream_id: u32, sink_id: &str) -> Result<()>;
    fn subscribe(&self) -> broadcast::Receiver<AudioEvent>;
}

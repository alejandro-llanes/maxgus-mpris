use bytes::{BufMut, Bytes, BytesMut};
use maxgus_mpris_core::{
    AudioSink as CoreAudioSink, AudioSnapshot as CoreAudioSnapshot, AudioStream as CoreAudioStream,
    LoopStatus as CoreLoopStatus, PlaybackStatus as CorePlaybackStatus,
    PlayerCapabilities as CorePlayerCapabilities, PlayerCommand as CorePlayerCommand,
    PlayerState as CorePlayerState, TrackMetadata as CoreTrackMetadata,
};
use prost::Message;
use std::time::{SystemTime, UNIX_EPOCH};

/// Compact binary spectrum frame magic header (`0x53` = `'S'`), per `protocol/SPEC.md`.
pub const COMPACT_SPECTRUM_MAGIC: u8 = 0x53;

pub fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn encode_compact_spectrum(bands: &[u8]) -> Bytes {
    let count = bands.len().min(u8::MAX as usize);
    let mut buf = BytesMut::with_capacity(2 + count);
    buf.put_u8(COMPACT_SPECTRUM_MAGIC);
    buf.put_u8(count as u8);
    buf.put_slice(&bands[..count]);
    buf.freeze()
}

pub fn decode_compact_spectrum(data: &[u8]) -> Option<&[u8]> {
    if data.len() < 2 || data[0] != COMPACT_SPECTRUM_MAGIC {
        return None;
    }
    let count = data[1] as usize;
    if data.len() != 2 + count {
        return None;
    }
    Some(&data[2..])
}

// ============================================================================
// Envelope & Session Messages (protocol/v1/envelope.proto)
// ============================================================================

#[derive(Clone, PartialEq, Message)]
pub struct Envelope {
    #[prost(uint64, tag = "1")]
    pub seq: u64,
    #[prost(uint64, tag = "2")]
    pub timestamp_ms: u64,
    #[prost(oneof = "envelope::Payload", tags = "10, 11, 12, 13, 20, 21, 22, 30, 31, 32, 33, 34, 35, 40, 41, 42, 50, 51")]
    pub payload: Option<envelope::Payload>,
}

impl Envelope {
    pub fn new(seq: u64, payload: envelope::Payload) -> Self {
        Self {
            seq,
            timestamp_ms: now_unix_ms(),
            payload: Some(payload),
        }
    }

    pub fn encode_to_bytes(&self) -> Bytes {
        let mut buf = BytesMut::with_capacity(self.encoded_len());
        self.encode(&mut buf).expect("encoding to BytesMut cannot fail");
        buf.freeze()
    }
}

pub mod envelope {
    use super::*;

    #[derive(Clone, PartialEq, ::prost::Oneof)]
    pub enum Payload {
        #[prost(message, tag = "10")]
        Ping(Ping),
        #[prost(message, tag = "11")]
        Pong(Pong),
        #[prost(message, tag = "12")]
        ServerHello(ServerHello),
        #[prost(message, tag = "13")]
        Error(ErrorMessage),

        #[prost(message, tag = "20")]
        PairRequest(PairRequest),
        #[prost(message, tag = "21")]
        PairPending(PairPending),
        #[prost(message, tag = "22")]
        PairResult(PairResult),

        #[prost(message, tag = "30")]
        PlayerSnapshot(PlayerSnapshot),
        #[prost(message, tag = "31")]
        PlayerUpdated(PlayerUpdated),
        #[prost(message, tag = "32")]
        PlayerRemoved(PlayerRemoved),
        #[prost(message, tag = "33")]
        PlayerCommand(PlayerCommand),
        #[prost(message, tag = "34")]
        ArtRequest(ArtRequest),
        #[prost(message, tag = "35")]
        ArtResponse(ArtResponse),

        #[prost(message, tag = "40")]
        AudioSnapshot(AudioSnapshot),
        #[prost(message, tag = "41")]
        AudioUpdated(AudioUpdated),
        #[prost(message, tag = "42")]
        AudioCommand(AudioCommand),

        #[prost(message, tag = "50")]
        SpectrumSubscription(SpectrumSubscription),
        #[prost(message, tag = "51")]
        SpectrumFrame(SpectrumFrame),
    }
}

#[derive(Clone, PartialEq, Message)]
pub struct Ping {}

#[derive(Clone, PartialEq, Message)]
pub struct Pong {}

#[derive(Clone, PartialEq, Message)]
pub struct ServerHello {
    #[prost(string, tag = "1")]
    pub server_id: String,
    #[prost(string, tag = "2")]
    pub hostname: String,
    #[prost(string, tag = "3")]
    pub platform: String,
    #[prost(string, tag = "4")]
    pub version: String,
    #[prost(bool, tag = "5")]
    pub supports_audio_control: bool,
    #[prost(bool, tag = "6")]
    pub supports_spectrum: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct ErrorMessage {
    #[prost(string, tag = "1")]
    pub code: String,
    #[prost(string, tag = "2")]
    pub message: String,
    #[prost(uint64, tag = "3")]
    pub in_reply_to_seq: u64,
}

// ============================================================================
// Pairing Messages (protocol/v1/pairing.proto)
// ============================================================================

#[derive(Clone, PartialEq, Message)]
pub struct PairRequest {
    #[prost(string, tag = "1")]
    pub device_name: String,
    #[prost(string, tag = "2")]
    pub platform: String,
    #[prost(bytes = "vec", tag = "3")]
    pub client_public_key_der: Vec<u8>,
    #[prost(bytes = "vec", tag = "4")]
    pub client_nonce: Vec<u8>,
}

#[derive(Clone, PartialEq, Message)]
pub struct PairPending {
    #[prost(string, tag = "1")]
    pub request_id: String,
    #[prost(bytes = "vec", tag = "2")]
    pub server_nonce: Vec<u8>,
    #[prost(uint64, tag = "3")]
    pub expires_at_unix: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, ::prost::Enumeration)]
#[repr(i32)]
pub enum PairDecision {
    Unspecified = 0,
    Approved = 1,
    Rejected = 2,
    Expired = 3,
}

#[derive(Clone, PartialEq, Message)]
pub struct PairResult {
    #[prost(string, tag = "1")]
    pub request_id: String,
    #[prost(enumeration = "PairDecision", tag = "2")]
    pub decision: i32,
    #[prost(string, tag = "3")]
    pub device_id: String,
    #[prost(bytes = "vec", tag = "4")]
    pub signed_client_cert_der: Vec<u8>,
    #[prost(string, tag = "5")]
    pub reason: String,
}

// ============================================================================
// MPRIS Media Messages (protocol/v1/mpris.proto)
// ============================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, ::prost::Enumeration)]
#[repr(i32)]
pub enum PlaybackStatus {
    Unspecified = 0,
    Playing = 1,
    Paused = 2,
    Stopped = 3,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, ::prost::Enumeration)]
#[repr(i32)]
pub enum LoopStatus {
    Unspecified = 0,
    None = 1,
    Track = 2,
    Playlist = 3,
}

#[derive(Clone, PartialEq, Message)]
pub struct TrackMetadata {
    #[prost(string, tag = "1")]
    pub track_id: String,
    #[prost(string, tag = "2")]
    pub title: String,
    #[prost(string, repeated, tag = "3")]
    pub artists: Vec<String>,
    #[prost(string, tag = "4")]
    pub album: String,
    #[prost(int64, tag = "5")]
    pub length_us: i64,
    #[prost(string, tag = "6")]
    pub art_hash: String,
    #[prost(string, tag = "7")]
    pub url: String,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerCapabilities {
    #[prost(bool, tag = "1")]
    pub can_control: bool,
    #[prost(bool, tag = "2")]
    pub can_play: bool,
    #[prost(bool, tag = "3")]
    pub can_pause: bool,
    #[prost(bool, tag = "4")]
    pub can_go_next: bool,
    #[prost(bool, tag = "5")]
    pub can_go_previous: bool,
    #[prost(bool, tag = "6")]
    pub can_seek: bool,
    #[prost(bool, tag = "7")]
    pub can_raise: bool,
    #[prost(bool, tag = "8")]
    pub can_quit: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerState {
    #[prost(string, tag = "1")]
    pub player_id: String,
    #[prost(string, tag = "2")]
    pub identity: String,
    #[prost(enumeration = "PlaybackStatus", tag = "3")]
    pub playback_status: i32,
    #[prost(enumeration = "LoopStatus", tag = "4")]
    pub loop_status: i32,
    #[prost(bool, tag = "5")]
    pub shuffle: bool,
    #[prost(double, tag = "6")]
    pub rate: f64,
    #[prost(double, optional, tag = "7")]
    pub volume: Option<f64>,
    #[prost(int64, tag = "8")]
    pub position_us: i64,
    #[prost(uint64, tag = "9")]
    pub observed_at_unix_ms: u64,
    #[prost(message, optional, tag = "10")]
    pub metadata: Option<TrackMetadata>,
    #[prost(message, optional, tag = "11")]
    pub capabilities: Option<PlayerCapabilities>,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerSnapshot {
    #[prost(message, repeated, tag = "1")]
    pub players: Vec<PlayerState>,
    #[prost(string, tag = "2")]
    pub active_player_id: String,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerUpdated {
    #[prost(message, optional, tag = "1")]
    pub player: Option<PlayerState>,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerRemoved {
    #[prost(string, tag = "1")]
    pub player_id: String,
}

#[derive(Clone, PartialEq, Message)]
pub struct PlayerCommand {
    #[prost(string, tag = "1")]
    pub player_id: String,
    #[prost(oneof = "player_command::Action", tags = "10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23")]
    pub action: Option<player_command::Action>,
}

pub mod player_command {
    use super::*;

    #[derive(Clone, PartialEq, ::prost::Oneof)]
    pub enum Action {
        #[prost(bool, tag = "10")]
        Play(bool),
        #[prost(bool, tag = "11")]
        Pause(bool),
        #[prost(bool, tag = "12")]
        PlayPause(bool),
        #[prost(bool, tag = "13")]
        Stop(bool),
        #[prost(bool, tag = "14")]
        Next(bool),
        #[prost(bool, tag = "15")]
        Previous(bool),
        #[prost(int64, tag = "16")]
        SeekOffsetUs(i64),
        #[prost(message, tag = "17")]
        SetPosition(SetPositionRequest),
        #[prost(double, tag = "18")]
        SetVolume(f64),
        #[prost(bool, tag = "19")]
        SetShuffle(bool),
        #[prost(enumeration = "LoopStatus", tag = "20")]
        SetLoopStatus(i32),
        #[prost(string, tag = "21")]
        OpenUri(String),
        #[prost(bool, tag = "22")]
        Raise(bool),
        #[prost(bool, tag = "23")]
        Quit(bool),
    }
}

#[derive(Clone, PartialEq, Message)]
pub struct SetPositionRequest {
    #[prost(string, tag = "1")]
    pub track_id: String,
    #[prost(int64, tag = "2")]
    pub position_us: i64,
}

#[derive(Clone, PartialEq, Message)]
pub struct ArtRequest {
    #[prost(string, tag = "1")]
    pub art_hash: String,
    #[prost(uint32, tag = "2")]
    pub max_dimension: u32,
}

#[derive(Clone, PartialEq, Message)]
pub struct ArtResponse {
    #[prost(string, tag = "1")]
    pub art_hash: String,
    #[prost(string, tag = "2")]
    pub mime_type: String,
    #[prost(bytes = "vec", tag = "3")]
    pub data: Vec<u8>,
}

// ============================================================================
// System Audio Messages (protocol/v1/audio.proto)
// ============================================================================

#[derive(Clone, PartialEq, Message)]
pub struct AudioSink {
    #[prost(string, tag = "1")]
    pub sink_id: String,
    #[prost(string, tag = "2")]
    pub description: String,
    #[prost(string, tag = "3")]
    pub active_port: String,
    #[prost(string, tag = "4")]
    pub icon_hint: String,
    #[prost(double, tag = "5")]
    pub volume: f64,
    #[prost(bool, tag = "6")]
    pub muted: bool,
    #[prost(bool, tag = "7")]
    pub is_default: bool,
    #[prost(bool, tag = "8")]
    pub available: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct AudioStream {
    #[prost(uint32, tag = "1")]
    pub stream_id: u32,
    #[prost(string, tag = "2")]
    pub app_name: String,
    #[prost(string, tag = "3")]
    pub media_name: String,
    #[prost(string, tag = "4")]
    pub sink_id: String,
    #[prost(double, tag = "5")]
    pub volume: f64,
    #[prost(bool, tag = "6")]
    pub muted: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct AudioSnapshot {
    #[prost(message, repeated, tag = "1")]
    pub sinks: Vec<AudioSink>,
    #[prost(string, tag = "2")]
    pub default_sink_id: String,
    #[prost(message, repeated, tag = "3")]
    pub streams: Vec<AudioStream>,
}

#[derive(Clone, PartialEq, Message)]
pub struct AudioUpdated {
    #[prost(message, optional, tag = "1")]
    pub snapshot: Option<AudioSnapshot>,
}

#[derive(Clone, PartialEq, Message)]
pub struct AudioCommand {
    #[prost(oneof = "audio_command::Action", tags = "1, 2, 3, 4, 5, 6")]
    pub action: Option<audio_command::Action>,
}

pub mod audio_command {
    use super::*;

    #[derive(Clone, PartialEq, ::prost::Oneof)]
    pub enum Action {
        #[prost(message, tag = "1")]
        SetSinkVolume(SetSinkVolume),
        #[prost(message, tag = "2")]
        SetSinkMute(SetSinkMute),
        #[prost(string, tag = "3")]
        SetDefaultSink(String),
        #[prost(message, tag = "4")]
        SetStreamVolume(SetStreamVolume),
        #[prost(message, tag = "5")]
        SetStreamMute(SetStreamMute),
        #[prost(message, tag = "6")]
        MoveStreamToSink(MoveStreamToSink),
    }
}

#[derive(Clone, PartialEq, Message)]
pub struct SetSinkVolume {
    #[prost(string, tag = "1")]
    pub sink_id: String,
    #[prost(double, tag = "2")]
    pub volume: f64,
}

#[derive(Clone, PartialEq, Message)]
pub struct SetSinkMute {
    #[prost(string, tag = "1")]
    pub sink_id: String,
    #[prost(bool, tag = "2")]
    pub muted: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct SetStreamVolume {
    #[prost(uint32, tag = "1")]
    pub stream_id: u32,
    #[prost(double, tag = "2")]
    pub volume: f64,
}

#[derive(Clone, PartialEq, Message)]
pub struct SetStreamMute {
    #[prost(uint32, tag = "1")]
    pub stream_id: u32,
    #[prost(bool, tag = "2")]
    pub muted: bool,
}

#[derive(Clone, PartialEq, Message)]
pub struct MoveStreamToSink {
    #[prost(uint32, tag = "1")]
    pub stream_id: u32,
    #[prost(string, tag = "2")]
    pub target_sink_id: String,
}

// ============================================================================
// Spectrum Visualizer Messages (protocol/v1/spectrum.proto)
// ============================================================================

#[derive(Clone, PartialEq, Message)]
pub struct SpectrumSubscription {
    #[prost(bool, tag = "1")]
    pub enabled: bool,
    #[prost(uint32, tag = "2")]
    pub band_count: u32,
    #[prost(uint32, tag = "3")]
    pub target_fps: u32,
}

#[derive(Clone, PartialEq, Message)]
pub struct SpectrumFrame {
    #[prost(bytes = "vec", tag = "1")]
    pub bands: Vec<u8>,
}

// ============================================================================
// Conversions between core domain types and protobuf wire types
// ============================================================================

impl From<CorePlaybackStatus> for PlaybackStatus {
    fn from(value: CorePlaybackStatus) -> Self {
        match value {
            CorePlaybackStatus::Playing => PlaybackStatus::Playing,
            CorePlaybackStatus::Paused => PlaybackStatus::Paused,
            CorePlaybackStatus::Stopped => PlaybackStatus::Stopped,
        }
    }
}

impl From<CoreLoopStatus> for LoopStatus {
    fn from(value: CoreLoopStatus) -> Self {
        match value {
            CoreLoopStatus::None => LoopStatus::None,
            CoreLoopStatus::Track => LoopStatus::Track,
            CoreLoopStatus::Playlist => LoopStatus::Playlist,
        }
    }
}

impl From<LoopStatus> for CoreLoopStatus {
    fn from(value: LoopStatus) -> Self {
        match value {
            LoopStatus::Track => CoreLoopStatus::Track,
            LoopStatus::Playlist => CoreLoopStatus::Playlist,
            LoopStatus::None | LoopStatus::Unspecified => CoreLoopStatus::None,
        }
    }
}

impl From<&CoreTrackMetadata> for TrackMetadata {
    fn from(meta: &CoreTrackMetadata) -> Self {
        Self {
            track_id: meta.track_id.clone(),
            title: meta.title.clone(),
            artists: meta.artists.clone(),
            album: meta.album.clone(),
            length_us: meta.length_us,
            art_hash: meta.art_hash.clone().unwrap_or_default(),
            url: meta.url.clone().unwrap_or_default(),
        }
    }
}

impl From<&CorePlayerCapabilities> for PlayerCapabilities {
    fn from(cap: &CorePlayerCapabilities) -> Self {
        Self {
            can_control: cap.can_control,
            can_play: cap.can_play,
            can_pause: cap.can_pause,
            can_go_next: cap.can_go_next,
            can_go_previous: cap.can_go_previous,
            can_seek: cap.can_seek,
            can_raise: cap.can_raise,
            can_quit: cap.can_quit,
        }
    }
}

impl From<&CorePlayerState> for PlayerState {
    fn from(p: &CorePlayerState) -> Self {
        Self {
            player_id: p.player_id.clone(),
            identity: p.identity.clone(),
            playback_status: PlaybackStatus::from(p.playback_status) as i32,
            loop_status: LoopStatus::from(p.loop_status) as i32,
            shuffle: p.shuffle,
            rate: p.rate,
            volume: p.volume,
            position_us: p.position_us,
            observed_at_unix_ms: p.observed_at_unix_ms,
            metadata: Some(TrackMetadata::from(&p.metadata)),
            capabilities: Some(PlayerCapabilities::from(&p.capabilities)),
        }
    }
}

impl TryFrom<player_command::Action> for CorePlayerCommand {
    type Error = &'static str;

    fn try_from(action: player_command::Action) -> Result<Self, Self::Error> {
        Ok(match action {
            player_command::Action::Play(_) => CorePlayerCommand::Play,
            player_command::Action::Pause(_) => CorePlayerCommand::Pause,
            player_command::Action::PlayPause(_) => CorePlayerCommand::PlayPause,
            player_command::Action::Stop(_) => CorePlayerCommand::Stop,
            player_command::Action::Next(_) => CorePlayerCommand::Next,
            player_command::Action::Previous(_) => CorePlayerCommand::Previous,
            player_command::Action::SeekOffsetUs(offset) => CorePlayerCommand::Seek(offset),
            player_command::Action::SetPosition(req) => CorePlayerCommand::SetPosition {
                track_id: req.track_id,
                position_us: req.position_us,
            },
            player_command::Action::SetVolume(vol) => CorePlayerCommand::SetVolume(vol),
            player_command::Action::SetShuffle(shuffle) => CorePlayerCommand::SetShuffle(shuffle),
            player_command::Action::SetLoopStatus(status) => {
                let ls = LoopStatus::try_from(status).unwrap_or(LoopStatus::None);
                CorePlayerCommand::SetLoopStatus(ls.into())
            }
            player_command::Action::OpenUri(uri) => CorePlayerCommand::OpenUri(uri),
            player_command::Action::Raise(_) => CorePlayerCommand::Raise,
            player_command::Action::Quit(_) => CorePlayerCommand::Quit,
        })
    }
}

impl From<&CoreAudioSink> for AudioSink {
    fn from(s: &CoreAudioSink) -> Self {
        Self {
            sink_id: s.sink_id.clone(),
            description: s.description.clone(),
            active_port: s.active_port.clone().unwrap_or_default(),
            icon_hint: s.icon_hint.clone().unwrap_or_default(),
            volume: s.volume,
            muted: s.muted,
            is_default: s.is_default,
            available: s.available,
        }
    }
}

impl From<&CoreAudioStream> for AudioStream {
    fn from(s: &CoreAudioStream) -> Self {
        Self {
            stream_id: s.stream_id,
            app_name: s.app_name.clone(),
            media_name: s.media_name.clone(),
            sink_id: s.sink_id.clone(),
            volume: s.volume,
            muted: s.muted,
        }
    }
}

impl From<&CoreAudioSnapshot> for AudioSnapshot {
    fn from(snap: &CoreAudioSnapshot) -> Self {
        Self {
            sinks: snap.sinks.iter().map(AudioSink::from).collect(),
            default_sink_id: snap.default_sink_id.clone().unwrap_or_default(),
            streams: snap.streams.iter().map(AudioStream::from).collect(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_envelope_player_snapshot() {
        let env = Envelope {
            seq: 42,
            timestamp_ms: 1700000000123,
            payload: Some(envelope::Payload::PlayerSnapshot(PlayerSnapshot {
                players: vec![PlayerState {
                    player_id: "org.mpris.MediaPlayer2.spotify".into(),
                    identity: "Spotify".into(),
                    playback_status: PlaybackStatus::Playing as i32,
                    loop_status: LoopStatus::Playlist as i32,
                    shuffle: true,
                    rate: 1.0,
                    volume: Some(0.85),
                    position_us: 12_500_000,
                    observed_at_unix_ms: 1700000000100,
                    metadata: Some(TrackMetadata {
                        track_id: "/track/1".into(),
                        title: "Neon Dreams".into(),
                        artists: vec!["Synth Wave".into(), "Guest".into()],
                        album: "Midnight".into(),
                        length_us: 240_000_000,
                        art_hash: "deadbeef".into(),
                        url: "https://example.com".into(),
                    }),
                    capabilities: Some(PlayerCapabilities {
                        can_control: true,
                        can_play: true,
                        can_pause: true,
                        can_go_next: true,
                        can_go_previous: true,
                        can_seek: true,
                        can_raise: false,
                        can_quit: false,
                    }),
                }],
                active_player_id: "org.mpris.MediaPlayer2.spotify".into(),
            })),
        };

        let bytes = env.encode_to_bytes();
        let decoded = Envelope::decode(bytes).expect("decode envelope");
        assert_eq!(env, decoded);
    }

    #[test]
    fn roundtrip_compact_spectrum() {
        let bands = vec![0u8, 64, 128, 255, 10];
        let encoded = encode_compact_spectrum(&bands);
        assert_eq!(encoded[0], COMPACT_SPECTRUM_MAGIC);
        assert_eq!(encoded[1], 5);
        assert_eq!(decode_compact_spectrum(&encoded), Some(bands.as_slice()));
        assert_eq!(decode_compact_spectrum(&[0x00, 1, 2]), None);
    }
}

pub mod audio;
pub mod error;
pub mod media;

pub use audio::{AudioBackend, AudioEvent, AudioSink, AudioSnapshot, AudioStream};
pub use error::{CoreError, Result};
pub use media::{
    LoopStatus, MediaBackend, MediaEvent, PlaybackStatus, PlayerCapabilities, PlayerCommand,
    PlayerState, TrackMetadata,
};

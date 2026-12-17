use thiserror::Error;

#[derive(Debug, Error)]
pub enum CoreError {
    #[error("player not found: {0}")]
    PlayerNotFound(String),

    #[error("audio sink not found: {0}")]
    SinkNotFound(String),

    #[error("audio stream not found: {0}")]
    StreamNotFound(u32),

    #[error("unsupported operation: {0}")]
    Unsupported(String),

    #[error("backend error: {0}")]
    Backend(String),
}

pub type Result<T> = std::result::Result<T, CoreError>;

//! Persistent local PTYs for an authenticated remoteDesktop terminal transport.

mod backend;
pub mod demo;
mod manager;
pub mod protocol;

pub use manager::{
    Attachment, OpenOptions, ReadEvent, TerminalInfo, TerminalManager, TerminalState,
    DEFAULT_HISTORY_BYTES, MAX_DATA_BYTES,
};

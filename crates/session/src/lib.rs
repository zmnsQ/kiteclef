//! Session orchestration: REST control plane, WSS signaling, path selection,
//! generation/replay guards, DTLS fingerprint verification, WOL and the
//! media-engine contract from protocol/v1/engine.schema.json.

pub mod control;
pub mod dtls;
pub mod engine;
pub mod extensions;
pub mod generation;
pub mod path;
pub mod signal;
pub mod wol;

pub use control::{
    AccessCode, Acl, AclEntry, Challenge, Config, ControlClient, Device, Devices, Grant,
    Preferences, Register, Rotate, SocketAuth, SocketTicket, Tokens, Wake,
};
pub use dtls::{verify_three_way, DtlsVerification};
pub use engine::{
    Bridge, EngineCapabilities, EngineCommand, EngineStart, Format, MediaEngine, MediaMode,
};
pub use generation::{FrameMeta, GenerationGuard, GenerationReject};
pub use path::{
    choose_path, Candidate, CandidateKind, PathDecision, PathKind, PathMachine, PathPhase,
    RelayRecheck,
};
pub use signal::SignalClient;
pub use wol::{magic_packet, send_magic_packet, WolTarget};

pub const PROTOCOL_VERSION: u8 = 1;
pub const SIGNAL_SUBPROTOCOL: &str = "rd.v1";

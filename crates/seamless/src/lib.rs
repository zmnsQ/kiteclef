//! Per-window desktop sharing for an authorized, ordered peer session.
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use thiserror::Error;

pub mod client;
pub mod drop_gate;
pub mod drop_handoff;
mod geometry;
mod host;
#[cfg(target_os = "macos")]
pub mod macos;
pub mod protocol;
pub mod surface_io;
#[cfg(windows)]
pub mod windows;

pub use geometry::{map_point, MappedPoint, Viewport};
pub use host::{BackgroundAccess, Grants, Host, WindowScope};
pub use protocol::{
    BackgroundAction, Binding, ChangeEvent, Command, ControlError, KeyAction, MouseButton, Reply,
    Request, Snapshot, WindowInput,
};

pub const CHANNEL: &str = "rd.seamless.v1";
pub const VERSION: u8 = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bounds {
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WindowState {
    Normal,
    Minimized,
    Maximized,
    Focused,
}

/// Native identity stays on the host. The backend owns its platform lifetime checks.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct NativeWindow {
    pub id: u64,
    pub pid: u32,
    pub app_name: String,
    pub bundle_or_exe: String,
    pub title: String,
    pub bounds: Bounds,
    pub scale: f64,
    pub state: WindowState,
    pub z_order: i32,
    pub closable: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct WindowInfo {
    pub window_id: String,
    pub app_name: String,
    pub bundle_or_exe: String,
    pub title: String,
    pub bounds: Bounds,
    pub scale: f64,
    pub state: WindowState,
    pub z_order: i32,
    pub closable: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Operation {
    Focus,
    Move { x: i32, y: i32 },
    Resize { w: u32, h: u32 },
    Minimize,
    Close,
}

/// Locally configured launch destination. Only a catalog key crosses the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppTarget {
    MacBundle(String),
    WindowsExe(PathBuf),
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum BackendError {
    #[error("window is no longer available")]
    NotFound,
    #[error("the operating system denied access")]
    PermissionDenied,
    #[error("this operation is unavailable on this platform")]
    Unsupported,
    #[error("{0}")]
    Failed(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub bgra: Vec<u8>,
}

impl Frame {
    pub fn validate(&self) -> Result<(), BackendError> {
        let needed = u64::from(self.stride) * u64::from(self.height);
        if self.width == 0
            || self.height == 0
            || u64::from(self.stride) < u64::from(self.width) * 4
            || needed != self.bgra.len() as u64
        {
            return Err(BackendError::Failed("invalid BGRA frame layout".into()));
        }
        Ok(())
    }
}

pub trait WindowBackend {
    fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError>;
    fn control(&mut self, id: u64, op: &Operation) -> Result<(), BackendError>;
    fn background(
        &mut self,
        _window: &NativeWindow,
        _frame: &protocol::FrameHeader,
        _point: MappedPoint,
        _action: &protocol::BackgroundAction,
    ) -> Result<(), BackendError> {
        Err(BackendError::Unsupported)
    }
    /// Type into the text field selected by an earlier `background(Press)`.
    /// The lease is revalidated; no video frame stamp is involved.
    fn key_in_window(
        &mut self,
        _window: &NativeWindow,
        _lease: u64,
        _action: &protocol::KeyAction,
    ) -> Result<(), BackendError> {
        Err(BackendError::Unsupported)
    }
    /// Direct OS-level mouse/keyboard/IME input targeting a bound window.
    fn window_input(
        &mut self,
        _window: &NativeWindow,
        _event: &protocol::WindowInput,
    ) -> Result<(), BackendError> {
        Err(BackendError::Unsupported)
    }
    /// An exact live match allows capture to skip refreshing unrelated windows.
    /// False falls back to the full inventory, including changed or revoked leases.
    fn capture_window_unchanged(&mut self, _window: &NativeWindow) -> Result<bool, BackendError> {
        Ok(false)
    }
    /// Stop the native capture owned by this attachment, without closing its source window.
    fn release_capture(&mut self, _id: u64) {}
    fn capture(&mut self, id: u64) -> Result<Frame, BackendError>;
    fn launch(&mut self, app: &AppTarget) -> Result<(), BackendError>;
}

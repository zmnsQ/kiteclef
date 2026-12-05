use crate::{
    client::Intent, BackendError, Bounds, MappedPoint, Operation, Viewport, WindowInfo, VERSION,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use thiserror::Error;

/// A different lease is issued on each attachment after detach, close or disconnect.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    pub window_id: String,
    pub lease: u64,
}

/// Goes with a frame on the session's authenticated media transport. Use the stamp of
/// the frame actually presented by the local window when submitting an input sample.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FrameHeader {
    pub window_id: String,
    pub lease: u64,
    pub geometry: u64,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    pub revision: u64,
    pub windows: Vec<WindowInfo>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Changes {
    pub from_revision: u64,
    pub revision: u64,
    pub upsert: Vec<WindowInfo>,
    pub removed: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ChangeEvent {
    pub v: u8,
    pub method: String,
    pub params: Changes,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum BackgroundAction {
    Press,
    SetText { text: String },
    Scroll { dx: f64, dy: f64 },
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "method", content = "params", deny_unknown_fields)]
pub enum Command {
    #[serde(rename = "seamless.windows.list")]
    List {},
    #[serde(rename = "seamless.apps.list")]
    Apps {},
    #[serde(rename = "seamless.app.launch")]
    Launch { app_id: String },
    #[serde(rename = "seamless.window.attach")]
    Attach { window_id: String },
    #[serde(rename = "seamless.window.detach")]
    Detach(Binding),
    #[serde(rename = "seamless.window.focus")]
    Focus(Binding),
    #[serde(rename = "seamless.window.resize")]
    Resize {
        window_id: String,
        lease: u64,
        w: u32,
        h: u32,
    },
    #[serde(rename = "seamless.window.move")]
    Move {
        window_id: String,
        lease: u64,
        x: i32,
        y: i32,
    },
    #[serde(rename = "seamless.window.minimize")]
    Minimize(Binding),
    #[serde(rename = "seamless.window.close")]
    Close(Binding),
    #[serde(rename = "seamless.window.background")]
    Background {
        frame: FrameHeader,
        viewport: Viewport,
        x: f64,
        y: f64,
        action: BackgroundAction,
    },
    #[serde(rename = "seamless.window.map_input")]
    MapInput {
        frame: FrameHeader,
        viewport: Viewport,
        x: f64,
        y: f64,
    },
}

impl From<Intent> for Command {
    fn from(intent: Intent) -> Self {
        let Intent {
            window_id,
            lease,
            operation,
        } = intent;
        match operation {
            Operation::Focus => Self::Focus(Binding { window_id, lease }),
            Operation::Minimize => Self::Minimize(Binding { window_id, lease }),
            Operation::Close => Self::Close(Binding { window_id, lease }),
            Operation::Move { x, y } => Self::Move {
                window_id,
                lease,
                x,
                y,
            },
            Operation::Resize { w, h } => Self::Resize {
                window_id,
                lease,
                w,
                h,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Request {
    pub v: u8,
    pub id: u64,
    #[serde(flatten)]
    pub command: Command,
}
impl Request {
    pub fn new(id: u64, command: Command) -> Self {
        Self {
            v: VERSION,
            id,
            command,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error, Serialize, Deserialize)]
#[serde(tag = "code", rename_all = "snake_case")]
pub enum ControlError {
    #[error("unsupported seamless protocol version")]
    UnsupportedVersion,
    #[error("malformed seamless message")]
    BadRequest,
    #[error("request ID has already been used")]
    StaleRequest,
    #[error("request a new window list before applying this change")]
    RevisionMismatch,
    #[error("window is no longer available")]
    WindowGone,
    #[error("window attachment is no longer active")]
    StaleLease,
    #[error("refresh the window frame before mapping input")]
    StaleFrame,
    #[error("point is outside the displayed window")]
    OutsideWindow,
    #[error("invalid window geometry")]
    InvalidGeometry,
    #[error("session has ended")]
    Disconnected,
    #[error("operation has not been authorized")]
    PermissionDenied,
    #[error("platform does not support the operation")]
    Unsupported,
    #[error("platform operation failed: {message}")]
    Backend { message: String },
}
impl From<BackendError> for ControlError {
    fn from(error: BackendError) -> Self {
        match error {
            BackendError::NotFound => Self::WindowGone,
            BackendError::PermissionDenied => Self::PermissionDenied,
            BackendError::Unsupported => Self::Unsupported,
            BackendError::Failed(message) => Self::Backend { message },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Success {
    Snapshot(Snapshot),
    Apps {
        app_ids: Vec<String>,
    },
    Attached {
        binding: Binding,
        window: WindowInfo,
    },
    Applied {},
    Mapped {
        binding: Binding,
        point: MappedPoint,
    },
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Outcome {
    Ok { result: Success },
    Err { error: ControlError },
}
impl From<Result<Success, ControlError>> for Outcome {
    fn from(value: Result<Success, ControlError>) -> Self {
        match value {
            Ok(result) => Self::Ok { result },
            Err(error) => Self::Err { error },
        }
    }
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Reply {
    pub v: u8,
    pub id: u64,
    #[serde(flatten)]
    pub outcome: Outcome,
}

pub(crate) fn reply(id: u64, result: Result<Success, ControlError>) -> Reply {
    Reply {
        v: VERSION,
        id,
        outcome: result.into(),
    }
}

impl ChangeEvent {
    pub(crate) fn new(params: Changes) -> Self {
        Self {
            v: VERSION,
            method: "seamless.windows.changed".into(),
            params,
        }
    }
    pub fn validate(&self) -> bool {
        self.v == VERSION
            && self.method == "seamless.windows.changed"
            && self.params.from_revision < self.params.revision
    }
}

impl Snapshot {
    /// Apply an ordered event atomically. Fetch a fresh list if the baseline was missed.
    pub fn apply(&mut self, event: ChangeEvent) -> Result<(), ControlError> {
        if !event.validate() {
            return Err(ControlError::BadRequest);
        }
        let changes = event.params;
        if self.revision != changes.from_revision {
            return Err(ControlError::RevisionMismatch);
        }
        let mut touched = BTreeSet::new();
        for id in changes
            .removed
            .iter()
            .chain(changes.upsert.iter().map(|w| &w.window_id))
        {
            if id.is_empty() || !touched.insert(id.as_str()) {
                return Err(ControlError::BadRequest);
            }
        }
        self.windows
            .retain(|w| !touched.contains(w.window_id.as_str()));
        self.windows.extend(changes.upsert);
        self.windows.sort_by(|a, b| {
            a.z_order
                .cmp(&b.z_order)
                .then_with(|| a.window_id.cmp(&b.window_id))
        });
        self.revision = changes.revision;
        Ok(())
    }
}

pub const MAX_REQUEST_BYTES: usize = 16 * 1024;

/// Short helper for a renderer to compute its aspect-fitted content rectangle.
pub fn aspect_fit(width: f64, height: f64, image: (u32, u32)) -> Result<Viewport, ControlError> {
    if !width.is_finite()
        || !height.is_finite()
        || width <= 0.
        || height <= 0.
        || image.0 == 0
        || image.1 == 0
    {
        return Err(ControlError::InvalidGeometry);
    }
    let ratio = (width / f64::from(image.0)).min(height / f64::from(image.1));
    let (w, h) = (ratio * f64::from(image.0), ratio * f64::from(image.1));
    if !w.is_finite() || !h.is_finite() || w <= 0.0 || h <= 0.0 {
        return Err(ControlError::InvalidGeometry);
    }
    Ok(Viewport {
        x: (width - w) / 2.0,
        y: (height - h) / 2.0,
        w,
        h,
    })
}

pub(crate) fn valid_bounds(bounds: Bounds) -> bool {
    bounds.w > 0
        && bounds.h > 0
        && i64::from(bounds.x) + i64::from(bounds.w) - 1 <= i64::from(i32::MAX)
        && i64::from(bounds.y) + i64::from(bounds.h) - 1 <= i64::from(i32::MAX)
}

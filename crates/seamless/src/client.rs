//! Local native windows for one authenticated seamless-app session. Drive on the GUI thread.
//! A separate manager per connection prevents previously authorized leases crossing sessions.
//! For split-DPI or multi-monitor desks, use DesktopMapping::fit(remote_display, factory.work_area()?)
//! to place even negative-origin remote displays in the local work area. Both directions use the
//! same transform. Native frames are aspect-fit. The embedding input handler supplies top-left
//! content-relative coordinates (quartz points or Win32 client pixels) and content_viewport()
//! to the host's MapInput command. This manager emits window operations only.
use crate::protocol::FrameHeader;
use crate::{BackendError, Bounds, ControlError, Frame, Operation, WindowInfo};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub use macos::{NativeWindow, NativeWindows};
#[allow(dead_code)]
mod geometry;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::{NativeWindow, NativeWindows};

pub const GEOMETRY_INTERVAL: Duration = Duration::from_millis(40);
#[derive(Debug)]
pub struct Intent {
    pub window_id: String,
    pub lease: u64,
    pub operation: Operation,
}

/// Events from locally owned surfaces. A backend suppresses notifications produced by its own update().
#[derive(Debug, Default)]
pub struct LocalEvents {
    pub geometry: Option<Bounds>,
    pub focused: bool,
    pub minimized: bool,
    pub close: bool,
}
pub trait LocalWindow {
    fn update(&mut self, info: &WindowInfo) -> Result<(), BackendError>;
    fn present(&mut self, frame: &Frame) -> Result<(), BackendError>;
    fn take_events(&mut self) -> LocalEvents;
}
pub trait WindowFactory {
    type Surface: LocalWindow;
    fn create(&mut self, info: &WindowInfo) -> Result<Self::Surface, BackendError>;
    fn pump(&mut self);
}

fn invalid(msg: &str) -> BackendError {
    BackendError::Failed(msg.to_owned())
}
fn valid_local_bounds(b: Bounds) -> Result<(), BackendError> {
    if b.w == 0 || b.h == 0 || b.w > i32::MAX as u32 || b.h > i32::MAX as u32 {
        Err(invalid("invalid native window extent"))
    } else {
        Ok(())
    }
}
fn valid_info(info: &WindowInfo) -> Result<(), BackendError> {
    valid_local_bounds(info.bounds)?;
    if info.window_id.is_empty()
        || info.title.contains('\0')
        || !info.scale.is_finite()
        || info.scale <= 0.
    {
        return Err(invalid("invalid remote window metadata"));
    }
    Ok(())
}
fn valid_frame(f: &Frame) -> Result<(), BackendError> {
    f.validate()?;
    if f.width > i32::MAX as u32 || f.height > i32::MAX as u32 {
        return Err(invalid("frame exceeds native drawing dimensions"));
    }
    Ok(())
}

/// Converts Quartz points or Win32 physical pixels to local desktop units, and back.
#[derive(Clone, Copy, Debug)]
pub struct DesktopMapping {
    remote_origin: (i32, i32),
    local_origin: (i32, i32),
    ratio: f64,
}
impl Default for DesktopMapping {
    fn default() -> Self {
        Self {
            remote_origin: (0, 0),
            local_origin: (0, 0),
            ratio: 1.,
        }
    }
}
impl DesktopMapping {
    pub fn new(
        remote_origin: (i32, i32),
        local_origin: (i32, i32),
        local_units_per_remote_unit: f64,
    ) -> Result<Self, BackendError> {
        if local_units_per_remote_unit <= 0. || !local_units_per_remote_unit.is_finite() {
            return Err(invalid("invalid desktop scale"));
        }
        Ok(Self {
            remote_origin,
            local_origin,
            ratio: local_units_per_remote_unit,
        })
    }
    /// Place a remote display (including one left of its primary) inside the chosen local work area.
    pub fn fit(remote: Bounds, local: Bounds) -> Result<Self, BackendError> {
        if [remote.w, remote.h, local.w, local.h].contains(&0) {
            return Err(invalid("empty desktop bounds"));
        }
        let ratio = (f64::from(local.w) / f64::from(remote.w))
            .min(f64::from(local.h) / f64::from(remote.h));
        Self::new((remote.x, remote.y), (local.x, local.y), ratio)
    }
    fn convert(&self, b: Bounds, reverse: bool) -> Result<Bounds, BackendError> {
        let (from, to, ratio) = if reverse {
            (self.local_origin, self.remote_origin, 1. / self.ratio)
        } else {
            (self.remote_origin, self.local_origin, self.ratio)
        };
        let pos = |p: i32, a: i32, z: i32| {
            let v = ((f64::from(p) - f64::from(a)) * ratio + f64::from(z)).round();
            if (f64::from(i32::MIN)..=f64::from(i32::MAX)).contains(&v) {
                Ok(v as i32)
            } else {
                Err(invalid("desktop coordinate overflow"))
            }
        };
        let len = |n: u32| {
            let v = (f64::from(n) * ratio).round().max(1.);
            if n > 0 && v <= f64::from(i32::MAX) {
                Ok(v as u32)
            } else {
                Err(invalid("desktop size overflow"))
            }
        };
        Ok(Bounds {
            x: pos(b.x, from.0, to.0)?,
            y: pos(b.y, from.1, to.1)?,
            w: len(b.w)?,
            h: len(b.h)?,
        })
    }
    pub fn to_local(&self, remote: Bounds) -> Result<Bounds, BackendError> {
        self.convert(remote, false)
    }
    pub fn to_remote(&self, local: Bounds) -> Result<Bounds, BackendError> {
        self.convert(local, true)
    }
}

struct Entry<S> {
    surface: S,
    lease: u64,
    closable: bool,
    close_requested: bool,
    remote: Bounds,
    last: Bounds,
    pending: Option<Bounds>,
    last_sent: Option<Duration>,
    geometry_floor: u64,
    presented: Option<FrameHeader>,
}

pub struct WindowManager<B: WindowFactory> {
    windows: BTreeMap<String, Entry<B::Surface>>,
    backend: B,
    mapping: DesktopMapping,
    retired: BTreeSet<(String, u64)>,
    closed: bool,
}
impl<B: WindowFactory> WindowManager<B> {
    pub fn new(backend: B) -> Self {
        Self::with_mapping(backend, DesktopMapping::default())
    }
    pub fn with_mapping(backend: B, mapping: DesktopMapping) -> Self {
        Self {
            windows: BTreeMap::new(),
            backend,
            mapping,
            retired: BTreeSet::new(),
            closed: false,
        }
    }
    pub fn len(&self) -> usize {
        self.windows.len()
    }
    pub fn is_empty(&self) -> bool {
        self.windows.is_empty()
    }

    /// Reapplying a current lease is idempotent. Rebinding requires explicit detach first.
    pub fn attach(&mut self, mut info: WindowInfo, lease: u64) -> Result<(), BackendError> {
        valid_info(&info)?;
        if self.windows.contains_key(&info.window_id) {
            return self.update(info, lease);
        }
        if self.closed || self.retired.contains(&(info.window_id.clone(), lease)) {
            return Err(BackendError::NotFound);
        }
        info.bounds = self.mapping.to_local(info.bounds)?;
        let surface = self.backend.create(&info)?;
        self.windows.insert(
            info.window_id,
            Entry {
                surface,
                lease,
                closable: info.closable,
                close_requested: false,
                remote: info.bounds,
                last: info.bounds,
                pending: None,
                last_sent: None,
                geometry_floor: 0,
                presented: None,
            },
        );
        Ok(())
    }
    fn entry(&mut self, id: &str, lease: u64) -> Result<&mut Entry<B::Surface>, BackendError> {
        self.windows
            .get_mut(id)
            .filter(|e| e.lease == lease)
            .ok_or(BackendError::NotFound)
    }
    #[cfg(any(target_os = "macos", windows))]
    pub fn presented_surfaces(&self) -> impl Iterator<Item = (&B::Surface, &FrameHeader)> {
        self.windows
            .values()
            .filter(|w| !w.close_requested)
            .filter_map(|w| Some((&w.surface, w.presented.as_ref()?)))
    }
    pub fn factory(&self) -> &B {
        &self.backend
    }
    pub fn surface(&self, id: &str, lease: u64) -> Result<&B::Surface, BackendError> {
        self.windows
            .get(id)
            .filter(|e| e.lease == lease)
            .map(|e| &e.surface)
            .ok_or(BackendError::NotFound)
    }

    pub fn update(&mut self, mut info: WindowInfo, lease: u64) -> Result<(), BackendError> {
        valid_info(&info)?;
        info.bounds = self.mapping.to_local(info.bounds)?;
        let entry = self.entry(&info.window_id, lease)?;
        entry.surface.update(&info)?;
        if info.bounds != entry.remote {
            entry.remote = info.bounds;
            if entry.pending.is_none() {
                entry.last = info.bounds;
            }
        }
        entry.closable = info.closable;
        entry.close_requested = false;
        Ok(())
    }
    pub fn present(&mut self, id: &str, lease: u64, frame: &Frame) -> Result<(), BackendError> {
        let entry = self.entry(id, lease)?;
        valid_frame(frame)?;
        entry.surface.present(frame)?;
        entry.presented = None;
        Ok(())
    }

    /// Accept media only for the currently attached window. Record the header after the native draw succeeds.
    pub fn present_captured(
        &mut self,
        header: &FrameHeader,
        frame: &Frame,
    ) -> Result<(), ControlError> {
        if self.closed {
            return Err(ControlError::Disconnected);
        }
        let entry = self
            .windows
            .get_mut(&header.window_id)
            .ok_or(ControlError::WindowGone)?;
        if entry.lease != header.lease {
            return Err(ControlError::StaleLease);
        }
        if header.geometry < entry.geometry_floor
            || (header.width, header.height) != (frame.width, frame.height)
        {
            return Err(ControlError::StaleFrame);
        }
        if entry.presented.as_ref().is_some_and(|last| {
            last.geometry == header.geometry
                && (last.width, last.height) != (header.width, header.height)
        }) {
            return Err(ControlError::StaleFrame);
        }
        valid_frame(frame)?;
        entry.surface.present(frame)?;
        entry.geometry_floor = header.geometry;
        entry.presented = Some(header.clone());
        Ok(())
    }
    /// Use this header and the surface content_viewport when building a MapInput request.
    pub fn presented_stamp(
        &self,
        id: &str,
        lease: u64,
    ) -> Result<Option<&FrameHeader>, ControlError> {
        if self.closed {
            return Err(ControlError::Disconnected);
        }
        let e = self.windows.get(id).ok_or(ControlError::WindowGone)?;
        if e.lease != lease {
            return Err(ControlError::StaleLease);
        }
        Ok(e.presented.as_ref())
    }
    pub fn detach(&mut self, id: &str, lease: u64) -> Result<(), BackendError> {
        self.entry(id, lease)?;
        self.windows.remove(id);
        self.retired.insert((id.to_owned(), lease));
        Ok(())
    }
    pub fn disconnect(&mut self) {
        self.windows.clear();
        self.retired.clear();
        self.closed = true;
    }
    pub fn poll(&mut self, now: Duration) -> Result<Vec<Intent>, BackendError> {
        self.backend.pump();
        let mut out = Vec::new();
        for (id, entry) in &mut self.windows {
            let ev = entry.surface.take_events();
            let mut emit = |operation| {
                out.push(Intent {
                    window_id: id.clone(),
                    lease: entry.lease,
                    operation,
                })
            };
            if ev.close && entry.closable && !entry.close_requested {
                entry.close_requested = true;
                entry.pending = None;
                emit(Operation::Close);
            }
            if entry.close_requested {
                continue;
            }
            if ev.focused {
                emit(Operation::Focus);
            }
            if ev.minimized {
                emit(Operation::Minimize);
            }
            if let Some(bounds) = ev.geometry {
                entry.pending = Some(bounds);
            }
            if entry
                .last_sent
                .is_some_and(|t| now.saturating_sub(t) < GEOMETRY_INTERVAL)
            {
                continue;
            }
            if let Some(next) = entry.pending.take() {
                let moved = (next.x, next.y) != (entry.last.x, entry.last.y);
                let resized = (next.w, next.h) != (entry.last.w, entry.last.h);
                let remote = self.mapping.to_remote(next)?;
                if moved {
                    emit(Operation::Move {
                        x: remote.x,
                        y: remote.y,
                    });
                }
                if resized && next.w != 0 && next.h != 0 {
                    emit(Operation::Resize {
                        w: remote.w,
                        h: remote.h,
                    });
                }
                if moved || resized {
                    entry.last = next;
                    entry.last_sent = Some(now);
                }
            }
        }
        Ok(out)
    }
}

use crate::protocol::{reply, valid_bounds, Changes, FrameHeader, Success, MAX_REQUEST_BYTES};
use crate::{
    map_point, AppTarget, BackendError, Binding, ChangeEvent, Command, ControlError, Frame,
    NativeWindow, Operation, Reply, Request, Snapshot, WindowBackend, WindowInfo, WindowState,
    VERSION,
};
use std::collections::{BTreeMap, BTreeSet};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WindowScope {
    AllWindows,
    Applications(BTreeSet<String>),
}

/// The application creates a Host only after local approval and peer authentication.
/// Empty launch catalogs disable remote launch. Keys are public; values stay local.
#[derive(Debug, Clone)]
pub struct Grants {
    pub scope: WindowScope,
    pub capture: bool,
    pub control: bool,
    pub launch_catalog: BTreeMap<String, AppTarget>,
}
impl Grants {
    fn includes(&self, app: &str) -> bool {
        match &self.scope {
            WindowScope::AllWindows => true,
            WindowScope::Applications(apps) => apps.contains(app),
        }
    }
}

struct Entry {
    native: NativeWindow,
    info: WindowInfo,
    binding: Option<u64>,
    presented: Option<FrameHeader>,
}

pub struct Host<B: WindowBackend> {
    backend: B,
    grants: Grants,
    background_apps: BTreeSet<String>,
    windows: BTreeMap<String, Entry>,
    sequence: u64,
    revision: u64,
    published: BTreeMap<String, WindowInfo>,
    published_revision: u64,
    last_reply: Option<(Request, Reply)>,
    closed: bool,
}

impl<B: WindowBackend> Host<B> {
    pub fn new(backend: B, grants: Grants) -> Self {
        Self {
            backend,
            grants,
            background_apps: BTreeSet::new(),
            windows: BTreeMap::new(),
            sequence: 0,
            revision: 0,
            published: BTreeMap::new(),
            published_revision: 0,
            last_reply: None,
            closed: false,
        }
    }

    /// Local account policy for target-specific accessibility actions. Capturing a
    /// window or controlling its geometry alone never grants this permission.
    pub fn set_background_apps(&mut self, apps: BTreeSet<String>) {
        self.background_apps = apps;
    }

    fn live(&self) -> Result<(), ControlError> {
        if self.closed {
            Err(ControlError::Disconnected)
        } else {
            Ok(())
        }
    }

    fn refresh(&mut self) -> Result<(), ControlError> {
        self.live()?;
        let mut current = self.backend.list()?;
        current.retain(|w| self.grants.includes(&w.bundle_or_exe));
        let mut seen = BTreeSet::new();
        if current
            .iter()
            .any(|w| !seen.insert(w.id) || !w.scale.is_finite() || w.scale <= 0.0)
        {
            return Err(ControlError::Backend {
                message: "invalid window inventory".into(),
            });
        }
        let old_ids: BTreeMap<_, _> = self
            .windows
            .iter()
            .map(|(key, e)| (e.native.id, key.clone()))
            .collect();
        let mut prior = std::mem::take(&mut self.windows);
        let mut changed = false;
        for native in current {
            let key = old_ids
                .get(&native.id)
                .and_then(|id| prior.get(id))
                .filter(|old| {
                    old.native.pid == native.pid && old.native.bundle_or_exe == native.bundle_or_exe
                })
                .map(|old| old.info.window_id.clone());
            let entry = key.and_then(|key| prior.remove(&key));
            let key = entry
                .as_ref()
                .map_or_else(|| Uuid::new_v4().to_string(), |e| e.info.window_id.clone());
            let info = WindowInfo {
                window_id: key.clone(),
                app_name: native.app_name.clone(),
                bundle_or_exe: native.bundle_or_exe.clone(),
                title: native.title.clone(),
                bounds: native.bounds,
                scale: native.scale,
                state: native.state,
                z_order: native.z_order,
                closable: native.closable,
            };
            let (binding, presented) = if let Some(old) = entry {
                changed |= old.info != info;
                let same = old.info.bounds == info.bounds
                    && old.info.scale == info.scale
                    && (old.info.state == WindowState::Minimized)
                        == (info.state == WindowState::Minimized);
                if !same && old.binding.is_some() {
                    self.backend.release_capture(old.native.id);
                }
                (old.binding, if same { old.presented } else { None })
            } else {
                changed = true;
                (None, None)
            };
            self.windows.insert(
                key,
                Entry {
                    native,
                    info,
                    binding,
                    presented,
                },
            );
        }
        for lost in prior.values().filter(|e| e.binding.is_some()) {
            self.backend.release_capture(lost.native.id);
        }
        if changed || !prior.is_empty() {
            self.revision = self
                .revision
                .checked_add(1)
                .ok_or(ControlError::Disconnected)?;
        }
        Ok(())
    }

    fn snapshot(&self) -> Snapshot {
        let mut windows: Vec<_> = self.windows.values().map(|v| v.info.clone()).collect();
        windows.sort_by(|a, b| {
            a.z_order
                .cmp(&b.z_order)
                .then_with(|| a.window_id.cmp(&b.window_id))
        });
        Snapshot {
            revision: self.revision,
            windows,
        }
    }
    fn mark_published(&mut self) {
        self.published = self
            .windows
            .iter()
            .map(|(k, v)| (k.clone(), v.info.clone()))
            .collect();
        self.published_revision = self.revision;
    }

    /// Call periodically or after an OS change notification. Changes observed by an
    /// intervening control/capture are retained until the subscriber receives them.
    pub fn poll(&mut self) -> Result<Option<ChangeEvent>, ControlError> {
        self.refresh()?;
        if self.revision == self.published_revision {
            return Ok(None);
        }
        let upsert = self
            .windows
            .iter()
            .filter(|(id, e)| self.published.get(*id) != Some(&e.info))
            .map(|(_, e)| e.info.clone())
            .collect();
        let removed = self
            .published
            .keys()
            .filter(|k| !self.windows.contains_key(*k))
            .cloned()
            .collect();
        let changes = Changes {
            from_revision: self.published_revision,
            revision: self.revision,
            upsert,
            removed,
        };
        self.mark_published();
        Ok(Some(ChangeEvent::new(changes)))
    }

    fn bound(&self, binding: &Binding) -> Result<&Entry, ControlError> {
        let entry = self
            .windows
            .get(&binding.window_id)
            .ok_or(ControlError::WindowGone)?;
        if entry.binding != Some(binding.lease) {
            return Err(ControlError::StaleLease);
        }
        Ok(entry)
    }
    fn next_number(&mut self) -> Result<u64, ControlError> {
        self.sequence = self
            .sequence
            .checked_add(1)
            .ok_or(ControlError::Disconnected)?;
        Ok(self.sequence)
    }

    fn attach(&mut self, id: &str) -> Result<Success, ControlError> {
        let entry = self.windows.get(id).ok_or(ControlError::WindowGone)?;
        let window = entry.info.clone();
        let lease = match entry.binding {
            Some(lease) => lease,
            None => {
                let lease = self.next_number()?;
                self.windows.get_mut(id).expect("enumerated window").binding = Some(lease);
                lease
            }
        };
        Ok(Success::Attached {
            binding: Binding {
                window_id: id.into(),
                lease,
            },
            window,
        })
    }

    fn operate(&mut self, binding: &Binding, op: Operation) -> Result<Success, ControlError> {
        if !self.grants.control {
            return Err(ControlError::PermissionDenied);
        }
        let e = self.bound(binding)?;
        if matches!(op, Operation::Close) && !e.info.closable {
            return Err(ControlError::PermissionDenied);
        }
        match op {
            Operation::Resize { w, h } if w == 0 || h == 0 || w > 65535 || h > 65535 => {
                return Err(ControlError::InvalidGeometry)
            }
            Operation::Move { x, y }
                if !valid_bounds(crate::Bounds {
                    x,
                    y,
                    ..e.info.bounds
                }) =>
            {
                return Err(ControlError::InvalidGeometry)
            }
            _ => {}
        }
        let result = self.backend.control(e.native.id, &op);
        if matches!(result, Err(BackendError::NotFound)) {
            self.forget(&binding.window_id);
        }
        result?;
        let e = self
            .windows
            .get_mut(&binding.window_id)
            .expect("live window");
        e.presented = None;
        if op == Operation::Close {
            self.backend.release_capture(e.native.id);
            e.binding = None;
        }
        Ok(Success::Applied {})
    }

    fn forget(&mut self, id: &str) {
        if let Some(entry) = self.windows.remove(id) {
            self.backend.release_capture(entry.native.id);
            self.revision = self.revision.saturating_add(1);
        }
    }

    fn refresh_capture(&mut self, binding: &Binding) -> Result<(), ControlError> {
        let window = self.bound(binding)?.native.clone();
        if !self.backend.capture_window_unchanged(&window)? {
            self.refresh()?;
        }
        Ok(())
    }

    /// A captured image may travel via the peer session's media channel. Pass its
    /// header to the renderer. Samples for old geometry/attachments are rejected.
    pub fn capture(&mut self, binding: &Binding) -> Result<(FrameHeader, Frame), ControlError> {
        self.live()?;
        if !self.grants.capture {
            return Err(ControlError::PermissionDenied);
        }
        self.refresh_capture(binding)?;
        let before = self.bound(binding)?;
        if before.info.state == WindowState::Minimized {
            return Err(ControlError::StaleFrame);
        }
        let geometry = (before.info.bounds, before.info.scale);
        let result = self.backend.capture(before.native.id);
        if matches!(result, Err(BackendError::NotFound)) {
            self.forget(&binding.window_id);
        }
        let frame = result?;
        frame.validate()?;
        // During OS capture, the window can be resized, closed, or transferred to another PID.
        self.refresh_capture(binding)?;
        let after = self.bound(binding)?;
        if geometry != (after.info.bounds, after.info.scale)
            || after.info.state == WindowState::Minimized
        {
            return Err(ControlError::StaleFrame);
        }
        if let Some(head) = &after.presented {
            if (head.width, head.height) == (frame.width, frame.height) {
                return Ok((head.clone(), frame));
            }
        }
        let header = FrameHeader {
            window_id: binding.window_id.clone(),
            lease: binding.lease,
            geometry: self.next_number()?,
            width: frame.width,
            height: frame.height,
        };
        self.windows
            .get_mut(&binding.window_id)
            .expect("live window")
            .presented = Some(header.clone());
        Ok((header, frame))
    }

    /// Project coordinates from a currently presented, authorized capture.
    /// This read-only operation never dispatches an input or window event.
    pub fn project(
        &mut self,
        frame: &FrameHeader,
        viewport: crate::Viewport,
        x: f64,
        y: f64,
    ) -> Result<crate::MappedPoint, ControlError> {
        self.live()?;
        if !self.grants.capture {
            return Err(ControlError::PermissionDenied);
        }
        self.refresh()?;
        self.project_current(frame, viewport, x, y)
    }

    fn project_current(
        &self,
        frame: &FrameHeader,
        viewport: crate::Viewport,
        x: f64,
        y: f64,
    ) -> Result<crate::MappedPoint, ControlError> {
        let binding = Binding {
            window_id: frame.window_id.clone(),
            lease: frame.lease,
        };
        let entry = self.bound(&binding)?;
        if entry.presented.as_ref() != Some(frame) {
            return Err(ControlError::StaleFrame);
        }
        map_point(viewport, x, y, entry.info.bounds, frame.width, frame.height)
    }

    fn execute(&mut self, command: &Command) -> Result<Success, ControlError> {
        self.live()?;
        match command {
            Command::Apps {} => {
                return Ok(Success::Apps {
                    app_ids: self.grants.launch_catalog.keys().cloned().collect(),
                });
            }
            Command::Launch { app_id } => {
                let target = self
                    .grants
                    .launch_catalog
                    .get(app_id)
                    .ok_or(ControlError::PermissionDenied)?;
                self.backend.launch(target)?;
                return Ok(Success::Applied {});
            }
            _ => {}
        }
        if let Command::Detach(binding) = command {
            self.detach(binding)?;
            return Ok(Success::Applied {});
        }
        self.refresh()?;
        match command {
            Command::List {} => {
                self.mark_published();
                Ok(Success::Snapshot(self.snapshot()))
            }
            Command::Attach { window_id } => self.attach(window_id),
            Command::Detach(_) => unreachable!("handled before inventory"),
            Command::Focus(b) => self.operate(b, Operation::Focus),
            Command::Minimize(b) => self.operate(b, Operation::Minimize),
            Command::Close(b) => self.operate(b, Operation::Close),
            Command::Resize {
                window_id,
                lease,
                w,
                h,
            } => self.operate(
                &Binding {
                    window_id: window_id.clone(),
                    lease: *lease,
                },
                Operation::Resize { w: *w, h: *h },
            ),
            Command::Move {
                window_id,
                lease,
                x,
                y,
            } => self.operate(
                &Binding {
                    window_id: window_id.clone(),
                    lease: *lease,
                },
                Operation::Move { x: *x, y: *y },
            ),
            Command::Background {
                frame,
                viewport,
                x,
                y,
                action,
            } => {
                if !self.grants.capture {
                    return Err(ControlError::PermissionDenied);
                }
                if let crate::protocol::BackgroundAction::SetText { text } = action {
                    if text.len() > 4096 || text.contains('\0') {
                        return Err(ControlError::BadRequest);
                    }
                }
                if let crate::protocol::BackgroundAction::Scroll { dx, dy } = action {
                    if !(-12.0..=12.0).contains(dx) || !(-12.0..=12.0).contains(dy) {
                        return Err(ControlError::BadRequest);
                    }
                }
                let point = self.project_current(frame, *viewport, *x, *y)?;
                let window = self
                    .bound(&Binding {
                        window_id: frame.window_id.clone(),
                        lease: frame.lease,
                    })?
                    .native
                    .clone();
                if !self.background_apps.contains(&window.bundle_or_exe) {
                    return Err(ControlError::PermissionDenied);
                }
                self.backend.background(&window, frame, point, action)?;
                Ok(Success::Applied {})
            }
            Command::MapInput {
                frame,
                viewport,
                x,
                y,
            } => {
                if !self.grants.control {
                    return Err(ControlError::PermissionDenied);
                }
                let binding = Binding {
                    window_id: frame.window_id.clone(),
                    lease: frame.lease,
                };
                let point = self.project_current(frame, *viewport, *x, *y)?;
                Ok(Success::Mapped { binding, point })
            }
            Command::Apps {} | Command::Launch { .. } => unreachable!("handled above"),
        }
    }

    /// Request IDs increase on a single ordered control stream. The latest mutation
    /// can be retried without executing it twice. Older requests are rejected.
    pub fn handle(&mut self, request: Request) -> Reply {
        let id = request.id;
        if self.closed {
            return reply(id, Err(ControlError::Disconnected));
        }
        if request.v != VERSION {
            return reply(id, Err(ControlError::UnsupportedVersion));
        }
        if id == 0 || id > (1u64 << 53) - 1 {
            return reply(id, Err(ControlError::BadRequest));
        }
        if let Some((last, cached)) = &self.last_reply {
            if id < last.id || (id == last.id && &request != last) {
                return reply(id, Err(ControlError::StaleRequest));
            }
            if id == last.id && !matches!(request.command, Command::MapInput { .. }) {
                return cached.clone();
            }
        }
        let out = reply(id, self.execute(&request.command));
        self.last_reply = Some((request, out.clone()));
        out
    }

    pub fn handle_json(&mut self, bytes: &[u8]) -> Reply {
        if bytes.len() <= MAX_REQUEST_BYTES {
            if let Ok(request) = serde_json::from_slice(bytes) {
                return self.handle(request);
            }
        }
        reply(0, Err(ControlError::BadRequest))
    }

    /// Release a known lease even if the source disappeared or permission was revoked.
    pub fn detach(&mut self, binding: &Binding) -> Result<(), ControlError> {
        self.live()?;
        let id = self.bound(binding)?.native.id;
        self.backend.release_capture(id);
        let entry = self
            .windows
            .get_mut(&binding.window_id)
            .expect("bound window");
        entry.binding = None;
        entry.presented = None;
        Ok(())
    }

    /// Ends this session. Disconnecting a viewer releases attachments and does not
    /// issue a close request to the host's running applications.
    pub fn disconnect(&mut self) {
        self.closed = true;
        for entry in self.windows.values().filter(|e| e.binding.is_some()) {
            self.backend.release_capture(entry.native.id);
        }
        self.windows.clear();
        self.published.clear();
        self.last_reply = None;
    }
}

impl<B: WindowBackend> Drop for Host<B> {
    fn drop(&mut self) {
        self.disconnect();
    }
}

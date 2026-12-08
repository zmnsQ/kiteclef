//! macOS window discovery, accessibility actions and single-window BGRA snapshots.
//! ScreenCaptureKit capture requires macOS 14 and screen recording permission.
//! AX actions use the public accessibility API and require accessibility permission.
use crate::{AppTarget, BackendError, Frame, NativeWindow, Operation, WindowBackend};
use std::collections::HashMap;
use std::ffi::{c_char, c_void, CString};
use std::ptr;

#[repr(C)]
struct NativeResult {
    status: i32,
    width: u32,
    height: u32,
    stride: u32,
    bytes: *mut c_void,
    length: usize,
}

extern "C" {
    fn rd_mac_window(
        op: i32,
        window: u32,
        pid: i32,
        a: i64,
        b: i64,
        bundle: *const c_char,
    ) -> NativeResult;
    fn rd_mac_background(
        wid: u32,
        pid: i32,
        x: i32,
        y: i32,
        json: *const c_char,
        previous: *mut c_void,
        selected: *mut *mut c_void,
    ) -> NativeResult;
    fn rd_mac_key(
        wid: u32,
        pid: i32,
        json: *const c_char,
        selected_field: *mut c_void,
    ) -> NativeResult;
    fn rd_mac_release_field(field: *mut c_void);
    fn rd_mac_window_input(wid: u32, pid: i32, json: *const c_char) -> NativeResult;
    fn rd_mac_capture_frame(window: u32, pid: i32, handle: *mut *mut c_void) -> NativeResult;
    fn rd_mac_capture_stop(handle: *mut c_void) -> i32;
    fn rd_mac_free(bytes: *mut c_void);
}

impl NativeResult {
    fn bytes(&self) -> &[u8] {
        if self.bytes.is_null() {
            return &[];
        }
        // The bridge returns malloc storage owned by this value until drop.
        unsafe { std::slice::from_raw_parts(self.bytes.cast::<u8>(), self.length) }
    }

    fn check(self) -> Result<Self, BackendError> {
        match self.status {
            0 => Ok(self),
            1 => Err(BackendError::NotFound),
            2 => Err(BackendError::PermissionDenied),
            3 => Err(BackendError::Unsupported),
            _ => Err(BackendError::Failed(if self.bytes().is_empty() {
                "macOS window backend failed".into()
            } else {
                String::from_utf8_lossy(self.bytes()).into_owned()
            })),
        }
    }
}
impl Drop for NativeResult {
    fn drop(&mut self) {
        unsafe { rd_mac_free(self.bytes) }
    }
}

struct SelectedField {
    // Bound to the attachment lease, not to a video frame: refreshing the
    // picture must not invalidate the caret between two keystrokes.
    lease: u64,
    handle: ptr::NonNull<c_void>,
}
impl Drop for SelectedField {
    fn drop(&mut self) {
        unsafe { rd_mac_release_field(self.handle.as_ptr()) }
    }
}

#[derive(Default)]
struct CaptureStream(*mut c_void);
impl Drop for CaptureStream {
    fn drop(&mut self) {
        if !self.0.is_null() && unsafe { rd_mac_capture_stop(self.0) } != 0 {
            eprintln!("ScreenCaptureKit did not confirm window capture stop");
        }
    }
}

#[derive(Default)]
pub struct MacBackend {
    // Refuse unlisted handles. Revalidate their host process for every operation.
    owners: HashMap<u64, i32>,
    captures: HashMap<u64, CaptureStream>,
    fields: HashMap<u64, SelectedField>,
}

impl MacBackend {
    pub fn background_in_window(
        &mut self,
        window: &crate::NativeWindow,
        frame: &crate::protocol::FrameHeader,
        point: crate::MappedPoint,
        action: &crate::protocol::BackgroundAction,
    ) -> Result<(), BackendError> {
        let (wid, pid) = self.address(window.id)?;
        if pid as u32 != window.pid {
            return Err(BackendError::NotFound);
        }
        let payload =
            CString::new(serde_json::json!({"bounds":window.bounds,"action":action}).to_string())
                .map_err(|_| BackendError::Unsupported)?;
        let is_press = matches!(action, crate::protocol::BackgroundAction::Press);
        if is_press {
            self.fields.remove(&window.id);
        }
        let previous = self
            .fields
            .get(&window.id)
            .filter(|field| field.lease == frame.lease)
            .map_or(ptr::null_mut(), |field| field.handle.as_ptr());
        if matches!(action, crate::protocol::BackgroundAction::SetText { .. }) && previous.is_null()
        {
            return Err(BackendError::Unsupported);
        }
        let mut field = ptr::null_mut();
        unsafe {
            rd_mac_background(
                wid,
                pid,
                point.screen_x,
                point.screen_y,
                payload.as_ptr(),
                previous,
                &mut field,
            )
        }
        .check()?;
        if let Some(handle) = ptr::NonNull::new(field) {
            if self.fields.len() >= 4 {
                self.fields.clear();
            }
            self.fields.insert(
                window.id,
                SelectedField {
                    lease: frame.lease,
                    handle,
                },
            );
        }
        Ok(())
    }
    /// Insert into the field armed by a prior in-window click. The lease is
    /// revalidated here; the host also revalidates the binding on every request.
    pub fn key_in_window(
        &mut self,
        window: &crate::NativeWindow,
        lease: u64,
        action: &crate::protocol::KeyAction,
    ) -> Result<(), BackendError> {
        let (wid, pid) = self.address(window.id)?;
        if pid as u32 != window.pid {
            return Err(BackendError::NotFound);
        }
        let field = self
            .fields
            .get(&window.id)
            .filter(|field| field.lease == lease)
            .ok_or_else(|| BackendError::Failed("请先在窗口中点击目标文本框".into()))?;
        let payload = CString::new(serde_json::json!({"action":action}).to_string())
            .map_err(|_| BackendError::Unsupported)?;
        unsafe { rd_mac_key(wid, pid, payload.as_ptr(), field.handle.as_ptr()) }.check()?;
        Ok(())
    }
    /// Eligible ordinary windows for authenticated, view-only app selection.
    pub fn list_account_windows(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
        let result =
            unsafe { rd_mac_window(8, 0, 0, 0, 0, c"{\"account_windows\":true}".as_ptr()) }
                .check()?;
        self.inventory(result)
    }
    /// Limit cross-process metadata inspection to a local consent selection.
    pub fn list_selected(
        &mut self,
        pids: &[u32],
        apps: &[String],
    ) -> Result<Vec<NativeWindow>, BackendError> {
        let query = CString::new(serde_json::json!({"pids":pids,"apps":apps}).to_string())
            .map_err(|_| BackendError::Unsupported)?;
        let result = unsafe { rd_mac_window(8, 0, 0, 0, 0, query.as_ptr()) }.check()?;
        self.inventory(result)
    }
    pub fn capture_window_matches(
        &self,
        window: &NativeWindow,
        account: bool,
    ) -> Result<bool, BackendError> {
        let query = CString::new(
            serde_json::json!({
                "window_id":window.id, "pids":[window.pid], "account_windows":account
            })
            .to_string(),
        )
        .map_err(|_| BackendError::Unsupported)?;
        let result = unsafe { rd_mac_window(8, 0, 0, 0, 0, query.as_ptr()) }.check()?;
        let windows: Vec<NativeWindow> = serde_json::from_slice(result.bytes())
            .map_err(|e| BackendError::Failed(e.to_string()))?;
        Ok(windows.as_slice() == std::slice::from_ref(window))
    }
    fn inventory(&mut self, result: NativeResult) -> Result<Vec<NativeWindow>, BackendError> {
        let windows: Vec<NativeWindow> = serde_json::from_slice(result.bytes())
            .map_err(|e| BackendError::Failed(format!("Invalid macOS window list: {e}")))?;
        self.captures.retain(|id, _| {
            windows
                .iter()
                .any(|w| w.id == *id && self.owners.get(id) == Some(&(w.pid as i32)))
        });
        self.owners = windows.iter().map(|w| (w.id, w.pid as i32)).collect();
        self.fields.retain(|id, _| self.owners.contains_key(id));
        Ok(windows)
    }
    fn address(&self, window: u64) -> Result<(u32, i32), BackendError> {
        let pid = *self.owners.get(&window).ok_or(BackendError::NotFound)?;
        Ok((
            u32::try_from(window).map_err(|_| BackendError::NotFound)?,
            pid,
        ))
    }
}

impl WindowBackend for MacBackend {
    fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
        let result = unsafe { rd_mac_window(0, 0, 0, 0, 0, ptr::null()) }.check()?;
        self.inventory(result)
    }

    fn control(&mut self, id: u64, operation: &Operation) -> Result<(), BackendError> {
        let (window, pid) = self.address(id)?;
        let (op, a, b) = match *operation {
            Operation::Focus => (1, 0, 0),
            Operation::Move { x, y } => (2, i64::from(x), i64::from(y)),
            Operation::Resize { w, h } => (3, i64::from(w), i64::from(h)),
            Operation::Minimize => (4, 0, 0),
            Operation::Close => (5, 0, 0),
        };
        unsafe { rd_mac_window(op, window, pid, a, b, ptr::null()) }
            .check()
            .map(|_| ())
    }

    fn window_input(
        &mut self,
        window: &NativeWindow,
        event: &crate::protocol::WindowInput,
    ) -> Result<(), BackendError> {
        let (wid, pid) = self.address(window.id)?;
        if pid as u32 != window.pid {
            return Err(BackendError::NotFound);
        }
        let payload = CString::new(serde_json::to_string(event).map_err(|_| BackendError::Unsupported)?)
            .map_err(|_| BackendError::Unsupported)?;
        unsafe { rd_mac_window_input(wid, pid, payload.as_ptr()) }
            .check()
            .map(|_| ())
    }

    fn capture(&mut self, id: u64) -> Result<Frame, BackendError> {
        let (window, pid) = self.address(id)?;
        let stream = self.captures.entry(id).or_default();
        let result = unsafe { rd_mac_capture_frame(window, pid, &mut stream.0) }.check();
        if result.is_err() {
            self.release_capture(id);
        }
        let result = result?;
        let frame = Frame {
            width: result.width,
            height: result.height,
            stride: result.stride,
            bgra: result.bytes().to_vec(),
        };
        frame.validate()?;
        Ok(frame)
    }

    fn release_capture(&mut self, id: u64) {
        self.captures.remove(&id);
        self.fields.remove(&id);
    }

    fn launch(&mut self, app: &AppTarget) -> Result<(), BackendError> {
        let AppTarget::MacBundle(bundle) = app else {
            return Err(BackendError::Unsupported);
        };
        let bundle = CString::new(bundle.as_str())
            .map_err(|_| BackendError::Failed("Invalid bundle identifier".into()))?;
        unsafe { rd_mac_window(7, 0, 0, 0, 0, bundle.as_ptr()) }
            .check()
            .map(|_| ())
    }
}

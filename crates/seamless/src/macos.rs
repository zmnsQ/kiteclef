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

#[derive(Default)]
pub struct MacBackend {
    // Refuse unlisted handles. Revalidate their host process for every operation.
    owners: HashMap<u64, i32>,
}

impl MacBackend {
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
    fn inventory(&mut self, result: NativeResult) -> Result<Vec<NativeWindow>, BackendError> {
        let windows: Vec<NativeWindow> = serde_json::from_slice(result.bytes())
            .map_err(|e| BackendError::Failed(format!("Invalid macOS window list: {e}")))?;
        self.owners = windows.iter().map(|w| (w.id, w.pid as i32)).collect();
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

    fn capture(&mut self, id: u64) -> Result<Frame, BackendError> {
        let (window, pid) = self.address(id)?;
        let result = unsafe { rd_mac_window(6, window, pid, 0, 0, ptr::null()) }.check()?;
        let frame = Frame {
            width: result.width,
            height: result.height,
            stride: result.stride,
            bgra: result.bytes().to_vec(),
        };
        frame.validate()?;
        Ok(frame)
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
